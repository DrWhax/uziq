import AudioAAC
import AudioCodecAPI
import AudioFLAC
import AudioMP3
import AudioPCM
import AudioTags
import Darwin.malloc
import Foundation
import UziqAudioProtocol

/// Opens the right decoder for a file: Uziq's memory-safe decoders first,
/// AudioToolbox (still in this sandbox) for anything they do not support.
enum DecoderSelection {
    /// Uziq's memory-safe decoders, tried in order on the file's first bytes.
    static let formats: [any AudioFormatDecoder.Type] = [
        FLACFormatDecoder.self,
        WAVFormatDecoder.self,
        AIFFFormatDecoder.self,
        MP3FormatDecoder.self,
        AACFormatDecoder.self,
    ]

    /// Decoders to try for a file. An ID3 tag can precede FLAC (hiding its
    /// marker from the first bytes) or raw AAC (which the MP3 decoder
    /// refuses), so ID3-tagged files get those decoders too.
    static func candidates(for prefix: [UInt8], source: any ByteSource) -> [any AudioFormatDecoder.Type] {
        var matching = formats.filter { $0.matches(prefix: prefix) }
        if prefix.starts(with: Array("ID3".utf8)) {
            if !matching.contains(where: { $0 == FLACFormatDecoder.self }), FLACFormatDecoder.matches(source: source) {
                matching.insert(FLACFormatDecoder.self, at: 0)
            }
            if !matching.contains(where: { $0 == AACFormatDecoder.self }) {
                matching.append(AACFormatDecoder.self)
            }
        }
        return matching
    }

    static func open(_ source: FileByteSource, fileExtension: String) throws -> (any AudioDecoder, String) {
        let prefix = (try? source.read(at: 0, count: 64)) ?? []
        for format in candidates(for: prefix, source: source) {
            do {
                let decoder = try format.open(source)
                try validate(decoder.info)
                return (decoder, "uziq")
            } catch {
                // Not supported by this decoder, or our decoder failed: fall back.
                continue
            }
        }
        let decoder = try AppleAudioDecoder(source: source, fileExtension: fileExtension)
        try validate(decoder.info)
        return (decoder, "apple")
    }

    private static func validate(_ info: AudioStreamInfo) throws {
        guard AudioCodecLimits.sampleRates.contains(info.sampleRate),
              (1...AudioServiceLimits.maximumChannels).contains(info.channels) else {
            throw AudioCodecError.unsupported("sample rate or channel count out of range")
        }
    }

    static func description(of decoder: any AudioDecoder, using name: String) -> AudioStreamDescription {
        let info = decoder.info
        return AudioStreamDescription(
            codec: info.codec,
            sampleRate: Double(info.sampleRate),
            channels: info.channels,
            bitsPerSample: info.bitsPerSample,
            totalFrames: info.totalFrames,
            bitrate: info.bitrate,
            decoder: name
        )
    }
}

/// One open file being decoded. All access goes through its serial queue.
private final class DecodingSession {
    let queue: DispatchQueue
    let decoder: any AudioDecoder
    let channels: Int
    var position: Int64 = 0
    var lastUsed = Date()

    init(id: Int, decoder: any AudioDecoder) {
        queue = DispatchQueue(label: "com.crambledeggs.uziq.AudioService.session.\(id)")
        self.decoder = decoder
        channels = decoder.info.channels
    }
}

