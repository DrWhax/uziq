import AudioCodecAPI

// Ogg (RFC 3533) with Vorbis, Opus, Speex or FLAC in the first logical
// stream. Reads pages from the start only until the comment header packet is
// complete:
//
//   page := "OggS" version:8 type:8 granule:64 serial:32 sequence:32 crc:32
//           segments:8 lacing[segments] body
//
// Vorbis: packet 2 is "\x03vorbis" + comments; Opus: "OpusTags" + comments;
// Speex: packet 2 is the comments; Ogg FLAC: packets after the "\x7FFLAC"
// header are FLAC metadata blocks (VORBIS_COMMENT, PICTURE).

enum OggTags {
    private static let maximumPages = 2_048
    /// Comment packets carry base64 pictures, so allow the artwork limit plus slack.
    private static let maximumPacketBytes = VorbisComment.maximumEncodedPicture + 2 * AudioCodecLimits.maximumTextBytes
    private static let maximumPackets = 64

    static func read(_ r: SourceReader) throws(AudioCodecError) -> AudioTags {
        var comments: VorbisComment.Parsed?
        var codec = Codec.unknown
        var packets = 0
        var flacPictures: [(type: Int, data: [UInt8])] = []
        try attempt { () throws(AudioCodecError) in
            try forEachPacket(r) { (packet) throws(AudioCodecError) -> Bool in
                packets += 1
                if packets == 1 {
                    codec = Codec(identification: packet)
                    return codec != .unknown
                }
                switch codec {
                case .vorbis:
                    guard Bytes.matches(packet, at: 0, "\u{03}vorbis") else { return true }
                    comments = VorbisComment.parse(Array(packet[7...]))
                    return false
                case .opus:
                    guard Bytes.matches(packet, at: 0, "OpusTags") else { return true }
                    comments = VorbisComment.parse(Array(packet[8...]))
                    return false
                case .speex:
                    comments = VorbisComment.parse(packet)
                    return false
                case .flac:
                    guard let first = packet.first else { return true }
                    let type = first & 0x7F
                    let body = Array(packet.dropFirst(4))
                    if type == 4 {
                        comments = VorbisComment.parse(body)
                    } else if type == 6, let picture = FLACPicture.parse(body) {
                        flacPictures.append(picture)
                    }
                    return first & 0x80 == 0 && packets < maximumPackets
                case .unknown:
                    return false
                }
            }
        }
        // PICTURE blocks are offered before METADATA_BLOCK_PICTURE comments.
        var picker = ArtworkPicker()
        for p in flacPictures { picker.offer(type: p.type, data: p.data) }
        var tags = AudioTags()
        if let comments { tags = VorbisComment.tags(comments, picker: &picker) }
        tags.artwork = picker.best
        return tags
    }

    private enum Codec {
        case vorbis, opus, speex, flac, unknown

        init(identification p: [UInt8]) {
            if Bytes.matches(p, at: 0, "\u{01}vorbis") {
                self = .vorbis
            } else if Bytes.matches(p, at: 0, "OpusHead") {
                self = .opus
            } else if Bytes.matches(p, at: 0, "Speex   ") {
                self = .speex
            } else if p.first == 0x7F, Bytes.matches(p, at: 1, "FLAC") {
                self = .flac
            } else {
                self = .unknown
            }
        }
    }

    /// Calls `body` with each packet of the first logical stream until it
    /// returns false, the pages run out or a bound is reached.
    private static func forEachPacket(
        _ r: SourceReader, _ body: ([UInt8]) throws(AudioCodecError) -> Bool
    ) throws(AudioCodecError) {
        var pos = 0
        var serial: Int?
        var packet: [UInt8] = []
        for _ in 0..<maximumPages {
            guard r.length - pos >= 27 else { return }
            let h = try r.bytes(at: pos, count: 27)
            guard Bytes.matches(h, at: 0, "OggS"), h[4] == 0 else { throw .malformed("Ogg page at \(pos)") }
            let pageSerial = Bytes.u32le(h, 14)
            let segmentCount = Int(h[26])
            let lacing = try r.bytes(at: pos + 27, count: segmentCount)
            let bodyLength = lacing.reduce(0) { $0 + Int($1) }
            let bodyStart = pos + 27 + segmentCount
            pos = bodyStart + bodyLength
            if serial == nil {
                guard h[5] & 0x02 != 0 else { throw .malformed("first Ogg page is not a stream start") }
                serial = pageSerial
            }
            guard pageSerial == serial else { continue }
            let data = try r.bytes(at: bodyStart, count: bodyLength)
            var offset = 0
            for lace in lacing {
                let n = Int(lace)
                guard packet.count + n <= maximumPacketBytes else { throw .limit("Ogg header packet") }
                packet.append(contentsOf: data[offset..<(offset + n)])
                offset += n
                if n < 255 {
                    let complete = packet
                    packet = []
                    guard try body(complete) else { return }
                }
            }
        }
    }
}
