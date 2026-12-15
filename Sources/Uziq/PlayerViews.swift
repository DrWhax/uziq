import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct NowPlayingView: View {
    @Environment(PlaybackQueueStore.self) private var queue
    @Environment(PlaybackEngine.self) private var playback
    @Environment(SpotifyStore.self) private var spotify
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        HStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 22) {
                    HStack {
                        Label(queue.currentItem?.source.title ?? "Uziq", systemImage: queue.currentItem?.source.systemImage ?? "music.note")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                    }

                    currentArtwork
                        .frame(width: 300, height: 300)
                        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .shadow(color: .black.opacity(0.24), radius: 22, y: 10)

                    VStack(spacing: 6) {
                        Text(currentTitle).font(.title.weight(.bold)).lineLimit(2)
                        Text(currentArtist).font(.title3).foregroundStyle(.secondary)
                        Text(currentAlbum).font(.subheadline).foregroundStyle(.tertiary)
                    }
                    .multilineTextAlignment(.center)

                    PlayerLibraryMenu(onNavigate: { dismiss() })

                    PlayerTimeline(height: 42)
                    ZStack {
                        PlayerTransportControls()
                        HStack {
                            ReplayTrackButton()
                            Spacer()
                            RandomPlaybackMenu()
                        }
                        .frame(maxWidth: .infinity)
                    }

                    HStack(spacing: 10) {
                        Image(systemName: "speaker.fill").foregroundStyle(.secondary)
                        Slider(
                            value: Binding(
                                get: { Double(queue.volume) },
                                set: { queue.volume = Float($0) }
                            ),
                            in: 0...1
                        )
                        Image(systemName: "speaker.wave.3.fill").foregroundStyle(.secondary)
                    }
                }
                .padding(28)
            }
            .frame(minWidth: 520)

            Divider()
            UpNextView()
                .frame(width: 340)
        }
        .frame(minWidth: 880, minHeight: 680)
    }

    @ViewBuilder private var currentArtwork: some View {
        if queue.currentItem?.source == .local {
            ArtworkView(data: playback.currentTrack?.artworkData ?? queue.currentItem.flatMap(queue.localTrack(for:))?.artworkData)
        } else if queue.currentItem?.source == .spotify {
            SpotifyRemoteArtwork(url: spotify.playback?.artworkURL ?? queue.currentItem?.artworkURL, systemImage: "music.note")
        } else if queue.currentItem?.source == .jellyfin {
            ArtworkView(data: playback.currentTrack?.artworkData)
        } else {
            SpotifyRemoteArtwork(url: queue.currentItem?.artworkURL, systemImage: "dot.radiowaves.left.and.right")
        }
    }

    private var currentTitle: String {
        if queue.currentItem?.source == .spotify { return spotify.playback?.title ?? queue.currentItem?.title ?? "Nothing playing" }
        return playback.currentTrack?.displayTitle ?? queue.currentItem?.title ?? "Nothing playing"
    }
    private var currentArtist: String {
        if queue.currentItem?.source == .spotify { return spotify.playback?.artist ?? queue.currentItem?.artist ?? "" }
        return playback.currentTrack?.displayArtist ?? queue.currentItem?.artist ?? "Choose something to play"
    }
    private var currentAlbum: String {
        if queue.currentItem?.source == .spotify { return spotify.playback?.album ?? queue.currentItem?.album ?? "" }
        return playback.currentTrack?.displayAlbum ?? queue.currentItem?.album ?? ""
    }

}

