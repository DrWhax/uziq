import Foundation
import UziqAudioProtocol

/// Reads a track's tags and stream details. The sandboxed audio worker parses
/// the file; the app only fills in fallbacks (title from the file name, album
/// artist from the artist).
struct MetadataReader: Sendable {
    private static let audioExtensions: Set<String> = [
        "mp3", "wav", "flac", "m4a", "m4b", "aac", "aiff", "aif", "alac", "ogg", "oga"
    ]

    static func supports(_ url: URL) -> Bool {
        audioExtensions.contains(url.pathExtension.lowercased())
    }

    static func read(_ url: URL, worker: AudioWorker = .shared) async throws -> TrackMetadata {
        guard supports(url) else { throw UziqError.unsupportedFile(url) }
        let values = try? FileManager.default.attributesOfItem(atPath: url.path)
        let modifiedAt = (values?[.modificationDate] as? Date) ?? .now
        let fileSize = (values?[.size] as? NSNumber)?.int64Value ?? 0
        let metadata = try await worker.metadata(for: url)
        return trackMetadata(from: metadata, url: url, modifiedAt: modifiedAt, fileSize: fileSize)
    }

    static func trackMetadata(from metadata: AudioFileMetadata, url: URL, modifiedAt: Date, fileSize: Int64) -> TrackMetadata {
        let stream = metadata.stream
        let artist = clean(metadata.artist) ?? ""
        var duration = 0.0
        if let stream, let frames = stream.totalFrames, stream.sampleRate > 0 {
            duration = Double(frames) / stream.sampleRate
        }
        return TrackMetadata(
            url: url,
            fileName: url.deletingPathExtension().lastPathComponent,
            title: clean(metadata.title) ?? url.deletingPathExtension().lastPathComponent,
            artist: artist,
            albumArtist: clean(metadata.albumArtist) ?? artist,
            album: clean(metadata.album) ?? "",
            genre: clean(metadata.genre) ?? "",
            year: clean(metadata.date) ?? "",
            trackNumber: metadata.trackNumber,
            discNumber: metadata.discNumber,
            duration: duration.isFinite ? max(0, duration) : 0,
            codec: url.pathExtension.uppercased(),
            bitrate: stream?.bitrate,
            sampleRate: stream?.sampleRate,
            replayGainTrackDB: finite(metadata.replayGainTrackDB),
            replayGainAlbumDB: finite(metadata.replayGainAlbumDB),
            artworkData: metadata.artwork,
            lyrics: clean(metadata.lyrics),
            musicBrainzRecordingID: clean(metadata.musicBrainzTrackID),
            musicBrainzReleaseID: clean(metadata.musicBrainzAlbumID),
            acoustID: nil,
            modifiedAt: modifiedAt,
            fileSize: fileSize
        )
    }

    private static func clean(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    /// ReplayGain beyond ±64 dB is nonsense; ignore it rather than blast or mute.
    private static func finite(_ value: Double?) -> Double? {
        guard let value, value.isFinite, abs(value) <= 64 else { return nil }
        return value
    }
}
