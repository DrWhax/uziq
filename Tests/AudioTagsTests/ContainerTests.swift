import AudioCodecAPI
import AudioTags
import XCTest

final class FLACTagTests: XCTestCase {
    func testVorbisCommentsAndFallbackKeys() {
        let comments = vorbisComment([
            "TITLE=Song", "artist=Someone", "ARTIST=Someone Else", "ALBUM ARTIST=Various",
            "ALBUM=Record", "GENRE=Ambient", "YEAR=2001", "TRACK=09/12", "DISCNUM=2",
            "UNSYNCEDLYRICS=words", "MUSICBRAINZ_TRACKID=rec", "MUSICBRAINZ_ALBUMID=rel",
            "REPLAYGAIN_TRACK_GAIN=-6.53 dB", "REPLAYGAIN_ALBUM_GAIN=-5.10 dB", "NOEQUALS", "=novalue",
        ])
        let t = readTags(flacFile([(4, comments)]))
        XCTAssertEqual(t.title, "Song")
        XCTAssertEqual(t.artist, "Someone; Someone Else")
        XCTAssertEqual(t.albumArtist, "Various")
        XCTAssertEqual(t.album, "Record")
        XCTAssertEqual(t.genre, "Ambient")
        XCTAssertEqual(t.date, "2001")
        XCTAssertEqual(t.trackNumber, 9)
        XCTAssertEqual(t.discNumber, 2)
        XCTAssertEqual(t.lyrics, "words")
        XCTAssertEqual(t.musicBrainzTrackID, "rec")
        XCTAssertEqual(t.musicBrainzAlbumID, "rel")
        XCTAssertEqual(t.replayGainTrackDB, -6.53)
        XCTAssertEqual(t.replayGainAlbumDB, -5.1)
    }

    func testKeyPriority() {
        let t = readTags(flacFile([(4, vorbisComment([
            "YEAR=1999", "DATE=1999-03-04", "TRACK=1", "TRACKNUMBER=2", "ALBUM_ARTIST=b", "ALBUMARTIST=a",
            "LYRICS=  ", "UNSYNCEDLYRICS=fallback", "REPLAYGAIN_TRACK_GAIN=99 dB",
        ]))]))
        XCTAssertEqual(t.date, "1999-03-04")
        XCTAssertEqual(t.trackNumber, 2)
        XCTAssertEqual(t.albumArtist, "a")
        XCTAssertEqual(t.lyrics, "fallback")
        XCTAssertEqual(t.replayGainTrackDB, 30, "clamped like the app")
    }

    func testFrontCoverPreferredAcrossBlocks() {
        let back = jpeg(10, seed: 5)
        let front = png(12)
        let t = readTags(flacFile([
            (6, flacPicture(type: 4, data: back)),
            (4, vorbisComment(["TITLE=x"])),
            (6, flacPicture(type: 3, data: front, mime: "image/png")),
        ]))
        XCTAssertEqual(t.artwork, front)
        let first = readTags(flacFile([(6, flacPicture(type: 0, data: back)), (6, flacPicture(type: 5, data: front))]))
        XCTAssertEqual(first.artwork, back)
    }

    func testMetadataBlockPictureComment() {
        let art = jpeg(33)
        let encoded = base64(flacPicture(type: 3, data: art))
        let t = readTags(flacFile([(4, vorbisComment(["TITLE=x", "METADATA_BLOCK_PICTURE=" + encoded]))]))
        XCTAssertEqual(t.artwork, art)
    }

    func testLeadingID3v2IsSkippedAndFillsGaps() {
        let id3 = ID3.tag(major: 3, frames: [
            .init(id: "TIT2", body: ID3.text(["ID3 Title"], encoding: 0)),
            .init(id: "TALB", body: ID3.text(["ID3 Album"], encoding: 0)),
        ])
        let t = readTags(id3 + flacFile([(4, vorbisComment(["TITLE=Vorbis Title"]))]))
        XCTAssertEqual(t.title, "Vorbis Title")
        XCTAssertEqual(t.album, "ID3 Album")
    }

