import Foundation
import Testing
#if canImport(CoreControl)
@testable import AgentCore
@testable import Backends
@testable import CoreCapture
@testable import CoreControl
@testable import Presentation
#else
@testable import Uprise
#endif

@Suite("Backends: GeminiLive TEXT-Only, Antigravity MCP & DynamicMCPHost Tests")
struct BackendsTests {
    @Test("GeminiLive setup payload strictly enforces responseModalities = ['TEXT'] (NO TTS) and NON_BLOCKING tools")
    func geminiLiveSetupEnforcesTextOnlyAndNonBlocking() throws {
        let payload = GeminiLiveClient.buildSetupPayload(
            modelName: "gemini-4-live",
            declarations: UpriseToolCatalog.builtInDeclarations
        )
        let setup = try #require(payload["setup"] as? [String: Any])
        #expect(setup["model"] as? String == "models/gemini-4-live")

        let genConfig = try #require(setup["generationConfig"] as? [String: Any])
        let modalities = try #require(genConfig["responseModalities"] as? [String])
        #expect(modalities == ["TEXT"])

        let tools = try #require(setup["tools"] as? [[String: Any]])
        let decls = try #require(tools.first?["functionDeclarations"] as? [[String: Any]])
        #expect(decls.count == UpriseToolCatalog.builtInDeclarations.count)
        #expect(decls.allSatisfy { ($0["behavior"] as? String) == "NON_BLOCKING" })
    }

    @Test("GeminiLive server message parser handles setupComplete, text deltas, tool calls, and goAway")
    func geminiLiveParserHandlesEvents() throws {
        let setupData = Data("{\"setupComplete\":{}}".utf8)
        let parsedSetup = GeminiLiveClient.parseServerMessage(setupData)
        #expect(parsedSetup.setupComplete == true)

        let toolJSON = """
        {
          "toolCall": {
            "functionCalls": [
              {"id": "call-1", "name": "zoom_region", "args": {"x": 100, "y": 200, "width": 300, "height": 300}}
            ]
          }
        }
        """
        let parsedTool = GeminiLiveClient.parseServerMessage(Data(toolJSON.utf8))
        guard case .toolCalls(let calls) = parsedTool.events.first else {
            Issue.record("Expected toolCalls event")
            return
        }
        #expect(calls.first?.name == "zoom_region")
        #expect(calls.first?.arguments["x"] == "100")

        let goAway = GeminiLiveClient.parseServerMessage(Data("{\"goAway\":{\"timeLeft\":\"5s\"}}".utf8))
        #expect(goAway.goAway == true)
    }

    @Test("AntigravityMCPServer handles JSON-RPC initialize, tools/list, plan read, and generates config snippet")
    func antigravityMCPServerProtocol() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("uprise-mcp-srv-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let ledger = try TaskLedger(projectID: "demo", goal: "Test MCP", directoryURL: tempDir, initialTasks: ["Adım 1"])
        let ks = KillSwitchTap()
        let streamer = ScreenStreamer()
        let zoomer = RegionZoomer(screenStreamer: streamer)
        let synth = InputSynthesizer(killSwitch: ks)
        let ax = AccessibilityInspector()
        let nav = SystemNavigator(inputSynthesizer: synth)
        let gate = SafetyGate(profile: .normal)
        let bridge = HUDStateBridge(socketPath: "/tmp/uprise_mcp_test_\(UInt32.random(in: 1000...9999)).sock")

        let server = AntigravityMCPServer(
            screenStreamer: streamer,
            regionZoomer: zoomer,
            inputSynthesizer: synth,
            accessibilityInspector: ax,
            systemNavigator: nav,
            safetyGate: gate,
            hudBridge: bridge,
            activeLedger: ledger
        )

        // 1. initialize
        let initReq = Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}".utf8)
        let initResp = try #require(await server.handleJSONRPCMessage(initReq))
        let initObj = try #require(try JSONSerialization.jsonObject(with: initResp) as? [String: Any])
        let initResult = try #require(initObj["result"] as? [String: Any])
        #expect(initResult["protocolVersion"] as? String == AntigravityMCPServer.protocolVersion)

