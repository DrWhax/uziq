// ContainerMP4, ported from SignalCodecs DifferentialTests/MP4Tests.swift: every track and
// sample against ffprobe (when that checkout's resources are present) and hand-built hostile
// structures; plus Uziq's additions (audio-only sample entries, a file size apart from the
// bytes, iTunSMPB).

import CodecCore
import Foundation
import XCTest
@testable import ContainerMP4

final class MP4ReferenceTests: XCTestCase {
    struct Stream: Decodable {
        var index: Int; var codec_name: String; var codec_type: String; var width: Int?; var height: Int?
        var sample_rate: String?; var channels: Int?; var time_base: String; var nb_frames: String?; var rotation: Int?
    }
    struct Ref { var streams: [Stream]; var packets: [[Int?]]; var duration: Double }

    static func refs() throws -> [String: Ref] {
        // packets carry a Bool last; decode them as raw JSON to split it off.
        let data = Data(try SignalResources.bytes("MP4/ffprobe.json"))
        guard let raw = try JSONSerialization.jsonObject(with: data) as? [String: [String: Any]] else { return [:] }
        var out: [String: Ref] = [:]
        for (name, v) in raw {
            let streams = try JSONDecoder().decode([Stream].self, from: JSONSerialization.data(withJSONObject: v["streams"] ?? []))
            let packets = ((v["packets"] as? [[Any]]) ?? []).map { p in
                p.map { ($0 as? NSNumber).map { n in CFGetTypeID(n) == CFBooleanGetTypeID() ? (n.boolValue ? 1 : 0) : n.intValue } }
            }
            out[name] = Ref(streams: streams, packets: packets, duration: (v["duration"] as? NSNumber)?.doubleValue ?? -1)
        }
        return out
    }

    func testMatchesFFprobe() throws {
        let refs = try Self.refs()
        for name in ["high_bframes_aac_faststart.mp4", "high_bframes_aac_moov_at_end.mp4", "baseline_video_only.mp4", "main_rotated_90.mp4",
                     "aac_mono_22050.m4a", "gif_like_64x64_faststart.mp4"] {
            let ref = try XCTUnwrap(refs[name])
            let file = try MP4Demuxer.parse(try SignalResources.bytes("MP4/" + name))
            XCTAssertEqual(file.tracks.count, ref.streams.count)
            XCTAssertLessThan(abs(file.durationSeconds - ref.duration), 0.05, "\(file.durationSeconds) vs \(ref.duration)")
            XCTAssertEqual(file.moovBeforeMdat, name.contains("faststart"))
            for (track, stream) in zip(file.tracks, ref.streams) {
                XCTAssertEqual(stream.time_base, "1/\(track.timescale)")
                XCTAssertEqual(Int(stream.nb_frames ?? "-1"), track.samples.count)
                switch track.sampleEntries.first {
                case .unsupported(let fourCC)?:
                    // Uziq does not parse video sample entries.
                    XCTAssert(stream.codec_name == "h264" && track.kind == .video && fourCC == FourCC("avc1"), "\(name): \(fourCC.fourCCString)")
                    XCTAssertEqual(track.rotation, (360 - (stream.rotation ?? 0)) % 360)
                case .aac(let channels, let rate, let config)?:
                    XCTAssert(stream.codec_name == "aac" && track.kind == .audio && channels == stream.channels && "\(rate)" == stream.sample_rate)
                    XCTAssert(config.objectTypeIndication == 0x40 && config.audioSpecificConfig.count >= 2)
                case nil:
                    XCTFail("no sample entry")
                }
                let packets = ref.packets.filter { $0[0] == stream.index }
                XCTAssertEqual(packets.count, track.samples.count)
                let shift = track.presentationOffset
                for (s, p) in zip(track.samples, packets) {
                    XCTAssert(s.size == p[3] && s.offset == p[4] && s.isSync == (p[5] == 1), "\(name) sample at \(s.offset)")
                    XCTAssert(s.decodeTime - shift == Int64(p[2] ?? Int.min) && s.compositionTime - shift == Int64(p[1] ?? Int.min),
                              "\(name) times \(s.decodeTime) \(s.compositionTime) vs \(String(describing: p[2])) \(String(describing: p[1]))")
                }
            }
        }
    }
}

