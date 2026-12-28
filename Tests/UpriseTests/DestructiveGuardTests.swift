import Foundation
import Testing
#if canImport(CoreControl)
@testable import AgentCore
@testable import CoreControl
@testable import Presentation
#else
@testable import Uprise
#endif

@Suite("DestructiveGuard & SafetyGate Tests (Unbypassable Even in Turbo Mode)")
struct DestructiveGuardTests {
    private let guardEngine = DestructiveGuard()

    @Test("Channel 1 (Shell): blocks every destructive shell vector")
    func shellDestructiveVectorsBlocked() {
        let destructiveCommands = [
            "rm foo.txt",
            "rm -rf ./build",
            "/bin/rm -f secret.db",
            "sudo rm -rf /tmp/test",
            "rmdir old_folder",
            "unlink target.bin",
            "shred -u keys.pem",
            "srm file.dat",
            "find . -name '*.tmp' -delete",
            "find ./cache -type f -exec rm {} \\;",
            "git clean -fd",
            "git clean --force -x",
            "git reset --hard HEAD~1",
            "dd if=/dev/zero of=/tmp/disk.img bs=1m count=1",
            "mkfs.ext4 /dev/disk9",
            "diskutil eraseDisk APFS Empty disk9",
            "echo '' > important_file.txt",
            ": > database.sqlite",
            "truncate -s 0 app.log",
            "ls && rm -f hidden.txt",
            "find . | xargs rm -f",
            "python3 -c \"import os; os.remove('data.json')\"",
            "sh -c 'rm -rf temp_dir'"
        ]

        for cmd in destructiveCommands {
            let result = guardEngine.inspectShellCommand(cmd, workingDirectory: "/tmp")
            #expect(result.isBlocked, "Expected destructive shell command to be BLOCKED: \(cmd)")
        }
    }

    @Test("Channel 1 (Shell): allows safe build/inspection commands and /dev/null or >> redirects")
    func safeShellCommandsAllowed() {
        let safeCommands = [
            "swift build",
            "swift test",
            "git status",
            "git diff",
            "ls -la",
            "echo 'log entry' >> build.log",
            "swift build 2>/dev/null",
            "grep -rn 'TODO' Sources/"
        ]

        for cmd in safeCommands {
            let result = guardEngine.inspectShellCommand(cmd, workingDirectory: "/tmp")
            #expect(!result.isBlocked, "Expected safe shell command to be ALLOWED: \(cmd)")
        }
    }

    @Test("Channel 2 (GUI/Finder): blocks Finder Cmd+Backspace, Cmd+Opt+Backspace, and Empty Trash")
    func finderGUIDeletionBlocked() {
        let cmdBackspace = guardEngine.inspectGUIShortcut(
            frontmostBundleID: "com.apple.finder",
            key: "backspace",
            modifiers: ["cmd"]
        )
        #expect(cmdBackspace.isBlocked)

        let cmdOptBackspace = guardEngine.inspectGUIShortcut(
            frontmostBundleID: "com.apple.finder",
            key: "delete",
            modifiers: ["cmd", "option"]
        )
        #expect(cmdOptBackspace.isBlocked)

        let emptyTrashShortcut = guardEngine.inspectGUIShortcut(
            frontmostBundleID: "com.apple.finder",
            key: "backspace",
            modifiers: ["cmd", "shift"]
        )
        #expect(emptyTrashShortcut.isBlocked)

        let emptyTrashClick = guardEngine.inspectGUIClick(
            frontmostBundleID: "com.apple.finder",
            targetLabel: "Çöpü Boşalt"
        )
        #expect(emptyTrashClick.isBlocked)

        // Same shortcut in Safari or TextEdit is NOT Finder deletion
        let textEditShortcut = guardEngine.inspectGUIShortcut(
            frontmostBundleID: "com.apple.TextEdit",
            key: "backspace",
            modifiers: ["cmd"]
        )
        #expect(!textEditShortcut.isBlocked)
    }

