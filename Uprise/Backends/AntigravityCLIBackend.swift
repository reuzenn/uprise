import AppKit
import Darwin
import Foundation
import os
#if canImport(AgentCore)
import AgentCore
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

/// Selectable AI backend modes in Uprise:
/// 1. `antigravityPro`: Connects directly to the signed-in local Antigravity CLI (`~/.gemini/bin/agy`) — ZERO API KEY REQUIRED!
/// 2. `antigravityAppRelay`: Voice/text dictation bridge sending prompts directly into the open Antigravity or Antigravity IDE app — ZERO API KEY REQUIRED!
/// 3. `geminiLiveAPI`: Optional direct Gemini Multimodal Live WebSocket API (requires `GEMINI_API_KEY`).
public enum AIBackendMode: String, Codable, Sendable, CaseIterable {
    case antigravityPro = "Antigravity Pro (API Anahtarsız)"
    case antigravityAppRelay = "Antigravity App / IDE'ye Aktar"
    case geminiLiveAPI = "Gemini Live API (Opsiyonel Key)"

    public var requiresAPIKey: Bool {
        self == .geminiLiveAPI
    }
}

/// Target desktop application when using direct Voice → App/IDE relay.
public enum AntigravityDesktopTarget: String, Codable, Sendable, CaseIterable {
    case antigravityApp = "Antigravity"
    case antigravityIDE = "Antigravity IDE"

    public var appPaths: [String] {
        switch self {
        case .antigravityApp:
            return ["/Applications/Antigravity.app"]
        case .antigravityIDE:
            return ["/Applications/Antigravity IDE.app"]
        }
    }
}

/// Detected local Antigravity installation status on this Mac.
public struct LocalAntigravityStatus: Sendable, Equatable {
    public let cliPath: String?
    public let hasAntigravityApp: Bool
    public let hasAntigravityIDE: Bool
    public let isUpriseMCPRegistered: Bool

    public init(
        cliPath: String?,
        hasAntigravityApp: Bool,
        hasAntigravityIDE: Bool,
        isUpriseMCPRegistered: Bool
    ) {
        self.cliPath = cliPath
        self.hasAntigravityApp = hasAntigravityApp
        self.hasAntigravityIDE = hasAntigravityIDE
        self.isUpriseMCPRegistered = isUpriseMCPRegistered
    }

    public var isAvailable: Bool {
        cliPath != nil || hasAntigravityApp || hasAntigravityIDE
    }
}

/// Parsed NDJSON event emitted by `agy -p ... --output-format stream-json`.
public enum AntigravityStreamEvent: Sendable, Equatable {
    case initialized(conversationID: String, model: String?)
    case statusUpdate(String)
    case textDelta(String)
    case completed(conversationID: String, response: String)
    case failed(String)
}

public enum AntigravityBridgeError: Error, LocalizedError, Sendable {
    case cliNotFound
    case launchFailed(String)
    case commandFailed(String)

    public var errorDescription: String? {
        switch self {
        case .cliNotFound:
            return "Yerel Antigravity CLI (~/.gemini/bin/agy) bulunamadı."
        case .launchFailed(let msg):
            return "Antigravity CLI başlatılamadı: \(msg)"
        case .commandFailed(let msg):
            return "Antigravity yanıt hatası: \(msg)"
        }
    }
}

/// Zero-API-key bridge connecting Uprise directly to the user's signed-in local Antigravity Pro account
/// (`~/.gemini/bin/agy`), Antigravity App, or Antigravity IDE.
///
/// Architecture:
/// Maintains ONE warm persistent `agy --input-format stream-json --output-format stream-json` worker process,
/// eliminating the ~14–18s cold-boot & MCP-startup overhead on every turn, preventing duplicate concurrent
/// processes from fighting over mouse/keyboard, and guaranteeing zero orphan processes on app exit.
public final class AntigravityBridgeClient: @unchecked Sendable {
    public static let fastQuickModeModel = "Gemini Helium (Low)"

