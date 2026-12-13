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
        // Small reads fill the read-ahead cache; large ones (decoder windows)
        // go straight into one array, with no intermediate copies.
        if wanted <= Self.readAhead {
            let bytes = try pread(at: offset, count: min(Self.readAhead, length - offset))
            cacheOffset = offset
            cache = bytes
            return bytes.count <= wanted ? bytes : Array(bytes[0..<wanted])
        }
        return try pread(at: offset, count: wanted)
    }

    private func pread(at offset: Int, count: Int) throws(AudioCodecError) -> [UInt8] {
        let descriptor = handle.fileDescriptor
        var failure: Int32 = 0
        let bytes = [UInt8](unsafeUninitializedCapacity: count) { buffer, initialized in
            var done = 0
            while done < count {
                let result = Darwin.pread(descriptor, buffer.baseAddress! + done, count - done, off_t(offset + done))
                if result > 0 {
                    done += result
                } else if result == 0 {
                    break
                } else if errno != EINTR {
                    failure = errno
                    break
                }
            }
            initialized = done
        }
        if failure != 0 { throw .io(String(cString: strerror(failure))) }
        return bytes
    }
}