    @Test("Channel 3 (MCP): blocks destructive MCP tool names, arguments, and embedded shell commands")
    func mcpDestructiveCallsBlocked() {
        let deleteTool = guardEngine.inspectMCPToolCall(
            serverID: "filesystem-mcp",
            toolName: "delete_file",
            arguments: ["path": "/tmp/example.txt"]
        )
        #expect(deleteTool.isBlocked)

        let purgeTool = guardEngine.inspectMCPToolCall(
            serverID: "blender-mcp",
            toolName: "purge_scene_files",
            arguments: ["directory": "/tmp/scene"]
        )
        #expect(purgeTool.isBlocked)

        let argIntent = guardEngine.inspectMCPToolCall(
            serverID: "custom-mcp",
            toolName: "manage_storage",
            arguments: ["action": "erase", "path": "/tmp/assets"]
        )
        #expect(argIntent.isBlocked)

        let embeddedShell = guardEngine.inspectMCPToolCall(
            serverID: "xcode-mcp",
            toolName: "run_script",
            arguments: ["command": "rm -rf DerivedData"]
        )
        #expect(embeddedShell.isBlocked)

        // Safe MCP tool is allowed
        let safeMCP = guardEngine.inspectMCPToolCall(
            serverID: "blender-mcp",
            toolName: "create_mesh_cube",
            arguments: ["name": "PlayerCube", "size": "2.0"]
        )
        #expect(!safeMCP.isBlocked)
    }

    @Test("Turbo Mode auto-approves safe shell/trusted MCP, but STILL freezes destructive actions with file size metadata")
    func turboModeCannotBypassDestructiveLock() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("uprise-guard-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let targetFile = tempDir.appendingPathComponent("sample.txt")
        let payload = Data(repeating: 0x41, count: 2048)
        try payload.write(to: targetFile)

        let gate = SafetyGate(profile: .turbo)

        // 1. Safe shell command flows automatically in Turbo Mode
        let safeDecision = await gate.authorizeShellCommand("swift build", workingDirectory: tempDir.path)
        #expect(safeDecision.approved == true)

        // 2. Trusted catalog MCP flows automatically in Turbo Mode
        let trustedMCPDecision = await gate.authorizeMCPServerInstallation(
            serverName: "Blender MCP",
            commandSummary: "uvx blender-mcp",
            isFromTrustedCatalog: true
        )
        #expect(trustedMCPDecision.approved == true)

        // 3. Destructive command STILL freezes in Turbo Mode and populates exact path + byte size!
        let authTask = Task {
            await gate.authorizeShellCommand("rm \(targetFile.path)", workingDirectory: tempDir.path)
        }

        // Wait briefly for pending approval card to appear
        for _ in 0..<40 where gate.pendingRequests.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        let pending = try #require(gate.pendingRequests.first)
        #expect(pending.isDestructive == true)
        #expect(pending.destructiveTargets.first?.fullPath == targetFile.standardizedFileURL.path)
        #expect(pending.destructiveTargets.first?.byteSize == 2048)

        // Casual "evet" voice input MUST NOT unlock destructive guard!
        #expect(gate.handleVoiceTranscriptForPendingApproval("evet tamam") == false)
        #expect(!gate.pendingRequests.isEmpty)

        // Explicit Turkish consent phrase unlocks single-use token!
        #expect(gate.handleVoiceTranscriptForPendingApproval("evet kesinlikle silebilirsin") == true)

        let decision = await authTask.value
        #expect(decision.approved == true)
        #expect(decision.permanentDeleteApproved == false)

        // Single-use token works ONCE and cannot be replayed
        let token = try #require(decision.singleUseToken)
        #expect(gate.consumeSingleUseToken(token.token, forActionSummary: token.actionSummary) == true)
        #expect(gate.consumeSingleUseToken(token.token, forActionSummary: token.actionSummary) == false)
    }

    @Test("Quarantine/Trash default moves deleted files safely instead of permanent erase unless explicitly approved")
    func quarantineDefaultProtectsFiles() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("uprise-quarantine-test-\(UUID().uuidString)", isDirectory: true)
        let quarantineDir = tempDir.appendingPathComponent("quarantine", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileA = tempDir.appendingPathComponent("keep_safe.txt")
        try "veri".write(to: fileA, atomically: true, encoding: .utf8)

        let outcome = try DestructiveGuard.executeApprovedDeletion(
            atPath: fileA.path,
            permanentDeleteApproved: false,
            quarantineDirectory: quarantineDir
        )

        #expect(!FileManager.default.fileExists(atPath: fileA.path))
        switch outcome {
        case .movedToTrash(_, let dst), .movedToQuarantine(_, let dst):
            // Clean up trashed/quarantined test artifact
            try? FileManager.default.removeItem(at: dst)
        case .permanentlyDeleted:
            Issue.record("Default deletion must NEVER permanently erase without explicit permanentDeleteApproved!")
        }
    }
}
