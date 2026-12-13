import AudioCodecAPI
import AudioTags
import CodecCore
import XCTest

final class ID3v2Tests: XCTestCase {
    func testID3v23AllFrames() {
        let back = jpeg(50, seed: 9)
        let front = jpeg(80, seed: 3)
        let tag = ID3.tag(major: 3, frames: [
            .init(id: "TIT2", body: ID3.text(["Latin Tïtle"], encoding: 0)),
            .init(id: "TPE1", body: ID3.text(["Ärtist"], encoding: 1)),
            .init(id: "TPE2", body: ID3.text(["Album Artist"], encoding: 1)),
            .init(id: "TALB", body: ID3.text(["  The Album  "], encoding: 0)),
            .init(id: "TCON", body: ID3.text(["(17)"], encoding: 0)),
            .init(id: "TYER", body: ID3.text(["2004"], encoding: 0)),
            .init(id: "TDAT", body: ID3.text(["1705"], encoding: 0)),
            .init(id: "TRCK", body: ID3.text(["3/12"], encoding: 0)),
            .init(id: "TPOS", body: ID3.text(["2/2"], encoding: 0)),
            ID3.uslt("Line one\nLine two"),
            ID3.apic(type: 4, data: back),
            ID3.apic(type: 3, data: front, description: "cover", encoding: 1),
            ID3.txxx("MusicBrainz Album Id", "album-uuid"),
            ID3.txxx("replaygain_track_gain", "-6.53 dB"),
            ID3.txxx("REPLAYGAIN_ALBUM_GAIN", "+1.20 dB", encoding: 1),
            ID3.ufid(owner: "http://musicbrainz.org", id: "recording-uuid"),
        ])
        let t = readTags(tag + mpegFrames)
        XCTAssertEqual(t.title, "Latin Tïtle")
        XCTAssertEqual(t.artist, "Ärtist")
        XCTAssertEqual(t.albumArtist, "Album Artist")
        XCTAssertEqual(t.album, "The Album")
        XCTAssertEqual(t.genre, "Rock")
        XCTAssertEqual(t.date, "2004-05-17")
        XCTAssertEqual(t.trackNumber, 3)
        XCTAssertEqual(t.discNumber, 2)
        XCTAssertEqual(t.lyrics, "Line one\nLine two")
        XCTAssertEqual(t.artwork, front)
        XCTAssertEqual(t.musicBrainzAlbumID, "album-uuid")
        XCTAssertEqual(t.musicBrainzTrackID, "recording-uuid")
        XCTAssertEqual(t.replayGainTrackDB, -6.53)
        XCTAssertEqual(t.replayGainAlbumDB, 1.2)
    }

    func testID3v24MultipleValuesAndEncodings() {
        let tag = ID3.tag(major: 4, frames: [
            .init(id: "TIT2", body: ID3.text(["First", "Second"])),
            .init(id: "TPE1", body: ID3.text(["Artist A", "Artist B"], encoding: 1)),
            .init(id: "TPE2", body: ID3.text(["Big Endian"], encoding: 2)),
            .init(id: "TALB", body: ID3.text(["No BOM"], encoding: 1, bom: false)),
            .init(id: "TCON", body: ID3.text(["17", "Shoegaze", "RX"])),
            .init(id: "TDRC", body: ID3.text(["2004-05-17"])),
            .init(id: "TRCK", body: ID3.text(["07"])),
        ])
        let t = readTags(tag + mpegFrames)
        XCTAssertEqual(t.title, "First")
        XCTAssertEqual(t.artist, "Artist A; Artist B")
        XCTAssertEqual(t.albumArtist, "Big Endian")
        XCTAssertEqual(t.album, "No BOM")
        XCTAssertEqual(t.genre, "Rock; Shoegaze; Remix")
        XCTAssertEqual(t.date, "2004-05-17")
        XCTAssertEqual(t.trackNumber, 7)
    }

    func testUTF16WithoutBOMBigEndianGuess() {
        // Encoding 1 without a BOM, written big-endian.
        let body: [UInt8] = [1] + utf16be("Guess")
        let t = readTags(ID3.tag(major: 3, frames: [.init(id: "TIT2", body: body)]))
        XCTAssertEqual(t.title, "Guess")
    }

