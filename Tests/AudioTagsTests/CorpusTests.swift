import AudioCodecAPI
import AudioTags
import AVFoundation
import Foundation
import XCTest

/// Reads a real file through `FileHandle`, counting the bytes requested.
final class FileByteSource: ByteSource {
    private let handle: FileHandle
    let length: Int
    private(set) var bytesRead = 0

    init(url: URL) throws {
        handle = try FileHandle(forReadingFrom: url)
        length = Int(try handle.seekToEnd())
    }

    deinit { try? handle.close() }

    func read(at offset: Int, count: Int) throws(AudioCodecError) -> [UInt8] {
        guard offset >= 0, count >= 0 else { throw .io("negative offset or count") }
        guard offset < length, count > 0 else { return [] }
        do {
            try handle.seek(toOffset: UInt64(offset))
            var out: [UInt8] = []
            let want = min(count, length - offset)
            while out.count < want {
                guard let chunk = try handle.read(upToCount: want - out.count), !chunk.isEmpty else { break }
                out.append(contentsOf: chunk)
            }
            bytesRead += out.count
            return out
        } catch {
            throw .io("\(error)")
        }
    }
}

/// Opt-in: `UZIQ_TAG_CORPUS=/path/one:/path/two swift test --filter AudioTagsTests.CorpusTests`
/// reads every audio file below the paths and compares each field with
/// AVFoundation. Files are only read. Set `UZIQ_TAG_CORPUS_REPORT` to a file
/// path to also write the report there.
final class CorpusTests: XCTestCase {
    private static let extensions: Set<String> = ["flac", "mp3", "wav", "m4a", "m4b", "aif", "aiff", "ogg", "opus"]

    private enum Field: String, CaseIterable {
        case title, artist, albumArtist, album, genre, date, trackNumber, discNumber, lyrics
        case musicBrainzTrackID, musicBrainzAlbumID, replayGainTrackDB, replayGainAlbumDB, artwork
    }

    private struct Tally {
        var same = 0, joined = 0, differ = 0, onlyOurs = 0, onlyAV = 0, neither = 0
        var examples: [String] = []
    }

    func testCorpusAgainstAVFoundation() async throws {
        guard let spec = ProcessInfo.processInfo.environment["UZIQ_TAG_CORPUS"], !spec.isEmpty else {
            throw XCTSkip("set UZIQ_TAG_CORPUS to run")
        }
        var files: [URL] = []
        for root in spec.split(separator: ":").map(String.init) {
            let enumerator = FileManager.default.enumerator(at: URL(fileURLWithPath: (root as NSString).expandingTildeInPath),
                                                            includingPropertiesForKeys: [.isRegularFileKey])
            while let url = enumerator?.nextObject() as? URL {
                if Self.extensions.contains(url.pathExtension.lowercased()) { files.append(url) }
            }
        }
        files.sort { $0.path < $1.path }
        XCTAssertFalse(files.isEmpty, "no audio files under \(spec)")

        var tallies: [String: [Field: Tally]] = [:]
        var failures: [String] = []
        var times: [String: [Double]] = [:]
        var bytesRead: [String: [Int]] = [:]
        var sizes: [String: [Int]] = [:]
        for url in files {
            let ext = url.pathExtension.lowercased()
            let ours: AudioTags
            do {
                let source = try FileByteSource(url: url)
                let start = ContinuousClock.now
                ours = try AudioTagReader.read(from: source)
                let elapsed = ContinuousClock.now - start
                times[ext, default: []].append(Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1e3)
                bytesRead[ext, default: []].append(source.bytesRead)
                sizes[ext, default: []].append(source.length)
            } catch {
                failures.append("\(url.lastPathComponent): \(error)")
                continue
            }
            let av = await Self.avTags(url)
            for field in Field.allCases {
                let a = Self.value(field, ours)
                let b = Self.value(field, av)
                var t = tallies[ext, default: [:]][field, default: Tally()]
                switch (a, b) {
                case (nil, nil): t.neither += 1
                case (let v?, nil):
                    t.onlyOurs += 1
                    if t.examples.count < 4 { t.examples.append("only ours: \(url.lastPathComponent): ours=\(v.prefix(60))") }
                case (nil, let v?):
                    t.onlyAV += 1
                    if t.examples.count < 4 { t.examples.append("only AV: \(url.lastPathComponent): AV=\(v.prefix(60))") }
                case let (x?, y?):
                    if Self.equivalent(field, x, y) {
                        t.same += 1
                    } else if x.hasPrefix(y + "; ") {
                        t.joined += 1  // we keep every value, AVFoundation the first
                    } else {
                        t.differ += 1
                        if t.examples.count < 4 { t.examples.append("\(url.lastPathComponent): ours=\(x.prefix(60)) AV=\(y.prefix(60))") }
                    }
                }
                tallies[ext, default: [:]][field] = t
            }
        }

        var report = "AudioTags corpus: \(files.count) files, \(failures.count) read errors\n"
        for f in failures.prefix(20) { report += "  error: \(f)\n" }
        for ext in tallies.keys.sorted() {
            let t = times[ext] ?? []
            let sorted = t.sorted()
            let mean = t.reduce(0, +) / Double(max(1, t.count))
            let median = sorted.isEmpty ? 0 : sorted[sorted.count / 2]
            let readMean = Double((bytesRead[ext] ?? []).reduce(0, +)) / Double(max(1, t.count))
            let sizeMean = Double((sizes[ext] ?? []).reduce(0, +)) / Double(max(1, t.count))
            report += "\n.\(ext): \(t.count) files; read time mean \(Self.fixed(mean, 3)) ms, median \(Self.fixed(median, 3)) ms, "
                + "max \(Self.fixed(sorted.last ?? 0, 3)) ms; bytes read mean \(Self.fixed(readMean / 1024, 1)) KB "
                + "of \(Self.fixed(sizeMean / 1_048_576, 1)) MB mean file size\n"
            report += "  field                same  joined  differ  onlyOurs  onlyAV  neither\n"
            for field in Field.allCases {
                let v = tallies[ext]?[field] ?? Tally()
                report += "  " + field.rawValue.padding(toLength: 20, withPad: " ", startingAt: 0)
                    + Self.left(v.same, 5) + Self.left(v.joined, 8) + Self.left(v.differ, 8) + Self.left(v.onlyOurs, 10) + Self.left(v.onlyAV, 8) + Self.left(v.neither, 9) + "\n"
                for e in v.examples { report += "      \(e)\n" }
            }
        }
        print(report)
        if let path = ProcessInfo.processInfo.environment["UZIQ_TAG_CORPUS_REPORT"] {
            try report.write(toFile: path, atomically: true, encoding: .utf8)
        }
    }

