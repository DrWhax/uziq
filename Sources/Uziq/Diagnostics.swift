import Darwin
import Foundation

final class DiagnosticsLog: @unchecked Sendable {
    static let shared = DiagnosticsLog()

    private let lock = NSLock()
    private let fileURL: URL
    private let previousFileURL: URL
    private let maximumFileBytes: UInt64 = 512 * 1_024

    private init() {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Uziq", isDirectory: true)
            .appendingPathComponent("Logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        fileURL = directory.appendingPathComponent("uziq.log")
        previousFileURL = directory.appendingPathComponent("uziq.previous.log")
    }

    func record(_ category: String, _ message: String) {
        let line = "\(Self.timestamp(for: .now)) [\(category)] \(Self.redact(message))\n"
        guard let data = line.data(using: .utf8) else { return }

        lock.lock()
        defer { lock.unlock() }
        rotateIfNeeded(adding: UInt64(data.count))
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            FileManager.default.createFile(atPath: fileURL.path, contents: data)
            return
        }
        guard let handle = try? FileHandle(forWritingTo: fileURL) else { return }
        defer { try? handle.close() }
        do {
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } catch {
            // Diagnostics must never interfere with playback or app shutdown.
        }
    }

    func recentText(maximumBytes: Int = 128 * 1_024) -> String {
        lock.lock()
        defer { lock.unlock() }
        let data = [previousFileURL, fileURL]
            .compactMap { try? Data(contentsOf: $0) }
            .reduce(into: Data()) { $0.append($1) }
        let suffix = data.suffix(maximumBytes)
        return String(decoding: suffix, as: UTF8.self)
    }

    private func rotateIfNeeded(adding bytes: UInt64) {
        let currentBytes = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize)
            .map(UInt64.init) ?? 0
        guard currentBytes + bytes > maximumFileBytes else { return }
        try? FileManager.default.removeItem(at: previousFileURL)
        try? FileManager.default.moveItem(at: fileURL, to: previousFileURL)
    }

    nonisolated static func redact(_ value: String) -> String {
        // The container path starts with the real home path, so replace it first.
        var redacted = value.replacingOccurrences(
            of: FileManager.default.homeDirectoryForCurrentUser.path,
            with: "~"
        ).replacingOccurrences(of: UserHome.url.path, with: "~")
        let patterns = [
            "(?i)(access_token|refresh_token|authorization|password|secret)([=: ]+)[^\\s,;]+",
            "(?i)(bearer\\s+)[A-Za-z0-9._~-]+",
            "(https?://)[^/@\\s]+:[^/@\\s]+@"
        ]
        for pattern in patterns {
            redacted = redacted.replacingOccurrences(
                of: pattern,
                with: "$1<redacted>",
                options: .regularExpression
            )
        }
        return redacted
    }

    private static func timestamp(for date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}

