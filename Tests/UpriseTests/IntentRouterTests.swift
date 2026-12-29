import Darwin
import Foundation
import Testing
#if canImport(CoreControl)
@testable import AgentCore
@testable import CoreCapture
@testable import CoreControl
@testable import Presentation
#else
@testable import Uprise
#endif

@Suite("IntentRouter, StuckDetector & DynaMac IPC Bridge Tests")
struct IntentRouterTests {
    private let router = IntentRouter(quickModeMaxSteps: 10)

    @Test("Short single-shot requests route to Quick Mode without disk artifacts")
    func quickModeClassification() {
        let decision1 = router.classify("Safari'yi aç, YouTube Music'ten güzel bir şarkı aç")
        #expect(decision1.mode == .quick)

        let decision2 = router.classify("Sesi kıs ve ekran görüntüsü al")
        #expect(decision2.mode == .quick)
    }

    @Test("Multi-app long-horizon project prompts route to Project Mode and detect Blender MCP")
    func projectModeClassification() {
        let decision = router.classify(
            "Antigravity IDE'yi aç, şu konulu oyunu kodla, Blender MCP kurup 3D modelleri yap, oyuna girip test et"
        )
        #expect(decision.mode == .project)
        #expect(decision.suggestedMCPServers.contains("blender-mcp"))
    }

    @Test("Quick Mode automatically escalates to Project Mode after >10 steps, stuck obstacles, or MCP need")
    func autoEscalationTriggers() {
        #expect(
            router.evaluateAutoEscalation(
                currentMode: .quick,
                completedSteps: 9,
                stuckEvents: 0,
                distinctAppsTouched: 1
            ) == nil
        )

