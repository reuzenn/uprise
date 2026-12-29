import AppKit
import CoreGraphics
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

/// Outbound JSON-RPC 2.0 MCP Server exposing Uprise's native macOS screen capture, input synthesis,
/// Retina `zoom_region`, full-screen overlay drawing, and `uprise_plan.md` tools to Antigravity IDE / CLI
/// over BOTH `stdio` (`Uprise --mcp-stdio`) and `localhost` HTTP/TCP (`127.0.0.1:47891`).
public final class AntigravityMCPServer: @unchecked Sendable {
    public static let protocolVersion = "2024-11-05"
    public static let defaultLocalhostPort: UInt16 = 47891

    private struct SharedState: Sendable {
        var activeLedger: TaskLedger?
        var serverFD: Int32 = -1
        var isLocalhostRunning: Bool = false
    }

    private let screenStreamer: ScreenStreamer
    private let regionZoomer: RegionZoomer
    private let inputSynthesizer: InputSynthesizer
    private let accessibilityInspector: AccessibilityInspector
    private let systemNavigator: SystemNavigator
    private let safetyGate: SafetyGate
    private let hudBridge: HUDStateBridge
    private let lock = OSAllocatedUnfairLock(initialState: SharedState())
    private var acceptThread: Thread?

    public init(
        screenStreamer: ScreenStreamer,
        regionZoomer: RegionZoomer,
        inputSynthesizer: InputSynthesizer,
        accessibilityInspector: AccessibilityInspector,
        systemNavigator: SystemNavigator,
        safetyGate: SafetyGate,
        hudBridge: HUDStateBridge,
        activeLedger: TaskLedger? = nil
    ) {
        self.screenStreamer = screenStreamer
        self.regionZoomer = regionZoomer
        self.inputSynthesizer = inputSynthesizer
        self.accessibilityInspector = accessibilityInspector
        self.systemNavigator = systemNavigator
        self.safetyGate = safetyGate
        self.hudBridge = hudBridge
        self.lock.withLock { $0.activeLedger = activeLedger }
    }

    deinit {
        stopLocalhostServer()
    }

    public func setActiveLedger(_ ledger: TaskLedger?) {
        lock.withLock { $0.activeLedger = ledger }
    }

    /// Generates a ready-to-use `~/.gemini/config/mcp_config.json` configuration snippet for Antigravity IDE/CLI.
    public static func generateAntigravityMCPConfigSnippet(
        executablePath: String = "/Applications/Uprise.app/Contents/MacOS/Uprise",
        localhostPort: UInt16 = defaultLocalhostPort
    ) -> String {
        """
        {
          "mcpServers": {
            "uprise": {
              "command": "\(executablePath)",
              "args": ["--mcp-stdio"],
              "env": {
                "UPRISE_MCP_PORT": "\(localhostPort)"
              }
            }
          }
        }
        """
    }

