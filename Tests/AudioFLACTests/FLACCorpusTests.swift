import AudioCodecAPI
import AudioFLAC
import AudioToolbox
import Foundation
import Synchronization
import XCTest

/// Opt-in: `UZIQ_FLAC_CORPUS=/path/to/music swift test --filter FLACCorpusTests`
/// decodes every .flac below the directory (read-only) with this decoder and
/// with AudioToolbox and requires bit-exact equality, then checks a few seeks.
private struct CorpusResult: Sendable {
    var path: String
    var frames: Int64 = 0
    var seconds: Double = 0
    var decodeTime: Double = 0
    var problem: String?
    var seekProblem: String?
    /// AudioToolbox stopped early (every sample it did produce matched, and this
    /// decoder produced exactly the length STREAMINFO declares).
    var appleEndedEarly: String?
}

final class FLACCorpusTests: XCTestCase {
    func testCorpusMatchesAudioToolbox() throws {
        guard let root = ProcessInfo.processInfo.environment["UZIQ_FLAC_CORPUS"], !root.isEmpty else {
            throw XCTSkip("set UZIQ_FLAC_CORPUS to a directory of FLAC files")
        }
        var files: [URL] = []
        for directory in root.split(separator: ":").map(String.init) {
            let enumerator = FileManager.default.enumerator(
                at: URL(fileURLWithPath: (directory as NSString).expandingTildeInPath),
                includingPropertiesForKeys: [.isRegularFileKey])
            while let url = enumerator?.nextObject() as? URL {
                if url.pathExtension.lowercased() == "flac" { files.append(url) }
            }
        }
        files.sort { $0.path < $1.path }
        XCTAssertFalse(files.isEmpty, "no .flac files under \(root)")

        let results = ResultStore(count: files.count)
        let wallStart = Date()
        let workers = ProcessInfo.processInfo.activeProcessorCount
        let list = files
        DispatchQueue.concurrentPerform(iterations: list.count) { index in
            results.set(index, Self.check(list[index]))
        }
        let wall = Date().timeIntervalSince(wallStart)

        let all = results.all
        let failures = all.filter { $0.problem != nil }
        let seekFailures = all.filter { $0.seekProblem != nil }
        let audio = all.reduce(0) { $0 + $1.seconds }
        let decode = all.reduce(0) { $0 + $1.decodeTime }
        print("FLAC corpus: \(all.count) files, \(Int(audio)) s of audio, wall \(Int(wall)) s")
        print("FLAC corpus: decoder time \(decode) s on \(workers) threads, \(Int(audio / max(decode, 0.001)))× realtime per thread")
        let short = all.filter { $0.appleEndedEarly != nil }
        print("FLAC corpus: \(failures.count) mismatches/errors, \(seekFailures.count) seek mismatches, AudioToolbox ended early on \(short.count)")
        for f in short { print("  APPLE ENDED EARLY \(f.path): \(f.appleEndedEarly ?? "")") }
        for f in failures { print("  MISMATCH \(f.path): \(f.problem ?? "")") }
        for f in seekFailures { print("  SEEK \(f.path): \(f.seekProblem ?? "")") }
        XCTAssertTrue(failures.isEmpty)
        XCTAssertTrue(seekFailures.isEmpty)
    }

