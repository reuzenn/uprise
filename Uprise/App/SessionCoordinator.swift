import AppKit
import CoreGraphics
import Foundation
import os
import SwiftUI
#if canImport(AgentCore)
import AgentCore
#endif
#if canImport(Backends)
import Backends
#endif
#if canImport(CoreCapture)
import CoreCapture
#endif
#if canImport(CoreControl)
import CoreControl
#endif
#if canImport(Presentation)
import Presentation
#endif

/// Central `@MainActor` coordinator orchestrating all Uprise subsystems:
/// - Default Zero-API-Key Mode: Local Antigravity Pro (`~/.gemini/bin/agy`) or Antigravity App/IDE relay + On-Device Apple Speech Recognition!
/// - Optional Gemini Live WSS Mode (if user chooses to provide `GEMINI_API_KEY`).
/// - Permissions, Power Assertions, KillSwitchTap, ScreenStreamer, RegionZoomer, InputSynthesizer,
///   AccessibilityInspector, SystemNavigator, SafetyGate, ExecutionLoop, DynamicMCPHost, AntigravityMCPServer, and Two-Window + DynaMac HUD.
@MainActor
public final class SessionCoordinator: ObservableObject {
    @Published public var aiBackendMode: AIBackendMode {
        didSet {
            UserDefaults.standard.set(aiBackendMode.rawValue, forKey: Keys.backendMode)
            reconfigureVoicePipeline()
        }
    }

    @Published public var desktopRelayTarget: AntigravityDesktopTarget {
        didSet {
            UserDefaults.standard.set(desktopRelayTarget.rawValue, forKey: Keys.relayTarget)
        }
    }

    @Published public var antigravityModelName: String {
        didSet {
            UserDefaults.standard.set(antigravityModelName, forKey: Keys.antigravityModel)
            antigravityBridge.setPreferredModel(antigravityModelName)
        }
    }

    @Published public var speechLocale: SpeechLocaleOption {
        didSet {
            UserDefaults.standard.set(speechLocale.rawValue, forKey: Keys.speechLocale)
            voiceRecognizer.setLocale(speechLocale)
        }
    }

    @Published public var executionProfile: ExecutionProfile {
        didSet {
            UserDefaults.standard.set(executionProfile.rawValue, forKey: Keys.profile)
            safetyGate.setProfile(executionProfile)
        }
    }

    @Published public var voiceInputMode: VoiceInputMode {
        didSet {
            UserDefaults.standard.set(voiceInputMode.rawValue, forKey: Keys.voiceMode)
            micStreamer.setMode(voiceInputMode)
            voiceRecognizer.setMode(voiceInputMode)
        }
    }

    @Published public var cursorSpeed: Double {
        didSet {
            UserDefaults.standard.set(cursorSpeed, forKey: Keys.cursorSpeed)
            inputSynthesizer.updateConfig(.init(cursorSpeedMultiplier: cursorSpeed))
        }
    }

    @Published public var modelName: String {
        didSet {
            UserDefaults.standard.set(modelName, forKey: Keys.modelName)
            syncBackendConfig()
        }
    }

    @Published public var customWebSocketEndpoint: String {
        didSet {
            UserDefaults.standard.set(customWebSocketEndpoint, forKey: Keys.customEndpoint)
            syncBackendConfig()
        }
    }

    @Published public var workspacePath: String {
        didSet {
            UserDefaults.standard.set(workspacePath, forKey: Keys.workspacePath)
        }
    }

    @Published public private(set) var isTaskRunning: Bool = false
    @Published public private(set) var isMicRunning: Bool = false
    @Published public private(set) var isToggleMicListening: Bool = false
    @Published public private(set) var isVADSuppressedByMedia: Bool = false
    @Published public private(set) var isDynaMacConnected: Bool = false
    @Published public private(set) var hasPausedProject: Bool = false
    @Published public private(set) var currentMode: ExecutionMode = .quick
    @Published public private(set) var lastStatusSummary: String = "Hazır"
    @Published public private(set) var liveVoiceTranscript: String = ""
    @Published public private(set) var connectedMCPServers: [ConnectedMCPServerInfo] = []
    @Published public private(set) var trustedCatalog: [TrustedMCPCatalogEntry] = []
    @Published public private(set) var localAntigravityStatus = LocalAntigravityStatus(
        cliPath: nil,
        hasAntigravityApp: false,
        hasAntigravityIDE: false,
        isUpriseMCPRegistered: false
    )