        // 2. tools/list
        let listReq = Data("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\",\"params\":{}}".utf8)
        let listResp = try #require(await server.handleJSONRPCMessage(listReq))
        let listObj = try #require(try JSONSerialization.jsonObject(with: listResp) as? [String: Any])
        let listResult = try #require(listObj["result"] as? [String: Any])
        let tools = try #require(listResult["tools"] as? [[String: Any]])
        #expect(tools.contains(where: { ($0["name"] as? String) == "uprise_zoom_region" }))
        #expect(tools.contains(where: { ($0["name"] as? String) == "uprise_switch_desktop" }))
        #expect(tools.contains(where: { ($0["name"] as? String) == "uprise_open_url" }))
        #expect(tools.contains(where: { ($0["name"] as? String) == "uprise_run_actions" }))
        #expect(tools.contains(where: { ($0["name"] as? String) == "uprise_plan_status" }))

        // 3. tools/call -> uprise_plan_status read
        let callReq = Data("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"uprise_plan_status\",\"arguments\":{\"action\":\"read\"}}}".utf8)
        let callResp = try #require(await server.handleJSONRPCMessage(callReq))
        let callText = String(data: callResp, encoding: .utf8) ?? ""
        #expect(callText.contains("Test MCP"))

        // 4. Config snippet for ~/.gemini/config/mcp_config.json
        let snippet = AntigravityMCPServer.generateAntigravityMCPConfigSnippet()
        #expect(snippet.contains("\"uprise\""))
        #expect(snippet.contains("--mcp-stdio"))
    }

    @Test("DynamicMCPHost loads trusted catalog including Blender MCP and gates untrusted custom servers even in Turbo Mode")
    func dynamicMCPHostCatalogAndUntrustedGate() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("uprise-dynmcp-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let gate = SafetyGate(profile: .turbo)
        let host = DynamicMCPHost(
            configFileURL: tempDir.appendingPathComponent("mcp_servers.json"),
            safetyGate: gate
        )

        // Trusted catalog MUST include blender-mcp
        let catalog = host.catalog
        #expect(catalog.contains(where: { $0.id == "blender-mcp" && $0.autoInstallAllowedInTurbo }))

        // Registering an untrusted/non-catalog MCP server MUST STILL require explicit approval in Turbo Mode!
        let customServer = ConfiguredMCPServer(
            id: "unknown-rogue-mcp",
            name: "Unknown Rogue MCP",
            command: "/bin/echo",
            args: ["hello"],
            isFromTrustedCatalog: false
        )

        let task = Task {
            try await host.registerAndConnectCustomServer(customServer)
        }

        for _ in 0..<40 where gate.pendingRequests.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        let pending = try #require(gate.pendingRequests.first)
        #expect(pending.title.contains("Katalog Dışı"))
        gate.resolveApproval(requestID: pending.id, approved: false)

        await #expect(throws: DynamicMCPError.self) {
            _ = try await task.value
        }
    }

    @Test("AntigravityBridgeClient parses stream-json init, text deltas, result, and error events with zero API key")
    func antigravityStreamJSONParsing() throws {
        let initLine = Data("""
        {"event":"init","conversation_id":"conv-123","init":{"model":"Gemini Helium (Low)"}}
        """.utf8)
        #expect(
            AntigravityBridgeClient.parseStreamJSONLine(initLine)
                == .initialized(conversationID: "conv-123", model: "Gemini Helium (Low)")
        )

        let deltaLine = Data("""
        {"event":"step_update","step_update":{"conversation_id":"conv-123","step_index":1,"state":"DONE","step_type":"agent_response","text_delta":"Tamam, yapıyorum."}}
        """.utf8)
        #expect(AntigravityBridgeClient.parseStreamJSONLine(deltaLine) == .textDelta("Tamam, yapıyorum."))

        let resultLine = Data("""
        {"event":"result","result":{"conversation_id":"conv-123","status":"SUCCESS","response":"İşlem tamamlandı."}}
        """.utf8)
        #expect(
            AntigravityBridgeClient.parseStreamJSONLine(resultLine)
                == .completed(conversationID: "conv-123", response: "İşlem tamamlandı.")
        )

        let errLine = Data("""
        {"event":"result","result":{"conversation_id":"","status":"ERROR","error":"Oturum hatası"}}
        """.utf8)
        #expect(AntigravityBridgeClient.parseStreamJSONLine(errLine) == .failed("Oturum hatası"))

        // Tool status updates emit clean Turkish labels only when ACTIVE (never spamming on DONE).
        let activeTool = Data("""
        {"event":"step_update","step_update":{"conversation_id":"conv-123","step_index":2,"state":"ACTIVE","step_type":"tool","tool_name":"uprise_click"}}
        """.utf8)
        #expect(AntigravityBridgeClient.parseStreamJSONLine(activeTool) == .statusUpdate("Fare tıklanıyor..."))

        let doneTool = Data("""
        {"event":"step_update","step_update":{"conversation_id":"conv-123","step_index":2,"state":"DONE","step_type":"tool","tool_name":"uprise_click"}}
        """.utf8)
        #expect(AntigravityBridgeClient.parseStreamJSONLine(doneTool) == .statusUpdate("Yanıt hazırlanıyor..."))

        // Inline MCP schemas are embedded on Turn 1 so models skip slow read_file(*.json) round-trips.
        let turn1Prompt = AntigravityBridgeClient.composeContextPrompt(
            userPrompt: "Tıkla",
            screenshotPath: "/tmp/screen.jpg",
            accessibilitySummary: nil,
            includeInlineMCPSchemas: true
        )
        #expect(turn1Prompt.contains("uprise_run_actions"))
        #expect(turn1Prompt.contains("0..1000"))

        let turn2Prompt = AntigravityBridgeClient.composeContextPrompt(
            userPrompt: "Devam",
            screenshotPath: "/tmp/screen.jpg",
            accessibilitySummary: nil,
            includeInlineMCPSchemas: false
        )
        #expect(!turn2Prompt.contains("[Uprise MCP Şemaları"))

        // Smart pixel-coordinate guard: rescales accidental pixel coordinates (>1000) instead of clamping to edge 1000!
        let autoFixed = AntigravityMCPServer.resolveNormalizedClickPoint(
            rawX: 1100,
            rawY: 690,
            displayID: nil,
            lastFrameSize: (width: 1440, height: 930)
        )
        #expect(abs(autoFixed.point.x - 763.88) < 1.0)
        #expect(abs(autoFixed.point.y - 741.93) < 1.0)
        #expect(!autoFixed.note.isEmpty)

        // Normal 0..1000 coordinates pass through untouched.
        let normalPt = AntigravityMCPServer.resolveNormalizedClickPoint(
            rawX: 880,
            rawY: 835,
            displayID: nil,
            lastFrameSize: (width: 1440, height: 930)
        )
        #expect(normalPt.point.x == 880)
        #expect(normalPt.point.y == 835)
        #expect(normalPt.note.isEmpty)

        // Persistent stream-json input encoder produces valid newline-terminated NDJSON with event="user".
        let encoded = try #require(AntigravityBridgeClient.encodeStreamUserMessage("Safari'yi aç"))
        #expect(encoded.last == 0x0A)
        let decoded = try #require(try JSONSerialization.jsonObject(with: encoded.dropLast()) as? [String: Any])
        #expect(decoded["event"] as? String == "user")
        let msgObj = try #require(decoded["message"] as? [String: Any])
        #expect(msgObj["content"] as? String == "Safari'yi aç")

        #expect(AIBackendMode.antigravityPro.requiresAPIKey == false)
        #expect(AIBackendMode.antigravityAppRelay.requiresAPIKey == false)
        #expect(AIBackendMode.geminiLiveAPI.requiresAPIKey == true)
    }
}
