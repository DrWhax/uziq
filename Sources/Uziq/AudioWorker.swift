import AVFoundation
import Foundation
import UziqAudioProtocol

/// Talks to the sandboxed audio worker (`AudioService.xpc`).
///
/// Uziq does not parse audio files in its own process: it opens each file and
/// hands the worker only that open file. The worker decodes it and returns
/// raw PCM, which the app plays through AVAudioEngine.
final class AudioWorker: @unchecked Sendable {
    static let shared = AudioWorker()

    enum WorkerError: LocalizedError {
        case unavailable
        case timedOut
        case worker(String)

        var errorDescription: String? {
            switch self {
            case .unavailable: "The audio decoder is not available."
            case .timedOut: "The audio decoder did not respond."
            case .worker(let message): message
            }
        }
    }

    private let lock = NSLock()
    private var connection: NSXPCConnection?
    private let localService: AudioServiceProtocol?

    /// `localService` runs the worker's code in-process, for tests.
    init(localService: AudioServiceProtocol? = nil) {
        self.localService = localService
    }

    // MARK: - Decoding sessions

    struct OpenResult: Sendable {
        let session: Int
        let description: AudioStreamDescription
    }

    /// Opens a decoding session. Blocks the caller for at most `timeout`;
    /// opening only reads the file's headers.
    func openSynchronously(_ url: URL, timeout: TimeInterval = 8) throws -> OpenResult {
        do {
            return try openSynchronouslyOnce(url, timeout: timeout)
        } catch where Self.isConnectionError(error) {
            return try openSynchronouslyOnce(url, timeout: timeout)
        }
    }

    private func openSynchronouslyOnce(_ url: URL, timeout: TimeInterval) throws -> OpenResult {
        let handle = try FileHandle(forReadingFrom: url)
        let semaphore = DispatchSemaphore(value: 0)
        let box = ResultBox<OpenResult>()
        callOpen(handle, fileExtension: url.pathExtension) { result in
            box.set(result)
            semaphore.signal()
        }
        guard semaphore.wait(timeout: .now() + timeout) == .success else { throw WorkerError.timedOut }
        return try box.get()
    }

    func open(_ url: URL) async throws -> OpenResult {
        do {
            return try await openOnce(url)
        } catch where Self.isConnectionError(error) {
            return try await openOnce(url)
        }
    }

    private func openOnce(_ url: URL) async throws -> OpenResult {
        let handle = try FileHandle(forReadingFrom: url)
        return try await withCheckedThrowingContinuation { continuation in
            let once = ResumeOnceThrowing(continuation)
            DispatchQueue.global().asyncAfter(deadline: .now() + 15) { once.resume(.failure(WorkerError.timedOut)) }
            callOpen(handle, fileExtension: url.pathExtension) { once.resume($0) }
        }
    }

    private func callOpen(_ handle: FileHandle, fileExtension: String, completion: @escaping @Sendable (Result<OpenResult, Error>) -> Void) {
        guard let service = service(onError: { completion(.failure($0)) }) else {
            completion(.failure(WorkerError.unavailable))
            return
        }
        service.open(handle, fileExtension: fileExtension) { session, descriptionData, error in
            if let error {
                completion(.failure(WorkerError.worker(error)))
            } else if let descriptionData,
                      let description = try? JSONDecoder().decode(AudioStreamDescription.self, from: descriptionData) {
                completion(.success(OpenResult(session: session, description: description)))
            } else {
                completion(.failure(WorkerError.unavailable))
            }
        }
    }

    struct ReadResult: Sendable {
        let pcm: Data
        let frames: Int
        let endOfStream: Bool
    }

    func read(session: Int, fromFrame: Int64, maxFrames: Int) async throws -> ReadResult {
        try await withCheckedThrowingContinuation { continuation in
            let once = ResumeOnceThrowing(continuation)
            DispatchQueue.global().asyncAfter(deadline: .now() + 15) { once.resume(.failure(WorkerError.timedOut)) }
            guard let service = service(onError: { once.resume(.failure($0)) }) else {
                once.resume(.failure(WorkerError.unavailable))
                return
            }
            service.read(session: session, fromFrame: fromFrame, maxFrames: maxFrames) { pcm, frames, ended, error in
                if let error {
                    once.resume(.failure(WorkerError.worker(error)))
                } else {
                    once.resume(.success(ReadResult(pcm: pcm ?? Data(), frames: frames, endOfStream: ended)))
                }
            }
        }
    }

