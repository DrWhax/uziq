import Foundation
import SQLite3
import XCTest
@testable import Uziq
@testable import UziqAudioService

/// Opt-in check before changing how tags are read: rereads every track of a
/// copy of a real library database with the current MetadataReader and
/// reports where the result differs from what the library holds. Set
/// UZIQ_LIBRARY_SNAPSHOT to the copy and, optionally, UZIQ_LIBRARY_REPORT to a
/// file for the full list.
final class LibraryRescanComparisonTests: XCTestCase {
    private struct Row {
        let path: String
        var fields: [String: String]
        let duration: Double
        let artwork: Data?
    }

    private static let textFields = [
        "title", "artist", "album_artist", "album", "genre", "year",
        "track_number", "disc_number", "lyrics", "mb_recording_id", "mb_release_id",
    ]

    func testRescanAgreesWithTheLibrary() async throws {
        guard let snapshot = ProcessInfo.processInfo.environment["UZIQ_LIBRARY_SNAPSHOT"] else {
            throw XCTSkip("set UZIQ_LIBRARY_SNAPSHOT")
        }
        let rows = try readRows(snapshot)
        let worker = AudioWorker(localService: AudioService())
        var differences: [String: [String]] = [:]
        var missing = 0
        var failed: [String] = []
        let started = Date()

        for row in rows {
            let url = URL(fileURLWithPath: row.path)
            guard FileManager.default.fileExists(atPath: row.path) else {
                missing += 1
                continue
            }
            let metadata: TrackMetadata
            do {
                metadata = try await MetadataReader.read(url, worker: worker)
            } catch {
                failed.append("\(row.path): \(error.localizedDescription)")
                continue
            }
            let new: [String: String] = [
                "title": metadata.title, "artist": metadata.artist, "album_artist": metadata.albumArtist,
                "album": metadata.album, "genre": metadata.genre, "year": metadata.year,
                "track_number": metadata.trackNumber.map(String.init) ?? "",
                "disc_number": metadata.discNumber.map(String.init) ?? "",
                "lyrics": metadata.lyrics ?? "", "mb_recording_id": metadata.musicBrainzRecordingID ?? "",
                "mb_release_id": metadata.musicBrainzReleaseID ?? "",
            ]
            let name = url.lastPathComponent
            for field in Self.textFields where (row.fields[field] ?? "") != (new[field] ?? "") {
                let old = (row.fields[field] ?? "").prefix(60)
                let value = (new[field] ?? "").prefix(60)
                differences[field, default: []].append("\(name): \"\(old)\" -> \"\(value)\"")
            }
            if abs(row.duration - metadata.duration) > 0.1 {
                differences["duration", default: []].append(String(format: "%@: %.2f -> %.2f", name, row.duration, metadata.duration))
            }
            if row.artwork != metadata.artworkData {
                let describe = { (data: Data?) in data.map { "\($0.count) bytes" } ?? "none" }
                differences["artwork", default: []].append("\(name): \(describe(row.artwork)) -> \(describe(metadata.artworkData))")
            }
        }

        var report = "Reread \(rows.count - missing) of \(rows.count) tracks in \(String(format: "%.1f", Date().timeIntervalSince(started))) s; \(missing) files missing, \(failed.count) failed.\n"
        for failure in failed { report += "FAILED \(failure)\n" }
        for (field, list) in differences.sorted(by: { $0.key < $1.key }) {
            report += "\n\(field): \(list.count) differ\n"
            for line in list { report += "  \(line)\n" }
        }
        if let path = ProcessInfo.processInfo.environment["UZIQ_LIBRARY_REPORT"] {
            try report.write(toFile: path, atomically: true, encoding: .utf8)
        }
        print(report.split(separator: "\n").filter { !$0.hasPrefix("  ") }.joined(separator: "\n"))
        XCTAssertTrue(failed.isEmpty, "some tracks could not be read")
    }

    private func readRows(_ path: String) throws -> [Row] {
        var database: OpaquePointer?
        guard sqlite3_open_v2(path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            throw XCTSkip("cannot open \(path)")
        }
        defer { sqlite3_close(database) }
        let columns = Self.textFields.joined(separator: ", ")
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "SELECT path, duration, artwork, \(columns) FROM tracks", -1, &statement, nil) == SQLITE_OK else {
            throw XCTSkip("unexpected schema")
        }
        defer { sqlite3_finalize(statement) }
        var rows: [Row] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            let text = { (index: Int32) -> String in
                sqlite3_column_text(statement, index).map { String(cString: $0) } ?? ""
            }
            var artwork: Data?
            if let bytes = sqlite3_column_blob(statement, 2) {
                artwork = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 2)))
            }
            var fields: [String: String] = [:]
            for (offset, field) in Self.textFields.enumerated() { fields[field] = text(Int32(3 + offset)) }
            rows.append(Row(path: text(0), fields: fields, duration: sqlite3_column_double(statement, 1), artwork: artwork))
        }
        return rows
    }
}