@MainActor
enum DiagnosticsReport {
    static func make(
        library: LibraryStore,
        playback: PlaybackEngine,
        bandcamp: BandcampStore,
        spotify: SpotifyStore,
        jellyfin: JellyfinStore,
        queue: PlaybackQueueStore
    ) -> String {
        let process = ProcessInfo.processInfo
        let bundle = Bundle.main
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development"
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "development"
        let sourceCounts = Dictionary(grouping: queue.items, by: \UnifiedQueueItem.source)
            .mapValues(\.count)
        let folderNames = library.folderRoots.map(\.lastPathComponent).sorted()
        let currentSource = queue.currentItem?.source.title ?? "None"
        let currentDuration = queue.duration.isFinite ? queue.duration : 0
        let currentPosition = queue.currentTime.isFinite ? queue.currentTime : 0
        let errors = [
            ("Library", library.lastError),
            ("Playback", queue.error),
            ("Bandcamp", bandcamp.error ?? bandcamp.collectionError ?? bandcamp.authError),
            ("Spotify", spotify.error ?? spotify.playbackMessage),
            ("Jellyfin", jellyfin.error)
        ].compactMap { label, value in
            value.map { "\(label): \(DiagnosticsLog.redact($0))" }
        }

        let recentEvents = DiagnosticsLog.shared.recentText()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = [
            "Uziq Diagnostics",
            "Generated: \(ISO8601DateFormatter().string(from: .now))",
            "",
            "Application",
            "Version: \(version) (\(build))",
            "Bundle: \(bundle.bundleIdentifier ?? "SwiftPM development executable")",
            "Packaged app: \(bundle.bundleURL.pathExtension == "app" ? "Yes" : "No")",
            "Architecture: \(architecture)",
            "Operating system: \(process.operatingSystemVersionString)",
            "System uptime: \(Int(process.systemUptime)) seconds",
            "Thermal state: \(thermalState(process.thermalState))",
            "Processor count: \(process.processorCount)",
            "System memory: \(ByteCountFormatter.string(fromByteCount: Int64(process.physicalMemory), countStyle: .memory))",
            "Process resident memory: \(processResidentMemory)",
            "Disk writes since launch: \(DiskWriteMonitor.bytesWrittenSinceLaunch().map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) } ?? "Unknown")",
            "",
            "Library",
            "Tracks: \(library.tracks.count)",
            "Folders: \(library.folderRoots.count)\(folderNames.isEmpty ? "" : " (\(folderNames.joined(separator: ", "))) ")",
            "Initial load complete: \(yesNo(library.isInitialLoadComplete))",
            "Scanning: \(yesNo(library.isScanning))",
            "Artwork enrichment: \(yesNo(library.isEnrichingArtwork))",
            "Artist artwork enrichment: \(yesNo(library.isEnrichingArtistArtwork))",
            "",
            "Services",
            "Bandcamp authenticated: \(yesNo(bandcamp.isAuthenticated))",
            "Bandcamp collection items: \(bandcamp.ownedResults.count)",
            "Bandcamp wishlist items: \(bandcamp.wishlistResults.count)",
            "Bandcamp followed artists: \(bandcamp.followedArtists.count)",
            "Bandcamp account feed releases: \(bandcamp.accountNewReleases.count)",
            "Bandcamp cache: \(byteCount(bandcamp.cacheBytes)) in \(bandcamp.cachedFileCount) files",
            "Spotify Web API connected: \(yesNo(spotify.isAuthorized))",
            "Spotify playback engine: \(spotify.librespot.status.title)",
            "Spotify helper bundled: \(yesNo(spotify.librespot.isUsingBundledExecutable))",
            "Spotify local transport control: \(yesNo(spotify.librespot.supportsDirectControl))",
            "Jellyfin connected: \(yesNo(jellyfin.isConnected))",
            "Jellyfin server name: \(jellyfin.serverName ?? "Unavailable")",
            "Jellyfin cache: \(byteCount(jellyfin.cacheBytes)) in \(jellyfin.cachedFileCount) files",
            "",
            "Playback",
            "Source: \(currentSource)",
            "Playing: \(yesNo(queue.isPlaying))",
            "Position: \(String(format: "%.1f", currentPosition)) / \(String(format: "%.1f", currentDuration)) seconds",
            "Queue items: \(queue.items.count)",
            "Queue sources: \(PlaybackSource.allCases.map { "\($0.title)=\(sourceCounts[$0, default: 0])" }.joined(separator: ", "))",
            "Shuffle: \(yesNo(queue.shuffleEnabled))",
            "Repeat: \(queue.repeatMode.title)",
            "Audio output: \(playback.activeOutputDeviceName)",
            "Audio output selection: \(playback.selectedOutputDeviceUID == AudioOutputSelection.systemDefaultUID ? "System Default" : "Specific device")",
            "Equalizer: \(playback.equalizerEnabled ? playback.equalizerPreset.title : "Off")",
            "",
            "Current errors",
            errors.isEmpty ? "None" : errors.joined(separator: "\n"),
            "",
            "Recent events",
            recentEvents.isEmpty ? "No events recorded" : recentEvents,
            "",
            "Privacy note: credentials, access tokens, full home paths, raw librespot output, and complete local file paths are not included."
        ]
        return lines.joined(separator: "\n") + "\n"
    }

