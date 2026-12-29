import AppKit
import Foundation

/// Result of launching or focusing an application or opening a file/URL.
public struct NavigationOutcome: Codable, Sendable, Equatable {
    public let success: Bool
    public let method: String
    public let resolvedPath: String?
    public let bundleIdentifier: String?
    public let message: String

    public init(
        success: Bool,
        method: String,
        resolvedPath: String? = nil,
        bundleIdentifier: String? = nil,
        message: String
    ) {
        self.success = success
        self.method = method
        self.resolvedPath = resolvedPath
        self.bundleIdentifier = bundleIdentifier
        self.message = message
    }
}

/// Instantaneous macOS application, file, and URL launcher using NSWorkspace and `mdfind`
/// (Spotlight metadata engine), reserving the visual Spotlight UI (`Cmd+Space`) strictly as a fallback.
public final class SystemNavigator: Sendable {
    private let inputSynthesizer: InputSynthesizer?

    public init(inputSynthesizer: InputSynthesizer? = nil) {
        self.inputSynthesizer = inputSynthesizer
    }

    /// Opens or activates a macOS application by bundle identifier or display name in milliseconds.
    public func openApplication(nameOrBundleID query: String) async -> NavigationOutcome {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return NavigationOutcome(success: false, method: "none", message: "Boş uygulama adı.")
        }

        // 1. Check already-running applications first; use NSWorkspace.openApplication(at:) so macOS sends a
        // native `reopen` (`rapp`) event (reopening closed/minimized windows and switching Spaces cleanly).
        let runningMatch: (bundleID: String?, url: URL?, name: String)? = await MainActor.run {
            let apps = NSWorkspace.shared.runningApplications
            if let match = apps.first(where: {
                $0.bundleIdentifier?.caseInsensitiveCompare(trimmed) == .orderedSame ||
                $0.localizedName?.caseInsensitiveCompare(trimmed) == .orderedSame
            }) {
                if match.bundleURL == nil {
                    match.activate(options: [.activateAllWindows])
                }
                return (match.bundleIdentifier, match.bundleURL, match.localizedName ?? trimmed)
            }
            return nil
        }
        if let runningMatch {
            if let appURL = runningMatch.url {
                let reopened = await launchApplication(at: appURL, method: "NSWorkspace.reopen")
                if reopened.success {
                    return reopened
                }
            }
            await MainActor.run {
                if let app = NSWorkspace.shared.runningApplications.first(where: {
                    $0.bundleIdentifier == runningMatch.bundleID
                }) {
                    app.activate(options: [.activateAllWindows])
                }
            }
            return NavigationOutcome(
                success: true,
                method: "NSRunningApplication.activate",
                resolvedPath: runningMatch.url?.path,
                bundleIdentifier: runningMatch.bundleID,
                message: "\(runningMatch.name) öne getirildi."
            )
        }