    func testOnlyMetadataIsRead() throws {
        let file = flacFile([(4, vorbisComment(["TITLE=x"])), (1, [UInt8](repeating: 0, count: 300_000))])
            + [UInt8](repeating: 0x42, count: 3_000_000)
        let source = CountingByteSource(file)
        XCTAssertEqual(try AudioTagReader.read(from: source).title, "x")
        XCTAssertLessThan(source.bytesRead, 10_000, "padding and audio must not be read")
    }

    func testBadPictureAndCommentSizes() {
        // Picture data length past the block; comment count far above the data.
        var badPicture = flacPicture(type: 3, data: jpeg(10))
        badPicture.replaceSubrange((badPicture.count - 18)..<(badPicture.count - 14), with: be32(0x7FFF_FFFF))
        let badComments = le32(4) + ascii("test") + le32(0x7FFF_FFFF) + le32(9) + ascii("TITLE=Yes")
        let t = readTags(flacFile([(6, badPicture), (4, badComments)]))
        XCTAssertNil(t.artwork)
        XCTAssertEqual(t.title, "Yes")
    }
}

final class OggTagTests: XCTestCase {
    func testVorbis() {
        let id = [1] + ascii("vorbis") + [UInt8](repeating: 0, count: 23)
        let comment = [3] + ascii("vorbis") + vorbisComment(["TITLE=Ogg Song", "ARTIST=Ogg Artist", "TRACKNUMBER=4"]) + [1]
        let t = readTags(oggFile([id, comment, [5] + ascii("vorbis")]))
        XCTAssertEqual(t.title, "Ogg Song")
        XCTAssertEqual(t.artist, "Ogg Artist")
        XCTAssertEqual(t.trackNumber, 4)
    }

    func testOpusWithPictureSpanningPages() {
        let art = jpeg(20_000)
        let id = ascii("OpusHead") + [1, 2, 0x38, 1, 0x80, 0xBB, 0, 0, 0, 0, 0]
        let tags = ascii("OpusTags") + vorbisComment([
            "TITLE=Opus Song", "METADATA_BLOCK_PICTURE=" + base64(flacPicture(type: 3, data: art)),
        ])
        let file = oggFile([id, tags], pageBody: 4_000)
        XCTAssertGreaterThan(file.count, 26_000)
        let t = readTags(file)
        XCTAssertEqual(t.title, "Opus Song")
        XCTAssertEqual(t.artwork, art)
    }

    func testOggFLAC() {
        let streamInfo: [UInt8] = [0] + Array(be32(34)[1...]) + [UInt8](repeating: 0x11, count: 34)
        let first = [0x7F] + ascii("FLAC") + [1, 0] + be16(2) + ascii("fLaC") + streamInfo
        let commentBlock = vorbisComment(["TITLE=Ogg FLAC"])
        let comment = [4] + Array(be32(commentBlock.count)[1...]) + commentBlock
        let pictureBlock = flacPicture(type: 3, data: jpeg(9))
        let picture = [0x86] + Array(be32(pictureBlock.count)[1...]) + pictureBlock
        let t = readTags(oggFile([first, comment, picture]))
        XCTAssertEqual(t.title, "Ogg FLAC")
        XCTAssertEqual(t.artwork, jpeg(9))
    }
}

final class ChunkTagTests: XCTestCase {
    func testWAVInfo() {
        let t = readTags(wavFile([infoList([
            ("INAM", "Wave Title"), ("IART", "Wave Artist"), ("IPRD", "Wave Album"), ("ICRD", "2019"),
            ("IGNR", "Field Recording"), ("ITRK", "6"), ("ICMT", "ignored comment"),
        ])]))
        XCTAssertEqual(t.title, "Wave Title")
        XCTAssertEqual(t.artist, "Wave Artist")
        XCTAssertEqual(t.album, "Wave Album")
        XCTAssertEqual(t.date, "2019")
        XCTAssertEqual(t.genre, "Field Recording")
        XCTAssertEqual(t.trackNumber, 6)
        XCTAssertNil(t.lyrics)
    }

