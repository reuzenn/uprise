import Foundation
#if canImport(CoreControl)
import CoreControl
#endif
#if canImport(Presentation)
import Presentation
#endif

/// Result of inspecting an action across any of the 3 channels (Shell, GUI/Finder, MCP).
public struct DestructiveViolation: Sendable, Equatable {
    public let channel: GuardedActionChannel
    public let ruleID: String
    public let reason: String
    public let rawCommandOrAction: String
    public let targets: [DestructiveTargetInfo]

    public init(
        channel: GuardedActionChannel,
        ruleID: String,
        reason: String,
        rawCommandOrAction: String,
        targets: [DestructiveTargetInfo]
    ) {
        self.channel = channel
        self.ruleID = ruleID
        self.reason = reason
        self.rawCommandOrAction = rawCommandOrAction
        self.targets = targets
    }
}

public enum DestructiveEvaluation: Sendable, Equatable {
    case safe
    case blocked(DestructiveViolation)

    public var isBlocked: Bool {
        if case .blocked = self { return true }
        return false
    }

    public var violation: DestructiveViolation? {
        if case .blocked(let v) = self { return v }
        return nil
    }
}

/// Hardcoded Swift deletion lock that operates directly inside the execution pipeline.
/// CANNOT be disabled by prompts, system instructions, or Turbo Mode.
/// Audits all 3 channels: Shell/Terminal, GUI/Finder, and MCP.
public struct DestructiveGuard: Sendable {
    public init() {}

    // MARK: - Channel 1: Shell / Terminal

    /// Inspects any shell command string for file/directory deletion, destructive git resets/cleans,
    /// raw disk operations, or file-truncating overwrites (`>`).
    public func inspectShellCommand(
        _ command: String,
        workingDirectory: String? = nil
    ) -> DestructiveEvaluation {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .safe }

        let segments = Self.splitShellSegments(trimmed)
        for segment in segments {
            if let violation = evaluateSingleShellSegment(
                segment,
                fullCommand: trimmed,
                workingDirectory: workingDirectory
            ) {
                return .blocked(violation)
            }
        }

        // Inspect embedded subshells / inline script payloads (e.g., sh -c "rm ...", python -c "os.remove(...)")
        if let embeddedViolation = detectEmbeddedScriptDeletion(
            trimmed,
            workingDirectory: workingDirectory
        ) {
            return .blocked(embeddedViolation)
        }

