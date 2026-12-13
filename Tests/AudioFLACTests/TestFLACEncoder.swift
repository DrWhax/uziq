// A small FLAC encoder for tests. It makes streams with features the system
// encoders never produce (variable block sizes, every header code, every
// subframe type and order, wasted bits, Rice2 and escape partitions, 4–32
// bits, odd sample rates, seek tables, ID3v2 prefixes), so the decoder can be
// checked against the PCM it was made from. Choices are random but seeded.

struct BitWriter {
    var bytes: [UInt8] = []
    private var acc: UInt64 = 0
    private var pending = 0

    /// Writes the low `bits` (0...64) bits of `value`, most significant first.
    mutating func write(_ value: UInt64, _ bits: Int) {
        if bits > 32 {
            write(value >> 32, bits - 32)
            write(value & 0xFFFF_FFFF, 32)
            return
        }
        guard bits > 0 else { return }
        let masked = bits == 64 ? value : value & ((1 << UInt64(bits)) - 1)
        acc = (acc << UInt64(bits)) | masked
        pending += bits
        while pending >= 8 {
            bytes.append(UInt8(truncatingIfNeeded: acc >> UInt64(pending - 8)))
            pending -= 8
        }
        acc &= (1 << UInt64(pending)) - 1
    }

    mutating func writeSigned(_ value: Int64, _ bits: Int) { write(UInt64(bitPattern: value), bits) }

    mutating func unary(_ zeros: Int) {
        var left = zeros
        while left >= 32 { write(0, 32); left -= 32 }
        write(1, left + 1)
    }

    mutating func align() { if pending > 0 { write(0, 8 - pending) } }
}

func testCRC8(_ b: [UInt8]) -> UInt8 {
    var crc: UInt8 = 0
    for byte in b {
        crc ^= byte
        for _ in 0..<8 { crc = crc & 0x80 != 0 ? (crc << 1) ^ 0x07 : crc << 1 }
    }
    return crc
}

func testCRC16(_ b: [UInt8]) -> UInt16 {
    var crc: UInt16 = 0
    for byte in b {
        crc ^= UInt16(byte) << 8
        for _ in 0..<8 { crc = crc & 0x8000 != 0 ? (crc << 1) ^ 0x8005 : crc << 1 }
    }
    return crc
}

struct TestFLACEncoder {
    struct Options {
        var sampleRate = 44_100
        var bits = 16
        /// Block sizes used in turn (only the first for a fixed-block-size stream).
        var blockSizes = [4_096]
        var variableBlockSize = false
        /// Seek points every this many samples (nil: no SEEKTABLE).
        var seekPointInterval: Int?
        var extraMetadata = false
        var id3Prefix = false
        var writeTotalSamples = true
        var seed: UInt64 = 1
        /// Allowed subframe kinds (random among those that apply).
        var allowVerbatim = true
        var allowFixed = true
        var allowLPC = true
        var allowEscape = true
        var allowWasted = true
        /// Pick block size, sample rate and sample size codes at random per
        /// frame (valid, but system decoders expect them to stay the same).
        var varyHeaderCodes = true
    }

    var options: Options
    private var rng: SeededRandom

    init(_ options: Options) {
        self.options = options
        rng = SeededRandom(seed: options.seed)
    }

    struct Encoded {
        var bytes: [UInt8]
        /// Offset of the first frame and of each frame.
        var frameOffsets: [Int]
        var frameStarts: [Int]
        var frameSizes: [Int]
    }