    nonisolated private static var architecture: String {
#if arch(arm64)
        "arm64"
#elseif arch(x86_64)
        "x86_64"
#else
        "unknown"
#endif
    }

    nonisolated private static var processResidentMemory: String {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return "Unavailable" }
        return ByteCountFormatter.string(fromByteCount: Int64(info.resident_size), countStyle: .memory)
    }

    nonisolated private static func thermalState(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: "Nominal"
        case .fair: "Fair"
        case .serious: "Serious"
        case .critical: "Critical"
        @unknown default: "Unknown"
        }
    }

    nonisolated private static func yesNo(_ value: Bool) -> String { value ? "Yes" : "No" }
    nonisolated private static func byteCount(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }
}

/// Sliding one-hour window over the process's cumulative disk writes. Normal use
/// writes a few MB an hour; a bug that rewrites the library or spills large
/// queries to temp files writes hundreds of MB, which is easy to miss.
struct DiskWriteWindow: Sendable {
    static let defaultThresholdBytes: UInt64 = 250 * 1_024 * 1_024

    let window: TimeInterval
    let thresholdBytes: UInt64
    private var samples: [(date: Date, bytes: UInt64)] = []
    private var lastWarning: Date?

    init(window: TimeInterval = 60 * 60, thresholdBytes: UInt64 = defaultThresholdBytes) {
        self.window = window
        self.thresholdBytes = thresholdBytes
    }

    /// Adds a cumulative byte count. Returns the bytes written within the window
    /// when they exceed the threshold, at most once per window.
    mutating func record(cumulativeBytes bytes: UInt64, at date: Date) -> (bytes: UInt64, span: TimeInterval)? {
        samples.append((date, bytes))
        // Keep one sample at or before the window start so the span covers the full window.
        while samples.count > 1, date.timeIntervalSince(samples[1].date) >= window {
            samples.removeFirst()
        }
        guard let oldest = samples.first, bytes >= oldest.bytes else { return nil }
        let written = bytes - oldest.bytes
        guard written > thresholdBytes else { return nil }
        if let lastWarning, date.timeIntervalSince(lastWarning) < window { return nil }
        lastWarning = date
        return (written, date.timeIntervalSince(oldest.date))
    }
}

/// App activities whose disk writes are measured, so a high-write warning can
/// say where the bytes went.
enum DiskWriteActivity: String, CaseIterable, Sendable {
    case libraryRefresh
    case libraryRescan
    case folderChanges
    case albumArtwork
    case artistArtwork
    case playbackSession
    case jellyfinCaching
    case bandcampCaching

    var title: String {
        switch self {
        case .libraryRefresh: "Library refresh"
        case .libraryRescan: "Library rescan"
        case .folderChanges: "Folder change check"
        case .albumArtwork: "Album artwork lookup"
        case .artistArtwork: "Artist artwork lookup"
        case .playbackSession: "Playback session save"
        case .jellyfinCaching: "Jellyfin audio caching"
        case .bandcampCaching: "Bandcamp audio caching"
        }
    }

    /// Whether heavy writes are normal for this activity (rewriting tracks with
    /// artwork, downloading audio) rather than a sign of a bug.
    var isExpectedToWriteHeavily: Bool {
        switch self {
        case .libraryRescan, .folderChanges, .albumArtwork, .artistArtwork, .jellyfinCaching, .bandcampCaching: true
        case .libraryRefresh, .playbackSession: false
        }
    }
}

/// Disk writes measured around each activity. Measurements are approximate:
/// writes from anything running at the same time are counted too.
struct DiskWriteActivityLog: Sendable {
    private var entries: [(date: Date, activity: DiskWriteActivity, bytes: UInt64)] = []

    mutating func record(_ activity: DiskWriteActivity, bytes: UInt64, at date: Date) {
        entries.append((date, activity, bytes))
    }

