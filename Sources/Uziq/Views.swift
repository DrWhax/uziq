import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

private enum PlayerInspector {
    case queue
    case lyrics
}

struct NowPlayingRowModifier: ViewModifier {
    let isCurrent: Bool

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 8)
            .background {
                if isCurrent {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.accentColor.opacity(0.12))
                }
            }
            .overlay(alignment: .leading) {
                if isCurrent {
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(width: 3)
                        .padding(.vertical, 7)
                        .padding(.leading, 1)
                }
            }
    }
}

extension View {
    func nowPlayingRow(_ isCurrent: Bool) -> some View {
        modifier(NowPlayingRowModifier(isCurrent: isCurrent))
    }
}

struct ContentView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(PlaybackEngine.self) private var playback
    @Environment(BandcampStore.self) private var bandcamp
    @Environment(SpotifyStore.self) private var spotify
    @Environment(JellyfinStore.self) private var jellyfin
    @Environment(PlaybackQueueStore.self) private var queue
    @State private var showingNowPlaying = false
    @State private var playerInspector: PlayerInspector?
    @State private var showingOnboarding = false
    @AppStorage("has-completed-onboarding") private var hasCompletedOnboarding = false
    @State private var globalSearchText = ""
    @State private var searchProvider: SearchProvider = .local

    var body: some View {
        @Bindable var library = library
        // The Up Next / Lyrics panel is a plain trailing view rather than
        // SwiftUI's `.inspector`. On macOS 27, `.inspector` wraps this content
        // in a second NSSplitViewController around the NavigationSplitView, and
        // the two split views can keep re-invalidating each other's minimum
        // sizes until AppKit aborts with "more Update Constraints in Window
        // passes than there are views in the window".
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                NavigationSplitView {
                    SidebarView()
                } detail: {
                    LibraryContentView()
                        .id(library.selectedSection)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                Divider()
                PlaybackRecoveryBar()
                MiniPlayerView(
                    onOpen: { showingNowPlaying = true },
                    onOpenQueue: { toggleInspector(.queue) },
                    onOpenLyrics: { toggleInspector(.lyrics) }
                )

                if library.isScanning {
                    ScanProgressView()
                } else if library.isEnrichingArtistArtwork {
                    ArtistArtworkProgressView()
                } else if library.isEnrichingArtwork {
                    ArtworkProgressView()
                } else if let scanMessage = library.scanMessage {
                    ScanStatusView(message: scanMessage)
                }
            }

            if playerInspector != nil {
                PlayerSidePanel {
                    playerInspectorView
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .automatic) {
                globalSearchField
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Button { toggleInspector(.lyrics) } label: {
                    Image(systemName: "text.quote")
                        .foregroundStyle(playerInspector == .lyrics ? Color.accentColor : .primary)
                }
                .help(playerInspector == .lyrics ? "Hide Lyrics" : "Show Lyrics")

                Button { toggleInspector(.queue) } label: {
                    Image(systemName: "list.bullet.rectangle")
                        .foregroundStyle(playerInspector == .queue ? Color.accentColor : .primary)
                }
                .help(playerInspector == .queue ? "Hide Up Next" : "Show Up Next")
            }
        }
        .onChange(of: globalSearchText) { _, newValue in
            guard searchProvider == .local else { return }
            // TrackListView refreshes on searchText changes, debounced.
            library.searchText = newValue
        }
        .onChange(of: library.selectedSection) { _, selectedSection in
            Task { @MainActor in
                // `List` is backed by NSTableView on macOS. Let its selection
                // delegate finish before changing toolbar state or replacing
                // the detail view's library snapshot.
                await Task.yield()
                guard library.selectedSection == selectedSection else { return }
                synchronizeSearchProvider()
                if selectedSection.usesLocalLibrary {
                    await library.refresh()
                }
            }
        }
        .onChange(of: library.mostPlayedRange) { _, _ in
            guard library.selectedSection == .mostPlayed else { return }
            Task { await library.refresh() }
        }
        .onChange(of: library.tracks.count) { _, _ in
            queue.resolveRestoredSession()
        }
        .onReceive(NotificationCenter.default.publisher(for: .uziqShowNowPlaying)) { _ in
            showingNowPlaying = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .uziqShowQueue)) { _ in
            playerInspector = .queue
        }
        .onReceive(NotificationCenter.default.publisher(for: .uziqShowLyrics)) { _ in
            playerInspector = .lyrics
        }
        .onReceive(NotificationCenter.default.publisher(for: .uziqShowOnboarding)) { _ in
            showingOnboarding = true
        }
        .fileImporter(
            isPresented: $library.showingFolderImporter,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: true
        ) { result in
            if case .success(let urls) = result { library.importFolders(urls) }
        }
        .alert("Something went wrong", isPresented: libraryErrorPresented) {
            Button("OK") { library.clearError() }
        } message: {
            Text(library.lastError ?? "Unknown error")
        }
        .alert("Playback issue", isPresented: playbackErrorPresented) {
            Button("OK") { queue.clearError() }
        } message: {
            Text(queue.error ?? "Unknown playback error")
        }
        .sheet(isPresented: $showingNowPlaying) {
            NowPlayingView()
                .environment(library)
                .environment(playback)
                .environment(bandcamp)
                .environment(spotify)
                .environment(jellyfin)
                .environment(queue)
        }
        .sheet(isPresented: $showingOnboarding) {
            OnboardingView {
                hasCompletedOnboarding = true
                showingOnboarding = false
            }
            .environment(library)
            .environment(bandcamp)
            .environment(spotify)
            .environment(jellyfin)
        }
        .task {
            queue.attach(library: library, playback: playback, bandcamp: bandcamp, spotify: spotify, jellyfin: jellyfin)
            synchronizeSearchProvider()
            if !hasCompletedOnboarding { showingOnboarding = true }
        }
    }

    private var libraryErrorPresented: Binding<Bool> {
        Binding(
            get: { library.lastError != nil },
            set: { if !$0 { library.clearError() } }
        )
    }

    private var playbackErrorPresented: Binding<Bool> {
        Binding(
            get: { queue.error != nil },
            set: { if !$0 { queue.clearError() } }
        )
    }

    @ViewBuilder
    private var playerInspectorView: some View {
        switch playerInspector {
        case .queue:
            UpNextView(onClose: { playerInspector = nil })
        case .lyrics:
            ProviderLyricsView(onClose: { playerInspector = nil })
        case nil:
            EmptyView()
        }
    }

    private func toggleInspector(_ inspector: PlayerInspector) {
        playerInspector = playerInspector == inspector ? nil : inspector
    }

    private var globalSearchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)

            TextField("Search", text: $globalSearchText)
                .textFieldStyle(.plain)
                .onSubmit { performGlobalSearch() }

            if !globalSearchText.isEmpty {
                Button { globalSearchText = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Clear search")
            }

            Divider()
                .frame(height: 18)

            Menu {
                ForEach(SearchProvider.allCases) { provider in
                    Button {
                        searchProvider = provider
                    } label: {
                        if searchProvider == provider {
                            Label(provider.title, systemImage: "checkmark")
                        } else {
                            Text(provider.title)
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Text(searchProvider.title)
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.semibold))
                }
                .foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Choose where Uziq searches")
        }
        .padding(.horizontal, 10)
        .frame(width: 390, height: 30)
        .background(.quaternary.opacity(0.7), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(.separator.opacity(0.45), lineWidth: 0.5)
        }
    }

    private func performGlobalSearch() {
        switch searchProvider {
        case .local:
            library.searchText = globalSearchText
            library.selectedSection = .library
            Task { await library.refresh() }
        case .bandcamp:
            bandcamp.query = globalSearchText
            library.selectedSection = .bandcamp
            bandcamp.search()
        case .spotify:
            spotify.query = globalSearchText
            library.selectedSection = .spotify
            spotify.search()
        case .jellyfin:
            jellyfin.query = globalSearchText
            library.selectedSection = .jellyfin
            jellyfin.search()
        }
    }

    private func synchronizeSearchProvider() {
        switch library.selectedSection {
        case .bandcamp:
            searchProvider = .bandcamp
            globalSearchText = bandcamp.query
        case .spotify:
            searchProvider = .spotify
            globalSearchText = spotify.query
        case .jellyfin:
            searchProvider = .jellyfin
            globalSearchText = jellyfin.query
        case .settings:
            break
        default:
            searchProvider = .local
            globalSearchText = library.searchText
        }
    }
}

