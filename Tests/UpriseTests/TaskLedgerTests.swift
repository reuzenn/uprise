import Foundation
import Testing
#if canImport(CoreControl)
@testable import AgentCore
@testable import CoreCapture
@testable import CoreControl
#else
@testable import Uprise
#endif

@Suite("TaskLedger (uprise_plan.md) & Checkpoint / Resume Diff Tests")
struct TaskLedgerTests {
    @Test("Rejects [TEST EDİLDİ & ONAYLANDI] when proof is empty or verification was not performed in same turn")
    func enforcesProofAndSameTurnVerification() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("uprise-ledger-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let ledger = try TaskLedger(
            projectID: "space-game",
            goal: "3D oyun oluştur ve test et",
            directoryURL: tempDir,
            initialTasks: ["Blender sahnesini oluştur", "Oyunu derle ve çalıştır"]
        )

        // 1. Direct jump from [BEKLİYOR] to [TEST EDİLDİ & ONAYLANDI] must fail
        ledger.beginTurn()
        ledger.recordVerificationInCurrentTurn(evidence: "Ekran doğrulandı")
        #expect(throws: TaskLedgerError.cannotVerifyPendingTaskDirectly(taskID: "T1")) {
            try ledger.updateTask(id: "T1", to: .testedAndVerified, proof: "Sahne ekranda göründü")
        }

        // Move T1 through proper stages: [ÇALIŞILIYOR] -> [TAMAMLANDI - TEST BEKLİYOR]
        try ledger.updateTask(id: "T1", to: .inProgress)
        try ledger.updateTask(id: "T1", to: .completedAwaitingTest)

        // 2. Empty or trivial proof must be rejected
        #expect(throws: TaskLedgerError.missingVerificationProof(taskID: "T1")) {
            try ledger.updateTask(id: "T1", to: .testedAndVerified, proof: "")
        }
        #expect(throws: TaskLedgerError.missingVerificationProof(taskID: "T1")) {
            try ledger.updateTask(id: "T1", to: .testedAndVerified, proof: "ok")
        }

        // 3. Stale turn (turn advanced without fresh verification) must be rejected
        let turn2 = ledger.beginTurn()
        #expect(throws: TaskLedgerError.verificationNotPerformedInCurrentTurn(taskID: "T1", currentTurn: turn2, lastVerifiedTurn: 1)) {
            try ledger.updateTask(id: "T1", to: .testedAndVerified, proof: "Blender viewport içinde 3D model doğrulandı")
        }

        // 4. Fresh verification in the SAME turn + substantive proof MUST succeed!
        ledger.recordVerificationInCurrentTurn(evidence: "zoom_region 1:1 Retina ile Blender sahnesi doğrulandı")
        try ledger.updateTask(
            id: "T1",
            to: .testedAndVerified,
            proof: "Blender sahnesinde küp ve materyal 1:1 Retina kırpmayla doğrulandı"
        )

        let t1 = try #require(ledger.items.first(where: { $0.id == "T1" }))
        #expect(t1.status == .testedAndVerified)
        #expect(t1.verificationProof?.contains("Blender sahnesinde") == true)

        // Verify persisted uprise_plan.md contains the exact status & proof
        let md = try String(contentsOf: ledger.fileURL, encoding: .utf8)
        #expect(md.contains("[TEST EDİLDİ & ONAYLANDI]"))
        #expect(md.contains("Blender sahnesinde"))
    }

    @Test("Read-Only Double-Esc Checkpoint saves [DURAKLATILDI], reloads cleanly, and builds Resume Diff")
    func checkpointPersistenceAndResumeDiff() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("uprise-cp-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let ledger = try TaskLedger(
            projectID: "game-dev",
            goal: "Blender MCP kur ve karakter modelle",
            directoryURL: tempDir,
            initialTasks: ["Blender MCP kurulumu", "Karakter mesh oluştur"]
        )
        try ledger.updateTask(id: "T1", to: .inProgress)

        let fpCount = FrameDiffAnalyzer.fingerprintWidth * FrameDiffAnalyzer.fingerprintHeight
        let pausedFP = [UInt8](repeating: 40, count: fpCount)
        let pausedFrame = CapturedFrame(
            jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            width: 1440,
            height: 900,
            displayID: 1,
            diffFraction: 0.1,
            isForced: true,
            lumaFingerprint: pausedFP
        )
        let pausedFrontApp = FrontmostAppSnapshot(
            pid: 4242,
            bundleIdentifier: "org.blenderfoundation.blender",
            applicationName: "Blender",
            windowTitle: "hero.blend",
            displayID: 1,
            windowNormalizedRect: nil,
            elements: [],
            isLikelyOpaqueRenderSurface: true
        )

        let manager = CheckpointManager()

        // Quick Mode double-Esc must NOT write any checkpoint
        let quickResult = try await manager.captureReadOnlyCheckpoint(
            mode: .quick,
            ledger: nil,
            latestFrame: pausedFrame,
            frontmostOverride: pausedFrontApp,
            recentActions: ["open_app(Safari)"],
            interruptedCommand: "Safari'yi aç"
        )
        #expect(quickResult == nil)

        // Project Mode double-Esc saves strictly read-only checkpoint with 2-line micro summary
        let savedRecord = try await manager.captureReadOnlyCheckpoint(
            mode: .project,
            ledger: ledger,
            latestFrame: pausedFrame,
            frontmostOverride: pausedFrontApp,
            recentActions: ["ensure_mcp_server(blender-mcp)", "click(500,500)"],
            interruptedCommand: "Karakter mesh oluştur",
            summaryProvider: { _ in
                CheckpointMicroSummary(
                    exactStoppingPoint: "Blender hero.blend sahnesinde MCP bağlantısı kuruldu, mesh ekleme öncesinde duraklatıldı.",
                    firstResumeAction: "Sahnede karakter taban mesh'inin mevcut olup olmadığını doğrula ve eksikse oluştur."
                )
            }
        )

        let record = try #require(savedRecord)
        #expect(record.activeBundleID == "org.blenderfoundation.blender")
        #expect(ledger.items.first?.status == .paused)

        // Reload uprise_plan.md from disk (simulating full restart)
        let reloaded = try TaskLedger.load(from: ledger.fileURL)
        #expect(reloaded.activeCheckpoint?.exactStoppingPoint == record.exactStoppingPoint)
        #expect(reloaded.activeCheckpoint?.firstResumeAction == record.firstResumeAction)
        #expect(reloaded.items.first?.status == .paused)

        // Simulate user editing the screen manually while paused -> Resume Diff detects change!
        var resumedFP = pausedFP
        for i in 0..<2500 {
            resumedFP[i] = 210
        }
        let resumedFrame = CapturedFrame(
            jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            width: 1440,
            height: 900,
            displayID: 1,
            diffFraction: 0.2,
            isForced: true,
            lumaFingerprint: resumedFP
        )

        let diffReport = try #require(
            manager.buildResumeDiff(
                ledger: reloaded,
                currentFrame: resumedFrame,
                currentFrontmostOverride: pausedFrontApp
            )
        )
        #expect(diffReport.userModifiedEnvironment == true)
        #expect(diffReport.screenDiffFraction > 0.1)
        #expect(diffReport.resumeInstructionForModel.contains("ASLA tekrar etme"))
    }
}
