// FLAC frame decoding (RFC 9639 §9–§10): frame header, subframes, residuals,
// prediction, inter-channel decorrelation, CRC-8 and CRC-16.
//
// Everything on the per-sample path lives in this one file so the optimiser
// can inline it without whole-module optimisation (debug builds use -O but
// compile file by file).
//
// Frames are decoded from a byte window that may end before the frame does.
// The bit reader then supplies zero bits and `overran` reports it; the caller
// grows the window and decodes again, or ends the stream when the file ends
// there. Every loop that could consume zero bits forever (unary codes) checks
// for overrun itself. All arithmetic on decoded values wraps (&+, &-, &*) or
// is bounded first, so malformed input can never trap.

/// Why a frame could not be decoded from the bytes at hand.
enum FrameError: Error {
    /// The frame continues past the end of the bytes available.
    case overrun
    /// The frame breaks the format's rules (or fails its CRC-16).
    case malformed
}

/// Frame header limits from RFC 9639.
enum FLACLimits {
    static let maximumBlockSize = 65_535
    static let maximumChannels = 8
    static let bitsPerSample: ClosedRange<Int> = 4...32
    static let maximumLPCOrder = 32
}

struct FrameHeader {
    var variableBlockSize: Bool
    var blockSize: Int
    /// 0...10 as coded: 0–7 independent channels, 8 left/side, 9 side/right, 10 mid/side.
    var channelAssignment: Int
    var channelCount: Int
    /// From the header, or from STREAMINFO when the header defers to it.
    var bitsPerSample: Int
    /// Frame number (fixed block size) or first sample number (variable block size).
    var codedNumber: UInt64
    /// Header length in bytes, CRC-8 included.
    var length: Int
}

enum HeaderParse {
    case header(FrameHeader)
    case invalid
    /// The bytes end inside the header.
    case needMore
}

/// Parses and validates (CRC-8 included) a frame header at `p`, reading no further than `end`.
func parseFrameHeader(_ b: [UInt8], at p: Int, end: Int, streamBitsPerSample: Int) -> HeaderParse {
    guard p >= 0, end <= b.count, p < end else { return .needMore }
    guard end - p >= 6 else {
        // Reject early what cannot be a header even when it is cut short.
        if b[p] != 0xFF { return .invalid }
        if end - p >= 2 && b[p + 1] & 0xFE != 0xF8 { return .invalid }
        return .needMore
    }
    guard b[p] == 0xFF, b[p + 1] & 0xFE == 0xF8 else { return .invalid }
    let variable = b[p + 1] & 1 == 1
    let blockSizeCode = Int(b[p + 2] >> 4)
    let sampleRateCode = Int(b[p + 2] & 0x0F)
    let channelCode = Int(b[p + 3] >> 4)
    let sampleSizeCode = Int((b[p + 3] >> 1) & 7)
    guard blockSizeCode != 0, sampleRateCode != 15, channelCode <= 10,
          sampleSizeCode != 3, b[p + 3] & 1 == 0 else { return .invalid }

    // Coded number, UTF-8 style: up to 31 bits (6 bytes) for frame numbers,
    // 36 bits (7 bytes) for sample numbers.
    var i = p + 4
    let lead = b[i]
    i += 1
    var value: UInt64
    let continuation: Int
    switch lead {
    case 0x00...0x7F: value = UInt64(lead); continuation = 0
    case 0xC0...0xDF: value = UInt64(lead & 0x1F); continuation = 1
    case 0xE0...0xEF: value = UInt64(lead & 0x0F); continuation = 2
    case 0xF0...0xF7: value = UInt64(lead & 0x07); continuation = 3
    case 0xF8...0xFB: value = UInt64(lead & 0x03); continuation = 4
    case 0xFC...0xFD: value = UInt64(lead & 0x01); continuation = 5
    case 0xFE: value = 0; continuation = 6
    default: return .invalid
    }
    if !variable && continuation > 5 { return .invalid }
    guard end - i >= continuation else { return .needMore }
    for _ in 0..<continuation {
        let c = b[i]
        guard c & 0xC0 == 0x80 else { return .invalid }
        value = value << 6 | UInt64(c & 0x3F)
        i += 1
    }

    let blockSize: Int
    switch blockSizeCode {
    case 1: blockSize = 192
    case 2...5: blockSize = 576 << (blockSizeCode - 2)
    case 6:
        guard end - i >= 1 else { return .needMore }
        blockSize = Int(b[i]) + 1
        i += 1
    case 7:
        guard end - i >= 2 else { return .needMore }
        blockSize = (Int(b[i]) << 8 | Int(b[i + 1])) + 1
        i += 2
    default: blockSize = 256 << (blockSizeCode - 8)
    }
    guard blockSize <= FLACLimits.maximumBlockSize else { return .invalid }

    // Sample rate: only skipped (playback uses STREAMINFO's).
    switch sampleRateCode {
    case 12: i += 1
    case 13, 14: i += 2
    default: break
    }
    guard end - i >= 1 else { return .needMore }
    guard crc8(b, from: p, to: i) == b[i] else { return .invalid }
    i += 1

    let bitsPerSample: Int
    switch sampleSizeCode {
    case 0: bitsPerSample = streamBitsPerSample
    case 1: bitsPerSample = 8
    case 2: bitsPerSample = 12
    case 4: bitsPerSample = 16
    case 5: bitsPerSample = 20
    case 6: bitsPerSample = 24
    default: bitsPerSample = 32
    }
    return .header(FrameHeader(
        variableBlockSize: variable,
        blockSize: blockSize,
        channelAssignment: channelCode,
        channelCount: channelCode <= 7 ? channelCode + 1 : 2,
        bitsPerSample: bitsPerSample,
        codedNumber: value,
        length: i - p
    ))
}