        // 2. Lookup by exact bundle identifier via LaunchServices / NSWorkspace.
        if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: trimmed) {
            return await launchApplication(at: appURL, method: "NSWorkspace.bundleID")
        }

        // 3. Direct standard application directories scan.
        if let standardURL = locateStandardApplication(named: trimmed) {
            return await launchApplication(at: standardURL, method: "StandardAppFolder")
        }

        // 4. Spotlight metadata engine (`mdfind`) query in milliseconds without touching UI.
        let escaped = Self.escapeSpotlightLiteral(trimmed)
        let mdfindQuery = "kMDItemContentType == 'com.apple.application-bundle' && (kMDItemDisplayName == '*\(escaped)*'cd || kMDItemFSName == '*\(escaped)*'cd)"
        if let paths = try? await runMdfind(arguments: [mdfindQuery]),
           let bestPath = Self.rankApplicationPaths(paths, query: trimmed).first {
            return await launchApplication(at: URL(fileURLWithPath: bestPath), method: "mdfind")
        }

        return NavigationOutcome(
            success: false,
            method: "NSWorkspace+mdfind",
            message: "'\(trimmed)' uygulaması bulunamadı."
        )
    }

    /// Searches files rapidly via macOS Spotlight index (`mdfind`) without spawning any UI.
    public func findFiles(query: String, inDirectory directory: String? = nil, limit: Int = 20) async -> [String] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        var args: [String] = []
        if let dir = directory, !dir.isEmpty {
            args.append(contentsOf: ["-onlyin", dir])
        }
        if trimmed.contains("==") || trimmed.contains("kMDItem") {
            args.append(trimmed)
        } else {
            args.append(contentsOf: ["-name", trimmed])
        }

        guard let results = try? await runMdfind(arguments: args) else { return [] }
        return Array(results.prefix(max(1, limit)))
    }

    /// Opens a file by direct path or Spotlight `mdfind` query.
    public func openFile(pathOrQuery: String) async -> NavigationOutcome {
        let expanded = (pathOrQuery as NSString).expandingTildeInPath
        if FileManager.default.fileExists(atPath: expanded) {
            let url = URL(fileURLWithPath: expanded)
            let opened = await MainActor.run { NSWorkspace.shared.open(url) }
            return NavigationOutcome(
                success: opened,
                method: "NSWorkspace.openFile",
                resolvedPath: expanded,
                message: opened ? "Dosya açıldı: \(url.lastPathComponent)" : "Dosya açılamadı: \(expanded)"
            )
        }

        let matches = await findFiles(query: pathOrQuery, limit: 5)
        if let first = matches.first {
            let url = URL(fileURLWithPath: first)
            let opened = await MainActor.run { NSWorkspace.shared.open(url) }
            return NavigationOutcome(
                success: opened,
                method: "mdfind+NSWorkspace",
                resolvedPath: first,
                message: opened ? "Dosya bulundu ve açıldı: \(url.lastPathComponent)" : "Dosya açılamadı: \(first)"
            )
        }

        return NavigationOutcome(
            success: false,
            method: "mdfind",
            message: "Dosya bulunamadı: \(pathOrQuery)"
        )
    }

    /// Opens a URL directly in the default browser or a specifically requested browser (e.g. Safari).
    public func openURL(_ urlString: String, preferredBrowser: String? = nil) async -> NavigationOutcome {
        let normalized: String
        if urlString.contains("://") {
            normalized = urlString
        } else {
            normalized = "https://\(urlString)"
        }
        guard let url = URL(string: normalized) else {
            return NavigationOutcome(success: false, method: "NSWorkspace.openURL", message: "Geçersiz URL: \(urlString)")
        }

        if let browser = preferredBrowser, !browser.isEmpty {
            let browserURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: browser)
                ?? locateStandardApplication(named: browser)
            if let browserURL {
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                do {
                    let app = try await NSWorkspace.shared.open([url], withApplicationAt: browserURL, configuration: config)
                    return NavigationOutcome(
                        success: true,
                        method: "NSWorkspace.openURLInBrowser",
                        resolvedPath: browserURL.path,
                        bundleIdentifier: app.bundleIdentifier,
                        message: "\(url.absoluteString) adresi \(browser) ile açıldı."
                    )
                } catch {
                    return NavigationOutcome(
                        success: false,
                        method: "NSWorkspace.openURLInBrowser",
                        message: "Tarayıcıda açılamadı: \(error.localizedDescription)"
                    )
                }
            }
        }

        let opened = await MainActor.run { NSWorkspace.shared.open(url) }
        return NavigationOutcome(
            success: opened,
            method: "NSWorkspace.openURL",
            message: opened ? "URL açıldı: \(url.absoluteString)" : "URL açılamadı: \(url.absoluteString)"
        )
    }

    /// Switches macOS Spaces (Desktops) reliably using native HID Control+Arrow/Digit sequences
    /// (with Mission Control app launch for `mission_control`) and waits cleanly for the Space transition animation.
    public func switchDesktop(direction: String, count: Int = 1) async throws -> NavigationOutcome {
        let norm = direction.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let steps = max(1, min(8, count))

        if norm == "mission_control" || norm == "missioncontrol" || norm == "overview" {
            let mcURL = URL(fileURLWithPath: "/System/Applications/Mission Control.app")
            if FileManager.default.fileExists(atPath: mcURL.path) {
                let outcome = await launchApplication(at: mcURL, method: "MissionControlApp")
                try await Task.sleep(for: .milliseconds(350))
                return outcome
            }
            if let synth = inputSynthesizer {
                try await synth.pressShortcut(key: "up", modifiers: ["ctrl"])
                try await Task.sleep(for: .milliseconds(350))
                return NavigationOutcome(success: true, method: "HID.Ctrl+Up", message: "Mission Control açıldı.")
            }
        }

        guard let synthesizer = inputSynthesizer else {
            return NavigationOutcome(
                success: false,
                method: "switchDesktop",
                message: "Masaüstü değiştirmek için InputSynthesizer yapılandırılmadı."
            )
        }

        // Direct numbered Desktop 1...9 (`Ctrl+1` ... `Ctrl+9`)
        if let digit = Self.extractDesktopNumber(from: norm) {
            try await synthesizer.pressShortcut(key: String(digit), modifiers: ["ctrl"])
            try await Task.sleep(for: .milliseconds(450))
            return NavigationOutcome(
                success: true,
                method: "HID.Ctrl+\(digit)",
                message: "Masaüstü \(digit) konumuna geçildi."
            )
        }

        let arrowKey: String
        let appleScriptKeyCode: Int
        let label: String
        switch norm {
        case "left", "prev", "previous", "sol", "sola", "onceki", "önceki":
            arrowKey = "left"
            appleScriptKeyCode = 123
            label = "sola"
        case "right", "next", "sag", "sağ", "saga", "sağa", "sonraki":
            arrowKey = "right"
            appleScriptKeyCode = 124
            label = "sağa"
        case "app_expose", "expose", "down":
            arrowKey = "down"
            appleScriptKeyCode = 125
            label = "App Exposé"
        default:
            return NavigationOutcome(
                success: false,
                method: "switchDesktop",
                message: "Geçersiz masaüstü yönü: '\(direction)'. Kullanım: left, right, mission_control, desktop_1..desktop_9."
            )
        }

        var usedFallback = false
        for i in 0..<steps {
            let beforeWindows = Self.currentOnScreenWindowSignature()
            // System Events Control+Arrow reliably triggers WindowServer Space transitions without ever touching HID modifier state.
            let scriptResult = try? await runAppleScript("tell application \"System Events\" to key code \(appleScriptKeyCode) using control down")
            try await Task.sleep(for: .milliseconds(340))

            let afterWindows = Self.currentOnScreenWindowSignature()
            if scriptResult == nil || beforeWindows == afterWindows {
                usedFallback = true
                try await synthesizer.pressShortcut(key: arrowKey, modifiers: ["ctrl"])
                try await Task.sleep(for: .milliseconds(320))
            } else if i + 1 < steps {
                try await Task.sleep(for: .milliseconds(160))
            }
        }

        return NavigationOutcome(
            success: true,
            method: usedFallback ? "HID.Ctrl+\(arrowKey)" : "SystemEvents.Ctrl+\(arrowKey)",
            message: "Masaüstü \(steps) adım \(label) değiştirildi."
        )
    }

    private static func currentOnScreenWindowSignature() -> Set<Int> {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var ids: Set<Int> = []
        for info in list {
            let layer = (info[kCGWindowLayer as String] as? Int) ?? 0
            if layer == 0, let num = info[kCGWindowNumber as String] as? Int {
                ids.insert(num)
            }
        }
        return ids
    }

    private func runAppleScript(_ script: String) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", script]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = Pipe()
            process.terminationHandler = { _ in
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                continuation.resume(returning: String(data: data, encoding: .utf8) ?? "")
            }
            do {
                try process.run()
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }

    private static func extractDesktopNumber(from raw: String) -> Int? {
        if let direct = Int(raw), (1...9).contains(direct) {
            return direct
        }
        for prefix in ["desktop_", "desktop", "space_", "space", "masaustu_", "masaüstü_", "masaustu", "masaüstü"] {
            if raw.hasPrefix(prefix) {
                let tail = String(raw.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                if let n = Int(tail), (1...9).contains(n) {
                    return n
                }
            }
        }
        return nil
    }

    /// Visual Spotlight (`Cmd+Space`) fallback — strictly reserved for cases requiring visual search UI.
    public func openViaSpotlightUI(query: String) async throws -> NavigationOutcome {
        guard let synthesizer = inputSynthesizer else {
            return NavigationOutcome(
                success: false,
                method: "SpotlightUI",
                message: "Spotlight UI yedeği için InputSynthesizer yapılandırılmadı."
            )
        }
        try await synthesizer.pressShortcut(key: "space", modifiers: ["cmd"])
        try await Task.sleep(for: .milliseconds(250))
        try await synthesizer.typeText(query)
        try await Task.sleep(for: .milliseconds(220))
        try await synthesizer.pressShortcut(key: "return")
        return NavigationOutcome(
            success: true,
            method: "SpotlightUI",
            message: "Spotlight arayüzü üzerinden arandı ve açıldı: \(query)"
        )
    }

    // MARK: - Private Helpers

    private func launchApplication(at url: URL, method: String) async -> NavigationOutcome {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        do {
            let app = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
            return NavigationOutcome(
                success: true,
                method: method,
                resolvedPath: url.path,
                bundleIdentifier: app.bundleIdentifier,
                message: "\(app.localizedName ?? url.deletingPathExtension().lastPathComponent) açıldı."
            )
        } catch {
            return NavigationOutcome(
                success: false,
                method: method,
                resolvedPath: url.path,
                message: "Uygulama açılamadı (\(url.lastPathComponent)): \(error.localizedDescription)"
            )
        }
    }

    private func locateStandardApplication(named query: String) -> URL? {
        let cleanName = query.hasSuffix(".app") ? query : "\(query).app"
        let homeApps = (NSHomeDirectory() as NSString).appendingPathComponent("Applications")
        let searchRoots = [
            "/Applications",
            "/System/Applications",
            "/System/Applications/Utilities",
            homeApps
        ]

        let fm = FileManager.default
        for root in searchRoots {
            let exact = (root as NSString).appendingPathComponent(cleanName)
            if fm.fileExists(atPath: exact) {
                return URL(fileURLWithPath: exact)
            }
            if let entries = try? fm.contentsOfDirectory(atPath: root) {
                if let ciMatch = entries.first(where: {
                    $0.caseInsensitiveCompare(cleanName) == .orderedSame ||
                    ($0.hasSuffix(".app") && $0.dropLast(4).caseInsensitiveCompare(query) == .orderedSame)
                }) {
                    return URL(fileURLWithPath: (root as NSString).appendingPathComponent(ciMatch))
                }
            }
        }
        return nil
    }

    private func runMdfind(arguments: [String]) async throws -> [String] {
        try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
            process.arguments = arguments

            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = Pipe()

            process.terminationHandler = { _ in
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                let output = String(data: data, encoding: .utf8) ?? ""
                let lines = output
                    .split(whereSeparator: \.isNewline)
                    .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                continuation.resume(returning: lines)
            }

            do {
                try process.run()
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }

    private static func escapeSpotlightLiteral(_ input: String) -> String {
        input
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
    }

    private static func rankApplicationPaths(_ paths: [String], query: String) -> [String] {
        let lowerQuery = query.lowercased()
        return paths.sorted { lhs, rhs in
            let lName = URL(fileURLWithPath: lhs).deletingPathExtension().lastPathComponent.lowercased()
            let rName = URL(fileURLWithPath: rhs).deletingPathExtension().lastPathComponent.lowercased()
            let lExact = (lName == lowerQuery)
            let rExact = (rName == lowerQuery)
            if lExact != rExact { return lExact }

            let lInApps = lhs.hasPrefix("/Applications/") || lhs.hasPrefix("/System/Applications/")
            let rInApps = rhs.hasPrefix("/Applications/") || rhs.hasPrefix("/System/Applications/")
            if lInApps != rInApps { return lInApps }

            return lhs.count < rhs.count
        }
    }
}
