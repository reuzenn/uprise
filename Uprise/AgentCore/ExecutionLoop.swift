import CoreGraphics
import Foundation
import os
#if canImport(CoreCapture)
import CoreCapture
#endif
#if canImport(CoreControl)
import CoreControl
#endif
#if canImport(Presentation)
import Presentation
#endif

/// A tool call issued by the model backend (Gemini Live or compatible backend).
public struct AgentToolCall: Codable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let arguments: [String: String]

    public init(id: String = UUID().uuidString, name: String, arguments: [String: String] = [:]) {
        self.id = id
        self.name = name
        self.arguments = arguments
    }

    public var canonicalArgumentsString: String {
        arguments
            .sorted(by: { $0.key < $1.key })
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: "&")
    }
}

/// Output produced after executing a tool call and visually verifying its effect.
public struct AgentToolResult: Sendable {
    public let callID: String
    public let toolName: String
    public let success: Bool
    public let outputText: String
    public let attachedImageJPEG: Data?
    public let postActionDiffFraction: Double?

    public init(
        callID: String,
        toolName: String,
        success: Bool,
        outputText: String,
        attachedImageJPEG: Data? = nil,
        postActionDiffFraction: Double? = nil
    ) {
        self.callID = callID
        self.toolName = toolName
        self.success = success
        self.outputText = outputText
        self.attachedImageJPEG = attachedImageJPEG
        self.postActionDiffFraction = postActionDiffFraction
    }
}

/// Streamed event received from the model backend during a turn (TEXT-only, NO audio output).
public enum ModelStreamEvent: Sendable {
    case textDelta(String)
    case textCompleted(String)
    case toolCalls([AgentToolCall])
    case turnComplete
    case disconnected(String)
    case error(String)
}

/// Observation bundle sent to the model at the start of every Observe → Act → Verify cycle.
public struct TurnObservation: Sendable {
    public let userPrompt: String?
    public let frame: CapturedFrame?
    public let accessibilitySummary: String?
    public let ledgerPromptContext: String?
    public let injectedDirective: String?

    public init(
        userPrompt: String? = nil,
        frame: CapturedFrame? = nil,
        accessibilitySummary: String? = nil,
        ledgerPromptContext: String? = nil,
        injectedDirective: String? = nil
    ) {
        self.userPrompt = userPrompt
        self.frame = frame
        self.accessibilitySummary = accessibilitySummary
        self.ledgerPromptContext = ledgerPromptContext
        self.injectedDirective = injectedDirective
    }
}

/// Minimal backend protocol consumed by ExecutionLoop (implemented by GeminiLiveClient in Backends).
public protocol ExecutionBackendDriver: Sendable {
    func connectIfNeeded(contextSummary: String?) async throws
    func sendObservation(_ observation: TurnObservation) async throws
    func sendToolResults(_ results: [AgentToolResult]) async throws
    func receiveTurnEvents() -> AsyncThrowingStream<ModelStreamEvent, Error>
    func requestCheckpointMicroSummary(snapshot: CheckpointSnapshot) async throws -> CheckpointMicroSummary
}

/// Optional dynamic MCP bridge consumed by ExecutionLoop when invoking external MCP tools or installing trusted MCPs.
public protocol DynamicMCPExecutor: Sendable {
    func executeMCPTool(qualifiedName: String, arguments: [String: String]) async throws -> String
    func ensureMCPServerAvailable(serverID: String) async throws -> String
    func availableMCPToolNames() async -> [String]
}

/// Result of running a complete command or resumed project session through ExecutionLoop.
public struct ExecutionRunOutcome: Sendable {
    public let mode: ExecutionMode
    public let completedNormally: Bool
    public let pausedWithCheckpoint: LedgerCheckpointRecord?
    public let finalText: String
    public let stepsExecuted: Int

    public init(
        mode: ExecutionMode,
        completedNormally: Bool,
        pausedWithCheckpoint: LedgerCheckpointRecord? = nil,
        finalText: String,
        stepsExecuted: Int
    ) {
        self.mode = mode
        self.completedNormally = completedNormally
        self.pausedWithCheckpoint = pausedWithCheckpoint
        self.finalText = finalText
        self.stepsExecuted = stepsExecuted
    }
}

/// Closed-loop autonomous execution engine (`Observe → Act → Verify`):
/// - Routes tasks via `IntentRouter` (Quick Mode vs Project Mode + Auto-Escalation >10 steps or obstacles).
/// - Injects `uprise_plan.md` automatically on EVERY step in Project Mode.
/// - Enforces `DestructiveGuard` + `SafetyGate` on all 3 channels (Shell, GUI/Finder, MCP).
/// - Captures forced pre/post-action frames and records verification turns in `TaskLedger`.
/// - Runs `StuckDetector` to inject mandatory alternative strategies.
/// - Handles sub-1 ms Double-Esc Kill Switch with Read-Only Checkpoint + Resume Diff.
public final class ExecutionLoop: @unchecked Sendable {
    private struct RuntimeState: Sendable {
        var mode: ExecutionMode = .quick
        var currentCommand: String = ""
        var activeLedger: TaskLedger?
        var recentActions: [String] = []
        var touchedBundles: Set<String> = []
        var stepsExecuted: Int = 0
        var isRunning: Bool = false
    }

