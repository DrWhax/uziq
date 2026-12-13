import SwiftUI
import XCTest
@testable import Uziq

final class PlaybackUsabilityTests: XCTestCase {
    @MainActor
    func testBrowseStateKeepsIndependentFiltersPathsAndOffsets() {
        let state = BrowseState()
        state.filter(for: .albums).wrappedValue = "Album filter"
        state.filter(for: .artists).wrappedValue = "Artist filter"
        var path = NavigationPath()
        path.append(LocalBrowseRoute.artist("artist"))
        path.append(LocalBrowseRoute.album("album"))
        state.path(for: .artists).wrappedValue = path
        state.offsets["artist-artist"] = CGPoint(x: 0, y: 750)
        XCTAssertEqual(state.path(for: .artists).wrappedValue.count, 2)
        XCTAssertTrue(state.path(for: .albums).wrappedValue.isEmpty)
        XCTAssertEqual(state.filter(for: .albums).wrappedValue, "Album filter")
        XCTAssertEqual(state.filter(for: .artists).wrappedValue, "Artist filter")
        state.path(for: .albums).wrappedValue = NavigationPath()
        XCTAssertEqual(state.offsets["artist-artist"]?.y, 750)
        XCTAssertEqual(state.path(for: .artists).wrappedValue.count, 2)
    }

    @MainActor
    func testUndoReplacementAndClearRestoreQueueIdentityAndPersistence() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("queue-undo-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let queue = PlaybackQueueStore(sessionURL: url)
        let first = item("first"), second = item("second"), replacement = item("replacement")
        queue.replace(with: [first, second], startingAt: second)
        XCTAssertFalse(queue.canUndoQueueChange)
        queue.replace(with: replacement)
        XCTAssertTrue(queue.canUndoQueueChange)
        queue.undoQueueChange()
        XCTAssertEqual(queue.items, [first, second])
        XCTAssertEqual(queue.currentItem?.id, second.id)
        XCTAssertFalse(queue.canUndoQueueChange)
        queue.clear()
        XCTAssertTrue(queue.items.isEmpty)
        queue.undoQueueChange()
        XCTAssertEqual(queue.items, [first, second])
        XCTAssertEqual(queue.currentItem?.id, second.id)
        let restored = PlaybackQueueStore(sessionURL: url)
        XCTAssertEqual(restored.items, [first, second])
        XCTAssertEqual(restored.currentItem?.id, second.id)
    }

    @MainActor
    func testUndoClearUpcomingAndNoOpDoNotLosePreviousQueue() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("queue-upcoming-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let queue = PlaybackQueueStore(sessionURL: url)
        let first = item("first"), second = item("second")
        queue.replace(with: [first, second])
        queue.clearUpcoming()
        queue.clearUpcoming()
        queue.undoQueueChange()
        XCTAssertEqual(queue.items, [first, second])
        XCTAssertEqual(queue.currentItem?.id, first.id)
    }

    @MainActor
    func testMissingFileDoesNotLoopWithRepeatAllAndIssueSurvivesReplacement() async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("queue-missing-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let queue = PlaybackQueueStore(sessionURL: url)
        let missing = item("missing")
        queue.repeatMode = .all
        queue.replace(with: missing)
        for _ in 0..<5 { await Task.yield() }
        XCTAssertEqual(queue.currentItem?.id, missing.id)
        XCTAssertEqual(queue.issue(source: .local, id: "missing")?.missingFile, true)
        queue.replace(with: item("other"))
        XCTAssertNotNil(queue.issue(source: .local, id: "missing"))
        XCTAssertNil(queue.issue(source: .spotify, id: "missing"))
    }

    @MainActor
    func testLateCompletionDoesNotAdvanceAFailedQueueItem() async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("queue-late-completion-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let queue = PlaybackQueueStore(sessionURL: url)
        let first = item("first"), second = item("second")
        queue.replace(with: [first, second])
        NotificationCenter.default.post(name: .uziqPlaybackItemFinished, object: nil)
        for _ in 0..<5 { await Task.yield() }
        XCTAssertEqual(queue.currentItem?.id, first.id)
    }

