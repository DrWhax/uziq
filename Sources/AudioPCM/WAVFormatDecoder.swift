// WAV (RIFF/WAVE, and RF64/BW64 for files over 4 GB):
//
//   file  := ("RIFF" | "RF64" | "BW64") size:u32le "WAVE" chunk*
//   chunk := id:4 size:u32le body[size] pad[size & 1]       (some writers omit the pad byte)
//   ds64  := riffSize:u64 dataSize:u64 sampleCount:u64 …    (RF64/BW64: first chunk; sizes of
//                                                            0xFFFFFFFF in RIFF/data defer to it)
//   fmt   := formatTag:u16 channels:u16 sampleRate:u32 byteRate:u32 blockAlign:u16 bits:u16
//            [cbSize:u16 [validBits:u16 channelMask:u32 subFormat:GUID]]   (formatTag 0xFFFE)
//   data  := sample frames (interleaved, little-endian)
//
// Supported: PCM (format 1, or EXTENSIBLE with the PCM GUID) of 8 (unsigned) to 32 bits
// (signed), IEEE float (3, or the float GUID) of 32 or 64 bits; 1–8 channels. A data size of
// 0 or 0xFFFFFFFF (a WAV written while streaming) means "to the end of the file"; a data
// chunk running past the end is cut there; anything after the data chunk is ignored.
// Everything else (ADPCM, µ-law, A-law, MP3-in-WAV, …) is `.unsupported`.

public import AudioCodecAPI

public enum WAVFormatDecoder: AudioFormatDecoder {
    public static func matches(prefix: [UInt8]) -> Bool {
        guard prefix.count >= 12 else { return false }
        return ["RIFF", "RF64", "BW64"].contains(tag(prefix, 0)) && tag(prefix, 8) == "WAVE"
    }

    public static func open(_ source: any ByteSource) throws(AudioCodecError) -> any AudioDecoder {
        try PCMDecoder(source: source, layout: try layout(source))
    }

    /// GUID tail shared by KSDATAFORMAT_SUBTYPE_PCM / _IEEE_FLOAT (after the 16-bit format code).
    static let guidTail: [UInt8] = [0x00, 0x00, 0x00, 0x00, 0x10, 0x00, 0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71]

    static func layout(_ source: any ByteSource) throws(AudioCodecError) -> PCMLayout {
        let r = ChunkReader(source: source)
        let length = r.length
        let head = try r.bytes(0, 12)
        guard matches(prefix: head) else { throw .unsupported("not a RIFF/WAVE file") }
        let large = tag(head, 0) != "RIFF"
        var ds64DataSize: UInt64?
        var fmt: (format: PCMSampleFormat, channels: Int, rate: Int, bits: Int)?
        var data: (offset: Int, size: Int)?
        var offset = 12
        var chunks = 0
        while offset + 8 <= length && chunks < 10_000 {
            chunks += 1
            let h = try r.bytes(offset, 8)
            guard h.count == 8 else { break }
            let id = tag(h, 0)
            let size = le32(h, 4)
            let body = offset + 8
            switch id {
            case "ds64" where large:
                let b = try r.bytes(body, min(size, 28))
                guard b.count >= 24 else { throw .malformed("ds64 chunk of \(size) bytes") }
                ds64DataSize = le64(b, 8)
            case "fmt ":
                guard size >= 16 else { throw .malformed("fmt chunk of \(size) bytes") }
                let b = try r.bytes(body, min(size, 64))
                guard b.count >= 16 else { throw .malformed("truncated fmt chunk") }
                fmt = try parseFmt(b)
            case "data":
                var dataSize = size
                if size == 0xFFFF_FFFF, large, let d = ds64DataSize {
                    dataSize = d > UInt64(length) ? length : Int(d)
                } else if size == 0 || size == 0xFFFF_FFFF {
                    dataSize = length - body      // streamed: the rest of the file
                }
                data = (body, max(0, min(dataSize, length - body)))
                if size == 0 || size == 0xFFFF_FFFF { offset = length; continue }
            default:
                break
            }
            if fmt != nil && data != nil { break }
            offset = try r.next(after: body, size: id == "data" ? (data?.size ?? size) : size)
        }
        guard let fmt else { throw .malformed("no fmt chunk") }
        guard let data else { throw .malformed("no data chunk") }
        let layout = PCMLayout(format: fmt.format, channels: fmt.channels, sampleRate: fmt.rate, bitsPerSample: fmt.bits,
                               dataOffset: data.offset, frameCount: data.size / (fmt.format.bytes * fmt.channels))
        try layout.validate()
        return layout
    }

    static func parseFmt(_ b: [UInt8]) throws(AudioCodecError) -> (format: PCMSampleFormat, channels: Int, rate: Int, bits: Int) {
        var formatTag = le16(b, 0)
        let channels = le16(b, 2)
        let rate = le32(b, 4)
        let blockAlign = le16(b, 12)
        let container = le16(b, 14)
        var bits = container
        if formatTag == 0xFFFE {
            guard b.count >= 40, le16(b, 16) >= 22 else { throw .malformed("WAVE_FORMAT_EXTENSIBLE without its extension") }
            let valid = le16(b, 18)
            guard Array(b[26 ..< 40]) == guidTail else { throw .unsupported("WAVE_FORMAT_EXTENSIBLE subformat") }
            formatTag = le16(b, 24)
            if valid > 0 {
                guard valid <= container else { throw .malformed("\(valid) valid bits in \(container)") }
                bits = valid
            }
        }
        guard (1...AudioCodecLimits.maximumChannels).contains(channels) else { throw .unsupported("\(channels) channels") }
        let format: PCMSampleFormat
        switch (formatTag, container) {
        case (1, 1...8): format = .unsigned8
        case (1, 9...32): format = .signed(bytes: (container + 7) / 8, bigEndian: false)
        case (3, 32): format = .float32(bigEndian: false)
        case (3, 64): format = .float64(bigEndian: false)
        case (1, _), (3, _): throw .unsupported("\(container)-bit samples in format \(formatTag)")
        default: throw .unsupported("WAV format 0x\(String(formatTag, radix: 16))")
        }
        guard blockAlign == format.bytes * channels else {
            throw .unsupported("block align \(blockAlign) for \(channels) × \(format.bytes) bytes")
        }
        return (format, channels, rate, bits)
    }
}