    func testUTF16MultiValueSecondWithoutBOM() {
        let body: [UInt8] = [1, 0xFE, 0xFF] + utf16be("One") + [0, 0] + utf16be("Two")
        let t = readTags(ID3.tag(major: 4, frames: [.init(id: "TPE1", body: body)]))
        XCTAssertEqual(t.artist, "One; Two")
    }

    func testGenreReferences() {
        func genre(_ values: [String], major: UInt8 = 3) -> String? {
            readTags(ID3.tag(major: major, frames: [.init(id: "TCON", body: ID3.text(values, encoding: 0))])).genre
        }
        XCTAssertEqual(genre(["(17)"]), "Rock")
        XCTAssertEqual(genre(["17"]), "Rock")
        XCTAssertEqual(genre(["(17)Rock & Roll"]), "Rock & Roll")
        XCTAssertEqual(genre(["(17)(18)"]), "Rock; Techno")
        XCTAssertEqual(genre(["(RX)"]), "Remix")
        XCTAssertEqual(genre(["(CR)"]), "Cover")
        XCTAssertEqual(genre(["((Parenthesised)"]), "(Parenthesised)")
        XCTAssertEqual(genre(["Post-Rock"]), "Post-Rock")
        XCTAssertEqual(genre(["(999)"]), "(999)")
        XCTAssertEqual(genre(["(255)"]), "(255)")
        XCTAssertEqual(genre(["191"]), "Psybient")
        XCTAssertNil(genre(["   "]))
    }

    func testID3v22() {
        let pic: [UInt8] = [0] + ascii("JPG") + [3] + [0] + jpeg(30)
        let frames: [ID3.Frame] = [
            .init(id: "TT2", body: ID3.text(["Old Title"], encoding: 0)),
            .init(id: "TP1", body: ID3.text(["Old Artist"], encoding: 1)),
            .init(id: "TP2", body: ID3.text(["Old Album Artist"], encoding: 0)),
            .init(id: "TAL", body: ID3.text(["Old Album"], encoding: 0)),
            .init(id: "TCO", body: ID3.text(["(8)Jazz"], encoding: 0)),
            .init(id: "TYE", body: ID3.text(["1999"], encoding: 0)),
            .init(id: "TRK", body: ID3.text(["4/9"], encoding: 0)),
            .init(id: "TPA", body: ID3.text(["1"], encoding: 0)),
            .init(id: "ULT", body: [0] + ascii("eng") + [0] + ascii("Old lyrics")),
            .init(id: "PIC", body: pic),
            .init(id: "TXX", body: [0] + ascii("MusicBrainz Album Id") + [0] + ascii("rel")),
            .init(id: "UFI", body: ascii("http://musicbrainz.org") + [0] + ascii("rec")),
        ]
        let t = readTags(ID3.tag(major: 2, frames: frames) + mpegFrames)
        XCTAssertEqual(t.title, "Old Title")
        XCTAssertEqual(t.artist, "Old Artist")
        XCTAssertEqual(t.albumArtist, "Old Album Artist")
        XCTAssertEqual(t.album, "Old Album")
        XCTAssertEqual(t.genre, "Jazz")
        XCTAssertEqual(t.date, "1999")
        XCTAssertEqual(t.trackNumber, 4)
        XCTAssertEqual(t.discNumber, 1)
        XCTAssertEqual(t.lyrics, "Old lyrics")
        XCTAssertEqual(t.artwork, jpeg(30))
        XCTAssertEqual(t.musicBrainzAlbumID, "rel")
        XCTAssertEqual(t.musicBrainzTrackID, "rec")
    }

    func testWholeTagUnsynchronisationV23() {
        // Picture bytes full of 0xFF 0xE0/0xFF 0x00 that unsynchronisation must restore.
        let art: [UInt8] = [0xFF, 0xD8, 0xFF, 0xE0, 0xFF, 0x00, 0xFF, 0xFF, 0xF0, 0x12, 0xFF]
        let tag = ID3.tag(major: 3, frames: [
            .init(id: "TIT2", body: ID3.text(["Unsynced"], encoding: 0)),
            ID3.apic(type: 3, data: art),
            .init(id: "TPE1", body: ID3.text(["After"], encoding: 1)),
        ], flags: 0x80, unsyncWholeTag: true)
        XCTAssertNotEqual(tag.count, ID3.tag(major: 3, frames: []).count)
        let t = readTags(tag + mpegFrames)
        XCTAssertEqual(t.title, "Unsynced")
        XCTAssertEqual(t.artwork, art)
        XCTAssertEqual(t.artist, "After")
    }