    public let permissionManager = PermissionManager()
    public let secretStore = KeychainSecretStore()

    private let powerManager = PowerAssertionManager()
    private let mapper = CoordinateMapper()
    private let killSwitch = KillSwitchTap()
    private let screenStreamer = ScreenStreamer()
    private let regionZoomer: RegionZoomer
    private let micStreamer: MicStreamer
    private let voiceRecognizer: VoiceCommandRecognizer
    private let inputSynthesizer: InputSynthesizer
    private let accessibilityInspector: AccessibilityInspector
    private let systemNavigator: SystemNavigator
    private let hudBridge = HUDStateBridge()
    private let safetyGate: SafetyGate
    private let geminiClient: GeminiLiveClient
    private let antigravityBridge = AntigravityBridgeClient()
    private let dynamicMCPHost: DynamicMCPHost
    private let antigravityMCPServer: AntigravityMCPServer

    private var executionLoop: ExecutionLoop?
    private var activeTask: Task<Void, Never>?
    private var floatingPanel: FloatingStatusPanel?
    private var annotationWindow: AnnotationCanvasWindow?
    private var didBootstrap = false

    private enum Keys {
        static let backendMode = "uprise.aiBackendMode"
        static let relayTarget = "uprise.desktopRelayTarget"
        static let antigravityModel = "uprise.antigravityModel"
        static let speechLocale = "uprise.speechLocale"
        static let profile = "uprise.executionProfile"
        static let voiceMode = "uprise.voiceMode"
        static let cursorSpeed = "uprise.cursorSpeed"
        static let modelName = "uprise.modelName"
        static let customEndpoint = "uprise.customEndpoint"
        static let workspacePath = "uprise.workspacePath"
    }

    public init() {
        let savedBackend = UserDefaults.standard.string(forKey: Keys.backendMode)
            .flatMap(AIBackendMode.init(rawValue:)) ?? .antigravityPro
        let savedRelay = UserDefaults.standard.string(forKey: Keys.relayTarget)
            .flatMap(AntigravityDesktopTarget.init(rawValue:)) ?? .antigravityApp
        let savedAgyModel = UserDefaults.standard.string(forKey: Keys.antigravityModel) ?? "Varsayılan (Antigravity Pro)"
        let savedLocale = UserDefaults.standard.string(forKey: Keys.speechLocale)
            .flatMap(SpeechLocaleOption.init(rawValue:)) ?? .turkish
        let savedProfile = UserDefaults.standard.string(forKey: Keys.profile)
            .flatMap(ExecutionProfile.init(rawValue:)) ?? .normal
        let savedVoice = UserDefaults.standard.string(forKey: Keys.voiceMode)
            .flatMap(VoiceInputMode.init(rawValue:)) ?? .pushToTalk
        let savedSpeed = UserDefaults.standard.object(forKey: Keys.cursorSpeed) as? Double ?? 1.0
        let savedModel = UserDefaults.standard.string(forKey: Keys.modelName) ?? "gemini-live-1"
        let savedEndpoint = UserDefaults.standard.string(forKey: Keys.customEndpoint) ?? ""
        let savedWorkspace = UserDefaults.standard.string(forKey: Keys.workspacePath) ?? ""

        self.aiBackendMode = savedBackend
        self.desktopRelayTarget = savedRelay
        self.antigravityModelName = savedAgyModel
        self.speechLocale = savedLocale
        self.executionProfile = savedProfile
        self.voiceInputMode = savedVoice
        self.cursorSpeed = savedSpeed
        self.modelName = savedModel
        self.customWebSocketEndpoint = savedEndpoint
        self.workspacePath = savedWorkspace

        self.regionZoomer = RegionZoomer(screenStreamer: screenStreamer, mapper: mapper)
        self.micStreamer = MicStreamer(mode: savedVoice)
        self.voiceRecognizer = VoiceCommandRecognizer(mode: savedVoice, locale: savedLocale)
        self.safetyGate = SafetyGate(profile: savedProfile, hudBridge: hudBridge)
        self.inputSynthesizer = InputSynthesizer(
            mapper: mapper,
            killSwitch: killSwitch,
            config: .init(cursorSpeedMultiplier: savedSpeed),
            tokenVerifier: safetyGate
        )
        self.accessibilityInspector = AccessibilityInspector(mapper: mapper)
        self.systemNavigator = SystemNavigator(inputSynthesizer: inputSynthesizer)
        self.geminiClient = GeminiLiveClient(
            config: BackendConfiguration(
                modelName: savedModel,
                customWebSocketEndpoint: savedEndpoint.isEmpty ? nil : savedEndpoint
            ),
            secretStore: secretStore
        )
        self.antigravityBridge.setPreferredModel(savedAgyModel)
        self.dynamicMCPHost = DynamicMCPHost(safetyGate: safetyGate)
        self.antigravityMCPServer = AntigravityMCPServer(
            screenStreamer: screenStreamer,
            regionZoomer: regionZoomer,
            inputSynthesizer: inputSynthesizer,
            accessibilityInspector: accessibilityInspector,
            systemNavigator: systemNavigator,
            safetyGate: safetyGate,
            hudBridge: hudBridge
        )
        self.trustedCatalog = dynamicMCPHost.catalog
    }

