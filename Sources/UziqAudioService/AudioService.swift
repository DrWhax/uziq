import AudioAAC
import AudioCodecAPI
import AudioFLAC
import AudioMP3
import AudioPCM
import AudioTags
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
    /// Limits whole-file work (tags, waveforms) running at once.
    private let workSlots = DispatchSemaphore(value: 3)

    func open(_ file: FileHandle, fileExtension: String, reply: @escaping (Int, Data?, String?) -> Void) {
        workQueue.async { [self] in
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
        lock.lock()
        let session = sessions[id]
        lock.unlock()
        guard let session else {
            reply(nil, 0, true, "unknown session")
            return
        }
        session.queue.async {
            session.lastUsed = Date()
            do {
                let wanted = min(max(1, maxFrames), AudioServiceLimits.maximumFramesPerRead)
                if fromFrame != session.position {
                    try session.decoder.seek(toFrame: max(0, fromFrame))
                    session.position = max(0, fromFrame)
                }
                var planes = [[Float]](repeating: [], count: session.channels)
                var frames = 0
                var ended = false
                // Fill the request; decoders may return less than asked.
                while frames < wanted {
                    let chunk = try session.decoder.read(maxFrames: wanted - frames)
                    let count = chunk.first?.count ?? 0
                    guard count > 0 else {
                        ended = true
                        break
                    }
                    guard chunk.count == session.channels, chunk.allSatisfy({ $0.count == count }) else {
                        throw AudioCodecError.malformed("decoder returned inconsistent channels")
                    }
                    for channel in 0..<session.channels { planes[channel].append(contentsOf: chunk[channel]) }
                    frames += count
                }
                session.position += Int64(frames)
                var pcm = Data(capacity: frames * session.channels * 4)
                for plane in planes {
                    plane.withUnsafeBufferPointer { pcm.append(contentsOf: UnsafeRawBufferPointer($0)) }
                }
                reply(pcm, frames, ended, nil)
            } catch {
                reply(nil, 0, true, Self.message(error))
            }
        }
    }

    func close(session id: Int) {
        lock.lock()
        sessions[id] = nil
        lock.unlock()
    }

    /// For tests: forget every session, as a restarted worker would.
    func closeAllSessions() {
        lock.lock()
        sessions.removeAll()
        lock.unlock()
    }

    func metadata(_ file: FileHandle, fileExtension: String, reply: @escaping (Data?, String?) -> Void) {
        workQueue.async { [self] in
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
                reply(try JSONEncoder().encode(metadata), nil)
            } catch {
                reply(nil, Self.message(error))
            }
        }
    }

    func waveform(_ file: FileHandle, fileExtension: String, buckets: Int, reply: @escaping (Data?) -> Void) {
        workQueue.async { [self] in
            workSlots.wait()
            defer { workSlots.signal() }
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

    /// RMS level of the first channel in `buckets` equal parts of the track.
    static func levels(decoder: any AudioDecoder, buckets: Int) throws -> [Float] {
        let total = decoder.info.totalFrames ?? 0
        var sums = [Double](repeating: 0, count: buckets)
        var counts = [Int](repeating: 0, count: buckets)
        var frame: Int64 = 0
        // Without a known length, collect per-chunk levels and spread them afterwards.
        var chunkLevels: [(sum: Double, count: Int)] = []
        while true {
            let chunk = try decoder.read(maxFrames: 65_536)
            guard let first = chunk.first, !first.isEmpty else { break }
            if total > 0 {
                for (index, sample) in first.enumerated() where index % 4 == 0 {
                    let bucket = min(buckets - 1, Int((frame + Int64(index)) * Int64(buckets) / total))
                    sums[bucket] += Double(sample * sample)
                    counts[bucket] += 1
                }
            } else {
                var sum = 0.0
                for index in stride(from: 0, to: first.count, by: 4) { sum += Double(first[index] * first[index]) }
                chunkLevels.append((sum, (first.count + 3) / 4))
            }
            frame += Int64(first.count)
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

final class AudioServiceDelegate: NSObject, NSXPCListenerDelegate {
    private let service = AudioService()

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: AudioServiceProtocol.self)
        connection.exportedObject = service
        connection.resume()
        return true
    }
}