    private let screenStreamer: ScreenStreamer
    private let regionZoomer: RegionZoomer
    private let inputSynthesizer: InputSynthesizer
    private let accessibilityInspector: AccessibilityInspector
    private let systemNavigator: SystemNavigator
    private let killSwitch: KillSwitchTap
    private let intentRouter: IntentRouter
    private let checkpointManager: CheckpointManager
    private let stuckDetector: StuckDetector
    private let safetyGate: SafetyGate
    private let hudBridge: HUDStateBridge
    private let backend: any ExecutionBackendDriver
    private let mcpExecutor: (any DynamicMCPExecutor)?
    private let workspaceDirectory: URL?

    private let stateLock = OSAllocatedUnfairLock(initialState: RuntimeState())

    public init(
        screenStreamer: ScreenStreamer,
        regionZoomer: RegionZoomer,
        inputSynthesizer: InputSynthesizer,
        accessibilityInspector: AccessibilityInspector,
        systemNavigator: SystemNavigator,
        killSwitch: KillSwitchTap,
        intentRouter: IntentRouter = IntentRouter(),
        checkpointManager: CheckpointManager = CheckpointManager(),
        stuckDetector: StuckDetector = StuckDetector(),
        safetyGate: SafetyGate,
        hudBridge: HUDStateBridge,
        backend: any ExecutionBackendDriver,
        mcpExecutor: (any DynamicMCPExecutor)? = nil,
        workspaceDirectory: URL? = nil
    ) {
        self.screenStreamer = screenStreamer
        self.regionZoomer = regionZoomer
        self.inputSynthesizer = inputSynthesizer
        self.accessibilityInspector = accessibilityInspector
        self.systemNavigator = systemNavigator
        self.killSwitch = killSwitch
        self.intentRouter = intentRouter
        self.checkpointManager = checkpointManager
        self.stuckDetector = stuckDetector
        self.safetyGate = safetyGate
        self.hudBridge = hudBridge
        self.backend = backend
        self.mcpExecutor = mcpExecutor
        self.workspaceDirectory = workspaceDirectory
    }

    public var currentLedger: TaskLedger? {
        stateLock.withLock { $0.activeLedger }
    }

    public var currentMode: ExecutionMode {
        stateLock.withLock { $0.mode }
    }

    /// Executes a fresh user prompt from start to completion (or pause/cancel).
    public func run(prompt: String, maxTurns: Int = 120) async throws -> ExecutionRunOutcome {
        let routing = intentRouter.classify(prompt)
        stuckDetector.reset()
        killSwitch.setAgentActive(true)
        defer { killSwitch.setAgentActive(false) }

        let createdLedger: TaskLedger?
        if routing.mode == .project {
            let projectID = Self.slugify(prompt)
            let dir = TaskLedger.defaultDirectory(forProjectID: projectID, workspaceDirectory: workspaceDirectory)
            let l = try TaskLedger(
                projectID: projectID,
                goal: prompt,
                directoryURL: dir,
                initialTasks: ["Görevi analiz et ve adımları oluştur"]
            )
            try? l.updateTask(id: "T1", to: .inProgress)
            createdLedger = l
        } else {
            createdLedger = nil
        }

        stateLock.withLock { state in
            state.mode = routing.mode
            state.currentCommand = prompt
            state.activeLedger = createdLedger
            state.recentActions.removeAll()
            state.touchedBundles.removeAll()
            state.stepsExecuted = 0
            state.isRunning = true
        }
        defer { stateLock.withLock { $0.isRunning = false } }

        hudBridge.publish(.shortStatus(routing.mode == .project ? "Proje planı başlatılıyor..." : "Tamam, yapıyorum."))

        // If Project Mode identified a recommended trusted MCP (e.g. blender-mcp), inform the model cleanly.
        var initialDirective: String?
        if !routing.suggestedMCPServers.isEmpty {
            initialDirective = "Önerilen güvenilir MCP sunucuları: \(routing.suggestedMCPServers.joined(separator: ", ")). Gerekirse `ensure_mcp_server` aracını kullan."
        }

        return try await driveLoop(
            initialUserPrompt: prompt,
            initialDirective: initialDirective,
            maxTurns: maxTurns
        )
    }