    /// Tools exposed by Uprise to external Antigravity / MCP clients.
    public static let exposedTools: [ToolDeclaration] = [
        ToolDeclaration(
            name: "uprise_capture_screen",
            description: "Uprise ve DynaMac pencerelerini dışlayarak canlı macOS ekran görüntüsü ve AX ağacı özeti yakalar.",
            properties: [
                "display_id": .init(type: "integer", description: "Opsiyonel hedef ekran ID.")
            ]
        ),
        ToolDeclaration(
            name: "uprise_zoom_region",
            description: "0..1000 normalize bölgeyi orijinal 1:1 Retina netliğinde kırpar (Blender/3D/Metal için).",
            properties: [
                "x": .init(type: "number", description: "Sol kenar (0..1000)."),
                "y": .init(type: "number", description: "Üst kenar (0..1000)."),
                "width": .init(type: "number", description: "Genişlik (0..1000)."),
                "height": .init(type: "number", description: "Yükseklik (0..1000)."),
                "display_id": .init(type: "integer", description: "Opsiyonel hedef ekran ID.")
            ],
            required: ["x", "y", "width", "height"]
        ),
        ToolDeclaration(
            name: "uprise_click",
            description: "İmleci yumuşak Bézier eğrisiyle (x, y) normalize koordinatına taşır ve tıklar. `capture_after:true` ile ekstra tur harcamadan güncel ekranı döner.",
            properties: [
                "x": .init(type: "number", description: "Yatay koordinat (0..1000)."),
                "y": .init(type: "number", description: "Dikey koordinat (0..1000)."),
                "button": .init(type: "string", description: "left, right, center", enumValues: ["left", "right", "center"]),
                "click_count": .init(type: "integer", description: "1 veya 2."),
                "display_id": .init(type: "integer", description: "Opsiyonel hedef ekran ID."),
                "target_label": .init(type: "string", description: "Tıklanan UI öğesinin etiketi."),
                "capture_after": .init(type: "boolean", description: "True ise tıklama sonrası güncel ekran görüntüsünü aynı yanıtta döner.")
            ],
            required: ["x", "y"]
        ),
        ToolDeclaration(
            name: "uprise_type_text",
            description: "Türkçe Q ve Unicode destekli metni FocusGuard korumasıyla yazar. İsteğe bağlı `press_enter:true` ve `capture_after:true` destekler.",
            properties: [
                "text": .init(type: "string", description: "Yazılacak metin."),
                "expected_bundle_id": .init(type: "string", description: "FocusGuard için beklenen uygulama bundle ID."),
                "press_enter": .init(type: "boolean", description: "True ise yazdıktan hemen sonra Enter tuşuna basar."),
                "capture_after": .init(type: "boolean", description: "True ise yazma sonrası güncel ekranı aynı yanıtta döner.")
            ],
            required: ["text"]
        ),
        ToolDeclaration(
            name: "uprise_press_shortcut",
            description: "FocusGuard ve Finder silme kilidi korumalı klavye kısayolu gönderir.",
            properties: [
                "key": .init(type: "string", description: "Tuş adı."),
                "modifiers": .init(type: "string", description: "Virgülle ayrılmış niteleyiciler (cmd,shift,option,ctrl)."),
                "expected_bundle_id": .init(type: "string", description: "FocusGuard bundle ID."),
                "capture_after": .init(type: "boolean", description: "True ise kısayol sonrası ekranı aynı yanıtta döner.")
            ],
            required: ["key"]
        ),
        ToolDeclaration(
            name: "uprise_open_app",
            description: "NSWorkspace ve mdfind ile uygulamayı milisaniyede açar (başka masaüstündeyse otomatik o masaüstüne geçer).",
            properties: [
                "name": .init(type: "string", description: "Uygulama adı veya bundle ID."),
                "capture_after": .init(type: "boolean", description: "True ise açılış sonrası ekranı aynı yanıtta döner.")
            ],
            required: ["name"]
        ),
        ToolDeclaration(
            name: "uprise_open_url",
            description: "Bir URL'yi (örn. https://music.youtube.com) doğrudan Safari veya varsayılan tarayıcıda tek adımda açar.",
            properties: [
                "url": .init(type: "string", description: "Açılacak URL."),
                "browser": .init(type: "string", description: "Opsiyonel tarayıcı adı (örn. Safari)."),
                "capture_after": .init(type: "boolean", description: "True ise açılış sonrası ekranı aynı yanıtta döner.")
            ],
            required: ["url"]
        ),
        ToolDeclaration(
            name: "uprise_switch_desktop",
            description: "macOS Masaüstleri (Spaces) arasında geçiş yapar (left, right, mission_control, desktop_1..desktop_9). Varsayılan olarak left/right açıktır.",
            properties: [
                "direction": .init(
                    type: "string",
                    description: "left | right | mission_control | app_expose | desktop_1..desktop_9",
                    enumValues: ["left", "right", "mission_control", "app_expose", "desktop_1", "desktop_2", "desktop_3", "desktop_4", "desktop_5"]
                ),
                "count": .init(type: "integer", description: "Kaç masaüstü kaydırılacağı (varsayılan 1)."),
                "capture_after": .init(type: "boolean", description: "True ise geçiş sonrası yeni masaüstünün ekranını aynı yanıtta döner.")
            ],
            required: ["direction"]
        ),
        ToolDeclaration(
            name: "uprise_run_actions",
            description: "Birden fazla ardışık aksiyonu (open_app, open_url, click, click_text, type_text, press_shortcut, switch_desktop, wait) TEK araç çağrısında çalıştırır. TÜM x,y koordinatları 0..1000 normalize uzaydadır!",
            properties: [
                "actions_json": .init(type: "string", description: "JSON dizisi (x,y: 0..1000), örn: [{\"action\":\"click_text\",\"text\":\"Ask anything\"},{\"action\":\"wait\",\"ms\":150},{\"action\":\"type_text\",\"text\":\"Merhaba\",\"press_enter\":true}]"),
                "capture_after": .init(type: "boolean", description: "Varsayılan false (hız için!). Yalnızca sonrasında ekranı tekrar görmeniz gerekiyorsa true verin.")
            ],
            required: ["actions_json"]
        ),
        ToolDeclaration(
            name: "uprise_overlay_draw",
            description: "Tıklama geçiren tam ekran katmanda daire, kutu, ok veya etiket çizer.",
            properties: [
                "shape": .init(type: "string", description: "circle, box, arrow, label, virtual_cursor, clear"),
                "x": .init(type: "number", description: "x (0..1000)."),
                "y": .init(type: "number", description: "y (0..1000)."),
                "width": .init(type: "number", description: "Genişlik."),
                "height": .init(type: "number", description: "Yükseklik."),
                "label": .init(type: "string", description: "Etiket."),
                "color": .init(type: "string", description: "Hex renk.")
            ],
            required: ["shape"]
        ),
        ToolDeclaration(
            name: "uprise_plan_status",
            description: "Aktif uprise_plan.md görev defterini okur veya kanıtlı durum güncellemesi yapar.",
            properties: [
                "action": .init(type: "string", description: "read | add | update", enumValues: ["read", "add", "update"]),
                "task_id": .init(type: "string", description: "Güncellenecek adım ID (örn. T1)."),
                "title": .init(type: "string", description: "Yeni adım başlığı."),
                "status": .init(type: "string", description: "Yeni görev durumu."),
                "proof": .init(type: "string", description: "[TEST EDİLDİ & ONAYLANDI] kanıtı.")
            ],
            required: ["action"]
        )
    ]

