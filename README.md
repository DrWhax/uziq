# Uziq

Uziq is a modern macOS SwiftUI music player for large local libraries, Bandcamp discovery, lightweight Spotify playback, and self-hosted Jellyfin music. It recursively scans persistent folder roots, reads embedded metadata, indexes titles/artists/albums with SQLite FTS5, and sends local, Bandcamp, and Jellyfin playback through an AVFoundation audio engine with a ten-band equalizer.

## Screenshots

| Library | Albums |
| :---: | :---: |
| ![Uziq local music library](Images/Library.png) | ![Uziq album collection](Images/Albums.png) |

| Bandcamp | Jellyfin |
| :---: | :---: |
| ![Bandcamp collection and discovery in Uziq](Images/Bandcamp.png) | ![Jellyfin music library in Uziq](Images/Jellyfin.png) |

### Spotify

![Spotify library and playback in Uziq](Images/Spotify.png)

## Run

Open the repository in Xcode and run the `Uziq` executable target, or use:

```sh
swift run
```

Uziq requires macOS 27 or newer on Apple silicon.

`swift run` starts Uziq without its sandbox and without the artwork worker, so artwork does not show. Use `Scripts/build-app.sh` for a complete app.

To build a normal, ad-hoc-signed macOS application, sandboxed and with hardened runtime enabled, using `Images/logo.png` as its icon:

```sh
./Scripts/build-app.sh
open dist/Uziq.app
```

The application bundle is written to `dist/Uziq.app`. A Developer ID signature and notarization can be added later for public distribution.

To create family-distribution artifacts without an Apple signing certificate:

```sh
./Scripts/package-release.sh release
```

This creates a versioned DMG, ZIP, and SHA-256 checksum file in `dist/`. On the destination Mac, drag Uziq into Applications and open it. macOS blocks the first launch: open **System Settings → Privacy & Security** and click **Open Anyway**. This one-time approval is required because an ad-hoc-signed app is not Apple-notarized.

## Playback controls

- `Space` or `F8`: play/pause
- `⌘←` / `⌘→`: previous/next queue item
- `⇧⌘R`: replay the current track
- `⇧⌘P`: open Now Playing
- `⇧⌘U`: open the Up Next inspector
- `⇧⌘L`: open the Lyrics inspector
- `⌥⌘S`: toggle shuffle
- `⌥⌘R`: cycle repeat off/all/one

Use a track or result's context menu to choose **Play Next** or **Add to Queue**. The Up Next inspector can play, reorder, remove, or clear future items without stopping the current track. The dice button starts a shuffled queue from the local library, owned Bandcamp music, Spotify Liked Songs, or the connected Jellyfin library. The queue, selected item, playback position, shuffle/repeat mode, and volume are restored between launches.

Uziq also publishes the current title, artist, album, artwork, duration, and playback state to macOS Now Playing. Control Center and compatible media keys can play, pause, seek, and move through the universal queue.

## Current foundation

- SwiftUI + Observation UI architecture
- Persistent security-scoped folder bookmarks
- Recursive audio scanning
- SQLite library and full-text search
- Non-destructive track, album, and artist metadata overrides that survive rescans
- Embedded metadata, artwork, and lyrics extraction
- AVAudioEngine playback with continuous local queues, next-file prefetching, optional local crossfade, waveform seeking, equalization, and opt-in ReplayGain normalization
- Persistent universal queue with Play Next, reordering, shuffle, repeat, and session restoration
- Unified, replayable listening history with weekly, monthly, and yearly cross-provider charts and history-powered smart mixes
- Provider-aware lyrics from local metadata, cached and timestamp-synchronized LRCLIB lookups, Bandcamp, and connected Jellyfin servers
- macOS Now Playing and Control Center metadata, seeking, transport controls, and a compact SwiftUI menu-bar player
- Privacy-conscious diagnostics report export with a small rotating event log
- Bandcamp search, subscriptions, streaming, fan collection, wishlist, followed-artist feed, and expiring caches
- Spotify PKCE login, personal library, catalog search, and playback through Uziq's locally controlled librespot helper
- Jellyfin account login, music-library browsing, artwork, playlists, search, queued playback, and expiring audio cache
- Local / Bandcamp / Spotify / Jellyfin global-search scopes
- Light/dark system appearance support

## Security

