// swift-tools-version: 6.2
import PackageDescription

// Audio codecs and tag readers parse untrusted files inside the sandboxed audio
// worker. Like SignalCodecs (from which CodecCore, AudioMP3, AudioAAC and
// ContainerMP4 come): strict memory safety as an error, no Apple media
// frameworks, no Foundation, raw bytes only through CodecCore's readers.
let codecMemorySafety: [SwiftSetting] = [
    .strictMemorySafety(),
    .treatWarning("StrictMemorySafety", as: .error),
    .swiftLanguageMode(.v6),
]
let codecStrict: [SwiftSetting] = codecMemorySafety + [
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("InternalImportsByDefault"),
    .unsafeFlags(["-warnings-as-errors"]),
    // Decoders run optimised in debug builds too, so tests over real files stay fast.
    .unsafeFlags(["-O"], .when(configuration: .debug)),
]

let package = Package(
    name: "Uziq",
    platforms: [.macOS("27.0")],
    products: [
        .executable(name: "Uziq", targets: ["Uziq"]),
        .executable(name: "UziqArtworkService", targets: ["UziqArtworkService"]),
        .executable(name: "UziqAudioService", targets: ["UziqAudioService"])
    ],
    dependencies: [
        .package(
            url: "https://github.com/jellyfin/jellyfin-sdk-swift.git",
            exact: "3.0.0"
        ),
        .package(
            url: "https://github.com/Peter-Schorn/SpotifyAPI.git",
            revision: "610365935e4d1a5ce1f05e748600b3d793932abf"
        )
    ],
    targets: [
        .executableTarget(
            name: "Uziq",
            dependencies: [
                "UziqArtworkProtocol",
                "UziqAudioProtocol",
                .product(name: "JellyfinAPI", package: "jellyfin-sdk-swift"),
                .product(name: "SpotifyAPI", package: "SpotifyAPI")
            ],
            path: "Sources/Uziq",
            resources: [
                .process("Resources")
            ],
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("MediaPlayer")
            ]
        ),
        // Interface shared by the app and the sandboxed artwork worker.
        .target(
            name: "UziqArtworkProtocol",
            path: "Sources/UziqArtworkProtocol"
        ),
        // Sandboxed XPC service: the only code in Uziq that parses images.
        .executableTarget(
            name: "UziqArtworkService",
            dependencies: ["UziqArtworkProtocol"],
            path: "Sources/UziqArtworkService"
        ),
        // Audio decoding and tags (run only in the sandboxed audio worker).
        .target(name: "CodecCore", swiftSettings: codecStrict),
        .target(name: "AudioCodecAPI", swiftSettings: codecStrict),
        .target(name: "AudioFLAC", dependencies: ["AudioCodecAPI", "CodecCore"], swiftSettings: codecStrict),
        .target(name: "AudioMP3", dependencies: ["AudioCodecAPI", "CodecCore"], swiftSettings: codecStrict),
        .target(name: "ContainerMP4", dependencies: ["CodecCore"], swiftSettings: codecStrict),
        .target(name: "AudioAAC", dependencies: ["AudioCodecAPI", "CodecCore", "ContainerMP4"], swiftSettings: codecStrict),
        .target(name: "AudioPCM", dependencies: ["AudioCodecAPI", "CodecCore"], swiftSettings: codecStrict),
        .target(name: "AudioTags", dependencies: ["AudioCodecAPI", "CodecCore"], swiftSettings: codecStrict),
        // Interface shared by the app and the sandboxed audio worker.
        .target(name: "UziqAudioProtocol", path: "Sources/UziqAudioProtocol"),
        // Sandboxed XPC service: the only code in Uziq that parses audio files.
        .executableTarget(
            name: "UziqAudioService",
            dependencies: [
                "UziqAudioProtocol", "AudioCodecAPI", "AudioFLAC", "AudioMP3",
                "AudioAAC", "ContainerMP4", "AudioPCM", "AudioTags"
            ],
            path: "Sources/UziqAudioService",
            linkerSettings: [.linkedFramework("AudioToolbox")]
        ),
        .testTarget(name: "AudioFLACTests", dependencies: ["AudioFLAC", "AudioCodecAPI", "CodecCore"], swiftSettings: codecMemorySafety),
        .testTarget(
            name: "AudioCodecPortTests",
            dependencies: ["AudioMP3", "AudioAAC", "ContainerMP4", "AudioPCM", "AudioCodecAPI", "CodecCore"],
            swiftSettings: codecMemorySafety
        ),
        .testTarget(name: "AudioTagsTests", dependencies: ["AudioTags", "AudioCodecAPI", "CodecCore"], swiftSettings: codecMemorySafety),
        .testTarget(
            name: "UziqTests",
            dependencies: [
                "Uziq",
                "UziqArtworkService",
                "UziqArtworkProtocol",
                "UziqAudioService",
                "UziqAudioProtocol",
                "AudioCodecAPI",
                .product(name: "JellyfinAPI", package: "jellyfin-sdk-swift")
            ],
            path: "Tests/UziqTests"
        )
    ],
    swiftLanguageModes: [.v5]
)
