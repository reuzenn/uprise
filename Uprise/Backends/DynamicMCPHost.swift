import Foundation
import os
#if canImport(AgentCore)
import AgentCore
#endif

/// Entry from `Config/trusted_mcp_catalog.json`.
public struct TrustedMCPCatalogEntry: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let description: String
    public let command: String
    public let args: [String]
    public let env: [String: String]
    public let requiredBinaries: [String]
    public let installHints: [String]
    public let triggerBundleIdentifiers: [String]
    public let triggerKeywords: [String]
    public let trustedSource: String
    public let autoInstallAllowedInTurbo: Bool
}

public struct TrustedMCPCatalogFile: Codable, Sendable, Equatable {
    public let catalogVersion: String
    public let servers: [TrustedMCPCatalogEntry]
}

/// Persisted user configuration stored in `~/.uprise/mcp_servers.json`.
public struct ConfiguredMCPServer: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public var name: String
    public var command: String
    public var args: [String]
    public var env: [String: String]
    public var enabled: Bool
    public var isFromTrustedCatalog: Bool

    public init(
        id: String,
        name: String,
        command: String,
        args: [String],
        env: [String: String] = [:],
        enabled: Bool = true,
        isFromTrustedCatalog: Bool = false
    ) {
        self.id = id
        self.name = name
        self.command = command
        self.args = args
        self.env = env
        self.enabled = enabled
        self.isFromTrustedCatalog = isFromTrustedCatalog
    }
}

public struct MCPServersConfigFile: Codable, Sendable, Equatable {
    public var servers: [ConfiguredMCPServer]

    public init(servers: [ConfiguredMCPServer] = []) {
        self.servers = servers
    }
}

public struct ConnectedMCPServerInfo: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let isRunning: Bool
    public let toolCount: Int
    public let isTrustedCatalog: Bool
}

public enum DynamicMCPError: Error, LocalizedError, Sendable {
    case unknownCatalogServer(String)
    case missingRequiredBinary(binary: String, hints: [String])
    case approvalDenied(String)
    case processLaunchFailed(String)
    case rpcTimeout(String)
    case rpcFailed(String)
    case toolNotFound(String)

    public var errorDescription: String? {
        switch self {
        case .unknownCatalogServer(let id):
            return "Güvenilir MCP kataloğunda '\(id)' sunucusu bulunamadı."
        case .missingRequiredBinary(let bin, let hints):
            return "Gerekli ikili bulunamadı: '\(bin)'. Kurulum önerisi: \(hints.joined(separator: " && "))"
        case .approvalDenied(let reason):
            return "MCP işlemi kullanıcı tarafından onaylanmadı: \(reason)"
        case .processLaunchFailed(let msg):
            return "MCP alt süreci başlatılamadı: \(msg)"
        case .rpcTimeout(let method):
            return "MCP JSON-RPC yanıtı zaman aşımına uğradı (\(method))."
        case .rpcFailed(let msg):
            return "MCP JSON-RPC hatası: \(msg)"
        case .toolNotFound(let name):
            return "Bağlı MCP aracı bulunamadı: \(name)"
        }
    }
}

/// Isolated stdio JSON-RPC 2.0 client driving a single external 3rd-party MCP child process (e.g. `uvx blender-mcp`).
private final class StdioMCPChildClient: @unchecked Sendable {
    let config: ConfiguredMCPServer
    private let process: Process
    private let stdinHandle: FileHandle
    private let stdoutHandle: FileHandle
    private let stderrHandle: FileHandle

    private struct SharedState: Sendable {
        var nextRequestID: Int = 1
        var pending: [Int: CheckedContinuation<Data, Error>] = [:]
        var readBuffer = Data()
        var isTerminated = false
    }

    private let lock = OSAllocatedUnfairLock(initialState: SharedState())