    mutating func encode(_ pcm: [[Int32]]) -> Encoded {
        let channels = pcm.count
        let total = pcm.first?.count ?? 0
        // Frames.
        var frames: [[UInt8]] = []
        var starts: [Int] = []
        var sizes: [Int] = []
        var position = 0
        var index = 0
        while position < total {
            let size = min(options.variableBlockSize ? options.blockSizes[index % options.blockSizes.count] : options.blockSizes[0],
                           total - position)
            let block = pcm.map { Array($0[position..<(position + size)]).map(Int64.init) }
            frames.append(encodeFrame(block, number: options.variableBlockSize ? position : index, channels: channels))
            starts.append(position)
            sizes.append(size)
            position += size
            index += 1
        }

        // Metadata.
        var metadata: [(type: UInt8, body: [UInt8])] = []
        var info = BitWriter()
        let minBlock = options.variableBlockSize ? (options.blockSizes.min() ?? 4_096) : options.blockSizes[0]
        let maxBlock = options.variableBlockSize ? (options.blockSizes.max() ?? 4_096) : options.blockSizes[0]
        info.write(UInt64(minBlock), 16)
        info.write(UInt64(maxBlock), 16)
        info.write(UInt64(frames.map(\.count).min() ?? 0), 24)
        info.write(UInt64(frames.map(\.count).max() ?? 0), 24)
        info.write(UInt64(options.sampleRate), 20)
        info.write(UInt64(channels - 1), 3)
        info.write(UInt64(options.bits - 1), 5)
        info.write(options.writeTotalSamples ? UInt64(total) : 0, 36)
        info.write(0, 64); info.write(0, 64)
        metadata.append((0, info.bytes))

        if let interval = options.seekPointInterval {
            var table = BitWriter()
            var offset = 0
            var nextPoint = 0
            for (i, frame) in frames.enumerated() {
                if starts[i] >= nextPoint {
                    table.write(UInt64(starts[i]), 64)
                    table.write(UInt64(offset), 64)
                    table.write(UInt64(sizes[i]), 16)
                    nextPoint = starts[i] + interval
                }
                offset += frame.count
            }
            for _ in 0..<2 {  // placeholders
                table.write(UInt64.max, 64); table.write(0, 64); table.write(0, 16)
            }
            metadata.append((3, table.bytes))
        }
        if options.extraMetadata {
            let vendor = Array("uziq test encoder".utf8)
            var comment: [UInt8] = []
            func le32(_ v: Int) { for s in [0, 8, 16, 24] { comment.append(UInt8((v >> s) & 0xFF)) } }
            le32(vendor.count); comment += vendor; le32(1)
            let field = Array("TITLE=Test".utf8)
            le32(field.count); comment += field
            metadata.append((4, comment))
            metadata.append((2, Array("uziq".utf8) + [1, 2, 3]))
            metadata.append((1, [UInt8](repeating: 0, count: 1_000)))
        }

        var out: [UInt8] = []
        if options.id3Prefix {
            let body = 300
            out += Array("ID3".utf8) + [4, 0, 0]
            out += [UInt8((body >> 21) & 0x7F), UInt8((body >> 14) & 0x7F), UInt8((body >> 7) & 0x7F), UInt8(body & 0x7F)]
            out += [UInt8](repeating: 0, count: body)
        }
        out += Array("fLaC".utf8)
        for (i, block) in metadata.enumerated() {
            let last: UInt8 = i == metadata.count - 1 ? 0x80 : 0
            out.append(last | block.type)
            out += [UInt8((block.body.count >> 16) & 0xFF), UInt8((block.body.count >> 8) & 0xFF), UInt8(block.body.count & 0xFF)]
            out += block.body
        }
        var offsets: [Int] = []
        for frame in frames {
            offsets.append(out.count)
            out += frame
        }
        return Encoded(bytes: out, frameOffsets: offsets, frameStarts: starts, frameSizes: sizes)
    }

    // MARK: Frames

