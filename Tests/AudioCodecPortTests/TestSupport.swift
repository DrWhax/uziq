// Test-only helpers: a file-backed ByteSource, AudioToolbox as the oracle (ExtAudioFile to
// Float32), afconvert/lame for fixtures, synthetic signals and WAV writing, comparisons.
// AudioToolbox and Foundation appear only in this test target.

import AudioCodecAPI
import AudioToolbox
import Foundation
import XCTest

// MARK: byte sources

final class FileByteSource: ByteSource {
    let handle: FileHandle
    let length: Int

    init(_ url: URL) throws {
        handle = try FileHandle(forReadingFrom: url)
        length = Int(try handle.seekToEnd())
    }

    deinit { try? handle.close() }

    func read(at offset: Int, count: Int) throws(AudioCodecError) -> [UInt8] {
        guard offset >= 0, count >= 0 else { throw .io("negative offset or count") }
        guard offset < length, count > 0 else { return [] }
        do {
            try handle.seek(toOffset: UInt64(offset))
            return [UInt8](try handle.read(upToCount: min(count, length - offset)) ?? Data())
        } catch {
            throw .io("\(error)")
        }
    }
}

/// Counts reads and bytes, to check that PCM streams instead of loading the file.
final class CountingByteSource: ByteSource {
    let inner: any ByteSource
    private(set) var reads = 0
    private(set) var bytesRead = 0
    private(set) var largestRead = 0
    init(_ inner: any ByteSource) { self.inner = inner }
    var length: Int { inner.length }
    func read(at offset: Int, count: Int) throws(AudioCodecError) -> [UInt8] {
        let b = try inner.read(at: offset, count: count)
        reads += 1
        bytesRead += b.count
        largestRead = max(largestRead, b.count)
        return b
    }
}

// MARK: decoding helpers

struct Decoded {
    var sampleRate: Int
    var channels: Int
    /// Per channel.
    var samples: [[Float]]
    var frames: Int { samples.first?.count ?? 0 }
}

/// Reads a decoder to the end in chunks of `chunk` frames (bounded by `limit` frames).
func decodeAll(_ d: any AudioDecoder, chunk: Int = 4096, limit: Int = 50_000_000) throws -> Decoded {
    var out = Array(repeating: [Float](), count: d.info.channels)
    while out[0].count < limit {
        let block = try d.read(maxFrames: chunk)
        guard let first = block.first, !first.isEmpty else { break }
        XCTAssertEqual(block.count, d.info.channels)
        XCTAssertLessThanOrEqual(first.count, chunk)
        for c in 0..<block.count { out[c] += block[c] }
    }
    return Decoded(sampleRate: d.info.sampleRate, channels: d.info.channels, samples: out)
}

func readFrames(_ d: any AudioDecoder, _ count: Int) throws -> [[Float]] {
    var out = Array(repeating: [Float](), count: d.info.channels)
    while out[0].count < count {
        let block = try d.read(maxFrames: count - out[0].count)
        guard let first = block.first, !first.isEmpty else { break }
        for c in 0..<block.count { out[c] += block[c] }
    }
    return out
}

enum AudioToolboxOracle {
    /// The file decoded by ExtAudioFile to Float32 at its own rate and channel count (what
    /// Apple's players produce: encoder delay and padding removed where the file says so).
    static func decode(_ url: URL) -> Decoded? {
        var fileRef: ExtAudioFileRef?
        guard unsafe ExtAudioFileOpenURL(url as CFURL, &fileRef) == noErr, let file = unsafe fileRef else { return nil }
        defer { _ = unsafe ExtAudioFileDispose(file) }
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard unsafe ExtAudioFileGetProperty(file, kExtAudioFileProperty_FileDataFormat, &size, &format) == noErr else { return nil }
        let channels = Int(format.mChannelsPerFrame)
        guard channels > 0, format.mSampleRate > 0 else { return nil }
        var client = AudioStreamBasicDescription(
            mSampleRate: format.mSampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(4 * channels), mFramesPerPacket: 1, mBytesPerFrame: UInt32(4 * channels),
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0)
        guard unsafe ExtAudioFileSetProperty(file, kExtAudioFileProperty_ClientDataFormat, size, &client) == noErr else { return nil }
        var interleaved: [Float] = []
        let chunk = 8192
        var buffer = [Float](repeating: 0, count: chunk * channels)
        while true {
            var frames = UInt32(chunk)
            let status = buffer.withUnsafeMutableBytes { raw -> OSStatus in
                var list = unsafe AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(mNumberChannels: UInt32(channels), mDataByteSize: UInt32(raw.count), mData: raw.baseAddress))
                return unsafe ExtAudioFileRead(file, &frames, &list)
            }
            guard status == noErr else { return nil }
            if frames == 0 { break }
            interleaved += buffer[0 ..< Int(frames) * channels]
        }
        return Decoded(sampleRate: Int(format.mSampleRate), channels: channels, samples: deinterleave(interleaved, channels: channels))
    }
}