    @MainActor
    func testUnchangedQueueWritesOnlyPositionCheckpoint() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("queue-checkpoint-\(UUID()).json")
        let checkpointURL = url.deletingLastPathComponent()
            .appendingPathComponent(url.deletingPathExtension().lastPathComponent + "-position.json")
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: checkpointURL)
        }
        let queue = PlaybackQueueStore(sessionURL: url)
        let first = item("first"), second = item("second")
        queue.replace(with: [first, second], startingAt: second)
        let sessionAfterReplace = try Data(contentsOf: url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: checkpointURL.path))

        // Re-assigning the same shuffle state persists without changing the queue.
        queue.shuffleEnabled = queue.shuffleEnabled
        XCTAssertEqual(try Data(contentsOf: url), sessionAfterReplace)
        XCTAssertTrue(FileManager.default.fileExists(atPath: checkpointURL.path))

        // A newer checkpoint position for the current item wins on restore.
        try Data(#"{"itemID":"\#(second.id.uuidString)","position":42.5}"#.utf8).write(to: checkpointURL)
        XCTAssertEqual(PlaybackQueueStore(sessionURL: url).restoredPosition, 42.5, accuracy: 0.001)

        // A checkpoint for another item is ignored.
        try Data(#"{"itemID":"\#(first.id.uuidString)","position":99}"#.utf8).write(to: checkpointURL)
        XCTAssertNotEqual(PlaybackQueueStore(sessionURL: url).restoredPosition, 99)

        // Volume changes (slider drags) also go to the checkpoint only.
        queue.volume = 0.3
        queue.volume = 0.35
        XCTAssertEqual(try Data(contentsOf: url), sessionAfterReplace)
        XCTAssertEqual(PlaybackQueueStore(sessionURL: url).volume, 0.35, accuracy: 0.001)

        // A real change rewrites the session and drops the stale checkpoint.
        queue.repeatMode = .all
        XCTAssertNotEqual(try Data(contentsOf: url), sessionAfterReplace)
        XCTAssertFalse(FileManager.default.fileExists(atPath: checkpointURL.path))
        XCTAssertEqual(PlaybackQueueStore(sessionURL: url).repeatMode, .all)
        XCTAssertEqual(PlaybackQueueStore(sessionURL: url).volume, 0.35, accuracy: 0.001)
    }

    private func item(_ id: String) -> UnifiedQueueItem {
        UnifiedQueueItem(historyLocalID: id, url: URL(fileURLWithPath: "/tmp/nonexistent-\(id).flac"), title: id, artist: "Artist", album: "Album")
    }
}

final class DiskWriteWindowTests: XCTestCase {
    func testWarnsOncePerWindowWhenHourlyWritesExceedThreshold() {
        let mb: UInt64 = 1_024 * 1_024
        let start = Date(timeIntervalSince1970: 0)
        var window = DiskWriteWindow(window: 3_600, thresholdBytes: 250 * mb)

        // Steady 10 MB per 5 minutes (120 MB/hour) never warns.
        for step in 0...24 {
            XCTAssertNil(window.record(cumulativeBytes: UInt64(step) * 10 * mb, at: start.addingTimeInterval(Double(step) * 300)))
        }
        // A 268 MB burst warns immediately, even within a partial window.
        let burstTime = start.addingTimeInterval(25 * 300)
        let warning = window.record(cumulativeBytes: 240 * mb + 268 * mb, at: burstTime)
        // Window starts at the 130 MB sample from exactly an hour earlier.
        XCTAssertEqual(warning?.bytes, 508 * mb - 130 * mb)
        XCTAssertEqual(warning?.span, 3_600)
        // A second burst within the hour is not logged again.
        XCTAssertNil(window.record(cumulativeBytes: 1_000 * mb, at: burstTime.addingTimeInterval(300)))
        // After an hour, sustained high writes warn again.
        XCTAssertNotNil(window.record(cumulativeBytes: 2_000 * mb, at: burstTime.addingTimeInterval(3_600)))
    }
}

final class DiskWriteActivityLogTests: XCTestCase {
    private let mb: UInt64 = 1_024 * 1_024

    func testSummaryRanksActivitiesAndFlagsUnexpectedWriter() {
        let start = Date(timeIntervalSince1970: 1_000)
        var log = DiskWriteActivityLog()
        log.record(.libraryRefresh, bytes: 268 * mb, at: start.addingTimeInterval(-10)) // before the window
        log.record(.libraryRefresh, bytes: 268 * mb, at: start.addingTimeInterval(60))
        log.record(.libraryRefresh, bytes: 268 * mb, at: start.addingTimeInterval(120))
        log.record(.playbackSession, bytes: 1 * mb, at: start.addingTimeInterval(180))

        let summary = log.summary(since: start, windowBytes: 600 * mb)
        let lines = summary.components(separatedBy: "\n")
        XCTAssertTrue(lines[0].contains("Library refresh ×2"), summary)
        XCTAssertTrue(lines[0].contains("should be tiny"), summary)
        XCTAssertTrue(lines[1].contains("Playback session save ×1"), summary)
        XCTAssertTrue(lines[2].hasPrefix("  Unattributed:"), summary)
        XCTAssertTrue(summary.contains("Library refresh, which should write almost nothing. Likely a bug."), summary)
    }

    func testSummaryTreatsRescanAsNormalAndUntrackedWritesAsSuspicious() {
        let start = Date(timeIntervalSince1970: 0)
        var log = DiskWriteActivityLog()
        log.record(.libraryRescan, bytes: 500 * mb, at: start)
        XCTAssertTrue(log.summary(since: start, windowBytes: 520 * mb).contains("normally writes a lot"))
        XCTAssertTrue(log.summary(since: start, windowBytes: 2_000 * mb).contains("code that isn't tracked here"))

        log.prune(before: start.addingTimeInterval(1))
        XCTAssertTrue(log.summary(since: start, windowBytes: 300 * mb).contains("code that isn't tracked here"))
    }
}