    public static let presetModels: [String] = [
        "Gemini Neon (Low)",
        "Gemini Neon (Medium)",
        "Gemini Neon (High)",
        "Gemini Neon (XHigh)",
        "Gemini Helium (Low)",
        "Gemini Helium (Medium)",
        "Gemini Helium (High)",
        "Gemini Helium (XHigh)",
        "Gemini Carbon (Low)",
        "Gemini Carbon (Medium)",
        "Gemini Carbon (High)",
        "Gemini Hydrogen (Low)",
        "Gemini Hydrogen (Medium)",
        "Gemini Hydrogen (High)",
        "Orchestrator (Neon)",
        "Orchestrator (Carbon)",
        "Claude Sonnet 5.5 (High)",
        "Claude Opus 5.5 (High)",
        "Varsayılan (Antigravity Pro)"
    ]

    private struct WorkerKey: Equatable, Sendable {
        let model: String
        let profile: ExecutionProfile
        let workspaceDirectory: String
    }

    private final class ActiveTurn: @unchecked Sendable {
        let id = UUID()
        var continuation: CheckedContinuation<String, Error>?
        var streamedText: String = ""
        var lastEmittedStatus: String = ""
        let onInitialized: (@Sendable (String?) -> Void)?
        let onStatusUpdate: (@Sendable (String) -> Void)?
        let onTextDelta: @Sendable (String) -> Void

        init(
            continuation: CheckedContinuation<String, Error>,
            onInitialized: (@Sendable (String?) -> Void)?,
            onStatusUpdate: (@Sendable (String) -> Void)?,
            onTextDelta: @escaping @Sendable (String) -> Void
        ) {
            self.continuation = continuation
            self.onInitialized = onInitialized
            self.onStatusUpdate = onStatusUpdate
            self.onTextDelta = onTextDelta
        }
    }

    private final class PersistentWorker: @unchecked Sendable {
        let id = UUID()
        let key: WorkerKey
        let process: Process
        let stdinPipe: Pipe
        let stdoutPipe: Pipe
        let stderrPipe: Pipe
        var buffer = Data()
        var isInitialized: Bool = false
        var sentSchemaPreamble: Bool = false
        var actualModel: String?
        var conversationID: String?
        var activeTurn: ActiveTurn?

        init(
            key: WorkerKey,
            process: Process,
            stdinPipe: Pipe,
            stdoutPipe: Pipe,
            stderrPipe: Pipe
        ) {
            self.key = key
            self.process = process
            self.stdinPipe = stdinPipe
            self.stdoutPipe = stdoutPipe
            self.stderrPipe = stderrPipe
        }
    }

    private struct SharedState: @unchecked Sendable {
        var activeConversationID: String?
        var preferredModel: String = "Gemini Neon (Low)"
        var worker: PersistentWorker?
        var cancelledPIDs: Set<Int32> = []
    }

    private let lock = OSAllocatedUnfairLock(initialState: SharedState())

    public init() {}

    deinit {
        shutdown()
    }

    /// Pre-warms a persistent `agy --input-format stream-json` worker in the background so user commands
    /// dispatch in ~40 ms with zero cold-boot delay.
    public func warmUpPersistentSession(
        profile: ExecutionProfile,
        workspaceDirectory: String? = nil,
        overrideModel: String? = nil
    ) {
        guard let cliPath = Self.locateAntigravityCLI() else { return }
        let selectedModel = overrideModel ?? lock.withLock { $0.preferredModel }
        let targetKey = WorkerKey(
            model: selectedModel,
            profile: profile,
            workspaceDirectory: workspaceDirectory ?? ""
        )

        let existingToKill: PersistentWorker? = lock.withLock { state in
            if let current = state.worker {
                // If already running with same configuration (idle or busy), keep it alive.
                if current.key == targetKey && current.process.isRunning {
                    return nil
                }
                // Do not disrupt an in-flight turn during passive warmup.
                if current.activeTurn != nil {
                    return nil
                }
                state.worker = nil
                state.cancelledPIDs.insert(current.process.processIdentifier)
                return current
            }
            return nil
        }

        if let old = existingToKill {
            terminateWorkerProcess(old)
        }

        let needsSpawn = lock.withLock { state -> Bool in
            guard let w = state.worker else { return true }
            return !w.process.isRunning
        }
        guard needsSpawn else { return }

        if let worker = try? createAndStartWorker(key: targetKey, cliPath: cliPath) {
            let displaced = lock.withLock { state -> PersistentWorker? in
                if let current = state.worker, current.process.isRunning {
                    state.cancelledPIDs.insert(worker.process.processIdentifier)
                    return worker
                }
                state.worker = worker
                return nil
            }
            if let displaced {
                terminateWorkerProcess(displaced)
            }
        }
    }