func deinterleave(_ x: [Float], channels: Int) -> [[Float]] {
    let n = x.count / channels
    var out = Array(repeating: [Float](repeating: 0, count: n), count: channels)
    for i in 0..<n { for c in 0..<channels { out[c][i] = x[i * channels + c] } }
    return out
}

// MARK: comparisons

struct Comparison: CustomStringConvertible {
    var lag = 0
    var compared = 0
    var maxAbs: Float = 0
    var snr: Double = 0
    var description: String { "lag \(lag), \(compared) frames, max |Δ| \(fixed(Double(maxAbs), 6)), SNR \(fixed(snr, 1)) dB" }
}

/// Compares `ours` against `reference` with ours[i] ≈ reference[i + lag].
func compare(_ ours: [[Float]], _ reference: [[Float]], lag: Int = 0) -> Comparison {
    var r = Comparison(lag: lag)
    var signal = 0.0, noise = 0.0
    for c in 0..<min(ours.count, reference.count) {
        let a = ours[c], b = reference[c]
        let lo = max(0, -lag), hi = min(a.count, b.count - lag)
        guard hi > lo else { continue }
        for i in lo..<hi {
            let d = abs(a[i] - b[i + lag])
            r.maxAbs = max(r.maxAbs, d)
            signal += Double(b[i + lag]) * Double(b[i + lag])
            noise += Double(d) * Double(d)
        }
        r.compared = hi - lo
    }
    r.snr = noise == 0 ? 999 : 10 * log10(max(signal, 1e-30) / noise)
    return r
}

/// The lag in `range` that best aligns `ours` with `reference` (least squared error over a
/// window of the first channel).
func bestLag(_ ours: [[Float]], _ reference: [[Float]], range: ClosedRange<Int>, window: Int = 20_000) -> Int {
    guard let a = ours.first, let b = reference.first else { return 0 }
    let window = min(window, a.count / 2)
    // Start the window where the signal is not silent.
    let start = min(a.count, max(range.upperBound, a.firstIndex { abs($0) > 1e-3 } ?? 0))
    var best = 0, bestError = Double.infinity
    for lag in range {
        var e = 0.0, n = 0
        var i = start
        while i < min(a.count, start + window) {
            let j = i + lag
            if j >= 0 && j < b.count { let d = Double(a[i] - b[j]); e += d * d; n += 1 }
            i += 1
        }
        if n > window / 2 && e / Double(n) < bestError { bestError = e / Double(n); best = lag }
    }
    return best
}

func fixed(_ x: Double, _ digits: Int) -> String {
    x.formatted(.number.precision(.fractionLength(digits)).grouping(.never).locale(Locale(identifier: "en_US_POSIX")))
}

// MARK: fixtures

enum Tools {
    static let afconvert = URL(fileURLWithPath: "/usr/bin/afconvert")

    /// lame, when installed (Homebrew); MP3 encoding tests that need it skip otherwise.
    static let lame: URL? = ["/opt/homebrew/bin/lame", "/usr/local/bin/lame"].map(URL.init(fileURLWithPath:))
        .first { FileManager.default.isExecutableFile(atPath: $0.path) }

    @discardableResult
    static func run(_ tool: URL, _ arguments: [String]) throws -> Int32 {
        let p = Process()
        p.executableURL = tool
        p.arguments = arguments
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        return p.terminationStatus
    }