    // MARK: - Transport 1: STDIO JSON-RPC 2.0 Loop (`Uprise --mcp-stdio`)

    /// Blocking async stdio loop handling newline-delimited JSON-RPC 2.0 MCP frames from stdin → stdout.
    public func runStdioLoop() async {
        var buffer = Data()
        var readBuf = [UInt8](repeating: 0, count: 8192)

        while true {
            let n = Darwin.read(STDIN_FILENO, &readBuf, readBuf.count)
            if n <= 0 {
                if n < 0 && errno == EINTR { continue }
                break // EOF or closed stdin
            }
            buffer.append(contentsOf: readBuf.prefix(n))

            while let newlineIndex = buffer.firstIndex(of: 0x0A) {
                let lineData = Data(buffer[..<newlineIndex])
                buffer.removeSubrange(...newlineIndex)

                let trimmed = lineData.filter { $0 != 0x0D }
                guard !trimmed.isEmpty else { continue }

                if let responseData = await handleJSONRPCMessage(trimmed) {
                    var out = responseData
                    out.append(0x0A)
                    out.withUnsafeBytes { raw in
                        guard let base = raw.baseAddress else { return }
                        var written = 0
                        while written < out.count {
                            let res = Darwin.write(STDOUT_FILENO, base.advanced(by: written), out.count - written)
                            if res <= 0 { break }
                            written += res
                        }
                    }
                }
            }
        }
    }

    // MARK: - Transport 2: Localhost 127.0.0.1 HTTP/JSON-RPC 2.0 Server

    /// Starts a lightweight localhost-only (`127.0.0.1`) HTTP JSON-RPC 2.0 MCP endpoint for live GUI sessions.
    @discardableResult
    public func startLocalhostServer(port: UInt16 = AntigravityMCPServer.defaultLocalhostPort) -> Bool {
        if lock.withLock({ $0.isLocalhostRunning }) { return true }

        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }

        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, Darwin.listen(fd, 16) == 0 else {
            Darwin.close(fd)
            return false
        }

        lock.withLock { state in
            state.serverFD = fd
            state.isLocalhostRunning = true
        }

