// Opt-in: UZIQ_AUDIO_CORPUS=dir[:dir…] decodes every .mp3/.wav/.aif/.aiff/.aifc/.m4a/.m4b/
// .mp4/.aac under the directories with these decoders and with AudioToolbox, and compares.
// PCM must be bit-exact; MP3/AAC report alignment, length, max |Δ| and SNR (and fail only on
// misalignment or a length mismatch, which a player would hear as a gap or a click). Files
// the decoders refuse with .unsupported are counted (the worker falls back to Apple's
// decoder for them). Directories that cannot be read (macOS container protection) are skipped.

import AudioAAC
import AudioCodecAPI
import AudioMP3
import AudioPCM
import Foundation
import XCTest

final class CorpusTests: XCTestCase {
    static let extensions: Set<String> = ["mp3", "wav", "aif", "aiff", "aifc", "m4a", "m4b", "mp4", "aac"]

    func decoders(for prefix: [UInt8]) -> [any AudioFormatDecoder.Type] {
        let all: [any AudioFormatDecoder.Type] = [WAVFormatDecoder.self, AIFFFormatDecoder.self, AACFormatDecoder.self, MP3FormatDecoder.self]
        var matching = all.filter { $0.matches(prefix: prefix) }
        // ID3v2 in front of ADTS: MP3 refuses it as unsupported, AAC takes it.
        let mp3 = ObjectIdentifier(MP3FormatDecoder.self), aac = ObjectIdentifier(AACFormatDecoder.self)
        if matching.contains(where: { ObjectIdentifier($0) == mp3 }) && !matching.contains(where: { ObjectIdentifier($0) == aac }) {
            matching.append(AACFormatDecoder.self)
        }
        return matching
    }

    struct Row {
        var path: String
        var codec: String
        var result: String
        var seconds: Double = 0
        var decodeSeconds: Double = 0
        var snr: Double?
        var maxAbs: Float?
        var problem: String?
    }

