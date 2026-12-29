import AVFoundation
import Foundation
import os
import Speech

/// Language options for on-device Apple Speech Recognition (zero API key required).
public enum SpeechLocaleOption: String, Codable, Sendable, CaseIterable {
    case turkish = "tr-TR"
    case englishUS = "en-US"

    public var displayName: String {
        switch self {
        case .turkish: return "Türkçe (tr-TR)"
        case .englishUS: return "English (en-US)"
        }
    }
}

public enum VoiceRecognizerError: Error, LocalizedError, Sendable {
    case recognizerUnavailable(String)
    case speechPermissionDenied
    case audioEngineFailed(String)

    public var errorDescription: String? {
        switch self {
        case .recognizerUnavailable(let locale):
            return "Konuşma tanıyıcı kullanılamıyor (\(locale))."
        case .speechPermissionDenied:
            return "macOS Konuşma Tanıma izni verilmedi."
        case .audioEngineFailed(let detail):
            return "Mikrofon motoru başlatılamadı: \(detail)"
        }
    }
}

/// Native macOS on-device voice listener (`AVAudioEngine` + Apple `SFSpeechRecognizer`).
/// - Requires ZERO API keys and produces ZERO audio output (no TTS).
/// - Supports Push-To-Talk (default: Right Option), Toggle, and Auto-VAD.
/// - Uses CoreAudio (`SystemAudioPlaybackDetector`) to suppress Auto-VAD while music/media plays.
/// - Emits live partial transcripts to HUD and commits the final transcript automatically to Antigravity.
public final class VoiceCommandRecognizer: @unchecked Sendable {
    public struct Callbacks: Sendable {
        public var onPartialTranscript: (@Sendable (String) -> Void)?
        public var onFinalTranscript: (@Sendable (String) -> Void)?
        public var onListeningEnded: (@Sendable () -> Void)?
        public var onAudioLevel: (@Sendable (Float, Bool) -> Void)?
        public var onVADSuppressionChanged: (@Sendable (Bool) -> Void)?
        public var onError: (@Sendable (String) -> Void)?

        public init(
            onPartialTranscript: (@Sendable (String) -> Void)? = nil,
            onFinalTranscript: (@Sendable (String) -> Void)? = nil,
            onListeningEnded: (@Sendable () -> Void)? = nil,
            onAudioLevel: (@Sendable (Float, Bool) -> Void)? = nil,
            onVADSuppressionChanged: (@Sendable (Bool) -> Void)? = nil,
            onError: (@Sendable (String) -> Void)? = nil
        ) {
            self.onPartialTranscript = onPartialTranscript
            self.onFinalTranscript = onFinalTranscript
            self.onListeningEnded = onListeningEnded
            self.onAudioLevel = onAudioLevel
            self.onVADSuppressionChanged = onVADSuppressionChanged
            self.onError = onError
        }
    }

    private struct SharedState: Sendable {
        var mode: VoiceInputMode = .pushToTalk
        var locale: SpeechLocaleOption = .turkish
        var isRunning: Bool = false
        var isCapturingSpeech: Bool = false
        var isIntentionallyStopping: Bool = false
        var isPushToTalkPressed: Bool = false
        var isToggleListening: Bool = false
        var isMediaPlaying: Bool = false
        var lastMediaCheck: TimeInterval = 0
        var lastLevelEmitAt: TimeInterval = 0
        var lastVoiceActivityAt: TimeInterval = 0
        var utteranceStartedAt: TimeInterval = 0
        var latestTranscript: String = ""
        var activeUtteranceID: UInt64 = 0
        var vadThreshold: Float = 0.018
        var inputFormatDescription: String = "Hazır değil"
        var callbacks = Callbacks()
    }

    private struct SendableBox<T>: @unchecked Sendable {
        let value: T
    }

    private let lock = OSAllocatedUnfairLock(initialState: SharedState())
    private let activeRequestLock = OSAllocatedUnfairLock<SendableBox<SFSpeechAudioBufferRecognitionRequest>?>(initialState: nil)
    private let playbackDetector: SystemAudioPlaybackDetector
    private let controlQueue = DispatchQueue(label: "com.uprise.speech.control", qos: .userInitiated)
    private let emitQueue = DispatchQueue(label: "com.uprise.speech.emit", qos: .userInteractive)

    private var audioEngine: AVAudioEngine?
    private var speechRecognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var silenceCheckTimer: DispatchSourceTimer?