    /// Resumes a paused Project Mode session using visual + AX Resume Diff.
    public func resumePausedProject(
        ledger: TaskLedger? = nil,
        maxTurns: Int = 120
    ) async throws -> ExecutionRunOutcome {
        guard let activeLedger = ledger ?? stateLock.withLock({ $0.activeLedger }) else {
            return ExecutionRunOutcome(
                mode: .quick,
                completedNormally: false,
                finalText: "Devam edilecek duraklatılmış bir proje bulunamadı.",
                stepsExecuted: 0
            )
        }

        killSwitch.clearHalt()
        killSwitch.setAgentActive(true)
        defer { killSwitch.setAgentActive(false) }

        hudBridge.publish(.shortStatus("Mevcut ekran checkpoint ile kıyaslanıyor..."))
        let freshFrame = try? await screenStreamer.captureForcedFrame()
        let diffReport = checkpointManager.buildResumeDiff(ledger: activeLedger, currentFrame: freshFrame)
        try? activeLedger.clearPauseCheckpointForResume()

        stateLock.withLock { state in
            state.mode = .project
            state.activeLedger = activeLedger
            state.currentCommand = activeLedger.goal
            state.isRunning = true
        }
        defer { stateLock.withLock { $0.isRunning = false } }

        let resumePrompt = "Duraklatılmış projeye devam et. Hedef: \(activeLedger.goal)"
        return try await driveLoop(
            initialUserPrompt: resumePrompt,
            initialDirective: diffReport?.resumeInstructionForModel,
            maxTurns: maxTurns
        )
    }

    /// Invoked externally by KillSwitchTap callback for immediate read-only checkpointing.
    public func handleEmergencyPause() async -> LedgerCheckpointRecord? {
        safetyGate.denyAllPending(reason: "Çift Esc Kill Switch tetiklendi.")
        let snapshot = stateLock.withLock { ($0.mode, $0.activeLedger, $0.recentActions, $0.currentCommand) }
        guard snapshot.0 == .project, let ledger = snapshot.1 else {
            hudBridge.publish(.shortStatus("Durduruldu."))
            return nil
        }

        let lastFrame = screenStreamer.latestCapturedFrame
        let cp = try? await checkpointManager.captureReadOnlyCheckpoint(
            mode: .project,
            ledger: ledger,
            latestFrame: lastFrame,
            recentActions: snapshot.2,
            interruptedCommand: snapshot.3,
            summaryProvider: { [backend] snap in
                try await backend.requestCheckpointMicroSummary(snapshot: snap)
            }
        )
        if let cp {
            let summary = """
            Durma Zamanı: \(cp.pausedAt.formatted(date: .omitted, time: .standard))
            Ortam: \(cp.activeEnvironment)
            Kaldığı Nokta: \(cp.exactStoppingPoint)
            Devam İlk Hamlesi: \(cp.firstResumeAction)
            """
            hudBridge.publish(.paused(checkpointSummary: summary))
        }
        return cp
    }

    // MARK: - Core Observe → Act → Verify Loop