struct MiniPlayerView: View {
    @Environment(PlaybackQueueStore.self) private var queue
    @Environment(PlaybackEngine.self) private var playback
    @Environment(LibraryStore.self) private var library
    @Environment(BandcampStore.self) private var bandcamp
    @Environment(SpotifyStore.self) private var spotify
    @Environment(JellyfinStore.self) private var jellyfin
    let onOpen: () -> Void
    let onOpenQueue: () -> Void
    let onOpenLyrics: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            ZStack {
                HStack(spacing: 18) {
                    Button(action: onOpen) {
                        HStack(spacing: 14) {
                            miniArtwork
                                .frame(width: 64, height: 64)
                                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                            VStack(alignment: .leading, spacing: 4) {
                                Text(currentTitle).font(.headline).lineLimit(1)
                                Text(currentArtist).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                                HStack(spacing: 7) {
                                    Text(currentAlbum)
                                        .lineLimit(1)
                                    if let source = queue.currentItem?.source {
                                        Label(source.title, systemImage: source.systemImage)
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(.secondary)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 3)
                                            .background(.quaternary, in: Capsule())
                                            .fixedSize()
                                    }
                                }
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                            }
                        }
                        .frame(maxWidth: 320, alignment: .leading)
                    }
                    .buttonStyle(.plain)

                    Spacer()
                    VStack(alignment: .trailing, spacing: 8) {
                        HStack(spacing: 12) {
                            PlayerLibraryMenu(compact: true)
                            Button(action: toggleCurrentTrackLike) {
                                Image(systemName: isCurrentTrackLiked ? "heart.fill" : "heart")
                                    .foregroundStyle(isCurrentTrackLiked ? .pink : .secondary)
                                    .frame(width: 34, height: 34).background(.quaternary, in: Circle())
                            }
                            .buttonStyle(.plain)
                            .disabled(
                                queue.currentItem == nil || queue.currentItem?.source == .spotify ||
                                (queue.currentItem?.source == .jellyfin && queue.currentItem?.jellyfinItem.map(jellyfin.isUpdatingFavorite) == true)
                            )
                            ReplayTrackButton()
                            RandomPlaybackMenu()
                            Button(action: onOpenLyrics) {
                                Image(systemName: "text.quote")
                                    .frame(width: 34, height: 34).background(.quaternary, in: Circle())
                            }
                            .buttonStyle(.plain).help("Show Lyrics")
                            Button(action: onOpenQueue) {
                                Image(systemName: "list.bullet.rectangle")
                                    .frame(width: 34, height: 34).background(.quaternary, in: Circle())
                            }
                            .buttonStyle(.plain).help("Show Up Next")
                        }
                        MiniVolumeControl()
                    }
                }
                PlayerTransportControls()
            }
            PlayerTimeline(height: 28)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 14)
        .background(.bar)
    }

    @ViewBuilder private var miniArtwork: some View {
        if queue.currentItem?.source == .local {
            ArtworkView(data: playback.currentTrack?.artworkData ?? queue.currentItem.flatMap(queue.localTrack(for:))?.artworkData)
        } else if queue.currentItem?.source == .spotify {
            SpotifyRemoteArtwork(url: spotify.playback?.artworkURL ?? queue.currentItem?.artworkURL, systemImage: "music.note")
        } else if queue.currentItem?.source == .jellyfin {
            ArtworkView(data: playback.currentTrack?.artworkData)
        } else {
            SpotifyRemoteArtwork(url: queue.currentItem?.artworkURL, systemImage: "dot.radiowaves.left.and.right")
        }
    }

    private var currentTitle: String {
        queue.currentItem?.source == .spotify ? spotify.playback?.title ?? queue.currentItem?.title ?? "Nothing playing" : playback.currentTrack?.displayTitle ?? queue.currentItem?.title ?? "Nothing playing"
    }
    private var currentArtist: String {
        queue.currentItem?.source == .spotify ? spotify.playback?.artist ?? queue.currentItem?.artist ?? "" : playback.currentTrack?.displayArtist ?? queue.currentItem?.artist ?? "Choose something to play"
    }
    private var currentAlbum: String {
        queue.currentItem?.source == .spotify ? spotify.playback?.album ?? queue.currentItem?.album ?? "" : playback.currentTrack?.displayAlbum ?? queue.currentItem?.album ?? ""
    }
    private var isCurrentTrackLiked: Bool {
        if queue.currentItem?.source == .jellyfin, let item = queue.currentItem?.jellyfinItem {
            return jellyfin.isFavorite(item)
        }
        guard let track = playback.currentTrack else { return false }
        return track.id.hasPrefix("bandcamp-") ? bandcamp.isSaved(track) : library.isFavorite(track)
    }
    private func toggleCurrentTrackLike() {
        if queue.currentItem?.source == .jellyfin, let item = queue.currentItem?.jellyfinItem {
            jellyfin.toggleFavorite(item)
            return
        }
        guard let track = playback.currentTrack else { return }
        track.id.hasPrefix("bandcamp-") ? bandcamp.toggleSaved(track) : library.toggleFavorite(track)
    }
}