    func close(session: Int) {
        service(onError: { _ in })?.close(session: session)
    }

    // MARK: - Whole-file work

    func metadata(for url: URL) async throws -> AudioFileMetadata {
        do {
            return try await metadataOnce(for: url)
        } catch where Self.isConnectionError(error) {
            return try await metadataOnce(for: url)
        }
    }

    private func metadataOnce(for url: URL) async throws -> AudioFileMetadata {
        let handle = try FileHandle(forReadingFrom: url)
        return try await withCheckedThrowingContinuation { continuation in
            let once = ResumeOnceThrowing(continuation)
            DispatchQueue.global().asyncAfter(deadline: .now() + 60) { once.resume(.failure(WorkerError.timedOut)) }
            guard let service = service(onError: { once.resume(.failure($0)) }) else {
                once.resume(.failure(WorkerError.unavailable))
                return
            }
            service.metadata(handle, fileExtension: url.pathExtension) { data, error in
                if let error {
                    once.resume(.failure(WorkerError.worker(error)))
                } else if let data, let metadata = try? JSONDecoder().decode(AudioFileMetadata.self, from: data) {
                    once.resume(.success(metadata))
                } else {
                    once.resume(.failure(WorkerError.unavailable))
                }
            }
        }
    }

    func waveform(for url: URL, buckets: Int) async -> [Float] {
        let result: [Float]?
        do {
            result = try await waveformOnce(for: url, buckets: buckets)
        } catch where Self.isConnectionError(error) {
            result = try? await waveformOnce(for: url, buckets: buckets)
        } catch {
            result = nil
        }
        return (result ?? []).map { $0.isFinite ? min(max($0, 0), 1) : 0 }
    }

    private func waveformOnce(for url: URL, buckets: Int) async throws -> [Float] {
        let handle = try FileHandle(forReadingFrom: url)
        return try await withCheckedThrowingContinuation { continuation in
            let once = ResumeOnceThrowing(continuation)
            DispatchQueue.global().asyncAfter(deadline: .now() + 120) { once.resume(.failure(WorkerError.timedOut)) }
            guard let service = service(onError: { once.resume(.failure($0)) }) else {
                once.resume(.failure(WorkerError.unavailable))
                return
            }
            service.waveform(handle, fileExtension: url.pathExtension, buckets: buckets) { data in
                guard let data, data.count == buckets * 4 else {
                    once.resume(.success([]))
                    return
                }
                once.resume(.success(data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }))
            }
        }
    }

    /// The worker exits when idle and may crash; a request that meets a
    /// closing connection is worth one retry, which relaunches it. Errors the
    /// worker reports itself are final.
    static func isConnectionError(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == NSCocoaErrorDomain
            && [NSXPCConnectionInterrupted, NSXPCConnectionInvalid].contains(error.code)
    }

    // MARK: - Connection

    private func service(onError: @escaping @Sendable (Error) -> Void) -> AudioServiceProtocol? {
        if let localService { return localService }
        lock.lock()
        defer { lock.unlock() }
        if connection == nil {
            let newConnection = NSXPCConnection(serviceName: AudioServiceLimits.serviceName)
            newConnection.remoteObjectInterface = NSXPCInterface(with: AudioServiceProtocol.self)
            newConnection.invalidationHandler = { [weak self, weak newConnection] in
                guard let self else { return }
                self.lock.lock()
                if self.connection === newConnection { self.connection = nil }
                self.lock.unlock()
            }
            newConnection.resume()
            connection = newConnection
        }
        return connection?.remoteObjectProxyWithErrorHandler { error in
            DiagnosticsLog.shared.record("audio", "Audio worker error: \(error.localizedDescription)")
            onError(error)
        } as? AudioServiceProtocol
    }
}