        #expect(
            router.evaluateAutoEscalation(
                currentMode: .quick,
                completedSteps: 11,
                stuckEvents: 0,
                distinctAppsTouched: 1
            ) == .stepLimitExceeded(steps: 11)
        )

        #expect(
            router.evaluateAutoEscalation(
                currentMode: .quick,
                completedSteps: 4,
                stuckEvents: 2,
                distinctAppsTouched: 1
            ) == .repeatedObstacles(stuckCount: 2)
        )

        #expect(
            router.evaluateAutoEscalation(
                currentMode: .quick,
                completedSteps: 3,
                stuckEvents: 0,
                distinctAppsTouched: 1,
                requestedMCPServerID: "blender-mcp"
            ) == .externalMCPRequired(serverID: "blender-mcp")
        )
    }

    @Test("StuckDetector breaks loops on 3x static screen actions or 3x identical tool calls")
    func stuckDetectorBreaksDeadLoops() {
        let detector = StuckDetector(consecutiveThreshold: 3, staticDiffThreshold: 0.005)
        let staticFP = [UInt8](repeating: 100, count: 14_400)

        // 3 consecutive identical tool calls -> stuckRepeatedAction
        #expect(!detector.recordAction(toolName: "click", canonicalArgs: "x=100&y=200", preFrameFingerprint: nil, postFrameFingerprint: nil, explicitDiffFraction: 0.05).isStuck)
        #expect(!detector.recordAction(toolName: "click", canonicalArgs: "x=100&y=200", preFrameFingerprint: nil, postFrameFingerprint: nil, explicitDiffFraction: 0.05).isStuck)
        let repeated = detector.recordAction(toolName: "click", canonicalArgs: "x=100&y=200", preFrameFingerprint: nil, postFrameFingerprint: nil, explicitDiffFraction: 0.05)
        #expect(repeated.isStuck)
        #expect(repeated.directive?.contains("ZORUNLU STRATEJİ DEĞİŞİKLİĞİ") == true)

        // 3 consecutive different actions with 0% visual change -> stuckNoVisualChange
        #expect(!detector.recordAction(toolName: "click", canonicalArgs: "x=10&y=10", preFrameFingerprint: staticFP, postFrameFingerprint: staticFP).isStuck)
        #expect(!detector.recordAction(toolName: "click", canonicalArgs: "x=20&y=20", preFrameFingerprint: staticFP, postFrameFingerprint: staticFP).isStuck)
        let noChange = detector.recordAction(toolName: "click", canonicalArgs: "x=30&y=30", preFrameFingerprint: staticFP, postFrameFingerprint: staticFP)
        #expect(noChange.isStuck)
        #expect(detector.totalStuckTriggers == 2)
    }

    @Test("DynaMac HUDStateBridge streams state JSON over Unix Domain Socket and detects external client")
    func hudStateBridgeUnixSocketStreaming() async throws {
        let sockPath = "/tmp/uprise_hud_test_\(UInt32.random(in: 10000...99999)).sock"
        let bridge = HUDStateBridge(socketPath: sockPath)
        #expect(bridge.start() == true)
        defer { bridge.stop() }

        #expect(bridge.isExternalDynaMacActive == false)

        // Connect a simulated DynaMac client over AF_UNIX socket
        let clientFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(clientFD >= 0)
        defer { Darwin.close(clientFD) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(sockPath.utf8CString)
        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
            for i in 0..<pathBytes.count {
                rawBuf[i] = UInt8(bitPattern: pathBytes[i])
            }
        }
        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(clientFD, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(connected == 0)

        // Give accept loop a moment to register client
        try await Task.sleep(for: .milliseconds(80))
        #expect(bridge.isExternalDynaMacActive == true)

        bridge.publish(.shortStatus("Blender açılıyor..."))
        try await Task.sleep(for: .milliseconds(80))

        var buffer = [UInt8](repeating: 0, count: 4096)
        let bytesRead = Darwin.recv(clientFD, &buffer, buffer.count, 0)
        #expect(bytesRead > 0)
        let payload = String(decoding: buffer.prefix(max(0, bytesRead)), as: UTF8.self)
        #expect(payload.contains("com.uprise.app"))
    }

    @Test("QuickReflexRouter matches unambiguous instant OS actions and leaves GUI/multi-step prompts to AI")
    func quickReflexRouterClassification() {
        let reflex = QuickReflexRouter()
        #expect(reflex.match("Safari'yi aç") == .openApp("Safari"))
        #expect(reflex.match("Etkinlik monitörünü açar mısın") == .openApp("com.apple.ActivityMonitor"))
        #expect(reflex.match("Safari'yi kapat") == .quitApp("Safari"))
        #expect(reflex.match("Sağ masaüstüne geç") == .switchDesktop(direction: "right", count: 1))
        #expect(reflex.match("Sola geç") == .switchDesktop(direction: "left", count: 1))
        #expect(reflex.match("YouTube Music aç") == .openURL(url: "https://music.youtube.com", browser: "Safari"))
        #expect(reflex.match("Teşekkürler kendini kapat") == .quitUpriseSelf)

        // Complex / GUI / typing / mouse prompts MUST NOT be intercepted — they go to Antigravity Pro AI!
        #expect(reflex.match("Sağ alttaki sohbet kutusuna merhaba yaz") == nil)
        #expect(reflex.match("iPhone yansıtma uygulamasını mouse ile aç") == nil)
        #expect(reflex.match("Safari'yi aç ve YouTube Music'ten şarkı aç") == nil)
        #expect(reflex.match("Dosyayı sil") == nil)
    }

    @Test("LiveVisionSnapshot finds exact, prefix, and Turkish case-insensitive live UI targets")
    func liveVisionSnapshotMatching() {
        let snap = LiveVisionSnapshot(
            displayID: 1,
            elements: [
                LiveVisionElement(
                    text: "Ask anything, @ to mention, / for actions",
                    center: NormalizedPoint(x: 871, y: 834),
                    box: NormalizedRect(x: 790, y: 820, width: 162, height: 28)
                ),
                LiveVisionElement(
                    text: "Ayarlar",
                    center: NormalizedPoint(x: 120, y: 45),
                    box: NormalizedRect(x: 90, y: 35, width: 60, height: 20)
                )
            ]
        )
        let match1 = snap.bestMatch(for: "ask anything")
        #expect(match1?.center.x == 871)
        #expect(match1?.center.y == 834)
        #expect(snap.bestMatch(for: "ayarlar")?.text == "Ayarlar")
        #expect(snap.formattedContextSummary().contains("Ask anything"))
    }
}