    /// afconvert `source` to a new file in `dir` (`-f format -d data` plus extra arguments).
    static func convert(_ source: URL, in dir: URL, name: String, format: String, data: String, extra: [String] = []) throws -> URL {
        let out = dir.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: out)
        let status = try run(afconvert, ["-f", format, "-d", data] + extra + [source.path, out.path])
        guard status == 0 else { throw XCTSkip("afconvert -f \(format) -d \(data) failed (\(status))") }
        return out
    }
}

final class TempDir {
    let url: URL
    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("uziq-codec-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: url) }
    func file(_ name: String) -> URL { url.appendingPathComponent(name) }
}

/// Deterministic test signals: tones, a chirp, bursts and noise (frames × channels).
enum Signal {
    static func make(frames: Int, channels: Int, sampleRate: Int, seed: UInt32 = 1, peak: Float = 0.9) -> [[Float]] {
        var s = seed
        func noise() -> Float {
            s = s &* 1_664_525 &+ 1_013_904_223
            return Float(Int32(bitPattern: s)) / Float(Int32.max)
        }
        let rate = Float(sampleRate)
        return (0..<channels).map { c in
            (0..<frames).map { i in
                let t = Float(i) / rate
                let f0 = 220 * Float(c + 1)
                var v = 0.45 * sinf(2 * .pi * f0 * t)
                v += 0.25 * sinf(2 * .pi * (500 + 3000 * t) * t)
                v += ((i / (sampleRate / 10)) % 2 == 0 ? 0.15 : 0) * sinf(2 * .pi * 5000 * t)
                v += 0.05 * noise()
                return max(-peak, min(peak, v))
            }
        }
    }

    /// Full-scale-ish noise including exact extremes, for bit-exactness of integer formats.
    static func extremes(frames: Int, channels: Int, seed: UInt32 = 7) -> [[Float]] {
        var s = seed
        return (0..<channels).map { c in
            (0..<frames).map { i in
                if i % 97 == 0 { return 1 }
                if i % 89 == 0 { return -1 }
                s = s &* 1_664_525 &+ 1_013_904_223
                return Float(Int32(bitPattern: s ^ UInt32(c))) / Float(Int32.max)
            }
        }
    }
}

/// A float32 WAV (format 3), the lossless source for afconvert.
func floatWAV(_ samples: [[Float]], sampleRate: Int) -> [UInt8] {
    let channels = samples.count, frames = samples[0].count
    var data: [UInt8] = []
    data.reserveCapacity(frames * channels * 4)
    for i in 0..<frames { for c in 0..<channels { data += le32(samples[c][i].bitPattern) } }
    return riff(fmt: le16(3) + le16(UInt16(channels)) + le32(UInt32(sampleRate)) + le32(UInt32(sampleRate * channels * 4))
                + le16(UInt16(channels * 4)) + le16(32), data: data)
}

func riff(fmt: [UInt8], data: [UInt8], extraChunks: [UInt8] = []) -> [UInt8] {
    var body = Array("WAVE".utf8) + Array("fmt ".utf8) + le32(UInt32(fmt.count)) + fmt
    if fmt.count & 1 == 1 { body.append(0) }
    body += extraChunks + Array("data".utf8) + le32(UInt32(data.count)) + data
    if data.count & 1 == 1 { body.append(0) }
    return Array("RIFF".utf8) + le32(UInt32(body.count)) + body
}

func le16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8)] }
func le32(_ v: UInt32) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 24)] }
func be16(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xFF)] }
func be32(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }

func write(_ bytes: [UInt8], to url: URL) throws { try Data(bytes).write(to: url) }
func bytes(_ url: URL) throws -> [UInt8] { [UInt8](try Data(contentsOf: url)) }

/// SignalCodecs' test resources (ffmpeg reference decodes), when that checkout is present.
enum SignalResources {
    static let root: URL? = {
        let env = ProcessInfo.processInfo.environment["SIGNALCODECS_RESOURCES"]
        let path = env ?? (NSHomeDirectory() + "/dev/signal-safe/Packages/SignalCodecs/Tests/DifferentialTests/Resources")
        return FileManager.default.fileExists(atPath: path) ? URL(fileURLWithPath: path) : nil
    }()

