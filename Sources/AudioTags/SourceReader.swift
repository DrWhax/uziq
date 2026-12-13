import AudioCodecAPI

// Bounded access to the file. Tag readers never load the whole file: they
// read headers and the regions they need, and every offset and size taken
// from the file is checked against the file length (and a limit) before the
// bytes are requested.

/// Exact-length reads at absolute offsets.
struct SourceReader {
    let source: any ByteSource
    /// File length, fixed when the reader is made.
    let length: Int

    init(_ source: any ByteSource) {
        self.source = source
        length = max(0, source.length)
    }

    /// True when `[offset, offset + count)` lies inside the file.
    func contains(offset: Int, count: Int) -> Bool {
        offset >= 0 && count >= 0 && offset <= length && count <= length - offset
    }

    /// Exactly `count` bytes at `offset`. Throws `.malformed` when the region
    /// runs past the end of the file and `.limit` when `count > limit`.
    func bytes(at offset: Int, count: Int, limit: Int = Int.max) throws(AudioCodecError) -> [UInt8] {
        guard contains(offset: offset, count: count) else {
            throw .malformed("region \(offset)+\(count) past end of file (\(length))")
        }
        guard count <= limit else { throw .limit("region of \(count) bytes above \(limit)") }
        if count == 0 { return [] }
        let data = try source.read(at: offset, count: count)
        guard data.count == count else { throw .io("short read at \(offset): \(data.count) of \(count)") }
        return data
    }

    /// Up to `count` bytes at `offset` (fewer at the end of the file).
    func prefix(at offset: Int, count: Int) throws(AudioCodecError) -> [UInt8] {
        guard offset >= 0, offset < length, count > 0 else { return [] }
        return try bytes(at: offset, count: min(count, length - offset))
    }
}

/// A sequential, buffered reader over the window `[position, end)` of the
/// file. Small reads come from a 4 KiB buffer; large ones go to the source.
struct SourceCursor {
    let reader: SourceReader
    private(set) var position: Int
    let end: Int
    private var buffer: [UInt8] = []
    private var bufferStart = 0
    private static let chunk = 4_096

    /// The window is clamped to the file.
    init(_ reader: SourceReader, from start: Int, to end: Int) {
        let clampedEnd = min(max(end, 0), reader.length)
        self.reader = reader
        self.end = clampedEnd
        position = min(max(start, 0), clampedEnd)
    }

    var remaining: Int { end - position }
    var isAtEnd: Bool { position >= end }

    mutating func skip(_ count: Int) throws(AudioCodecError) {
        guard count >= 0, count <= remaining else { throw .malformed("skip of \(count) past end of region") }
        position += count
    }

    mutating func seek(to offset: Int) throws(AudioCodecError) {
        guard offset >= 0, offset <= end else { throw .malformed("seek to \(offset) past end of region") }
        position = offset
    }

    mutating func bytes(_ count: Int, limit: Int = Int.max) throws(AudioCodecError) -> [UInt8] {
        guard count >= 0, count <= remaining else {
            throw .malformed("read of \(count) bytes past end of region (\(remaining) left)")
        }
        guard count <= limit else { throw .limit("field of \(count) bytes above \(limit)") }
        if count == 0 { return [] }
        if position >= bufferStart, position - bufferStart <= buffer.count - count {
            let low = position - bufferStart
            position += count
            return Array(buffer[low..<(low + count)])
        }
        if count <= Self.chunk {
            buffer = try reader.bytes(at: position, count: min(Self.chunk, end - position))
            bufferStart = position
            position += count
            return Array(buffer[0..<count])
        }
        let data = try reader.bytes(at: position, count: count)
        position += count
        return data
    }

    mutating func u8() throws(AudioCodecError) -> UInt8 { try bytes(1)[0] }

    mutating func u16be() throws(AudioCodecError) -> Int {
        let b = try bytes(2)
        return Int(b[0]) << 8 | Int(b[1])
    }

    mutating func u32be() throws(AudioCodecError) -> Int { Bytes.u32be(try bytes(4), 0) }
    mutating func u32le() throws(AudioCodecError) -> Int { Bytes.u32le(try bytes(4), 0) }

    /// Reads bytes at an absolute offset inside the window without moving.
    func peek(at offset: Int, count: Int) -> [UInt8]? {
        guard offset >= 0, count >= 0, offset <= end, count <= end - offset else { return nil }
        return try? reader.bytes(at: offset, count: count)
    }
}

/// Integer helpers over byte arrays. Callers check bounds first.
enum Bytes {
    static func u32be(_ b: [UInt8], _ i: Int) -> Int {
        Int(b[i]) << 24 | Int(b[i + 1]) << 16 | Int(b[i + 2]) << 8 | Int(b[i + 3])
    }

    static func u32le(_ b: [UInt8], _ i: Int) -> Int {
        Int(b[i + 3]) << 24 | Int(b[i + 2]) << 16 | Int(b[i + 1]) << 8 | Int(b[i])
    }

    static func u64be(_ b: [UInt8], _ i: Int) -> UInt64 {
        var v: UInt64 = 0
        for k in 0..<8 { v = v << 8 | UInt64(b[i + k]) }
        return v
    }

    static func u64le(_ b: [UInt8], _ i: Int) -> UInt64 {
        var v: UInt64 = 0
        for k in (0..<8).reversed() { v = v << 8 | UInt64(b[i + k]) }
        return v
    }

    /// True when `b[i..<i+literal.count]` equals the ASCII literal.
    static func matches(_ b: [UInt8], at i: Int, _ literal: String) -> Bool {
        let lit = Array(literal.utf8)
        guard i >= 0, b.count - i >= lit.count else { return false }
        for k in 0..<lit.count where b[i + k] != lit[k] { return false }
        return true
    }

    /// Four-character code as a String (Latin-1, so © stays ©).
    static func fourCC(_ b: [UInt8], _ i: Int) -> String {
        guard i >= 0, b.count - i >= 4 else { return "" }
        return Text.latin1(Array(b[i..<(i + 4)]))
    }
}

/// Runs a sub-reader; a malformed or over-limit structure ends that reader
/// (keeping what it collected) without failing the whole read. Source I/O
/// errors still propagate.
func attempt(_ body: () throws(AudioCodecError) -> Void) throws(AudioCodecError) {
    do {
        try body()
    } catch {
        if case .io = error { throw error }
    }
}
