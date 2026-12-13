// ID3v1 genre list (0–79 from ID3v1, 80–191 the Winamp extensions), used by
// ID3v1, ID3v2 TCON references and the MP4 `gnre` atom.

enum Genres {
    static let names: [String] = [
        "Blues", "Classic Rock", "Country", "Dance", "Disco", "Funk", "Grunge", "Hip-Hop",
        "Jazz", "Metal", "New Age", "Oldies", "Other", "Pop", "R&B", "Rap",
        "Reggae", "Rock", "Techno", "Industrial", "Alternative", "Ska", "Death Metal", "Pranks",
        "Soundtrack", "Euro-Techno", "Ambient", "Trip-Hop", "Vocal", "Jazz+Funk", "Fusion", "Trance",
        "Classical", "Instrumental", "Acid", "House", "Game", "Sound Clip", "Gospel", "Noise",
        "Alternative Rock", "Bass", "Soul", "Punk", "Space", "Meditative", "Instrumental Pop", "Instrumental Rock",
        "Ethnic", "Gothic", "Darkwave", "Techno-Industrial", "Electronic", "Pop-Folk", "Eurodance", "Dream",
        "Southern Rock", "Comedy", "Cult", "Gangsta", "Top 40", "Christian Rap", "Pop/Funk", "Jungle",
        "Native American", "Cabaret", "New Wave", "Psychedelic", "Rave", "Showtunes", "Trailer", "Lo-Fi",
        "Tribal", "Acid Punk", "Acid Jazz", "Polka", "Retro", "Musical", "Rock & Roll", "Hard Rock",
        "Folk", "Folk-Rock", "National Folk", "Swing", "Fast Fusion", "Bebop", "Latin", "Revival",
        "Celtic", "Bluegrass", "Avantgarde", "Gothic Rock", "Progressive Rock", "Psychedelic Rock", "Symphonic Rock", "Slow Rock",
        "Big Band", "Chorus", "Easy Listening", "Acoustic", "Humour", "Speech", "Chanson", "Opera",
        "Chamber Music", "Sonata", "Symphony", "Booty Bass", "Primus", "Porn Groove", "Satire", "Slow Jam",
        "Club", "Tango", "Samba", "Folklore", "Ballad", "Power Ballad", "Rhythmic Soul", "Freestyle",
        "Duet", "Punk Rock", "Drum Solo", "A Cappella", "Euro-House", "Dance Hall", "Goa", "Drum & Bass",
        "Club-House", "Hardcore Techno", "Terror", "Indie", "BritPop", "Afro-Punk", "Polsk Punk", "Beat",
        "Christian Gangsta Rap", "Heavy Metal", "Black Metal", "Crossover", "Contemporary Christian", "Christian Rock", "Merengue", "Salsa",
        "Thrash Metal", "Anime", "JPop", "Synthpop", "Abstract", "Art Rock", "Baroque", "Bhangra",
        "Big Beat", "Breakbeat", "Chillout", "Downtempo", "Dub", "EBM", "Eclectic", "Electro",
        "Electroclash", "Emo", "Experimental", "Garage", "Global", "IDM", "Illbient", "Industro-Goth",
        "Jam Band", "Krautrock", "Leftfield", "Lounge", "Math Rock", "New Romantic", "Nu-Breakz", "Post-Punk",
        "Post-Rock", "Psytrance", "Shoegaze", "Space Rock", "Trop Rock", "World Music", "Neoclassical", "Audiobook",
        "Audio Theatre", "Neue Deutsche Welle", "Podcast", "Indie Rock", "G-Funk", "Dubstep", "Garage Rock", "Psybient",
    ]

    static func name(_ index: Int) -> String? {
        index >= 0 && index < names.count ? names[index] : nil
    }

    /// Resolves ID3v2 TCON values: "(17)", "17", "(17)Rock", "(17)(18)",
    /// "(RX)", "(CR)", "((literal" and plain names. Text after references
    /// (a refinement) wins over the references themselves.
    static func resolveID3(_ values: [String]) -> String? {
        var out: [String] = []
        for raw in values {
            let value = Text.trim(raw)
            if value.isEmpty { continue }
            if let n = TagValue.plainInteger(value) {
                if let g = name(n) { out.append(g) }
                continue
            }
            if value == "RX" { out.append("Remix"); continue }
            if value == "CR" { out.append("Cover"); continue }
            var refs: [String] = []
            var rest = Substring(value)
            while rest.hasPrefix("("), !rest.hasPrefix("((") {
                guard let close = rest.firstIndex(of: ")") else { break }
                let inner = rest[rest.index(after: rest.startIndex)..<close]
                if let n = TagValue.plainInteger(String(inner)), let g = name(n) {
                    refs.append(g)
                } else if inner == "RX" {
                    refs.append("Remix")
                } else if inner == "CR" {
                    refs.append("Cover")
                } else {
                    break
                }
                rest = rest[rest.index(after: close)...]
            }
            if rest.hasPrefix("((") { rest = rest.dropFirst() }
            let refinement = Text.trim(String(rest))
            if !refinement.isEmpty {
                out.append(refinement)
            } else {
                out.append(contentsOf: refs)
            }
        }
        return Text.joined(out)
    }
}

extension TagValue {
    /// A string of 1–4 ASCII digits.
    static func plainInteger(_ s: String) -> Int? {
        guard !s.isEmpty, s.count <= 4, s.allSatisfy(Text.isASCIIDigit) else { return nil }
        return Int(s)
    }
}