    private static func check(_ url: URL) -> CorpusResult {
        var result = CorpusResult(path: url.path)
        do {
            let apple = try AppleDecoder(url: url)
            let source = try FileByteSource(url: url)
            var t0 = Date()
            let decoder = try FLACFormatDecoder.open(source)
            result.decodeTime += Date().timeIntervalSince(t0)
            let info = decoder.info
            if info.channels != apple.channels || Double(info.sampleRate) != apple.sampleRate {
                result.problem = "format: ours \(info.channels) ch \(info.sampleRate) Hz, Apple \(apple.channels) ch \(apple.sampleRate) Hz"
                return result
            }
            if let total = info.totalFrames, total != apple.lengthFrames {
                result.problem = "length: ours \(total), Apple \(apple.lengthFrames)"
            }
            // Compare in step: Apple's chunks against ours of the same length.
            var position: Int64 = 0
            var pending = [[Float]](repeating: [], count: info.channels)
            var pendingStart = 0
            var appleDone = false
            var oursDone = false
            while !(appleDone && oursDone) {
                if !appleDone {
                    let part = try apple.read()
                    if part.first?.isEmpty ?? true { appleDone = true } else {
                        if pendingStart > 0 {
                            for c in 0..<pending.count { pending[c].removeFirst(pendingStart) }
                            pendingStart = 0
                        }
                        for c in 0..<pending.count { pending[c].append(contentsOf: part[c]) }
                    }
                }
                let available = pending[0].count - pendingStart
                if available == 0 && appleDone { break }
                if available == 0 { continue }
                t0 = Date()
                let ours = try decoder.read(maxFrames: available)
                result.decodeTime += Date().timeIntervalSince(t0)
                let n = ours.first?.count ?? 0
                if n == 0 { oursDone = true; break }
                for c in 0..<info.channels {
                    for i in 0..<n where ours[c][i].bitPattern != pending[c][pendingStart + i].bitPattern {
                        if result.problem == nil {
                            result.problem = "sample \(position + Int64(i)) channel \(c): ours \(ours[c][i]), Apple \(pending[c][pendingStart + i])"
                        }
                        break
                    }
                }
                pendingStart += n
                position += Int64(n)
                if result.problem != nil { break }
            }
            if result.problem == nil {
                // Drain whatever is left on either side.
                let appleLeft = pending[0].count - pendingStart
                var oursLeft = 0
                while true {
                    let part = try decoder.read(maxFrames: 65_536)
                    guard let first = part.first, !first.isEmpty else { break }
                    oursLeft += first.count
                }
                var appleMore = appleLeft
                while !appleDone {
                    let part = try apple.read()
                    guard let first = part.first, !first.isEmpty else { break }
                    appleMore += first.count
                }
                let oursTotal = position + Int64(oursLeft)
                if appleMore == 0 && oursLeft > 0 && oursTotal == info.totalFrames {
                    // AudioToolbox drops a final frame followed by an ID3v1 tag, and stops at
                    // the first frame that fails its CRC (this decoder conceals it with silence).
                    result.appleEndedEarly = "ours \(oursTotal) (= STREAMINFO), Apple \(position)"
                    position = oursTotal
                } else if oursLeft != 0 || appleMore != 0 {
                    result.problem = "frame count: ours \(position + Int64(oursLeft)), Apple \(position + Int64(appleMore))"
                }
            }
            result.frames = position
            result.seconds = Double(position) / Double(info.sampleRate)
            if result.problem == nil, result.appleEndedEarly == nil, position > 10_000 {
                result.seekProblem = checkSeeks(url, total: position, channels: info.channels)
            }
        } catch {
            result.problem = "error: \(error)"
        }
        return result
    }

    /// Seeks to a few positions and compares the next frames with AudioToolbox read from the start.
    private static func checkSeeks(_ url: URL, total: Int64, channels: Int) -> String? {
        do {
            var rng = SeededRandom(seed: UInt64(truncatingIfNeeded: url.path.utf8.reduce(0) { $0 &* 31 &+ Int($1) }))
            let targets = (0..<3).map { _ in Int64.random(in: 0..<(total - 5_000), using: &rng) }.sorted()
            let decoder = try FLACFormatDecoder.open(FileByteSource(url: url))
            let apple = try AppleDecoder(url: url)
            var applePosition: Int64 = 0
            var buffer = [[Float]](repeating: [], count: channels)
            for target in targets {
                try decoder.seek(toFrame: target)
                var ours = [[Float]](repeating: [], count: channels)
                while ours[0].count < 4_096 {
                    let part = try decoder.read(maxFrames: 4_096 - ours[0].count)
                    guard let first = part.first, !first.isEmpty else { break }
                    for c in 0..<channels { ours[c].append(contentsOf: part[c]) }
                }
                // Advance Apple's sequential read to the target.
                while applePosition + Int64(buffer[0].count) < target + 4_096 {
                    let part = try apple.read()
                    guard let first = part.first, !first.isEmpty else { break }
                    if applePosition + Int64(buffer[0].count) + Int64(first.count) < target {
                        applePosition += Int64(buffer[0].count + first.count)
                        buffer = [[Float]](repeating: [], count: channels)
                        continue
                    }
                    for c in 0..<channels { buffer[c].append(contentsOf: part[c]) }
                }
                let start = Int(target - applePosition)
                guard start >= 0, start <= buffer[0].count else { return "seek to \(target): AudioToolbox ended early" }
                for c in 0..<channels {
                    let expected = Array(buffer[c][start..<min(buffer[c].count, start + 4_096)])
                    if expected.map(\.bitPattern) != ours[c].map(\.bitPattern) {
                        return "seek to \(target): channel \(c) differs"
                    }
                }
            }
            return nil
        } catch {
            return "seek error: \(error)"
        }
    }
}

private final class ResultStore: Sendable {
    private let results: Mutex<[CorpusResult?]>
    init(count: Int) { results = Mutex(Array(repeating: nil, count: count)) }
    func set(_ index: Int, _ value: CorpusResult) { results.withLock { $0[index] = value } }
    var all: [CorpusResult] { results.withLock { $0.compactMap { $0 } } }
}