/// A track opened in the audio worker: the replacement for `AVAudioFile`.
/// Reopens the file once if the worker restarted (for example after a crash).
final class DecodedAudioSource: @unchecked Sendable {
    let url: URL
    let format: AVAudioFormat
    /// Presentation length in frames; an estimate when the file does not say.
    let length: AVAudioFramePosition
    let description: AudioStreamDescription
    private let worker: AudioWorker
    private let lock = NSLock()
    private var session: Int

    var sampleRate: Double { format.sampleRate }

    private init(url: URL, result: AudioWorker.OpenResult, estimatedDuration: Double, worker: AudioWorker) throws {
        let description = result.description
        guard description.sampleRate > 0,
              (1...AudioServiceLimits.maximumChannels).contains(description.channels),
              let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: description.sampleRate,
                channels: AVAudioChannelCount(description.channels),
                interleaved: false
              ) else {
            worker.close(session: result.session)
            throw AudioWorker.WorkerError.worker("Unsupported audio format.")
        }
        self.url = url
        self.format = format
        self.description = description
        self.worker = worker
        session = result.session
        if let frames = description.totalFrames, frames > 0 {
            length = frames
        } else {
            length = AVAudioFramePosition(max(0, estimatedDuration) * description.sampleRate)
        }
    }

    deinit {
        worker.close(session: session)
    }

    static func open(_ url: URL, estimatedDuration: Double = 0, worker: AudioWorker = .shared) throws -> DecodedAudioSource {
        try DecodedAudioSource(url: url, result: worker.openSynchronously(url), estimatedDuration: estimatedDuration, worker: worker)
    }

    static func open(_ url: URL, estimatedDuration: Double = 0, worker: AudioWorker = .shared) async throws -> DecodedAudioSource {
        try DecodedAudioSource(url: url, result: await worker.open(url), estimatedDuration: estimatedDuration, worker: worker)
    }

    /// Decodes up to `maxFrames` frames from `frame`. A nil buffer with
    /// `endOfStream` means nothing is left.
    func read(from frame: AVAudioFramePosition, maxFrames: Int) async throws -> (buffer: AVAudioPCMBuffer?, endOfStream: Bool) {
        let result: AudioWorker.ReadResult
        do {
            result = try await worker.read(session: currentSession, fromFrame: frame, maxFrames: maxFrames)
        } catch AudioWorker.WorkerError.worker(let message) where message == "unknown session" {
            result = try await reopenAndRead(from: frame, maxFrames: maxFrames)
        } catch AudioWorker.WorkerError.worker(let message) {
            throw AudioWorker.WorkerError.worker(message)
        } catch {
            // The connection broke (worker crashed or restarted): reopen once.
            result = try await reopenAndRead(from: frame, maxFrames: maxFrames)
        }
        return (try makeBuffer(result, maxFrames: maxFrames), result.endOfStream)
    }

    private var currentSession: Int {
        lock.lock()
        defer { lock.unlock() }
        return session
    }

    private func swapSession(_ new: Int) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let old = session
        session = new
        return old
    }

    private func reopenAndRead(from frame: AVAudioFramePosition, maxFrames: Int) async throws -> AudioWorker.ReadResult {
        DiagnosticsLog.shared.record("audio", "Reopening a track in the audio worker")
        let reopened = try await worker.open(url)
        guard reopened.description.sampleRate == description.sampleRate,
              reopened.description.channels == description.channels else {
            worker.close(session: reopened.session)
            throw AudioWorker.WorkerError.worker("The track changed while playing.")
        }
        let old = swapSession(reopened.session)
        worker.close(session: old)
        return try await worker.read(session: reopened.session, fromFrame: frame, maxFrames: maxFrames)
    }

    /// Copies the worker's planar samples into a buffer after checking the
    /// sizes agree, so a misbehaving worker cannot make the app overread.
    private func makeBuffer(_ result: AudioWorker.ReadResult, maxFrames: Int) throws -> AVAudioPCMBuffer? {
        let channels = Int(format.channelCount)
        guard result.frames > 0 else { return nil }
        guard result.frames <= maxFrames,
              result.pcm.count == result.frames * channels * 4,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(result.frames)),
              let destination = buffer.floatChannelData else {
            throw AudioWorker.WorkerError.worker("The audio decoder returned malformed audio.")
        }
        result.pcm.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Float.self)
            for channel in 0..<channels {
                let start = channel * result.frames
                for index in 0..<result.frames {
                    let value = samples[start + index]
                    destination[channel][index] = value.isFinite ? value : 0
                }
            }
        }
        buffer.frameLength = AVAudioFrameCount(result.frames)
        return buffer
    }
}