    mutating func prune(before date: Date) {
        entries.removeAll { $0.date < date }
    }

    func summary(since start: Date, windowBytes: UInt64) -> String {
        var totals: [DiskWriteActivity: (count: Int, bytes: UInt64)] = [:]
        for entry in entries where entry.date >= start {
            let current = totals[entry.activity] ?? (0, 0)
            totals[entry.activity] = (current.count + 1, current.bytes + entry.bytes)
        }
        let ranked = totals.sorted { $0.value.bytes > $1.value.bytes }
        let attributed = ranked.reduce(UInt64(0)) { $0 + $1.value.bytes }
        let unattributed = windowBytes > attributed ? windowBytes - attributed : 0

        var lines = ranked.map { activity, total in
            let note = activity.isExpectedToWriteHeavily ? "normally heavy" : "should be tiny"
            return "  \(activity.title) ×\(total.count): \(Self.format(total.bytes)) (\(note))"
        }
        lines.append("  Unattributed: \(Self.format(unattributed))")

        let verdict: String
        if let top = ranked.first, top.value.bytes >= unattributed {
            verdict = top.key.isExpectedToWriteHeavily
                ? "Most writes came from \(top.key.title), which normally writes a lot. Probably fine unless this repeats every hour."
                : "Most writes came from \(top.key.title), which should write almost nothing. Likely a bug."
        } else {
            verdict = "Most writes came from code that isn't tracked here. Likely a bug."
        }
        lines.append("  Verdict: \(verdict)")
        return lines.joined(separator: "\n")
    }

    static func format(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
    }
}

/// Snapshot of the process's disk-write counter, taken when an activity starts.
struct DiskWriteMark: Sendable {
    fileprivate let bytes: UInt64?
}

/// Samples this process's physical disk writes and logs a warning when they run
/// above `DiskWriteWindow.defaultThresholdBytes` per hour.
final class DiskWriteMonitor: @unchecked Sendable {
    static let shared = DiskWriteMonitor()

    private let queue = DispatchQueue(label: "uziq.disk-write-monitor", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var window = DiskWriteWindow()
    private var activities = DiskWriteActivityLog()

    static func mark() -> DiskWriteMark {
        DiskWriteMark(bytes: bytesWrittenSinceLaunch())
    }

    /// Credits the bytes written since `mark` to `activity`.
    func attribute(_ activity: DiskWriteActivity, since mark: DiskWriteMark) {
        guard let start = mark.bytes,
              let end = Self.bytesWrittenSinceLaunch(),
              end > start else { return }
        let date = Date.now
        queue.async { [self] in activities.record(activity, bytes: end - start, at: date) }
    }

    static func bytesWrittenSinceLaunch() -> UInt64? {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        return result == 0 ? info.ri_diskio_byteswritten : nil
    }

    func start(interval: TimeInterval = 5 * 60) {
        queue.async { [self] in
            guard timer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: interval, leeway: .seconds(30))
            timer.setEventHandler { [weak self] in self?.sample() }
            self.timer = timer
            timer.resume()
        }
    }

    private func sample() {
        let now = Date.now
        activities.prune(before: now.addingTimeInterval(-2 * window.window))
        guard let bytes = Self.bytesWrittenSinceLaunch(),
              let warning = window.record(cumulativeBytes: bytes, at: now) else { return }
        let minutes = max(1, Int((warning.span / 60).rounded()))
        DiagnosticsLog.shared.record(
            "disk",
            "High disk writes: \(DiskWriteActivityLog.format(warning.bytes)) in the last \(minutes) min "
                + "(\(DiskWriteActivityLog.format(bytes)) since launch). Activity in this window:\n"
                + activities.summary(since: now.addingTimeInterval(-warning.span), windowBytes: warning.bytes)
        )
    }
}

/// The user's real home folder. In the App Sandbox, `homeDirectoryForCurrentUser`
/// and `NSHomeDirectory()` return the app's container instead.
enum UserHome {
    static let url: URL = {
        if let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: directory), isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }()
}
