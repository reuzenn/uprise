import AVFoundation
import CoreAudio
import Foundation
import os

/// Microphone input activation mode. Uprise never produces audio output (no TTS, no AEC needed).
public enum VoiceInputMode: String, Codable, Sendable, CaseIterable {
    /// Hold Right Option key to stream microphone audio.
    case pushToTalk = "Bas-Konuş (Sağ Option)"
    /// Press toggle button/hotkey to start or stop continuous mic streaming.
    case toggle = "Aç / Kapa"
    /// Automatic voice activity detection (automatically suppressed if macOS audio output is playing media).
    case autoVAD = "Otomatik Dinleme (VAD)"
}

/// CoreAudio HAL inspector that checks whether any macOS audio output device
/// (speakers, headphones, AirPods, Bluetooth, external DAC) is actively playing audio (e.g. YouTube Music).
public struct SystemAudioPlaybackDetector: Sendable {
    public init() {}

    /// Returns `true` if any macOS audio output device is actively running playback.
    public func isAnyOutputDevicePlayingAudio() -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize
        ) == noErr, dataSize > 0 else {
            return isDefaultOutputDeviceRunning()
        }

        let deviceCount = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: deviceCount)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize,
            &deviceIDs
        ) == noErr else {
            return isDefaultOutputDeviceRunning()
        }

        for deviceID in deviceIDs {
            if hasOutputStreams(deviceID: deviceID) && isDeviceRunningSomewhere(deviceID: deviceID) {
                return true
            }
        }
        return false
    }

    private func isDefaultOutputDeviceRunning() -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID: AudioDeviceID = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        ) == noErr, deviceID != kAudioObjectUnknown else {
            return false
        }
        return isDeviceRunningSomewhere(deviceID: deviceID)
    }

    private func hasOutputStreams(deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize) == noErr,
              dataSize >= MemoryLayout<AudioBufferList>.size else {
            return false
        }

        let rawPtr = UnsafeMutableRawPointer.allocate(
            byteCount: Int(dataSize),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawPtr.deallocate() }

        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, rawPtr) == noErr else {
            return false
        }
        let bufferList = rawPtr.bindMemory(to: AudioBufferList.self, capacity: 1)
        return bufferList.pointee.mNumberBuffers > 0
    }

    private func isDeviceRunningSomewhere(deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var isRunning: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &isRunning) == noErr else {
            return false
        }
        return isRunning != 0
    }
}

public enum MicStreamError: Error, LocalizedError, Sendable {
    case invalidAudioFormat
    case converterCreationFailed
    case microphonePermissionDenied

    public var errorDescription: String? {
        switch self {
        case .invalidAudioFormat:
            return "16 kHz mono PCM ses formatı oluşturulamadı."
        case .converterCreationFailed:
            return "AVAudioConverter başlatılamadı."
        case .microphonePermissionDenied:
            return "Mikrofon izni verilmedi."
        }
    }
}

/// One-way 16 kHz, 16-bit mono PCM microphone streamer via `AVAudioEngine`.
/// Supports Push-To-Talk (default: Right Option), Toggle, and Auto-VAD with CoreAudio media playback suppression.
public final class MicStreamer: @unchecked Sendable {
    public struct Callbacks: Sendable {
        public var onPCMChunk: (@Sendable (Data) -> Void)?
        public var onAudioLevel: (@Sendable (Float, Bool) -> Void)?
        public var onVADSuppressionChanged: (@Sendable (Bool) -> Void)?

        public init(
            onPCMChunk: (@Sendable (Data) -> Void)? = nil,
            onAudioLevel: (@Sendable (Float, Bool) -> Void)? = nil,
            onVADSuppressionChanged: (@Sendable (Bool) -> Void)? = nil
        ) {
            self.onPCMChunk = onPCMChunk
            self.onAudioLevel = onAudioLevel
            self.onVADSuppressionChanged = onVADSuppressionChanged
        }
    }

    private struct SharedState: Sendable {
        var mode: VoiceInputMode = .pushToTalk
        var isPushToTalkActive: Bool = false
        var isToggleActive: Bool = false
        var isMediaPlaying: Bool = false
        var isRunning: Bool = false
        var vadThreshold: Float = 0.022
        var vadHoldUntil: TimeInterval = 0
        var lastLevelEmitAt: TimeInterval = 0
        var callbacks = Callbacks()
    }