        let thread = Thread { [weak self] in
            self?.localhostAcceptLoop(serverFD: fd)
        }
        thread.name = "com.uprise.mcp.localhost"
        thread.qualityOfService = .utility
        self.acceptThread = thread
        thread.start()
        return true
    }

    public func stopLocalhostServer() {
        let fd = lock.withLock { state -> Int32 in
            state.isLocalhostRunning = false
            let current = state.serverFD
            state.serverFD = -1
            return current
        }
        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
        acceptThread = nil
    }

    private func localhostAcceptLoop(serverFD: Int32) {
        while lock.withLock({ $0.isLocalhostRunning }) {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.accept(serverFD, sockPtr, &clientLen)
                }
            }
            if clientFD < 0 {
                if !lock.withLock({ $0.isLocalhostRunning }) { break }
                if errno == EINTR { continue }
                usleep(20_000)
                continue
            }

            Task { [weak self] in
                await self?.handleLocalhostHTTPConnection(clientFD: clientFD)
            }
        }
    }

    private func handleLocalhostHTTPConnection(clientFD: Int32) async {
        defer { Darwin.close(clientFD) }
        var raw = Data()
        var buf = [UInt8](repeating: 0, count: 16_384)
        let bytesRead = Darwin.recv(clientFD, &buf, buf.count, 0)
        guard bytesRead > 0 else { return }
        raw.append(contentsOf: buf.prefix(bytesRead))

        // Separate HTTP headers and JSON-RPC body (or accept raw JSON-RPC line directly).
        let jsonBody: Data
        if let separatorRange = raw.range(of: Data("\r\n\r\n".utf8)) {
            jsonBody = Data(raw[separatorRange.upperBound...])
        } else {
            jsonBody = raw
        }

        let responseBody = (await handleJSONRPCMessage(jsonBody)) ?? Data("{\"jsonrpc\":\"2.0\",\"result\":{}}".utf8)
        let httpHeader = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(responseBody.count)\r\nConnection: close\r\n\r\n"
        var fullResponse = Data(httpHeader.utf8)
        fullResponse.append(responseBody)

        fullResponse.withUnsafeBytes { ptr in
            if let base = ptr.baseAddress {
                _ = Darwin.send(clientFD, base, fullResponse.count, 0)
            }
        }
    }

    // MARK: - JSON-RPC 2.0 Protocol Handler (Directly Unit-Testable)

    public func handleJSONRPCMessage(_ requestData: Data) async -> Data? {
        guard let req = try? JSONSerialization.jsonObject(with: requestData) as? [String: Any],
              let method = req["method"] as? String else {
            return Self.jsonRPCError(id: NSNull(), code: -32700, message: "Parse error")
        }

        let id = req["id"]
        let params = (req["params"] as? [String: Any]) ?? [:]

        // Notifications (no id) require no response.
        if id == nil && method.hasPrefix("notifications/") {
            return nil
        }

        let responseID: Any = id ?? NSNull()

        switch method {
        case "initialize":
            let result: [String: Any] = [
                "protocolVersion": Self.protocolVersion,
                "capabilities": [
                    "tools": ["listChanged": false]
                ],
                "serverInfo": [
                    "name": "uprise-mcp",
                    "version": "1.0.0"
                ]
            ]
            return Self.jsonRPCResult(id: responseID, result: result)

        case "ping":
            return Self.jsonRPCResult(id: responseID, result: [:])

        case "tools/list":
            let tools = Self.exposedTools.map { $0.toMCPToolDictionary() }
            return Self.jsonRPCResult(id: responseID, result: ["tools": tools])

        case "tools/call":
            guard let name = params["name"] as? String else {
                return Self.jsonRPCError(id: responseID, code: -32602, message: "Missing tool name")
            }
            let rawArgs = (params["arguments"] as? [String: Any]) ?? [:]
            let result = await executeExposedTool(name: name, arguments: rawArgs)
            return Self.jsonRPCResult(id: responseID, result: result)

        default:
            return Self.jsonRPCError(id: responseID, code: -32601, message: "Method not found: \(method)")
        }
    }

    private func executeExposedTool(name: String, arguments: [String: Any]) async -> [String: Any] {
        func str(_ key: String) -> String? {
            if let s = arguments[key] as? String { return s }
            if let n = arguments[key] as? NSNumber { return n.stringValue }
            return nil
        }
        func dbl(_ key: String, default fallback: Double = 0) -> Double {
            if let n = arguments[key] as? NSNumber { return n.doubleValue }
            if let s = arguments[key] as? String, let d = Double(s) { return d }
            return fallback
        }
        func boolArg(_ key: String, default fallback: Bool = false) -> Bool {
            if let b = arguments[key] as? Bool { return b }
            if let n = arguments[key] as? NSNumber { return n.boolValue }
            if let s = arguments[key] as? String {
                return ["true", "1", "yes"].contains(s.lowercased())
            }
            return fallback
        }
        func displayID() -> CGDirectDisplayID? {
            if let n = arguments["display_id"] as? NSNumber { return n.uint32Value }
            if let s = arguments["display_id"] as? String, let u = UInt32(s) { return u }
            return nil
        }

        do {
            switch name {
            case "uprise_capture_screen":
                return try await captureScreenMCPResult(displayID: displayID(), prefixText: nil)

            case "uprise_zoom_region":
                let rect = NormalizedRect(
                    x: dbl("x"),
                    y: dbl("y"),
                    width: dbl("width", default: 250),
                    height: dbl("height", default: 250),
                    displayID: displayID()
                )
                let zoomed = try await regionZoomer.zoomRegion(rect)
                return [
                    "content": [
                        ["type": "image", "data": zoomed.jpegData.base64EncodedString(), "mimeType": "image/jpeg"],
                        ["type": "text", "text": "Retina 1:1 crop: \(zoomed.pixelWidth)x\(zoomed.pixelHeight) px"]
                    ]
                ]

            case "uprise_click":
                let rawX = dbl("x", default: 500)
                let rawY = dbl("y", default: 500)
                let targetDisplay = displayID()
                let (pt, coordNote) = Self.resolveNormalizedClickPoint(
                    rawX: rawX,
                    rawY: rawY,
                    displayID: targetDisplay,
                    lastFrameSize: screenStreamer.latestCapturedFrame.map { ($0.width, $0.height) }
                )
                let label = str("target_label")
                let frontBundle = accessibilityInspector.inspectFrontmostApplication()?.bundleIdentifier
                let decision = await safetyGate.authorizeGUIClick(frontmostBundleID: frontBundle, targetLabel: label)
                guard decision.approved else {
                    return Self.mcpErrorContent(decision.reason)
                }
                let btn: CGMouseButton = (str("button") == "right") ? .right : ((str("button") == "center") ? .center : .left)
                let count = Int(dbl("click_count", default: 1))
                try await inputSynthesizer.click(
                    at: pt,
                    button: btn,
                    clickCount: count,
                    targetLabel: label,
                    destructiveApprovalToken: decision.singleUseToken?.token
                )
                let activeNow = await MainActor.run {
                    NSWorkspace.shared.frontmostApplication?.localizedName ?? ""
                }
                let activeSuffix = activeNow.isEmpty ? "" : " → Aktif: \(activeNow)"
                let summary = "Tıklandı: (\(Int(pt.x)), \(Int(pt.y)))\(activeSuffix)\(coordNote)"
                if boolArg("capture_after") {
                    try? await Task.sleep(for: .milliseconds(200))
                    return try await captureScreenMCPResult(displayID: targetDisplay, prefixText: summary)
                }
                return Self.mcpTextContent(summary)

            case "uprise_type_text":
                let text = str("text") ?? ""
                let expected = str("expected_bundle_id")
                try await inputSynthesizer.typeText(text, expectedBundleID: expected)
                if boolArg("press_enter") {
                    try await Task.sleep(for: .milliseconds(60))
                    try await inputSynthesizer.pressShortcut(key: "return", expectedBundleID: expected)
                }
                let summary = "Yazıldı (\(text.count) karakter)\(boolArg("press_enter") ? " + Enter" : "")."
                if boolArg("capture_after") {
                    try? await Task.sleep(for: .milliseconds(220))
                    return try await captureScreenMCPResult(displayID: displayID(), prefixText: summary)
                }
                return Self.mcpTextContent(summary)

            case "uprise_press_shortcut":
                let key = str("key") ?? ""
                let mods = (str("modifiers") ?? "")
                    .split(separator: ",")
                    .map { String($0).trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                let expected = str("expected_bundle_id")
                let frontBundle = expected ?? accessibilityInspector.inspectFrontmostApplication()?.bundleIdentifier
                let decision = await safetyGate.authorizeGUIShortcut(frontmostBundleID: frontBundle, key: key, modifiers: mods)
                guard decision.approved else {
                    return Self.mcpErrorContent(decision.reason)
                }
                try await inputSynthesizer.pressShortcut(
                    key: key,
                    modifiers: mods,
                    expectedBundleID: expected,
                    destructiveApprovalToken: decision.singleUseToken?.token
                )
                let summary = "Kısayol gönderildi: \(mods.joined(separator: "+"))+\(key)"
                if boolArg("capture_after") {
                    try? await Task.sleep(for: .milliseconds(220))
                    return try await captureScreenMCPResult(displayID: displayID(), prefixText: summary)
                }
                return Self.mcpTextContent(summary)

            case "uprise_open_app":
                let outcome = await systemNavigator.openApplication(nameOrBundleID: str("name") ?? "")
                guard outcome.success else { return Self.mcpErrorContent(outcome.message) }
                if boolArg("capture_after") {
                    try? await Task.sleep(for: .milliseconds(350))
                    return try await captureScreenMCPResult(displayID: displayID(), prefixText: outcome.message)
                }
                return Self.mcpTextContent(outcome.message)

            case "uprise_open_url":
                let outcome = await systemNavigator.openURL(str("url") ?? "", preferredBrowser: str("browser"))
                guard outcome.success else { return Self.mcpErrorContent(outcome.message) }
                if boolArg("capture_after") {
                    try? await Task.sleep(for: .milliseconds(450))
                    return try await captureScreenMCPResult(displayID: displayID(), prefixText: outcome.message)
                }
                return Self.mcpTextContent(outcome.message)

            case "uprise_switch_desktop":
                let dir = str("direction") ?? "right"
                let count = Int(dbl("count", default: 1))
                let outcome = try await systemNavigator.switchDesktop(direction: dir, count: count)
                guard outcome.success else { return Self.mcpErrorContent(outcome.message) }
                if boolArg("capture_after") {
                    return try await captureScreenMCPResult(displayID: displayID(), prefixText: outcome.message)
                }
                return Self.mcpTextContent(outcome.message)

            case "uprise_run_actions":
                guard let rawJSON = str("actions_json"),
                      let jsonData = rawJSON.data(using: .utf8),
                      let steps = try? JSONSerialization.jsonObject(with: jsonData) as? [[String: Any]] else {
                    return Self.mcpErrorContent("Geçersiz actions_json dizisi.")
                }
                var logs: [String] = []
                for (index, step) in steps.prefix(15).enumerated() {
                    let act = (step["action"] as? String)?.lowercased() ?? ""
                    let stepResult = await executeBatchAction(action: act, args: step)
                    logs.append("\(index + 1). \(stepResult.message)")
                    if !stepResult.ok {
                        return Self.mcpErrorContent("Adım \(index + 1) başarısız:\n" + logs.joined(separator: "\n"))
                    }
                }
                let activeAppNow = await MainActor.run {
                    NSWorkspace.shared.frontmostApplication?.localizedName ?? ""
                }
                let activeLine = activeAppNow.isEmpty ? "" : "\nÖndeki uygulama: \(activeAppNow)"
                let summary = logs.joined(separator: "\n") + activeLine
                // Default FALSE for speed: prevents a slow extra `read_file(media_0.jpg)` turn after the task is already finished!
                if boolArg("capture_after", default: false) {
                    try? await Task.sleep(for: .milliseconds(220))
                    return try await captureScreenMCPResult(displayID: displayID(), prefixText: summary)
                }
                return Self.mcpTextContent(summary)

            case "uprise_overlay_draw":
                let shape = (str("shape") ?? "circle").lowercased()
                let color = str("color") ?? "#38BDF8"
                let label = str("label")
                let pt = NormalizedPoint(x: dbl("x", default: 500), y: dbl("y", default: 500), displayID: displayID())
                let cmd: OverlayDrawingCommand
                switch shape {
                case "clear":
                    cmd = OverlayDrawingCommand(primitives: [], clearExisting: true, durationSeconds: nil)
                case "box":
                    let rect = NormalizedRect(x: pt.x, y: pt.y, width: dbl("width", default: 120), height: dbl("height", default: 80), displayID: displayID())
                    cmd = OverlayDrawingCommand(primitives: [.box(rect: rect, colorHex: color, label: label)])
                case "label":
                    cmd = OverlayDrawingCommand(primitives: [.label(at: pt, text: label ?? "", colorHex: color)])
                default:
                    cmd = OverlayDrawingCommand(primitives: [.circle(center: pt, radiusNormalized: 35, colorHex: color, label: label)])
                }
                hudBridge.publishOverlay(cmd)
                return Self.mcpTextContent("Overlay çizildi.")

            case "uprise_plan_status":
                guard let ledger = lock.withLock({ $0.activeLedger }) else {
                    return Self.mcpTextContent("Aktif uprise_plan.md defteri bulunmuyor.")
                }
                let action = (str("action") ?? "read").lowercased()
                switch action {
                case "read":
                    return Self.mcpTextContent(ledger.renderMarkdown())
                case "add":
                    let title = str("title") ?? "Yeni adım"
                    let item = try ledger.addTask(title: title)
                    return Self.mcpTextContent("Eklendi: \(item.id) \(item.title)")
                case "update":
                    guard let id = str("task_id"),
                          let statusRaw = str("status"),
                          let status = LedgerTaskStatus.allCases.first(where: { $0.rawValue == statusRaw }) else {
                        return Self.mcpErrorContent("Geçersiz task_id veya status.")
                    }
                    try ledger.updateTask(id: id, to: status, proof: str("proof"))
                    return Self.mcpTextContent("Güncellendi: \(id) -> \(status.rawValue)")
                default:
                    return Self.mcpErrorContent("Geçersiz action: \(action)")
                }

            default:
                return Self.mcpErrorContent("Bilinmeyen araç: \(name)")
            }
        } catch {
            return Self.mcpErrorContent(error.localizedDescription)
        }
    }

    private func captureScreenMCPResult(
        displayID: CGDirectDisplayID?,
        prefixText: String?
    ) async throws -> [String: Any] {
        // Use fast compact 1280px / 0.62 JPEG config for rapid vision uploads (zoom_region remains full Retina).
        screenStreamer.updateConfig(ScreenStreamConfig(maxLongEdgePixels: 1280, jpegQuality: 0.62))
        let ax = accessibilityInspector.inspectFrontmostApplication()?.formattedContextSummary(maxElements: 30) ?? ""
        let header = prefixText.map { "\($0)\n" } ?? ""

        do {
            let frame = try await screenStreamer.captureForcedFrame(displayID: displayID)
            return [
                "content": [
                    ["type": "image", "data": frame.jpegData.base64EncodedString(), "mimeType": "image/jpeg"],
                    ["type": "text", "text": "\(header)Ekran yakalandı (Display \(frame.displayID), koordinat uzayı: 0..1000)\n\(ax)"]
                ]
            ]
        } catch {
            // Fallback: if headless child process hits a TCC quirk, reuse fresh frame written by live Uprise GUI.
            let liveShotURL = URL(fileURLWithPath: NSHomeDirectory())
                .appendingPathComponent(".uprise/live_context/latest_screen.jpg")
            if let attrs = try? FileManager.default.attributesOfItem(atPath: liveShotURL.path),
               let modDate = attrs[.modificationDate] as? Date,
               Date().timeIntervalSince(modDate) < 10.0,
               let data = try? Data(contentsOf: liveShotURL),
               !data.isEmpty {
                return [
                    "content": [
                        ["type": "image", "data": data.base64EncodedString(), "mimeType": "image/jpeg"],
                        ["type": "text", "text": "\(header)Canlı önbellek ekranı (koordinat uzayı: 0..1000)\n\(ax)"]
                    ]
                ]
            }
            throw error
        }
    }

    /// Converts incoming click coordinates to strict 0...1000 normalized space.
    /// If a model accidentally sends pixel/point coordinates (> 1000, e.g. 1100, 690 on a 1440x930 image),
    /// rescales proportionally instead of silently clamping to the right/bottom screen edge (1000)!
    public static func resolveNormalizedClickPoint(
        rawX: Double,
        rawY: Double,
        displayID: CGDirectDisplayID?,
        lastFrameSize: (width: Int, height: Int)? = nil
    ) -> (point: NormalizedPoint, note: String) {
        if rawX <= 1000.0 && rawY <= 1000.0 {
            return (
                NormalizedPoint(x: max(0, rawX), y: max(0, rawY), displayID: displayID),
                ""
            )
        }

        let mapper = CoordinateMapper()
        let display = mapper.resolveDisplay(displayID: displayID, in: mapper.activeDisplays())

        let refW: Double
        let refH: Double
        if let frame = lastFrameSize,
           frame.width > 0, frame.height > 0,
           rawX <= Double(frame.width) && rawY <= Double(frame.height) {
            refW = Double(frame.width)
            refH = Double(frame.height)
        } else if rawX <= 1440.0 && rawY <= 960.0 && display.bounds.width > 1440.0 {
            // Matches default 1440px live_context screenshot scale.
            let ratio = display.bounds.height / max(1.0, display.bounds.width)
            refW = 1440.0
            refH = (1440.0 * ratio).rounded()
        } else if rawX <= Double(display.bounds.width) && rawY <= Double(display.bounds.height) {
            refW = Double(display.bounds.width)
            refH = Double(display.bounds.height)
        } else {
            refW = Double(max(1, display.pixelWidth))
            refH = Double(max(1, display.pixelHeight))
        }

        let normX = max(0.0, min(1000.0, (rawX / refW) * 1000.0))
        let normY = max(0.0, min(1000.0, (rawY / refH) * 1000.0))
        return (
            NormalizedPoint(x: normX, y: normY, displayID: displayID),
            " [piksel koordinatı otomatik 0..1000'e çevrildi]"
        )
    }

    private func executeBatchAction(action: String, args: [String: Any]) async -> (ok: Bool, message: String) {
        if action == "click_text" || action == "uprise_click_text" {
            let query = (args["text"] as? String) ?? (args["query"] as? String) ?? ""
            guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return (false, "click_text için boş metin verildi.")
            }
            var snapshot = screenStreamer.liveVisionIndexer.latestSnapshot
            let isStale = snapshot.map { Date().timeIntervalSince($0.capturedAt) > 2.5 } ?? true
            if isStale, let fullImg = screenStreamer.latestFullResolutionImage {
                snapshot = screenStreamer.liveVisionIndexer.indexNow(fullImg, displayID: CGMainDisplayID())
            } else if snapshot == nil {
                if let (rawImg, dID) = try? await screenStreamer.captureFullResolutionImage() {
                    snapshot = screenStreamer.liveVisionIndexer.indexNow(rawImg, displayID: dID)
                }
            }
            guard let matched = snapshot?.bestMatch(for: query) else {
                return (false, "Canlı ekranda '\(query)' metni bulunamadı.")
            }
            var clickArgs: [String: Any] = [
                "x": matched.center.x,
                "y": matched.center.y,
                "target_label": matched.text,
                "capture_after": false
            ]
            if let btn = args["button"] { clickArgs["button"] = btn }
            if let cnt = args["click_count"] { clickArgs["click_count"] = cnt }
            let res = await executeExposedTool(name: "uprise_click", arguments: clickArgs)
            let isErr = (res["isError"] as? Bool) ?? false
            let text = ((res["content"] as? [[String: Any]])?.first?["text"] as? String) ?? "Tıklandı"
            return (!isErr, "'\(matched.text)' -> \(text)")
        }

        let mappedTool: String
        switch action {
        case "open_app", "uprise_open_app": mappedTool = "uprise_open_app"
        case "open_url", "uprise_open_url": mappedTool = "uprise_open_url"
        case "click", "uprise_click": mappedTool = "uprise_click"
        case "type_text", "type", "uprise_type_text": mappedTool = "uprise_type_text"
        case "press_shortcut", "shortcut", "uprise_press_shortcut": mappedTool = "uprise_press_shortcut"
        case "switch_desktop", "uprise_switch_desktop": mappedTool = "uprise_switch_desktop"
        case "overlay_draw", "uprise_overlay_draw": mappedTool = "uprise_overlay_draw"
        case "wait":
            let ms = min(5_000, max(50, (args["ms"] as? Int) ?? (args["milliseconds"] as? Int) ?? 400))
            try? await Task.sleep(for: .milliseconds(ms))
            return (true, "\(ms) ms beklendi.")
        default:
            return (false, "Desteklenmeyen toplu aksiyon: \(action)")
        }

        var cleanArgs = args
        cleanArgs["capture_after"] = false
        let res = await executeExposedTool(name: mappedTool, arguments: cleanArgs)
        let isErr = (res["isError"] as? Bool) ?? false
        let text = ((res["content"] as? [[String: Any]])?.first?["text"] as? String) ?? "Tamamlandı"
        return (!isErr, text)
    }

    private static func mcpTextContent(_ text: String) -> [String: Any] {
        ["content": [["type": "text", "text": text]], "isError": false]
    }

    private static func mcpErrorContent(_ text: String) -> [String: Any] {
        ["content": [["type": "text", "text": text]], "isError": true]
    }

    private static func jsonRPCResult(id: Any, result: [String: Any]) -> Data? {
        let obj: [String: Any] = ["jsonrpc": "2.0", "id": id, "result": result]
        return try? JSONSerialization.data(withJSONObject: obj)
    }

    private static func jsonRPCError(id: Any, code: Int, message: String) -> Data? {
        let obj: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "error": ["code": code, "message": message]
        ]
        return try? JSONSerialization.data(withJSONObject: obj)
    }
}