    /// Initializes HUD windows, SCContentFilter exclusions, KillSwitchTap, Voice Recognizer, Antigravity detection, and MCP hosts.
    public func bootstrap() async {
        guard !didBootstrap else { return }
        didBootstrap = true

        // 1. Create Two-Window HUD (FloatingStatusPanel + AnnotationCanvasWindow)
        let actions = FloatingHUDActions(
            onApprove: { [weak self] requestID, permanent in
                self?.safetyGate.resolveApproval(requestID: requestID, approved: true, permanentDelete: permanent)
            },
            onDeny: { [weak self] requestID in
                self?.safetyGate.resolveApproval(requestID: requestID, approved: false)
            },
            onResumePaused: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.resumePausedProject()
                }
            },
            onDismiss: { [weak self] in
                self?.hudBridge.publish(.idle)
            }
        )
        let panel = FloatingStatusPanel(actions: actions)
        let canvas = AnnotationCanvasWindow()
        self.floatingPanel = panel
        self.annotationWindow = canvas

        // Guarantee self-blindness: exclude both HUD windows from ScreenCaptureKit immediately.
        screenStreamer.setExcludedWindowIDs([panel.cgWindowID, canvas.cgWindowID])

        // 2. Wire HUDStateBridge -> Local FloatingStatusPanel (auto-hides if DynaMac connects over /tmp/uprise_hud.sock)
        hudBridge.setLocalStateListener { [weak self] state, shouldShowLocally in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isDynaMacConnected = !shouldShowLocally
                self.floatingPanel?.apply(state: state, shouldShowLocally: shouldShowLocally)
            }
        }
        hudBridge.setOverlayListener { [weak self] command in
            Task { @MainActor [weak self] in
                self?.annotationWindow?.render(command)
            }
        }
        _ = hudBridge.start()

        // 3. Wire KillSwitchTap (Double-Esc < 350ms, Physical Mouse > 50pt, Right-Option PTT)
        killSwitch.updateCallbacks(
            KillSwitchTap.Callbacks(
                onDoubleEscape: { [weak self] in
                    Task { @MainActor [weak self] in
                        await self?.handleKillSwitchTriggered(reason: "Çift Esc Kill Switch")
                    }
                },
                onPhysicalCursorIntervention: { [weak self] delta in
                    Task { @MainActor [weak self] in
                        await self?.handleKillSwitchTriggered(
                            reason: "Fiziksel fare müdahalesi (\(Int(delta)) pt) — kontrol sizde"
                        )
                    }
                },
                onPushToTalkChanged: { [weak self] pressed in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if self.aiBackendMode == .geminiLiveAPI {
                            self.micStreamer.setPushToTalkActive(pressed)
                        } else {
                            self.voiceRecognizer.setPushToTalkActive(pressed)
                        }
                        if pressed {
                            self.hudBridge.publish(.listening(level: 0.18))
                        } else if !self.isTaskRunning && self.liveVoiceTranscript.isEmpty {
                            self.hudBridge.publish(.idle)
                        }
                    }
                }
            )
        )

        // 4A. Wire On-Device VoiceCommandRecognizer (Zero API Key — default for Antigravity Pro & App/IDE Relay!)
        voiceRecognizer.updateCallbacks(
            VoiceCommandRecognizer.Callbacks(
                onPartialTranscript: { [weak self] partial in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.liveVoiceTranscript = partial
                        self.hudBridge.publish(.shortStatus("🎙️ \(partial)"))
                    }
                },
                onFinalTranscript: { [weak self] transcript in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.liveVoiceTranscript = ""
                        self.submitTextCommand(transcript)
                    }
                },
                onAudioLevel: { [weak self] level, active in
                    guard active else { return }
                    Task { @MainActor [weak self] in
                        guard let self, self.liveVoiceTranscript.isEmpty else { return }
                        self.hudBridge.publish(.listening(level: level))
                    }
                },
                onVADSuppressionChanged: { [weak self] suppressed in
                    Task { @MainActor [weak self] in
                        self?.isVADSuppressedByMedia = suppressed
                    }
                },
                onError: { [weak self] errMsg in
                    Task { @MainActor [weak self] in
                        self?.hudBridge.publish(.shortStatus(errMsg))
                    }
                }
            )
        )

        // 4B. Wire Raw 16 kHz PCM MicStreamer (used only when Gemini Live WebSocket API mode is chosen)
        micStreamer.updateCallbacks(
            MicStreamer.Callbacks(
                onPCMChunk: { [geminiClient] pcmData in
                    Task {
                        await geminiClient.sendRealtimeAudioPCM(pcmData)
                    }
                },
                onAudioLevel: { [weak self] level, transmitting in
                    guard transmitting else { return }
                    self?.hudBridge.publish(.listening(level: level))
                },
                onVADSuppressionChanged: { [weak self] suppressed in
                    Task { @MainActor [weak self] in
                        self?.isVADSuppressedByMedia = suppressed
                    }
                }
            )
        )

        // 5. Wire ScreenStreamer -> GeminiLiveClient change-gated frames
        screenStreamer.setFrameHandler { [geminiClient] frame in
            Task {
                await geminiClient.sendRealtimeScreenFrame(frame)
            }
        }

        // 6. Wire DynamicMCPHost hot-reload -> GeminiLiveClient live tool declarations
        await dynamicMCPHost.setHotReloadHandler { [geminiClient] tools in
            await geminiClient.updateDynamicTools(tools)
        }
        await dynamicMCPHost.startAllConfiguredServers()
        self.connectedMCPServers = await dynamicMCPHost.listServerStatuses()

        // 7. Start localhost Antigravity MCP JSON-RPC endpoint (127.0.0.1:47891)
        _ = antigravityMCPServer.startLocalhostServer()

        // 8. Detect local Antigravity Pro CLI / App / IDE installation (zero API key!)
        self.localAntigravityStatus = await AntigravityBridgeClient.detectInstallation()

        // 9. Refresh TCC permissions & start hardware listeners if granted
        let perms = await permissionManager.refreshPermissions()
        if perms.accessibility {
            _ = killSwitch.start()
        }
        reconfigureVoicePipeline()

        if !perms.allGranted {
            hudBridge.publish(.shortStatus("Uprise hazır — eksik izinler için sihirbaz açılıyor"))
        } else if aiBackendMode == .antigravityPro && localAntigravityStatus.cliPath != nil {
            hudBridge.publish(.shortStatus("Uprise hazır — Antigravity Pro bağlı (Sağ Option ile konuşun)"))
        } else if aiBackendMode == .antigravityAppRelay {
            hudBridge.publish(.shortStatus("Uprise hazır — \(desktopRelayTarget.rawValue) sesli aktarım aktif"))
        } else {
            hudBridge.publish(.shortStatus("Uprise hazır"))
        }
    }

    /// API key is NEVER required unless the user explicitly selected optional Gemini Live API mode!
    public var needsInitialSetup: Bool {
        if !permissionManager.status.allGranted {
            return true
        }
        if aiBackendMode.requiresAPIKey && (secretStore.readGeminiAPIKey() ?? "").isEmpty {
            return true
        }
        return false
    }

    public func refreshPermissionsAndServices() async {
        let perms = await permissionManager.refreshPermissions()
        self.localAntigravityStatus = await AntigravityBridgeClient.detectInstallation()
        if perms.accessibility && !killSwitch.isRunning {
            _ = killSwitch.start()
        }
        reconfigureVoicePipeline()
    }

    /// Registers Uprise (`--mcp-stdio`) directly into the user's local Antigravity (`agy mcp add uprise ...`).
    public func registerUpriseMCPInAntigravity() async -> String {
        let execPath = Bundle.main.executablePath ?? "/Applications/Uprise.app/Contents/MacOS/Uprise"
        do {
            let msg = try await AntigravityBridgeClient.registerUpriseAsMCPServer(executablePath: execPath)
            self.localAntigravityStatus = await AntigravityBridgeClient.detectInstallation()
            hudBridge.publish(.shortStatus("Uprise, Antigravity MCP olarak bağlandı."))
            return msg
        } catch {
            return error.localizedDescription
        }
    }

    public func resetAntigravityConversation() {
        antigravityBridge.resetConversation()
        hudBridge.publish(.shortStatus("Yeni Antigravity sohbeti başlatıldı."))
    }

    /// Runs a spoken or typed user command through the selected backend:
    /// - `.antigravityPro`: local signed-in Antigravity Pro (`agy`, zero API key!)
    /// - `.antigravityAppRelay`: directly relays speech/text into local Antigravity or Antigravity IDE window!
    /// - `.geminiLiveAPI`: direct Gemini Live WebSocket ExecutionLoop!
    public func submitTextCommand(_ command: String) {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        // If waiting on a pending approval card, allow spoken/typed confirmation or denial.
        if safetyGate.handleVoiceTranscriptForPendingApproval(trimmed) {
            return
        }

        // Recognize explicit "Devam et" resume intent when a paused project exists.
        let lower = trimmed.lowercased(with: Locale(identifier: "tr_TR"))
        if hasPausedProject && (lower == "devam et" || lower == "devam" || lower == "resume") {
            resumePausedProject()
            return
        }

        switch aiBackendMode {
        case .antigravityPro:
            runWithAntigravityPro(prompt: trimmed)
        case .antigravityAppRelay:
            runWithAntigravityAppRelay(prompt: trimmed)
        case .geminiLiveAPI:
            runWithGeminiLiveLoop(prompt: trimmed)
        }
    }

    /// Resumes the most recent paused Project Mode session using visual + AX Resume Diff.
    public func resumePausedProject() {
        guard let loop = executionLoop else { return }
        activeTask?.cancel()
        killSwitch.clearHalt()
        isTaskRunning = true
        hasPausedProject = false
        lastStatusSummary = "Devam ediliyor..."
        powerManager.acquire(reason: "Uprise proje devam ettiriliyor")

        activeTask = Task { [weak self] in
            guard let self else { return }
            defer {
                Task { @MainActor [weak self] in
                    self?.powerManager.release()
                    self?.isTaskRunning = false
                }
            }
            do {
                let outcome = try await loop.resumePausedProject()
                self.hasPausedProject = (outcome.pausedWithCheckpoint != nil)
                self.lastStatusSummary = outcome.completedNormally ? "Tamamlandı" : "Duraklatıldı"
            } catch {
                self.hudBridge.publish(.longNote(title: "Devam Hatası", markdown: error.localizedDescription))
            }
        }
    }

    /// Immediately trips the atomic Kill Switch (same path as hardware Double-Esc).
    public func emergencyStop() {
        killSwitch.tripManually()
        antigravityBridge.cancelRunningTurn()
        Task { @MainActor [weak self] in
            await self?.handleKillSwitchTriggered(reason: "Acil Durdurma")
        }
    }

    public func toggleMicrophone() {
        if !isMicRunning {
            reconfigureVoicePipeline()
        }
        if aiBackendMode == .geminiLiveAPI {
            isToggleMicListening = micStreamer.toggleListening()
        } else {
            isToggleMicListening = voiceRecognizer.toggleListening()
        }
        if isToggleMicListening {
            hudBridge.publish(.listening(level: 0.12))
        } else if !isTaskRunning {
            hudBridge.publish(.idle)
        }
    }

    public func ensureTrustedMCPServer(id: String) async -> String {
        do {
            let msg = try await dynamicMCPHost.ensureMCPServerAvailable(serverID: id)
            self.connectedMCPServers = await dynamicMCPHost.listServerStatuses()
            return msg
        } catch {
            return error.localizedDescription
        }
    }

    public func antigravityConfigSnippet() -> String {
        let execPath = Bundle.main.executablePath ?? "/Applications/Uprise.app/Contents/MacOS/Uprise"
        return AntigravityMCPServer.generateAntigravityMCPConfigSnippet(executablePath: execPath)
    }

    public func shutdown() async {
        activeTask?.cancel()
        antigravityBridge.cancelRunningTurn()
        powerManager.release()
        killSwitch.stop()
        micStreamer.stop()
        voiceRecognizer.stop()
        await screenStreamer.stopStreaming()
        await dynamicMCPHost.stopAllServers()
        await geminiClient.disconnect()
        antigravityMCPServer.stopLocalhostServer()
        hudBridge.stop()
    }

    // MARK: - Execution Modes

    private func runWithAntigravityPro(prompt: String) {
        activeTask?.cancel()
        antigravityBridge.cancelRunningTurn()
        killSwitch.clearHalt()
        killSwitch.setAgentActive(true)
        isTaskRunning = true
        lastStatusSummary = "Antigravity Pro çalışıyor..."
        powerManager.acquire(reason: "Uprise → Antigravity Pro görevi")
        hudBridge.publish(.shortStatus("Antigravity'ye iletildi..."))

        let profile = executionProfile
        let workDir = workspacePath
        let bridge = antigravityBridge
        let hud = hudBridge

        activeTask = Task { [weak self] in
            guard let self else { return }
            defer {
                Task { @MainActor [weak self] in
                    self?.killSwitch.setAgentActive(false)
                    self?.powerManager.release()
                    self?.isTaskRunning = false
                }
            }

            // Capture optional read-only screen + AX snapshot so Antigravity knows what's on screen right now.
            var screenshotPath: String?
            if self.permissionManager.status.screenRecording,
               let frame = try? await self.screenStreamer.captureForcedFrame() {
                let ctxDir = URL(fileURLWithPath: NSHomeDirectory())
                    .appendingPathComponent(".uprise/live_context", isDirectory: true)
                try? FileManager.default.createDirectory(at: ctxDir, withIntermediateDirectories: true)
                let fileURL = ctxDir.appendingPathComponent("latest_screen.jpg")
                try? frame.jpegData.write(to: fileURL, options: .atomic)
                screenshotPath = fileURL.path
            }
            let axSummary = self.accessibilityInspector.inspectFrontmostApplication()?.formattedContextSummary(maxElements: 25)

            do {
                let streamedAccumulator = OSAllocatedUnfairLock(initialState: "")
                let finalResponse = try await bridge.runPrompt(
                    prompt,
                    profile: profile,
                    workspaceDirectory: workDir.isEmpty ? nil : workDir,
                    screenshotPath: screenshotPath,
                    accessibilitySummary: axSummary,
                    onTextDelta: { delta in
                        let current = streamedAccumulator.withLock { acc -> String in
                            acc += delta
                            return acc
                        }
                        let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return }
                        if trimmed.count <= 120 && !trimmed.contains("\n") {
                            hud.publish(.shortStatus(trimmed))
                        } else {
                            hud.publish(.longNote(title: "Antigravity Pro", markdown: trimmed))
                        }
                    }
                )

                let trimmedFinal = finalResponse.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmedFinal.count <= 120 && !trimmedFinal.contains("\n") {
                    hud.publish(.shortStatus(trimmedFinal))
                } else {
                    hud.publish(.longNote(title: "Antigravity Pro", markdown: trimmedFinal))
                }
                self.lastStatusSummary = "Antigravity tamamladı"
            } catch {
                self.lastStatusSummary = "Hata: \(error.localizedDescription)"
                hud.publish(.longNote(title: "Antigravity Bağlantı Hatası", markdown: error.localizedDescription))
            }
        }
    }

    private func runWithAntigravityAppRelay(prompt: String) {
        activeTask?.cancel()
        killSwitch.clearHalt()
        isTaskRunning = true
        let target = desktopRelayTarget
        lastStatusSummary = "\(target.rawValue) uygulamasına aktarılıyor..."
        hudBridge.publish(.shortStatus("\(target.rawValue) uygulamasına gönderiliyor..."))

        activeTask = Task { [weak self] in
            guard let self else { return }
            defer {
                Task { @MainActor [weak self] in
                    self?.isTaskRunning = false
                }
            }
            do {
                let msg = try await AntigravityBridgeClient.relayPromptToDesktopApp(
                    prompt,
                    target: target,
                    systemNavigator: self.systemNavigator,
                    inputSynthesizer: self.inputSynthesizer
                )
                self.lastStatusSummary = msg
                self.hudBridge.publish(.shortStatus(msg))
            } catch {
                self.lastStatusSummary = "Aktarım hatası: \(error.localizedDescription)"
                self.hudBridge.publish(.longNote(title: "Antigravity Aktarım Hatası", markdown: error.localizedDescription))
            }
        }
    }

    private func runWithGeminiLiveLoop(prompt: String) {
        activeTask?.cancel()
        killSwitch.clearHalt()
        isTaskRunning = true
        lastStatusSummary = "Gemini Live çalışıyor..."
        powerManager.acquire(reason: "Uprise görev yürütülüyor: \(prompt.prefix(40))")

        let loop = buildExecutionLoop()
        self.executionLoop = loop

        activeTask = Task { [weak self] in
            guard let self else { return }
            defer {
                Task { @MainActor [weak self] in
                    self?.powerManager.release()
                    self?.isTaskRunning = false
                }
            }

            do {
                if !self.screenStreamer.isStreaming && self.permissionManager.status.screenRecording {
                    try? await self.screenStreamer.startStreaming()
                }
                let outcome = try await loop.run(prompt: prompt)
                self.currentMode = outcome.mode
                self.hasPausedProject = (outcome.pausedWithCheckpoint != nil)
                self.antigravityMCPServer.setActiveLedger(loop.currentLedger)
                self.lastStatusSummary = outcome.completedNormally ? "Tamamlandı" : "Duraklatıldı"
            } catch {
                self.lastStatusSummary = "Hata: \(error.localizedDescription)"
                self.hudBridge.publish(.longNote(title: "Uprise Hatası", markdown: error.localizedDescription))
            }
        }
    }

    // MARK: - Private Helpers

    private func reconfigureVoicePipeline() {
        // Never run two conflicting AVAudioEngine taps simultaneously.
        micStreamer.stop()
        voiceRecognizer.stop()
        isMicRunning = false
        isToggleMicListening = false

        guard permissionManager.status.microphone else { return }

        if aiBackendMode == .geminiLiveAPI {
            do {
                try micStreamer.start()
                isMicRunning = true
            } catch {
                isMicRunning = false
            }
        } else {
            do {
                try voiceRecognizer.start()
                isMicRunning = true
            } catch {
                isMicRunning = false
            }
        }
    }

    private func buildExecutionLoop() -> ExecutionLoop {
        let workDirURL: URL? = workspacePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? nil
            : URL(fileURLWithPath: (workspacePath as NSString).expandingTildeInPath, isDirectory: true)

        return ExecutionLoop(
            screenStreamer: screenStreamer,
            regionZoomer: regionZoomer,
            inputSynthesizer: inputSynthesizer,
            accessibilityInspector: accessibilityInspector,
            systemNavigator: systemNavigator,
            killSwitch: killSwitch,
            safetyGate: safetyGate,
            hudBridge: hudBridge,
            backend: geminiClient,
            mcpExecutor: dynamicMCPHost,
            workspaceDirectory: workDirURL
        )
    }

    private func handleKillSwitchTriggered(reason: String) async {
        powerManager.release()
        antigravityBridge.cancelRunningTurn()
        annotationWindow?.clearAnnotations()
        lastStatusSummary = reason

        if let loop = executionLoop {
            let cp = await loop.handleEmergencyPause()
            self.hasPausedProject = (cp != nil)
        } else {
            safetyGate.denyAllPending(reason: reason)
            hudBridge.publish(.shortStatus(reason))
        }
        activeTask?.cancel()
        isTaskRunning = false
    }

    private func syncBackendConfig() {
        let cfg = BackendConfiguration(
            modelName: modelName,
            customWebSocketEndpoint: customWebSocketEndpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? nil
                : customWebSocketEndpoint
        )
        Task {
            await geminiClient.updateConfiguration(cfg)
        }
    }
}