    private let lock = OSAllocatedUnfairLock(initialState: SharedState())
    private let playbackDetector: SystemAudioPlaybackDetector
    private let controlQueue = DispatchQueue(label: "com.uprise.micstreamer.control", qos: .userInitiated)
    private let callbackQueue = DispatchQueue(label: "com.uprise.micstreamer.emit", qos: .userInteractive)
    private var audioEngine: AVAudioEngine?
    private var mediaPollTimer: DispatchSourceTimer?

    public static let targetSampleRate: Double = 16_000.0

    public init(
        mode: VoiceInputMode = .pushToTalk,
        playbackDetector: SystemAudioPlaybackDetector = SystemAudioPlaybackDetector(),
        callbacks: Callbacks = Callbacks()
    ) {
        self.playbackDetector = playbackDetector
        lock.withLock { state in
            state.mode = mode
            state.callbacks = callbacks
        }
    }

    deinit {
        stop()
    }

    public func updateCallbacks(_ callbacks: Callbacks) {
        lock.withLock { $0.callbacks = callbacks }
    }

    public var mode: VoiceInputMode {
        lock.withLock { $0.mode }
    }

    public func setMode(_ mode: VoiceInputMode) {
        lock.withLock { state in
            state.mode = mode
            if mode != .toggle {
                state.isToggleActive = false
            }
        }
    }

    /// Triggered by KillSwitchTap when Right Option is pressed/released.
    public func setPushToTalkActive(_ active: Bool) {
        lock.withLock { $0.isPushToTalkActive = active }
    }

    /// Toggles microphone transmission when in `.toggle` mode.
    @discardableResult
    public func toggleListening() -> Bool {
        lock.withLock { state in
            state.isToggleActive.toggle()
            return state.isToggleActive
        }
    }

    public func setToggleActive(_ active: Bool) {
        lock.withLock { $0.isToggleActive = active }
    }

    public var isRunning: Bool {
        lock.withLock { $0.isRunning }
    }

    public var isVADSuppressedByMedia: Bool {
        lock.withLock { $0.mode == .autoVAD && $0.isMediaPlaying }
    }

    /// Starts AVAudioEngine tap and converts hardware mic audio into 16 kHz, 16-bit mono PCM.
    public func start() throws {
        try controlQueue.sync {
            if lock.withLock({ $0.isRunning }) { return }

            let engine = AVAudioEngine()
            let inputNode = engine.inputNode
            let inputFormat = inputNode.outputFormat(forBus: 0)
            guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
                throw MicStreamError.invalidAudioFormat
            }

            guard let targetFormat = AVAudioFormat(
                commonFormat: .pcmFormatInt16,
                sampleRate: Self.targetSampleRate,
                channels: 1,
                interleaved: true
            ) else {
                throw MicStreamError.invalidAudioFormat
            }

            guard let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
                throw MicStreamError.converterCreationFailed
            }

            let bufferSize: AVAudioFrameCount = 1024
            inputNode.installTap(onBus: 0, bufferSize: bufferSize, format: inputFormat) { [weak self] buffer, _ in
                self?.processInputBuffer(buffer, converter: converter, targetFormat: targetFormat)
            }

            engine.prepare()
            try engine.start()
            self.audioEngine = engine
            lock.withLock { $0.isRunning = true }