    private mutating func encodeFrame(_ block: [[Int64]], number: Int, channels: Int) -> [UInt8] {
        let n = block[0].count
        var w = BitWriter()
        w.write(0xFFF8 | (options.variableBlockSize ? 1 : 0), 16)

        // Block size code.
        let common: [Int: UInt64] = [192: 1, 576: 2, 1_152: 3, 2_304: 4, 4_608: 5,
                                     256: 8, 512: 9, 1_024: 10, 2_048: 11, 4_096: 12,
                                     8_192: 13, 16_384: 14, 32_768: 15]
        var blockCode: UInt64
        let vary = options.varyHeaderCodes
        if let code = common[n], !vary || Bool.random(using: &rng) { blockCode = code } else { blockCode = n <= 256 ? 6 : 7 }
        if blockCode == 6 && vary && Bool.random(using: &rng) { blockCode = 7 }

        // Sample rate code.
        let rates: [Int: UInt64] = [88_200: 1, 176_400: 2, 192_000: 3, 8_000: 4, 16_000: 5, 22_050: 6,
                                    24_000: 7, 32_000: 8, 44_100: 9, 48_000: 10, 96_000: 11]
        var rateChoices: [UInt64] = [0]
        let rate = options.sampleRate
        if let code = rates[rate] { rateChoices.append(code) }
        if rate % 1_000 == 0 && rate / 1_000 <= 255 { rateChoices.append(12) }
        if rate <= 65_535 { rateChoices.append(13) }
        if rate % 10 == 0 && rate / 10 <= 65_535 { rateChoices.append(14) }
        let rateCode = vary ? rateChoices.randomElement(using: &rng)! : (rates[rate] ?? 0)

        // Channel assignment.
        var assignment = UInt64(channels - 1)
        if channels == 2 { assignment = [1, 8, 9, 10].randomElement(using: &rng)! }

        // Sample size code.
        let sizes: [Int: UInt64] = [8: 1, 12: 2, 16: 4, 20: 5, 24: 6, 32: 7]
        var sizeCode: UInt64 = 0
        if let code = sizes[options.bits], !vary || Bool.random(using: &rng) { sizeCode = code }

        w.write(blockCode, 4); w.write(rateCode, 4)
        w.write(assignment, 4); w.write(sizeCode, 3); w.write(0, 1)
        for byte in utf8Coded(UInt64(number)) { w.write(UInt64(byte), 8) }
        if blockCode == 6 { w.write(UInt64(n - 1), 8) }
        if blockCode == 7 { w.write(UInt64(n - 1), 16) }
        switch rateCode {
        case 12: w.write(UInt64(rate / 1_000), 8)
        case 13: w.write(UInt64(rate), 16)
        case 14: w.write(UInt64(rate / 10), 16)
        default: break
        }
        w.write(UInt64(testCRC8(w.bytes)), 8)

        // Subframes.
        var signals = block
        var extraBit = [Int](repeating: 0, count: channels)
        switch assignment {
        case 8: signals = [block[0], zip(block[0], block[1]).map { $0 - $1 }]; extraBit[1] = 1
        case 9: signals = [zip(block[0], block[1]).map { $0 - $1 }, block[1]]; extraBit[0] = 1
        case 10:
            signals = [zip(block[0], block[1]).map { ($0 + $1) >> 1 }, zip(block[0], block[1]).map { $0 - $1 }]
            extraBit[1] = 1
        default: break
        }
        for c in 0..<channels {
            encodeSubframe(signals[c], bits: options.bits + extraBit[c], into: &w)
        }
        w.align()
        w.write(UInt64(testCRC16(w.bytes)), 16)
        return w.bytes
    }

    private func utf8Coded(_ v: UInt64) -> [UInt8] {
        if v < 0x80 { return [UInt8(v)] }
        var continuation = 1
        while v >= (1 << UInt64(6 * continuation + 6 - continuation)) && continuation < 6 { continuation += 1 }
        let leadBits = 6 - continuation
        var out: [UInt8] = []
        var rest = v
        for _ in 0..<continuation {
            out.insert(0x80 | UInt8(rest & 0x3F), at: 0)
            rest >>= 6
        }
        let prefix: UInt8 = UInt8(truncatingIfNeeded: 0xFF00 >> (continuation + 1))
        out.insert(prefix | UInt8(rest & ((1 << UInt64(leadBits)) - 1)), at: 0)
        return out
    }

    private mutating func encodeSubframe(_ x: [Int64], bits: Int, into w: inout BitWriter) {
        let n = x.count
        // Wasted bits.
        var wasted = 0
        if options.allowWasted, let first = x.first(where: { $0 != 0 }) {
            let combined = x.reduce(first) { $0 | $1 }
            wasted = min(combined.trailingZeroBitCount, bits - 1)
            if Int.random(in: 0..<4, using: &rng) == 0 { wasted = Int.random(in: 0...wasted, using: &rng) }
        }
        let shifted = x.map { $0 >> Int64(wasted) }
        let bps = bits - wasted
        func header(_ type: UInt64) {
            w.write(0, 1); w.write(type, 6)
            if wasted > 0 { w.write(1, 1); w.unary(wasted - 1) } else { w.write(0, 1) }
        }

        if shifted.allSatisfy({ $0 == shifted[0] }) && Int.random(in: 0..<8, using: &rng) != 0 {
            header(0)
            w.writeSigned(shifted[0], bps)
            return
        }

        enum Kind { case verbatim, fixed(Int), lpc(Int) }
        var kinds: [Kind] = []
        if options.allowVerbatim { kinds.append(.verbatim) }
        if options.allowFixed { for order in 0...4 where order <= n { kinds.append(.fixed(order)) } }
        if options.allowLPC {
            for _ in 0..<3 { kinds.append(.lpc(Int.random(in: 1...min(32, n), using: &rng))) }
        }
        if kinds.isEmpty { kinds = [.verbatim] }

        switch kinds.randomElement(using: &rng)! {
        case .verbatim:
            verbatim()
        case .fixed(let order):
            let coefficients: [[Int64]] = [[], [1], [2, -1], [3, -3, 1], [4, -6, 4, -1]]
            let residual = predictResidual(shifted, coefficients: coefficients[order], shift: 0)
            guard let residual else { verbatim(); return }
            header(8 + UInt64(order))
            for i in 0..<order { w.writeSigned(shifted[i], bps) }
            writeResidual(residual, order: order, n: n, into: &w)
        case .lpc(let order):
            // A fixed predictor spread over the order, scaled and perturbed.
            let base: [[Int64]] = [[1], [2, -1], [3, -3, 1], [4, -6, 4, -1]]
            let fixedOrder = min(order, Int.random(in: 1...4, using: &rng))
            let shift = Int.random(in: 0...10, using: &rng)
            var coefficients = [Int64](repeating: 0, count: order)
            for (i, c) in base[fixedOrder - 1].enumerated() { coefficients[i] = c << Int64(shift) }
            for i in 0..<order { coefficients[i] += Int64.random(in: -3...3, using: &rng) }
            let largest = coefficients.map { $0 < 0 ? -$0 - 1 : $0 }.max() ?? 0
            var precision = 1
            while (Int64(1) << Int64(precision - 1)) <= largest { precision += 1 }
            precision = max(precision, Int.random(in: precision...15, using: &rng))
            guard precision <= 15,
                  let residual = predictResidual(shifted, coefficients: coefficients, shift: shift) else {
                verbatim(); return
            }
            header(31 + UInt64(order))
            for i in 0..<order { w.writeSigned(shifted[i], bps) }
            w.write(UInt64(precision - 1), 4)
            w.writeSigned(Int64(shift), 5)
            for c in coefficients { w.writeSigned(c, precision) }
            writeResidual(residual, order: order, n: n, into: &w)
        }

        func verbatim() {
            header(1)
            for v in shifted { w.writeSigned(v, bps) }
        }
    }