private struct MiniVolumeControl: View {
    @Environment(PlaybackQueueStore.self) private var queue

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: volumeSymbol)
                .foregroundStyle(.secondary)
                .frame(width: 18)
            Slider(
                value: Binding(
                    get: { Double(queue.volume) },
                    set: { queue.volume = Float($0) }
                ),
                in: 0...1
            )
            .controlSize(.small)
            .frame(width: 180)
        }
        .help("Volume")
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Volume")
    }

    private var volumeSymbol: String {
        switch queue.volume {
        case 0: "speaker.slash.fill"
        case ..<0.34: "speaker.wave.1.fill"
        case ..<0.67: "speaker.wave.2.fill"
        default: "speaker.wave.3.fill"
        }
    }
}

private struct PlayerTimeline: View {
    @Environment(PlaybackQueueStore.self) private var queue
    @Environment(PlaybackEngine.self) private var playback
    @Environment(SpotifyStore.self) private var spotify
    let height: CGFloat

    var body: some View {
        Group {
            if shouldAnimate {
                TimelineView(.periodic(from: .now, by: 5)) { timeline in
                    timelineContent(at: timeline.date)
                }
            } else {
                timelineContent(at: .now)
            }
        }
    }

    private var shouldAnimate: Bool {
        if queue.currentItem?.source == .spotify { return spotify.playback?.isPlaying == true }
        return playback.isPlaying
    }

    private func timelineContent(at date: Date) -> some View {
        HStack(spacing: 10) {
            Text(formatTime(time(at: date))).frame(width: 42, alignment: .leading)
            Group {
                if queue.currentItem?.source == .spotify, let current = spotify.playback {
                    StreamingWaveformView(
                        seed: current.itemID,
                        progress: current.duration > 0 ? current.effectiveProgress(at: date) / current.duration : 0,
                        duration: current.duration,
                        onSeek: queue.seek
                    )
                } else {
                    WaveformView(
                        url: playback.currentTrack?.url,
                        progress: queue.duration > 0 ? queue.currentTime / queue.duration : 0,
                        duration: queue.duration,
                        onSeek: queue.seek
                    )
                }
            }
            .frame(height: height)
            Text(formatTime(queue.duration)).frame(width: 42, alignment: .trailing)
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
    }

    private func time(at date: Date) -> Double {
        if queue.currentItem?.source == .spotify { return spotify.playback?.effectiveProgress(at: date) ?? queue.currentTime }
        return queue.currentTime
    }
    private func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "0:00" }
        return String(format: "%d:%02d", Int(seconds) / 60, Int(seconds) % 60)
    }
}

struct PlayerTransportControls: View {
    @Environment(PlaybackQueueStore.self) private var queue
    @Environment(SpotifyStore.self) private var spotify

    var body: some View {
        HStack(spacing: 12) {
            transportButton("backward.fill", size: 36, action: queue.previous)
            Button(action: queue.toggle) {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 17, weight: .bold)).foregroundStyle(.white)
                    .frame(width: 48, height: 48)
                    .background(Color.accentColor.gradient, in: Circle())
                    .shadow(color: Color.accentColor.opacity(0.3), radius: 8, y: 3)
            }
            .buttonStyle(.plain)
            transportButton("forward.fill", size: 36, action: queue.next)
        }
        .disabled(queue.currentItem == nil && queue.items.isEmpty)
    }

    private var isPlaying: Bool {
        if queue.currentItem?.source == .spotify {
            return spotify.playback?.isPlaying == true
        }
        return queue.isPlaying
    }

    private func transportButton(_ image: String, size: CGFloat, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: image).font(.system(size: 13, weight: .semibold))
                .frame(width: size, height: size).background(.quaternary, in: Circle())
        }
        .buttonStyle(.plain)
    }
}