final class AudioService: NSObject, AudioServiceProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [Int: DecodingSession] = [:]
    private let workQueue = DispatchQueue(label: "com.crambledeggs.uziq.AudioService.work", attributes: .concurrent)
    /// Limits tag reads running at once.
    private let workSlots = DispatchSemaphore(value: 3)
    /// One waveform at a time: skipping through tracks must not pile them up.
    private let waveformSlot = DispatchSemaphore(value: 1)
    /// Ends the worker when it has nothing to do; see `IdleExit`.
    let idleExit = IdleExit()

    override init() {
        super.init()
        idleExit.hasOpenSessions = { [weak self] in
            guard let self else { return false }
            self.lock.lock()
            defer { self.lock.unlock() }
            return !self.sessions.isEmpty
        }
    }

    func open(_ file: FileHandle, fileExtension: String, reply: @escaping (Int, Data?, String?) -> Void) {
        idleExit.begin()
        workQueue.async { [self] in
            defer { idleExit.end() }
            do {
                let source = try FileByteSource(handle: file)
                let (decoder, name) = try DecoderSelection.open(source, fileExtension: fileExtension)
                let description = try JSONEncoder().encode(DecoderSelection.description(of: decoder, using: name))
                lock.lock()
                // Random, so a session number the app kept from before a
                // worker restart cannot name someone else's file here.
                var id = Int.random(in: 1...Int(Int32.max))
                while sessions[id] != nil { id = Int.random(in: 1...Int(Int32.max)) }
                sessions[id] = DecodingSession(id: id, decoder: decoder)
                evictOldSessionsLocked()
                lock.unlock()
                reply(id, description, nil)
            } catch {
                reply(0, nil, Self.message(error))
            }
        }
    }

    func read(session id: Int, fromFrame: Int64, maxFrames: Int, reply: @escaping (Data?, Int, Bool, String?) -> Void) {
        idleExit.begin()
        lock.lock()
        let session = sessions[id]
        lock.unlock()
        guard let session else {
            reply(nil, 0, true, "unknown session")
            idleExit.end()
            return
        }
        session.queue.async { [idleExit] in
            defer { idleExit.end() }
            session.lastUsed = Date()
            do {
                let wanted = min(max(1, maxFrames), AudioServiceLimits.maximumFramesPerRead)
                if fromFrame != session.position {
                    try session.decoder.seek(toFrame: max(0, fromFrame))
                    session.position = max(0, fromFrame)
                }
                // Planar output written straight into the reply: channel c
                // starts at c × wanted, compacted only if the stream ends short.
                let channels = session.channels
                var pcm = Data(count: wanted * channels * 4)
                var frames = 0
                var ended = false
                while frames < wanted {
                    let chunk = try session.decoder.read(maxFrames: wanted - frames)
                    let count = chunk.first?.count ?? 0
                    guard count > 0 else {
                        ended = true
                        break
                    }
                    guard chunk.count == channels, count <= wanted - frames, chunk.allSatisfy({ $0.count == count }) else {
                        throw AudioCodecError.malformed("decoder returned inconsistent channels")
                    }
                    pcm.withUnsafeMutableBytes { raw in
                        let destination = raw.bindMemory(to: Float.self)
                        for channel in 0..<channels {
                            let start = channel * wanted + frames
                            chunk[channel].withUnsafeBufferPointer { source in
                                _ = UnsafeMutableBufferPointer(rebasing: destination[start..<(start + count)]).initialize(from: source)
                            }
                        }
                    }
                    frames += count
                }
                session.position += Int64(frames)
                if frames < wanted {
                    var compact = Data(capacity: frames * channels * 4)
                    for channel in 0..<channels {
                        compact.append(pcm[(channel * wanted * 4)..<((channel * wanted + frames) * 4)])
                    }
                    pcm = compact
                }
                MemoryRelief.shared.soon()
                reply(pcm, frames, ended, nil)
            } catch {
                reply(nil, 0, true, Self.message(error))
            }
        }
    }

    func close(session id: Int) {
        idleExit.begin()
        lock.lock()
        sessions[id] = nil
        lock.unlock()
        idleExit.end()
    }

    /// For tests: forget every session, as a restarted worker would.
    func closeAllSessions() {
        lock.lock()
        sessions.removeAll()
        lock.unlock()
    }

    func metadata(_ file: FileHandle, fileExtension: String, reply: @escaping (Data?, String?) -> Void) {
        idleExit.begin()
        workQueue.async { [self] in
            defer { idleExit.end() }
            workSlots.wait()
            defer { workSlots.signal() }
            do {
                let source = try FileByteSource(handle: file)
                var metadata = AudioFileMetadata()
                if let tags = try? AudioTagReader.read(from: source) {
                    metadata.title = tags.title
                    metadata.artist = tags.artist
                    metadata.albumArtist = tags.albumArtist
                    metadata.album = tags.album
                    metadata.genre = tags.genre
                    metadata.date = tags.date
                    metadata.trackNumber = tags.trackNumber
                    metadata.discNumber = tags.discNumber
                    metadata.lyrics = tags.lyrics
                    metadata.musicBrainzTrackID = tags.musicBrainzTrackID
                    metadata.musicBrainzAlbumID = tags.musicBrainzAlbumID
                    metadata.replayGainTrackDB = tags.replayGainTrackDB
                    metadata.replayGainAlbumDB = tags.replayGainAlbumDB
                    if let artwork = tags.artwork, artwork.count <= AudioCodecLimits.maximumArtworkBytes {
                        metadata.artwork = Data(artwork)
                    }
                }
                if let (decoder, name) = try? DecoderSelection.open(source, fileExtension: fileExtension) {
                    metadata.stream = DecoderSelection.description(of: decoder, using: name)
                }
                MemoryRelief.shared.soon()
                reply(try JSONEncoder().encode(metadata), nil)
            } catch {
                reply(nil, Self.message(error))
            }
        }
    }

    func waveform(_ file: FileHandle, fileExtension: String, buckets: Int, reply: @escaping (Data?) -> Void) {
        idleExit.begin()
        workQueue.async { [self] in
            defer { idleExit.end() }
            waveformSlot.wait()
            defer {
                waveformSlot.signal()
                MemoryRelief.shared.soon()
            }
            let count = min(max(1, buckets), AudioServiceLimits.maximumWaveformBuckets)
            guard let source = try? FileByteSource(handle: file),
                  let (decoder, _) = try? DecoderSelection.open(source, fileExtension: fileExtension),
                  let levels = try? Self.levels(decoder: decoder, buckets: count) else {
                reply(nil)
                return
            }
            reply(levels.withUnsafeBufferPointer { Data(buffer: $0) })
        }
    }

    /// RMS level, over all channels, of `buckets` equal parts of the track.
    /// Decodes the whole track: sequential decoding is cheap, while seeking
    /// to sample slices costs far more in files without a seek table.
    static func levels(decoder: any AudioDecoder, buckets: Int) throws -> [Float] {
        guard buckets > 0 else { return [] }
        return try fullLevels(decoder: decoder, buckets: buckets)
    }

    static func fullLevels(decoder: any AudioDecoder, buckets: Int) throws -> [Float] {
        let total = decoder.info.totalFrames ?? 0
        var sums = [Double](repeating: 0, count: buckets)
        var counts = [Int](repeating: 0, count: buckets)
        var chunkLevels: [(sum: Double, count: Int)] = []
        var frame: Int64 = 0
        var decodedSamples = 0
        while true {
            let chunk = try decoder.read(maxFrames: 16_384)
            guard let first = chunk.first, !first.isEmpty else { break }
            if total > 0 {
                // Split the chunk where buckets begin and end.
                var offset = 0
                while offset < first.count {
                    let position = frame + Int64(offset)
                    let bucket = min(buckets - 1, Int(position * Int64(buckets) / total))
                    let bucketEnd = bucket == buckets - 1 ? Int64.max : (Int64(bucket + 1) * total + Int64(buckets) - 1) / Int64(buckets)
                    let length = Int(min(Int64(first.count - offset), max(1, bucketEnd - position)))
                    accumulate(chunk.map { $0[offset..<(offset + length)] }, sum: &sums[bucket], count: &counts[bucket])
                    offset += length
                }
            } else {
                var sum = 0.0
                var count = 0
                accumulate(chunk, sum: &sum, count: &count)
                chunkLevels.append((sum, count))
            }
            frame += Int64(first.count)
            // Hand freed decode buffers back as we go (about every 16 MB).
            decodedSamples += first.count * chunk.count
            if decodedSamples >= 4_000_000 {
                decodedSamples = 0
                malloc_zone_pressure_relief(nil, 0)
            }
        }
        if total <= 0, !chunkLevels.isEmpty {
            for (index, level) in chunkLevels.enumerated() {
                let bucket = min(buckets - 1, index * buckets / chunkLevels.count)
                sums[bucket] += level.sum
                counts[bucket] += level.count
            }
        }
        return (0..<buckets).map { counts[$0] > 0 ? Float((sums[$0] / Double(counts[$0])).squareRoot()) : 0 }
    }

    private static func accumulate<Samples: Collection<Float>>(_ chunk: [Samples], sum: inout Double, count: inout Int) {
        for channel in chunk {
            for sample in channel where sample.isFinite { sum += Double(sample * sample) }
            count += channel.count
        }
    }

    private func evictOldSessionsLocked() {
        while sessions.count > AudioServiceLimits.maximumOpenSessions,
              let oldest = sessions.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key {
            sessions[oldest] = nil
        }
    }

    private static func message(_ error: Error) -> String {
        if let codecError = error as? AudioCodecError {
            switch codecError {
            case .unsupported(let text): return "Unsupported audio: \(text)"
            case .malformed(let text): return "Damaged audio: \(text)"
            case .io(let text): return "Could not read the file: \(text)"
            case .limit(let text): return "Audio exceeds a limit: \(text)"
            }
        }
        return error.localizedDescription
    }
}

