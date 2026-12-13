import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation
import Observation

enum EqualizerPreset: String, CaseIterable, Identifiable {
    case flat
    case bassBoost
    case trebleBoost
    case vocal
    case rock
    case custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .flat: "Flat"
        case .bassBoost: "Bass Boost"
        case .trebleBoost: "Treble Boost"
        case .vocal: "Vocal"
        case .rock: "Rock"
        case .custom: "Custom"
        }
    }

    var gains: [Float]? {
        switch self {
        case .flat: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        case .bassBoost: [7, 6, 5, 3, 1, 0, 0, 0, 0, 0]
        case .trebleBoost: [0, 0, 0, 0, 0, 1, 3, 5, 6, 7]
        case .vocal: [-2, -1, 0, 2, 4, 5, 4, 2, 0, -1]
        case .rock: [5, 4, 2, 0, -1, 1, 3, 4, 5, 4]
        case .custom: nil
        }
    }
}

@MainActor
@Observable
final class PlaybackEngine {
    static let equalizerFrequencies: [Float] = [32, 64, 125, 250, 500, 1_000, 2_000, 4_000, 8_000, 16_000]
    private static let audioOutputDefaultsKey = "audio-output-device-uid"

    var currentTrack: Track?
    var isPlaying = false
    @ObservationIgnored var currentTime = 0.0
    var duration = 0.0
    var volume: Float = 1.0 {
        didSet {
            applyLocalVolume()
            spotifyPlayerNode.volume = volume
        }
    }
    var queue: [Track] = []
    private(set) var outputDevices: [AudioOutputDevice] = []
    private(set) var selectedOutputDeviceUID = AudioOutputSelection.systemDefaultUID
    private(set) var activeOutputDeviceName = "System Default"
    private(set) var audioOutputMessage: String?
    private(set) var isSpotifyPCMActive = false
    private(set) var spotifyReceivedByteCount = 0
    private(set) var spotifyAudioError: String?
    var onTrackFailure: ((Track, String) -> Void)?
    var equalizerEnabled: Bool {
        didSet {
            applyEqualizerSettings()
            UserDefaults.standard.set(equalizerEnabled, forKey: "equalizer-enabled")
        }
    }
    var equalizerGains: [Float]
    var equalizerPreset: EqualizerPreset
    var normalizationEnabled: Bool {
        didSet {
            applyLocalVolume()
            UserDefaults.standard.set(normalizationEnabled, forKey: "normalization-enabled")
        }
    }
    var normalizationPreampDB: Float {
        didSet {
            applyLocalVolume()
            UserDefaults.standard.set(normalizationPreampDB, forKey: "normalization-preamp-db")
        }
    }
    var crossfadeDuration: Double {
        didSet {
            UserDefaults.standard.set(crossfadeDuration, forKey: "crossfade-duration")
        }
    }

    private var currentIndex = 0

    @ObservationIgnored private let audioEngine = AVAudioEngine()
    @ObservationIgnored private let primaryPlayerNode = AVAudioPlayerNode()
    @ObservationIgnored private let transitionPlayerNode = AVAudioPlayerNode()
    @ObservationIgnored private let spotifyPlayerNode = AVAudioPlayerNode()
    @ObservationIgnored private let sourceMixer = AVAudioMixerNode()
    @ObservationIgnored private let equalizer = AVAudioUnitEQ(numberOfBands: 10)
    /// Decodes local files; tests run the worker's code in-process.
    @ObservationIgnored var audioWorker: AudioWorker = .shared
    /// The current track, opened in the sandboxed audio worker.
    @ObservationIgnored private var audioSource: DecodedAudioSource?
    @ObservationIgnored private var prefetchedSource: DecodedAudioSource?
    @ObservationIgnored private var prefetchedSourceIndex: Int?
    @ObservationIgnored private var prefetchingSourceIndex: Int?
    /// Feeds decoded audio to each local player node.
    @ObservationIgnored private var schedulers: [ObjectIdentifier: PCMScheduler] = [:]
    @ObservationIgnored private var connectedFormats: [ObjectIdentifier: AVAudioFormat] = [:]
    @ObservationIgnored private var startingFrame: AVAudioFramePosition = 0
    @ObservationIgnored private var totalFrames: AVAudioFramePosition = 0
    @ObservationIgnored private var sampleRate = 44_100.0
    @ObservationIgnored private var scheduleGeneration = 0
    @ObservationIgnored private var progressTimer: Timer?
    @ObservationIgnored private var toggleObserver: NSObjectProtocol?
    @ObservationIgnored private var engineConfigurationObserver: NSObjectProtocol?
    @ObservationIgnored private var audioOutputMonitor: AudioOutputDeviceMonitor?
    @ObservationIgnored private var defaultOutputDeviceID: AudioDeviceID?
    @ObservationIgnored private var activeOutputDeviceID: AudioDeviceID?
    @ObservationIgnored private var ignoringConfigurationChangesUntil = Date.distantPast
    @ObservationIgnored private var sleepObserver: NSObjectProtocol?
    @ObservationIgnored private var wakeObserver: NSObjectProtocol?
    @ObservationIgnored private var removedFilesObserver: NSObjectProtocol?
    @ObservationIgnored private var recoveryTask: Task<Void, Never>?
    @ObservationIgnored private var isSystemSleeping = false
    @ObservationIgnored private var resumeAfterWake = false
    @ObservationIgnored private var positionBeforeSleep = 0.0
    @ObservationIgnored private var trackIDBeforeSleep: String?
    @ObservationIgnored private var nextTrackProvider: (@MainActor () async -> Track?)?
    @ObservationIgnored private var prefetchTask: Task<Void, Never>?
    @ObservationIgnored private var isWaitingForNextTrack = false
    @ObservationIgnored private var spotifyPCMBytes = Data()
    @ObservationIgnored private var spotifyScheduledBuffers: [UUID: AVAudioPCMBuffer] = [:]
    @ObservationIgnored private var spotifyShouldPlay = true
    @ObservationIgnored private var spotifyHasStartedPlayback = false
    @ObservationIgnored private var spotifyIsWaitingForTransition = false
    @ObservationIgnored private var currentReplayGainDB: Double?
    @ObservationIgnored private var activeLocalPlayerIndex = 0
    @ObservationIgnored private var crossfadeTask: Task<Void, Never>?