    func testV24PerFrameUnsynchronisationAndDataLengthIndicator() {
        let art: [UInt8] = [0xFF, 0xD8, 0xFF, 0xE1, 0xFF, 0x00, 0x01, 0xFF]
        let plain = ID3.apic(type: 3, data: art).body
        let stored = syncsafe(plain.count) + ID3.unsynchronise(plain)
        let tag = ID3.tag(major: 4, frames: [
            .init(id: "APIC", body: stored, flags: [0, 0x03]),
            .init(id: "TIT2", body: ID3.text(["Title"])),
        ])
        let t = readTags(tag)
        XCTAssertEqual(t.artwork, art)
        XCTAssertEqual(t.title, "Title")
    }

    func testV24TagLevelUnsynchronisationFlag() {
        let art: [UInt8] = [0xFF, 0xD8, 0xFF, 0xE2, 0x00]
        let plain = ID3.apic(type: 3, data: art).body
        let tag = ID3.tag(major: 4, frames: [.init(id: "APIC", body: ID3.unsynchronise(plain))], flags: 0x80)
        XCTAssertEqual(readTags(tag).artwork, art)
    }

    func testCompressedFrames() {
        let lyrics = String(repeating: "la la la, compressed lyrics. ", count: 200)
        let lyricBody = ID3.uslt(lyrics, encoding: 3).body
        let titleBody = ID3.text(["Compressed Title"])
        // v2.3: flag 0x80 in the format byte, 4-byte decompressed size first.
        let v23 = ID3.tag(major: 3, frames: [
            .init(id: "USLT", body: be32(lyricBody.count) + ZlibWriter.compress(lyricBody), flags: [0, 0x80]),
            .init(id: "TIT2", body: be32(titleBody.count) + ZlibWriter.compress(titleBody), flags: [0, 0x80]),
        ])
        var t = readTags(v23)
        XCTAssertEqual(t.lyrics, trimmedForTest(lyrics))
        XCTAssertEqual(t.title, "Compressed Title")
        // v2.4: compression (0x08) with a data length indicator (0x01).
        let v24 = ID3.tag(major: 4, frames: [
            .init(id: "USLT", body: syncsafe(lyricBody.count) + ZlibWriter.compress(lyricBody), flags: [0, 0x09]),
            .init(id: "TIT2", body: syncsafe(titleBody.count) + ZlibWriter.compress(titleBody), flags: [0, 0x09]),
        ])
        t = readTags(v24)
        XCTAssertEqual(t.lyrics, trimmedForTest(lyrics))
        XCTAssertEqual(t.title, "Compressed Title")
        // Corrupt zlib data: the frame is skipped, the rest still read.
        let broken = ID3.tag(major: 4, frames: [
            .init(id: "TIT2", body: syncsafe(10) + [0x78, 0x9C, 1, 2, 3, 4], flags: [0, 0x09]),
            .init(id: "TPE1", body: ID3.text(["Fine"])),
        ])
        t = readTags(broken)
        XCTAssertNil(t.title)
        XCTAssertEqual(t.artist, "Fine")
    }

    func testEncryptedAndGroupedFrames() {
        let tag = ID3.tag(major: 4, frames: [
            .init(id: "TIT2", body: [0x80] + ID3.text(["Secret"]), flags: [0, 0x04]),   // encrypted
            .init(id: "TPE1", body: [0x01] + ID3.text(["Grouped"]), flags: [0, 0x40]),  // group id
        ])
        let t = readTags(tag)
        XCTAssertNil(t.title)
        XCTAssertEqual(t.artist, "Grouped")
        let v23 = ID3.tag(major: 3, frames: [
            .init(id: "TIT2", body: [0x80] + ID3.text(["Secret"]), flags: [0, 0x40]),
            .init(id: "TPE1", body: [0x07] + ID3.text(["Grouped"]), flags: [0, 0x20]),
        ])
        let u = readTags(v23)
        XCTAssertNil(u.title)
        XCTAssertEqual(u.artist, "Grouped")
    }

    func testExtendedHeaders() {
        let v23 = ID3.tag(major: 3, frames: [.init(id: "TIT2", body: ID3.text(["Ext 3"]))],
                          flags: 0x40, extendedHeader: be32(6) + [0, 0, 0, 0, 0, 0])
        XCTAssertEqual(readTags(v23).title, "Ext 3")
        let v24 = ID3.tag(major: 4, frames: [.init(id: "TIT2", body: ID3.text(["Ext 4"]))],
                          flags: 0x40, extendedHeader: syncsafe(6) + [1, 0])
        XCTAssertEqual(readTags(v24).title, "Ext 4")
    }

