import XCTest
@testable import Uziq

final class PlaybackEngineTests: XCTestCase {
    func testEqualizerAddsHeadroomForPositiveBoosts() {
        XCTAssertEqual(
            PlaybackEngine.equalizerHeadroomDB(
                enabled: true,
                gains: EqualizerPreset.bassBoost.gains!
            ),
            -7
        )
        XCTAssertEqual(
            PlaybackEngine.equalizerHeadroomDB(
                enabled: true,
                gains: [-3, -1, 0]
            ),
            0
        )
    }

    func testDisabledEqualizerDoesNotAttenuatePlayback() {
        XCTAssertEqual(
            PlaybackEngine.equalizerHeadroomDB(enabled: false, gains: [12]),
            0
        )
    }
}

final class GenreGroupTests: XCTestCase {
    private func track(_ id: String, genre: String) -> Track {
        Track(
            id: id, url: URL(fileURLWithPath: "/tmp/\(id).flac"), fileName: id, title: id, artist: "A", albumArtist: "A",
            album: "Album", genre: genre, year: "", trackNumber: nil, discNumber: nil, duration: 1,
            codec: "FLAC", bitrate: nil, sampleRate: nil, artworkData: nil, lyrics: nil,
            musicBrainzRecordingID: nil, musicBrainzReleaseID: nil, acoustID: nil,
            addedAt: .now, modifiedAt: .now, isFavorite: false, playCount: 0
        )
    }

    func testTracksWithSeveralGenresAreListedUnderEach() {
        let groups = GenreGroup.grouped([
            track("1", genre: "Indie Rock; Pop; Rock"),
            track("2", genre: "Rock"),
            track("3", genre: ""),
            track("4", genre: "Pop;  pop ; "),
        ])
        let counts = Dictionary(uniqueKeysWithValues: groups.map { ($0.name, $0.trackCount) })
        XCTAssertEqual(counts, ["Indie Rock": 1, "Pop": 2, "Rock": 2, "Unknown Genre": 1])
    }
}