    func testWAVID3ChunkPreferredOverInfo() {
        let id3 = ID3.tag(major: 4, frames: [.init(id: "TIT2", body: ID3.text(["ID3 Title"])), ID3.apic(type: 3, data: jpeg(5))])
        for chunkID in ["id3 ", "ID3 "] {
            let t = readTags(wavFile([infoList([("INAM", "Info Title"), ("IART", "Info Artist"), ("IPRT", "3")]), riffChunk(chunkID, id3)]))
            XCTAssertEqual(t.title, "ID3 Title")
            XCTAssertEqual(t.artist, "Info Artist")
            XCTAssertEqual(t.trackNumber, 3)
            XCTAssertEqual(t.artwork, jpeg(5))
        }
    }

    func testWAVInfoLatin1AndOddSizes() {
        let info = riffChunk("LIST", ascii("INFO") + riffChunk("INAM", latin1("Caf\u{E9}")) + riffChunk("IART", ascii("Odd")))
        let t = readTags(wavFile([riffChunk("junk", [1, 2, 3]), info]))
        XCTAssertEqual(t.title, "Café")
        XCTAssertEqual(t.artist, "Odd")
    }

    func testRF64() {
        let ds64 = riffChunk("ds64", be64(0).reversed() + Array(be64(64).reversed()) + [UInt8](repeating: 0, count: 12))
        let data = ascii("data") + le32(0xFFFF_FFFF) + [UInt8](repeating: 0, count: 64)
        let body = ascii("WAVE") + ds64 + data + infoList([("INAM", "Big Wave")])
        let file = ascii("RF64") + le32(0xFFFF_FFFF) + body
        XCTAssertEqual(readTags(file).title, "Big Wave")
    }

    func testAIFF() {
        let id3 = ID3.tag(major: 3, frames: [.init(id: "TALB", body: ID3.text(["AIFF Album"], encoding: 0))])
        for form in ["AIFF", "AIFC"] {
            let t = readTags(aiffFile([aiffChunk("NAME", ascii("Name Chunk")), aiffChunk("AUTH", ascii("Auth")), aiffChunk("ID3 ", id3)], form: form))
            XCTAssertEqual(t.title, "Name Chunk")
            XCTAssertEqual(t.artist, "Auth")
            XCTAssertEqual(t.album, "AIFF Album")
        }
        let preferred = ID3.tag(major: 3, frames: [.init(id: "TIT2", body: ID3.text(["ID3 Name"], encoding: 0))])
        XCTAssertEqual(readTags(aiffFile([aiffChunk("NAME", ascii("Name Chunk")), aiffChunk("ID3 ", preferred)])).title, "ID3 Name")
    }

    func testID3ChunkCannotReadPastItsChunk() {
        // The embedded tag claims more than its chunk holds; the INFO chunk after it must survive.
        var id3 = ID3.tag(major: 3, frames: [.init(id: "TIT2", body: ID3.text(["Inner"], encoding: 0))], padding: 0)
        id3.replaceSubrange(6..<10, with: syncsafe(100_000))
        let t = readTags(wavFile([riffChunk("id3 ", id3), infoList([("IART", "After")])]))
        XCTAssertEqual(t.title, "Inner")
        XCTAssertEqual(t.artist, "After")
    }
}

final class MP4TagTests: XCTestCase {
    private func standardItems() -> [[UInt8]] {
        [
            textItem("©nam", "M4A Title"),
            textItem("©ART", "M4A Artist"),
            textItem("aART", "M4A Album Artist"),
            textItem("©alb", "M4A Album"),
            textItem("©day", "2015-06-01T07:00:00Z"),
            atom("trkn", dataAtom(kind: 0, [0, 0, 0, 7, 0, 12, 0, 0])),
            atom("disk", dataAtom(kind: 0, [0, 0, 0, 2, 0, 3])),
            textItem("©lyr", "M4A lyrics"),
            atom("covr", dataAtom(kind: 13, jpeg(25)) + dataAtom(kind: 14, png(5))),
            freeform("MusicBrainz Track Id", "rec-m4a"),
            freeform("MusicBrainz Album Id", "rel-m4a"),
            freeform("replaygain_track_gain", "-4.20 dB"),
            freeform("replaygain_album_gain", "-3.10 dB"),
            freeform("MusicBrainz Album Id", "wrong", mean: "org.example"),
        ]
    }