    func testV24NonSyncsafeFrameSizes() {
        // iTunes wrote v2.4 sizes as plain integers: 200 = 0x000000C8.
        let longTitle = String(repeating: "x", count: 199)
        let body = ID3.text([longTitle])
        var frames = ascii("TIT2") + be32(body.count) + [0, 0] + body
        let artist = ID3.text(["After Plain Size"])
        frames += ascii("TPE1") + be32(artist.count) + [0, 0] + artist
        frames += [UInt8](repeating: 0, count: 10)
        let tag = ascii("ID3") + [4, 0, 0] + syncsafe(frames.count) + frames
        let t = readTags(tag)
        XCTAssertEqual(t.title, longTitle)
        XCTAssertEqual(t.artist, "After Plain Size")
    }

    func testFirstPictureWhenNoFrontCover() {
        let first = jpeg(20, seed: 1)
        let tag = ID3.tag(major: 3, frames: [ID3.apic(type: 0, data: first), ID3.apic(type: 4, data: jpeg(20, seed: 2))])
        XCTAssertEqual(readTags(tag).artwork, first)
    }

    func testTXXXCaseInsensitiveAndFallbacks() {
        let tag = ID3.tag(major: 4, frames: [
            ID3.txxx("musicbrainz album id", "rel-1"),
            ID3.txxx("MusicBrainz Track Id", "rec-from-txxx"),
            ID3.txxx("MusicBrainz Release Track Id", "track-id"),
            ID3.txxx("ALBUM ARTIST", "From TXXX"),
            ID3.txxx("replaygain_track_gain", "-7,5 dB"),
            ID3.ufid(owner: "http://example.com", id: "other"),
        ])
        let t = readTags(tag)
        XCTAssertEqual(t.musicBrainzAlbumID, "rel-1")
        XCTAssertEqual(t.musicBrainzTrackID, "rec-from-txxx")
        XCTAssertEqual(t.albumArtist, "From TXXX")
        XCTAssertEqual(t.replayGainTrackDB, -7.5)
        // UFID wins over TXXX for the recording id.
        let both = ID3.tag(major: 4, frames: [
            ID3.txxx("MusicBrainz Track Id", "rec-from-txxx"),
            ID3.ufid(owner: "http://musicbrainz.org", id: "rec-from-ufid"),
        ])
        XCTAssertEqual(readTags(both).musicBrainzTrackID, "rec-from-ufid")
    }

    func testFirstFrameOfEachKindWins() {
        let tag = ID3.tag(major: 3, frames: [
            .init(id: "TIT2", body: ID3.text([""], encoding: 0)),
            .init(id: "TIT2", body: ID3.text(["Real"], encoding: 0)),
            .init(id: "TIT2", body: ID3.text(["Later"], encoding: 0)),
        ])
        XCTAssertEqual(readTags(tag).title, "Real")
    }

    func testFooterAndPaddingAndTruncatedTag() {
        var footerTag = ID3.tag(major: 4, frames: [.init(id: "TIT2", body: ID3.text(["Footer"]))], flags: 0x10, padding: 0)
        footerTag += ascii("3DI") + Array(footerTag[3..<10])
        XCTAssertEqual(readTags(footerTag + mpegFrames).title, "Footer")

        // Declared size larger than the file: the frames that fit are read.
        var truncated = ID3.tag(major: 3, frames: [
            .init(id: "TIT2", body: ID3.text(["Kept"], encoding: 0)),
            .init(id: "TPE1", body: ID3.text([String(repeating: "y", count: 500)], encoding: 0)),
        ], padding: 0)
        truncated = Array(truncated.prefix(40))
        let t = readTags(truncated)
        XCTAssertEqual(t.title, "Kept")
        XCTAssertNil(t.artist)
    }