/// Keeps a player node supplied with decoded audio from a `DecodedAudioSource`,
/// about two seconds ahead, and reports when the last sample has played.
@MainActor
final class PCMScheduler {
    private let source: DecodedAudioSource
    private weak var node: AVAudioPlayerNode?
    private let chunkFrames: Int
    private let buffersAhead = 4
    private var nextFrame: AVAudioFramePosition
    private var outstanding = 0
    private var reachedEnd = false
    private var requesting = false
    private var cancelled = false
    private var finished = false
    private let onFinished: @MainActor () -> Void
    private let onFailure: @MainActor (String) -> Void

    init(
        source: DecodedAudioSource,
        node: AVAudioPlayerNode,
        from frame: AVAudioFramePosition,
        onFinished: @escaping @MainActor () -> Void,
        onFailure: @escaping @MainActor (String) -> Void
    ) {
        self.source = source
        self.node = node
        nextFrame = max(0, frame)
        // Half a second per buffer.
        chunkFrames = min(AudioServiceLimits.maximumFramesPerRead, max(4_096, Int(source.sampleRate / 2)))
        self.onFinished = onFinished
        self.onFailure = onFailure
    }

    func start() {
        fill()
    }

    /// Stops feeding the node. Call before stopping the node, so the
    /// completion callbacks of discarded buffers are ignored.
    func cancel() {
        cancelled = true
    }

    private func fill() {
        guard !cancelled, !finished, !requesting, !reachedEnd, outstanding < buffersAhead, node != nil else { return }
        requesting = true
        let from = nextFrame
        let frames = chunkFrames
        let source = source
        Task { @MainActor [weak self] in
            let result: Result<(buffer: AVAudioPCMBuffer?, endOfStream: Bool), Error>
            do {
                result = .success(try await source.read(from: from, maxFrames: frames))
            } catch {
                result = .failure(error)
            }
            self?.handle(result)
        }
    }

    private func handle(_ result: Result<(buffer: AVAudioPCMBuffer?, endOfStream: Bool), Error>) {
        requesting = false
        guard !cancelled, let node else { return }
        switch result {
        case .failure(let error):
            reachedEnd = true
            onFailure(error.localizedDescription)
        case .success(let (buffer, endOfStream)):
            if let buffer, buffer.frameLength > 0 {
                nextFrame += AVAudioFramePosition(buffer.frameLength)
                outstanding += 1
                let isLast = endOfStream
                node.scheduleBuffer(buffer, completionCallbackType: isLast ? .dataPlayedBack : .dataConsumed) { [weak self] _ in
                    Task { @MainActor [weak self] in self?.bufferCompleted(isLast: isLast) }
                }
                if endOfStream { reachedEnd = true }
            } else if endOfStream {
                reachedEnd = true
                if outstanding == 0 { finish() }
            }
            fill()
        }
    }

    private func bufferCompleted(isLast: Bool) {
        guard !cancelled else { return }
        outstanding -= 1
        if isLast || (reachedEnd && outstanding == 0) {
            finish()
        } else {
            fill()
        }
    }

    private func finish() {
        guard !finished, !cancelled else { return }
        finished = true
        onFinished()
    }
}

private final class ResultBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Value, Error> = .failure(AudioWorker.WorkerError.timedOut)

    func set(_ value: Result<Value, Error>) {
        lock.lock()
        result = value
        lock.unlock()
    }

    func get() throws -> Value {
        lock.lock()
        defer { lock.unlock() }
        return try result.get()
    }
}

private final class ResumeOnceThrowing<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?

    init(_ continuation: CheckedContinuation<Value, Error>) {
        self.continuation = continuation
    }

    func resume(_ result: Result<Value, Error>) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(with: result)
    }
}
