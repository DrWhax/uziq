// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Uziq",
    platforms: [.macOS("27.0")],
    products: [
        .executable(name: "Uziq", targets: ["Uziq"]),
        .executable(name: "UziqArtworkService", targets: ["UziqArtworkService"])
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
        .testTarget(
            name: "UziqTests",
            dependencies: [
                "Uziq",
                "UziqArtworkService",
                "UziqArtworkProtocol",
                .product(name: "JellyfinAPI", package: "jellyfin-sdk-swift")
            ],
            path: "Tests/UziqTests"
        )
    ],
    swiftLanguageModes: [.v5]
)