- **App Sandbox:** Uziq can read only the music folders you add (through security-scoped bookmarks) and its own container. It has no access to the rest of your home folder. Its data is in `~/Library/Containers/com.crambledeggs.uziq`.
- **Artwork worker:** all image parsing runs in a separate XPC service, `ArtworkService.xpc`. It has a stricter sandbox: outgoing network only and no access to your files. Uziq builds images from the worker's raw pixels and does not parse image files itself. If an image crashes the worker, only that image shows no artwork.
- **Audio worker:** all audio parsing runs in a separate XPC service, `AudioService.xpc`: decoding, tags and waveforms. It has no network access and no file access; Uziq opens each file and passes the worker only that open file. FLAC, MP3, AAC (M4A) and WAV/AIFF are decoded by Uziq's own decoders, written in Swift with strict memory safety (no unsafe code) and checked sample by sample against Apple's decoders. Other formats (ALAC, HE-AAC, Ogg) fall back to Apple's AudioToolbox inside the same sandbox. If a file crashes the worker, Uziq restarts it and skips that track.
- **Enhanced Security:** the app and both workers use the macOS Enhanced Security entitlements: hardened heap, read-only platform memory, additional runtime restrictions, and enforced hardware memory tagging on M5 and later. Memory bugs stop the process instead of being exploitable.
- **Spotify helper:** runs inside Uziq's sandbox. macOS does not allow Enhanced Security for a helper that inherits a sandbox.

## Track identification

**Identify with AcoustID** in a track's context menu needs Chromaprint's `fpcalc` and an AcoustID API key in Settings → Metadata. Install `fpcalc` with Homebrew:

```sh
brew install chromaprint
```

## Bandcamp setup

Public Bandcamp search and artist-enabled streams work without an account. Connecting a fan account under Uziq Settings → Bandcamp additionally shows the fan profile, complete purchased collection, wishlist, followed artists, and followed-artist releases; owned tracks use Bandcamp's authenticated high-quality stream when one is available. Follow and wishlist controls update the Bandcamp account directly.

The password is used only for sign-in and is never stored. OAuth tokens remain in the macOS Keychain. Account metadata is cached on disk for six hours so opening Uziq does not re-fetch the full collection every time; the Refresh controls bypass that interval. These app-facing Bandcamp endpoints are private and therefore remain best-effort if Bandcamp changes them.

## Spotify setup

Spotify playback requires a Premium account and two one-time browser logins:

1. Create an app in the Spotify Developer Dashboard.
2. Add `http://127.0.0.1:8989/callback` to its Redirect URIs.
3. Enter the app's Client ID under Uziq Settings → Spotify and connect the account. Uziq uses PKCE and does not need the client secret.
4. For `swift run`, build the helper once with `cargo build --manifest-path Helpers/uziq-librespot/Cargo.toml`. Packaged Uziq apps build and include it automatically.
5. Start the Spotify playback engine from Settings or the Spotify section. The helper opens its own login the first time and stores the reusable credential under Uziq's Application Support directory.

librespot is an unofficial, reverse-engineered Spotify client. Spotify may change its protocol, and its maintainers warn that its use may be forbidden by Spotify. Uziq's helper uses librespot 0.8.0 and a private stdin/stdout protocol for playback commands and events. This lets known Spotify URIs keep playing during Web API rate limits; catalog search and library refreshes still use Spotify's Web API. Uziq disables librespot's audio cache and only retains its authentication credential. SpotifyAPI is pinned to a reviewed revision for reproducible builds.

## Jellyfin setup

1. Open Uziq Settings → Jellyfin.
2. Enter the full server address, including `http://` or `https://` and its port.
3. Enter the Jellyfin username and password, then connect.

The password is used only for sign-in and is never stored. The access token is saved in the macOS Keychain. Uziq downloads the current track into an expiring local cache for stable playback, waveform seeking, and equalization; it prefetches only the next queue item near the end of playback. Files unused for seven days are removed automatically.

## Packaging

Run `Scripts/build-app.sh release` to create `dist/Uziq.app`. The script builds and bundles `uziq-librespot`, its MIT license, the app icon, and runtime resources; verifies that the helper architecture matches Uziq; adds the artwork worker; and ad-hoc signs the worker, the helper and the app with hardened runtime and their entitlements (`Packaging/*.entitlements`). Set `UZIQ_LIBRESPOT_PATH=/path/to/helper` only when testing a specific helper build.

Run `Scripts/package-release.sh release` to additionally create a compressed DMG, ZIP fallback, and checksum file. The DMG includes an Applications shortcut and first-launch instructions. The artifact filename records the Uziq version and supported architecture, such as `Uziq-1.0.2-macOS-arm64.dmg`.

For a family build that requires no Spotify developer configuration on the destination Mac, package the non-secret Client ID into the app:

```sh
UZIQ_SPOTIFY_CLIENT_ID=your_client_id ./Scripts/build-app.sh release
```

The Spotify developer app must include `http://127.0.0.1:8989/callback` as a Redirect URI. The first-run assistant then asks the recipient only to connect their Spotify account.