/// Index of the first byte at or after `from` that starts a frame sync code
/// (0xFF followed by 0xF8 or 0xF9), looking at pairs that start before `to`.
func findSyncCode(_ b: [UInt8], from: Int, to: Int) -> Int? {
    var i = max(0, from)
    let last = min(to, b.count - 1)
    while i < last {
        if b[i] == 0xFF && b[i + 1] & 0xFE == 0xF8 { return i }
        i += 1
    }
    return nil
}

// MARK: - CRCs

/// CRC-8, polynomial x^8 + x^2 + x + 1, initial value 0 (frame headers).
let crc8Table: [UInt8] = (0..<256).map { n in
    var c = UInt8(n)
    for _ in 0..<8 { c = c & 0x80 != 0 ? (c << 1) ^ 0x07 : c << 1 }
    return c
}

/// CRC-16, polynomial x^16 + x^15 + x^2 + 1, initial value 0 (whole frames),
/// as eight tables for slicing by 8: table k (entries k*256..<(k+1)*256) is
/// the CRC of a byte followed by k zero bytes.
let crc16Tables: [UInt16] = {
    var t = [UInt16](repeating: 0, count: 8 * 256)
    for n in 0..<256 {
        var c = UInt16(n) << 8
        for _ in 0..<8 { c = c & 0x8000 != 0 ? (c << 1) ^ 0x8005 : c << 1 }
        t[n] = c
    }
    for k in 1..<8 {
        for n in 0..<256 {
            let previous = t[(k - 1) * 256 + n]
            t[k * 256 + n] = (previous << 8) ^ t[Int(previous >> 8)]
        }
    }
    return t
}()

func crc8(_ b: [UInt8], from: Int, to: Int) -> UInt8 {
    let table = crc8Table
    var crc: UInt8 = 0
    for i in from..<to { crc = table[Int(crc ^ b[i])] }
    return crc
}