    init(config: ConfiguredMCPServer) throws {
        self.config = config
        let proc = Process()

        let resolvedExec = DynamicMCPHost.resolveExecutablePath(config.command)
        if let resolvedExec {
            proc.executableURL = URL(fileURLWithPath: resolvedExec)
            proc.arguments = config.args
        } else {
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            proc.arguments = [config.command] + config.args
        }

        var mergedEnv = ProcessInfo.processInfo.environment
        let extraPaths = "/opt/homebrew/bin:/usr/local/bin:\(NSHomeDirectory())/.local/bin:\(NSHomeDirectory())/.cargo/bin"
        let currentPath = mergedEnv["PATH"] ?? "/usr/bin:/bin"
        mergedEnv["PATH"] = "\(extraPaths):\(currentPath)"
        for (k, v) in config.env {
            mergedEnv[k] = v
        }
        proc.environment = mergedEnv

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        self.process = proc
        self.stdinHandle = inPipe.fileHandleForWriting
        self.stdoutHandle = outPipe.fileHandleForReading
        self.stderrHandle = errPipe.fileHandleForReading

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                self?.failAllPending(with: DynamicMCPError.rpcFailed("MCP sunucusu bağlantıyı kapattı (\(config.id))."))
                return
            }
            self?.consumeStdoutChunk(chunk)
        }

        proc.terminationHandler = { [weak self] _ in
            self?.failAllPending(with: DynamicMCPError.rpcFailed("MCP alt süreci sonlandı (\(config.id))."))
        }

        do {
            try proc.run()
        } catch {
            outPipe.fileHandleForReading.readabilityHandler = nil
            throw DynamicMCPError.processLaunchFailed("\(config.command): \(error.localizedDescription)")
        }
    }

    var isRunning: Bool {
        process.isRunning && !lock.withLock { $0.isTerminated }
    }

    func terminate() {
        stdoutHandle.readabilityHandler = nil
        if process.isRunning {
            process.terminate()
        }
        failAllPending(with: DynamicMCPError.rpcFailed("MCP istemcisi durduruldu."))
    }

    func initializeAndDiscoverTools() async throws -> [ToolDeclaration] {
        _ = try await sendRequest(
            method: "initialize",
            params: [
                "protocolVersion": AntigravityMCPServer.protocolVersion,
                "capabilities": [:],
                "clientInfo": ["name": "Uprise", "version": "1.0.0"]
            ]
        )
        sendNotification(method: "notifications/initialized", params: [:])

        let listResult = try await sendRequest(method: "tools/list", params: [:])
        let rawTools = (listResult["tools"] as? [[String: Any]]) ?? []
        var declarations: [ToolDeclaration] = []

        for tool in rawTools {
            guard let rawName = tool["name"] as? String else { continue }
            let desc = (tool["description"] as? String) ?? "Harici MCP aracı (\(config.name))"
            var properties: [String: ToolPropertySchema] = [:]
            var required: [String] = []

            if let schema = tool["inputSchema"] as? [String: Any] {
                if let reqArr = schema["required"] as? [String] {
                    required = reqArr
                }
                if let props = schema["properties"] as? [String: [String: Any]] {
                    for (k, v) in props {
                        let pType = (v["type"] as? String) ?? "string"
                        let pDesc = (v["description"] as? String) ?? k
                        let pEnum = v["enum"] as? [String]
                        properties[k] = ToolPropertySchema(type: pType, description: pDesc, enumValues: pEnum)
                    }
                }
            }

            let qualified = "mcp__\(Self.sanitizeSegment(config.id))__\(Self.sanitizeSegment(rawName))"
            declarations.append(
                ToolDeclaration(
                    name: qualified,
                    description: "[\(config.name)] \(desc)",
                    properties: properties,
                    required: required,
                    nonBlocking: true
                )
            )
        }
        return declarations
    }

    func callTool(rawToolName: String, arguments: [String: String]) async throws -> String {
        var typedArgs: [String: Any] = [:]
        for (k, v) in arguments {
            if let data = v.data(using: .utf8),
               (v.hasPrefix("{") || v.hasPrefix("[")),
               let obj = try? JSONSerialization.jsonObject(with: data) {
                typedArgs[k] = obj
            } else if v == "true" {
                typedArgs[k] = true
            } else if v == "false" {
                typedArgs[k] = false
            } else if let intVal = Int(v) {
                typedArgs[k] = intVal
            } else if let dblVal = Double(v) {
                typedArgs[k] = dblVal
            } else {
                typedArgs[k] = v
            }
        }

        let result = try await sendRequest(
            method: "tools/call",
            params: [
                "name": rawToolName,
                "arguments": typedArgs
            ]
        )

        if let content = result["content"] as? [[String: Any]] {
            let texts = content.compactMap { $0["text"] as? String }
            if !texts.isEmpty {
                return texts.joined(separator: "\n")
            }
        }
        if let encoded = try? JSONSerialization.data(withJSONObject: result),
           let str = String(data: encoded, encoding: .utf8) {
            return str
        }
        return "MCP aracı tamamlandı."
    }

    private func sendNotification(method: String, params: [String: Any]) {
        let obj: [String: Any] = ["jsonrpc": "2.0", "method": method, "params": params]
        guard var data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        data.append(0x0A)
        try? stdinHandle.write(contentsOf: data)
    }

    private func sendRequest(method: String, params: [String: Any], timeoutSeconds: TimeInterval = 20.0) async throws -> [String: Any] {
        let reqID = lock.withLock { state -> Int in
            let id = state.nextRequestID
            state.nextRequestID += 1
            return id
        }

        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": reqID,
            "method": method,
            "params": params
        ]
        var data = try JSONSerialization.data(withJSONObject: payload)
        data.append(0x0A)

        let rawResponseData: Data = try await withCheckedThrowingContinuation { continuation in
            let writeFailed: Bool = lock.withLock { state in
                if state.isTerminated { return true }
                state.pending[reqID] = continuation
                return false
            }
            if writeFailed {
                continuation.resume(throwing: DynamicMCPError.rpcFailed("MCP istemcisi kapalı."))
                return
            }

            do {
                try stdinHandle.write(contentsOf: data)
            } catch {
                let removed = lock.withLock { $0.pending.removeValue(forKey: reqID) }
                removed?.resume(throwing: error)
                return
            }

            // Timeout guard
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(timeoutSeconds))
                guard let self else { return }
                let expired = self.lock.withLock { $0.pending.removeValue(forKey: reqID) }
                expired?.resume(throwing: DynamicMCPError.rpcTimeout(method))
            }
        }

        guard let json = try JSONSerialization.jsonObject(with: rawResponseData) as? [String: Any] else {
            return [:]
        }
        if let err = json["error"] as? [String: Any] {
            let msg = (err["message"] as? String) ?? "Bilinmeyen RPC hatası"
            throw DynamicMCPError.rpcFailed(msg)
        }
        return (json["result"] as? [String: Any]) ?? [:]
    }

    private func consumeStdoutChunk(_ chunk: Data) {
        let lines: [Data] = lock.withLock { state in
            state.readBuffer.append(chunk)
            var extracted: [Data] = []
            while let nl = state.readBuffer.firstIndex(of: 0x0A) {
                let line = Data(state.readBuffer[..<nl])
                state.readBuffer.removeSubrange(...nl)
                if !line.isEmpty {
                    extracted.append(line)
                }
            }
            return extracted
        }

        for line in lines {
            guard let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let idNum = json["id"] as? Int else {
                continue
            }
            let cont = lock.withLock { $0.pending.removeValue(forKey: idNum) }
            cont?.resume(returning: line)
        }
    }

    private func failAllPending(with error: Error) {
        let all = lock.withLock { state -> [CheckedContinuation<Data, Error>] in
            state.isTerminated = true
            let list = Array(state.pending.values)
            state.pending.removeAll()
            return list
        }
        for cont in all {
            cont.resume(throwing: error)
        }
    }

    static func sanitizeSegment(_ input: String) -> String {
        input.replacingOccurrences(of: "[^a-zA-Z0-9_]", with: "_", options: .regularExpression)
    }
}