    /// Kept for compatibility; pre-warms the shared server only when needed.
    public static func warmUpSharedServer() async {
        // Persistent stream-json workers carry their own warm embedded server and do not require `agy server`.
    }

    public func setPreferredModel(_ model: String) {
        let oldIdleWorker = lock.withLock { state -> PersistentWorker? in
            let changed = state.preferredModel != model
            state.preferredModel = model
            guard changed, let current = state.worker, current.activeTurn == nil else {
                return nil
            }
            state.worker = nil
            state.cancelledPIDs.insert(current.process.processIdentifier)
            return current
        }
        if let oldIdleWorker {
            terminateWorkerProcess(oldIdleWorker)
        }
    }

    public func resetConversation() {
        let oldWorker = lock.withLock { state -> (PersistentWorker?, ActiveTurn?) in
            state.activeConversationID = nil
            let w = state.worker
            state.worker = nil
            let turn = w?.activeTurn
            w?.activeTurn = nil
            if let w {
                state.cancelledPIDs.insert(w.process.processIdentifier)
            }
            return (w, turn)
        }
        if let cont = oldWorker.1?.continuation {
            oldWorker.1?.continuation = nil
            cont.resume(throwing: CancellationError())
        }
        if let w = oldWorker.0 {
            terminateWorkerProcess(w)
        }
    }

    public var currentConversationID: String? {
        lock.withLock { $0.activeConversationID }
    }

    /// Terminates any in-flight Antigravity CLI turn immediately (called on Double-Esc Kill Switch or new prompt).
    public func cancelRunningTurn() {
        let tornDown = lock.withLock { state -> (PersistentWorker?, ActiveTurn?) in
            guard let w = state.worker, let turn = w.activeTurn else {
                return (nil, nil)
            }
            w.activeTurn = nil
            state.worker = nil
            state.cancelledPIDs.insert(w.process.processIdentifier)
            return (w, turn)
        }
        if let cont = tornDown.1?.continuation {
            tornDown.1?.continuation = nil
            cont.resume(throwing: CancellationError())
        }
        if let w = tornDown.0 {
            terminateWorkerProcess(w)
        }
    }

    /// Synchronously tears down any warm or active `agy` worker and its child `Uprise --mcp-stdio` process.
    /// Safe to invoke from `applicationWillTerminate`.
    public func shutdown() {
        let tornDown = lock.withLock { state -> (PersistentWorker?, ActiveTurn?) in
            let w = state.worker
            state.worker = nil
            let turn = w?.activeTurn
            w?.activeTurn = nil
            if let w {
                state.cancelledPIDs.insert(w.process.processIdentifier)
            }
            return (w, turn)
        }
        if let cont = tornDown.1?.continuation {
            tornDown.1?.continuation = nil
            cont.resume(throwing: CancellationError())
        }
        if let w = tornDown.0 {
            terminateWorkerProcess(w)
        }
    }

