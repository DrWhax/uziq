// AIFF and AIFF-C:
//
//   file  := "FORM" size:u32be ("AIFF" | "AIFC") chunk*
//   chunk := id:4 size:u32be body[size] pad[size & 1]          (some writers omit the pad byte)
//   COMM  := channels:i16 frames:u32 sampleSize:i16 sampleRate:80-bit IEEE extended
//            [AIFC: compressionType:4 compressionName:pstring]
//   SSND  := offset:u32 blockSize:u32 pad[offset] sample frames (interleaved)
//
// Supported: AIFF big-endian integers of 1–32 bits (narrower samples left-justified in whole
// bytes); AIFC 'NONE'/'twos' (big-endian), 'sowt' (little-endian), 'in24'/'in32',
// '23ni'/'42ni', 'raw ' (8-bit offset binary), 'fl32'/'FL32' and 'fl64'/'FL64' (big-endian
// floats). Others (µ-law, A-law, IMA4, …) are `.unsupported`. The length is the smaller of
// COMM's frame count and the frames SSND holds.

public import AudioCodecAPI

public enum AIFFFormatDecoder: AudioFormatDecoder {
    public static func matches(prefix: [UInt8]) -> Bool {
        guard prefix.count >= 12 else { return false }
        return tag(prefix, 0) == "FORM" && ["AIFF", "AIFC"].contains(tag(prefix, 8))
    }

    public static func open(_ source: any ByteSource) throws(AudioCodecError) -> any AudioDecoder {
        try PCMDecoder(source: source, layout: try layout(source))
    }

    struct Common {
        var channels: Int
        var frames: Int
        var sampleSize: Int
        var rate: Int
        var compression: String
    }

    static func layout(_ source: any ByteSource) throws(AudioCodecError) -> PCMLayout {
        let r = ChunkReader(source: source)
        let length = r.length
        let head = try r.bytes(0, 12)
        guard matches(prefix: head) else { throw .unsupported("not an AIFF file") }
        let aifc = tag(head, 8) == "AIFC"
        var comm: Common?
        var ssnd: (offset: Int, size: Int)?
        var offset = 12
        var chunks = 0
        while offset + 8 <= length && chunks < 10_000 {
            chunks += 1
            let h = try r.bytes(offset, 8)
            guard h.count == 8 else { break }
            let id = tag(h, 0)
            let size = be32(h, 4)
            let body = offset + 8
            var next = size
            switch id {
            case "COMM":
                guard size >= (aifc ? 22 : 18) else { throw .malformed("COMM chunk of \(size) bytes") }
                let b = try r.bytes(body, min(size, 22))
                guard b.count >= (aifc ? 22 : 18) else { throw .malformed("truncated COMM chunk") }
                let channels = Int(Int16(truncatingIfNeeded: be16(b, 0)))
                let sampleSize = Int(Int16(truncatingIfNeeded: be16(b, 6)))
                guard let rate = extendedToInt(Array(b[8 ..< 18])) else { throw .malformed("sample rate") }
                comm = Common(channels: channels, frames: be32(b, 2), sampleSize: sampleSize, rate: rate,
                              compression: aifc ? tag(b, 18) : "NONE")
            case "SSND":
                let b = try r.bytes(body, 8)
                guard size >= 8, b.count == 8 else { throw .malformed("SSND chunk of \(size) bytes") }
                let dataOffset = be32(b, 0)
                var dataSize = size - 8 - dataOffset
                if size == 0xFFFF_FFFF { dataSize = length - body - 8 - dataOffset }   // streamed
                guard dataSize >= 0 else { throw .malformed("SSND offset \(dataOffset) past its \(size) bytes") }
                let start = body + 8 + dataOffset
                ssnd = (start, max(0, min(dataSize, length - start)))
                if size == 0xFFFF_FFFF { next = length - body }
            default:
                break
            }
            if comm != nil && ssnd != nil { break }
            offset = try r.next(after: body, size: next)
        }
        guard let comm else { throw .malformed("no COMM chunk") }
        guard (1...AudioCodecLimits.maximumChannels).contains(comm.channels) else { throw .unsupported("\(comm.channels) channels") }
        let format: PCMSampleFormat
        let bits: Int
        switch comm.compression {
        case "NONE", "twos", "sowt":
            guard (1...32).contains(comm.sampleSize) else { throw .unsupported("\(comm.sampleSize)-bit samples") }
            format = .signed(bytes: (comm.sampleSize + 7) / 8, bigEndian: comm.compression != "sowt")
            bits = comm.sampleSize
        case "in24": format = .signed(bytes: 3, bigEndian: true); bits = 24
        case "in32": format = .signed(bytes: 4, bigEndian: true); bits = 32
        case "23ni": format = .signed(bytes: 3, bigEndian: false); bits = 24
        case "42ni": format = .signed(bytes: 4, bigEndian: false); bits = 32
        case "raw ":
            guard comm.sampleSize == 8 else { throw .unsupported("'raw ' with \(comm.sampleSize)-bit samples") }
            format = .unsigned8; bits = 8
        case "fl32", "FL32": format = .float32(bigEndian: true); bits = 32
        case "fl64", "FL64": format = .float64(bigEndian: true); bits = 64
        default: throw .unsupported("AIFC compression '\(comm.compression)'")
        }
        // A COMM without sound data is a file of no frames.
        let available = ssnd.map { $0.size / (format.bytes * comm.channels) } ?? 0
        let layout = PCMLayout(format: format, channels: comm.channels, sampleRate: comm.rate, bitsPerSample: bits,
                               dataOffset: ssnd?.offset ?? 0, frameCount: min(max(0, comm.frames), available))
        try layout.validate()
        return layout
    }

    /// 80-bit IEEE 754 extended (sign:1 exponent:15 mantissa:64 with an explicit integer bit)
    /// → the nearest integer; nil when negative or not between 1 and 2^40.
    static func extendedToInt(_ b: [UInt8]) -> Int? {
        guard b.count == 10, b[0] & 0x80 == 0 else { return nil }
        let exponent = Int(b[0] & 0x7F) << 8 | Int(b[1])
        var mantissa: UInt64 = 0
        for i in 2..<10 { mantissa = mantissa << 8 | UInt64(b[i]) }
        // value = mantissa · 2^(exponent − 16383 − 63)
        let shift = 16383 + 63 - exponent
        guard mantissa != 0, shift > 23, shift < 64 else { return nil }
        let integer = mantissa >> UInt64(shift)
        let half = (mantissa >> UInt64(shift - 1)) & 1
        return Int(integer + half)
    }
}
