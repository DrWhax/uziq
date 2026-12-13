import AudioCodecAPI
import AudioTags
import XCTest

/// One synthetic file per format, with most frame types, for the
/// truncation and mutation loops.
func sampleFiles() -> [(name: String, bytes: [UInt8])] {
    let id3v24 = ID3.tag(major: 4, frames: [
        .init(id: "TIT2", body: ID3.text(["Title", "Two"])),
        .init(id: "TPE1", body: ID3.text(["Artist"], encoding: 1)),
        .init(id: "TCON", body: ID3.text(["(17)Rock"], encoding: 0)),
        .init(id: "TRCK", body: ID3.text(["3/12"])),
        .init(id: "USLT", body: syncsafe(40) + ZlibWriter.compressForTest(ID3.uslt("words words words words", encoding: 3).body), flags: [0, 0x09]),
        ID3.apic(type: 3, data: jpeg(64)),
        ID3.txxx("replaygain_track_gain", "-1 dB"),
        ID3.ufid(owner: "http://musicbrainz.org", id: "rec"),
    ])
    let id3v23 = ID3.tag(major: 3, frames: [
        .init(id: "TIT2", body: ID3.text(["Unsync"], encoding: 0)),
        ID3.apic(type: 3, data: [0xFF, 0xE0, 0xFF, 0x00, 0xFF]),
        .init(id: "TYER", body: ID3.text(["2004"], encoding: 0)),
    ], flags: 0xC0, extendedHeader: be32(6) + [0, 0, 0, 0, 0, 0], unsyncWholeTag: true)
    let id3v22 = ID3.tag(major: 2, frames: [
        .init(id: "TT2", body: ID3.text(["v22"], encoding: 0)),
        .init(id: "PIC", body: [0] + ascii("PNG") + [3, 0] + png(8)),
    ])
    let v1 = id3v1(title: "T", artist: "A", album: "B", year: "1999", track: 2, genre: 3)
    let ape = apev2([("Title", ascii("APE"), false), ("Cover Art (Front)", ascii("c.jpg") + [0] + jpeg(8), true)])
    let flac = flacFile([
        (4, vorbisComment(["TITLE=F", "ARTIST=A", "METADATA_BLOCK_PICTURE=" + base64(flacPicture(type: 3, data: jpeg(16)))])),
        (6, flacPicture(type: 3, data: jpeg(20))),
    ])
    let ogg = oggFile([
        ascii("OpusHead") + [1, 2, 0x38, 1, 0x80, 0xBB, 0, 0, 0, 0, 0],
        ascii("OpusTags") + vorbisComment(["TITLE=O", "METADATA_BLOCK_PICTURE=" + base64(flacPicture(type: 3, data: jpeg(600)))]),
    ], pageBody: 300)
    let wav = wavFile([infoList([("INAM", "W"), ("IART", "A")]), riffChunk("id3 ", id3v24)])
    let aiff = aiffFile([aiffChunk("NAME", ascii("N")), aiffChunk("ID3 ", id3v23)])
    let mp4 = mp4File([
        textItem("©nam", "M"), atom64("©ART", dataAtom(kind: 1, ascii("A"))),
        atom("trkn", dataAtom(kind: 0, [0, 0, 0, 7, 0, 12, 0, 0])), atom("gnre", dataAtom(kind: 0, [0, 18])),
        atom("covr", dataAtom(kind: 13, jpeg(30))), freeform("MusicBrainz Track Id", "rec"),
    ], moovFirst: false, largeMdat: true)
    return [
        ("mp3-id3v24", id3v24 + mpegFrames + ape + v1),
        ("mp3-id3v23", id3v23 + mpegFrames + v1),
        ("mp3-id3v22", id3v22 + mpegFrames),
        ("flac", flac),
        ("flac-id3", id3v23 + flac),
        ("ogg", ogg),
        ("wav", wav),
        ("aiff", aiff),
        ("mp4", mp4),
    ]
}

extension ZlibWriter {
    static func compressForTest(_ b: [UInt8]) -> [UInt8] { compress(b) }
}

import CodecCore

final class RobustnessTests: XCTestCase {
    /// Reads without trapping; returns nil on a thrown error.
    @discardableResult
    private func tryRead(_ bytes: [UInt8]) -> AudioTags? {
        try? AudioTagReader.read(from: ArrayByteSource(bytes))
    }

    func testSampleFilesReadCleanly() {
        for (name, bytes) in sampleFiles() {
            let t = readTags(bytes)
            XCTAssertNotNil(t.title, name)
        }
    }

    func testEveryTruncation() {
        for (_, bytes) in sampleFiles() {
            for n in 0..<bytes.count { tryRead(Array(bytes.prefix(n))) }
        }
    }

    func testHugeAndNegativeSizes() {
        // Every 4-byte window overwritten with sizes that are huge, negative
        // as signed 32-bit, or 64-bit-ish.
        let patterns: [[UInt8]] = [[0xFF, 0xFF, 0xFF, 0xFF], [0x80, 0, 0, 0], [0x7F, 0x7F, 0x7F, 0x7F], [0, 0, 0, 1], [0, 0, 0, 0]]
        for (_, bytes) in sampleFiles() {
            var i = 0
            while i + 4 <= min(bytes.count, 1_200) {
                for p in patterns {
                    var m = bytes
                    m.replaceSubrange(i..<(i + 4), with: p)
                    tryRead(m)
                }
                i += 1
            }
        }
    }