/// Trailing Up Next / Lyrics panel, resizable from its leading edge within the
/// bounds the former inspector column used.
private struct PlayerSidePanel<Content: View>: View {
    private static var widthRange: ClosedRange<CGFloat> { 300...480 }

    @AppStorage("player-side-panel-width") private var storedWidth: Double = 360
    @State private var dragStartWidth: CGFloat?
    private let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        HStack(spacing: 0) {
            Divider()
                .overlay { resizeHandle }
            content
                .frame(width: width)
                .frame(maxHeight: .infinity)
        }
        .background(.windowBackground)
    }

    private var width: CGFloat {
        Self.clamped(CGFloat(storedWidth))
    }

    private var resizeHandle: some View {
        Color.clear
            .frame(width: 8)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .pointerStyle(.frameResize(position: .leading))
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        let start = dragStartWidth ?? width
                        dragStartWidth = start
                        storedWidth = Double(Self.clamped(start - value.translation.width))
                    }
                    .onEnded { _ in dragStartWidth = nil }
            )
    }

    private static func clamped(_ width: CGFloat) -> CGFloat {
        min(max(width, widthRange.lowerBound), widthRange.upperBound)
    }
}

struct SidebarView: View {
    @Environment(LibraryStore.self) private var library

    var body: some View {
        List(selection: sidebarSelection) {
            Section("Your Library") {
                ForEach([LibrarySection.library, .artists, .albums, .genres], id: \.self) { section in
                    Label(section.title, systemImage: section.systemImage).tag(section)
                }
            }
            Section("Collections") {
                ForEach([LibrarySection.playlists, .history, .mostPlayed, .recentlyAdded], id: \.self) { section in
                    Label(section.title, systemImage: section.systemImage).tag(section)
                }
            }
            Section("External") {
                ForEach([LibrarySection.bandcamp, .spotify, .jellyfin], id: \.self) { section in
                    Label(section.title, systemImage: section.systemImage).tag(section)
                }
            }
            Section("Uziq") {
                Label(LibrarySection.settings.title, systemImage: LibrarySection.settings.systemImage)
                    .tag(LibrarySection.settings)
            }
        }
        .listStyle(.sidebar)
        .navigationTitle("Uziq")
        .toolbar {
            ToolbarItem {
                Button { library.presentFolderImporter() } label: {
                    Label("Add Folder", systemImage: "folder.badge.plus")
                }
                .help("Add a music folder")
            }
        }
    }