    private func driveLoop(
        initialUserPrompt: String,
        initialDirective: String?,
        maxTurns: Int
    ) async throws -> ExecutionRunOutcome {
        let contextSummary = buildReconnectContextSummary()
        try await backend.connectIfNeeded(contextSummary: contextSummary)

        var pendingPrompt: String? = initialUserPrompt
        var pendingDirective: String? = initialDirective
        var lastModelText = ""

        for _ in 0..<maxTurns {
            if killSwitch.isExecutionHalted {
                let cp = await handleEmergencyPause()
                return ExecutionRunOutcome(
                    mode: currentMode,
                    completedNormally: false,
                    pausedWithCheckpoint: cp,
                    finalText: cp?.exactStoppingPoint ?? "İptal edildi.",
                    stepsExecuted: stateLock.withLock { $0.stepsExecuted }
                )
            }

            // 1. OBSERVE: capture fresh forced frame, AX tree, and inject uprise_plan.md on EVERY turn.
            let ledger = stateLock.withLock { $0.activeLedger }
            _ = ledger?.beginTurn()

            let obsFrame = try? await screenStreamer.captureForcedFrame()
            let axSnapshot = accessibilityInspector.inspectFrontmostApplication()
            if let bundle = axSnapshot?.bundleIdentifier {
                stateLock.withLock { _ = $0.touchedBundles.insert(bundle) }
            }

            if let ledger {
                let prog = ledger.progressSummary
                hudBridge.publish(.projectProgress(step: prog.completed, total: max(1, prog.total), label: prog.currentLabel))
            }

            let observation = TurnObservation(
                userPrompt: pendingPrompt,
                frame: obsFrame,
                accessibilitySummary: axSnapshot?.formattedContextSummary(),
                ledgerPromptContext: ledger?.renderPromptContext(),
                injectedDirective: pendingDirective
            )
            pendingPrompt = nil
            pendingDirective = nil

            try await backend.sendObservation(observation)

            // 2. RECEIVE MODEL DECISIONS (TEXT-only + NON_BLOCKING tool calls)
            var accumulatedText = ""
            var receivedToolCalls: [AgentToolCall] = []

            let eventStream = backend.receiveTurnEvents()
            for try await event in eventStream {
                if killSwitch.isExecutionHalted { break }
                switch event {
                case .textDelta(let delta):
                    accumulatedText += delta
                    publishModelTextToHUD(accumulatedText, isFinal: false)
                case .textCompleted(let full):
                    accumulatedText = full
                    publishModelTextToHUD(full, isFinal: true)
                case .toolCalls(let calls):
                    receivedToolCalls.append(contentsOf: calls)
                case .turnComplete:
                    break
                case .disconnected(let reason):
                    hudBridge.publish(.shortStatus("Yeniden bağlanılıyor (\(reason))..."))
                    try await backend.connectIfNeeded(contextSummary: buildReconnectContextSummary())
                case .error(let errMsg):
                    hudBridge.publish(.longNote(title: "Bağlantı / Model Hatası", markdown: errMsg))
                    return ExecutionRunOutcome(
                        mode: currentMode,
                        completedNormally: false,
                        finalText: errMsg,
                        stepsExecuted: stateLock.withLock { $0.stepsExecuted }
                    )
                }
            }

            if !accumulatedText.isEmpty {
                lastModelText = accumulatedText
            }

            if killSwitch.isExecutionHalted {
                let cp = await handleEmergencyPause()
                return ExecutionRunOutcome(
                    mode: currentMode,
                    completedNormally: false,
                    pausedWithCheckpoint: cp,
                    finalText: cp?.exactStoppingPoint ?? "Durduruldu.",
                    stepsExecuted: stateLock.withLock { $0.stepsExecuted }
                )
            }

            // No tool calls -> model completed its turn and answered the user.
            if receivedToolCalls.isEmpty {
                if !lastModelText.isEmpty {
                    publishModelTextToHUD(lastModelText, isFinal: true)
                }
                return ExecutionRunOutcome(
                    mode: currentMode,
                    completedNormally: true,
                    finalText: lastModelText,
                    stepsExecuted: stateLock.withLock { $0.stepsExecuted }
                )
            }

            // 3. ACT & 4. VERIFY each tool call
            var toolResults: [AgentToolResult] = []
            var stuckDirective: String?

            for call in receivedToolCalls {
                if killSwitch.isExecutionHalted { break }

                let preFrame = screenStreamer.latestCapturedFrame
                let result = await executeToolCall(call, preFrame: preFrame)
                toolResults.append(result)

                let stepNum = stateLock.withLock { state -> Int in
                    state.stepsExecuted += 1
                    state.recentActions.append("\(call.name)(\(call.canonicalArgumentsString.prefix(60)))")
                    if state.recentActions.count > 12 {
                        state.recentActions.removeFirst(state.recentActions.count - 12)
                    }
                    return state.stepsExecuted
                }

                // StuckDetector check
                let postFrame = screenStreamer.latestCapturedFrame
                let diagnosis = stuckDetector.recordAction(
                    toolName: call.name,
                    canonicalArgs: call.canonicalArgumentsString,
                    preFrameFingerprint: preFrame?.lumaFingerprint,
                    postFrameFingerprint: postFrame?.lumaFingerprint,
                    explicitDiffFraction: result.postActionDiffFraction
                )
                if let dir = diagnosis.directive {
                    stuckDirective = dir
                }

                // Auto-Escalation check (Quick Mode -> Project Mode if >10 steps or obstacles or MCP)
                let (modeNow, appCount, cmd) = stateLock.withLock { ($0.mode, $0.touchedBundles.count, $0.currentCommand) }
                let requestedMCP = (call.name == "ensure_mcp_server") ? call.arguments["server_id"] : nil
                if let trigger = intentRouter.evaluateAutoEscalation(
                    currentMode: modeNow,
                    completedSteps: stepNum,
                    stuckEvents: stuckDetector.totalStuckTriggers,
                    distinctAppsTouched: appCount,
                    requestedMCPServerID: requestedMCP
                ) {
                    try? escalateToProjectMode(command: cmd, trigger: trigger)
                }
            }

            // Send tool execution + verification outputs back to model
            try await backend.sendToolResults(toolResults)
            if let stuckDirective {
                pendingDirective = stuckDirective
            }
        }

        return ExecutionRunOutcome(
            mode: currentMode,
            completedNormally: true,
            finalText: lastModelText,
            stepsExecuted: stateLock.withLock { $0.stepsExecuted }
        )
    }

    // MARK: - Tool Dispatch (All Channels Guarded by DestructiveGuard & SafetyGate)