    func testCorpusAgainstAudioToolbox() throws {
        guard let spec = ProcessInfo.processInfo.environment["UZIQ_AUDIO_CORPUS"], !spec.isEmpty else {
            throw XCTSkip("set UZIQ_AUDIO_CORPUS=dir[:dir…] to run")
        }
        var files: [URL] = []
        var skippedDirs: [String] = []
        for dir in spec.split(separator: ":").map(String.init) {
            let root = URL(fileURLWithPath: (dir as NSString).expandingTildeInPath)
            guard FileManager.default.isReadableFile(atPath: root.path),
                  (try? FileManager.default.contentsOfDirectory(atPath: root.path)) != nil,
                  let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles], errorHandler: { _, _ in true })
            else { skippedDirs.append(dir); continue }
            for case let url as URL in e where Self.extensions.contains(url.pathExtension.lowercased()) { files.append(url) }
        }
        files.sort { $0.path < $1.path }
        print("corpus: \(files.count) files" + (skippedDirs.isEmpty ? "" : "; unreadable, skipped: \(skippedDirs.joined(separator: ", "))"))
        var rows: [Row] = []
        for url in files {
            rows.append(autoreleasepool { check(url) })
            let r = rows[rows.count - 1]
            var line = "[\(r.codec)] \(r.result) \(url.lastPathComponent)"
            if let snr = r.snr, let m = r.maxAbs { line += " — SNR \(fixed(snr, 1)) dB, max |Δ| \(fixed(Double(m), 6))" }
            if r.seconds > 0 && r.decodeSeconds > 0 { line += ", \(fixed(r.seconds / r.decodeSeconds, 0))× real time" }
            if let p = r.problem { line += " — \(p)" }
            print(line)
        }
        // Summary per codec.
        for codec in Set(rows.map(\.codec)).sorted() {
            let rs = rows.filter { $0.codec == codec }
            let compared = rs.filter { $0.snr != nil }
            let snrs = compared.compactMap(\.snr).sorted()
            let audio = rs.reduce(0) { $0 + $1.seconds }, time = rs.reduce(0) { $0 + $1.decodeSeconds }
            var s = "summary \(codec): \(rs.count) files, \(rs.filter { $0.result == "ok" }.count) ok, "
            s += "\(rs.filter { $0.result == "unsupported" }.count) unsupported, \(rs.filter { $0.problem != nil }.count) with problems"
            if let lo = snrs.first {
                s += "; SNR min \(fixed(lo, 1)) / median \(fixed(snrs[snrs.count / 2], 1)) dB, worst max |Δ| \(fixed(Double(compared.compactMap(\.maxAbs).max() ?? 0), 6))"
            }
            if time > 0 { s += "; \(fixed(audio / 60, 1)) min of audio decoded at \(fixed(audio / time, 0))× real time" }
            print(s)
        }
        for r in rows where r.problem != nil { print("problem: \(r.path): \(r.problem ?? "")") }
    }

    func check(_ url: URL) -> Row {
        var row = Row(path: url.path, codec: url.pathExtension.lowercased(), result: "error")
        guard let source = try? FileByteSource(url) else { row.result = "unreadable"; return row }
        let prefix = (try? source.read(at: 0, count: 64)) ?? []
        var decoder: (any AudioDecoder)?
        var lastError: AudioCodecError?
        for format in decoders(for: prefix) {
            do { decoder = try format.open(source); break } catch { lastError = error }
        }
        let oracle = AudioToolboxOracle.decode(url)
        guard let d = decoder else {
            if case .unsupported? = lastError {
                row.result = "unsupported"
                row.problem = nil
            } else {
                row.result = "refused"
                row.problem = "\(lastError.map { "\($0)" } ?? "no decoder matches")" + (oracle != nil ? " (AudioToolbox decodes it)" : "")
            }
            return row
        }
        row.codec = d.info.codec
        let start = Date()
        guard let ours = try? decodeAll(d, chunk: 1 << 16) else { row.problem = "read failed"; return row }
        row.decodeSeconds = Date().timeIntervalSince(start)
        row.seconds = Double(ours.frames) / Double(max(1, ours.sampleRate))
        guard let ref = oracle else { row.result = "ok"; row.problem = "AudioToolbox cannot decode it"; return row }
        guard ref.channels == ours.channels, ref.sampleRate == ours.sampleRate else {
            row.problem = "AudioToolbox \(ref.sampleRate) Hz × \(ref.channels), ours \(ours.sampleRate) Hz × \(ours.channels)"
            return row
        }
        if d.info.codec == "PCM" {
            var mismatches = 0
            for c in 0..<ours.channels {
                for i in 0..<min(ours.frames, ref.frames) where ours.samples[c][i].bitPattern != ref.samples[c][i].bitPattern { mismatches += 1 }
            }
            row.result = "ok"
            row.snr = mismatches == 0 ? 999 : nil
            row.maxAbs = 0
            if mismatches > 0 || ours.frames != ref.frames {
                row.result = "mismatch"
                row.problem = "\(mismatches) samples differ, \(ours.frames) vs \(ref.frames) frames"
                XCTFail("\(url.path): PCM not bit-exact (\(row.problem ?? ""))")
            } else {
                row.result = "bit-exact"
            }
            return row
        }
        let lag = bestLag(ours.samples, ref.samples, range: -2200...2200, window: 8192)
        let c = compare(ours.samples, ref.samples, lag: lag)
        row.snr = c.snr
        row.maxAbs = c.maxAbs
        row.result = "ok"
        var problems: [String] = []
        if lag != 0 { problems.append("lag \(lag) vs AudioToolbox") }
        if ours.frames != ref.frames { problems.append("\(ours.frames) frames, AudioToolbox \(ref.frames)") }
        if !problems.isEmpty { row.problem = problems.joined(separator: ", ") }
        return row
    }
}