func crc16(_ b: [UInt8], from: Int, to: Int) -> UInt16 {
    let t = crc16Tables
    var crc: UInt16 = 0
    var i = from
    while to - i >= 8 {
        let x0 = Int(UInt8(truncatingIfNeeded: crc >> 8) ^ b[i])
        let x1 = Int(UInt8(truncatingIfNeeded: crc) ^ b[i + 1])
        crc = t[7 * 256 + x0] ^ t[6 * 256 + x1] ^ t[5 * 256 + Int(b[i + 2])] ^ t[4 * 256 + Int(b[i + 3])]
            ^ t[3 * 256 + Int(b[i + 4])] ^ t[2 * 256 + Int(b[i + 5])] ^ t[256 + Int(b[i + 6])] ^ t[Int(b[i + 7])]
        i += 8
    }
    while i < to {
        crc = (crc << 8) ^ t[Int(UInt8(truncatingIfNeeded: crc >> 8) ^ b[i])]
        i += 1
    }
    return crc
}

// MARK: - Bit reader

/// MSB-first bit reader over `bytes[start..<end]`. Past `end` it supplies
/// zero bits; `overran` then says the reader went beyond the real data.
struct FLACBitReader {
    let bytes: [UInt8]
    let end: Int
    /// Next byte to load; may pass `end` (those bytes read as zero).
    var next: Int
    /// Buffered bits, left-aligned; bits below the top `count` are zero.
    var cache: UInt64 = 0
    var count: Int = 0

    init(_ bytes: [UInt8], start: Int, end: Int) {
        self.bytes = bytes
        self.end = min(end, bytes.count)
        self.next = start
    }

    /// Bits consumed, as a position from `bytes[0]`.
    var bitPosition: Int { next &* 8 &- count }
    var overran: Bool { bitPosition > end &* 8 }

    @inline(__always)
    mutating func refill() {
        while count <= 56 {
            if next < end { cache |= UInt64(bytes[next]) &<< UInt64(56 &- count) }
            next &+= 1
            count &+= 8
        }
    }

    /// Reads `n` (0...32) bits.
    @inline(__always)
    mutating func read(_ n: Int) -> UInt32 {
        if n == 0 { return 0 }
        if count < n { refill() }
        let v = UInt32(truncatingIfNeeded: cache &>> UInt64(64 &- n))
        cache = cache &<< UInt64(n)
        count &-= n
        return v
    }

    /// Reads an `n`-bit (1...33) two's-complement value.
    @inline(__always)
    mutating func readSigned(_ n: Int) -> Int64 {
        if n <= 32 {
            let v = UInt64(read(n))
            return Int64(bitPattern: v &<< UInt64(64 &- n)) &>> Int64(64 &- n)
        }
        let high = UInt64(read(n &- 32))
        let low = UInt64(read(32))
        let v = high &<< 32 | low
        return Int64(bitPattern: v &<< UInt64(64 &- n)) &>> Int64(64 &- n)
    }

    /// Skips to the next byte boundary (relative to `bytes[0]`; frames start on one).
    mutating func alignToByte() {
        let drop = count & 7
        cache = cache &<< UInt64(drop)
        count &-= drop
    }
}

// MARK: - Frame decoder

/// Decodes frames into per-channel Int64 buffers it owns and reuses.
struct FrameDecoder {
    /// Decoded samples, one buffer per channel, valid for `blockSize` samples
    /// after a successful `decode`.
    private(set) var channels: [[Int64]] = []
    private var coefficients = [Int64](repeating: 0, count: FLACLimits.maximumLPCOrder)

