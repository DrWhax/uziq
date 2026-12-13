import AudioCodecAPI
import AudioFLAC
import AudioToolbox
import Foundation
import XCTest

// MARK: - Byte sources

/// Streams a file from disk and records how it is read.
final class FileByteSource: ByteSource {
    private let handle: FileHandle
    let length: Int
    private(set) var largestRead = 0
    private(set) var bytesRead = 0

    init(url: URL) throws {
        handle = try FileHandle(forReadingFrom: url)
        length = Int(try handle.seekToEnd())
    }

    deinit { try? handle.close() }

    func read(at offset: Int, count: Int) throws(AudioCodecError) -> [UInt8] {
        guard offset >= 0, count >= 0 else { throw .io("negative offset or count") }
        guard offset < length, count > 0 else { return [] }
        largestRead = max(largestRead, count)
        do {
            try handle.seek(toOffset: UInt64(offset))
            let data = try handle.read(upToCount: min(count, length - offset)) ?? Data()
            bytesRead += data.count
            return [UInt8](data)
        } catch {
            throw .io("\(error)")
        }
    }
}

/// An in-memory source that records the largest read.
final class CountingByteSource: ByteSource {
    private let bytes: [UInt8]
    private(set) var largestRead = 0
    private(set) var reads = 0
    init(_ bytes: [UInt8]) { self.bytes = bytes }
    var length: Int { bytes.count }
    func read(at offset: Int, count: Int) throws(AudioCodecError) -> [UInt8] {
        guard offset >= 0, count >= 0 else { throw .io("negative offset or count") }
        reads += 1
        largestRead = max(largestRead, count)
        guard offset < bytes.count, count > 0 else { return [] }
        return Array(bytes[offset..<min(bytes.count, offset + count)])
    }
}

// MARK: - PCM synthesis

/// Deterministic generator (SplitMix64).
struct SeededRandom: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

enum Signal: CaseIterable {
    case sine, chirp, noise, silence, fullScale, quiet, mixed
}

/// `channels` arrays of `frames` samples within the range of `bits`.
func synthesize(_ signal: Signal, frames: Int, channels: Int, bits: Int, sampleRate: Int, seed: UInt64) -> [[Int32]] {
    var rng = SeededRandom(seed: seed)
    let maxValue = Double((Int64(1) << (bits - 1)) - 1)
    let minValue = -maxValue - 1
    return (0..<channels).map { c in
        let freq = 220.0 * Double(c + 1) * 1.37
        return (0..<frames).map { i -> Int32 in
            let t = Double(i) / Double(sampleRate)
            let v: Double
            switch signal {
            case .sine: v = 0.8 * maxValue * sin(2 * .pi * freq * t)
            case .chirp: v = 0.6 * maxValue * sin(2 * .pi * (100 + 4_000 * t) * t)
            case .noise: v = Double.random(in: minValue...maxValue, using: &rng)
            case .silence: v = 0
            case .fullScale: v = (i / 37) % 2 == 0 ? maxValue : minValue
            case .quiet: v = Double(Int.random(in: -3...3, using: &rng))
            case .mixed:
                let s = 0.5 * maxValue * sin(2 * .pi * freq * t)
                v = s + Double.random(in: -0.1...0.1, using: &rng) * maxValue
            }
            return Int32(max(minValue, min(maxValue, v.rounded())))
        }
    }
}

func writeWAV(_ channels: [[Int32]], bits: Int, sampleRate: Int, to url: URL) throws {
    let channelCount = channels.count
    let frames = channels.first?.count ?? 0
    let bytesPerSample = (bits + 7) / 8
    var data = Data()
    func u16(_ v: Int) { data.append(UInt8(v & 0xFF)); data.append(UInt8((v >> 8) & 0xFF)) }
    func u32(_ v: Int) { for s in stride(from: 0, to: 32, by: 8) { data.append(UInt8((v >> s) & 0xFF)) } }
    let dataSize = frames * channelCount * bytesPerSample
    let extensible = channelCount > 2
    data.append(contentsOf: Array("RIFF".utf8)); u32(4 + (extensible ? 48 : 24) + 8 + dataSize)
    data.append(contentsOf: Array("WAVE".utf8))
    data.append(contentsOf: Array("fmt ".utf8)); u32(extensible ? 40 : 16)
    u16(extensible ? 0xFFFE : 1); u16(channelCount); u32(sampleRate)
    u32(sampleRate * channelCount * bytesPerSample); u16(channelCount * bytesPerSample); u16(bytesPerSample * 8)
    if extensible {
        u16(22); u16(bits)
        let masks = [0x4, 0x3, 0x7, 0x33, 0x37, 0x3F, 0x13F, 0x63F]
        u32(masks[channelCount - 1])
        // KSDATAFORMAT_SUBTYPE_PCM
        data.append(contentsOf: [0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10, 0x00, 0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71])
    }
    data.append(contentsOf: Array("data".utf8)); u32(dataSize)
    data.reserveCapacity(data.count + dataSize)
    for i in 0..<frames {
        for c in 0..<channelCount {
            let v = Int(channels[c][i])
            if bytesPerSample == 1 {
                data.append(UInt8(v + 128))
            } else {
                for b in 0..<bytesPerSample { data.append(UInt8(truncatingIfNeeded: v >> (8 * b))) }
            }
        }
    }
    try data.write(to: url)
}