    private func executeToolCall(_ call: AgentToolCall, preFrame: CapturedFrame?) async -> AgentToolResult {
        let args = call.arguments
        do {
            switch call.name {
            case "click":
                let pt = parseNormalizedPoint(args)
                let button = parseMouseButton(args["button"])
                let count = Int(args["click_count"] ?? "1") ?? 1
                let label = args["target_label"]
                let frontBundle = accessibilityInspector.inspectFrontmostApplication()?.bundleIdentifier
                let decision = await safetyGate.authorizeGUIClick(
                    frontmostBundleID: frontBundle,
                    targetLabel: label
                )
                guard decision.approved else {
                    return AgentToolResult(callID: call.id, toolName: call.name, success: false, outputText: decision.reason)
                }
                try await inputSynthesizer.click(
                    at: pt,
                    button: button,
                    clickCount: count,
                    targetLabel: label,
                    destructiveApprovalToken: decision.singleUseToken?.token
                )
                return await verifyPostAction(call: call, summary: "Tıklandı: (\(Int(pt.x)), \(Int(pt.y)))", preFrame: preFrame)

            case "move_cursor":
                let pt = parseNormalizedPoint(args)
                try await inputSynthesizer.moveCursor(to: pt)
                return await verifyPostAction(call: call, summary: "İmleç taşındı: (\(Int(pt.x)), \(Int(pt.y)))", preFrame: preFrame)

            case "drag":
                let start = NormalizedPoint(
                    x: Double(args["from_x"] ?? "0") ?? 0,
                    y: Double(args["from_y"] ?? "0") ?? 0,
                    displayID: args["display_id"].flatMap(UInt32.init)
                )
                let end = NormalizedPoint(
                    x: Double(args["to_x"] ?? "0") ?? 0,
                    y: Double(args["to_y"] ?? "0") ?? 0,
                    displayID: args["display_id"].flatMap(UInt32.init)
                )
                try await inputSynthesizer.drag(from: start, to: end)
                return await verifyPostAction(call: call, summary: "Sürüklendi.", preFrame: preFrame)

            case "scroll":
                let dx = Int32(args["delta_x"] ?? "0") ?? 0
                let dy = Int32(args["delta_y"] ?? "0") ?? 0
                let loc: NormalizedPoint? = (args["x"] != nil && args["y"] != nil) ? parseNormalizedPoint(args) : nil
                try await inputSynthesizer.scroll(deltaX: dx, deltaY: dy, at: loc)
                return await verifyPostAction(call: call, summary: "Kaydırıldı (dx=\(dx), dy=\(dy)).", preFrame: preFrame)

            case "type_text":
                let text = args["text"] ?? ""
                let expectedBundle = args["expected_bundle_id"]
                try await inputSynthesizer.typeText(text, expectedBundleID: expectedBundle)
                return await verifyPostAction(call: call, summary: "Metin yazıldı (\(text.count) karakter).", preFrame: preFrame)

            case "press_shortcut":
                let key = args["key"] ?? ""
                let mods = (args["modifiers"] ?? "")
                    .split(separator: ",")
                    .map { String($0).trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                let expectedBundle = args["expected_bundle_id"]
                let frontBundle = expectedBundle ?? accessibilityInspector.inspectFrontmostApplication()?.bundleIdentifier

                let decision = await safetyGate.authorizeGUIShortcut(
                    frontmostBundleID: frontBundle,
                    key: key,
                    modifiers: mods
                )
                guard decision.approved else {
                    return AgentToolResult(callID: call.id, toolName: call.name, success: false, outputText: decision.reason)
                }
                try await inputSynthesizer.pressShortcut(
                    key: key,
                    modifiers: mods,
                    expectedBundleID: expectedBundle,
                    destructiveApprovalToken: decision.singleUseToken?.token
                )
                return await verifyPostAction(call: call, summary: "Kısayol gönderildi: \(mods.joined(separator: "+"))+\(key)", preFrame: preFrame)

            case "open_app":
                let query = args["name"] ?? args["bundle_id"] ?? ""
                hudBridge.publish(.shortStatus("\(query) açılıyor..."))
                let outcome = await systemNavigator.openApplication(nameOrBundleID: query)
                return await verifyPostAction(call: call, summary: outcome.message, preFrame: preFrame, success: outcome.success)

            case "switch_desktop":
                let dir = args["direction"] ?? "right"
                let count = Int(args["count"] ?? "1") ?? 1
                hudBridge.publish(.shortStatus("Masaüstü değiştiriliyor (\(dir))..."))
                let outcome = try await systemNavigator.switchDesktop(direction: dir, count: count)
                return await verifyPostAction(call: call, summary: outcome.message, preFrame: preFrame, success: outcome.success)

            case "open_url":
                let url = args["url"] ?? ""
                let browser = args["browser"]
                let outcome = await systemNavigator.openURL(url, preferredBrowser: browser)
                return await verifyPostAction(call: call, summary: outcome.message, preFrame: preFrame, success: outcome.success)

            case "find_files":
                let query = args["query"] ?? ""
                let dir = args["directory"]
                let files = await systemNavigator.findFiles(query: query, inDirectory: dir, limit: 20)
                let summary = files.isEmpty ? "Dosya bulunamadı: \(query)" : files.joined(separator: "\n")
                return AgentToolResult(callID: call.id, toolName: call.name, success: true, outputText: summary)

            case "open_file":
                let target = args["path_or_query"] ?? ""
                let outcome = await systemNavigator.openFile(pathOrQuery: target)
                return await verifyPostAction(call: call, summary: outcome.message, preFrame: preFrame, success: outcome.success)

            case "zoom_region":
                let rect = NormalizedRect(
                    x: Double(args["x"] ?? "0") ?? 0,
                    y: Double(args["y"] ?? "0") ?? 0,
                    width: Double(args["width"] ?? "250") ?? 250,
                    height: Double(args["height"] ?? "250") ?? 250,
                    displayID: args["display_id"].flatMap(UInt32.init)
                )
                let zoomed = try await regionZoomer.zoomRegion(rect)
                stateLock.withLock { $0.activeLedger }?.recordVerificationInCurrentTurn(
                    evidence: "zoom_region 1:1 Retina (\(zoomed.pixelWidth)x\(zoomed.pixelHeight))"
                )
                return AgentToolResult(
                    callID: call.id,
                    toolName: call.name,
                    success: true,
                    outputText: "1:1 Retina yakınlaştırma yakalandı (\(zoomed.pixelWidth)x\(zoomed.pixelHeight) px).",
                    attachedImageJPEG: zoomed.jpegData
                )

            case "overlay_draw":
                let command = parseOverlayCommand(args)
                hudBridge.publishOverlay(command)
                return AgentToolResult(callID: call.id, toolName: call.name, success: true, outputText: "Ekran katmanı çizildi (\(command.primitives.count) öğe).")

            case "run_shell":
                let command = args["command"] ?? ""
                let workDir = args["working_directory"] ?? workspaceDirectory?.path
                let decision = await safetyGate.authorizeShellCommand(command, workingDirectory: workDir)
                guard decision.approved else {
                    return AgentToolResult(callID: call.id, toolName: call.name, success: false, outputText: decision.reason)
                }
                let output = try await runShellCommand(command, workingDirectory: workDir)
                stateLock.withLock { $0.activeLedger }?.recordVerificationInCurrentTurn(
                    evidence: "Shell çıktısı alındı: \(command.prefix(60))"
                )
                return AgentToolResult(callID: call.id, toolName: call.name, success: output.exitCode == 0, outputText: output.combinedOutput)

            case "safe_delete":
                let targetPath = args["path"] ?? ""
                let workDir = args["working_directory"] ?? workspaceDirectory?.path
                let decision = await safetyGate.authorizeShellCommand("rm \(targetPath)", workingDirectory: workDir)
                guard decision.approved, let token = decision.singleUseToken,
                      safetyGate.consumeSingleUseToken(token.token, forActionSummary: token.actionSummary) else {
                    return AgentToolResult(callID: call.id, toolName: call.name, success: false, outputText: decision.reason)
                }
                let info = DestructiveGuard.inspectTargetPath(targetPath, workingDirectory: workDir)
                let outcome = try DestructiveGuard.executeApprovedDeletion(
                    atPath: info.fullPath,
                    permanentDeleteApproved: decision.permanentDeleteApproved
                )
                let msg: String
                switch outcome {
                case .movedToTrash(let orig, let dst):
                    msg = "Güvenle Çöp Kutusu'na taşındı: \(orig) -> \(dst.path)"
                case .movedToQuarantine(let orig, let dst):
                    msg = "Karantinaya taşındı: \(orig) -> \(dst.path)"
                case .permanentlyDeleted(let orig):
                    msg = "Açık onay ile kalıcı olarak silindi: \(orig)"
                }
                return AgentToolResult(callID: call.id, toolName: call.name, success: true, outputText: msg)

            case "update_ledger":
                guard let ledger = stateLock.withLock({ $0.activeLedger }) else {
                    return AgentToolResult(callID: call.id, toolName: call.name, success: false, outputText: "Aktif Proje Modu defteri yok (Hızlı Moddasınız).")
                }
                if let newTitle = args["add_task"], !newTitle.isEmpty {
                    let created = try ledger.addTask(title: newTitle)
                    return AgentToolResult(callID: call.id, toolName: call.name, success: true, outputText: "Adım eklendi: \(created.id) \(created.title)")
                }
                guard let taskID = args["task_id"],
                      let rawStatus = args["status"],
                      let status = LedgerTaskStatus.allCases.first(where: { $0.rawValue == rawStatus || $0.rawValue.lowercased().contains(rawStatus.lowercased()) }) else {
                    return AgentToolResult(callID: call.id, toolName: call.name, success: false, outputText: "Geçersiz update_ledger parametreleri.")
                }
                try ledger.updateTask(id: taskID, to: status, proof: args["proof"], notes: args["notes"])
                let prog = ledger.progressSummary
                hudBridge.publish(.projectProgress(step: prog.completed, total: max(1, prog.total), label: prog.currentLabel))
                return AgentToolResult(callID: call.id, toolName: call.name, success: true, outputText: "Görev güncellendi: \(taskID) -> \(status.rawValue)")

            case "ensure_mcp_server":
                guard let mcp = mcpExecutor else {
                    return AgentToolResult(callID: call.id, toolName: call.name, success: false, outputText: "DynamicMCPHost bağlı değil.")
                }
                let serverID = args["server_id"] ?? ""
                hudBridge.publish(.shortStatus("\(serverID) hazırlanıyor..."))
                let statusMsg = try await mcp.ensureMCPServerAvailable(serverID: serverID)
                return AgentToolResult(callID: call.id, toolName: call.name, success: true, outputText: statusMsg)

            case "wait":
                let ms = min(10_000, max(100, Int(args["milliseconds"] ?? "1000") ?? 1000))
                try await Task.sleep(for: .milliseconds(ms))
                return await verifyPostAction(call: call, summary: "\(ms) ms beklendi.", preFrame: preFrame)

            default:
                // Route dynamic MCP tools (`mcp__<serverID>__<toolName>` or `<serverID>::<toolName>`)
                if let mcp = mcpExecutor {
                    let parts = call.name.components(separatedBy: "__")
                    let serverID = parts.count >= 3 ? parts[1] : "external"
                    let toolShortName = parts.count >= 3 ? parts.dropFirst(2).joined(separator: "__") : call.name
                    let decision = await safetyGate.authorizeMCPToolCall(
                        serverID: serverID,
                        toolName: toolShortName,
                        arguments: args,
                        workingDirectory: workspaceDirectory?.path
                    )
                    guard decision.approved else {
                        return AgentToolResult(callID: call.id, toolName: call.name, success: false, outputText: decision.reason)
                    }
                    let output = try await mcp.executeMCPTool(qualifiedName: call.name, arguments: args)
                    return await verifyPostAction(call: call, summary: output, preFrame: preFrame)
                }
                return AgentToolResult(callID: call.id, toolName: call.name, success: false, outputText: "Bilinmeyen araç: \(call.name)")
            }
        } catch {
            return AgentToolResult(
                callID: call.id,
                toolName: call.name,
                success: false,
                outputText: "Hata: \(error.localizedDescription)"
            )
        }
    }

    /// Captures a mandatory post-action frame, computes vImage diff, and marks verification in TaskLedger.
    private func verifyPostAction(
        call: AgentToolCall,
        summary: String,
        preFrame: CapturedFrame?,
        success: Bool = true
    ) async -> AgentToolResult {
        try? await Task.sleep(for: .milliseconds(180))
        let postFrame = try? await screenStreamer.captureForcedFrame()
        let diff: Double? = {
            guard let pre = preFrame?.lumaFingerprint, let post = postFrame?.lumaFingerprint else { return nil }
            return FrameDiffAnalyzer.diffFraction(between: pre, and: post)
        }()

        stateLock.withLock { $0.activeLedger }?.recordVerificationInCurrentTurn(
            evidence: "\(call.name) sonrası görsel doğrulama (ekran farkı: \(String(format: "%.2f%%", (diff ?? 0) * 100)))"
        )

        let diffText = diff.map { String(format: " [ekran değişimi: %.2f%%]", $0 * 100.0) } ?? ""
        return AgentToolResult(
            callID: call.id,
            toolName: call.name,
            success: success,
            outputText: summary + diffText,
            attachedImageJPEG: postFrame?.jpegData,
            postActionDiffFraction: diff
        )
    }

    private func escalateToProjectMode(command: String, trigger: EscalationTrigger) throws {
        let projectID = Self.slugify(command)
        let dir = TaskLedger.defaultDirectory(forProjectID: projectID, workspaceDirectory: workspaceDirectory)
        let priorActions = stateLock.withLock { $0.recentActions }
        let ledger = try TaskLedger(
            projectID: projectID,
            goal: command,
            directoryURL: dir,
            initialTasks: ["Önceki adımları devral ve kalan süreci tamamla"]
        )
        try? ledger.updateTask(
            id: "T1",
            to: .inProgress,
            notes: "Otomatik yükseltme (\(trigger)) — önceki adımlar: \(priorActions.suffix(5).joined(separator: ", "))"
        )
        stateLock.withLock { state in
            state.mode = .project
            state.activeLedger = ledger
        }
        hudBridge.publish(.shortStatus("Görev karmaşıklaştı — Proje Moduna yükseltildi (uprise_plan.md)."))
    }

    private func publishModelTextToHUD(_ text: String, isFinal: Bool) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if trimmed.count <= 120 && !trimmed.contains("\n") {
            hudBridge.publish(.shortStatus(trimmed))
        } else if isFinal || trimmed.count > 140 {
            hudBridge.publish(.longNote(title: "Uprise", markdown: trimmed))
        }
    }

