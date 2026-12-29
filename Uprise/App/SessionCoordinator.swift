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
            if didBootstrap && aiBackendMode == .antigravityPro && !isTaskRunning {
                let profile = executionProfile
                let workDir = workspacePath
                let bridge = antigravityBridge
                Task.detached(priority: .utility) {
                    bridge.warmUpPersistentSession(profile: profile, workspaceDirectory: workDir.isEmpty ? nil : workDir)
                }
            }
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

    @Published public var keepHUDAlwaysVisible: Bool {
        didSet {
            UserDefaults.standard.set(keepHUDAlwaysVisible, forKey: Keys.keepHUDVisible)
            pushHUDTelemetry()
        }
    }

    @Published public var autoWatchScreen: Bool {
        didSet {
            UserDefaults.standard.set(autoWatchScreen, forKey: Keys.autoWatchScreen)
        }
    }

    /// Automatically uses fast `Gemini Helium (Low)` (~1-2s) for Quick Mode voice/text tasks,
    /// reserving heavy models (e.g. Gemini Neon XHigh) for multi-step Project Mode tasks.
    @Published public var fastModelForQuickTasks: Bool {
        didSet {
            UserDefaults.standard.set(fastModelForQuickTasks, forKey: Keys.fastQuickModel)
        }
    }

    /// When true, spoken speech is transcribed and displayed on HUD & MenuBar WITHOUT dispatching to Antigravity (easy mic/accuracy test).
    @Published public var voiceTestOnlyMode: Bool = false

    @Published public private(set) var isTaskRunning: Bool = false
    @Published public private(set) var isScreenWatching: Bool = false
    @Published public private(set) var watchedFrameCount: Int = 0
    @Published public private(set) var lastScreenSummary: String = "İzleme başlatılmadı"
    @Published public private(set) var isMicRunning: Bool = false
    @Published public private(set) var liveMicLevel: Float = 0.0
    @Published public private(set) var micDiagnosticStatus: String = "Mikrofon bekleniyor"
    @Published public private(set) var lastRecognizedTranscript: String = ""
    @Published public private(set) var recentTranscripts: [String] = []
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
    private var activeRunID: UUID = UUID()
    private var floatingPanel: FloatingStatusPanel?
    private var annotationWindow: AnnotationCanvasWindow?
    private var onOpenSettingsRequest: (@MainActor () -> Void)?
    private let screenWriteQueue = DispatchQueue(label: "com.uprise.screen.persist", qos: .utility)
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
        static let keepHUDVisible = "uprise.keepHUDAlwaysVisible"
        static let autoWatchScreen = "uprise.autoWatchScreen"
        static let fastQuickModel = "uprise.overrideQuickWithHelium"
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
        let savedKeepHUD = UserDefaults.standard.object(forKey: Keys.keepHUDVisible) as? Bool ?? true
        let savedAutoWatch = UserDefaults.standard.object(forKey: Keys.autoWatchScreen) as? Bool ?? true
        // Default FALSE so the user's explicitly selected model (e.g. Gemini Neon XHigh) is ALWAYS honored unless they opt in.
        let savedFastQuick = UserDefaults.standard.object(forKey: Keys.fastQuickModel) as? Bool ?? false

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
        self.keepHUDAlwaysVisible = savedKeepHUD
        self.autoWatchScreen = savedAutoWatch
        self.fastModelForQuickTasks = savedFastQuick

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

    public func setOpenSettingsHandler(_ handler: @escaping @MainActor () -> Void) {
        self.onOpenSettingsRequest = handler
    }

    /// Initializes HUD windows, SCContentFilter exclusions, KillSwitchTap, Voice Recognizer, live ScreenStreamer, Antigravity detection, and MCP hosts.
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
            },
            onToggleVoice: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.toggleVoiceFromHUD()
                }
            },
            onStopAndSendVoice: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.stopAndSendVoiceListening()
                }
            },
            onCancelVoice: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.cancelVoiceListening()
                }
            },
            onToggleScreenWatch: { [weak self] in
                Task { @MainActor [weak self] in
                    await self?.toggleScreenWatching()
                }
            },
            onOpenSettings: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.onOpenSettingsRequest?()
                }
            }
        )
        let panel = FloatingStatusPanel(actions: actions)
        let canvas = AnnotationCanvasWindow()
        self.floatingPanel = panel
        self.annotationWindow = canvas
        pushHUDTelemetry()

        // Show HUD immediately so the user sees Uprise on screen within milliseconds of launch.
        panel.apply(state: .shortStatus("Uprise başlatılıyor..."), shouldShowLocally: true)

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
                        if self.liveVoiceTranscript != partial {
                            self.liveVoiceTranscript = partial
                            self.pushHUDTelemetry()
                        }
                        if case .listening = self.hudBridge.currentState {
                            // Already in listening pill — telemetry update alone renders live transcript with zero flicker!
                        } else {
                            self.hudBridge.publish(.listening(level: 0.40))
                        }
                    }
                },
                onFinalTranscript: { [weak self] transcript in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.liveVoiceTranscript = ""
                        self.isToggleMicListening = false
                        self.liveMicLevel = 0
                        self.lastRecognizedTranscript = transcript
                        self.recentTranscripts.insert(transcript, at: 0)
                        if self.recentTranscripts.count > 6 {
                            self.recentTranscripts.removeLast()
                        }
                        self.micDiagnosticStatus = "Algılandı: \"\(transcript)\""
                        self.pushHUDTelemetry()

                        if self.voiceTestOnlyMode {
                            self.hudBridge.publish(.shortStatus("🗣️ Algılanan: \"\(transcript)\""))
                        } else {
                            self.hudBridge.publish(.shortStatus("🗣️ \"\(transcript)\" → gönderiliyor..."))
                            self.submitTextCommand(transcript)
                        }
                    }
                },
                onListeningEnded: { [weak self] in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.liveVoiceTranscript = ""
                        self.isToggleMicListening = false
                        self.liveMicLevel = 0
                        self.pushHUDTelemetry()
                        if !self.isTaskRunning {
                            self.hudBridge.publish(.idle)
                        }
                    }
                },
                onAudioLevel: { [weak self] level, active in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.liveMicLevel = level
                        if active {
                            if case .listening = self.hudBridge.currentState {
                                self.floatingPanel?.updateListeningLevel(level)
                            } else {
                                self.hudBridge.publish(.listening(level: level))
                            }
                        }
                    }
                },
                onVADSuppressionChanged: { [weak self] suppressed in
                    Task { @MainActor [weak self] in
                        self?.isVADSuppressedByMedia = suppressed
                    }
                },
                onError: { [weak self] errMsg in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.liveVoiceTranscript = ""
                        self.isToggleMicListening = false
                        self.liveMicLevel = 0
                        self.micDiagnosticStatus = errMsg
                        self.pushHUDTelemetry()
                        self.hudBridge.publish(.shortStatus(errMsg))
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

        // 5. Wire ScreenStreamer -> Live context persistence (~/.uprise/live_context/latest_screen.jpg), HUD status, & GeminiLiveClient
        screenStreamer.setFrameHandler { [weak self, geminiClient, screenWriteQueue] frame in
            let jpeg = frame.jpegData
            screenWriteQueue.async {
                let ctxDir = URL(fileURLWithPath: NSHomeDirectory())
                    .appendingPathComponent(".uprise/live_context", isDirectory: true)
                try? FileManager.default.createDirectory(at: ctxDir, withIntermediateDirectories: true)
                let fileURL = ctxDir.appendingPathComponent("latest_screen.jpg")
                try? jpeg.write(to: fileURL, options: .atomic)
            }

            Task { @MainActor [weak self] in
                guard let self else { return }
                let wasWatching = self.isScreenWatching
                self.isScreenWatching = true
                self.watchedFrameCount += 1
                let pct = String(format: "%.1f", frame.diffFraction * 100.0)
                self.lastScreenSummary = "\(frame.width)×\(frame.height) • #\(self.watchedFrameCount) (fark %\(pct))"
                // Only update HUD telemetry when watching state actually changes (avoids 1 FPS SwiftUI HUD redraws).
                if !wasWatching {
                    self.pushHUDTelemetry()
                }
            }

            Task {
                await geminiClient.sendRealtimeScreenFrame(frame)
            }
        }
        screenStreamer.setErrorHandler { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isScreenWatching = false
                self.lastScreenSummary = "Akış durdu: \(error.localizedDescription)"
                self.pushHUDTelemetry()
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

        // 8. Detect local Antigravity Pro CLI / App / IDE installation and pre-warm persistent stream-json worker!
        self.localAntigravityStatus = await AntigravityBridgeClient.detectInstallation()
        if aiBackendMode == .antigravityPro && localAntigravityStatus.cliPath != nil {
            let profile = executionProfile
            let workDir = workspacePath
            let bridge = antigravityBridge
            Task.detached(priority: .utility) {
                bridge.warmUpPersistentSession(profile: profile, workspaceDirectory: workDir.isEmpty ? nil : workDir)
            }
        }

        // 9. Refresh TCC permissions & start hardware listeners + live screen watching immediately if granted
        let perms = await permissionManager.refreshPermissions()
        if perms.accessibility {
            _ = killSwitch.start()
        }
        reconfigureVoicePipeline()

        if perms.screenRecording && autoWatchScreen {
            await startScreenWatching()
        } else if !perms.screenRecording {
            self.lastScreenSummary = "Ekran Kaydı izni bekleniyor"
            pushHUDTelemetry()
        }

        if !perms.allGranted {
            hudBridge.publish(.shortStatus("Uprise hazır — eksik izinler için sihirbaz açılıyor"))
        } else if aiBackendMode == .antigravityPro && localAntigravityStatus.cliPath != nil {
            hudBridge.publish(.shortStatus("Uprise ekranı izliyor — Antigravity Pro bağlı"))
        } else if aiBackendMode == .antigravityAppRelay {
            hudBridge.publish(.shortStatus("Uprise hazır — \(desktopRelayTarget.rawValue) sesli aktarım aktif"))
        } else {
            hudBridge.publish(.shortStatus("Uprise hazır"))
        }
    }

    /// Starts continuous 1 FPS change-gated ScreenCaptureKit live screen watching (excluding Uprise & DynaMac windows).
    public func startScreenWatching() async {
        if screenStreamer.isStreaming {
            isScreenWatching = true
            pushHUDTelemetry()
            return
        }
        do {
            try await screenStreamer.startStreaming()
            isScreenWatching = true
            lastScreenSummary = "Canlı izleme aktif (1 FPS, vImage %0.5 filtre)"
            pushHUDTelemetry()
            // Capture an initial forced frame immediately so live_context/latest_screen.jpg is populated right away.
            _ = try? await screenStreamer.captureForcedFrame()
        } catch {
            isScreenWatching = false
            lastScreenSummary = "Ekran izlenemedi: \(error.localizedDescription)"
            pushHUDTelemetry()
            hudBridge.publish(.shortStatus("Ekran izleme izni gerekli — İzin Sihirbazını kontrol edin"))
        }
    }

    public func stopScreenWatching() async {
        await screenStreamer.stopStreaming()
        isScreenWatching = false
        lastScreenSummary = "Ekran izleme durduruldu"
        pushHUDTelemetry()
    }

    public func toggleScreenWatching() async {
        if isScreenWatching {
            await stopScreenWatching()
        } else {
            await startScreenWatching()
        }
    }

    /// Draws a crisp visual test on both FloatingStatusPanel and AnnotationCanvasWindow so the user can immediately verify HUD + overlay rendering.
    public func runVisualHUDAndOverlayTest() {
        hudBridge.publish(.shortStatus("HUD ve tam ekran çizim katmanı doğrulandı ✨"))
        let cmd = OverlayDrawingCommand(
            primitives: [
                .box(
                    rect: NormalizedRect(x: 340, y: 360, width: 320, height: 180),
                    colorHex: "#38BDF8",
                    label: "Uprise Canlı Katman Aktif"
                ),
                .circle(
                    center: NormalizedPoint(x: 500, y: 450),
                    radiusNormalized: 32,
                    colorHex: "#34D399",
                    label: isScreenWatching ? "Ekran İzleniyor" : "İzin Bekleniyor"
                )
            ],
            clearExisting: true,
            durationSeconds: 4.5
        )
        hudBridge.publishOverlay(cmd)
    }

    private func toggleVoiceFromHUD() {
        Task { @MainActor in
            // Refresh live TCC status right away in case user just granted Microphone / Speech permission!
            var perms = await permissionManager.refreshPermissions()
            if !perms.microphone {
                await permissionManager.requestMicrophonePermission()
                perms = permissionManager.status
                guard perms.microphone else { return }
            }
            if aiBackendMode != .geminiLiveAPI && !perms.speechRecognition {
                await permissionManager.requestSpeechRecognitionPermission()
                perms = permissionManager.status
                guard perms.speechRecognition else { return }
            }
            if !isMicRunning {
                reconfigureVoicePipeline()
            }
            guard isMicRunning else {
                hudBridge.publish(.shortStatus(micDiagnosticStatus))
                return
            }
            if aiBackendMode == .geminiLiveAPI {
                isToggleMicListening = micStreamer.toggleListening()
            } else {
                isToggleMicListening = voiceRecognizer.toggleListening()
            }
            if isToggleMicListening {
                liveVoiceTranscript = ""
                pushHUDTelemetry()
                hudBridge.publish(.listening(level: 0.12))
            } else {
                liveVoiceTranscript = ""
                pushHUDTelemetry()
                if !isTaskRunning {
                    hudBridge.publish(.idle)
                }
            }
        }
    }

    public func stopAndSendVoiceListening() {
        if aiBackendMode == .geminiLiveAPI {
            micStreamer.setToggleActive(false)
            isToggleMicListening = false
            if !isTaskRunning {
                hudBridge.publish(.idle)
            }
        } else {
            voiceRecognizer.commitAndStopListening()
        }
    }

    public func cancelVoiceListening() {
        liveVoiceTranscript = ""
        isToggleMicListening = false
        pushHUDTelemetry()
        if aiBackendMode == .geminiLiveAPI {
            micStreamer.setToggleActive(false)
        } else {
            voiceRecognizer.cancelListening()
        }
        if !isTaskRunning {
            hudBridge.publish(.idle)
        }
    }

    private func pushHUDTelemetry() {
        floatingPanel?.updateTelemetry(
            FloatingHUDTelemetry(
                isScreenWatching: isScreenWatching,
                watchedFrameCount: 0,
                backendLabel: aiBackendMode.rawValue,
                alwaysShowIdlePill: keepHUDAlwaysVisible,
                liveTranscript: liveVoiceTranscript
            )
        )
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
        if perms.screenRecording && autoWatchScreen && !screenStreamer.isStreaming {
            await startScreenWatching()
        }
        pushHUDTelemetry()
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
        if aiBackendMode == .antigravityPro && localAntigravityStatus.cliPath != nil {
            let profile = executionProfile
            let workDir = workspacePath
            let bridge = antigravityBridge
            Task.detached(priority: .utility) {
                bridge.warmUpPersistentSession(profile: profile, workspaceDirectory: workDir.isEmpty ? nil : workDir)
            }
        }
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

        // Ultra-fast native Swift reflex path (< 150 ms, ZERO LLM round-trip!) for unambiguous OS commands.
        if aiBackendMode == .antigravityPro, let reflex = QuickReflexRouter().match(trimmed) {
            executeQuickReflex(reflex)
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

    /// Synchronous emergency teardown called from `applicationWillTerminate` so NO orphan `agy` or MCP processes survive!
    public func shutdownSynchronously() {
        activeTask?.cancel()
        antigravityBridge.shutdown()
        powerManager.release()
        killSwitch.stop()
        micStreamer.stop()
        voiceRecognizer.stop()
        antigravityMCPServer.stopLocalhostServer()
        hudBridge.stop()
    }

    public func shutdown() async {
        shutdownSynchronously()
        await screenStreamer.stopStreaming()
        await dynamicMCPHost.stopAllServers()
        await geminiClient.disconnect()
    }

    // MARK: - Execution Modes

    /// Executes unambiguous single-intent macOS reflex commands natively in ~80-350 ms without cloud LLM delay.
    private func executeQuickReflex(_ action: QuickReflexAction) {
        if case .quitUpriseSelf = action {
            hudBridge.publish(.shortStatus("Uprise kapatılıyor..."))
            Task { @MainActor [weak self] in
                await self?.shutdown()
                NSApp.terminate(nil)
            }
            return
        }

        activeTask?.cancel()
        let runID = UUID()
        activeRunID = runID
        killSwitch.clearHalt()
        isTaskRunning = true

        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.activeRunID == runID {
                    self.isTaskRunning = false
                }
            }
            let message: String
            switch action {
            case .openApp(let name):
                let outcome = await self.systemNavigator.openApplication(nameOrBundleID: name)
                message = outcome.message
            case .quitApp(let name):
                message = QuickReflexRouter.quitRunningApplication(nameOrBundleID: name)
            case .openURL(let url, let browser):
                let outcome = await self.systemNavigator.openURL(url, preferredBrowser: browser)
                message = outcome.message
            case .switchDesktop(let dir, let count):
                let outcome = (try? await self.systemNavigator.switchDesktop(direction: dir, count: count))
                    ?? NavigationOutcome(success: false, method: "switchDesktop", message: "Masaüstü değiştirilemedi.")
                message = outcome.message
            case .quitUpriseSelf:
                return
            }
            guard self.activeRunID == runID else { return }
            self.lastStatusSummary = "⚡ \(message)"
            self.hudBridge.publish(.shortStatus("⚡ \(message)"))
        }
    }

    private func runWithAntigravityPro(prompt: String) {
        activeTask?.cancel()
        antigravityBridge.cancelRunningTurn()
        let runID = UUID()
        activeRunID = runID

        killSwitch.clearHalt()
        killSwitch.setAgentActive(true)
        isTaskRunning = true

        // Respect the user's selected model by default; only override to Helium Low when user explicitly enabled fastModelForQuickTasks.
        let routing = IntentRouter().classify(prompt)
        let effectiveModel: String? = (routing.mode == .quick && fastModelForQuickTasks)
            ? AntigravityBridgeClient.fastQuickModeModel
            : nil
        let initialModelName = effectiveModel ?? antigravityModelName
        let activeModelLabelLock = OSAllocatedUnfairLock(initialState: initialModelName)

        lastStatusSummary = "\(initialModelName) çalışıyor..."
        powerManager.acquire(reason: "Uprise → Antigravity Pro görevi")
        hudBridge.publish(.shortStatus("\(initialModelName) yanıtlıyor..."))

        let profile = executionProfile
        let workDir = workspacePath
        let bridge = antigravityBridge
        let hud = hudBridge
        let axInspector = accessibilityInspector
        let latestSavedScreen = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent(".uprise/live_context/latest_screen.jpg").path

        activeTask = Task { [weak self] in
            guard let self else { return }
            defer {
                Task { @MainActor [weak self] in
                    guard let self, self.activeRunID == runID else { return }
                    self.killSwitch.setAgentActive(false)
                    self.powerManager.release()
                    self.isTaskRunning = false
                }
            }

            // Hardcoded Swift Deletion Pre-Check even in Antigravity Pro Turbo Mode!
            if case .blocked(let violation) = self.safetyGate.destructiveGuard.inspectShellCommand(prompt, workingDirectory: workDir.isEmpty ? nil : workDir) {
                let decision = await self.safetyGate.authorizeShellCommand(violation.rawCommandOrAction, workingDirectory: workDir.isEmpty ? nil : workDir)
                guard decision.approved else {
                    self.lastStatusSummary = "Silme kilidi ile iptal edildi"
                    return
                }
            }

            // Use already-cached live frame + continuously updated Apple Silicon Vision ANE live screen map (ZERO extra screenshot delay!).
            let screenshotPath: String? = FileManager.default.fileExists(atPath: latestSavedScreen)
                ? latestSavedScreen
                : nil
            let liveVisionMap: String? = {
                let summary = self.screenStreamer.liveVisionIndexer.latestSnapshot?.formattedContextSummary(maxItems: 55) ?? ""
                return summary.isEmpty ? nil : summary
            }()
            let axSummary: String? = await Task.detached(priority: .userInitiated) {
                axInspector.inspectFrontmostApplication()?.formattedContextSummary(maxElements: 12)
            }.value

            // Guard against cancellation/replacement while AX inspection was in flight (prevents duplicate concurrent runs!).
            guard !Task.isCancelled, self.activeRunID == runID else { return }

            do {
                let streamStateLock = OSAllocatedUnfairLock(initialState: (text: "", lastPublishUptime: 0.0, lastStatus: ""))
                let finalResponse = try await bridge.runPrompt(
                    prompt,
                    profile: profile,
                    overrideModel: effectiveModel,
                    workspaceDirectory: workDir.isEmpty ? nil : workDir,
                    screenshotPath: screenshotPath,
                    accessibilitySummary: axSummary,
                    liveVisionMap: liveVisionMap,
                    onInitialized: { [weak self] actualModel in
                        guard let actualModel, !actualModel.isEmpty else { return }
                        activeModelLabelLock.withLock { $0 = actualModel }
                        Task { @MainActor [weak self] in
                            guard let self, self.activeRunID == runID else { return }
                            self.lastStatusSummary = "\(actualModel) çalışıyor..."
                            let alreadyHasText = streamStateLock.withLock { !$0.text.isEmpty }
                            if !alreadyHasText {
                                hud.publish(.shortStatus("\(actualModel) düşünüyor..."))
                            }
                        }
                    },
                    onStatusUpdate: { [weak self] status in
                        let shouldEmit = streamStateLock.withLock { state -> Bool in
                            guard state.text.isEmpty, state.lastStatus != status else { return false }
                            state.lastStatus = status
                            return true
                        }
                        guard shouldEmit else { return }
                        Task { @MainActor [weak self] in
                            guard let self, self.activeRunID == runID else { return }
                            let label = activeModelLabelLock.withLock { $0 }
                            hud.publish(.shortStatus("\(label): \(status)"))
                        }
                    },
                    onTextDelta: { [weak self] delta in
                        let now = ProcessInfo.processInfo.systemUptime
                        let snapshot = streamStateLock.withLock { state -> String? in
                            state.text += delta
                            guard (now - state.lastPublishUptime) >= 0.14 else { return nil }
                            state.lastPublishUptime = now
                            return state.text
                        }
                        guard let current = snapshot else { return }
                        Task { @MainActor [weak self] in
                            guard let self, self.activeRunID == runID else { return }
                            let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !trimmed.isEmpty else { return }
                            let label = activeModelLabelLock.withLock { $0 }
                            if trimmed.count <= 120 && !trimmed.contains("\n") {
                                hud.publish(.shortStatus(trimmed))
                            } else {
                                hud.publish(.longNote(title: "Antigravity (\(label))", markdown: trimmed))
                            }
                        }
                    }
                )

                guard self.activeRunID == runID else { return }
                let finalLabel = activeModelLabelLock.withLock { $0 }
                let trimmedFinal = finalResponse.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmedFinal.count <= 120 && !trimmedFinal.contains("\n") {
                    hud.publish(.shortStatus(trimmedFinal))
                } else {
                    hud.publish(.longNote(title: "Antigravity (\(finalLabel))", markdown: trimmedFinal))
                }
                self.lastStatusSummary = "Tamamlandı (\(finalLabel))"
            } catch is CancellationError {
                // Intentional cancellation (new prompt or Double-Esc Kill Switch) — do NOT show an error card!
                return
            } catch {
                guard self.activeRunID == runID else { return }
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
                micDiagnosticStatus = "16 kHz PCM mikrofon hazır"
            } catch {
                isMicRunning = false
                micDiagnosticStatus = "Mikrofon hatası: \(error.localizedDescription)"
            }
        } else {
            do {
                try voiceRecognizer.start()
                isMicRunning = true
                micDiagnosticStatus = "Mikrofon hazır (\(voiceRecognizer.inputFormatDescription))"
            } catch {
                isMicRunning = false
                micDiagnosticStatus = "Mikrofon hatası: \(error.localizedDescription)"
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