    private static func value(_ field: Field, _ t: AudioTags) -> String? {
        switch field {
        case .title: t.title
        case .artist: t.artist
        case .albumArtist: t.albumArtist
        case .album: t.album
        case .genre: t.genre
        case .date: t.date
        case .trackNumber: t.trackNumber.map(String.init)
        case .discNumber: t.discNumber.map(String.init)
        case .lyrics: t.lyrics
        case .musicBrainzTrackID: t.musicBrainzTrackID
        case .musicBrainzAlbumID: t.musicBrainzAlbumID
        case .replayGainTrackDB: t.replayGainTrackDB.map { Self.fixed($0, 2) }
        case .replayGainAlbumDB: t.replayGainAlbumDB.map { Self.fixed($0, 2) }
        case .artwork: t.artwork.map { "\($0.count) bytes, hash \(Self.hash($0))" }
        }
    }

    private static func fixed(_ v: Double, _ decimals: Int) -> String {
        var scale = 1.0
        for _ in 0..<decimals { scale *= 10 }
        let n = Int((abs(v) * scale).rounded())
        let whole = n / Int(scale)
        let frac = String(n % Int(scale))
        let padded = String(repeating: "0", count: max(0, decimals - frac.count)) + frac
        return (v < 0 && n != 0 ? "-" : "") + "\(whole)" + (decimals > 0 ? "." + padded : "")
    }

    private static func left(_ v: Int, _ width: Int) -> String {
        let s = String(v)
        return String(repeating: " ", count: max(0, width - s.count)) + s
    }

    private static func hash(_ b: [UInt8]) -> UInt64 {
        var h: UInt64 = 0xCBF2_9CE4_8422_2325
        for x in b { h = (h ^ UInt64(x)) &* 0x100_0000_01B3 }
        return h
    }