    private func assertStandard(_ t: AudioTags, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(t.title, "M4A Title", file: file, line: line)
        XCTAssertEqual(t.artist, "M4A Artist", file: file, line: line)
        XCTAssertEqual(t.albumArtist, "M4A Album Artist", file: file, line: line)
        XCTAssertEqual(t.album, "M4A Album", file: file, line: line)
        XCTAssertEqual(t.date, "2015-06-01T07:00:00Z", file: file, line: line)
        XCTAssertEqual(t.trackNumber, 7, file: file, line: line)
        XCTAssertEqual(t.discNumber, 2, file: file, line: line)
        XCTAssertEqual(t.lyrics, "M4A lyrics", file: file, line: line)
        XCTAssertEqual(t.artwork, jpeg(25), file: file, line: line)
        XCTAssertEqual(t.musicBrainzTrackID, "rec-m4a", file: file, line: line)
        XCTAssertEqual(t.musicBrainzAlbumID, "rel-m4a", file: file, line: line)
        XCTAssertEqual(t.replayGainTrackDB, -4.2, file: file, line: line)
        XCTAssertEqual(t.replayGainAlbumDB, -3.1, file: file, line: line)
    }

    func testStandardItems() {
        assertStandard(readTags(mp4File(standardItems() + [textItem("©gen", "Synthwave"), atom("gnre", dataAtom(kind: 0, [0, 18]))])))
        XCTAssertEqual(readTags(mp4File(standardItems() + [textItem("©gen", "Synthwave")])).genre, "Synthwave")
    }

    func testGnreIndex() {
        XCTAssertEqual(readTags(mp4File([atom("gnre", dataAtom(kind: 0, [0, 18]))])).genre, "Rock")
        XCTAssertNil(readTags(mp4File([atom("gnre", dataAtom(kind: 0, [0, 0]))])).genre)
    }

    func testLayoutVariants() {
        assertStandard(readTags(mp4File(standardItems(), metaFullBox: false)))
        assertStandard(readTags(mp4File(standardItems(), useUdta: false)))
        assertStandard(readTags(mp4File(standardItems(), moovFirst: false)))
        assertStandard(readTags(mp4File(standardItems(), moovFirst: false, largeMdat: true)))
    }

    func testSixtyFourBitAndZeroSizes() {
        // ilst item with a 64-bit size, and moov as the last box with size 0.
        let items = [atom64("©nam", dataAtom(kind: 1, ascii("Large Size")))]
        let file = mp4File(items, moovFirst: false, largeMdat: true)
        XCTAssertEqual(readTags(file).title, "Large Size")
        // Rewrite the trailing moov's size to 0 ("to end of file").
        let ftyp = atom("ftyp", ascii("M4A ") + be32(0))
        let mdat = atom("mdat", [1, 2, 3])
        let moov = atom("moov", atom("udta", atom("meta", [0, 0, 0, 0] + atom("ilst", textItem("©nam", "Zero Size")))))
        let zero = ftyp + mdat + be32(0) + Array(moov[4...])
        XCTAssertEqual(readTags(zero).title, "Zero Size")
    }

    func testWithoutFtyp() {
        let moov = atom("moov", atom("udta", atom("meta", [0, 0, 0, 0] + atom("ilst", textItem("©nam", "QuickTime")))))
        XCTAssertEqual(readTags(atom("wide", []) + atom("mdat", [1, 2, 3]) + moov).title, "QuickTime")
    }

    func testUTF16TextAndOversizedItem() {
        let utf16Item = atom("©ART", dataAtom(kind: 2, utf16be("Wide")))
        let lying = be32(0x7FFF_0000) + latin1("©alb") + dataAtom(kind: 1, ascii("Liar"))
        let t = readTags(mp4File([utf16Item, lying]))
        XCTAssertEqual(t.artist, "Wide")
        XCTAssertNil(t.album)
    }

    func testOnlyBoxHeadersAndTagsAreRead() throws {
        let file = mp4File([textItem("©nam", "x")], moovFirst: false)
        let bigMdat = atom("mdat", [UInt8](repeating: 0, count: 2_000_000))
        let ftypLength = 28
        let source = CountingByteSource(Array(file.prefix(ftypLength)) + bigMdat + Array(file[ftypLength...]))
        XCTAssertEqual(try AudioTagReader.read(from: source).title, "x")
        XCTAssertLessThan(source.bytesRead, 2_000)
    }
}
