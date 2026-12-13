// Uncompressed PCM, shared by WAV and AIFF: the sample data is read from the ByteSource in
// bounded chunks as it is played (a WAV may be gigabytes), never the whole file.
//
// Integers are scaled by 2^(container bits − 1): s / 32768 for 16-bit, s / 2^23 for 24-bit,
// s / 2^31 for 32-bit, (s − 128) / 128 for unsigned 8-bit; samples narrower than their
// container (20 bits in 24, 24 in 32) are left-justified, so the same scale applies. This is
// what AudioToolbox's converter produces for Float32 output, bit for bit. Floats pass
// through (64-bit rounded to 32); NaN and infinity become 0. Float values outside [-1, 1]
// are kept as they are (as AudioToolbox does).

public import AudioCodecAPI

enum PCMSampleFormat: Equatable {
    /// Two's complement integers of `bytes` (1…4) bytes.
    case signed(bytes: Int, bigEndian: Bool)
    /// 8-bit offset binary (WAV 8-bit, AIFC 'raw ').
    case unsigned8
    case float32(bigEndian: Bool)
    case float64(bigEndian: Bool)

    var bytes: Int {
        switch self {
        case .signed(let b, _): b
        case .unsigned8: 1
        case .float32: 4
        case .float64: 8
        }
    }
}

struct PCMLayout {
    var format: PCMSampleFormat
    var channels: Int
    var sampleRate: Int
    /// Significant bits per sample (as the file states them).
    var bitsPerSample: Int
    /// File offset of the first sample frame.
    var dataOffset: Int
    var frameCount: Int

    var frameBytes: Int { format.bytes * channels }

    func validate() throws(AudioCodecError) {
        guard (1...AudioCodecLimits.maximumChannels).contains(channels) else { throw .unsupported("\(channels) channels") }
        guard AudioCodecLimits.sampleRates.contains(sampleRate) else { throw .unsupported("sample rate \(sampleRate)") }
        guard dataOffset >= 0, frameCount >= 0 else { throw .malformed("data range") }
    }
}

final class PCMDecoder: AudioDecoder {
    let source: any ByteSource
    let layout: PCMLayout
    let info: AudioStreamInfo
    private var position = 0

    /// Most bytes one `read` fetches from the source.
    static let maxReadBytes = 1 << 20

    init(source: any ByteSource, layout: PCMLayout) throws(AudioCodecError) {
        try layout.validate()
        self.source = source
        self.layout = layout
        info = AudioStreamInfo(codec: "PCM", sampleRate: layout.sampleRate, channels: layout.channels,
                               bitsPerSample: layout.bitsPerSample, totalFrames: Int64(layout.frameCount),
                               bitrate: layout.sampleRate * layout.channels * layout.format.bytes * 8)
    }

    func read(maxFrames: Int) throws(AudioCodecError) -> [[Float]] {
        let frameBytes = layout.frameBytes
        let n = min(max(0, maxFrames), Self.maxReadBytes / frameBytes, layout.frameCount - position)
        guard n > 0 else { return [] }
        let bytes = try source.read(at: layout.dataOffset + position * frameBytes, count: n * frameBytes)
        let frames = min(n, bytes.count / frameBytes)
        guard frames > 0 else { return [] }    // the file is shorter than its header said
        let out = Self.convert(bytes, frames: frames, channels: layout.channels, format: layout.format)
        position += frames
        return out
    }

    func seek(toFrame frame: Int64) throws(AudioCodecError) {
        position = Int(max(0, min(frame, Int64(layout.frameCount))))
    }

