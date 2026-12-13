import AudioCodecAPI
import AudioTags
import CodecCore
import XCTest

// Builders for synthetic tagged files. Each produces the bytes of a minimal
// file of one format so the tests can exercise every frame and edge case.

func ascii(_ s: String) -> [UInt8] { Array(s.utf8) }
func be32(_ v: Int) -> [UInt8] { [UInt8(truncatingIfNeeded: v >> 24), UInt8(truncatingIfNeeded: v >> 16), UInt8(truncatingIfNeeded: v >> 8), UInt8(truncatingIfNeeded: v)] }
func le32(_ v: Int) -> [UInt8] { be32(v).reversed() }
func be16(_ v: Int) -> [UInt8] { [UInt8(truncatingIfNeeded: v >> 8), UInt8(truncatingIfNeeded: v)] }
func be64(_ v: UInt64) -> [UInt8] { (0..<8).map { UInt8(truncatingIfNeeded: v >> UInt64(56 - 8 * $0)) } }
func syncsafe(_ v: Int) -> [UInt8] { [UInt8((v >> 21) & 0x7F), UInt8((v >> 14) & 0x7F), UInt8((v >> 7) & 0x7F), UInt8(v & 0x7F)] }
func utf16le(_ s: String) -> [UInt8] { s.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] } }
func utf16be(_ s: String) -> [UInt8] { s.utf16.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] } }
func latin1(_ s: String) -> [UInt8] { s.unicodeScalars.map { UInt8($0.value) } }