    func testOnlyTagRegionIsRead() throws {
        let tag = ID3.tag(major: 4, frames: [
            .init(id: "TIT2", body: ID3.text(["Small"])),
            .init(id: "PRIV", body: [UInt8](repeating: 7, count: 100_000)),
            .init(id: "GEOB", body: [UInt8](repeating: 8, count: 100_000)),
        ])
        let audio = [UInt8](repeating: 0x55, count: 2_000_000)
        let source = CountingByteSource(tag + mpegFrames + audio)
        let t = try AudioTagReader.read(from: source)
        XCTAssertEqual(t.title, "Small")
        XCTAssertLessThan(source.bytesRead, 20_000, "frames Uziq does not use and the audio must not be read")
    }
}

final class TrailingTagTests: XCTestCase {
    func testID3v1OnlyWithTrack() {
        let file = mpegFrames + id3v1(title: "V1 Title", artist: "V1 Artist", album: "V1 Album", year: "1987", track: 5, genre: 17)
        let t = readTags(file)
        XCTAssertEqual(t.title, "V1 Title")
        XCTAssertEqual(t.artist, "V1 Artist")
        XCTAssertEqual(t.album, "V1 Album")
        XCTAssertEqual(t.date, "1987")
        XCTAssertEqual(t.trackNumber, 5)
        XCTAssertEqual(t.genre, "Rock")
    }

    func testID3v10WithoutTrackAndUnknownGenre() {
        var v1 = id3v1(title: "T", artist: "", album: "", year: "", track: nil, genre: 255)
        v1[125] = UInt8(ascii: "x")  // comment uses all 30 bytes: no track
        let t = readTags(mpegFrames + v1)
        XCTAssertEqual(t.title, "T")
        XCTAssertNil(t.trackNumber)
        XCTAssertNil(t.genre)
        XCTAssertNil(t.artist)
    }

    func testID3v2TakesPrecedenceOverID3v1() {
        let v2 = ID3.tag(major: 3, frames: [.init(id: "TIT2", body: ID3.text(["V2 Title"], encoding: 0))])
        let v1 = id3v1(title: "V1 Title", artist: "V1 Artist", album: "V1 Album", year: "1987", track: 5, genre: 0)
        let t = readTags(v2 + mpegFrames + v1)
        XCTAssertEqual(t.title, "V2 Title")
        XCTAssertEqual(t.artist, "V1 Artist")
        XCTAssertEqual(t.trackNumber, 5)
        XCTAssertEqual(t.genre, "Blues")
    }

    func testAPEv2WithAndWithoutID3v1() {
        let cover = jpeg(40)
        let ape = apev2([
            ("Title", ascii("APE Title"), false),
            ("Artist", ascii("One") + [0] + ascii("Two"), false),
            ("Album Artist", ascii("APE AA"), false),
            ("Year", ascii("2011"), false),
            ("Track", ascii("8/10"), false),
            ("REPLAYGAIN_ALBUM_GAIN", ascii("-3.00 dB"), false),
            ("Cover Art (Front)", ascii("cover.jpg") + [0] + cover, true),
        ])
        var t = readTags(mpegFrames + ape)
        XCTAssertEqual(t.title, "APE Title")
        XCTAssertEqual(t.artist, "One; Two")
        XCTAssertEqual(t.albumArtist, "APE AA")
        XCTAssertEqual(t.date, "2011")
        XCTAssertEqual(t.trackNumber, 8)
        XCTAssertEqual(t.replayGainAlbumDB, -3)
        XCTAssertEqual(t.artwork, cover)
        // APEv2 before ID3v1: APE wins, ID3v1 fills the album.
        let v1 = id3v1(title: "V1", artist: "V1", album: "V1 Album", year: "", track: nil, genre: 255)
        t = readTags(mpegFrames + ape + v1)
        XCTAssertEqual(t.title, "APE Title")
        XCTAssertEqual(t.album, "V1 Album")
    }

    func testUnknownFormatWithoutTagsIsUnsupported() {
        XCTAssertThrowsError(try AudioTagReader.read(from: ArrayByteSource(ascii("hello, this is not audio at all")))) { error in
            XCTAssertEqual(error as? AudioCodecError, .unsupported("unrecognised audio format"))
        }
        XCTAssertThrowsError(try AudioTagReader.read(from: ArrayByteSource([])))
        // MPEG audio without any tag: empty tags, no error.
        XCTAssertEqual(readTags(mpegFrames), AudioTags())
    }
}

func trimmedForTest(_ s: String) -> String {
    var t = Substring(s)
    while t.last?.isWhitespace == true { t = t.dropLast() }
    while t.first?.isWhitespace == true { t = t.dropFirst() }
    return String(t)
}