    static func convert(_ b: [UInt8], frames: Int, channels: Int, format: PCMSampleFormat) -> [[Float]] {
        var out: [[Float]] = []
        out.reserveCapacity(channels)
        let size = format.bytes
        for c in 0..<channels {
            var p = c * size
            let step = channels * size
            var ch = [Float](repeating: 0, count: frames)
            switch format {
            case .unsigned8:
                for i in 0..<frames { ch[i] = (Float(b[p]) - 128) * (1 / 128); p += step }
            case .signed(1, _):
                for i in 0..<frames { ch[i] = Float(Int8(bitPattern: b[p])) * (1 / 128); p += step }
            case .signed(2, let be):
                for i in 0..<frames {
                    let u = be ? UInt16(b[p]) << 8 | UInt16(b[p + 1]) : UInt16(b[p + 1]) << 8 | UInt16(b[p])
                    ch[i] = Float(Int16(bitPattern: u)) * (1 / 32768)
                    p += step
                }
            case .signed(3, let be):
                for i in 0..<frames {
                    let u = be ? UInt32(b[p]) << 24 | UInt32(b[p + 1]) << 16 | UInt32(b[p + 2]) << 8
                               : UInt32(b[p + 2]) << 24 | UInt32(b[p + 1]) << 16 | UInt32(b[p]) << 8
                    ch[i] = Float(Int32(bitPattern: u) >> 8) * (1 / 8_388_608)
                    p += step
                }
            case .signed(_, let be):
                for i in 0..<frames {
                    let u = be ? UInt32(b[p]) << 24 | UInt32(b[p + 1]) << 16 | UInt32(b[p + 2]) << 8 | UInt32(b[p + 3])
                               : UInt32(b[p + 3]) << 24 | UInt32(b[p + 2]) << 16 | UInt32(b[p + 1]) << 8 | UInt32(b[p])
                    ch[i] = Float(Int32(bitPattern: u)) * (1 / 2_147_483_648)
                    p += step
                }
            case .float32(let be):
                for i in 0..<frames {
                    let u = be ? UInt32(b[p]) << 24 | UInt32(b[p + 1]) << 16 | UInt32(b[p + 2]) << 8 | UInt32(b[p + 3])
                               : UInt32(b[p + 3]) << 24 | UInt32(b[p + 2]) << 16 | UInt32(b[p + 1]) << 8 | UInt32(b[p])
                    let v = Float(bitPattern: u)
                    ch[i] = v.isFinite ? v : 0
                    p += step
                }
            case .float64(let be):
                for i in 0..<frames {
                    var u: UInt64 = 0
                    for k in 0..<8 { u = u << 8 | UInt64(b[p + (be ? k : 7 - k)]) }
                    let v = Float(Double(bitPattern: u))
                    ch[i] = v.isFinite ? v : 0
                    p += step
                }
            }
            out.append(ch)
        }
        return out
    }
}

/// Chunk headers and bodies read from the source with every offset checked.
struct ChunkReader {
    let source: any ByteSource
    var length: Int { source.length }

    /// `count` bytes at `offset`, or fewer at the end of the file.
    func bytes(_ offset: Int, _ count: Int) throws(AudioCodecError) -> [UInt8] {
        guard offset >= 0, offset < length, count > 0 else { return [] }
        return try source.read(at: offset, count: min(count, length - offset))
    }

    /// Four printable ASCII characters (a plausible chunk id).
    static func isChunkID(_ b: ArraySlice<UInt8>) -> Bool {
        b.count == 4 && b.allSatisfy { (0x20...0x7E).contains($0) }
    }

    /// The offset of the chunk after one whose body is [body, body + size): chunks are padded
    /// to an even size, but some writers leave the pad byte out, so an odd-sized chunk is
    /// followed by whichever position holds a plausible chunk id (the padded one first).
    func next(after body: Int, size: Int) throws(AudioCodecError) -> Int {
        let end = body + size
        guard size & 1 == 1 else { return end }
        let b = try bytes(end, 5)
        if b.count >= 5 && Self.isChunkID(b[1 ..< 5]) { return end + 1 }
        if b.count >= 4 && Self.isChunkID(b[0 ..< 4]) { return end }
        return end + 1
    }
}

func le16(_ b: [UInt8], _ i: Int) -> Int { Int(b[i]) | Int(b[i + 1]) << 8 }
func le32(_ b: [UInt8], _ i: Int) -> Int { Int(b[i]) | Int(b[i + 1]) << 8 | Int(b[i + 2]) << 16 | Int(b[i + 3]) << 24 }
func le64(_ b: [UInt8], _ i: Int) -> UInt64 {
    var v: UInt64 = 0
    for k in (0..<8).reversed() { v = v << 8 | UInt64(b[i + k]) }
    return v
}
func be16(_ b: [UInt8], _ i: Int) -> Int { Int(b[i]) << 8 | Int(b[i + 1]) }
func be32(_ b: [UInt8], _ i: Int) -> Int { Int(b[i]) << 24 | Int(b[i + 1]) << 16 | Int(b[i + 2]) << 8 | Int(b[i + 3]) }
func tag(_ b: [UInt8], _ i: Int) -> String {
    guard i >= 0, i + 4 <= b.count else { return "" }
    return String(decoding: b[i ..< i + 4], as: UTF8.self)
}