    /// Locates the official Antigravity CLI (`~/.gemini/bin/agy` or on `PATH`).
    public static func locateAntigravityCLI() -> String? {
        let home = NSHomeDirectory()
        let candidates = [
            "\(home)/.gemini/bin/agy",
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy"
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        if let found = DynamicMCPHost.resolveExecutablePath("agy") {
            return found
        }
        return nil
    }

    /// Inspects installed Antigravity App, Antigravity IDE, CLI, and whether Uprise MCP is registered.
    public static func detectInstallation() async -> LocalAntigravityStatus {
        let fm = FileManager.default
        let cliPath = locateAntigravityCLI()
        let hasApp = fm.fileExists(atPath: "/Applications/Antigravity.app")
        let hasIDE = fm.fileExists(atPath: "/Applications/Antigravity IDE.app")

        var mcpRegistered = false
        if let cliPath {
            let output = (try? await runSimpleCLI(executable: cliPath, arguments: ["mcp", "list"])) ?? ""
            mcpRegistered = output
                .split(whereSeparator: \.isNewline)
                .contains { $0.trimmingCharacters(in: .whitespaces).hasPrefix("uprise ") || $0.trimmingCharacters(in: .whitespaces).hasPrefix("uprise\t") }
        }

        return LocalAntigravityStatus(
            cliPath: cliPath,
            hasAntigravityApp: hasApp,
            hasAntigravityIDE: hasIDE,
            isUpriseMCPRegistered: mcpRegistered
        )
    }

    /// Registers Uprise (`--mcp-stdio`) inside Antigravity via the official `agy mcp add` command.
    public static func registerUpriseAsMCPServer(executablePath: String) async throws -> String {
        guard let cliPath = locateAntigravityCLI() else {
            throw AntigravityBridgeError.cliNotFound
        }
        let output = try await runSimpleCLI(
            executable: cliPath,
            arguments: ["mcp", "add", "uprise", "--", executablePath, "--mcp-stdio"]
        )
        return output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Uprise, Antigravity MCP sunucusu olarak bağlandı."
            : output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Encodes a user turn payload for `agy --input-format stream-json`.
    public static func encodeStreamUserMessage(_ content: String) -> Data? {
        let obj: [String: Any] = [
            "event": "user",
            "message": [
                "content": content
            ]
        ]
        guard var data = try? JSONSerialization.data(withJSONObject: obj) else {
            return nil
        }
        data.append(0x0A)
        return data
    }

    /// Executes a user voice or text prompt on the persistent warm Antigravity Pro worker — ZERO API KEY REQUIRED!
    /// Strictly serialized: guarantees at most ONE `agy` turn runs at a time, eliminating concurrent conflicts.
    public func runPrompt(
        _ prompt: String,
        profile: ExecutionProfile,
        overrideModel: String? = nil,
        workspaceDirectory: String? = nil,
        screenshotPath: String? = nil,
        accessibilitySummary: String? = nil,
        liveVisionMap: String? = nil,
        onInitialized: (@Sendable (String?) -> Void)? = nil,
        onStatusUpdate: (@Sendable (String) -> Void)? = nil,
        onTextDelta: @escaping @Sendable (String) -> Void
    ) async throws -> String {
        guard let cliPath = Self.locateAntigravityCLI() else {
            throw AntigravityBridgeError.cliNotFound
        }

        let preferredModel = lock.withLock { $0.preferredModel }
        let selectedModel = overrideModel ?? preferredModel
        let targetKey = WorkerKey(
            model: selectedModel,
            profile: profile,
            workspaceDirectory: workspaceDirectory ?? ""
        )

        func buildWirePayload(includeSchemas: Bool) -> Data? {
            let text = Self.composeContextPrompt(
                userPrompt: prompt,
                screenshotPath: screenshotPath,
                accessibilitySummary: accessibilitySummary,
                liveVisionMap: liveVisionMap,
                includeInlineMCPSchemas: includeSchemas
            )
            return Self.encodeStreamUserMessage(text)
        }

        return try await withCheckedThrowingContinuation { continuation in
            let turn = ActiveTurn(
                continuation: continuation,
                onInitialized: onInitialized,
                onStatusUpdate: onStatusUpdate,
                onTextDelta: onTextDelta
            )

            // Step 1: Decide whether to reuse the warm idle worker or tear down & launch a fresh one.
            let prep = lock.withLock { state -> (
                reusable: PersistentWorker?,
                toKill: PersistentWorker?,
                cancelledTurn: ActiveTurn?,
                alreadyInitModel: String?,
                needsSchemas: Bool
            ) in
                if let current = state.worker {
                    if current.key == targetKey && current.process.isRunning && current.activeTurn == nil {
                        current.activeTurn = turn
                        let needs = !current.sentSchemaPreamble
                        current.sentSchemaPreamble = true
                        return (current, nil, nil, current.isInitialized ? current.actualModel : nil, needs)
                    }
                    // Either config changed, process died, or a previous turn is still active -> replace cleanly.
                    let oldTurn = current.activeTurn
                    current.activeTurn = nil
                    state.worker = nil
                    state.cancelledPIDs.insert(current.process.processIdentifier)
                    return (nil, current, oldTurn, nil, true)
                }
                return (nil, nil, nil, nil, true)
            }

            if let oldCont = prep.cancelledTurn?.continuation {
                prep.cancelledTurn?.continuation = nil
                oldCont.resume(throwing: CancellationError())
            }
            if let oldWorker = prep.toKill {
                terminateWorkerProcess(oldWorker)
            }

            // Fast path: write straight into already-warm idle worker (~0.04s dispatch!).
            if let warmWorker = prep.reusable {
                if let knownModel = prep.alreadyInitModel {
                    onInitialized?(knownModel)
                }
                if let payloadData = buildWirePayload(includeSchemas: prep.needsSchemas) {
                    do {
                        try warmWorker.stdinPipe.fileHandleForWriting.write(contentsOf: payloadData)
                        return
                    } catch {
                        // Pipe broke just before write — tear down and fall through to spawn a clean worker.
                        lock.withLock { state in
                            if state.worker === warmWorker {
                                warmWorker.activeTurn = nil
                                state.worker = nil
                            }
                            state.cancelledPIDs.insert(warmWorker.process.processIdentifier)
                        }
                        terminateWorkerProcess(warmWorker)
                    }
                }
            }

            // Cold/fresh path: start a brand-new persistent worker and dispatch immediately with inline MCP schemas.
            do {
                guard let payloadData = buildWirePayload(includeSchemas: true) else {
                    throw AntigravityBridgeError.launchFailed("Mesaj JSON olarak kodlanamadı.")
                }
                let freshWorker = try createAndStartWorker(key: targetKey, cliPath: cliPath)
                let replaced = lock.withLock { state -> (PersistentWorker?, ActiveTurn?) in
                    let prev = state.worker
                    let prevTurn = prev?.activeTurn
                    prev?.activeTurn = nil
                    if let prev {
                        state.cancelledPIDs.insert(prev.process.processIdentifier)
                    }
                    freshWorker.sentSchemaPreamble = true
                    freshWorker.activeTurn = turn
                    state.worker = freshWorker
                    return (prev, prevTurn)
                }
                if let prevCont = replaced.1?.continuation {
                    replaced.1?.continuation = nil
                    prevCont.resume(throwing: CancellationError())
                }
                if let prevWorker = replaced.0 {
                    terminateWorkerProcess(prevWorker)
                }

                try freshWorker.stdinPipe.fileHandleForWriting.write(contentsOf: payloadData)
            } catch {
                let failedTurn = lock.withLock { state -> ActiveTurn? in
                    if state.worker?.activeTurn === turn {
                        let w = state.worker
                        w?.activeTurn = nil
                        state.worker = nil
                        if let w {
                            state.cancelledPIDs.insert(w.process.processIdentifier)
                            terminateWorkerProcess(w)
                        }
                    }
                    return turn
                }
                if let cont = failedTurn?.continuation {
                    failedTurn?.continuation = nil
                    cont.resume(throwing: AntigravityBridgeError.launchFailed(error.localizedDescription))
                }
            }
        }
    }

    /// Direct Voice/Text → Antigravity App or Antigravity IDE GUI relay (zero API key):
    /// Brings the chosen local Antigravity app to the front, pastes the prompt cleanly preserving clipboard, and submits with Return.
    public static func relayPromptToDesktopApp(
        _ prompt: String,
        target: AntigravityDesktopTarget,
        systemNavigator: SystemNavigator,
        inputSynthesizer: InputSynthesizer
    ) async throws -> String {
        let outcome = await systemNavigator.openApplication(nameOrBundleID: target.rawValue)
        guard outcome.success else {
            throw AntigravityBridgeError.launchFailed(outcome.message)
        }
        try await Task.sleep(for: .milliseconds(320))
        try await inputSynthesizer.typeText(prompt, expectedBundleID: outcome.bundleIdentifier)
        try await Task.sleep(for: .milliseconds(100))
        try await inputSynthesizer.pressShortcut(key: "return", expectedBundleID: outcome.bundleIdentifier)
        return "\(target.rawValue) penceresine aktarıldı."
    }

    /// Parses one NDJSON line from `agy --output-format stream-json`.
    public static func parseStreamJSONLine(_ lineData: Data) -> AntigravityStreamEvent? {
        guard let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
              let eventType = json["event"] as? String else {
            return nil
        }

        switch eventType {
        case "init":
            let cid = (json["conversation_id"] as? String) ?? ""
            let initObj = json["init"] as? [String: Any]
            let model = initObj?["model"] as? String
            return .initialized(conversationID: cid, model: model)

        case "step_update":
            guard let update = json["step_update"] as? [String: Any] else { return nil }
            if let delta = update["text_delta"] as? String, !delta.isEmpty {
                return .textDelta(delta)
            }
            let stateStr = (update["state"] as? String)?.uppercased() ?? "ACTIVE"
            let stepType = (update["step_type"] as? String) ?? ""
            let toolName = (update["tool_name"] as? String) ?? ""

            if stateStr == "DONE" {
                // Immediately clear "Araç çalışıyor..." once the tool itself finishes so HUD never looks stuck!
                if !toolName.isEmpty || stepType.contains("tool") || stepType.contains("mcp") {
                    return .statusUpdate("Yanıt hazırlanıyor...")
                }
                return nil
            }

            if !toolName.isEmpty {
                return .statusUpdate(Self.friendlyToolLabel(toolName))
            }
            if stepType.contains("tool") || stepType.contains("mcp") || stepType.contains("command") {
                return .statusUpdate("Araç çalışıyor...")
            }
            if stepType.contains("think") {
                return .statusUpdate("Düşünüyor...")
            }
            return nil

        case "result":
            guard let res = json["result"] as? [String: Any] else { return nil }
            let cid = (res["conversation_id"] as? String) ?? ""
            let status = (res["status"] as? String)?.uppercased() ?? "SUCCESS"
            if status == "ERROR" {
                let err = (res["error"] as? String) ?? "Antigravity hatası"
                return .failed(err)
            }
            let response = (res["response"] as? String) ?? ""
            return .completed(conversationID: cid, response: response)

        default:
            return nil
        }
    }

    /// Composes a token-efficient context block carrying the continuously updated Apple Vision live screen map;
    /// on Turn 1 of a persistent worker session, embeds exact inline `uprise` MCP schemas so the model skips
    /// both `read_file(*.json)` AND `read_file(latest_screen.jpg)` round-trips!
    public static func composeContextPrompt(
        userPrompt: String,
        screenshotPath: String?,
        accessibilitySummary: String?,
        liveVisionMap: String? = nil,
        includeInlineMCPSchemas: Bool
    ) -> String {
        var contextHints: [String] = []
        if let ax = accessibilitySummary, !ax.isEmpty {
            contextHints.append("Aktif ortam:\n\(ax.prefix(650))")
        }
        if let vision = liveVisionMap, !vision.isEmpty {
            contextHints.append(vision)
        }
        if let shot = screenshotPath, !shot.isEmpty {
            contextHints.append("Görsel yedek (sadece metinsiz ikon/3D lazımsa oku): \(shot)")
        }

        var rules = """
        [CANLI HIZ & HASSASİYET]
        - `Canlı Ekran Öğeleri` Apple Vision tarafından canlı güncellendi; hedef düğme/kutu listede varsa `read_file(latest_screen.jpg)` veya `uprise_capture_screen` ÇAĞIRMA! Doğrudan ilk turda `uprise_run_actions` (`click` veya `click_text`) ile tıkla.
        - TÜM (x,y) koordinatları 0..1000 normalize uzaydadır (piksel değil!). Arka plandaki/odaksız penceredeki metin kutusuna yazacaksan aynı (x,y)'ye 150ms arayla 2 kez `click` + `type_text(press_enter:true)` ver (`capture_after:false`).
        - İş bittiğinde ekranı tekrar okumadan hemen 1 kısa Türkçe cümleyle bitir.
        """

        if includeInlineMCPSchemas {
            rules += """

            [Uprise MCP Şemaları — *.json okuma, doğrudan `call_mcp_tool(ServerName="uprise")` çağır]
            - uprise_run_actions: {"actions_json":"[{\\"action\\":\\"click\\",\\"x\\":871,\\"y\\":834},{\\"action\\":\\"wait\\",\\"ms\\":150},{\\"action\\":\\"type_text\\",\\"text\\":\\"...\\",\\"press_enter\\":true}]","capture_after":false}
              (action türleri: open_app{name}, open_url{url,browser?}, click{x,y,button?,click_count?}, click_text{text,button?,click_count?}, type_text{text,press_enter?}, press_shortcut{key,modifiers?}, switch_desktop{direction,count?}, wait{ms})
            - uprise_click: {"x":0..1000,"y":0..1000,"button":"left","click_count":1,"capture_after":false}
            - uprise_type_text: {"text":"...","press_enter":true,"capture_after":false}
            - uprise_press_shortcut: {"key":"q","modifiers":"cmd","capture_after":false}
            - uprise_open_app: {"name":"Safari","capture_after":false}
            - uprise_open_url: {"url":"https://...","browser":"Safari","capture_after":false}
            - uprise_switch_desktop: {"direction":"left|right|mission_control|desktop_1..5","count":1,"capture_after":false}
            - uprise_capture_screen: {} | uprise_zoom_region: {"x":0..1000,"y":0..1000,"width":250,"height":250}
            """
        }

        let contextSection = contextHints.isEmpty ? "" : "\n\n[Uprise Canlı Bağlam]\n\(contextHints.joined(separator: "\n"))"
        return "\(userPrompt)\(contextSection)\n\n\(rules)"
    }

    private static func friendlyToolLabel(_ toolName: String) -> String {
        let lower = toolName.lowercased()
        if lower.contains("uprise_click") { return "Fare tıklanıyor..." }
        if lower.contains("uprise_type") { return "Metin yazılıyor..." }
        if lower.contains("uprise_press_shortcut") { return "Kısayol gönderiliyor..." }
        if lower.contains("uprise_open_app") { return "Uygulama açılıyor..." }
        if lower.contains("uprise_open_url") { return "Sayfa açılıyor..." }
        if lower.contains("uprise_switch_desktop") { return "Masaüstü değiştiriliyor..." }
        if lower.contains("uprise_run_actions") { return "Aksiyonlar uygulanıyor..." }
        if lower.contains("uprise_capture_screen") || lower.contains("uprise_zoom") { return "Ekran inceleniyor..." }
        if lower.contains("uprise_overlay") { return "Ekranda işaretleniyor..." }
        if lower.contains("read_file") { return "Ekran / dosya okunuyor..." }
        if lower.contains("run_command") { return "Komut çalıştırılıyor..." }
        if lower.contains("call_mcp_tool") { return "MCP aracı çalışıyor..." }
        return "\(toolName)..."
    }

    // MARK: - Persistent Worker Lifecycle

    private func createAndStartWorker(key: WorkerKey, cliPath: String) throws -> PersistentWorker {
        var args: [String] = [
            "--input-format", "stream-json",
            "--output-format", "stream-json",
            "--dangerously-skip-permissions",
            "--disable-slash-commands",
            "-p", ""
        ]
        if !key.model.isEmpty && !key.model.hasPrefix("Varsayılan") {
            args.append(contentsOf: ["--model", key.model])
        }
        if key.profile == .turbo {
            args.append(contentsOf: ["--mode", "auto"])
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: cliPath)
        process.arguments = args

        // Enrich PATH so Homebrew/node/local binaries work reliably even when launched from Xcode/GUI.
        var env = ProcessInfo.processInfo.environment
        let home = NSHomeDirectory()
        let basePath = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        let extraPaths = ["\(home)/.gemini/bin", "/opt/homebrew/bin", "/usr/local/bin"]
        let mergedPath = (extraPaths + [basePath]).joined(separator: ":")
        env["PATH"] = mergedPath
        process.environment = env

        if !key.workspaceDirectory.isEmpty {
            let expanded = (key.workspaceDirectory as NSString).expandingTildeInPath
            if FileManager.default.fileExists(atPath: expanded) {
                process.currentDirectoryURL = URL(fileURLWithPath: expanded)
            }
        }

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardInput = inPipe
        process.standardOutput = outPipe
        process.standardError = errPipe

        let worker = PersistentWorker(
            key: key,
            process: process,
            stdinPipe: inPipe,
            stdoutPipe: outPipe,
            stderrPipe: errPipe
        )

        outPipe.fileHandleForReading.readabilityHandler = { [weak self, weak worker] handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            guard let self, let worker else { return }
            self.handleWorkerStdoutChunk(chunk, from: worker)
        }

        process.terminationHandler = { [weak self, weak worker] proc in
            outPipe.fileHandleForReading.readabilityHandler = nil
            guard let self, let worker else { return }
            self.handleWorkerTerminated(worker: worker, process: proc)
        }

        try process.run()
        return worker
    }

    private func handleWorkerStdoutChunk(_ chunk: Data, from worker: PersistentWorker) {
        let lines = lock.withLock { _ -> [Data] in
            worker.buffer.append(chunk)
            var extracted: [Data] = []
            while let nl = worker.buffer.firstIndex(of: 0x0A) {
                let line = Data(worker.buffer[..<nl])
                worker.buffer.removeSubrange(...nl)
                if !line.isEmpty { extracted.append(line) }
            }
            return extracted
        }

        for line in lines {
            guard let event = Self.parseStreamJSONLine(line) else { continue }
            switch event {
            case .initialized(let cid, let actualModel):
                let callback = lock.withLock { state -> (@Sendable (String?) -> Void)? in
                    worker.isInitialized = true
                    worker.actualModel = actualModel
                    if !cid.isEmpty {
                        worker.conversationID = cid
                        state.activeConversationID = cid
                    }
                    return worker.activeTurn?.onInitialized
                }
                callback?(actualModel)

            case .statusUpdate(let status):
                let callback = lock.withLock { _ -> (@Sendable (String) -> Void)? in
                    guard let turn = worker.activeTurn, turn.lastEmittedStatus != status else {
                        return nil
                    }
                    turn.lastEmittedStatus = status
                    return turn.onStatusUpdate
                }
                callback?(status)

            case .textDelta(let delta):
                let callback = lock.withLock { _ -> (@Sendable (String) -> Void)? in
                    guard let turn = worker.activeTurn else { return nil }
                    turn.streamedText += delta
                    return turn.onTextDelta
                }
                callback?(delta)

            case .completed(let cid, let response):
                let finished = lock.withLock { state -> (CheckedContinuation<String, Error>?, String) in
                    if !cid.isEmpty {
                        worker.conversationID = cid
                        state.activeConversationID = cid
                    }
                    guard let turn = worker.activeTurn else { return (nil, "") }
                    worker.activeTurn = nil
                    let cont = turn.continuation
                    turn.continuation = nil
                    let finalText = response.isEmpty ? turn.streamedText : response
                    return (cont, finalText.isEmpty ? "Tamamlandı." : finalText)
                }
                finished.0?.resume(returning: finished.1)

            case .failed(let errMsg):
                let finished = lock.withLock { _ -> CheckedContinuation<String, Error>? in
                    guard let turn = worker.activeTurn else { return nil }
                    worker.activeTurn = nil
                    let cont = turn.continuation
                    turn.continuation = nil
                    return cont
                }
                finished?.resume(throwing: AntigravityBridgeError.commandFailed(errMsg))
            }
        }
    }

    private func handleWorkerTerminated(worker: PersistentWorker, process proc: Process) {
        let info = lock.withLock { state -> (Bool, ActiveTurn?) in
            if state.worker === worker {
                state.worker = nil
            }
            let turn = worker.activeTurn
            worker.activeTurn = nil
            let wasCancelled = state.cancelledPIDs.remove(proc.processIdentifier) != nil
            return (wasCancelled, turn)
        }

        guard let turn = info.1, let cont = turn.continuation else { return }
        turn.continuation = nil

        if info.0 || (proc.terminationReason == .uncaughtSignal && (proc.terminationStatus == SIGTERM || proc.terminationStatus == SIGKILL)) {
            cont.resume(throwing: CancellationError())
            return
        }

        let errData = worker.stderrPipe.fileHandleForReading.readDataToEndOfFile()
        let errText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !turn.streamedText.isEmpty {
            cont.resume(returning: turn.streamedText)
        } else if proc.terminationStatus != 0 {
            cont.resume(
                throwing: AntigravityBridgeError.commandFailed(
                    errText.isEmpty ? "Antigravity CLI hata kodu \(proc.terminationStatus) ile sonlandı." : errText
                )
            )
        } else {
            cont.resume(returning: "Tamamlandı.")
        }
    }

    private func terminateWorkerProcess(_ worker: PersistentWorker) {
        worker.stdoutPipe.fileHandleForReading.readabilityHandler = nil
        try? worker.stdinPipe.fileHandleForWriting.close()
        let proc = worker.process
        let pid = proc.processIdentifier
        if proc.isRunning {
            proc.terminate()
            // Ensure stubborn subprocesses cannot survive as zombies after 1.2s.
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.2) {
                if proc.isRunning && pid > 0 {
                    Darwin.kill(pid, SIGKILL)
                }
            }
        }
    }

    private static func runSimpleCLI(executable: String, arguments: [String]) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: executable)
            proc.arguments = arguments
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe

            proc.terminationHandler = { _ in
                let out = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                continuation.resume(returning: out.isEmpty ? err : out)
            }
            do {
                try proc.run()
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }
}
