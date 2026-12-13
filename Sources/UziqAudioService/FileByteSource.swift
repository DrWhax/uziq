import AudioCodecAPI
import Foundation

/// A `ByteSource` over a file handle the app passed to the worker. The worker
/// has no file access of its own; this handle is the only file it can read.
final class FileByteSource: ByteSource {
    let handle: FileHandle
    let length: Int
    /// Small read-ahead cache: decoders read headers in many small pieces.
    private var cacheOffset = 0
    private var cache: [UInt8] = []
    private static let readAhead = 64 * 1_024

    init(handle: FileHandle) throws {
        self.handle = handle
        let end = try handle.seekToEnd()
        guard end <= UInt64(Int.max) else { throw AudioCodecError.limit("file too large") }
        length = Int(end)
    }

    func read(at offset: Int, count: Int) throws(AudioCodecError) -> [UInt8] {
        guard offset >= 0, count >= 0 else { throw .io("negative offset or count") }
        guard offset < length, count > 0 else { return [] }
        let wanted = min(count, length - offset)
        if offset >= cacheOffset, offset + wanted <= cacheOffset + cache.count {
            let start = offset - cacheOffset
            return Array(cache[start..<(start + wanted)])
        }
        let fetch = min(max(wanted, Self.readAhead), length - offset)
        let bytes: [UInt8]
        do {
            try handle.seek(toOffset: UInt64(offset))
            bytes = [UInt8](try handle.read(upToCount: fetch) ?? Data())
        } catch {
            throw .io(error.localizedDescription)
        }
        if wanted <= Self.readAhead {
            cacheOffset = offset
            cache = bytes
        }
        return Array(bytes.prefix(wanted))
    }
}
