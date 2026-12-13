import AudioCodecAPI
import AudioToolbox
import Foundation

/// Fallback for formats Uziq has no memory-safe decoder for (ALAC, HE-AAC,
/// unusual WAV/AIFF variants): Apple's AudioToolbox, still inside the
/// sandboxed worker. Reads through callbacks on the passed file handle, so it
/// never needs a path.
final class AppleAudioDecoder: AudioDecoder {
    let info: AudioStreamInfo
    private let source: CallbackBox
    private var audioFile: AudioFileID?
    private var extAudioFile: ExtAudioFileRef?
    private let channels: Int

    private final class CallbackBox {
        let source: FileByteSource
        init(_ source: FileByteSource) { self.source = source }
    }

    init(source: FileByteSource, fileExtension: String) throws {
        let box = CallbackBox(source)
        self.source = box
        var fileID: AudioFileID?
        let status = AudioFileOpenWithCallbacks(
            Unmanaged.passUnretained(box).toOpaque(),
            { clientData, position, requestCount, buffer, actualCount in
                let box = Unmanaged<CallbackBox>.fromOpaque(clientData).takeUnretainedValue()
                guard position >= 0, let bytes = try? box.source.read(at: Int(position), count: Int(requestCount)) else {
                    actualCount.pointee = 0
                    return OSStatus(kAudioFileUnspecifiedError)
                }
                bytes.withUnsafeBytes { raw in
                    if let base = raw.baseAddress { buffer.copyMemory(from: base, byteCount: bytes.count) }
                }
                actualCount.pointee = UInt32(bytes.count)
                return noErr
            },
            nil,
            { clientData in
                Int64(Unmanaged<CallbackBox>.fromOpaque(clientData).takeUnretainedValue().source.length)
            },
            nil,
            Self.typeHint(for: fileExtension),
            &fileID
        )
        guard status == noErr, let fileID else { throw AudioCodecError.unsupported("AudioToolbox could not open the file (\(status))") }
        audioFile = fileID

        var ext: ExtAudioFileRef?
        guard ExtAudioFileWrapAudioFileID(fileID, false, &ext) == noErr, let ext else {
            AudioFileClose(fileID)
            throw AudioCodecError.unsupported("AudioToolbox could not decode the file")
        }
        extAudioFile = ext

        var fileFormat = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard ExtAudioFileGetProperty(ext, kExtAudioFileProperty_FileDataFormat, &size, &fileFormat) == noErr,
              fileFormat.mSampleRate > 0,
              (1...AudioCodecLimits.maximumChannels).contains(Int(fileFormat.mChannelsPerFrame)) else {
            ExtAudioFileDispose(ext)
            AudioFileClose(fileID)
            throw AudioCodecError.unsupported("unsupported audio format")
        }
        channels = Int(fileFormat.mChannelsPerFrame)

        var clientFormat = AudioStreamBasicDescription(
            mSampleRate: fileFormat.mSampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 32,
            mReserved: 0
        )
        guard ExtAudioFileSetProperty(
            ext, kExtAudioFileProperty_ClientDataFormat,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &clientFormat
        ) == noErr else {
            ExtAudioFileDispose(ext)
            AudioFileClose(fileID)
            throw AudioCodecError.unsupported("cannot convert to PCM")
        }

        var frames: Int64 = 0
        size = UInt32(MemoryLayout<Int64>.size)
        ExtAudioFileGetProperty(ext, kExtAudioFileProperty_FileLengthFrames, &size, &frames)
        let seconds = fileFormat.mSampleRate > 0 ? Double(frames) / fileFormat.mSampleRate : 0
        info = AudioStreamInfo(
            codec: Self.codecName(fileFormat.mFormatID),
            sampleRate: Int(fileFormat.mSampleRate.rounded()),
            channels: channels,
            bitsPerSample: Self.bitDepth(of: fileID, format: fileFormat),
            totalFrames: frames > 0 ? frames : nil,
            bitrate: seconds > 0 ? Int(Double(source.length) * 8 / seconds) : nil
        )
    }

    deinit {
        if let extAudioFile { ExtAudioFileDispose(extAudioFile) }
        if let audioFile { AudioFileClose(audioFile) }
    }

    func read(maxFrames: Int) throws(AudioCodecError) -> [[Float]] {
        guard let extAudioFile, maxFrames > 0 else { return [] }
        let capacity = min(maxFrames, 1 << 20)
        let buffers = (0..<channels).map { _ in UnsafeMutablePointer<Float>.allocate(capacity: capacity) }
        defer { buffers.forEach { $0.deallocate() } }
        let bufferList = AudioBufferList.allocate(maximumBuffers: channels)
        defer { free(bufferList.unsafeMutablePointer) }
        for (index, pointer) in buffers.enumerated() {
            bufferList[index] = AudioBuffer(
                mNumberChannels: 1,
                mDataByteSize: UInt32(capacity * 4),
                mData: UnsafeMutableRawPointer(pointer)
            )
        }
        var frameCount = UInt32(capacity)
        let status = ExtAudioFileRead(extAudioFile, &frameCount, bufferList.unsafeMutablePointer)
        guard status == noErr else { throw .malformed("AudioToolbox read failed (\(status))") }
        let frames = min(Int(frameCount), capacity)
        guard frames > 0 else { return [] }
        return buffers.map { Array(UnsafeBufferPointer(start: $0, count: frames)) }
    }

    func seek(toFrame frame: Int64) throws(AudioCodecError) {
        guard let extAudioFile else { return }
        let status = ExtAudioFileSeek(extAudioFile, max(0, frame))
        guard status == noErr else { throw .malformed("AudioToolbox seek failed (\(status))") }
    }

    /// Lossless compressed formats report 0 bits per channel; their source
    /// bit depth is a separate property, negative for float sources.
    private static func bitDepth(of fileID: AudioFileID, format: AudioStreamBasicDescription) -> Int? {
        if format.mBitsPerChannel > 0 { return Int(format.mBitsPerChannel) }
        var depth: Int32 = 0
        var size = UInt32(MemoryLayout<Int32>.size)
        guard AudioFileGetProperty(fileID, kAudioFilePropertySourceBitDepth, &size, &depth) == noErr,
              (1...64).contains(abs(depth)) else { return nil }
        return Int(abs(depth))
    }

    private static func typeHint(for fileExtension: String) -> AudioFileTypeID {
        switch fileExtension.lowercased() {
        case "flac": kAudioFileFLACType
        case "mp3": kAudioFileMP3Type
        case "wav", "wave": kAudioFileWAVEType
        case "aif", "aiff": kAudioFileAIFFType
        case "aifc": kAudioFileAIFCType
        case "m4a", "m4b", "alac", "mp4": kAudioFileM4AType
        case "aac": kAudioFileAAC_ADTSType
        case "caf": kAudioFileCAFType
        default: 0
        }
    }

    private static func codecName(_ formatID: AudioFormatID) -> String {
        switch formatID {
        case kAudioFormatFLAC: "FLAC"
        case kAudioFormatMPEGLayer3: "MP3"
        case kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2: "AAC"
        case kAudioFormatAppleLossless: "ALAC"
        case kAudioFormatLinearPCM: "PCM"
        case kAudioFormatOpus: "Opus"
        default: "Audio"
        }
    }
}