    private var playerNode: AVAudioPlayerNode {
        activeLocalPlayerIndex == 0 ? primaryPlayerNode : transitionPlayerNode
    }

    private var inactivePlayerNode: AVAudioPlayerNode {
        activeLocalPlayerIndex == 0 ? transitionPlayerNode : primaryPlayerNode
    }

    private let spotifyFramesPerBuffer = 4_096
    private let spotifyPrebufferCount = 4

    init() {
        let defaults = UserDefaults.standard
        equalizerEnabled = defaults.bool(forKey: "equalizer-enabled")
        if let values = defaults.array(forKey: "equalizer-gains") as? [NSNumber], values.count == 10 {
            equalizerGains = values.map(\.floatValue)
        } else {
            equalizerGains = EqualizerPreset.flat.gains!
        }
        equalizerPreset = EqualizerPreset(rawValue: defaults.string(forKey: "equalizer-preset") ?? "") ?? .flat
        normalizationEnabled = defaults.bool(forKey: "normalization-enabled")
        normalizationPreampDB = defaults.object(forKey: "normalization-preamp-db") == nil
            ? 0
            : min(12, max(-12, defaults.float(forKey: "normalization-preamp-db")))
        crossfadeDuration = min(12, max(0, defaults.double(forKey: "crossfade-duration")))
        selectedOutputDeviceUID = defaults.string(forKey: Self.audioOutputDefaultsKey)
            ?? AudioOutputSelection.systemDefaultUID

        audioEngine.attach(primaryPlayerNode)
        audioEngine.attach(transitionPlayerNode)
        audioEngine.attach(spotifyPlayerNode)
        audioEngine.attach(sourceMixer)
        audioEngine.attach(equalizer)
        do {
            try audioEngine.connectNode(primaryPlayerNode, to: sourceMixer, fromBus: 0, toBus: 0, format: nil)
            try audioEngine.connectNode(transitionPlayerNode, to: sourceMixer, fromBus: 0, toBus: 2, format: nil)
            try audioEngine.connectNode(
                spotifyPlayerNode,
                to: sourceMixer,
                fromBus: 0,
                toBus: 1,
                format: SpotifyPCMConverter.outputFormat
            )
            try audioEngine.connectNode(sourceMixer, to: equalizer, format: nil)
            try audioEngine.connectNode(equalizer, to: audioEngine.mainMixerNode, format: nil)
        } catch {
            audioOutputMessage = "Could not set up audio playback: \(error.localizedDescription)"
        }
        applyLocalVolume()
        spotifyPlayerNode.volume = volume
        configureEqualizerBands()
        applyEqualizerSettings()
        refreshAudioOutputSnapshot()
        if AudioOutputSelection.resolveDeviceID(
            selectedUID: selectedOutputDeviceUID,
            devices: outputDevices,
            defaultDeviceID: defaultOutputDeviceID
        ) == nil {
            selectedOutputDeviceUID = AudioOutputSelection.systemDefaultUID
            defaults.set(selectedOutputDeviceUID, forKey: Self.audioOutputDefaultsKey)
        }
        if let deviceID = resolvedOutputDeviceID() {
            do {
                try setAudioEngineOutput(deviceID)
                activeOutputDeviceID = deviceID
                updateActiveOutputName()
            } catch {
                audioOutputMessage = error.localizedDescription
            }
        }
        do {
            try startAudioEngine()
        } catch {
            audioOutputMessage = "Could not start audio output: \(error.localizedDescription)"
        }

        // Track transitions are driven by AVAudioPlayerNode's completion callback.
        // A one-second poll is sufficient for prefetching and internal position
        // bookkeeping; the waveform has its own deliberately slower cadence.
        progressTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateProgress() }
        }
        toggleObserver = NotificationCenter.default.addObserver(
            forName: .uziqTogglePlayback,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.toggle() }
        }
        engineConfigurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: audioEngine,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.audioEngineConfigurationChanged() }
        }
        sleepObserver = NotificationCenter.default.addObserver(
            forName: .uziqWillSleep,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.systemWillSleep() }
        }
        wakeObserver = NotificationCenter.default.addObserver(
            forName: .uziqDidWake,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.systemDidWake() }
        }
        removedFilesObserver = NotificationCenter.default.addObserver(
            forName: .uziqLibraryFilesRemoved,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let removedPaths = notification.object as? Set<String> else { return }
            Task { @MainActor [weak self] in
                guard let self,
                      !self.isSpotifyPCMActive,
                      let currentPath = self.currentTrack?.url.path,
                      removedPaths.contains(currentPath) else { return }
                self.next()
            }
        }
        let audioOutputMonitor = AudioOutputDeviceMonitor { [weak self] in
            Task { @MainActor [weak self] in self?.audioOutputDevicesChanged() }
        }
        self.audioOutputMonitor = audioOutputMonitor
        audioOutputMonitor.start()
    }

    deinit {
        progressTimer?.invalidate()
        prefetchTask?.cancel()
        recoveryTask?.cancel()
        crossfadeTask?.cancel()
        if let toggleObserver { NotificationCenter.default.removeObserver(toggleObserver) }
        if let engineConfigurationObserver { NotificationCenter.default.removeObserver(engineConfigurationObserver) }
        if let sleepObserver { NotificationCenter.default.removeObserver(sleepObserver) }
        if let wakeObserver { NotificationCenter.default.removeObserver(wakeObserver) }
        if let removedFilesObserver { NotificationCenter.default.removeObserver(removedFilesObserver) }
        primaryPlayerNode.stop()
        transitionPlayerNode.stop()
        spotifyPlayerNode.stop()
        audioEngine.stop()
    }

    var systemDefaultOutputName: String {
        outputDevices.first(where: { $0.deviceID == defaultOutputDeviceID })?.name ?? "Unavailable"
    }

    func selectAudioOutput(_ uid: String) {
        refreshAudioOutputSnapshot()
        guard let deviceID = AudioOutputSelection.resolveDeviceID(
            selectedUID: uid,
            devices: outputDevices,
            defaultDeviceID: defaultOutputDeviceID
        ) else {
            audioOutputMessage = "That audio output is no longer available."
            return
        }
        guard deviceID != activeOutputDeviceID else {
            selectedOutputDeviceUID = uid
            UserDefaults.standard.set(uid, forKey: Self.audioOutputDefaultsKey)
            updateActiveOutputName()
            audioOutputMessage = nil
            return
        }

        do {
            try switchAudioEngineOutput(to: deviceID, reason: "output selection")
            selectedOutputDeviceUID = uid
            UserDefaults.standard.set(uid, forKey: Self.audioOutputDefaultsKey)
            activeOutputDeviceID = deviceID
            updateActiveOutputName()
            audioOutputMessage = nil
        } catch {
            audioOutputMessage = "Could not switch audio output: \(error.localizedDescription)"
            DiagnosticsLog.shared.record("audio", audioOutputMessage ?? "Audio output switch failed")
        }
    }

    func refreshAudioOutputs() {
        audioOutputDevicesChanged()
    }

    func play(_ track: Track, in tracks: [Track]? = nil) {
        if isSpotifyPCMActive { endSpotifyPCMStream() }
        NotificationCenter.default.post(name: .uziqLocalPlaybackStarted, object: nil)
        resetStreamingQueue()
        queue = tracks ?? [track]
        let requestedIndex = queue.firstIndex(of: track) ?? 0
        guard let firstAvailable = firstAvailableIndex(startingAt: requestedIndex) else {
            stopPlayback(notifyCompletion: true)
            return
        }
        startTrack(at: firstAvailable)
    }

    func restore(_ track: Track, at seconds: Double) {
        guard fileExists(track),
              let source = try? DecodedAudioSource.open(track.url, estimatedDuration: track.duration, worker: audioWorker) else { return }
        if isSpotifyPCMActive { endSpotifyPCMStream() }
        finishCrossfadeImmediately()
        NotificationCenter.default.post(name: .uziqLocalPlaybackStarted, object: nil)
        resetStreamingQueue()
        queue = [track]
        currentIndex = 0
        scheduleGeneration += 1
        stopLocalNode(primaryPlayerNode)
        stopLocalNode(transitionPlayerNode)
        audioSource = source
        sampleRate = source.sampleRate
        totalFrames = source.length
        currentTrack = track
        currentReplayGainDB = track.replayGainTrackDB ?? track.replayGainAlbumDB
        applyLocalVolume()
        duration = sampleRate > 0 ? Double(totalFrames) / sampleRate : 0
        let restoredSeconds = min(max(0, seconds.isFinite ? seconds : 0), duration)
        let frame = min(totalFrames, AVAudioFramePosition(restoredSeconds * sampleRate))
        currentTime = restoredSeconds
        schedule(source, from: frame, shouldPlay: false)
    }

    func playStreaming(
        _ track: Track,
        nextTrackProvider: @escaping @MainActor () async -> Track?
    ) {
        if isSpotifyPCMActive { endSpotifyPCMStream() }
        NotificationCenter.default.post(name: .uziqLocalPlaybackStarted, object: nil)
        resetStreamingQueue()
        queue = [track]
        self.nextTrackProvider = nextTrackProvider
        currentIndex = 0
        startTrack(at: 0)
    }

    func stopForExternalSpotifyPlayback() {
        if isSpotifyPCMActive { endSpotifyPCMStream() }
        stopPlayback()
    }

    func toggle() {
        guard currentTrack != nil, !isSpotifyPCMActive else { return }
        finishCrossfadeImmediately()
        if isPlaying {
            playerNode.pause()
            isPlaying = false
        } else {
            try? startAudioEngine()
            startNode(playerNode)
            isPlaying = playerNode.isPlaying
        }
    }

    func pause() {
        finishCrossfadeImmediately()
        playerNode.pause()
        isPlaying = false
    }

    func stop() {
        stopPlayback()
    }

    func seek(to seconds: Double) {
        guard let audioSource, !isSpotifyPCMActive else { return }
        finishCrossfadeImmediately()
        let safeSeconds = seconds.isFinite ? max(0, seconds) : 0
        let value = min(safeSeconds, duration > 0 ? duration : safeSeconds)
        let frame = min(totalFrames, max(0, AVAudioFramePosition(value * sampleRate)))
        let shouldResume = isPlaying
        scheduleGeneration += 1
        stopLocalNode(playerNode)
        schedule(audioSource, from: frame, shouldPlay: shouldResume)
        currentTime = value
    }

    func next() {
        guard let nextIndex = firstAvailableIndex(startingAt: currentIndex + 1) else {
            if nextTrackProvider != nil {
                waitForNextTrack()
            } else {
                stopPlayback(notifyCompletion: true)
            }
            return
        }
        startTrack(at: nextIndex)
    }

    func previous() {
        if currentTime > 3 {
            seek(to: 0)
            return
        }
        guard let previousIndex = previousAvailableIndex(before: currentIndex) else {
            seek(to: 0)
            return
        }
        startTrack(at: previousIndex)
    }

    func beginSpotifyPCMStream() {
        guard !isSpotifyPCMActive else { return }
        finishCrossfadeImmediately()
        resetStreamingQueue()
        scheduleGeneration += 1
        stopLocalNode(primaryPlayerNode)
        stopLocalNode(transitionPlayerNode)
        spotifyPlayerNode.stop()
        audioSource = nil
        prefetchedSource = nil
        prefetchedSourceIndex = nil
        currentTrack = nil
        currentTime = 0
        duration = 0
        spotifyPCMBytes.removeAll(keepingCapacity: true)
        spotifyScheduledBuffers.removeAll(keepingCapacity: true)
        spotifyReceivedByteCount = 0
        spotifyAudioError = nil
        spotifyShouldPlay = true
        spotifyHasStartedPlayback = false
        spotifyIsWaitingForTransition = false
        isSpotifyPCMActive = true
        do {
            try startAudioEngine()
        } catch {
            spotifyAudioError = "Could not start the audio engine: \(error.localizedDescription)"
        }
    }

    func enqueueSpotifyPCM(_ data: Data) {
        guard isSpotifyPCMActive,
              !spotifyIsWaitingForTransition,
              !data.isEmpty else { return }
        spotifyReceivedByteCount += data.count
        spotifyPCMBytes.append(data)
        let bytesPerBuffer = spotifyFramesPerBuffer * SpotifyPCMConverter.bytesPerFrame
        while spotifyPCMBytes.count >= bytesPerBuffer {
            guard let converted = SpotifyPCMConverter.makeBuffer(
                from: spotifyPCMBytes,
                maximumFrameCount: spotifyFramesPerBuffer
            ) else { break }

            spotifyPCMBytes.removeFirst(converted.consumedBytes)
            let bufferID = UUID()
            spotifyScheduledBuffers[bufferID] = converted.buffer
            spotifyPlayerNode.scheduleBuffer(converted.buffer, completionCallbackType: .dataConsumed) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.spotifyScheduledBuffers.removeValue(forKey: bufferID)
                }
            }
        }
        guard !spotifyScheduledBuffers.isEmpty else { return }
        if !audioEngine.isRunning {
            do {
                try startAudioEngine()
            } catch {
                spotifyAudioError = "Could not restart the audio engine: \(error.localizedDescription)"
                return
            }
        }
        if spotifyShouldPlay,
           !spotifyHasStartedPlayback,
           spotifyScheduledBuffers.count >= spotifyPrebufferCount {
            spotifyHasStartedPlayback = true
            startNode(spotifyPlayerNode)
        } else if spotifyShouldPlay,
                  spotifyHasStartedPlayback,
                  !spotifyPlayerNode.isPlaying {
            startNode(spotifyPlayerNode)
        }
    }

    func handleSpotifyPlayerEvent(_ event: LibrespotPlayerEvent) {
        guard isSpotifyPCMActive else { return }
        switch event {
        case .trackChanged, .seeked:
            guard spotifyIsWaitingForTransition else { return }
            spotifyIsWaitingForTransition = false
            spotifyShouldPlay = true
        case .playing:
            spotifyIsWaitingForTransition = false
            spotifyShouldPlay = true
            if spotifyHasStartedPlayback,
               !spotifyScheduledBuffers.isEmpty,
               !spotifyPlayerNode.isPlaying {
                startNode(spotifyPlayerNode)
            }
        case .paused:
            spotifyShouldPlay = false
            spotifyPlayerNode.pause()
        case .stopped:
            spotifyShouldPlay = false
            spotifyPlayerNode.pause()
        }
    }

    func prepareForSpotifyTransition() {
        guard isSpotifyPCMActive else { return }
        spotifyIsWaitingForTransition = true
        spotifyShouldPlay = false
        resetSpotifyPCMQueue()
    }

    func setSpotifyPCMPlaying(_ shouldPlay: Bool) {
        guard isSpotifyPCMActive else { return }
        spotifyShouldPlay = shouldPlay
        if shouldPlay {
            if spotifyHasStartedPlayback,
               !spotifyScheduledBuffers.isEmpty,
               !spotifyPlayerNode.isPlaying {
                startNode(spotifyPlayerNode)
            }
        } else {
            spotifyPlayerNode.pause()
        }
    }

    func endSpotifyPCMStream() {
        guard isSpotifyPCMActive else { return }
        scheduleGeneration += 1
        spotifyPlayerNode.stop()
        spotifyPCMBytes.removeAll(keepingCapacity: false)
        spotifyScheduledBuffers.removeAll(keepingCapacity: false)
        spotifyShouldPlay = false
        spotifyHasStartedPlayback = false
        spotifyIsWaitingForTransition = false
        isSpotifyPCMActive = false
        isPlaying = false
    }

    private func resetSpotifyPCMQueue() {
        spotifyPlayerNode.stop()
        spotifyPCMBytes.removeAll(keepingCapacity: true)
        spotifyScheduledBuffers.removeAll(keepingCapacity: true)
        spotifyReceivedByteCount = 0
        spotifyHasStartedPlayback = false
    }

    func setEqualizerGain(_ gain: Float, at index: Int) {
        guard equalizerGains.indices.contains(index) else { return }
        equalizerGains[index] = min(12, max(-12, gain))
        equalizerPreset = .custom
        applyEqualizerSettings()
        persistEqualizer()
    }

    func applyEqualizerPreset(_ preset: EqualizerPreset) {
        guard let gains = preset.gains else { return }
        equalizerPreset = preset
        equalizerGains = gains
        applyEqualizerSettings()
        persistEqualizer()
    }

    private func startTrack(at index: Int) {
        isSpotifyPCMActive = false
        finishCrossfadeImmediately()
        guard index >= 0, index < queue.count, fileExists(queue[index]) else {
            guard let nextIndex = firstAvailableIndex(startingAt: index + 1) else {
                stopPlayback(notifyCompletion: true)
                return
            }
            startTrack(at: nextIndex)
            return
        }

        do {
            let source: DecodedAudioSource
            if prefetchedSourceIndex == index, let prefetchedSource, prefetchedSource.url == queue[index].url {
                source = prefetchedSource
            } else {
                source = try DecodedAudioSource.open(queue[index].url, estimatedDuration: queue[index].duration, worker: audioWorker)
            }
            prefetchedSource = nil
            prefetchedSourceIndex = nil
            scheduleGeneration += 1
            stopLocalNode(primaryPlayerNode)
            stopLocalNode(transitionPlayerNode)
            try startAudioEngine()
            audioSource = source
            sampleRate = source.sampleRate
            totalFrames = source.length
            currentIndex = index
            currentTrack = queue[index]
            currentReplayGainDB = queue[index].replayGainTrackDB ?? queue[index].replayGainAlbumDB
            applyLocalVolume()
            currentTime = 0
            duration = sampleRate > 0 ? Double(totalFrames) / sampleRate : 0
            schedule(source, from: 0, shouldPlay: true)
            isPlaying = playerNode.isPlaying
            if isPlaying {
                NotificationCenter.default.post(name: .uziqTrackPlayed, object: queue[index].id)
            }
        } catch {
            onTrackFailure?(queue[index], "Could not decode or play this file: \(error.localizedDescription)")
            guard let nextIndex = firstAvailableIndex(startingAt: index + 1) else {
                if nextTrackProvider != nil {
                    waitForNextTrack()
                } else {
                    stopPlayback(notifyCompletion: onTrackFailure == nil)
                }
                return
            }
            startTrack(at: nextIndex)
        }
    }

    private func schedule(_ source: DecodedAudioSource, from frame: AVAudioFramePosition, shouldPlay: Bool) {
        startingFrame = frame
        let remaining = max(0, totalFrames - frame)
        guard remaining > 0 || totalFrames == 0 else {
            advanceCurrentTrack()
            return
        }
        let node = playerNode
        stopLocalNode(node)
        do {
            try connect(node, for: source.format)
        } catch {
            handleStreamFailure("Could not play this format: \(error.localizedDescription)")
            return
        }
        let generation = scheduleGeneration
        let scheduler = PCMScheduler(
            source: source,
            node: node,
            from: frame,
            onFinished: { [weak self] in
                guard let self, self.scheduleGeneration == generation else { return }
                self.advanceCurrentTrack()
            },
            onFailure: { [weak self] message in
                guard let self, self.scheduleGeneration == generation else { return }
                self.handleStreamFailure(message)
            }
        )
        schedulers[ObjectIdentifier(node)] = scheduler
        scheduler.start()
        if shouldPlay {
            startNode(node)
            isPlaying = node.isPlaying
        } else {
            isPlaying = false
        }
    }

    /// Stops a local player node and the scheduler that feeds it.
    private func stopLocalNode(_ node: AVAudioPlayerNode) {
        schedulers.removeValue(forKey: ObjectIdentifier(node))?.cancel()
        node.stop()
    }

    private func startNode(_ node: AVAudioPlayerNode) {
        do {
            try node.playAudio()
        } catch {
            DiagnosticsLog.shared.record("audio", "Could not start a player node: \(error.localizedDescription)")
        }
    }

    /// Connects a local player node in the decoded format of its track; the
    /// mixer converts sample rates and channel layouts.
    private func connect(_ node: AVAudioPlayerNode, for format: AVAudioFormat) throws {
        let key = ObjectIdentifier(node)
        if let current = connectedFormats[key], current == format { return }
        let bus: AVAudioNodeBus = node === primaryPlayerNode ? 0 : 2
        audioEngine.disconnectNodeOutput(node)
        try audioEngine.connectNode(node, to: sourceMixer, fromBus: 0, toBus: bus, format: format)
        connectedFormats[key] = format
    }

    /// The worker could not decode the rest of the track: report it and move on.
    private func handleStreamFailure(_ message: String) {
        DiagnosticsLog.shared.record("audio", "Playback stopped decoding: \(message)")
        if let currentTrack { onTrackFailure?(currentTrack, "Could not decode or play this file: \(message)") }
        advanceCurrentTrack()
    }

    private func advanceCurrentTrack() {
        guard let nextIndex = firstAvailableIndex(startingAt: currentIndex + 1) else {
            if nextTrackProvider != nil {
                waitForNextTrack()
            } else {
                stopPlayback(notifyCompletion: true)
            }
            return
        }
        startTrack(at: nextIndex)
    }

    private func updateProgress() {
        guard currentTrack != nil, !isSpotifyPCMActive else { return }
        if let renderTime = playerNode.lastRenderTime,
           let playerTime = playerNode.playerTime(forNodeTime: renderTime) {
            let renderedFrame = max(0, playerTime.sampleTime)
            let absoluteFrame = min(totalFrames, startingFrame + renderedFrame)
            currentTime = sampleRate > 0 ? Double(absoluteFrame) / sampleRate : 0
        }
        let playerIsPlaying = playerNode.isPlaying
        if isPlaying != playerIsPlaying { isPlaying = playerIsPlaying }
        if duration > 0, duration - currentTime <= 20 {
            prefetchNextLocalFileIfNeeded()
            prefetchNextTrackIfNeeded()
        }
        if crossfadeDuration > 0,
           nextTrackProvider == nil,
           duration > 0,
           duration - currentTime <= crossfadeDuration,
           queue.indices.contains(currentIndex + 1),
           crossfadeTask == nil {
            startCrossfade(to: currentIndex + 1)
        }
    }

    private func startCrossfade(to index: Int) {
        guard queue.indices.contains(index), fileExists(queue[index]) else { return }
        // Only crossfade into a track already opened in the worker, so the
        // progress timer never waits on it.
        guard prefetchedSourceIndex == index, let nextSource = prefetchedSource,
              nextSource.url == queue[index].url else {
            prefetchNextLocalFileIfNeeded()
            return
        }

        let oldNode = playerNode
        let newNode = inactivePlayerNode
        let oldVolume = oldNode.volume
        let nextGain = queue[index].replayGainTrackDB ?? queue[index].replayGainAlbumDB
        let targetVolume = localVolume(replayGainDB: nextGain)
        let overlap = max(0.25, min(crossfadeDuration, duration - currentTime))

        scheduleGeneration += 1
        stopLocalNode(newNode)
        newNode.volume = 0
        activeLocalPlayerIndex = activeLocalPlayerIndex == 0 ? 1 : 0
        prefetchedSource = nil
        prefetchedSourceIndex = nil
        audioSource = nextSource
        sampleRate = nextSource.sampleRate
        totalFrames = nextSource.length
        currentIndex = index
        currentTrack = queue[index]
        currentReplayGainDB = nextGain
        currentTime = 0
        duration = sampleRate > 0 ? Double(totalFrames) / sampleRate : 0
        schedule(nextSource, from: 0, shouldPlay: false)
        startNode(playerNode)
        isPlaying = playerNode.isPlaying
        NotificationCenter.default.post(name: .uziqTrackPlayed, object: queue[index].id)

        crossfadeTask = Task { [weak self, weak oldNode, weak newNode] in
            let steps = max(5, Int(overlap * 20))
            for step in 1...steps {
                try? await Task.sleep(for: .milliseconds(50))
                guard let self, !Task.isCancelled, let oldNode, let newNode else { return }
                let progress = Float(step) / Float(steps)
                oldNode.volume = oldVolume * (1 - progress)
                newNode.volume = targetVolume * progress
                if step == steps {
                    self.stopLocalNode(oldNode)
                    newNode.volume = targetVolume
                    self.crossfadeTask = nil
                }
            }
        }
    }

    private func finishCrossfadeImmediately() {
        guard crossfadeTask != nil else { return }
        crossfadeTask?.cancel()
        crossfadeTask = nil
        stopLocalNode(inactivePlayerNode)
        playerNode.volume = localVolume(replayGainDB: currentReplayGainDB)
    }

    private func prefetchNextLocalFileIfNeeded() {
        let nextIndex = currentIndex + 1
        guard queue.indices.contains(nextIndex),
              prefetchedSourceIndex != nextIndex,
              prefetchingSourceIndex != nextIndex,
              fileExists(queue[nextIndex]) else { return }
        let track = queue[nextIndex]
        prefetchingSourceIndex = nextIndex
        let worker = audioWorker
        Task { [weak self] in
            let source = try? await DecodedAudioSource.open(track.url, estimatedDuration: track.duration, worker: worker)
            guard let self else { return }
            if self.prefetchingSourceIndex == nextIndex { self.prefetchingSourceIndex = nil }
            guard let source,
                  self.queue.indices.contains(nextIndex),
                  self.queue[nextIndex].url == track.url,
                  self.currentIndex + 1 == nextIndex else { return }
            self.prefetchedSource = source
            self.prefetchedSourceIndex = nextIndex
        }
    }

    private func waitForNextTrack() {
        scheduleGeneration += 1
        stopLocalNode(playerNode)
        isPlaying = false
        isWaitingForNextTrack = true
        prefetchNextTrackIfNeeded()
    }

    private func prefetchNextTrackIfNeeded() {
        guard currentIndex + 1 >= queue.count,
              prefetchTask == nil,
              let provider = nextTrackProvider else { return }

        prefetchTask = Task { [weak self] in
            let nextTrack = await provider()
            guard let self, !Task.isCancelled else { return }
            prefetchTask = nil
            guard let nextTrack else {
                nextTrackProvider = nil
                if isWaitingForNextTrack { stopPlayback(notifyCompletion: true) }
                return
            }
            queue.append(nextTrack)
            if isWaitingForNextTrack {
                isWaitingForNextTrack = false
                startTrack(at: currentIndex + 1)
            }
        }
    }

    private func configureEqualizerBands() {
        for (index, frequency) in Self.equalizerFrequencies.enumerated() {
            let band = equalizer.bands[index]
            band.filterType = .parametric
            band.frequency = frequency
            band.bandwidth = 1
            band.bypass = false
        }
    }

    private func applyEqualizerSettings() {
        equalizer.bypass = !equalizerEnabled
        equalizer.globalGain = Self.equalizerHeadroomDB(
            enabled: equalizerEnabled,
            gains: equalizerGains
        )
        for (index, gain) in equalizerGains.enumerated() where equalizer.bands.indices.contains(index) {
            equalizer.bands[index].gain = gain
        }
    }

    nonisolated static func equalizerHeadroomDB(enabled: Bool, gains: [Float]) -> Float {
        guard enabled else { return 0 }
        return -max(0, gains.max() ?? 0)
    }

    private func applyLocalVolume() {
        playerNode.volume = localVolume(replayGainDB: currentReplayGainDB)
    }

    private func localVolume(replayGainDB: Double?) -> Float {
        guard normalizationEnabled, let replayGainDB else { return volume }
        let adjustedDB = replayGainDB + Double(normalizationPreampDB)
        let linearGain = pow(10, adjustedDB / 20)
        // AVAudioPlayerNode's volume is deliberately kept at or below unity to
        // avoid clipping. ReplayGain attenuation still aligns normally mastered
        // albums; unusually quiet tracks are never boosted into distortion.
        return volume * Float(min(1, max(0, linearGain)))
    }

    private func persistEqualizer() {
        UserDefaults.standard.set(equalizerGains.map(Double.init), forKey: "equalizer-gains")
        UserDefaults.standard.set(equalizerPreset.rawValue, forKey: "equalizer-preset")
    }

    private func startAudioEngine() throws {
        guard !audioEngine.isRunning else { return }
        audioEngine.prepare()
        try audioEngine.start()
    }

    private func refreshAudioOutputSnapshot() {
        let snapshot = AudioOutputDevices.snapshot()
        outputDevices = snapshot.devices
        defaultOutputDeviceID = snapshot.defaultDeviceID
    }

    private func resolvedOutputDeviceID() -> AudioDeviceID? {
        AudioOutputSelection.resolveDeviceID(
            selectedUID: selectedOutputDeviceUID,
            devices: outputDevices,
            defaultDeviceID: defaultOutputDeviceID
        )
    }

    private func updateActiveOutputName() {
        guard let activeOutputDeviceID else {
            activeOutputDeviceName = "Unavailable"
            return
        }
        activeOutputDeviceName = outputDevices.first(where: {
            $0.deviceID == activeOutputDeviceID
        })?.name ?? "Audio Output"
    }

    private func setAudioEngineOutput(_ deviceID: AudioDeviceID) throws {
        try audioEngine.outputNode.withAudioUnit { (audioUnit: borrowing AudioUnit?) throws(any Error) in
            guard let audioUnit = copy audioUnit else { throw AudioOutputError.outputUnitUnavailable }
            try AudioOutputDevices.select(deviceID, for: audioUnit)
        }
    }

    private func switchAudioEngineOutput(to deviceID: AudioDeviceID, reason: String) throws {
        let previousDeviceID = activeOutputDeviceID
        let localPosition = currentTime
        let shouldResumeLocal = currentTrack != nil && (isPlaying || playerNode.isPlaying)
        let hasLocalTrack = currentTrack != nil && !isSpotifyPCMActive

        recoveryTask?.cancel()
        finishCrossfadeImmediately()
        ignoringConfigurationChangesUntil = .now.addingTimeInterval(1.5)
        scheduleGeneration += 1
        stopLocalNode(primaryPlayerNode)
        stopLocalNode(transitionPlayerNode)
        if isSpotifyPCMActive { resetSpotifyPCMQueue() }
        audioEngine.stop()

        do {
            try setAudioEngineOutput(deviceID)
            try startAudioEngine()
            if hasLocalTrack {
                recoverLocalPlayback(
                    at: localPosition,
                    shouldPlay: shouldResumeLocal,
                    reason: reason
                )
            }
            DiagnosticsLog.shared.record("audio", "Switched audio output for \(reason)")
        } catch {
            if let previousDeviceID { try? setAudioEngineOutput(previousDeviceID) }
            try? startAudioEngine()
            if hasLocalTrack {
                recoverLocalPlayback(
                    at: localPosition,
                    shouldPlay: shouldResumeLocal,
                    reason: "failed output switch"
                )
            }
            throw error
        }
    }

    private func audioOutputDevicesChanged() {
        refreshAudioOutputSnapshot()

        if selectedOutputDeviceUID != AudioOutputSelection.systemDefaultUID,
           resolvedOutputDeviceID() == nil {
            selectedOutputDeviceUID = AudioOutputSelection.systemDefaultUID
            UserDefaults.standard.set(selectedOutputDeviceUID, forKey: Self.audioOutputDefaultsKey)
            audioOutputMessage = "The selected device disconnected. Uziq switched to System Default."
        }

        guard let desiredDeviceID = resolvedOutputDeviceID() else {
            activeOutputDeviceID = nil
            activeOutputDeviceName = "Unavailable"
            audioOutputMessage = "No audio output device is currently available."
            return
        }
        guard desiredDeviceID != activeOutputDeviceID else {
            updateActiveOutputName()
            return
        }

        do {
            try switchAudioEngineOutput(to: desiredDeviceID, reason: "device configuration change")
            activeOutputDeviceID = desiredDeviceID
            updateActiveOutputName()
        } catch {
            audioOutputMessage = "Could not activate \(systemDefaultOutputName): \(error.localizedDescription)"
            DiagnosticsLog.shared.record("audio", audioOutputMessage ?? "Audio device recovery failed")
        }
    }

    private func systemWillSleep() {
        isSystemSleeping = true
        recoveryTask?.cancel()
        finishCrossfadeImmediately()
        guard let currentTrack, !isSpotifyPCMActive else { return }
        trackIDBeforeSleep = currentTrack.id
        positionBeforeSleep = currentTime
        resumeAfterWake = isPlaying || playerNode.isPlaying
        if isPlaying {
            playerNode.pause()
            isPlaying = false
        }
        DiagnosticsLog.shared.record(
            "audio",
            "Saved local playback state before sleep (playing: \(resumeAfterWake))"
        )
    }

    private func systemDidWake() {
        isSystemSleeping = false
        guard let currentTrack,
              !isSpotifyPCMActive,
              currentTrack.id == trackIDBeforeSleep else {
            clearSleepRecoveryState()
            return
        }
        let trackID = currentTrack.id
        let position = positionBeforeSleep
        let shouldPlay = resumeAfterWake
        clearSleepRecoveryState()
        scheduleRecovery(after: .milliseconds(750)) { [weak self] in
            guard let self, self.currentTrack?.id == trackID else { return }
            self.recoverLocalPlayback(at: position, shouldPlay: shouldPlay, reason: "wake")
        }
    }

    private func audioEngineConfigurationChanged() {
        finishCrossfadeImmediately()
        guard Date.now >= ignoringConfigurationChangesUntil,
              !isSystemSleeping,
              let currentTrack,
              !isSpotifyPCMActive else { return }
        let trackID = currentTrack.id
        let position = currentTime
        let shouldPlay = isPlaying || playerNode.isPlaying
        scheduleRecovery(after: .milliseconds(300)) { [weak self] in
            guard let self, self.currentTrack?.id == trackID, !self.isSystemSleeping else { return }
            if self.audioEngine.isRunning, !shouldPlay || self.playerNode.isPlaying {
                DiagnosticsLog.shared.record("audio", "Audio output configuration changed cleanly")
                return
            }
            self.recoverLocalPlayback(at: position, shouldPlay: shouldPlay, reason: "output change")
        }
    }

    private func scheduleRecovery(
        after delay: Duration,
        operation: @escaping @MainActor () -> Void
    ) {
        recoveryTask?.cancel()
        recoveryTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            operation()
            self?.recoveryTask = nil
        }
    }

    private func recoverLocalPlayback(at seconds: Double, shouldPlay: Bool, reason: String) {
        guard let audioSource, currentTrack != nil else { return }
        let safeSeconds = min(max(0, seconds.isFinite ? seconds : 0), duration)
        let frame = min(totalFrames, max(0, AVAudioFramePosition(safeSeconds * sampleRate)))
        do {
            if !audioEngine.isRunning { try startAudioEngine() }
            scheduleGeneration += 1
            stopLocalNode(playerNode)
            schedule(audioSource, from: frame, shouldPlay: shouldPlay)
            currentTime = safeSeconds
            DiagnosticsLog.shared.record(
                "audio",
                "Recovered local playback after \(reason) (resumed: \(shouldPlay))"
            )
        } catch {
            isPlaying = false
            DiagnosticsLog.shared.record(
                "audio",
                "Audio recovery after \(reason) failed: \(error.localizedDescription)"
            )
        }
    }

    private func clearSleepRecoveryState() {
        trackIDBeforeSleep = nil
        positionBeforeSleep = 0
        resumeAfterWake = false
    }

    private func firstAvailableIndex(startingAt index: Int) -> Int? {
        guard index < queue.count else { return nil }
        return (max(index, 0)..<queue.count).first(where: { fileExists(queue[$0]) })
    }

    private func previousAvailableIndex(before index: Int) -> Int? {
        guard index > 0 else { return nil }
        return stride(from: index - 1, through: 0, by: -1).first(where: { fileExists(queue[$0]) })
    }

    private func fileExists(_ track: Track) -> Bool {
        FileManager.default.fileExists(atPath: track.url.path)
    }

    private func stopPlayback(notifyCompletion: Bool = false) {
        resetStreamingQueue()
        finishCrossfadeImmediately()
        scheduleGeneration += 1
        stopLocalNode(primaryPlayerNode)
        stopLocalNode(transitionPlayerNode)
        prefetchedSource = nil
        prefetchedSourceIndex = nil
        audioSource = nil
        currentTrack = nil
        currentTime = 0
        duration = 0
        isPlaying = false
        if notifyCompletion {
            NotificationCenter.default.post(name: .uziqPlaybackItemFinished, object: nil)
        }
    }

    private func resetStreamingQueue() {
        prefetchTask?.cancel()
        prefetchTask = nil
        nextTrackProvider = nil
        isWaitingForNextTrack = false
    }
}