struct StreamingWaveformView: View {
    let seed: String
    let progress: Double
    let duration: Double
    let onSeek: (Double) -> Void

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                HStack(alignment: .center, spacing: 1.5) {
                    ForEach(0..<64, id: \.self) { index in
                        Capsule()
                            .fill(index < playedBarCount ? Color.accentColor : Color.secondary.opacity(0.28))
                            .frame(maxWidth: .infinity)
                            .frame(height: 4 + deterministicHeight(index) * 20)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if duration > 0 {
                    Capsule()
                        .fill(.primary)
                        .frame(width: 2.5, height: 28)
                        .shadow(color: .black.opacity(0.25), radius: 1)
                        .offset(x: max(0, min(geometry.size.width - 2.5, geometry.size.width * clampedProgress)))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard duration > 0, geometry.size.width > 0 else { return }
                        let fraction = min(1, max(0, value.location.x / geometry.size.width))
                        onSeek(duration * fraction)
                    }
            )
        }
        .animation(.linear(duration: 0.18), value: progress)
    }

    private var clampedProgress: Double {
        min(1, max(0, progress.isFinite ? progress : 0))
    }

    private var playedBarCount: Int {
        Int(64 * clampedProgress)
    }

    private func deterministicHeight(_ index: Int) -> CGFloat {
        var hasher = Hasher()
        hasher.combine(seed)
        hasher.combine(index)
        return CGFloat(abs(hasher.finalize() % 100)) / 100
    }
}

struct WaveformView: View {
    let url: URL?
    let progress: Double
    let duration: Double
    let onSeek: (Double) -> Void
    @State private var samples: [CGFloat] = []

    var body: some View {
        GeometryReader { geometry in
            HStack(alignment: .center, spacing: 1.5) {
                ForEach(Array(samples.enumerated()), id: \.offset) { index, sample in
                    Capsule()
                        .fill(index < playedSampleCount ? Color.accentColor : Color.secondary.opacity(0.28))
                        .frame(maxWidth: .infinity)
                        .frame(height: max(3, sample * 26))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard duration.isFinite, duration > 0, geometry.size.width > 0 else { return }
                        let fraction = min(1, max(0, value.location.x / geometry.size.width))
                        onSeek(duration * fraction)
                    }
            )
        }
        .task(id: url) {
            guard let url else {
                samples = []
                return
            }
            samples = await WaveformSampler.samples(for: url)
        }
        .animation(.linear(duration: 0.1), value: progress)
    }

    private var playedSampleCount: Int {
        Int(Double(samples.count) * min(1, max(0, progress)))
    }
}

struct EmptyLibraryView: View {
    @Environment(LibraryStore.self) private var library

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "music.note.house")
                .font(.system(size: 52, weight: .light))
                .foregroundStyle(.secondary)
            Text("Your library is waiting")
                .font(.title2.weight(.semibold))
            Text("Add a folder containing music files to get started.")
                .foregroundStyle(.secondary)
            Button("Add Music Folder…") { library.presentFolderImporter() }
                .buttonStyle(.borderedProminent)
        }
        .padding()
    }
}

struct ArtworkView: View {
    let data: Data?
    @Environment(\.displayScale) private var displayScale
    /// The last decoded image and the artwork it belongs to; kept while a new
    /// size decodes, so resizing does not flash the placeholder.
    @State private var decoded: (dataKey: String, image: NSImage)?

