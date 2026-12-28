import Foundation
import os
#if canImport(AgentCore)
import AgentCore
#endif
#if canImport(CoreCapture)
import CoreCapture
#endif

public enum GeminiLiveError: Error, LocalizedError, Sendable {
    case missingAPIKey
    case invalidEndpointURL
    case handshakeTimeout
    case notConnected
    case serializationFailed
    case serverError(String)

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            return "GEMINI_API_KEY bulunamadı. Lütfen Ayarlar'dan Keychain'e ekleyin veya GEMINI_API_KEY ortam değişkenini ayarlayın."
        case .invalidEndpointURL:
            return "Geçersiz Gemini Live WebSocket uç noktası URL'si."
        case .handshakeTimeout:
            return "Gemini Live oturum kurulumu (setupComplete) zaman aşımına uğradı."
        case .notConnected:
            return "Gemini Live WebSocket bağlantısı aktif değil."
        case .serializationFailed:
            return "Gemini Live JSON mesajı oluşturulamadı."
        case .serverError(let detail):
            return "Gemini API hatası: \(detail)"
        }
    }
}

/// Native Swift 6 Gemini Multimodal Live API (`BidiGenerateContent` WebSocket) client:
/// - Strictly `responseModalities = ["TEXT"]` (NO audio output / NO TTS).
/// - `NON_BLOCKING` async function calling with dynamic hot-reloaded MCP tool declarations.
/// - Streams 16 kHz mono PCM microphone input and change-gated JPEG screen frames.
/// - Automatic silent reconnection with immediate re-injection of `uprise_plan.md` & last 5 action summaries.
/// - Reads API key from macOS Keychain or `GEMINI_API_KEY` environment variable.
public actor GeminiLiveClient: AgentBackend {
    private var config: BackendConfiguration
    private let secretStore: KeychainSecretStore
    private let urlSession: URLSession

    private var webSocketTask: URLSessionWebSocketTask?
    private var isSetupCompleted: Bool = false
    private var dynamicTools: [ToolDeclaration] = []
    private var lastContextSummary: String?
    private var reconnectAttempts: Int = 0
    private var receiveLoopTask: Task<Void, Never>?
    private var activeTurnContinuation: AsyncThrowingStream<ModelStreamEvent, Error>.Continuation?
    private var setupWaiter: CheckedContinuation<Void, Error>?

    public init(
        config: BackendConfiguration = BackendConfiguration(),
        secretStore: KeychainSecretStore = KeychainSecretStore(),
        urlSession: URLSession = .shared
    ) {
        self.config = config
        self.secretStore = secretStore
        self.urlSession = urlSession
    }

    public func updateConfiguration(_ config: BackendConfiguration) async {
        let changed = (self.config != config)
        self.config = config
        if changed && webSocketTask != nil {
            await disconnect()
        }
    }

    /// Hot-reloads external MCP tools into the active session without restarting Uprise.
    public func updateDynamicTools(_ tools: [ToolDeclaration]) async {
        self.dynamicTools = tools
        // If currently connected, silently reconnect so the new tool declarations are registered in `setup`.
        if webSocketTask != nil {
            await disconnect()
            try? await connectIfNeeded(contextSummary: lastContextSummary)
        }
    }

    public func connectIfNeeded(contextSummary: String?) async throws {
        if let contextSummary {
            self.lastContextSummary = contextSummary
        }
        if webSocketTask != nil && isSetupCompleted {
            return
        }
        try await establishConnection(injectReconnectContext: contextSummary)
    }

    public func disconnect() async {
        receiveLoopTask?.cancel()
        receiveLoopTask = nil
        webSocketTask?.cancel(with: .normalClosure, reason: nil)
        webSocketTask = nil
        isSetupCompleted = false
        setupWaiter?.resume(throwing: GeminiLiveError.notConnected)
        setupWaiter = nil
        activeTurnContinuation?.finish()
        activeTurnContinuation = nil
    }

    // MARK: - Realtime Streams (16 kHz PCM Audio & Screen Frames)

    public func sendRealtimeAudioPCM(_ pcm16kHzMono: Data) async {
        guard webSocketTask != nil, isSetupCompleted, !pcm16kHzMono.isEmpty else { return }
        let payload: [String: Any] = [
            "realtimeInput": [
                "mediaChunks": [
                    [
                        "mimeType": "audio/pcm;rate=16000",
                        "data": pcm16kHzMono.base64EncodedString()
                    ]
                ]
            ]
        ]
        try? await sendJSON(payload)
    }

    public func sendRealtimeScreenFrame(_ frame: CapturedFrame) async {
        guard webSocketTask != nil, isSetupCompleted else { return }
        let payload: [String: Any] = [
            "realtimeInput": [
                "mediaChunks": [
                    [
                        "mimeType": "image/jpeg",
                        "data": frame.jpegData.base64EncodedString()
                    ]
                ]
            ]
        ]
        try? await sendJSON(payload)
    }

    // MARK: - ExecutionBackendDriver

    public func sendObservation(_ observation: TurnObservation) async throws {
        try await connectIfNeeded(contextSummary: observation.ledgerPromptContext)

        var parts: [[String: Any]] = []

        if let frame = observation.frame {
            parts.append([
                "inlineData": [
                    "mimeType": "image/jpeg",
                    "data": frame.jpegData.base64EncodedString()
                ]
            ])
        }

        var textSections: [String] = []
        if let ledger = observation.ledgerPromptContext, !ledger.isEmpty {
            textSections.append(ledger)
        }
        if let directive = observation.injectedDirective, !directive.isEmpty {
            textSections.append(directive)
        }
        if let ax = observation.accessibilitySummary, !ax.isEmpty {
            textSections.append("=== AKTİF PENCERE & AX ÖZETİ ===\n\(ax)")
        }
        if let prompt = observation.userPrompt, !prompt.isEmpty {
            textSections.append("=== KULLANICI KOMUTU ===\n\(prompt)")
        }

        let combinedText = textSections.isEmpty
            ? "Mevcut ekranı değerlendir ve gerekli aksiyonu yürüt."
            : textSections.joined(separator: "\n\n")
        parts.append(["text": combinedText])

        let payload: [String: Any] = [
            "clientContent": [
                "turns": [
                    [
                        "role": "user",
                        "parts": parts
                    ]
                ],
                "turnComplete": true
            ]
        ]

        try await sendJSONWithAutoReconnect(payload)
    }

    public func sendToolResults(_ results: [AgentToolResult]) async throws {
        try await connectIfNeeded(contextSummary: lastContextSummary)

        // Attach any freshly captured verification / zoom_region images first via realtimeInput.
        for res in results {
            if let jpeg = res.attachedImageJPEG {
                let mediaPayload: [String: Any] = [
                    "realtimeInput": [
                        "mediaChunks": [
                            [
                                "mimeType": "image/jpeg",
                                "data": jpeg.base64EncodedString()
                            ]
                        ]
                    ]
                ]
                try? await sendJSON(mediaPayload)
            }
        }

        let functionResponses: [[String: Any]] = results.map { res in
            [
                "id": res.callID,
                "name": res.toolName,
                "response": [
                    "success": res.success,
                    "output": res.outputText
                ] as [String: Any]
            ]
        }

        let payload: [String: Any] = [
            "toolResponse": [
                "functionResponses": functionResponses
            ]
        ]

        try await sendJSONWithAutoReconnect(payload)
    }

    public nonisolated func receiveTurnEvents() -> AsyncThrowingStream<ModelStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            Task {
                await self.registerTurnContinuation(continuation)
            }
        }
    }

    /// Requests a crisp 2-line read-only checkpoint micro-summary via REST `generateContent` so it never blocks or mutates the active WebSocket.
    public func requestCheckpointMicroSummary(snapshot: CheckpointSnapshot) async throws -> CheckpointMicroSummary {
        guard let apiKey = secretStore.readGeminiAPIKey(),
              let url = config.resolvedGenerateContentURL(apiKey: apiKey) else {
            throw GeminiLiveError.missingAPIKey
        }

        var parts: [[String: Any]] = []
        if let frame = snapshot.frame {
            parts.append([
                "inlineData": [
                    "mimeType": "image/jpeg",
                    "data": frame.jpegData.base64EncodedString()
                ]
            ])
        }

        let envInfo = snapshot.frontmostApp.map {
            "\($0.applicationName) (\($0.bundleIdentifier)) — Pencere: \($0.windowTitle)"
        } ?? "Bilinmiyor"

        let prompt = """
        Kullanıcı Çift Esc ile görevi duraklattı. Aşağıdaki salt-okunur bağlama göre YALNIZCA şu JSON formatında 2 satırlık mikro özet üret:
        {"exactStoppingPoint": "...", "firstResumeAction": "..."}

        Aktif Ortam: \(envInfo)
        Kesilen Komut: \(snapshot.interruptedCommand)
        Son 3 Aksiyon: \(snapshot.recentActions.joined(separator: " -> "))
        Aktif Plan Özeti:
        \(snapshot.currentLedgerMarkdown.prefix(1500))
        """
        parts.append(["text": prompt])

        let body: [String: Any] = [
            "contents": [
                ["role": "user", "parts": parts]
            ],
            "generationConfig": [
                "responseMimeType": "application/json",
                "temperature": 0.1
            ]
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 10.0
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await urlSession.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw GeminiLiveError.serverError("Checkpoint özet isteği başarısız oldu.")
        }

        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = root["candidates"] as? [[String: Any]],
              let content = candidates.first?["content"] as? [String: Any],
              let respParts = content["parts"] as? [[String: Any]],
              let text = respParts.first?["text"] as? String,
              let jsonData = text.data(using: .utf8),
              let summary = try? JSONDecoder().decode(CheckpointMicroSummary.self, from: jsonData) else {
            throw GeminiLiveError.serializationFailed
        }
        return summary
    }

    // MARK: - Setup Handshake Builder (Testable)

    /// Builds the exact BidiGenerateContent `setup` JSON payload enforcing TEXT-only output and NON_BLOCKING tools.
    public static func buildSetupPayload(
        modelName: String,
        declarations: [ToolDeclaration]
    ) -> [String: Any] {
        let modelPath = modelName.hasPrefix("models/") ? modelName : "models/\(modelName)"
        let fnDicts = declarations.map { $0.toGeminiFunctionDictionary() }
        return [
            "setup": [
                "model": modelPath,
                "generationConfig": [
                    "responseModalities": ["TEXT"],
                    "temperature": 0.25
                ] as [String: Any],
                "systemInstruction": [
                    "parts": [
                        ["text": UpriseToolCatalog.systemInstruction]
                    ]
                ],
                "tools": [
                    [
                        "functionDeclarations": fnDicts
                    ]
                ]
            ] as [String: Any]
        ]
    }

    /// Parses an incoming Gemini Live server JSON message into structured `ModelStreamEvent`s.
    public static func parseServerMessage(_ data: Data) -> (setupComplete: Bool, goAway: Bool, events: [ModelStreamEvent]) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (false, false, [])
        }

        if json["setupComplete"] != nil {
            return (true, false, [])
        }

        if json["goAway"] != nil {
            return (false, true, [.disconnected("Oturum süresi doldu (goAway) — sessiz yeniden bağlanılıyor")])
        }

        if let errObj = json["error"] as? [String: Any] {
            let msg = (errObj["message"] as? String) ?? "Bilinmeyen sunucu hatası"
            return (false, false, [.error(msg)])
        }

        var events: [ModelStreamEvent] = []

        if let toolCall = json["toolCall"] as? [String: Any],
           let functionCalls = toolCall["functionCalls"] as? [[String: Any]] {
            var parsedCalls: [AgentToolCall] = []
            for fc in functionCalls {
                guard let name = fc["name"] as? String else { continue }
                let id = (fc["id"] as? String) ?? UUID().uuidString
                var stringArgs: [String: String] = [:]
                if let rawArgs = fc["args"] as? [String: Any] {
                    for (k, v) in rawArgs {
                        if let s = v as? String {
                            stringArgs[k] = s
                        } else if let n = v as? NSNumber {
                            stringArgs[k] = n.stringValue
                        } else if let nested = try? JSONSerialization.data(withJSONObject: v),
                                  let nestedStr = String(data: nested, encoding: .utf8) {
                            stringArgs[k] = nestedStr
                        }
                    }
                }
                parsedCalls.append(AgentToolCall(id: id, name: name, arguments: stringArgs))
            }
            if !parsedCalls.isEmpty {
                events.append(.toolCalls(parsedCalls))
            }
        }

        if let serverContent = json["serverContent"] as? [String: Any] {
            if let modelTurn = serverContent["modelTurn"] as? [String: Any],
               let parts = modelTurn["parts"] as? [[String: Any]] {
                for part in parts {
                    if let text = part["text"] as? String, !text.isEmpty {
                        events.append(.textDelta(text))
                    }
                }
            }
            if let turnComplete = serverContent["turnComplete"] as? Bool, turnComplete {
                events.append(.turnComplete)
            }
        }

        return (false, false, events)
    }

    // MARK: - Private Connection Lifecycle

    private func registerTurnContinuation(_ continuation: AsyncThrowingStream<ModelStreamEvent, Error>.Continuation) {
        activeTurnContinuation?.finish()
        activeTurnContinuation = continuation
    }

    private func establishConnection(injectReconnectContext: String?) async throws {
        guard let apiKey = secretStore.readGeminiAPIKey(), !apiKey.isEmpty else {
            throw GeminiLiveError.missingAPIKey
        }
        guard let url = config.resolvedWebSocketURL(apiKey: apiKey) else {
            throw GeminiLiveError.invalidEndpointURL
        }

        receiveLoopTask?.cancel()
        webSocketTask?.cancel(with: .normalClosure, reason: nil)
        isSetupCompleted = false

        let task = urlSession.webSocketTask(with: url)
        self.webSocketTask = task
        task.resume()

        // Start receive loop before sending setup so we capture `setupComplete`.
        receiveLoopTask = Task { [weak self] in
            await self?.runReceiveLoop(task: task)
        }

        let mergedTools = UpriseToolCatalog.mergedDeclarations(dynamicMCPTools: dynamicTools)
        let setupPayload = Self.buildSetupPayload(modelName: config.modelName, declarations: mergedTools)
        try await sendJSON(setupPayload)

        // Wait up to 10 seconds for `setupComplete`.
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await self.awaitSetupComplete()
            }
            group.addTask {
                try await Task.sleep(for: .seconds(10))
                throw GeminiLiveError.handshakeTimeout
            }
            try await group.next()
            group.cancelAll()
        }

        reconnectAttempts = 0

        // Inject active uprise_plan.md & last 5 action summaries immediately upon reconnection.
        if let ctx = injectReconnectContext, !ctx.isEmpty {
            let contextPayload: [String: Any] = [
                "clientContent": [
                    "turns": [
                        [
                            "role": "user",
                            "parts": [
                                ["text": "[OTURUM BAĞLAM ENJEKSİYONU]\n\(ctx)"]
                            ]
                        ]
                    ],
                    "turnComplete": false
                ]
            ]
            try? await sendJSON(contextPayload)
        }
    }

    private func awaitSetupComplete() async throws {
        if isSetupCompleted { return }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            if isSetupCompleted {
                cont.resume()
            } else {
                setupWaiter = cont
            }
        }
    }

    private func runReceiveLoop(task: URLSessionWebSocketTask) async {
        while !Task.isCancelled {
            do {
                let message = try await task.receive()
                let data: Data
                switch message {
                case .data(let d):
                    data = d
                case .string(let s):
                    data = Data(s.utf8)
                @unknown default:
                    continue
                }

                let parsed = Self.parseServerMessage(data)
                if parsed.setupComplete {
                    isSetupCompleted = true
                    setupWaiter?.resume()
                    setupWaiter = nil
                    continue
                }

                for event in parsed.events {
                    activeTurnContinuation?.yield(event)
                    if case .turnComplete = event {
                        activeTurnContinuation?.finish()
                        activeTurnContinuation = nil
                    } else if case .toolCalls = event {
                        activeTurnContinuation?.finish()
                        activeTurnContinuation = nil
                    } else if case .error = event {
                        activeTurnContinuation?.finish()
                        activeTurnContinuation = nil
                    }
                }

                if parsed.goAway {
                    await handleSilentReconnect(reason: "Gemini Live oturum süresi doldu")
                    return
                }
            } catch {
                if Task.isCancelled { return }
                let msg = error.localizedDescription
                isSetupCompleted = false
                setupWaiter?.resume(throwing: error)
                setupWaiter = nil
                activeTurnContinuation?.yield(.disconnected(msg))
                activeTurnContinuation?.finish()
                activeTurnContinuation = nil
                await handleSilentReconnect(reason: msg)
                return
            }
        }
    }

    private func handleSilentReconnect(reason: String) async {
        guard reconnectAttempts < 4 else { return }
        reconnectAttempts += 1
        let delaySeconds = min(8.0, pow(1.8, Double(reconnectAttempts - 1)))
        try? await Task.sleep(for: .seconds(delaySeconds))
        try? await establishConnection(injectReconnectContext: lastContextSummary)
    }

    private func sendJSONWithAutoReconnect(_ dict: [String: Any]) async throws {
        do {
            try await sendJSON(dict)
        } catch {
            // Silent single reconnect retry on dropped socket.
            try await establishConnection(injectReconnectContext: lastContextSummary)
            try await sendJSON(dict)
        }
    }

    private func sendJSON(_ dict: [String: Any]) async throws {
        guard let task = webSocketTask else {
            throw GeminiLiveError.notConnected
        }
        let data = try JSONSerialization.data(withJSONObject: dict)
        guard let text = String(data: data, encoding: .utf8) else {
            throw GeminiLiveError.serializationFailed
        }
        try await task.send(.string(text))
    }
}