/// Ends the worker process once it has been idle for a few seconds with no
/// open tracks. Under Enhanced Security the hardened allocator keeps freed
/// memory resident; exiting hands all of it back, and launchd starts the
/// worker again on the app's next request. Only the real service enables it.
final class IdleExit: @unchecked Sendable {
    var isEnabled = false
    var delay: TimeInterval = 5
    var hasOpenSessions: () -> Bool = { false }
    private let lock = NSLock()
    private var active = 0
    private var generation = 0

    func begin() {
        lock.lock()
        active += 1
        generation += 1
        lock.unlock()
    }

    func end() {
        lock.lock()
        active -= 1
        generation += 1
        let scheduled = generation
        let enabled = isEnabled
        lock.unlock()
        guard enabled else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) { [self] in
            guard !hasOpenSessions() else { return }
            lock.lock()
            let idle = active == 0 && generation == scheduled
            lock.unlock()
            if idle { exit(0) }
        }
    }
}

/// Hands freed memory back to macOS shortly after a burst of work. The
/// hardened allocator keeps freed pages resident for a while; without this,
/// decoding whole files makes the worker's footprint balloon.
final class MemoryRelief: @unchecked Sendable {
    static let shared = MemoryRelief()
    private let queue = DispatchQueue(label: "com.crambledeggs.uziq.AudioService.relief")
    private var scheduled = false

    func soon() {
        queue.async { [self] in
            guard !scheduled else { return }
            scheduled = true
            queue.asyncAfter(deadline: .now() + 2) { [self] in
                scheduled = false
                malloc_zone_pressure_relief(nil, 0)
            }
        }
    }
}

final class AudioServiceDelegate: NSObject, NSXPCListenerDelegate {
    private let service: AudioService = {
        let service = AudioService()
        service.idleExit.isEnabled = true
        return service
    }()

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: AudioServiceProtocol.self)
        connection.exportedObject = service
        connection.resume()
        return true
    }
}
