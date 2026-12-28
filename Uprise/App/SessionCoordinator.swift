import AppKit
import CoreGraphics
import Foundation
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
/// Permissions, Power Assertions, KillSwitchTap, ScreenStreamer, RegionZoomer, MicStreamer,
/// InputSynthesizer, AccessibilityInspector, SystemNavigator, SafetyGate, ExecutionLoop,
/// GeminiLiveClient, DynamicMCPHost, AntigravityMCPServer, and Two-Window + DynaMac HUD.
@MainActor
public final class SessionCoordinator: ObservableObject {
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
    @Published public private(set) var connectedMCPServers: [ConnectedMCPServerInfo] = []
    @Published public private(set) var trustedCatalog: [TrustedMCPCatalogEntry] = []

    public let permissionManager = PermissionManager()
    public let secretStore = KeychainSecretStore()

    private let powerManager = PowerAssertionManager()
    private let mapper = CoordinateMapper()
    private let killSwitch = KillSwitchTap()
    private let screenStreamer = ScreenStreamer()
    private let regionZoomer: RegionZoomer
    private let micStreamer: MicStreamer
    private let inputSynthesizer: InputSynthesizer
    private let accessibilityInspector: AccessibilityInspector
    private let systemNavigator: SystemNavigator
    private let hudBridge = HUDStateBridge()
    private let safetyGate: SafetyGate
    private let geminiClient: GeminiLiveClient
    private let dynamicMCPHost: DynamicMCPHost
    private let antigravityMCPServer: AntigravityMCPServer

    private var executionLoop: ExecutionLoop?
    private var activeTask: Task<Void, Never>?
    private var floatingPanel: FloatingStatusPanel?
    private var annotationWindow: AnnotationCanvasWindow?
    private var didBootstrap = false

    private enum Keys {
        static let profile = "uprise.executionProfile"
        static let voiceMode = "uprise.voiceMode"
        static let cursorSpeed = "uprise.cursorSpeed"
        static let modelName = "uprise.modelName"
        static let customEndpoint = "uprise.customEndpoint"
        static let workspacePath = "uprise.workspacePath"
    }

    public init() {
        let savedProfile = UserDefaults.standard.string(forKey: Keys.profile)
            .flatMap(ExecutionProfile.init(rawValue:)) ?? .normal
        let savedVoice = UserDefaults.standard.string(forKey: Keys.voiceMode)
            .flatMap(VoiceInputMode.init(rawValue:)) ?? .pushToTalk
        let savedSpeed = UserDefaults.standard.object(forKey: Keys.cursorSpeed) as? Double ?? 1.0
        let savedModel = UserDefaults.standard.string(forKey: Keys.modelName) ?? "gemini-live-1"
        let savedEndpoint = UserDefaults.standard.string(forKey: Keys.customEndpoint) ?? ""
        let savedWorkspace = UserDefaults.standard.string(forKey: Keys.workspacePath) ?? ""

        self.executionProfile = savedProfile
        self.voiceInputMode = savedVoice
        self.cursorSpeed = savedSpeed
        self.modelName = savedModel
        self.customWebSocketEndpoint = savedEndpoint
        self.workspacePath = savedWorkspace

        self.regionZoomer = RegionZoomer(screenStreamer: screenStreamer, mapper: mapper)
        self.micStreamer = MicStreamer(mode: savedVoice)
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

    /// Initializes HUD windows, SCContentFilter exclusions, KillSwitchTap, HUD IPC bridge, and MCP hosts.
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
                    self?.micStreamer.setPushToTalkActive(pressed)
                    if pressed {
                        self?.hudBridge.publish(.listening(level: 0.15))
                    } else {
                        Task { @MainActor [weak self] in
                            if self?.isTaskRunning == false {
                                self?.hudBridge.publish(.idle)
                            }
                        }
                    }
                }
            )
        )

        // 4. Wire MicStreamer -> GeminiLiveClient realtime 16 kHz PCM stream + HUD meter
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

        // 8. Refresh TCC permissions & start hardware listeners if granted
        let perms = await permissionManager.refreshPermissions()
        if perms.accessibility {
            _ = killSwitch.start()
        }
        if perms.microphone {
            startMicrophoneIfPermitted()
        }

        let hasAPIKey = !(secretStore.readGeminiAPIKey() ?? "").isEmpty
        if !perms.allGranted {
            hudBridge.publish(.shortStatus("Uprise hazır — eksik izinler için sihirbaz açılıyor"))
        } else if !hasAPIKey {
            hudBridge.publish(.shortStatus("Uprise hazır — GEMINI_API_KEY bekleniyor"))
        } else {
            hudBridge.publish(.shortStatus("Uprise hazır"))
        }
    }

    public var needsInitialSetup: Bool {
        !permissionManager.status.allGranted || (secretStore.readGeminiAPIKey() ?? "").isEmpty
    }

    public func refreshPermissionsAndServices() async {
        let perms = await permissionManager.refreshPermissions()
        if perms.accessibility && !killSwitch.isRunning {
            _ = killSwitch.start()
        }
        if perms.microphone && !isMicRunning {
            startMicrophoneIfPermitted()
        }
    }

    /// Runs a user text command through ExecutionLoop with PowerAssertion protection.
    public func submitTextCommand(_ command: String) {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        // If waiting on a pending approval card, allow text reply as approval/denial too!
        if safetyGate.handleVoiceTranscriptForPendingApproval(trimmed) {
            return
        }

        // Recognize explicit "Devam et" resume intent when a paused project exists.
        let lower = trimmed.lowercased(with: Locale(identifier: "tr_TR"))
        if hasPausedProject && (lower == "devam et" || lower == "devam" || lower == "resume") {
            resumePausedProject()
            return
        }

        activeTask?.cancel()
        killSwitch.clearHalt()
        isTaskRunning = true
        lastStatusSummary = "Çalışıyor..."
        powerManager.acquire(reason: "Uprise görev yürütülüyor: \(trimmed.prefix(40))")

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
                let outcome = try await loop.run(prompt: trimmed)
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
        Task { @MainActor [weak self] in
            await self?.handleKillSwitchTriggered(reason: "Acil Durdurma")
        }
    }

    public func toggleMicrophone() {
        if !isMicRunning {
            startMicrophoneIfPermitted()
        }
        isToggleMicListening = micStreamer.toggleListening()
        if isToggleMicListening {
            hudBridge.publish(.listening(level: 0.1))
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
        powerManager.release()
        killSwitch.stop()
        micStreamer.stop()
        await screenStreamer.stopStreaming()
        await dynamicMCPHost.stopAllServers()
        await geminiClient.disconnect()
        antigravityMCPServer.stopLocalhostServer()
        hudBridge.stop()
    }

    // MARK: - Private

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
        // Release sleep/App Nap assertions immediately on Kill Switch.
        powerManager.release()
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

    private func startMicrophoneIfPermitted() {
        do {
            try micStreamer.start()
            isMicRunning = true
        } catch {
            isMicRunning = false
        }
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