            // Poll CoreAudio HAL on background controlQueue (NEVER on realtime AVAudioEngine tap thread!).
            let timer = DispatchSource.makeTimerSource(queue: controlQueue)
            timer.schedule(deadline: .now() + 0.6, repeating: 0.6)
            timer.setEventHandler { [weak self] in
                self?.pollSystemMediaPlaybackOffAudioThread()
            }
            timer.resume()
            self.mediaPollTimer = timer
        }
    }

    public func stop() {
        controlQueue.sync {
            mediaPollTimer?.cancel()
            mediaPollTimer = nil
            if let engine = self.audioEngine {
                engine.inputNode.removeTap(onBus: 0)
                engine.stop()
                self.audioEngine = nil
            }
            lock.withLock { state in
                state.isRunning = false
                state.isPushToTalkActive = false
                state.isToggleActive = false
            }
        }
    }

    // MARK: - Background CoreAudio Playback Monitor (Off Audio Thread)

    private func pollSystemMediaPlaybackOffAudioThread() {
        let shouldCheck = lock.withLock { $0.isRunning && $0.mode == .autoVAD }
        guard shouldCheck else { return }
        let playing = playbackDetector.isAnyOutputDevicePlayingAudio()
        let change = lock.withLock { state -> (Bool?, (@Sendable (Bool) -> Void)?) in
            guard playing != state.isMediaPlaying else { return (nil, nil) }
            state.isMediaPlaying = playing
            return (playing, state.callbacks.onVADSuppressionChanged)
        }
        if let suppressed = change.0, let onSupp = change.1 {
            callbackQueue.async { onSupp(suppressed) }
        }
    }

    // MARK: - Audio Tap Processing

    private func processInputBuffer(
        _ inputBuffer: AVAudioPCMBuffer,
        converter: AVAudioConverter,
        targetFormat: AVAudioFormat
    ) {
        let rmsLevel = computeNormalizedRMS(buffer: inputBuffer)
        let now = ProcessInfo.processInfo.systemUptime

        let decision = lock.withLock { state -> (
            shouldTransmit: Bool,
            shouldEmitLevel: Bool,
            callbacks: Callbacks
        ) in
            let shouldSend: Bool
            switch state.mode {
            case .pushToTalk:
                shouldSend = state.isPushToTalkActive
            case .toggle:
                shouldSend = state.isToggleActive
            case .autoVAD:
                // When macOS is actively playing audio (e.g. YouTube Music), suppress VAD
                // and accept ONLY Push-To-Talk so song lyrics are never mistaken for commands.
                if state.isMediaPlaying {
                    shouldSend = state.isPushToTalkActive
                } else if state.isPushToTalkActive {
                    shouldSend = true
                } else {
                    if rmsLevel >= state.vadThreshold {
                        state.vadHoldUntil = now + 0.65
                    }
                    shouldSend = now <= state.vadHoldUntil
                }
            }

            let emitLevel = (now - state.lastLevelEmitAt) >= 0.08
            if emitLevel {
                state.lastLevelEmitAt = now
            }
            return (shouldSend, emitLevel, state.callbacks)
        }

        if decision.shouldEmitLevel, let onLevel = decision.callbacks.onAudioLevel {
            let level = rmsLevel
            let transmitting = decision.shouldTransmit
            callbackQueue.async { onLevel(level, transmitting) }
        }

        guard decision.shouldTransmit else { return }

        guard let pcmData = convertTo16kHzInt16PCM(
            inputBuffer: inputBuffer,
            converter: converter,
            targetFormat: targetFormat
        ), !pcmData.isEmpty else {
            return
        }

        if let onChunk = decision.callbacks.onPCMChunk {
            callbackQueue.async { onChunk(pcmData) }
        }
    }

    private func computeNormalizedRMS(buffer: AVAudioPCMBuffer) -> Float {
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return 0 }

        var sumSquares: Float = 0
        if let channelData = buffer.floatChannelData?[0] {
            for i in 0..<frameCount {
                let sample = channelData[i]
                sumSquares += sample * sample
            }
        } else if let int16Data = buffer.int16ChannelData?[0] {
            let norm: Float = 1.0 / 32768.0
            for i in 0..<frameCount {
                let sample = Float(int16Data[i]) * norm
                sumSquares += sample * sample
            }
        } else {
            return 0
        }
        let rms = sqrt(sumSquares / Float(frameCount))
        return min(1.0, rms * 6.0)
    }

    private func convertTo16kHzInt16PCM(
        inputBuffer: AVAudioPCMBuffer,
        converter: AVAudioConverter,
        targetFormat: AVAudioFormat
    ) -> Data? {
        let ratio = targetFormat.sampleRate / max(1.0, inputBuffer.format.sampleRate)
        let outputCapacity = AVAudioFrameCount(max(64, Int(ceil(Double(inputBuffer.frameLength) * ratio)) + 16))
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outputCapacity) else {
            return nil
        }

        var error: NSError?
        var consumed = false
        let status = converter.convert(to: outputBuffer, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return inputBuffer
        }

        guard error == nil, (status == .haveData || status == .inputRanDry || status == .endOfStream) else {
            return nil
        }

        let frameLen = Int(outputBuffer.frameLength)
        guard frameLen > 0, let int16Ptr = outputBuffer.int16ChannelData?[0] else {
            return nil
        }
        return Data(bytes: int16Ptr, count: frameLen * MemoryLayout<Int16>.size)
    }
}