/// Manages external 3rd-party MCP servers (e.g. Blender MCP, Xcode MCP) as isolated child processes:
/// - Persists server registry in `~/.uprise/mcp_servers.json`.
/// - Loads Trusted MCP Catalog (`Config/trusted_mcp_catalog.json`).
/// - Auto-installs & hot-reloads trusted catalog MCPs in Turbo Mode (or with confirmation in Normal Mode).
/// - ALWAYS requires explicit user confirmation for non-catalog untrusted MCP servers even in Turbo Mode.
/// - Routes every MCP tool call through `SafetyGate` (Channel 3 of the unbypassable deletion lock).
public actor DynamicMCPHost: DynamicMCPExecutor {
    public nonisolated let configFileURL: URL
    public nonisolated let catalog: [TrustedMCPCatalogEntry]
    private let safetyGate: SafetyGate

    private var configuredServers: [ConfiguredMCPServer] = []
    private var activeClients: [String: StdioMCPChildClient] = [:]
    private var toolRouteMap: [String: (serverID: String, rawToolName: String, declaration: ToolDeclaration)] = [:]
    private var hotReloadHandler: (@Sendable ([ToolDeclaration]) async -> Void)?

    public init(
        configFileURL: URL = DynamicMCPHost.defaultConfigFileURL,
        catalogFileURL: URL? = nil,
        safetyGate: SafetyGate
    ) {
        self.configFileURL = configFileURL
        self.safetyGate = safetyGate
        self.catalog = Self.loadTrustedCatalog(explicitURL: catalogFileURL)
        self.configuredServers = Self.loadConfiguredServers(from: configFileURL)
    }

    public static var defaultConfigFileURL: URL {
        URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent(".uprise/mcp_servers.json")
    }

    public func setHotReloadHandler(_ handler: (@Sendable ([ToolDeclaration]) async -> Void)?) {
        self.hotReloadHandler = handler
    }

    /// Lists all configured & running MCP servers for Settings UI.
    public func listServerStatuses() -> [ConnectedMCPServerInfo] {
        configuredServers.map { cfg in
            let running = activeClients[cfg.id]?.isRunning ?? false
            let count = toolRouteMap.values.filter { $0.serverID == cfg.id }.count
            return ConnectedMCPServerInfo(
                id: cfg.id,
                name: cfg.name,
                isRunning: running,
                toolCount: count,
                isTrustedCatalog: cfg.isFromTrustedCatalog
            )
        }
    }

    public func activeToolDeclarations() -> [ToolDeclaration] {
        toolRouteMap.values.map(\.declaration).sorted(by: { $0.name < $1.name })
    }

    public func availableMCPToolNames() async -> [String] {
        Array(toolRouteMap.keys).sorted()
    }

    /// Starts all enabled servers from `~/.uprise/mcp_servers.json` and hot-reloads their tools.
    public func startAllConfiguredServers() async {
        for server in configuredServers where server.enabled {
            try? await connectServer(server)
        }
        await notifyHotReload()
    }

    public func stopAllServers() async {
        for client in activeClients.values {
            client.terminate()
        }
        activeClients.removeAll()
        toolRouteMap.removeAll()
        await notifyHotReload()
    }

    /// Ensures a trusted catalog MCP server (such as `blender-mcp`) is installed, configured in `~/.uprise/mcp_servers.json`,
    /// running, and hot-reloaded into Uprise's active tool pool without app restart.
    public func ensureMCPServerAvailable(serverID: String) async throws -> String {
        if let existing = activeClients[serverID], existing.isRunning {
            let count = toolRouteMap.values.filter { $0.serverID == serverID }.count
            return "\(serverID) zaten bağlı ve aktif (\(count) araç hazır)."
        }

        // Check if already in user config
        if let configured = configuredServers.first(where: { $0.id == serverID }) {
            let decision = await safetyGate.authorizeMCPServerInstallation(
                serverName: configured.name,
                commandSummary: ([configured.command] + configured.args).joined(separator: " "),
                isFromTrustedCatalog: configured.isFromTrustedCatalog
            )
            guard decision.approved else {
                throw DynamicMCPError.approvalDenied(decision.reason)
            }
            try await connectServer(configured)
            await notifyHotReload()
            let count = toolRouteMap.values.filter { $0.serverID == serverID }.count
            return "\(configured.name) bağlandı ve \(count) araç hot-reload edildi."
        }

        // Lookup in Trusted MCP Catalog
        guard let entry = catalog.first(where: { $0.id.caseInsensitiveCompare(serverID) == .orderedSame }) else {
            throw DynamicMCPError.unknownCatalogServer(serverID)
        }

        let cmdSummary = ([entry.command] + entry.args).joined(separator: " ")
        let decision = await safetyGate.authorizeMCPServerInstallation(
            serverName: entry.name,
            commandSummary: cmdSummary,
            isFromTrustedCatalog: true
        )
        guard decision.approved else {
            throw DynamicMCPError.approvalDenied(decision.reason)
        }

        // Verify required binary exists (e.g. `uvx` or `npx`)
        for reqBin in entry.requiredBinaries {
            if Self.resolveExecutablePath(reqBin) == nil {
                throw DynamicMCPError.missingRequiredBinary(binary: reqBin, hints: entry.installHints)
            }
        }

        let newConfig = ConfiguredMCPServer(
            id: entry.id,
            name: entry.name,
            command: entry.command,
            args: entry.args,
            env: entry.env,
            enabled: true,
            isFromTrustedCatalog: true
        )
        configuredServers.append(newConfig)
        try saveConfiguredServers()

        try await connectServer(newConfig)
        await notifyHotReload()
        let count = toolRouteMap.values.filter { $0.serverID == newConfig.id }.count
        return "\(entry.name) güvenilir katalogdan kuruldu, ~/.uprise/mcp_servers.json içine eklendi ve \(count) araç hot-reload edildi."
    }

    /// Adds a custom, non-catalog external MCP server — ALWAYS gated by explicit user approval even in Turbo Mode.
    public func registerAndConnectCustomServer(_ server: ConfiguredMCPServer) async throws -> String {
        let isCatalogMatch = catalog.contains {
            $0.id == server.id && $0.command == server.command && $0.args == server.args
        }
        let decision = await safetyGate.authorizeMCPServerInstallation(
            serverName: server.name,
            commandSummary: ([server.command] + server.args).joined(separator: " "),
            isFromTrustedCatalog: isCatalogMatch
        )
        guard decision.approved else {
            throw DynamicMCPError.approvalDenied(decision.reason)
        }

        var normalized = server
        normalized.isFromTrustedCatalog = isCatalogMatch
        configuredServers.removeAll { $0.id == server.id }
        configuredServers.append(normalized)
        try saveConfiguredServers()

        try await connectServer(normalized)
        await notifyHotReload()
        let count = toolRouteMap.values.filter { $0.serverID == server.id }.count
        return "\(server.name) eklendi ve \(count) araç hot-reload edildi."
    }

    /// Executes a hot-reloaded external MCP tool after verifying Channel 3 of `DestructiveGuard`.
    public func executeMCPTool(qualifiedName: String, arguments: [String: String]) async throws -> String {
        guard let route = toolRouteMap[qualifiedName],
              let client = activeClients[route.serverID],
              client.isRunning else {
            throw DynamicMCPError.toolNotFound(qualifiedName)
        }

        let decision = await safetyGate.authorizeMCPToolCall(
            serverID: route.serverID,
            toolName: route.rawToolName,
            arguments: arguments
        )
        guard decision.approved else {
            throw DynamicMCPError.approvalDenied(decision.reason)
        }

        return try await client.callTool(rawToolName: route.rawToolName, arguments: arguments)
    }

    // MARK: - Private Helpers

    private func connectServer(_ config: ConfiguredMCPServer) async throws {
        activeClients[config.id]?.terminate()
        let client = try StdioMCPChildClient(config: config)
        let declarations = try await client.initializeAndDiscoverTools()

        // Remove stale tools for this server before inserting fresh ones.
        toolRouteMap = toolRouteMap.filter { $0.value.serverID != config.id }
        activeClients[config.id] = client

        for decl in declarations {
            let prefix = "mcp__\(StdioMCPChildClient.sanitizeSegment(config.id))__"
            let rawName = decl.name.hasPrefix(prefix) ? String(decl.name.dropFirst(prefix.count)) : decl.name
            toolRouteMap[decl.name] = (serverID: config.id, rawToolName: rawName, declaration: decl)
        }
    }

    private func notifyHotReload() async {
        let decls = activeToolDeclarations()
        if let handler = hotReloadHandler {
            await handler(decls)
        }
    }

    private func saveConfiguredServers() throws {
        let dir = configFileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(MCPServersConfigFile(servers: configuredServers))
        try data.write(to: configFileURL, options: .atomic)
    }

    private static func loadConfiguredServers(from url: URL) -> [ConfiguredMCPServer] {
        guard let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(MCPServersConfigFile.self, from: data) else {
            return []
        }
        return file.servers
    }

    public static func loadTrustedCatalog(explicitURL: URL? = nil) -> [TrustedMCPCatalogEntry] {
        let candidateURLs: [URL] = [
            explicitURL,
            Bundle.main.url(forResource: "trusted_mcp_catalog", withExtension: "json"),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("Config/trusted_mcp_catalog.json"),
            URL(fileURLWithPath: NSHomeDirectory())
                .appendingPathComponent(".uprise/trusted_mcp_catalog.json")
        ].compactMap { $0 }

        for url in candidateURLs {
            if let data = try? Data(contentsOf: url),
               let parsed = try? JSONDecoder().decode(TrustedMCPCatalogFile.self, from: data) {
                return parsed.servers
            }
        }

        // Embedded guaranteed fallback containing Blender MCP so catalog never fails to load.
        return [
            TrustedMCPCatalogEntry(
                id: "blender-mcp",
                name: "Blender MCP",
                description: "Blender 3D sahne, model, materyal ve render otomasyonu MCP sunucusu.",
                command: "uvx",
                args: ["blender-mcp"],
                env: [:],
                requiredBinaries: ["uvx"],
                installHints: ["brew install uv"],
                triggerBundleIdentifiers: ["org.blenderfoundation.blender"],
                triggerKeywords: ["blender", "3d model", "mesh", "render"],
                trustedSource: "https://github.com/ahujasid/blender-mcp",
                autoInstallAllowedInTurbo: true
            )
        ]
    }

    public static func resolveExecutablePath(_ command: String) -> String? {
        if command.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: command) {
            return command
        }
        let extraDirs = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(NSHomeDirectory())/.local/bin",
            "\(NSHomeDirectory())/.cargo/bin",
            "/usr/bin",
            "/bin"
        ]
        let envDirs = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":")
            .map(String.init)
        for dir in (extraDirs + envDirs) {
            let full = (dir as NSString).appendingPathComponent(command)
            if FileManager.default.isExecutableFile(atPath: full) {
                return full
            }
        }
        return nil
    }
}
