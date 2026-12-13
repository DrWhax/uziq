import AudioCodecAPI

/// A refillable window onto a `ByteSource`: the decoder never holds more of
/// the file than one window (normally `readSize` bytes, more only while one
/// unusually large frame needs it, up to the frame size cap).
struct ByteWindow {
    let source: any ByteSource
    /// File length; lowered if the source ends earlier than it claimed.
    private(set) var fileLength: Int
    /// Bytes of the file from `base` on.
    private(set) var bytes: [UInt8] = []
    private(set) var base = 0
    let readSize: Int

    init(source: any ByteSource, readSize: Int) {
        self.source = source
        self.fileLength = max(0, source.length)
        self.readSize = readSize
    }

    /// File offset just past the window.
    var end: Int { base + bytes.count }

    /// Makes the window hold `[offset, offset + minimum)`, or as much of it as
    /// the file has. When it must read, it reads at least `readSize` bytes.
    mutating func cover(_ offset: Int, minimum: Int) throws(AudioCodecError) {
        guard offset >= 0, offset < fileLength else { return }
        let wanted = offset + min(max(0, minimum), fileLength - offset)
        if offset >= base && wanted <= end { return }
        let target = offset + min(max(minimum, readSize), fileLength - offset)
        if offset >= base && offset <= end {
            // Keep the tail that is still needed; the storage is reused.
            bytes.removeSubrange(0..<(offset - base))
        } else {
            bytes.removeAll(keepingCapacity: true)
        }
        base = offset
        while end < target {
            let count = target - end
            let chunk = try source.read(at: end, count: count)
            if chunk.isEmpty {
                fileLength = end  // The source is shorter than it said.
                break
            }
            if chunk.count > count {
                bytes.append(contentsOf: chunk[0..<count])
            } else {
                bytes.append(contentsOf: chunk)
            }
        }
    }

    /// The byte at `offset` (which `cover` made available), or nil.
    func byte(at offset: Int) -> UInt8? {
        guard offset >= base, offset < end else { return nil }
        return bytes[offset - base]
    }

    /// Copies `count` bytes from `offset`, or nil if the window lacks them.
    func copy(_ offset: Int, count: Int) -> [UInt8]? {
        guard count >= 0, offset >= base, count <= end - offset else { return nil }
        let start = offset - base
        return Array(bytes[start..<(start + count)])
    }
}