/// Fake image bytes with a recognisable header.
func jpeg(_ n: Int, seed: UInt8 = 1) -> [UInt8] { [0xFF, 0xD8, 0xFF, 0xE0] + (0..<n).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ Int(seed)) } }
func png(_ n: Int) -> [UInt8] { [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + [UInt8](repeating: 0xFF, count: n) }

/// Some MPEG audio frame headers, so "audio" follows the tags.
let mpegFrames: [UInt8] = Array(repeating: [0xFF, 0xFB, 0x90, 0x64] + [UInt8](repeating: 0, count: 413), count: 3).flatMap { $0 }

func readTags(_ bytes: [UInt8], file: StaticString = #filePath, line: UInt = #line) -> AudioTags {
    do {
        return try AudioTagReader.read(from: ArrayByteSource(bytes))
    } catch {
        XCTFail("read failed: \(error)", file: file, line: line)
        return AudioTags()
    }
}

// MARK: ID3v2

enum ID3 {
    struct Frame {
        var id: String
        var body: [UInt8]
        var flags: [UInt8] = [0, 0]
    }

    /// Text frame body: encoding byte + encoded values separated by NULs.
    static func text(_ values: [String], encoding: UInt8 = 3, bom: Bool = true) -> [UInt8] {
        var out: [UInt8] = [encoding]
        for (i, v) in values.enumerated() {
            if i > 0 { out += encoding == 1 || encoding == 2 ? [0, 0] : [0] }
            out += encode(v, encoding: encoding, bom: bom)
        }
        return out
    }

    static func encode(_ s: String, encoding: UInt8, bom: Bool = true) -> [UInt8] {
        switch encoding {
        case 0: return latin1(s)
        case 1: return (bom ? [0xFF, 0xFE] : []) + utf16le(s)
        case 2: return utf16be(s)
        default: return ascii(s)
        }
    }

    static func terminator(_ encoding: UInt8) -> [UInt8] { encoding == 1 || encoding == 2 ? [0, 0] : [0] }

    static func txxx(_ description: String, _ value: String, encoding: UInt8 = 3) -> Frame {
        Frame(id: "TXXX", body: [encoding] + encode(description, encoding: encoding) + terminator(encoding) + encode(value, encoding: encoding))
    }

    static func uslt(_ text: String, encoding: UInt8 = 1) -> Frame {
        Frame(id: "USLT", body: [encoding] + ascii("eng") + encode("", encoding: encoding) + terminator(encoding) + encode(text, encoding: encoding))
    }

    static func apic(type: UInt8, data: [UInt8], description: String = "", encoding: UInt8 = 0) -> Frame {
        Frame(id: "APIC", body: [encoding] + ascii("image/jpeg") + [0, type] + encode(description, encoding: encoding) + terminator(encoding) + data)
    }

    static func ufid(owner: String, id: String) -> Frame {
        Frame(id: "UFID", body: ascii(owner) + [0] + ascii(id))
    }

    /// A whole tag. `major` 3 or 4 (frames as given) or 2 (3-char ids).
    static func tag(major: UInt8, frames: [Frame], flags: UInt8 = 0, padding: Int = 16, extendedHeader: [UInt8] = [], unsyncWholeTag: Bool = false) -> [UInt8] {
        var body = extendedHeader
        for f in frames {
            if major == 2 {
                body += ascii(f.id) + Array(be32(f.body.count)[1...]) + f.body
            } else {
                let size = major == 4 ? syncsafe(f.body.count) : be32(f.body.count)
                body += ascii(f.id) + size + f.flags + f.body
            }
        }
        body += [UInt8](repeating: 0, count: padding)
        if unsyncWholeTag { body = unsynchronise(body) }
        return ascii("ID3") + [major, 0, flags] + syncsafe(body.count) + body
    }

    static func unsynchronise(_ b: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        for (i, x) in b.enumerated() {
            out.append(x)
            if x == 0xFF, i + 1 == b.count || b[i + 1] >= 0xE0 || b[i + 1] == 0 { out.append(0) }
        }
        return out
    }
}

// MARK: ID3v1 / APEv2

func id3v1(title: String, artist: String, album: String, year: String, track: UInt8?, genre: UInt8) -> [UInt8] {
    func field(_ s: String, _ n: Int) -> [UInt8] { Array((latin1(s) + [UInt8](repeating: 0, count: n)).prefix(n)) }
    var comment = field("a comment", 30)
    if let track { comment[28] = 0; comment[29] = track }
    return ascii("TAG") + field(title, 30) + field(artist, 30) + field(album, 30) + field(year, 4) + comment + [genre]
}

func apev2(_ items: [(key: String, value: [UInt8], binary: Bool)]) -> [UInt8] {
    var body: [UInt8] = []
    for item in items {
        body += le32(item.value.count) + le32(item.binary ? 2 : 0) + ascii(item.key) + [0] + item.value
    }
    let footer = ascii("APETAGEX") + le32(2000) + le32(body.count + 32) + le32(items.count) + le32(0) + [UInt8](repeating: 0, count: 8)
    return body + footer
}

// MARK: FLAC / Vorbis comments

func vorbisComment(_ fields: [String], vendor: String = "test") -> [UInt8] {
    var out = le32(vendor.utf8.count) + ascii(vendor) + le32(fields.count)
    for f in fields { out += le32(f.utf8.count) + ascii(f) }
    return out
}

func flacPicture(type: Int, data: [UInt8], mime: String = "image/jpeg") -> [UInt8] {
    be32(type) + be32(mime.utf8.count) + ascii(mime) + be32(0) + be32(1) + be32(1) + be32(24) + be32(0) + be32(data.count) + data
}

func flacFile(_ blocks: [(type: UInt8, body: [UInt8])]) -> [UInt8] {
    let streamInfo = [UInt8](repeating: 0x11, count: 34)
    var out = ascii("fLaC")
    let all = [(UInt8(0), streamInfo)] + blocks
    for (i, b) in all.enumerated() {
        let last: UInt8 = i == all.count - 1 ? 0x80 : 0
        out += [last | b.type] + Array(be32(b.body.count)[1...]) + b.body
    }
    return out + [0xFF, 0xF8, 0x69, 0x08] + [UInt8](repeating: 0, count: 64)
}

func base64(_ bytes: [UInt8]) -> String {
    let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/")
    var out = ""
    var i = 0
    while i < bytes.count {
        let n = min(3, bytes.count - i)
        var v = 0
        for k in 0..<3 { v = v << 8 | (k < n ? Int(bytes[i + k]) : 0) }
        for k in 0..<4 { out.append(k <= n ? alphabet[(v >> (18 - 6 * k)) & 63] : "=") }
        i += 3
    }
    return out
}

// MARK: Ogg

/// Packets laid out in pages (one packet may span pages).
func oggFile(_ packets: [[UInt8]], serial: Int = 0x1234, pageBody: Int = 4_000) -> [UInt8] {
    var lacing: [[UInt8]] = []
    for p in packets {
        var l = [UInt8](repeating: 255, count: p.count / 255)
        l.append(UInt8(p.count % 255))
        lacing.append(l)
    }
    let allLacing = lacing.flatMap { $0 }
    let data = packets.flatMap { $0 }
    var out: [UInt8] = []
    var li = 0
    var di = 0
    var sequence = 0
    while li < allLacing.count {
        var segs: [UInt8] = []
        var bodyLength = 0
        while li < allLacing.count, segs.count < 255, bodyLength < pageBody {
            segs.append(allLacing[li])
            bodyLength += Int(allLacing[li])
            li += 1
        }
        let type: UInt8 = sequence == 0 ? 0x02 : 0
        out += ascii("OggS") + [0, type] + [UInt8](repeating: 0, count: 8) + le32(serial) + le32(sequence) + le32(0) + [UInt8(segs.count)] + segs
        out += data[di..<(di + bodyLength)]
        di += bodyLength
        sequence += 1
    }
    return out
}

// MARK: RIFF / AIFF

func riffChunk(_ id: String, _ data: [UInt8]) -> [UInt8] {
    ascii(id) + le32(data.count) + data + (data.count & 1 == 1 ? [0] : [])
}

func wavFile(_ chunks: [[UInt8]]) -> [UInt8] {
    let fmt = riffChunk("fmt ", [1, 0, 1, 0] + le32(44_100) + le32(88_200) + [2, 0, 16, 0])
    let data = riffChunk("data", [UInt8](repeating: 0, count: 64))
    let body = ascii("WAVE") + fmt + data + chunks.flatMap { $0 }
    return ascii("RIFF") + le32(body.count) + body
}

func infoList(_ items: [(String, String)]) -> [UInt8] {
    riffChunk("LIST", ascii("INFO") + items.flatMap { riffChunk($0.0, ascii($0.1) + [0]) })
}

func aiffChunk(_ id: String, _ data: [UInt8]) -> [UInt8] {
    ascii(id) + be32(data.count) + data + (data.count & 1 == 1 ? [0] : [])
}

func aiffFile(_ chunks: [[UInt8]], form: String = "AIFF") -> [UInt8] {
    let comm = aiffChunk("COMM", be16(2) + be32(16) + be16(16) + [0x40, 0x0E, 0xAC, 0x44, 0, 0, 0, 0, 0, 0])
    let ssnd = aiffChunk("SSND", [UInt8](repeating: 0, count: 40))
    let body = ascii(form) + comm + ssnd + chunks.flatMap { $0 }
    return ascii("FORM") + be32(body.count) + body
}

// MARK: MP4

func atom(_ type: String, _ payload: [UInt8]) -> [UInt8] {
    be32(8 + payload.count) + latin1(type) + payload
}

func atom64(_ type: String, _ payload: [UInt8]) -> [UInt8] {
    be32(1) + latin1(type) + be64(UInt64(16 + payload.count)) + payload
}

func dataAtom(kind: Int, _ value: [UInt8]) -> [UInt8] {
    atom("data", be32(kind) + be32(0) + value)
}

func textItem(_ type: String, _ s: String) -> [UInt8] { atom(type, dataAtom(kind: 1, ascii(s))) }

func freeform(_ name: String, _ value: String, mean: String = "com.apple.iTunes") -> [UInt8] {
    atom("----", atom("mean", [0, 0, 0, 0] + ascii(mean)) + atom("name", [0, 0, 0, 0] + ascii(name)) + dataAtom(kind: 1, ascii(value)))
}

func mp4File(_ items: [[UInt8]], metaFullBox: Bool = true, useUdta: Bool = true, moovFirst: Bool = true, largeMdat: Bool = false) -> [UInt8] {
    let ftyp = atom("ftyp", ascii("M4A ") + be32(0) + ascii("M4A mp42isom"))
    let hdlr = atom("hdlr", [UInt8](repeating: 0, count: 8) + ascii("mdir") + [UInt8](repeating: 0, count: 13))
    let ilst = atom("ilst", items.flatMap { $0 })
    let meta = atom("meta", (metaFullBox ? [0, 0, 0, 0] : []) + hdlr + ilst)
    let mvhd = atom("mvhd", [UInt8](repeating: 0, count: 100))
    let moov = atom("moov", mvhd + (useUdta ? atom("udta", meta) : meta))
    let samples = [UInt8](repeating: 0x21, count: 200)
    let mdat = largeMdat ? atom64("mdat", samples) : atom("mdat", samples)
    return ftyp + (moovFirst ? moov + mdat : mdat + moov)
}

// MARK: Deterministic random numbers for the fuzz loop

struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// Counts reads so tests can check that only tag regions are read.
final class CountingByteSource: ByteSource {
    private let base: ArrayByteSource
    private(set) var bytesRead = 0
    private(set) var reads = 0
    init(_ bytes: [UInt8]) { base = ArrayByteSource(bytes) }
    var length: Int { base.length }
    func read(at offset: Int, count: Int) throws(AudioCodecError) -> [UInt8] {
        let r = try base.read(at: offset, count: count)
        bytesRead += r.count
        reads += 1
        return r
    }
}