    var body: some View {
        GeometryReader { geometry in
            let request = data.map {
                ArtworkImageCache.Request(
                    data: $0,
                    maximumPixelSize: ArtworkImageCache.pixelSize(for: geometry.size, scale: displayScale),
                    filling: geometry.size
                )
            }
            Group {
                if let image = displayedImage(for: request) {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    ZStack {
                        LinearGradient(colors: [.indigo.opacity(0.65), .purple.opacity(0.75)], startPoint: .topLeading, endPoint: .bottomTrailing)
                        Image(systemName: "music.note")
                            .font(.system(size: 34, weight: .light))
                            .foregroundStyle(.white.opacity(0.86))
                    }
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
            .task(id: request?.key) {
                guard let request else {
                    decoded = nil
                    return
                }
                guard let image = await ArtworkImageCache.shared.image(for: request) else {
                    if decoded?.dataKey != request.dataKey { decoded = nil }
                    return
                }
                decoded = (request.dataKey, image)
            }
        }
    }

    private func displayedImage(for request: ArtworkImageCache.Request?) -> NSImage? {
        guard let request else { return nil }
        if let cached = ArtworkImageCache.shared.cachedImage(for: request) { return cached }
        if let decoded, decoded.dataKey == request.dataKey { return decoded.image }
        return nil
    }
}

struct CachedRemoteArtwork<Placeholder: View>: View {
    let url: URL?
    @ViewBuilder let placeholder: () -> Placeholder
    @State private var data: Data?

    var body: some View {
        Group {
            if let data {
                ArtworkView(data: data)
            } else {
                placeholder()
            }
        }
        .clipped()
        .task(id: url) {
            data = nil
            data = await RemoteArtworkCache.shared.data(for: url)
        }
    }
}

/// Decoded artwork, shared by every view. Decoding runs in the sandboxed
/// artwork worker; see `ArtworkWorker`.
@MainActor
final class ArtworkImageCache {
    static let shared = ArtworkImageCache(worker: .shared)

    struct Request: Sendable {
        let data: Data
        let maximumPixelSize: Int
        let aspectRatio: Double
        let dataKey: String
        let key: String

        init(data: Data, maximumPixelSize: Int = 768, filling targetSize: CGSize? = nil) {
            self.data = data
            self.maximumPixelSize = maximumPixelSize
            aspectRatio = targetSize.flatMap { size -> Double? in
                guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return nil }
                return Double(size.width / size.height)
            } ?? 0
            dataKey = ArtworkImageCache.dataKey(for: data)
            key = "\(dataKey)-\(maximumPixelSize)-\(aspectRatio)"
        }
    }

    private let worker: ArtworkWorker
    private let cache = NSCache<NSString, NSImage>()
    private var inFlight: [String: Task<NSImage?, Never>] = [:]
    /// Images the worker could not decode, so a broken or hostile file is not
    /// sent again on every redraw. Cleared when the app restarts.
    private var failedKeys = Set<String>()

    init(worker: ArtworkWorker) {
        self.worker = worker
        cache.countLimit = 180
        // Decoded bitmaps: about 25 large covers or hundreds of list thumbnails.
        cache.totalCostLimit = 20 * 1_024 * 1_024
    }

    static func pixelSize(for size: CGSize, scale: CGFloat) -> Int {
        let requested = max(size.width, size.height) * scale
        // A few shared sizes avoid creating new cache entries for every resize.
        return [96, 160, 256, 384, 512, 768].first { CGFloat($0) >= requested } ?? 768
    }

    func cachedImage(for request: Request) -> NSImage? {
        cache.object(forKey: request.key as NSString)
    }

    func image(for data: Data, maximumPixelSize: Int = 768, filling targetSize: CGSize? = nil) async -> NSImage? {
        await image(for: Request(data: data, maximumPixelSize: maximumPixelSize, filling: targetSize))
    }

    func image(for request: Request) async -> NSImage? {
        if let image = cachedImage(for: request) { return image }
        guard !failedKeys.contains(request.dataKey) else { return nil }
        if let task = inFlight[request.key] { return await task.value }
        let worker = worker
        let task = Task<NSImage?, Never> {
            guard let cgImage = await worker.decode(
                request.data,
                maximumPixelSize: request.maximumPixelSize,
                aspectRatio: request.aspectRatio
            ) else { return nil }
            return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        }
        inFlight[request.key] = task
        let image = await task.value
        inFlight[request.key] = nil
        if let image, let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            cache.setObject(image, forKey: request.key as NSString, cost: cgImage.bytesPerRow * cgImage.height)
        } else if image == nil {
            if failedKeys.count > 500 { failedKeys.removeAll() }
            failedKeys.insert(request.dataKey)
        }
        return image
    }

    nonisolated static func dataKey(for data: Data) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in data.prefix(32) {
            hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211
        }
        for byte in data.suffix(32) {
            hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211
        }
        return "\(data.count)-\(hash)"
    }
}
