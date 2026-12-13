import AppKit
import ImageIO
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
            samples = await Task.detached(priority: .utility) {
                WaveformSampler.samples(for: url)
            }.value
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

    var body: some View {
        GeometryReader { geometry in
            Group {
                if let data, let image = ArtworkImageCache.shared.image(
                    for: data,
                    maximumPixelSize: ArtworkImageCache.pixelSize(for: geometry.size, scale: displayScale),
                    filling: geometry.size
                ) {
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
        }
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

final class ArtworkImageCache: @unchecked Sendable {
    static let shared = ArtworkImageCache()

    private let cache = NSCache<NSString, NSImage>()

    private init() {
        cache.countLimit = 180
        cache.totalCostLimit = 64 * 1_024 * 1_024
    }

    static func pixelSize(for size: CGSize, scale: CGFloat) -> Int {
        let requested = max(size.width, size.height) * scale
        // A few shared sizes avoid creating new cache entries for every resize.
        return [96, 160, 256, 384, 512, 768].first { CGFloat($0) >= requested } ?? 768
    }

    func image(for data: Data, maximumPixelSize: Int = 768, filling targetSize: CGSize? = nil) -> NSImage? {
        let aspectRatio = targetSize.flatMap { size -> CGFloat? in
            guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return nil }
            return size.width / size.height
        }
        let key = "\(cacheKey(for: data))-\(maximumPixelSize)-\(aspectRatio ?? 0)" as NSString
        if let image = cache.object(forKey: key) { return image }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        var decodeSize = maximumPixelSize
        if let aspectRatio,
           let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
           let height = properties[kCGImagePropertyPixelHeight] as? NSNumber {
            var sourceWidth = width.doubleValue
            var sourceHeight = height.doubleValue
            let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
            if (5...8).contains(orientation) { swap(&sourceWidth, &sourceHeight) }
            if sourceWidth > 0, sourceHeight > 0 {
                let targetWidth = Double(maximumPixelSize) * min(1, Double(aspectRatio))
                let targetHeight = Double(maximumPixelSize) / max(1, Double(aspectRatio))
                let fillScale = max(targetWidth / sourceWidth, targetHeight / sourceHeight)
                // Preserve the previous 768-pixel quality ceiling, while giving
                // the cropped short edge enough pixels for aspect-fill.
                decodeSize = Int(min(768, ceil(max(sourceWidth, sourceHeight) * fillScale)))
            }
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: decodeSize,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        let image = NSImage(
            cgImage: cgImage,
            size: NSSize(width: cgImage.width, height: cgImage.height)
        )
        cache.setObject(image, forKey: key, cost: cgImage.bytesPerRow * cgImage.height)
        return image
    }

    private func cacheKey(for data: Data) -> NSString {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in data.prefix(32) {
            hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211
        }
        for byte in data.suffix(32) {
            hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211
        }
        return "\(data.count)-\(hash)" as NSString
    }
}
