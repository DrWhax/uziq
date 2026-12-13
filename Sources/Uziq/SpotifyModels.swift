import Foundation

enum SearchProvider: String, CaseIterable, Identifiable {
    case local
    case bandcamp
    case spotify
    case jellyfin

    var id: String { rawValue }

    var title: String {
        switch self {
        case .local: "My Library"
        case .bandcamp: "Bandcamp"
        case .spotify: "Spotify"
        case .jellyfin: "Jellyfin"
        }
    }
}

enum SpotifyItemKind: String, Codable, Sendable {
    case track
    case album
    case artist
    case playlist

    var title: String { rawValue.capitalized }

    var systemImage: String {
        switch self {
        case .track: "music.note"
        case .album: "square.stack"
        case .artist: "person.fill"
        case .playlist: "rectangle.stack.fill"
        }
    }
}

enum SpotifyArtistPageSection: String, CaseIterable, Identifiable {
    case albums
    case radio

    var id: String { rawValue }
    var title: String { rawValue.capitalized }
}

struct SpotifyCatalogItem: Identifiable, Codable, Hashable, Sendable {
    let id: String
    let name: String
    let subtitle: String
    let uri: String
    let kind: SpotifyItemKind
    let artworkURL: URL?
    let durationMS: Int?
    let itemCount: Int?

    var durationText: String? {
        guard let durationMS else { return nil }
        let totalSeconds = durationMS / 1_000
        return String(format: "%d:%02d", totalSeconds / 60, totalSeconds % 60)
    }
}

struct SpotifyPlaybackSnapshot: Equatable, Sendable {
    let itemID: String
    let title: String
    let artist: String
    let album: String
    let artworkURL: URL?
    let duration: Double
    let progress: Double
    let isPlaying: Bool
    let deviceName: String
    let observedAt: Date

    func effectiveProgress(at date: Date) -> Double {
        let elapsed = isPlaying ? max(0, date.timeIntervalSince(observedAt)) : 0
        return min(duration, max(0, progress + elapsed))
    }
}

enum LibrespotStatus: Equatable, Sendable {
    case unavailable
    case stopped
    case starting
    case authenticating
    case ready
    case failed(String)

    var title: String {
        switch self {
        case .unavailable: "librespot not found"
        case .stopped: "Stopped"
        case .starting: "Starting…"
        case .authenticating: "Waiting for Spotify login…"
        case .ready: "Ready"
        case .failed(let message): message
        }
    }

    var isRunning: Bool {
        switch self {
        case .starting, .authenticating, .ready: true
        case .unavailable, .stopped, .failed: false
        }
    }
}

enum LibrespotPlayerEvent: String, Equatable, Sendable {
    case trackChanged = "track_changed"
    case playing
    case paused
    case seeked
    case stopped
}

enum SpotifyHelperCompletionAction: Equatable, Sendable {
    case advanceUziqQueue
    case advanceHelperContext
    case stop
}

/// Counts tracks the Spotify helper could not stream, so a playlist where every
/// track fails stops after a few instead of being skipped end to end.
struct UnavailableTrackTracker: Equatable, Sendable {
    static let limit = 3

    enum Outcome: Equatable {
        /// Late event after the limit stopped playback, or after another provider took over.
        case ignore
        case skip(consecutiveCount: Int)
        case stop(consecutiveCount: Int)
    }

    private(set) var consecutiveCount = 0
    /// Playback was stopped by the limit. librespot can still report loads and
    /// failures; they must not replace the explanation or restart the spinner.
    private(set) var isStopped = false
    /// Uziq advances its own queue past an unavailable track by restarting the
    /// helper; that restart keeps counting instead of resetting.
    private var keepsCountForNextStart = false

    mutating func trackUnavailable(isSuppressed: Bool, advancesWithUziqQueue: Bool) -> Outcome {
        guard !isStopped, !isSuppressed else { return .ignore }
        consecutiveCount += 1
        if consecutiveCount >= Self.limit {
            isStopped = true
            keepsCountForNextStart = false
            return .stop(consecutiveCount: consecutiveCount)
        }
        keepsCountForNextStart = advancesWithUziqQueue
        return .skip(consecutiveCount: consecutiveCount)
    }

    /// The helper starts loading: a new request, or Uziq advancing its queue.
    mutating func helperStarted() {
        if keepsCountForNextStart {
            keepsCountForNextStart = false
            isStopped = false
        } else {
            reset()
        }
    }

    /// Returns false when the event is a late one after the limit stopped playback.
    mutating func trackStartedPlaying() -> Bool {
        guard !isStopped else { return false }
        consecutiveCount = 0
        return true
    }

    /// Play, Retry, or another provider taking over.
    mutating func reset() {
        consecutiveCount = 0
        isStopped = false
        keepsCountForNextStart = false
    }
}

struct LibrespotIPCEvent: Decodable, Equatable, Sendable {
    let event: String
    let state: String?
    let username: String?
    let uri: String?
    let title: String?
    let artist: String?
    let album: String?
    let artworkURL: URL?
    let durationMS: UInt32?
    let positionMS: UInt32?
    let message: String?

    enum CodingKeys: String, CodingKey {
        case event, state, username, uri, title, artist, album, message
        case artworkURL = "artwork_url"
        case durationMS = "duration_ms"
        case positionMS = "position_ms"
    }
}

struct LibrespotIPCCommand: Encodable, Equatable, Sendable {
    let command: String
    var uri: String? = nil
    var uris: [String]? = nil
    var offsetURI: String? = nil
    var positionMS: UInt32? = nil
    var volume: Double? = nil

    enum CodingKeys: String, CodingKey {
        case command, uri, uris, volume
        case offsetURI = "offset_uri"
        case positionMS = "position_ms"
    }

    static func loadContext(
        _ uri: String,
        offsetURI: String? = nil,
        positionMS: UInt32 = 0
    ) -> Self {
        Self(
            command: "load_context",
            uri: uri,
            offsetURI: offsetURI,
            positionMS: positionMS
        )
    }

    static func loadTracks(
        _ uris: [String],
        offsetURI: String? = nil,
        positionMS: UInt32 = 0
    ) -> Self {
        Self(
            command: "load_tracks",
            uris: uris,
            offsetURI: offsetURI,
            positionMS: positionMS
        )
    }

    static func transport(_ command: String) -> Self {
        Self(command: command)
    }

    func resuming(trackURI: String?, positionMS: UInt32) -> Self {
        var result = self
        result.offsetURI = trackURI ?? offsetURI
        result.positionMS = positionMS
        return result
    }

    static func seek(positionMS: UInt32) -> Self {
        Self(command: "seek", positionMS: positionMS)
    }

    static func setVolume(_ volume: Double) -> Self {
        Self(command: "set_volume", volume: volume)
    }
}