    static func require() throws -> URL {
        guard let root else { throw XCTSkip("SignalCodecs test resources not found (set SIGNALCODECS_RESOURCES)") }
        return root
    }

    static func files(_ dir: String, _ filter: (String) -> Bool) throws -> [String] {
        let root = try require()
        return ((try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(dir).path)) ?? []).filter(filter).sorted()
    }

    static func bytes(_ path: String) throws -> [UInt8] {
        [UInt8](try Data(contentsOf: try require().appendingPathComponent(path)))
    }

    /// `<path>.f32`: interleaved float32 little-endian.
    static func reference(_ path: String) throws -> [Float] {
        let b = try bytes(path + ".f32")
        return stride(from: 0, to: b.count - 3, by: 4).map {
            Float(bitPattern: UInt32(b[$0]) | UInt32(b[$0 + 1]) << 8 | UInt32(b[$0 + 2]) << 16 | UInt32(b[$0 + 3]) << 24)
        }
    }
}

/// A seeded generator for the mutation fuzz loops.
struct SeededRandom {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        var z = state
        z = (z ^ (z >> 33)) &* 0xFF51_AFD7_ED55_8CCD
        return z ^ (z >> 33)
    }
    mutating func below(_ n: Int) -> Int { n <= 0 ? 0 : Int(next() % UInt64(n)) }
}

/// Mutations of a valid file: bit flips, byte overwrites with boundary values, truncation,
/// duplicated and deleted ranges.
func mutate(_ input: [UInt8], _ rng: inout SeededRandom) -> [UInt8] {
    var b = input
    guard !b.isEmpty else { return b }
    for _ in 0 ..< 1 + rng.below(6) {
        guard !b.isEmpty else { break }
        switch rng.below(7) {
        case 0, 1:
            let i = rng.below(b.count)
            b[i] ^= UInt8(1 << rng.below(8))
        case 2:
            let i = rng.below(b.count)
            b[i] = [0x00, 0xFF, 0x7F, 0x80, 0x01, 0xFE][rng.below(6)]
        case 3:
            // Header-heavy: hit the first 512 bytes more often.
            let i = rng.below(min(b.count, 512))
            b[i] = UInt8(truncatingIfNeeded: rng.next())
        case 4:
            b.removeLast(rng.below(b.count))
        case 5:
            let i = rng.below(b.count), n = min(b.count - i, 1 + rng.below(64))
            b.insert(contentsOf: b[i ..< i + n], at: rng.below(b.count))
        default:
            let i = rng.below(b.count), n = min(b.count - i, 1 + rng.below(64))
            b.removeSubrange(i ..< i + n)
        }
    }
    return b
}

/// Opens, reads, seeks and reads again; the output must stay finite, channel-consistent and
/// within the stated length. Any thrown AudioCodecError is fine; a trap fails the run.
func exercise(_ format: any AudioFormatDecoder.Type, _ data: [UInt8], seed: UInt64) {
    guard let d = try? format.open(ArrayByteSource(data)) else { return }
    let channels = d.info.channels
    XCTAssert((1...AudioCodecLimits.maximumChannels).contains(channels))
    var rng = SeededRandom(state: seed)
    var total = 0
    for _ in 0..<64 {
        guard let block = try? d.read(maxFrames: 1 + rng.below(9000)), let first = block.first, !first.isEmpty else { break }
        XCTAssertEqual(block.count, channels)
        for ch in block {
            XCTAssertEqual(ch.count, first.count)
            XCTAssert(ch.allSatisfy(\.isFinite))
        }
        total += first.count
    }
    if let t = d.info.totalFrames {
        XCTAssertLessThanOrEqual(Int64(total), t)
        for _ in 0..<4 {
            try? d.seek(toFrame: Int64(rng.below(Int(min(t, 1 << 30)) + 2)) - 1)
            if let block = try? d.read(maxFrames: 2048) {
                XCTAssert(block.isEmpty || block.count == channels)
                XCTAssert(block.allSatisfy { $0.allSatisfy(\.isFinite) })
            }
        }
    }
}

func isUnsupported(_ error: any Error) -> Bool {
    if case .unsupported? = error as? AudioCodecError { return true }
    return false
}