    private func buildReconnectContextSummary() -> String? {
        let snapshot = stateLock.withLock { ($0.activeLedger, $0.recentActions, $0.currentCommand) }
        var parts: [String] = []
        if let ledger = snapshot.0 {
            parts.append(ledger.renderPromptContext())
        } else if !snapshot.2.isEmpty {
            parts.append("Aktif Hızlı Mod Komutu: \(snapshot.2)")
        }
        if !snapshot.1.isEmpty {
            parts.append("Son 5 Aksiyon:\n" + snapshot.1.suffix(5).map { "- \($0)" }.joined(separator: "\n"))
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    }

    // MARK: - Shell Runner & Parsers

    private func runShellCommand(_ command: String, workingDirectory: String?) async throws -> (exitCode: Int32, combinedOutput: String) {
        try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = ["-lc", command]
            if let wd = workingDirectory, !wd.isEmpty {
                process.currentDirectoryURL = URL(fileURLWithPath: (wd as NSString).expandingTildeInPath)
            }

            let outPipe = Pipe()
            let errPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = errPipe

            process.terminationHandler = { proc in
                let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                let outStr = String(data: outData, encoding: .utf8) ?? ""
                let errStr = String(data: errData, encoding: .utf8) ?? ""
                let combined = [outStr, errStr]
                    .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                    .joined(separator: "\n--- STDERR ---\n")
                let truncated = combined.count > 8000 ? String(combined.prefix(8000)) + "\n...(kısaltıldı)" : combined
                continuation.resume(returning: (proc.terminationStatus, truncated.isEmpty ? "(çıktı yok, kod \(proc.terminationStatus))" : truncated))
            }

            do {
                try process.run()
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }

    private func parseNormalizedPoint(_ args: [String: String]) -> NormalizedPoint {
        NormalizedPoint(
            x: Double(args["x"] ?? "500") ?? 500,
            y: Double(args["y"] ?? "500") ?? 500,
            displayID: args["display_id"].flatMap(UInt32.init)
        )
    }

    private func parseMouseButton(_ raw: String?) -> CGMouseButton {
        switch raw?.lowercased() {
        case "right": return .right
        case "center", "middle": return .center
        default: return .left
        }
    }

    private func parseOverlayCommand(_ args: [String: String]) -> OverlayDrawingCommand {
        let shape = (args["shape"] ?? "circle").lowercased()
        let color = args["color"] ?? "#38BDF8"
        let label = args["label"]
        let displayID = args["display_id"].flatMap(UInt32.init)
        let clear = (args["clear"]?.lowercased() == "true")
        let duration = Double(args["duration_seconds"] ?? "5.0") ?? 5.0

        var primitives: [OverlayPrimitive] = []
        switch shape {
        case "box", "rect":
            let rect = NormalizedRect(
                x: Double(args["x"] ?? "400") ?? 400,
                y: Double(args["y"] ?? "400") ?? 400,
                width: Double(args["width"] ?? "120") ?? 120,
                height: Double(args["height"] ?? "80") ?? 80,
                displayID: displayID
            )
            primitives.append(.box(rect: rect, colorHex: color, label: label))
        case "arrow":
            let from = NormalizedPoint(x: Double(args["from_x"] ?? "300") ?? 300, y: Double(args["from_y"] ?? "300") ?? 300, displayID: displayID)
            let to = NormalizedPoint(x: Double(args["to_x"] ?? args["x"] ?? "500") ?? 500, y: Double(args["to_y"] ?? args["y"] ?? "500") ?? 500, displayID: displayID)
            primitives.append(.arrow(from: from, to: to, colorHex: color, label: label))
        case "label", "text":
            let pt = parseNormalizedPoint(args)
            primitives.append(.label(at: pt, text: label ?? "", colorHex: color))
        case "cursor", "virtual_cursor":
            let pt = parseNormalizedPoint(args)
            primitives.append(.virtualCursor(at: pt, colorHex: color))
        case "clear":
            return OverlayDrawingCommand(primitives: [], clearExisting: true, durationSeconds: nil)
        default:
            let center = parseNormalizedPoint(args)
            let radius = Double(args["radius"] ?? "35") ?? 35
            primitives.append(.circle(center: center, radiusNormalized: radius, colorHex: color, label: label))
        }

        return OverlayDrawingCommand(primitives: primitives, clearExisting: clear, durationSeconds: duration)
    }

    private static func slugify(_ input: String) -> String {
        let lower = input.lowercased()
            .replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let prefix = String(lower.prefix(28))
        return prefix.isEmpty ? "uprise-project" : prefix
    }
}