    /// Residuals for samples `order..<n`, or nil if one does not fit in 32 bits.
    private func predictResidual(_ x: [Int64], coefficients: [Int64], shift: Int) -> [Int64]? {
        let order = coefficients.count
        var residual: [Int64] = []
        residual.reserveCapacity(x.count)
        for i in order..<x.count {
            var sum: Int64 = 0
            for j in 0..<order { sum += coefficients[j] * x[i - 1 - j] }
            let r = x[i] - (sum >> Int64(shift))
            guard r > Int64(Int32.min), r <= Int64(Int32.max) else { return nil }
            residual.append(r)
        }
        return residual
    }

    private mutating func writeResidual(_ residual: [Int64], order: Int, n: Int, into w: inout BitWriter) {
        var maxOrder = 0
        while maxOrder < 8 && (n >> (maxOrder + 1)) << (maxOrder + 1) == n && (n >> (maxOrder + 1)) >= order {
            maxOrder += 1
        }
        let partitionOrder = Int.random(in: 0...maxOrder, using: &rng)
        var rice2 = Bool.random(using: &rng)
        let zigzag = residual.map { UInt64(bitPattern: ($0 << 1) ^ ($0 >> 63)) }
        // Rice parameters above 14 need Rice2.
        let partitionSize = n >> partitionOrder
        var parameters: [Int] = []
        var start = 0
        for p in 0..<(1 << partitionOrder) {
            let count = p == 0 ? partitionSize - order : partitionSize
            let part = zigzag[start..<(start + count)]
            let mean = part.isEmpty ? 0 : part.reduce(0, +) / UInt64(part.count)
            var k = 0
            while k < 30 && (UInt64(1) << UInt64(k + 1)) <= mean { k += 1 }
            parameters.append(k)
            start += count
        }
        if parameters.contains(where: { $0 > 14 }) { rice2 = true }
        w.write(rice2 ? 1 : 0, 2)
        w.write(UInt64(partitionOrder), 4)
        start = 0
        for p in 0..<(1 << partitionOrder) {
            let count = p == 0 ? partitionSize - order : partitionSize
            let values = residual[start..<(start + count)]
            var escapeBits = 0
            for v in values where v != 0 {
                escapeBits = max(escapeBits, 65 - (v < 0 ? ~v : v).leadingZeroBitCount)
            }
            if options.allowEscape && escapeBits <= 31 && Int.random(in: 0..<6, using: &rng) == 0 {
                w.write(rice2 ? 31 : 15, rice2 ? 5 : 4)
                w.write(UInt64(escapeBits), 5)
                if escapeBits > 0 { for v in values { w.writeSigned(v, escapeBits) } }
            } else {
                let k = parameters[p]
                w.write(UInt64(k), rice2 ? 5 : 4)
                for i in start..<(start + count) {
                    let u = zigzag[i]
                    w.unary(Int(u >> UInt64(k)))
                    w.write(u, k)
                }
            }
            start += count
        }
    }
}