    public init(
        mode: VoiceInputMode = .pushToTalk,
        locale: SpeechLocaleOption = .turkish,
        playbackDetector: SystemAudioPlaybackDetector = SystemAudioPlaybackDetector(),
        callbacks: Callbacks = Callbacks()
    ) {
        self.playbackDetector = playbackDetector
        lock.withLock { state in
            state.mode = mode
            state.locale = locale
            state.callbacks = callbacks
        }
    }

    deinit {
        stop()
    }

    public func updateCallbacks(_ callbacks: Callbacks) {
        lock.withLock { $0.callbacks = callbacks }
    }

    public func setMode(_ mode: VoiceInputMode) {
        lock.withLock { state in
            state.mode = mode
            if mode != .toggle {
                state.isToggleListening = false
            }
        }
        if mode != .autoVAD && !lock.withLock({ $0.isPushToTalkPressed || $0.isToggleListening }) {
            controlQueue.async { [weak self] in
                self?.finishCurrentUtterance(commitTranscript: true)
            }
        }
    }

    public func setLocale(_ locale: SpeechLocaleOption) {
        let wasRunning = lock.withLock { state -> Bool in
            state.locale = locale
            return state.isRunning
        }
        if wasRunning {
            controlQueue.async { [weak self] in
                guard let self else { return }
                self.finishCurrentUtterance(commitTranscript: false)
                self.speechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: locale.rawValue))
            }
        }
    }

    public var isRunning: Bool {
        lock.withLock { $0.isRunning }
    }

    public var inputFormatDescription: String {
        lock.withLock { $0.inputFormatDescription }
    }

    /// Triggered by KillSwitchTap when Right Option is held or released.
    public func setPushToTalkActive(_ pressed: Bool) {
        let wasPressed = lock.withLock { state -> Bool in
            let prev = state.isPushToTalkPressed
            state.isPushToTalkPressed = pressed
            return prev
        }
        guard pressed != wasPressed else { return }

        controlQueue.async { [weak self] in
            guard let self else { return }
            if pressed {
                self.beginUtteranceRecognitionIfNeeded()
            } else {
                // Give SFSpeechRecognizer a brief 280 ms tail to flush final word before committing.
                self.controlQueue.asyncAfter(deadline: .now() + 0.28) { [weak self] in
                    guard let self else { return }
                    let stillPressed = self.lock.withLock { $0.isPushToTalkPressed }
                    if !stillPressed {
                        self.finishCurrentUtterance(commitTranscript: true)
                    }
                }
            }
        }
    }

    /// Toggles voice listening when in `.toggle` mode (or manually starts/commits one utterance).
    @discardableResult
    public func toggleListening() -> Bool {
        let activeNow = lock.withLock { state -> Bool in
            state.isToggleListening.toggle()
            if state.isToggleListening {
                let now = ProcessInfo.processInfo.systemUptime
                state.utteranceStartedAt = now
                state.lastVoiceActivityAt = now
            }
            return state.isToggleListening
        }
        controlQueue.async { [weak self] in
            guard let self else { return }
            if activeNow {
                self.beginUtteranceRecognitionIfNeeded()
            } else {
                self.finishCurrentUtterance(commitTranscript: true)
            }
        }
        return activeNow
    }

    /// Explicitly stops current voice capture and immediately commits any captured speech.
    public func commitAndStopListening() {
        lock.withLock { state in
            state.isToggleListening = false
            state.isPushToTalkPressed = false
        }
        controlQueue.async { [weak self] in
            self?.finishCurrentUtterance(commitTranscript: true)
        }
    }

    /// Explicitly cancels current voice capture without sending any command and returns immediately.
    public func cancelListening() {
        lock.withLock { state in
            state.isToggleListening = false
            state.isPushToTalkPressed = false
        }
        controlQueue.async { [weak self] in
            self?.finishCurrentUtterance(commitTranscript: false)
        }
    }

    /// Starts the microphone engine and silence monitor so PTT, Toggle, and Auto-VAD are ready.
    public func start() throws {
        try controlQueue.sync {
            if lock.withLock({ $0.isRunning }) { return }

            let localeID = lock.withLock { $0.locale.rawValue }
            guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeID)) else {
                throw VoiceRecognizerError.recognizerUnavailable(localeID)
            }
            self.speechRecognizer = recognizer

            let engine = AVAudioEngine()
            let inputNode = engine.inputNode
            let hwFormat = inputNode.outputFormat(forBus: 0)
            let tapFormat: AVAudioFormat? = (hwFormat.sampleRate > 0 && hwFormat.channelCount > 0) ? hwFormat : nil

            inputNode.installTap(onBus: 0, bufferSize: 1024, format: tapFormat) { [weak self] buffer, _ in
                self?.handleAudioBuffer(buffer)
            }

            engine.prepare()
            do {
                try engine.start()
            } catch {
                inputNode.removeTap(onBus: 0)
                throw VoiceRecognizerError.audioEngineFailed(error.localizedDescription)
            }

            let actualFormat = inputNode.outputFormat(forBus: 0)
            let fmtDesc = "\(Int(actualFormat.sampleRate)) Hz • \(actualFormat.channelCount) kanal"
            self.audioEngine = engine
            lock.withLock { state in
                state.isRunning = true
                state.inputFormatDescription = fmtDesc
            }

            let timer = DispatchSource.makeTimerSource(queue: controlQueue)
            timer.schedule(deadline: .now() + 0.30, repeating: 0.30)
            timer.setEventHandler { [weak self] in
                self?.checkVADSilenceTimeout()
                self?.pollSystemMediaPlaybackOffAudioThread()
            }
            timer.resume()
            self.silenceCheckTimer = timer
        }
    }

    public func stop() {
        controlQueue.sync {
            silenceCheckTimer?.cancel()
            silenceCheckTimer = nil
            finishCurrentUtterance(commitTranscript: false)
            if let engine = audioEngine {
                engine.inputNode.removeTap(onBus: 0)
                engine.stop()
                audioEngine = nil
            }
            lock.withLock { state in
                state.isRunning = false
                state.isCapturingSpeech = false
                state.isPushToTalkPressed = false
                state.isToggleListening = false
                state.latestTranscript = ""
            }
        }
    }

    // MARK: - Background CoreAudio Media Check (Off Realtime Audio Thread)

    private func pollSystemMediaPlaybackOffAudioThread() {
        let now = ProcessInfo.processInfo.systemUptime
        let shouldCheck = lock.withLock { state -> Bool in
            state.isRunning && state.mode == .autoVAD && (now - state.lastMediaCheck) >= 0.60
        }
        guard shouldCheck else { return }
        let playing = playbackDetector.isAnyOutputDevicePlayingAudio()
        let change = lock.withLock { state -> (Bool?, (@Sendable (Bool) -> Void)?) in
            state.lastMediaCheck = now
            guard playing != state.isMediaPlaying else { return (nil, nil) }
            state.isMediaPlaying = playing
            return (playing, state.callbacks.onVADSuppressionChanged)
        }
        if let suppressed = change.0, let cb = change.1 {
            emitQueue.async { cb(suppressed) }
        }
    }

    // MARK: - Private Audio & Recognition Pipeline

    private func handleAudioBuffer(_ buffer: AVAudioPCMBuffer) {
        let rms = computeNormalizedRMS(buffer: buffer)
        let now = ProcessInfo.processInfo.systemUptime

        let decision = lock.withLock { state -> (
            shouldFeedSpeech: Bool,
            shouldStartVADUtterance: Bool,
            shouldEmitLevel: Bool,
            callbacks: Callbacks
        ) in
            let activeByPTT = state.isPushToTalkPressed
            let activeByToggle = state.isToggleListening
            let vadAllowed = (state.mode == .autoVAD && !state.isMediaPlaying)

            var startVAD = false
            if rms >= state.vadThreshold {
                if vadAllowed || activeByPTT || activeByToggle {
                    state.lastVoiceActivityAt = now
                }
                if vadAllowed && !state.isCapturingSpeech {
                    startVAD = true
                }
            } else if activeByPTT {
                state.lastVoiceActivityAt = now
            }

            let feed = activeByPTT || activeByToggle || (vadAllowed && (state.isCapturingSpeech || startVAD))
            let emitLevel = (now - state.lastLevelEmitAt) >= 0.08
            if emitLevel {
                state.lastLevelEmitAt = now
            }
            return (feed, startVAD, emitLevel, state.callbacks)
        }

        if decision.shouldEmitLevel, let onLevel = decision.callbacks.onAudioLevel {
            let level = rms
            let active = decision.shouldFeedSpeech
            emitQueue.async { onLevel(level, active) }
        }

        if decision.shouldStartVADUtterance {
            controlQueue.async { [weak self] in
                self?.beginUtteranceRecognitionIfNeeded()
            }
        }

        if decision.shouldFeedSpeech {
            if let box = activeRequestLock.withLock({ $0 }) {
                box.value.append(buffer)
            }
        }
    }

    private func beginUtteranceRecognitionIfNeeded() {
        let alreadyCapturing = lock.withLock { $0.isCapturingSpeech }
        if alreadyCapturing && recognitionRequest != nil { return }

        guard SFSpeechRecognizer.authorizationStatus() == .authorized else {
            let (errCB, endCB) = lock.withLock { state -> ((@Sendable (String) -> Void)?, (@Sendable () -> Void)?) in
                state.isToggleListening = false
                state.isCapturingSpeech = false
                return (state.callbacks.onError, state.callbacks.onListeningEnded)
            }
            if let errCB {
                emitQueue.async {
                    errCB("Konuşma Tanıma izni gerekli (Ayarlar → İzin Sihirbazı).")
                }
            }
            if let endCB {
                emitQueue.async { endCB() }
            }
            return
        }

        let localeID = lock.withLock { $0.locale.rawValue }
        let recognizer = speechRecognizer ?? SFSpeechRecognizer(locale: Locale(identifier: localeID))
        guard let recognizer else {
            let (errCB, endCB) = lock.withLock { state -> ((@Sendable (String) -> Void)?, (@Sendable () -> Void)?) in
                state.isToggleListening = false
                state.isCapturingSpeech = false
                return (state.callbacks.onError, state.callbacks.onListeningEnded)
            }
            if let errCB {
                emitQueue.async { errCB("Konuşma tanıyıcı oluşturulamadı (\(localeID)).") }
            }
            if let endCB {
                emitQueue.async { endCB() }
            }
            return
        }
        guard recognizer.isAvailable else {
            let (errCB, endCB) = lock.withLock { state -> ((@Sendable (String) -> Void)?, (@Sendable () -> Void)?) in
                state.isToggleListening = false
                state.isCapturingSpeech = false
                return (state.callbacks.onError, state.callbacks.onListeningEnded)
            }
            if let errCB {
                emitQueue.async { errCB("macOS Konuşma Tanıma şu an kullanılamıyor — Sistem Ayarları → Klavye → Dikte'yi kontrol edin.") }
            }
            if let endCB {
                emitQueue.async { endCB() }
            }
            return
        }
        self.speechRecognizer = recognizer

        lock.withLock { $0.isIntentionallyStopping = true }
        recognitionTask?.cancel()
        recognitionTask = nil

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        request.addsPunctuation = true
        // Do NOT force requiresOnDeviceRecognition = true because macOS often lacks the offline tr-TR pack
        // and silently fails; leaving it false uses on-device automatically when downloaded and Apple's free service otherwise.
        request.requiresOnDeviceRecognition = false
        self.recognitionRequest = request
        let requestBox = SendableBox(value: request)
        activeRequestLock.withLock { $0 = requestBox }

        let startedNow = ProcessInfo.processInfo.systemUptime
        let myUtteranceID = lock.withLock { state -> UInt64 in
            state.activeUtteranceID &+= 1
            state.isIntentionallyStopping = false
            state.isCapturingSpeech = true
            state.latestTranscript = ""
            state.utteranceStartedAt = startedNow
            state.lastVoiceActivityAt = startedNow
            return state.activeUtteranceID
        }

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self else { return }
            if let result {
                let text = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                let isFinal = result.isFinal
                let nowTick = ProcessInfo.processInfo.systemUptime
                let update = self.lock.withLock { state -> (valid: Bool, partialCB: (@Sendable (String) -> Void)?) in
                    guard state.isCapturingSpeech,
                          !state.isIntentionallyStopping,
                          state.activeUtteranceID == myUtteranceID else {
                        return (false, nil)
                    }
                    if !text.isEmpty && text != state.latestTranscript {
                        state.latestTranscript = text
                        state.lastVoiceActivityAt = nowTick
                    }
                    return (true, state.callbacks.onPartialTranscript)
                }
                guard update.valid else { return }
                if !text.isEmpty, let partialCB = update.partialCB {
                    self.emitQueue.async { partialCB(text) }
                }
                if isFinal {
                    self.controlQueue.async { [weak self] in
                        self?.finishCurrentUtterance(commitTranscript: true, expectedUtteranceID: myUtteranceID)
                    }
                }
            } else if let error {
                let nsErr = error as NSError
                let check = self.lock.withLock { state -> (valid: Bool, hasText: Bool, errCB: (@Sendable (String) -> Void)?) in
                    guard state.isCapturingSpeech,
                          !state.isIntentionallyStopping,
                          state.activeUtteranceID == myUtteranceID else {
                        return (false, false, nil)
                    }
                    return (true, !state.latestTranscript.isEmpty, state.callbacks.onError)
                }
                guard check.valid else { return }
                // Surface genuine recognition failures (ignore benign user-initiated cancellations).
                let isCancelCode = (nsErr.code == 216 || nsErr.code == 301 || nsErr.code == 1110)
                if !isCancelCode && !check.hasText, let errCB = check.errCB {
                    let msg = "Ses tanıma hatası (\(nsErr.code)): \(error.localizedDescription)"
                    self.emitQueue.async { errCB(msg) }
                }
                self.controlQueue.async { [weak self] in
                    self?.finishCurrentUtterance(commitTranscript: check.hasText, expectedUtteranceID: myUtteranceID)
                }
            }
        }
    }

    private func checkVADSilenceTimeout() {
        let now = ProcessInfo.processInfo.systemUptime
        let action = lock.withLock { state -> (finish: Bool, commit: Bool, utteranceID: UInt64) in
            guard state.isCapturingSpeech, !state.isPushToTalkPressed else {
                return (false, false, state.activeUtteranceID)
            }

            let silenceDuration = now - state.lastVoiceActivityAt
            let totalDuration = now - state.utteranceStartedAt

            // 1. Toggle / HUD-button single-shot tap: 1.55s natural pause commit (never cuts mid-sentence), or cancel after 6.0s if silent.
            if state.isToggleListening {
                if !state.latestTranscript.isEmpty && silenceDuration >= 1.55 {
                    return (true, true, state.activeUtteranceID)
                }
                if state.latestTranscript.isEmpty && totalDuration >= 6.0 {
                    return (true, false, state.activeUtteranceID)
                }
                return (false, false, state.activeUtteranceID)
            }

            // 2. Auto-VAD mode: 1.55s natural end-of-speech commit, or abort after 3.2s if empty.
            if state.mode == .autoVAD {
                if !state.latestTranscript.isEmpty && silenceDuration >= 1.55 {
                    return (true, true, state.activeUtteranceID)
                }
                if state.latestTranscript.isEmpty && silenceDuration >= 3.2 {
                    return (true, false, state.activeUtteranceID)
                }
            }
            return (false, false, state.activeUtteranceID)
        }
        if action.finish {
            finishCurrentUtterance(commitTranscript: action.commit, expectedUtteranceID: action.utteranceID)
        }
    }

    private func finishCurrentUtterance(commitTranscript: Bool, expectedUtteranceID: UInt64? = nil) {
        let shouldProceed = lock.withLock { state -> Bool in
            if let expected = expectedUtteranceID, state.activeUtteranceID != expected {
                return false
            }
            if !state.isCapturingSpeech && !state.isToggleListening {
                return false
            }
            // Immediately invalidate activeUtteranceID so late SFSpeech callbacks can NEVER double-commit.
            state.activeUtteranceID &+= 1
            state.isIntentionallyStopping = true
            return true
        }
        guard shouldProceed else { return }

        activeRequestLock.withLock { $0 = nil }
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil

        let (wasCapturing, transcript, finalCB, endCB) = lock.withLock { state -> (Bool, String, (@Sendable (String) -> Void)?, (@Sendable () -> Void)?) in
            let active = state.isCapturingSpeech || state.isToggleListening
            let captured = state.latestTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            state.isCapturingSpeech = false
            state.isToggleListening = false
            state.latestTranscript = ""
            return (active, captured, state.callbacks.onFinalTranscript, state.callbacks.onListeningEnded)
        }

        if commitTranscript && !transcript.isEmpty, let finalCB {
            emitQueue.async { finalCB(transcript) }
        } else if wasCapturing, let endCB {
            emitQueue.async { endCB() }
        }
    }

    private func computeNormalizedRMS(buffer: AVAudioPCMBuffer) -> Float {
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return 0 }

        var sumSquares: Float = 0
        if let floatData = buffer.floatChannelData?[0] {
            for i in 0..<frameCount {
                let s = floatData[i]
                sumSquares += s * s
            }
        } else if let int16Data = buffer.int16ChannelData?[0] {
            let norm: Float = 1.0 / 32768.0
            for i in 0..<frameCount {
                let s = Float(int16Data[i]) * norm
                sumSquares += s * s
            }
        } else {
            return 0
        }

        let rms = sqrt(sumSquares / Float(frameCount))
        // Sensitive conversational gain so MacBook internal mics show clear visual movement.
        return min(1.0, rms * 8.0)
    }
}