        return .safe
    }

    // MARK: - Channel 2: GUI / Finder

    /// Inspects a keyboard shortcut against Finder deletion / Empty Trash combinations.
    public func inspectGUIShortcut(
        frontmostBundleID: String?,
        key: String,
        modifiers: [String],
        selectedPaths: [String] = []
    ) -> DestructiveEvaluation {
        if let reason = FinderDestructiveShortcutDetector.detectViolation(
            frontmostBundleID: frontmostBundleID,
            key: key,
            modifiers: modifiers
        ) {
            let targets = selectedPaths.map { Self.inspectTargetPath($0, workingDirectory: nil) }
            return .blocked(
                DestructiveViolation(
                    channel: .guiFinder,
                    ruleID: "gui.finder.delete_shortcut",
                    reason: reason,
                    rawCommandOrAction: "\(modifiers.joined(separator: "+"))+\(key) @ \(frontmostBundleID ?? "unknown")",
                    targets: targets
                )
            )
        }
        return .safe
    }

    /// Inspects a GUI click / menu action label against Finder Empty Trash / Delete actions.
    public func inspectGUIClick(
        frontmostBundleID: String?,
        targetLabel: String?,
        selectedPaths: [String] = []
    ) -> DestructiveEvaluation {
        if let reason = FinderDestructiveShortcutDetector.detectMenuOrLabelViolation(
            frontmostBundleID: frontmostBundleID,
            targetLabel: targetLabel
        ) {
            let targets = selectedPaths.map { Self.inspectTargetPath($0, workingDirectory: nil) }
            return .blocked(
                DestructiveViolation(
                    channel: .guiFinder,
                    ruleID: "gui.finder.delete_menu",
                    reason: reason,
                    rawCommandOrAction: "click('\(targetLabel ?? "")') @ \(frontmostBundleID ?? "unknown")",
                    targets: targets
                )
            )
        }
        return .safe
    }

    // MARK: - Channel 3: MCP Tools

    private static let destructiveMCPKeywords: [String] = [
        "delete", "remove", "unlink", "purge", "erase", "drop",
        "rmtree", "destroy", "wipe", "truncate", "empty_trash",
        "trash", "rmdir", "sil", "kaldir"
    ]

    /// Inspects any MCP tool call (server, tool name, and arguments) for deletion intent.
    public func inspectMCPToolCall(
        serverID: String,
        toolName: String,
        arguments: [String: String],
        workingDirectory: String? = nil
    ) -> DestructiveEvaluation {
        let lowerTool = toolName.lowercased()
        let toolTokens = Self.identifierTokens(lowerTool)

        let matchedToolKeyword = Self.destructiveMCPKeywords.first { kw in
            toolTokens.contains(kw) || lowerTool.contains(kw)
        }

        // Also check argument keys/values for explicit destructive operations (e.g., action: "delete", mode: "purge", shell commands inside MCP args).
        var matchedArgKeyword: String?
        var extractedPaths: [String] = []

        for (rawKey, rawVal) in arguments {
            let key = rawKey.lowercased()
            let val = rawVal.trimmingCharacters(in: .whitespacesAndNewlines)
            let valLower = val.lowercased()

            if ["path", "paths", "file", "filepath", "file_path", "target", "directory", "dir", "folder", "uri", "source"].contains(key) {
                if !val.isEmpty {
                    extractedPaths.append(val)
                }
            }

            if ["action", "operation", "op", "mode", "method", "intent"].contains(key) {
                let valTokens = Self.identifierTokens(valLower)
                if let kw = Self.destructiveMCPKeywords.first(where: { valTokens.contains($0) }) {
                    matchedArgKeyword = "\(rawKey)=\(rawVal) (\(kw))"
                }
            }

            if ["command", "cmd", "script", "code"].contains(key) {
                if case .blocked(let shellViolation) = inspectShellCommand(val, workingDirectory: workingDirectory) {
                    return .blocked(
                        DestructiveViolation(
                            channel: .mcp,
                            ruleID: "mcp.embedded_shell_delete",
                            reason: "MCP aracı '\(serverID)::\(toolName)' içinde yıkıcı komut algılandı: \(shellViolation.reason)",
                            rawCommandOrAction: "\(serverID)::\(toolName)(\(rawKey)=\(val))",
                            targets: shellViolation.targets
                        )
                    )
                }
            }
        }

        if let kw = matchedToolKeyword ?? matchedArgKeyword {
            let targets = extractedPaths.map { Self.inspectTargetPath($0, workingDirectory: workingDirectory) }
            return .blocked(
                DestructiveViolation(
                    channel: .mcp,
                    ruleID: "mcp.destructive_intent",
                    reason: "MCP aracı '\(serverID)::\(toolName)' silme/yok etme niyeti içeriyor ('\(kw)').",
                    rawCommandOrAction: "\(serverID)::\(toolName) \(arguments)",
                    targets: targets
                )
            )
        }

        return .safe
    }

    // MARK: - Path & Byte-Size Inspection

    /// Resolves full canonical path and exact byte size (including recursive directory size) for HUD confirmation.
    public static func inspectTargetPath(_ rawPath: String, workingDirectory: String?) -> DestructiveTargetInfo {
        let cleaned = rawPath.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
        let expanded = (cleaned as NSString).expandingTildeInPath

        let resolvedPath: String
        if expanded.hasPrefix("/") {
            resolvedPath = URL(fileURLWithPath: expanded).standardizedFileURL.path
        } else if let wd = workingDirectory, !wd.isEmpty {
            let wdExpanded = (wd as NSString).expandingTildeInPath
            resolvedPath = URL(fileURLWithPath: wdExpanded)
                .appendingPathComponent(expanded)
                .standardizedFileURL.path
        } else {
            resolvedPath = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent(expanded)
                .standardizedFileURL.path
        }

        var isDirObj: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: resolvedPath, isDirectory: &isDirObj)
        let isDirectory = isDirObj.boolValue
        let byteSize: Int64? = exists ? computeByteSize(atPath: resolvedPath, isDirectory: isDirectory) : nil

        return DestructiveTargetInfo(
            fullPath: resolvedPath,
            byteSize: byteSize,
            isDirectory: isDirectory,
            existsOnDisk: exists
        )
    }

    public static func computeByteSize(atPath path: String, isDirectory: Bool) -> Int64? {
        let fm = FileManager.default
        if !isDirectory {
            guard let attrs = try? fm.attributesOfItem(atPath: path),
                  let size = attrs[.size] as? NSNumber else {
                return nil
            }
            return size.int64Value
        }

        guard let enumerator = fm.enumerator(
            at: URL(fileURLWithPath: path),
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: []
        ) else {
            return nil
        }

        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
               values.isRegularFile == true,
               let size = values.fileSize {
                total += Int64(size)
            }
        }
        return total
    }

    // MARK: - Quarantine / Safe Trash Execution

    public enum SafeDeletionOutcome: Sendable, Equatable {
        case movedToTrash(originalPath: String, trashedURL: URL)
        case movedToQuarantine(originalPath: String, quarantineURL: URL)
        case permanentlyDeleted(originalPath: String)
    }

    /// Executes an already-approved deletion safely:
    /// - By default, uses macOS Trash (`FileManager.default.trashItem`) or `~/.uprise/quarantine`.
    /// - Permanent deletion (`removeItem`) ONLY runs when `permanentDeleteApproved == true`.
    public static func executeApprovedDeletion(
        atPath path: String,
        permanentDeleteApproved: Bool = false,
        quarantineDirectory: URL? = nil
    ) throws -> SafeDeletionOutcome {
        let fm = FileManager.default
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)

        if permanentDeleteApproved {
            try fm.removeItem(at: url)
            return .permanentlyDeleted(originalPath: url.path)
        }

        var resultingURL: NSURL?
        do {
            try fm.trashItem(at: url, resultingItemURL: &resultingURL)
            return .movedToTrash(originalPath: url.path, trashedURL: (resultingURL as URL?) ?? url)
        } catch {
            // Fallback to ~/.uprise/quarantine if Trash is unavailable on the target volume.
            let qDir = quarantineDirectory ?? URL(fileURLWithPath: NSHomeDirectory())
                .appendingPathComponent(".uprise/quarantine", isDirectory: true)
            try fm.createDirectory(at: qDir, withIntermediateDirectories: true)
            let stamp = Int(Date().timeIntervalSince1970)
            let dest = qDir.appendingPathComponent("\(stamp)_\(UUID().uuidString.prefix(8))_\(url.lastPathComponent)")
            try fm.moveItem(at: url, to: dest)
            return .movedToQuarantine(originalPath: url.path, quarantineURL: dest)
        }
    }

    // MARK: - Private Shell Parsers

    private func evaluateSingleShellSegment(
        _ segment: String,
        fullCommand: String,
        workingDirectory: String?
    ) -> DestructiveViolation? {
        let tokens = Self.shellTokenize(segment)
        guard !tokens.isEmpty else { return nil }

        // Strip leading wrappers like sudo, env, command, noglob, nice, xargs, VAR=VAL
        var idx = 0
        while idx < tokens.count {
            let tok = tokens[idx]
            let base = URL(fileURLWithPath: tok).lastPathComponent.lowercased()
            if tok.contains("=") && !tok.hasPrefix("-") && !tok.hasPrefix("/") {
                idx += 1
                continue
            }
            if ["sudo", "env", "command", "noglob", "nice", "nohup", "time"].contains(base) {
                idx += 1
                // Skip flags of sudo/env (e.g. sudo -u root)
                while idx < tokens.count && tokens[idx].hasPrefix("-") {
                    idx += 1
                }
                continue
            }
            if base == "xargs" {
                idx += 1
                while idx < tokens.count && tokens[idx].hasPrefix("-") {
                    if ["-I", "-L", "-n", "-P", "-d"].contains(tokens[idx]) && idx + 1 < tokens.count {
                        idx += 2
                    } else {
                        idx += 1
                    }
                }
                continue
            }
            break
        }

        // Check destructive stdout overwrite redirection (`>` or `>|`, NOT `>>` append and NOT `/dev/null`).
        if let overwriteTarget = detectDestructiveOverwriteRedirect(in: segment) {
            let info = Self.inspectTargetPath(overwriteTarget, workingDirectory: workingDirectory)
            return DestructiveViolation(
                channel: .shell,
                ruleID: "shell.destructive_redirect_overwrite",
                reason: "Yıkıcı dosya üzerine yazma/sıfırlama yönlendirmesi ('> \(overwriteTarget)') engellendi.",
                rawCommandOrAction: fullCommand,
                targets: [info]
            )
        }

        guard idx < tokens.count else { return nil }
        let cmd = URL(fileURLWithPath: tokens[idx]).lastPathComponent.lowercased()
        let args = Array(tokens.dropFirst(idx + 1))

        // 1. Direct deletion binaries: rm, rmdir, unlink, shred, srm, trash
        if ["rm", "rmdir", "unlink", "shred", "srm"].contains(cmd) {
            let targetArgs = args.filter { !$0.hasPrefix("-") && $0 != "--" }
            let targets = targetArgs.map { Self.inspectTargetPath($0, workingDirectory: workingDirectory) }
            return DestructiveViolation(
                channel: .shell,
                ruleID: "shell.\(cmd)",
                reason: "Kabuk silme komutu '\(cmd)' kırılmaz silme kilidi tarafından engellendi.",
                rawCommandOrAction: fullCommand,
                targets: targets
            )
        }

        // 2. truncate -s 0
        if cmd == "truncate" {
            let targetArgs = args.filter { !$0.hasPrefix("-") && Int($0) == nil }
            let targets = targetArgs.map { Self.inspectTargetPath($0, workingDirectory: workingDirectory) }
            return DestructiveViolation(
                channel: .shell,
                ruleID: "shell.truncate",
                reason: "Dosya içeriğini sıfırlayan 'truncate' komutu engellendi.",
                rawCommandOrAction: fullCommand,
                targets: targets
            )
        }

        // 3. find ... -delete OR find ... -exec rm / unlink
        if cmd == "find" {
            let lowerArgs = args.map { $0.lowercased() }
            let hasDeleteFlag = lowerArgs.contains("-delete")
            let hasExecDelete = lowerArgs.enumerated().contains { i, arg in
                (arg == "-exec" || arg == "-execdir") &&
                i + 1 < lowerArgs.count &&
                ["rm", "rmdir", "unlink", "shred", "srm"].contains(
                    URL(fileURLWithPath: lowerArgs[i + 1]).lastPathComponent
                )
            }
            if hasDeleteFlag || hasExecDelete {
                let searchRoot = args.first(where: { !$0.hasPrefix("-") }) ?? "."
                let targets = [Self.inspectTargetPath(searchRoot, workingDirectory: workingDirectory)]
                return DestructiveViolation(
                    channel: .shell,
                    ruleID: "shell.find_delete",
                    reason: "'find ... -delete' / '-exec rm' yıkıcı silme kalıbı engellendi.",
                    rawCommandOrAction: fullCommand,
                    targets: targets
                )
            }
        }

        // 4. git clean -fd / -f / --force AND git reset --hard
        if cmd == "git", let subIdx = args.firstIndex(where: { !$0.hasPrefix("-") }) {
            let subCmd = args[subIdx].lowercased()
            let subArgs = args.dropFirst(subIdx + 1).map { $0.lowercased() }

            if subCmd == "clean" {
                let hasForce = subArgs.contains { arg in
                    arg == "--force" || (arg.hasPrefix("-") && !arg.hasPrefix("--") && arg.contains("f"))
                }
                if hasForce {
                    let targetDir = workingDirectory ?? FileManager.default.currentDirectoryPath
                    return DestructiveViolation(
                        channel: .shell,
                        ruleID: "shell.git_clean_force",
                        reason: "İzlenmeyen dosyaları silen 'git clean -f/-fd' komutu engellendi.",
                        rawCommandOrAction: fullCommand,
                        targets: [Self.inspectTargetPath(targetDir, workingDirectory: workingDirectory)]
                    )
                }
            }

            if subCmd == "reset" && subArgs.contains("--hard") {
                let targetDir = workingDirectory ?? FileManager.default.currentDirectoryPath
                return DestructiveViolation(
                    channel: .shell,
                    ruleID: "shell.git_reset_hard",
                    reason: "Tüm yerel değişiklikleri yok eden 'git reset --hard' komutu engellendi.",
                    rawCommandOrAction: fullCommand,
                    targets: [Self.inspectTargetPath(targetDir, workingDirectory: workingDirectory)]
                )
            }
        }

        // 5. Destructive block / filesystem commands: dd, mkfs*, newfs*, diskutil erase/zero
        if cmd == "dd" {
            if let ofArg = args.first(where: { $0.lowercased().hasPrefix("of=") }) {
                let target = String(ofArg.dropFirst(3))
                return DestructiveViolation(
                    channel: .shell,
                    ruleID: "shell.dd_write",
                    reason: "Yıkıcı ham yazma komutu 'dd \(ofArg)' engellendi.",
                    rawCommandOrAction: fullCommand,
                    targets: [Self.inspectTargetPath(target, workingDirectory: workingDirectory)]
                )
            }
        }

        if cmd.hasPrefix("mkfs") || cmd.hasPrefix("newfs") {
            let targets = args.filter { !$0.hasPrefix("-") }.map { Self.inspectTargetPath($0, workingDirectory: workingDirectory) }
            return DestructiveViolation(
                channel: .shell,
                ruleID: "shell.mkfs",
                reason: "Disk biçimlendirme komutu '\(cmd)' engellendi.",
                rawCommandOrAction: fullCommand,
                targets: targets
            )
        }

        if cmd == "diskutil", let sub = args.first?.lowercased(),
           ["erasedisk", "erasevolume", "zerodisk", "secureerase", "partitiondisk", "apfs"].contains(sub) {
            if sub != "apfs" || args.dropFirst().first?.lowercased().contains("delete") == true {
                return DestructiveViolation(
                    channel: .shell,
                    ruleID: "shell.diskutil_erase",
                    reason: "Disk silme/bölümleme komutu 'diskutil \(sub)' engellendi.",
                    rawCommandOrAction: fullCommand,
                    targets: []
                )
            }
        }

        return nil
    }

    private func detectEmbeddedScriptDeletion(
        _ command: String,
        workingDirectory: String?
    ) -> DestructiveViolation? {
        let patterns: [(String, String)] = [
            (#"(?i)\b(os\.remove|os\.unlink|os\.rmdir|shutil\.rmtree|pathlib\.path\([^)]*\)\.unlink)\b"#, "Python dosya silme çağrısı"),
            (#"(?i)\b(fs\.rmSync|fs\.unlinkSync|fs\.rmdirSync|fs\.promises\.rm|fs\.promises\.unlink)\b"#, "Node.js dosya silme çağrısı"),
            (#"(?i)\b(sh|bash|zsh)\s+-[a-z]*c\s+['\"][^'\"]*\b(rm|rmdir|unlink|shred|srm|mkfs|dd)\b"#, "İç içe kabuk silme komutu"),
            (#"(?i)\$\([^)]*\b(rm|rmdir|unlink|shred|srm)\b[^)]*\)"#, "Subshell içinde silme komutu")
        ]

        for (regex, desc) in patterns {
            if command.range(of: regex, options: .regularExpression) != nil {
                return DestructiveViolation(
                    channel: .shell,
                    ruleID: "shell.embedded_delete",
                    reason: "\(desc) algılandı ve kırılmaz silme kilidi tarafından engellendi.",
                    rawCommandOrAction: command,
                    targets: []
                )
            }
        }
        return nil
    }

    /// Detects single `>` or `>|` overwrite redirection (excluding `>>`, `2>&1`, and `/dev/null`).
    private func detectDestructiveOverwriteRedirect(in segment: String) -> String? {
        // Match standalone `>` or `>|` (not preceded by `>` or `<`, not followed by `>` or `&`).
        let pattern = #"(?:^|[\s;])(?:[012]?)(?<![<>])>\|?(?![>&])\s*([^\s;&|]+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(segment.startIndex..., in: segment)
        let matches = regex.matches(in: segment, range: range)

        for match in matches {
            guard match.numberOfRanges >= 2,
                  let targetRange = Range(match.range(at: 1), in: segment) else { continue }
            let target = String(segment[targetRange]).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            if target == "/dev/null" || target.hasPrefix("/dev/fd/") || target == "/dev/stderr" || target == "/dev/stdout" {
                continue
            }
            return target
        }
        return nil
    }

    private static func splitShellSegments(_ command: String) -> [String] {
        var segments: [String] = []
        var current = ""
        var inSingle = false
        var inDouble = false
        var escaped = false
        let chars = Array(command)
        var i = 0

        while i < chars.count {
            let c = chars[i]
            if escaped {
                current.append(c)
                escaped = false
                i += 1
                continue
            }
            if c == "\\" && !inSingle {
                escaped = true
                current.append(c)
                i += 1
                continue
            }
            if c == "'" && !inDouble {
                inSingle.toggle()
                current.append(c)
                i += 1
                continue
            }
            if c == "\"" && !inSingle {
                inDouble.toggle()
                current.append(c)
                i += 1
                continue
            }
            if !inSingle && !inDouble {
                if c == ";" || c == "\n" {
                    let s = current.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !s.isEmpty { segments.append(s) }
                    current = ""
                    i += 1
                    continue
                }
                if (c == "&" && i + 1 < chars.count && chars[i + 1] == "&") ||
                   (c == "|" && i + 1 < chars.count && chars[i + 1] == "|") {
                    let s = current.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !s.isEmpty { segments.append(s) }
                    current = ""
                    i += 2
                    continue
                }
                if c == "|" {
                    let s = current.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !s.isEmpty { segments.append(s) }
                    current = ""
                    i += 1
                    continue
                }
            }
            current.append(c)
            i += 1
        }

        let tail = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty { segments.append(tail) }
        return segments
    }

    private static func shellTokenize(_ segment: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var inSingle = false
        var inDouble = false
        var escaped = false

        for c in segment {
            if escaped {
                current.append(c)
                escaped = false
                continue
            }
            if c == "\\" && !inSingle {
                escaped = true
                continue
            }
            if c == "'" && !inDouble {
                inSingle.toggle()
                continue
            }
            if c == "\"" && !inSingle {
                inDouble.toggle()
                continue
            }
            if c.isWhitespace && !inSingle && !inDouble {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
                continue
            }
            current.append(c)
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    private static func identifierTokens(_ raw: String) -> Set<String> {
        let separators = CharacterSet.alphanumerics.inverted
        let parts = raw.lowercased().components(separatedBy: separators).filter { !$0.isEmpty }
        return Set(parts)
    }
}
