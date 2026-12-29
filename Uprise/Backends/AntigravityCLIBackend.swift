import AppKit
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

    private struct SharedState: @unchecked Sendable {
        var activeConversationID: String?
        var runningProcess: Process?
        var cancelledPIDs: Set<Int32> = []
        var preferredModel: String = "Gemini Neon (Low)"
    }

    private let lock = OSAllocatedUnfairLock(initialState: SharedState())

    public init() {}

    /// Pre-warms (and updates if stale) the shared local Antigravity CLI server (`agy server start/restart`)
    /// so every turn attaches directly without cold-boot overhead.
    public static func warmUpSharedServer() async {
        guard let cliPath = locateAntigravityCLI() else { return }
        let status = (try? await runSimpleCLI(executable: cliPath, arguments: ["server", "status"])) ?? ""
        if status.contains("Update: available") {
            _ = try? await runSimpleCLI(executable: cliPath, arguments: ["server", "restart"])
        } else if !status.contains("Status: running") {
            _ = try? await runSimpleCLI(executable: cliPath, arguments: ["server", "start"])
        }
    }

    public func setPreferredModel(_ model: String) {
        lock.withLock { $0.preferredModel = model }
    }

    public func resetConversation() {
        lock.withLock { $0.activeConversationID = nil }
    }

    public var currentConversationID: String? {
        lock.withLock { $0.activeConversationID }
    }

    /// Terminates any in-flight Antigravity CLI turn cleanly (called on Double-Esc Kill Switch or new prompt).
    public func cancelRunningTurn() {
        let proc = lock.withLock { state -> Process? in
            let p = state.runningProcess
            state.runningProcess = nil
            if let p {
                state.cancelledPIDs.insert(p.processIdentifier)
            }
            return p
        }
        if let proc, proc.isRunning {
            proc.terminate()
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

    /// Registers Uprise (`--mcp-stdio`) inside Antigravity via the official `agy mcp add` command,
    /// giving Antigravity / Antigravity IDE direct access to Uprise's screen, Retina zoom, Bézier mouse, and overlay tools.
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

    /// Executes a user voice or text prompt directly on the user's signed-in Antigravity Pro account
    /// using `agy -p --output-format stream-json` — ZERO API KEY REQUIRED!
    /// Uses fast `Gemini Helium (Low)` automatically for Quick Mode requests when `overrideModel` is supplied.
    public func runPrompt(
        _ prompt: String,
        profile: ExecutionProfile,
        overrideModel: String? = nil,
        workspaceDirectory: String? = nil,
        screenshotPath: String? = nil,
        accessibilitySummary: String? = nil,
        onInitialized: (@Sendable (String?) -> Void)? = nil,
        onStatusUpdate: (@Sendable (String) -> Void)? = nil,
        onTextDelta: @escaping @Sendable (String) -> Void
    ) async throws -> String {
        guard let cliPath = Self.locateAntigravityCLI() else {
            throw AntigravityBridgeError.cliNotFound
        }

        // Compose compact, token-light context prompt for fast Time-To-First-Token.
        var fullPrompt = prompt
        var contextHints: [String] = []
        if let shot = screenshotPath, !shot.isEmpty {
            contextHints.append("Ekran: \(shot)")
        }
        if let ax = accessibilitySummary, !ax.isEmpty {
            contextHints.append("Aktif pencere:\n\(ax.prefix(500))")
        }
        if !contextHints.isEmpty {
            fullPrompt = """
            \(prompt)

            [Uprise Bağlam]
            \(contextHints.joined(separator: "\n"))
            (Kısa Türkçe yanıt ver. Hız için çoklu GUI adımlarını tek çağrıda `uprise_run_actions` ile birleştir, web siteleri için `uprise_open_url`, işlem sonrası ekran görmek için `capture_after:true` kullan.)
            """
        }

        let (convID, preferredModel) = lock.withLock { ($0.activeConversationID, $0.preferredModel) }
        let selectedModel = overrideModel ?? preferredModel

        var args: [String] = [
            "-p", fullPrompt,
            "--output-format", "stream-json",
            // Headless `-p` print mode has no interactive TTY to approve MCP tool calls (e.g. `uprise_open_app`,
            // `uprise_click`, `uprise_capture_screen`), so without this flag `agy` auto-denies every MCP call.
            // Destructive actions remain hard-blocked by Uprise's Swift DestructiveGuard + SafetyGate.
            "--dangerously-skip-permissions"
        ]
        if let convID, !convID.isEmpty {
            args.append(contentsOf: ["--conversation", convID])
        }
        if !selectedModel.isEmpty && !selectedModel.hasPrefix("Varsayılan") {
            args.append(contentsOf: ["--model", selectedModel])
        }
        if profile == .turbo {
            args.append(contentsOf: ["--mode", "auto"])
        }

        return try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: cliPath)
            process.arguments = args
            if let wd = workspaceDirectory, !wd.isEmpty {
                let expanded = (wd as NSString).expandingTildeInPath
                if FileManager.default.fileExists(atPath: expanded) {
                    process.currentDirectoryURL = URL(fileURLWithPath: expanded)
                }
            }

            let outPipe = Pipe()
            let errPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = errPipe

            let parserState = OSAllocatedUnfairLock(initialState: StreamAccumulation())

            outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let chunk = handle.availableData
                if chunk.isEmpty {
                    handle.readabilityHandler = nil
                    return
                }
                let lines = parserState.withLock { acc -> [Data] in
                    acc.buffer.append(chunk)
                    var extracted: [Data] = []
                    while let nl = acc.buffer.firstIndex(of: 0x0A) {
                        let line = Data(acc.buffer[..<nl])
                        acc.buffer.removeSubrange(...nl)
                        if !line.isEmpty { extracted.append(line) }
                    }
                    return extracted
                }

                for line in lines {
                    guard let event = Self.parseStreamJSONLine(line) else { continue }
                    switch event {
                    case .initialized(let cid, let actualModel):
                        if !cid.isEmpty {
                            self?.lock.withLock { $0.activeConversationID = cid }
                        }
                        onInitialized?(actualModel)
                    case .statusUpdate(let status):
                        onStatusUpdate?(status)
                    case .textDelta(let delta):
                        parserState.withLock { $0.streamedText += delta }
                        onTextDelta(delta)
                    case .completed(let cid, let response):
                        if !cid.isEmpty {
                            self?.lock.withLock { $0.activeConversationID = cid }
                        }
                        parserState.withLock { $0.finalResponse = response }
                    case .failed(let errMsg):
                        parserState.withLock { $0.errorMessage = errMsg }
                    }
                }
            }

            process.terminationHandler = { [weak self] proc in
                outPipe.fileHandleForReading.readabilityHandler = nil
                let wasIntentionallyCancelled = self?.lock.withLock { state -> Bool in
                    if state.runningProcess === proc {
                        state.runningProcess = nil
                    }
                    return state.cancelledPIDs.remove(proc.processIdentifier) != nil
                } ?? false

                if wasIntentionallyCancelled || (proc.terminationReason == .uncaughtSignal && proc.terminationStatus == SIGTERM) {
                    continuation.resume(throwing: CancellationError())
                    return
                }

                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                let errText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

                let summary = parserState.withLock { ($0.finalResponse, $0.streamedText, $0.errorMessage) }
                if let errMsg = summary.2, !errMsg.isEmpty {
                    continuation.resume(throwing: AntigravityBridgeError.commandFailed(errMsg))
                    return
                }

                let finalText = (summary.0?.isEmpty == false) ? summary.0! : summary.1
                if !finalText.isEmpty {
                    continuation.resume(returning: finalText)
                } else if proc.terminationStatus != 0 {
                    continuation.resume(
                        throwing: AntigravityBridgeError.commandFailed(
                            errText.isEmpty ? "Antigravity CLI hata kodu \(proc.terminationStatus) ile sonlandı." : errText
                        )
                    )
                } else {
                    continuation.resume(returning: "Tamamlandı.")
                }
            }

            lock.withLock { $0.runningProcess = process }

            do {
                try process.run()
            } catch {
                outPipe.fileHandleForReading.readabilityHandler = nil
                lock.withLock { $0.runningProcess = nil }
                continuation.resume(throwing: AntigravityBridgeError.launchFailed(error.localizedDescription))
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
            if let stepType = update["step_type"] as? String {
                if stepType.contains("tool") || stepType.contains("mcp") || stepType.contains("command") {
                    return .statusUpdate("⚡ Araç çalıştırılıyor...")
                }
                if stepType.contains("think") {
                    return .statusUpdate("⚡ Düşünüyor...")
                }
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

    private struct StreamAccumulation: Sendable {
        var buffer = Data()
        var streamedText = ""
        var finalResponse: String?
        var errorMessage: String?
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