    private var sidebarSelection: Binding<LibrarySection?> {
        Binding(
            get: { library.selectedSection },
            set: { selection in
                guard let selection, selection != library.selectedSection else { return }
                Task { @MainActor in
                    // Publishing through an Observation-backed store from an
                    // NSTableView delegate callback can recursively reload the
                    // table. Commit the selection on the next actor turn.
                    await Task.yield()
                    library.selectedSection = selection
                }
            }
        )
    }
}
struct LibraryContentView: View {
    @Environment(LibraryStore.self) private var library

    var body: some View {
        Group {
            if library.selectedSection == .settings {
                SettingsView()
            } else if library.selectedSection == .playlists {
                PlaylistsLibraryView()
            } else if library.selectedSection == .history {
                ListeningHistoryView()
            } else if library.selectedSection == .bandcamp {
                BandcampLibraryView()
            } else if library.selectedSection == .spotify {
                SpotifyLibraryView()
            } else if library.selectedSection == .jellyfin {
                JellyfinLibraryView()
            } else if library.allTracks.isEmpty &&
                        library.selectedSection != .library &&
                        library.selectedSection != .recentlyAdded &&
                        library.selectedSection != .mostPlayed {
                EmptyLibraryView()
            } else {
                switch library.selectedSection {
                case .library, .recentlyAdded:
                    TrackListView()
                case .albums:
                    AlbumsLibraryView()
                case .artists:
                    ArtistsLibraryView()
                case .genres:
                    GenresLibraryView()
                case .playlists:
                    PlaylistsLibraryView()
                case .history:
                    ListeningHistoryView()
                case .mostPlayed:
                    TrackListView()
                case .bandcamp:
                    BandcampLibraryView()
                case .spotify:
                    SpotifyLibraryView()
                case .jellyfin:
                    JellyfinLibraryView()
                case .settings:
                    SettingsView()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