    private static func equivalent(_ field: Field, _ a: String, _ b: String) -> Bool {
        if a == b { return true }
        let x = a.trimmingCharacters(in: .whitespacesAndNewlines)
        let y = b.trimmingCharacters(in: .whitespacesAndNewlines)
        if x.caseInsensitiveCompare(y) == .orderedSame { return true }
        // AVFoundation turns line endings of lyrics into \n or \r.
        if field == .lyrics { return x.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n") == y.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n") }
        return false
    }

    // MARK: AVFoundation side

    private static func avTags(_ url: URL) async -> AudioTags {
        let asset = AVURLAsset(url: url)
        var items = (try? await asset.load(.metadata)) ?? []
        if let formats = try? await asset.load(.availableMetadataFormats) {
            for format in formats {
                if let more = try? await asset.loadMetadata(for: format) { items += more }
            }
        }
        var byID: [String: AVMetadataItem] = [:]
        var byCommon: [String: AVMetadataItem] = [:]
        var byKeyUpper: [String: AVMetadataItem] = [:]
        for item in items {
            if let id = item.identifier?.rawValue, byID[id] == nil { byID[id] = item }
            if let c = item.commonKey?.rawValue, byCommon[c] == nil { byCommon[c] = item }
            if let k = item.key as? String, byKeyUpper[k.uppercased()] == nil { byKeyUpper[k.uppercased()] = item }
            // TXXX/UFID: the description is in extraAttributes["info"].
            if let info = await (try? item.load(.extraAttributes))?[AVMetadataExtraAttributeKey.info] as? String,
               byKeyUpper[info.uppercased()] == nil {
                byKeyUpper[info.uppercased()] = item
            }
        }
        func string(_ item: AVMetadataItem?) async -> String? {
            guard let item else { return nil }
            if let s = try? await item.load(.stringValue) {
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\0")))
                return t.isEmpty ? nil : t
            }
            if let n = try? await item.load(.numberValue) { return n.stringValue }
            return nil
        }
        func first(ids: [String] = [], common: String? = nil, keys: [String] = []) async -> String? {
            if let common, let s = await string(byCommon[common]) { return s }
            for id in ids { if let s = await string(byID[id]) { return s } }
            for k in keys { if let s = await string(byKeyUpper[k.uppercased()]) { return s } }
            return nil
        }
        func pair(_ ids: [String], keys: [String]) async -> Int? {
            for id in ids {
                guard let item = byID[id] else { continue }
                if let data = try? await item.load(.dataValue), data.count >= 4, id.hasPrefix("itsk") {
                    let n = Int(data[data.startIndex + 2]) << 8 | Int(data[data.startIndex + 3])
                    return n > 0 ? n : nil
                }
                if let s = await string(item) { return Int(s.prefix { $0.isNumber }).flatMap { $0 > 0 ? $0 : nil } }
            }
            if let s = await first(keys: keys) { return Int(s.prefix { $0.isNumber }).flatMap { $0 > 0 ? $0 : nil } }
            return nil
        }
        func gain(_ keys: [String]) async -> Double? {
            guard let s = await first(keys: keys) else { return nil }
            return Double(s.replacingOccurrences(of: "dB", with: "", options: .caseInsensitive).trimmingCharacters(in: .whitespaces))
        }

        var t = AudioTags()
        t.title = await first(common: AVMetadataKey.commonKeyTitle.rawValue, keys: ["TITLE"])
        t.artist = await first(common: AVMetadataKey.commonKeyArtist.rawValue, keys: ["ARTIST"])
        t.album = await first(common: AVMetadataKey.commonKeyAlbumName.rawValue, keys: ["ALBUM"])
        t.albumArtist = await first(ids: ["itsk/aART", "id3/TPE2", "id3/TP2"], keys: ["ALBUMARTIST", "ALBUM ARTIST", "ALBUM_ARTIST"])
        t.genre = await first(ids: ["itsk/%A9gen", "id3/TCON", "id3/TCO", "itsk/gnre"], keys: ["GENRE"])
        t.date = await first(ids: ["itsk/%A9day", "id3/TDRC", "id3/TYER", "id3/TYE"], common: AVMetadataKey.commonKeyCreationDate.rawValue, keys: ["DATE", "YEAR"])
        t.trackNumber = await pair(["itsk/trkn", "id3/TRCK", "id3/TRK"], keys: ["TRACKNUMBER", "TRACK"])
        t.discNumber = await pair(["itsk/disk", "id3/TPOS", "id3/TPA"], keys: ["DISCNUMBER", "DISC"])
        t.lyrics = await first(ids: ["itsk/%A9lyr", "id3/USLT", "id3/ULT"], keys: ["LYRICS", "UNSYNCEDLYRICS"])
        t.musicBrainzTrackID = await first(keys: ["MUSICBRAINZ_TRACKID", "MusicBrainz Track Id", "http://musicbrainz.org"])
        t.musicBrainzAlbumID = await first(keys: ["MUSICBRAINZ_ALBUMID", "MusicBrainz Album Id"])
        t.replayGainTrackDB = await gain(["REPLAYGAIN_TRACK_GAIN", "replaygain_track_gain"])
        t.replayGainAlbumDB = await gain(["REPLAYGAIN_ALBUM_GAIN", "replaygain_album_gain"])
        if let art = byCommon[AVMetadataKey.commonKeyArtwork.rawValue], let data = try? await art.load(.dataValue) {
            t.artwork = [UInt8](data)
        }
        return t
    }
}