    /// Decodes the frame whose header (already parsed and checked) starts at
    /// `start` and returns the index just past its CRC-16.
    mutating func decode(_ bytes: [UInt8], start: Int, end: Int, header: FrameHeader) throws(FrameError) -> Int {
        let n = header.blockSize
        let channelCount = header.channelCount
        if channels.count < channelCount {
            channels.append(contentsOf: repeatElement([], count: channelCount - channels.count))
        }
        for c in 0..<channelCount where channels[c].count < n {
            channels[c] = [Int64](repeating: 0, count: max(n, 4_608))
        }

        var reader = FLACBitReader(bytes, start: start + header.length, end: end)
        for c in 0..<channelCount {
            // The side channel carries one extra bit.
            let side = (header.channelAssignment == 8 && c == 1)
                || (header.channelAssignment == 9 && c == 0)
                || (header.channelAssignment == 10 && c == 1)
            let bps = header.bitsPerSample + (side ? 1 : 0)
            var buffer: [Int64] = []
            swap(&buffer, &channels[c])
            do {
                try decodeSubframe(&reader, into: &buffer, count: n, bitsPerSample: bps)
            } catch {
                swap(&buffer, &channels[c])
                throw error
            }
            swap(&buffer, &channels[c])
        }
        reader.alignToByte()
        let storedCRC = UInt16(truncatingIfNeeded: reader.read(16))
        if reader.overran { throw .overrun }
        let frameEnd = reader.bitPosition >> 3
        guard crc16(bytes, from: start, to: frameEnd - 2) == storedCRC else { throw .malformed }

        if header.channelAssignment >= 8 { decorrelate(header.channelAssignment, count: n) }
        return frameEnd
    }

    private mutating func decorrelate(_ assignment: Int, count n: Int) {
        var a: [Int64] = []
        var b: [Int64] = []
        swap(&a, &channels[0])
        swap(&b, &channels[1])
        switch assignment {
        case 8:  // left, side: right = left - side
            for i in 0..<n { b[i] = a[i] &- b[i] }
        case 9:  // side, right: left = side + right
            for i in 0..<n { a[i] = a[i] &+ b[i] }
        default:  // mid, side
            for i in 0..<n {
                let side = b[i]
                let mid = (a[i] &<< 1) | (side & 1)
                a[i] = (mid &+ side) >> 1
                b[i] = (mid &- side) >> 1
            }
        }
        swap(&a, &channels[0])
        swap(&b, &channels[1])
    }

    private mutating func decodeSubframe(
        _ r: inout FLACBitReader, into s: inout [Int64], count n: Int, bitsPerSample: Int
    ) throws(FrameError) {
        guard r.read(1) == 0 else { throw .malformed }
        let type = Int(r.read(6))
        var wasted = 0
        if r.read(1) == 1 {
            wasted = 1
            while r.read(1) == 0 {
                wasted += 1
                if wasted >= bitsPerSample { throw .malformed }
            }
        }
        guard wasted < bitsPerSample else { throw .malformed }
        let bps = bitsPerSample - wasted

        switch type {
        case 0:  // CONSTANT
            let v = r.readSigned(bps)
            for i in 0..<n { s[i] = v }
        case 1:  // VERBATIM
            for i in 0..<n { s[i] = r.readSigned(bps) }
        case 8...12:  // FIXED, orders 0–4
            let order = type - 8
            guard order <= n else { throw .malformed }
            for i in 0..<order { s[i] = r.readSigned(bps) }
            try decodeResidual(&r, into: &s, count: n, order: order)
            fixedPredict(&s, count: n, order: order)
        case 32...63:  // LPC, orders 1–32
            let order = type - 31
            guard order <= n else { throw .malformed }
            for i in 0..<order { s[i] = r.readSigned(bps) }
            let precision = Int(r.read(4)) + 1
            guard precision <= 15 else { throw .malformed }
            let shift = r.readSigned(5)
            guard shift >= 0 else { throw .malformed }
            for j in 0..<order { coefficients[j] = r.readSigned(precision) }
            try decodeResidual(&r, into: &s, count: n, order: order)
            lpcPredict(&s, count: n, order: order, shift: Int(shift))
        default:
            throw .malformed
        }
        if r.overran { throw .overrun }
        if wasted > 0 {
            for i in 0..<n { s[i] = s[i] &<< Int64(wasted) }
        }
    }