// MARK: - External encoders

@discardableResult
func runTool(_ executable: String, _ arguments: [String]) throws -> Int32 {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    return process.terminationStatus
}

let ffmpegPath: String? = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first {
    FileManager.default.isExecutableFile(atPath: $0)
}
let flacPath: String? = ["/opt/homebrew/bin/flac", "/usr/local/bin/flac"].first {
    FileManager.default.isExecutableFile(atPath: $0)
}

func makeTemporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("AudioFLACTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

// MARK: - Decoding

/// Reads a decoder to the end in chunks of `chunk` frames.
func decodeAll(_ decoder: any AudioDecoder, chunk: Int = 4_096) throws -> [[Float]] {
    var out = [[Float]](repeating: [], count: decoder.info.channels)
    while true {
        let part = try decoder.read(maxFrames: chunk)
        guard let first = part.first, !first.isEmpty else { break }
        XCTAssertEqual(part.count, decoder.info.channels)
        XCTAssertLessThanOrEqual(first.count, chunk)
        for c in 0..<part.count {
            XCTAssertEqual(part[c].count, first.count)
            out[c].append(contentsOf: part[c])
        }
    }
    return out
}

func decodeFile(_ url: URL) throws -> (info: AudioStreamInfo, samples: [[Float]]) {
    let decoder = try FLACFormatDecoder.open(FileByteSource(url: url))
    return (decoder.info, try decodeAll(decoder))
}

/// Integer PCM as the decoder should output it.
func expectedFloats(_ pcm: [[Int32]], bits: Int) -> [[Float]] {
    let scale = Float(sign: .plus, exponent: -(bits - 1), significand: 1)
    return pcm.map { $0.map { Float($0) * scale } }
}

/// Index of the first sample where the two differ bit for bit, or nil.
func firstMismatch(_ a: [[Float]], _ b: [[Float]]) -> (channel: Int, index: Int)? {
    guard a.count == b.count else { return (-1, -1) }
    for c in 0..<a.count {
        if a[c].count != b[c].count { return (c, min(a[c].count, b[c].count)) }
        for i in 0..<a[c].count where a[c][i].bitPattern != b[c][i].bitPattern { return (c, i) }
    }
    return nil
}

// MARK: - AudioToolbox oracle

/// Apple's decoder through ExtAudioFile, to Float32 non-interleaved.
@safe final class AppleDecoder {
    private var file: ExtAudioFileRef?
    let channels: Int
    let sampleRate: Double
    let lengthFrames: Int64
    private let chunk = 16_384
    private var storage: [Float] = []

    init(url: URL) throws {
        var ref: ExtAudioFileRef?
        var status = unsafe ExtAudioFileOpenURL(url as CFURL, &ref)
        guard status == noErr, let ref = unsafe ref else { throw NSError(domain: "ExtAudioFileOpenURL", code: Int(status)) }
        unsafe file = ref
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        status = unsafe ExtAudioFileGetProperty(ref, kExtAudioFileProperty_FileDataFormat, &size, &format)
        guard status == noErr else { throw NSError(domain: "FileDataFormat", code: Int(status)) }
        channels = Int(format.mChannelsPerFrame)
        sampleRate = format.mSampleRate
        var client = AudioStreamBasicDescription(
            mSampleRate: format.mSampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0
        )
        status = unsafe ExtAudioFileSetProperty(
            ref, kExtAudioFileProperty_ClientDataFormat,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &client)
        guard status == noErr else { throw NSError(domain: "ClientDataFormat", code: Int(status)) }
        var length: Int64 = 0
        size = UInt32(MemoryLayout<Int64>.size)
        status = unsafe ExtAudioFileGetProperty(ref, kExtAudioFileProperty_FileLengthFrames, &size, &length)
        lengthFrames = status == noErr ? length : -1
        storage = [Float](repeating: 0, count: chunk * channels)
    }

    deinit {
        if let file = unsafe file { unsafe ExtAudioFileDispose(file) }
    }

    /// Up to `chunk` frames per channel; empty at the end.
    func read() throws -> [[Float]] {
        guard let file = unsafe file else { return [] }
        let list = AudioBufferList.allocate(maximumBuffers: channels)
        defer { unsafe free(list.unsafeMutablePointer) }
        var frames = UInt32(chunk)
        let channels = channels, chunk = chunk
        let status = storage.withUnsafeMutableBufferPointer { buffer -> OSStatus in
            for c in 0..<channels {
                unsafe list[c] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(chunk * 4),
                                             mData: UnsafeMutableRawPointer(buffer.baseAddress! + c * chunk))
            }
            return unsafe ExtAudioFileRead(file, &frames, list.unsafeMutablePointer)
        }
        guard status == noErr else { throw NSError(domain: "ExtAudioFileRead", code: Int(status)) }
        return (0..<channels).map { c in Array(storage[(c * chunk)..<(c * chunk + Int(frames))]) }
    }

    func readAll() throws -> [[Float]] {
        var out = [[Float]](repeating: [], count: channels)
        while true {
            let part = try read()
            guard let first = part.first, !first.isEmpty else { break }
            for c in 0..<channels { out[c].append(contentsOf: part[c]) }
        }
        return out
    }
}
