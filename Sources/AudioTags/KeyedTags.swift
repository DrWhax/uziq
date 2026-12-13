// Field-name keyed tags (Vorbis comments, APEv2 items, ID3v2 TXXX
// descriptions, MP4 freeform names) and their mapping onto `AudioTags`, with
// the same key fallbacks as the app's FLAC reader.

struct KeyedTags {
    /// Upper-cased key → values in file order.
    private(set) var values: [String: [String]] = [:]
    private(set) var count = 0

    mutating func add(_ key: String, _ value: String) {
        values[key.uppercased(), default: []].append(value)
        count += 1
    }

    func all(_ keys: [String]) -> [String] {
        for k in keys {
            if let v = values[k], !Text.cleanAll(v).isEmpty { return v }
        }
        return []
    }

    func first(_ keys: [String]) -> String? { Text.first(all(keys)) }
    func joined(_ keys: [String]) -> String? { Text.joined(all(keys)) }

    static let titleKeys = ["TITLE"]
    static let artistKeys = ["ARTIST"]
    static let albumArtistKeys = ["ALBUMARTIST", "ALBUM_ARTIST", "ALBUM ARTIST"]
    static let albumKeys = ["ALBUM"]
    static let genreKeys = ["GENRE"]
    static let dateKeys = ["DATE", "YEAR"]
    static let trackKeys = ["TRACKNUMBER", "TRACK", "TRACKNUM", "TRACK_NUMBER"]
    static let discKeys = ["DISCNUMBER", "DISC", "DISCNUM", "DISC_NUMBER"]
    static let lyricsKeys = ["LYRICS", "UNSYNCEDLYRICS", "UNSYNCED LYRICS"]
    static let trackIDKeys = ["MUSICBRAINZ_TRACKID", "MUSICBRAINZ TRACK ID"]
    static let albumIDKeys = ["MUSICBRAINZ_ALBUMID", "MUSICBRAINZ ALBUM ID"]
    static let trackGainKeys = ["REPLAYGAIN_TRACK_GAIN"]
    static let albumGainKeys = ["REPLAYGAIN_ALBUM_GAIN"]

    /// Maps the keys onto tags. Artists and genres keep every value (joined
    /// with "; "); other fields take the first non-empty value.
    func tags() -> AudioTags {
        var t = AudioTags()
        t.title = first(Self.titleKeys)
        t.artist = joined(Self.artistKeys)
        t.albumArtist = joined(Self.albumArtistKeys)
        t.album = first(Self.albumKeys)
        t.genre = joined(Self.genreKeys)
        t.date = first(Self.dateKeys)
        t.trackNumber = TagValue.number(first(Self.trackKeys))
        t.discNumber = TagValue.number(first(Self.discKeys))
        t.lyrics = first(Self.lyricsKeys)
        t.musicBrainzTrackID = first(Self.trackIDKeys)
        t.musicBrainzAlbumID = first(Self.albumIDKeys)
        t.replayGainTrackDB = TagValue.decibels(first(Self.trackGainKeys))
        t.replayGainAlbumDB = TagValue.decibels(first(Self.albumGainKeys))
        return t
    }
}