    func testGarbage() {
        var rng = SplitMix64(state: 42)
        for _ in 0..<500 {
            let n = Int.random(in: 0..<2_000, using: &rng)
            var bytes = (0..<n).map { _ in UInt8.random(in: 0...255, using: &rng) }
            // Give some of them a real magic so the format readers see garbage.
            let magics = [ascii("fLaC"), ascii("OggS"), ascii("ID3\u{04}\u{00}\u{00}"), ascii("RIFF\0\0\0\0WAVE"),
                          ascii("FORM\0\0\0\0AIFF"), [0, 0, 0, 0x20] + ascii("ftyp"), [0xFF, 0xFB]]
            let magic = magics[Int.random(in: 0..<magics.count, using: &rng)]
            if bytes.count >= magic.count { bytes.replaceSubrange(0..<magic.count, with: magic) }
            tryRead(bytes)
        }
    }

    func testMutationFuzzIsBoundedAndNeverTraps() {
        var rng = SplitMix64(state: 0x5EED_1234)
        let samples = sampleFiles()
        let start = ContinuousClock.now
        var slowest = Duration.zero
        var withTags = 0
        for iteration in 0..<30_000 {
            var bytes = samples[iteration % samples.count].bytes
            let mutations = Int.random(in: 1...8, using: &rng)
            for _ in 0..<mutations where !bytes.isEmpty {
                let at = Int.random(in: 0..<bytes.count, using: &rng)
                switch Int.random(in: 0..<6, using: &rng) {
                case 0: bytes[at] = UInt8.random(in: 0...255, using: &rng)
                case 1: bytes[at] ^= 1 << UInt8.random(in: 0..<8, using: &rng)
                case 2: bytes[at] = [0x00, 0xFF, 0x7F, 0x80][Int.random(in: 0..<4, using: &rng)]
                case 3: bytes.remove(at: at)
                case 4: bytes.insert(UInt8.random(in: 0...255, using: &rng), at: at)
                default:
                    let end = min(bytes.count, at + Int.random(in: 1...64, using: &rng))
                    bytes.removeSubrange(at..<end)
                }
            }
            let t0 = ContinuousClock.now
            if let t = tryRead(bytes), !t.isEmpty { withTags += 1 }
            slowest = max(slowest, ContinuousClock.now - t0)
        }
        // Most mutants keep enough structure to reach the tag parsers.
        XCTAssertGreaterThan(withTags, 15_000)
        let total = ContinuousClock.now - start
        XCTAssertLessThan(slowest, .seconds(1), "one mutated file took \(slowest)")
        XCTAssertLessThan(total, .seconds(60))
    }

    func testIOErrorsPropagate() {
        final class Failing: ByteSource {
            let bytes: [UInt8]
            var reads = 0
            init(_ bytes: [UInt8]) { self.bytes = bytes }
            var length: Int { bytes.count }
            func read(at offset: Int, count: Int) throws(AudioCodecError) -> [UInt8] {
                reads += 1
                if reads > 1 { throw .io("disk on fire") }  // the format probe succeeds, then the disk fails
                return try ArrayByteSource(bytes).read(at: offset, count: count)
            }
        }
        for (name, file) in sampleFiles() {
            XCTAssertThrowsError(try AudioTagReader.read(from: Failing(file)), name) { error in
                XCTAssertEqual(error as? AudioCodecError, .io("disk on fire"), name)
            }
        }
    }

    func testSourceShorterThanItsLength() throws {
        // A source whose length lies (file shrank): reads come back short.
        final class Shrunk: ByteSource {
            let bytes: [UInt8]
            init(_ bytes: [UInt8]) { self.bytes = bytes }
            var length: Int { bytes.count * 2 }
            func read(at offset: Int, count: Int) throws(AudioCodecError) -> [UInt8] {
                try ArrayByteSource(bytes).read(at: offset, count: count)
            }
        }
        for (_, bytes) in sampleFiles() { _ = try? AudioTagReader.read(from: Shrunk(bytes)) }
    }

    func testOversizedArtworkIsDropped() {
        let big = [UInt8](repeating: 0xAB, count: AudioCodecLimits.maximumArtworkBytes + 1)
        let t = readTags(flacFile([(4, vorbisComment(["TITLE=Big"])), (6, flacPicture(type: 3, data: big))]))
        XCTAssertEqual(t.title, "Big")
        XCTAssertNil(t.artwork)
        let id3 = ID3.tag(major: 3, frames: [ID3.apic(type: 3, data: big), .init(id: "TIT2", body: ID3.text(["After"], encoding: 0))])
        let u = readTags(id3)
        XCTAssertNil(u.artwork)
        XCTAssertEqual(u.title, "After")
    }

    func testOversizedTextIsDropped() {
        let long = String(repeating: "a", count: AudioCodecLimits.maximumTextBytes + 1)
        let t = readTags(flacFile([(4, vorbisComment(["TITLE=" + long, "ARTIST=ok"]))]))
        XCTAssertNil(t.title)
        XCTAssertEqual(t.artist, "ok")
    }

    func testCodableRoundTrip() throws {
        var t = AudioTags()
        t.title = "T"
        t.trackNumber = 3
        t.replayGainTrackDB = -6.5
        t.artwork = [1, 2, 3]
        let data = try JSONEncoder().encode(t)
        XCTAssertEqual(try JSONDecoder().decode(AudioTags.self, from: data), t)
    }
}