    /// Decodes partitioned Rice / Rice2 residuals into `s[order..<n]`.
    private func decodeResidual(
        _ r: inout FLACBitReader, into s: inout [Int64], count n: Int, order: Int
    ) throws(FrameError) {
        let method = r.read(2)
        guard method <= 1 else { throw .malformed }
        let parameterBits = method == 0 ? 4 : 5
        let escape: UInt32 = method == 0 ? 15 : 31
        let partitionOrder = Int(r.read(4))
        let partitionSize = n >> partitionOrder
        guard partitionSize << partitionOrder == n, partitionSize >= order else { throw .malformed }

        var i = order
        for partition in 0..<(1 << partitionOrder) {
            let end = i + (partition == 0 ? partitionSize - order : partitionSize)
            let k = r.read(parameterBits)
            if k == escape {
                let bits = Int(r.read(5))
                if bits == 0 {
                    while i < end { s[i] = 0; i += 1 }
                } else {
                    while i < end { s[i] = r.readSigned(bits); i += 1 }
                }
            } else {
                try decodeRice(&r, into: &s, from: i, to: end, k: Int(k))
                i = end
            }
            if r.overran { throw .overrun }
        }
    }

    @inline(__always)
    private func decodeRice(
        _ r: inout FLACBitReader, into s: inout [Int64], from: Int, to: Int, k: Int
    ) throws(FrameError) {
        // A residual must fit in 32 bits: the quotient is bounded so q << k does.
        let maxQuotient = UInt64(UInt32.max) >> UInt64(k)
        var x = s.mutableSpan
        var cache = r.cache
        var count = r.count
        var i = from
        while i < to {
            if count < 32 {
                r.cache = cache; r.count = count
                r.refill()
                cache = r.cache; count = r.count
            }
            // Unary quotient: zeros up to a one bit.
            var q: UInt64 = 0
            var zeros = cache.leadingZeroBitCount
            while zeros >= count {
                q &+= UInt64(count)
                if q > maxQuotient || r.next > r.end { r.cache = 0; r.count = 0; throw q > maxQuotient ? .malformed : .overrun }
                r.cache = 0; r.count = 0
                r.refill()
                cache = r.cache; count = r.count
                zeros = cache.leadingZeroBitCount
            }
            q &+= UInt64(zeros)
            guard q <= maxQuotient else { throw .malformed }
            // zeros < count <= 64, so both shifts are in range.
            cache = (cache &<< UInt64(zeros)) &<< 1
            count &-= zeros &+ 1
            var u = q &<< UInt64(k)
            if k > 0 {
                if count < k {
                    r.cache = cache; r.count = count
                    r.refill()
                    cache = r.cache; count = r.count
                }
                u |= cache &>> UInt64(64 &- k)
                cache = cache &<< UInt64(k)
                count &-= k
            }
            x[i] = Int64(bitPattern: u &>> 1) ^ (0 &- Int64(bitPattern: u & 1))
            i &+= 1
        }
        r.cache = cache
        r.count = count
    }

    private func fixedPredict(_ s: inout [Int64], count n: Int, order: Int) {
        switch order {
        case 1:
            for i in 1..<max(1, n) { s[i] = s[i] &+ s[i - 1] }
        case 2:
            for i in 2..<max(2, n) { s[i] = s[i] &+ 2 &* s[i - 1] &- s[i - 2] }
        case 3:
            for i in 3..<max(3, n) { s[i] = s[i] &+ 3 &* (s[i - 1] &- s[i - 2]) &+ s[i - 3] }
        case 4:
            for i in 4..<max(4, n) {
                s[i] = s[i] &+ 4 &* (s[i - 1] &+ s[i - 3]) &- 6 &* s[i - 2] &- s[i - 4]
            }
        default:
            break
        }
    }

    private func lpcPredict(_ s: inout [Int64], count n: Int, order: Int, shift: Int) {
        let c = coefficients.span
        let sh = Int64(shift)
        guard order < n, n <= s.count else { return }
        var x = s.mutableSpan
        for i in order..<n {
            var sum: Int64 = 0
            for j in 0..<order { sum = sum &+ c[j] &* x[i - 1 - j] }
            x[i] = x[i] &+ (sum >> sh)
        }
    }
}