/// Hand-built files for paths ffmpeg does not produce, and hostile structures.
final class MP4StructureTests: XCTestCase {
    static func be32(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }
    static func be64(_ v: UInt64) -> [UInt8] { be32(UInt32(v >> 32)) + be32(UInt32(v & 0xFFFF_FFFF)) }
    static func box(_ type: String, _ body: [UInt8]) -> [UInt8] { be32(UInt32(8 + body.count)) + Array(type.utf8) + body }
    static func full(_ type: String, _ version: UInt8 = 0, _ body: [UInt8]) -> [UInt8] { box(type, [version, 0, 0, 0] + body) }

    /// A one-track file: `samples` sizes in one chunk at `chunkOffset`, optional co64/stz2.
    static func file(sizes: [UInt32], co64: Bool = false, stz2: Bool = false, timescale: UInt32 = 1000, duration: UInt32 = 2000,
                     matrix: [Int32] = [0x10000, 0, 0, 0, 0x10000, 0, 0, 0, 0x4000_0000], mdatPadding: Int = 0, udta: [UInt8] = []) -> [UInt8] {
        let tkhd = full("tkhd", 0, be32(0) + be32(0) + be32(1) + be32(0) + be32(duration) + [UInt8](repeating: 0, count: 8) + [0, 0, 0, 0, 0, 0, 0, 0]
                        + matrix.flatMap { be32(UInt32(bitPattern: $0)) } + be32(64 << 16) + be32(48 << 16))
        let mdhd = full("mdhd", 0, be32(0) + be32(0) + be32(timescale) + be32(duration) + [0x55, 0xC4, 0, 0])
        let hdlr = full("hdlr", 0, be32(0) + Array("vide".utf8) + [UInt8](repeating: 0, count: 12) + [0])
        let avcC = box("avcC", [1, 66, 0, 30, 0xFF, 0xE1, 0, 4, 0x67, 0x42, 0, 30, 1, 0, 2, 0x68, 0xCE])
        let avc1 = box("avc1", [UInt8](repeating: 0, count: 6) + [0, 1] + [UInt8](repeating: 0, count: 16) + [0, 64, 0, 48] + [0, 0x48, 0, 0, 0, 0x48, 0, 0]
                       + be32(0) + [0, 1] + [UInt8](repeating: 0, count: 32) + [0, 0x18, 0xFF, 0xFF] + avcC)
        let stsd = full("stsd", 0, be32(1) + avc1)
        let stts = full("stts", 0, be32(1) + be32(UInt32(sizes.count)) + be32(duration / UInt32(max(sizes.count, 1))))
        let stsc = full("stsc", 0, be32(1) + be32(1) + be32(UInt32(sizes.count)) + be32(1))
        let sizeBox = stz2 ? full("stz2", 0, [0, 0, 0, 16] + be32(UInt32(sizes.count)) + sizes.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] })
                           : full("stsz", 0, be32(0) + be32(UInt32(sizes.count)) + sizes.flatMap(be32))
        let ftyp = box("ftyp", Array("isom".utf8) + be32(512) + Array("isomavc1".utf8))
        func build(offset: UInt64) -> [UInt8] {
            let chunk = co64 ? full("co64", 0, be32(1) + be64(offset)) : full("stco", 0, be32(1) + be32(UInt32(offset)))
            let stbl = box("stbl", stsd + stts + stsc + sizeBox + chunk + full("stss", 0, be32(1) + be32(1)))
            let trak = box("trak", tkhd + box("mdia", mdhd + hdlr + box("minf", stbl)))
            let mvhd = full("mvhd", 0, be32(0) + be32(0) + be32(timescale) + be32(duration) + [UInt8](repeating: 0, count: 80))
            return ftyp + box("moov", mvhd + trak + udta)
        }
        let head = build(offset: 0)
        let mdatBody = [UInt8](repeating: 0xAB, count: Int(sizes.reduce(0, +)) + mdatPadding)
        return build(offset: UInt64(head.count + 8)) + box("mdat", mdatBody)
    }

    func testCo64Stz2AndRotation() throws {
        for (co64, stz2) in [(false, false), (true, false), (false, true), (true, true)] {
            let f = try MP4Demuxer.parse(Self.file(sizes: [100, 50, 7], co64: co64, stz2: stz2,
                                                   matrix: [0, 0x10000, 0, -0x10000, 0, 0, 0, 0, 0x4000_0000]))
            let t = try XCTUnwrap(f.tracks.first)
            XCTAssert(t.samples.map(\.size) == [100, 50, 7] && t.samples[1].offset == t.samples[0].offset + 100)
            XCTAssert(t.samples.map(\.isSync) == [true, false, false] && t.samples.map(\.decodeTime) == [0, 666, 1332])
            XCTAssertEqual(t.rotation, 90)
            XCTAssertEqual(t.sampleEntries, [.unsupported(FourCC("avc1"))])
        }
    }

    func testHostileStructures() {
        // Samples past the end of the file.
        var short = Self.file(sizes: [100, 50])
        short.removeLast(60)
        XCTAssertThrowsError(try MP4Demuxer.parse(short))
        // A box claiming more bytes than its parent has.
        XCTAssertThrowsError(try MP4Demuxer.parse(Self.box("moov", Self.be32(0xFFFF) + Array("trak".utf8))))
        // size < header, size 0 inside a container, no moov, two moovs, fragmented.
        XCTAssertThrowsError(try MP4Demuxer.parse(Self.be32(4) + Array("moov".utf8)))
        XCTAssertThrowsError(try MP4Demuxer.parse(Self.box("moov", Self.be32(0) + Array("trak".utf8))))
        XCTAssertThrowsError(try MP4Demuxer.parse(Self.box("ftyp", Array("isom".utf8) + Self.be32(0))))
        let one = Self.file(sizes: [10])
        XCTAssertThrowsError(try MP4Demuxer.parse(Self.box("moov", []) + Self.box("moov", [])))
        XCTAssertThrowsError(try MP4Demuxer.parse(one + Self.box("moof", [])))
        // Huge table counts are refused before allocating.
        var huge = Self.file(sizes: [10])
        if let i = huge.indices.first(where: { i in i + 8 <= huge.count && Array(huge[i + 4..<i + 8]) == Array("stsz".utf8) }) {
            huge.replaceSubrange(i + 16..<i + 20, with: Self.be32(0x7FFF_FFFF))
        }
        XCTAssertThrowsError(try MP4Demuxer.parse(huge))
        // Deep nesting stays bounded (no recursion beyond the fixed box levels).
        var nested: [UInt8] = []
        for _ in 0..<10_000 { nested = Self.box("moov", nested) }
        XCTAssertThrowsError(try MP4Demuxer.parse(nested))
    }

    /// Uziq: only ftyp + moov in memory, sample offsets checked against the real file size.
    func testFileSizeApartFromTheBytes() throws {
        let whole = Self.file(sizes: [100, 50, 7])
        let mdat = try XCTUnwrap(whole.indices.first { i in i + 8 <= whole.count && Array(whole[i + 4 ..< i + 8]) == Array("mdat".utf8) })
        let leading = Array(whole[..<mdat])
        XCTAssertThrowsError(try MP4Demuxer.parse(leading))                 // samples are past these bytes
        let f = try MP4Demuxer.parse(leading, fileSize: whole.count)
        XCTAssertEqual(f.tracks[0].samples.map(\.size), [100, 50, 7])
        XCTAssertThrowsError(try MP4Demuxer.parse(leading, fileSize: whole.count - 1))
    }

    static func iTunSMPB(_ text: String) -> [UInt8] {
        let item = box("----", full("mean", 0, Array("com.apple.iTunes".utf8)) + full("name", 0, Array("iTunSMPB".utf8))
                       + box("data", be32(1) + be32(0) + Array(text.utf8)))
        return box("udta", full("meta", 0, full("hdlr", 0, be32(0) + Array("mdir".utf8) + [UInt8](repeating: 0, count: 13)) + box("ilst", item)))
    }

    func testITunSMPB() throws {
        let good = try MP4Demuxer.parse(Self.file(sizes: [10], udta: Self.iTunSMPB(" 00000000 00000840 000002F4 00000000000204CC 00000000 00000000")))
        XCTAssertEqual(good.gapless, ITunesGapless(priming: 2112, padding: 756, totalSamples: 132_300))
        // Malformed values are ignored, not errors.
        for text in ["", " 00000000 00000840", " 0 840 2F4 1FFFFFFFFFFFFFFFFF", " zz 840 2F4 204CC", String(repeating: "0", count: 300)] {
            XCTAssertNil(try MP4Demuxer.parse(Self.file(sizes: [10], udta: Self.iTunSMPB(text))).gapless, text)
        }
        XCTAssertNil(try MP4Demuxer.parse(Self.file(sizes: [10])).gapless)
    }
}
