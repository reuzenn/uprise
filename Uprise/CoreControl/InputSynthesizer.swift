import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import os

/// Errors thrown by InputSynthesizer during guarded input execution.
public enum InputSynthesisError: Error, LocalizedError, Sendable, Equatable {
    case haltedByKillSwitch(KillSwitchTriggerReason?)
    case focusGuardFailed(expectedBundleID: String, actualBundleID: String?)
    case blockedByDestructiveGuard(reason: String)
    case unknownKey(String)
    case eventCreationFailed

    public var errorDescription: String? {
        switch self {
        case .haltedByKillSwitch(let reason):
            return "Girdi sentezi kill switch tarafından durduruldu (\(reason?.rawValue ?? "bilinmiyor"))."
        case .focusGuardFailed(let expected, let actual):
            return "FocusGuard doğrulaması başarısız: beklenen '\(expected)', öndeki '\(actual ?? "yok")'."
        case .blockedByDestructiveGuard(let reason):
            return "Kırılmaz Silme Kilidi tarafından engellendi: \(reason)"
        case .unknownKey(let key):
            return "Tanınmayan klavye tuşu: '\(key)'"
        case .eventCreationFailed:
            return "CGEvent oluşturulamadı (Erişilebilirlik iznini kontrol edin)."
        }
    }
}

/// Protocol allowing SafetyGate to verify and consume single-use approval tokens for GUI destructive actions.
/// If no validator is attached, InputSynthesizer fails closed and NEVER allows Finder deletion shortcuts.
public protocol DestructiveApprovalTokenVerifier: Sendable {
    func consumeSingleUseToken(_ token: String, forActionSummary summary: String) -> Bool
}

/// Pure classifier for macOS GUI/Finder destructive keyboard shortcuts (Channel 2 of the unbypassable deletion lock).
public struct FinderDestructiveShortcutDetector: Sendable {
    public static let finderBundleIdentifier = "com.apple.finder"

    /// Returns a human-readable violation reason if the shortcut is a Finder delete or Empty Trash action.
    public static func detectViolation(
        frontmostBundleID: String?,
        key: String,
        modifiers: [String]
    ) -> String? {
        guard let bundle = frontmostBundleID?.lowercased(),
              bundle == finderBundleIdentifier else {
            return nil
        }

        let normalizedKey = key.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedMods = Set(modifiers.map { $0.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) })
        let hasCommand = normalizedMods.contains("cmd") || normalizedMods.contains("command") || normalizedMods.contains("meta")
        let hasOption = normalizedMods.contains("opt") || normalizedMods.contains("option") || normalizedMods.contains("alt")
        let hasShift = normalizedMods.contains("shift")

        let isBackspaceOrDelete = [
            "backspace", "delete", "del", "forwarddelete", "forward_delete", "⌫", "⌦"
        ].contains(normalizedKey)

        if hasCommand && isBackspaceOrDelete {
            if hasShift && hasOption {
                return "Finder: Çöp Kutusunu Onaysız Boşaltma (Cmd+Option+Shift+Backspace) engellendi."
            }
            if hasShift {
                return "Finder: Çöp Kutusunu Boşaltma (Cmd+Shift+Backspace) engellendi."
            }
            if hasOption {
                return "Finder: Kalıcı Anında Silme (Cmd+Option+Backspace) engellendi."
            }
            return "Finder: Çöpe Taşıma / Silme (Cmd+Backspace) engellendi."
        }

        return nil
    }

    /// Detects destructive Finder menu labels such as "Çöpü Boşalt" / "Empty Trash" / "Delete Immediately".
    public static func detectMenuOrLabelViolation(
        frontmostBundleID: String?,
        targetLabel: String?
    ) -> String? {
        guard let bundle = frontmostBundleID?.lowercased(),
              bundle == finderBundleIdentifier,
              let label = targetLabel?.lowercased() else {
            return nil
        }
        let forbiddenPhrases = [
            "çöpü boşalt",
            "çöp sepetini boşalt",
            "empty trash",
            "empty bin",
            "hemen sil",
            "delete immediately",
            "çöpe taşı",
            "move to trash",
            "move to bin"
        ]
        if let matched = forbiddenPhrases.first(where: { label.contains($0) }) {
            return "Finder GUI silme eylemi engellendi ('\(matched)')."
        }
        return nil
    }
}

/// Snapshot of NSPasteboard contents so long/code paste operations restore the user's clipboard cleanly.
private struct PasteboardSnapshot: Sendable {
    struct ItemRepresentation: Sendable {
        let type: String
        let data: Data
    }
    let items: [[ItemRepresentation]]
}

/// Human-like macOS input synthesizer:
/// - 120 Hz quadratic Bézier mouse trajectories with ease-out velocity profile.
/// - Full Turkish Q & Unicode input (`CGEventKeyboardSetUnicodeString` for short text; pasteboard backup + Cmd+V + restore for long/code text).
/// - FocusGuard ensuring the target app is frontmost before any keyboard synthesis.
/// - Sub-1 ms KillSwitchTap check on every single tick and keystroke.
/// - Hardcoded Finder deletion shortcut blocker (unbypassable even in Turbo Mode without a single-use approval token).
public final class InputSynthesizer: @unchecked Sendable {
    private let mapper: CoordinateMapper
    private let killSwitch: KillSwitchTap
    private let configLock: OSAllocatedUnfairLock<Config>
    private let tokenVerifierLock = OSAllocatedUnfairLock<(any DestructiveApprovalTokenVerifier)?>(initialState: nil)

    public struct Config: Sendable {
        /// Multiplier on movement speed (1.0 = natural human speed, 2.0 = 2x faster, 0.5 = slower).
        public var cursorSpeedMultiplier: Double
        /// Maximum character count typed via CGEventKeyboardSetUnicodeString before switching to pasteboard-preserving Cmd+V.
        public var unicodeDirectTypingLimit: Int

        public init(cursorSpeedMultiplier: Double = 1.0, unicodeDirectTypingLimit: Int = 40) {
            self.cursorSpeedMultiplier = max(0.25, min(4.0, cursorSpeedMultiplier))
            self.unicodeDirectTypingLimit = max(1, unicodeDirectTypingLimit)
        }
    }

    public init(
        mapper: CoordinateMapper = CoordinateMapper(),
        killSwitch: KillSwitchTap,
        config: Config = Config(),
        tokenVerifier: (any DestructiveApprovalTokenVerifier)? = nil
    ) {
        self.mapper = mapper
        self.killSwitch = killSwitch
        self.configLock = OSAllocatedUnfairLock(initialState: config)
        self.tokenVerifierLock.withLock { $0 = tokenVerifier }
    }

    public func updateConfig(_ config: Config) {
        configLock.withLock { $0 = config }
    }

    public func setApprovalTokenVerifier(_ verifier: (any DestructiveApprovalTokenVerifier)?) {
        tokenVerifierLock.withLock { $0 = verifier }
    }

    private func ensureNotHalted() throws {
        if killSwitch.isExecutionHalted {
            throw InputSynthesisError.haltedByKillSwitch(killSwitch.currentHaltReason)
        }
    }

    /// Ensures the expected application is genuinely frontmost before sending keyboard input.
    public func ensureFocus(expectedBundleID: String?, timeoutSeconds: TimeInterval = 1.5) async throws {
        guard let expected = expectedBundleID, !expected.isEmpty else { return }
        try ensureNotHalted()

        let currentFront = await MainActor.run {
            NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        }
        if currentFront?.caseInsensitiveCompare(expected) == .orderedSame {
            return
        }

        // Try activating the running application matching expectedBundleID.
        let didRequestActivate = await MainActor.run { () -> Bool in
            let matches = NSRunningApplication.runningApplications(withBundleIdentifier: expected)
            guard let target = matches.first else { return false }
            return target.activate(options: [.activateAllWindows])
        }

        guard didRequestActivate else {
            throw InputSynthesisError.focusGuardFailed(expectedBundleID: expected, actualBundleID: currentFront)
        }

        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            try ensureNotHalted()
            let actual = await MainActor.run {
                NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            }
            if actual?.caseInsensitiveCompare(expected) == .orderedSame {
                return
            }
            try await Task.sleep(for: .milliseconds(25))
        }

        let finalActual = await MainActor.run {
            NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        }
        throw InputSynthesisError.focusGuardFailed(expectedBundleID: expected, actualBundleID: finalActual)
    }

    /// Moves the macOS cursor smoothly along a quadratic Bézier curve at 120 Hz with an ease-out profile.
    public func moveCursor(to target: NormalizedPoint) async throws {
        try ensureNotHalted()
        let endPoint = mapper.normalizedToGlobal(target)
        try await moveCursorGlobal(to: endPoint, dragButton: nil)
    }

    /// Moves and clicks at a normalized coordinate.
    /// Blocks Finder destructive menu labels ("Çöpü Boşalt" / "Empty Trash") unless a single-use approval token is verified.
    public func click(
        at target: NormalizedPoint,
        button: CGMouseButton = .left,
        clickCount: Int = 1,
        targetLabel: String? = nil,
        destructiveApprovalToken: String? = nil
    ) async throws {
        try ensureNotHalted()

        let frontBundle = await MainActor.run {
            NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        }
        if let violation = FinderDestructiveShortcutDetector.detectMenuOrLabelViolation(
            frontmostBundleID: frontBundle,
            targetLabel: targetLabel
        ) {
            try verifySingleUseTokenOrBlock(token: destructiveApprovalToken, reason: violation)
        }

        let globalPoint = mapper.normalizedToGlobal(target)
        try await moveCursorGlobal(to: globalPoint, dragButton: nil)
        try ensureNotHalted()

        let downType: CGEventType
        let upType: CGEventType
        switch button {
        case .right:
            downType = .rightMouseDown
            upType = .rightMouseUp
        case .center:
            downType = .otherMouseDown
            upType = .otherMouseUp
        default:
            downType = .leftMouseDown
            upType = .leftMouseUp
        }

        for i in 1...max(1, clickCount) {
            try ensureNotHalted()
            try postMouseEvent(type: downType, location: globalPoint, button: button, clickState: Int64(i))
            try await Task.sleep(for: .milliseconds(28))
            try ensureNotHalted()
            try postMouseEvent(type: upType, location: globalPoint, button: button, clickState: Int64(i))
            if i < clickCount {
                try await Task.sleep(for: .milliseconds(55))
            }
        }
    }

    /// Drags smoothly from `start` to `end` using the 120 Hz Bézier trajectory.
    public func drag(from start: NormalizedPoint, to end: NormalizedPoint) async throws {
        try ensureNotHalted()
        let startGlobal = mapper.normalizedToGlobal(start)
        let endGlobal = mapper.normalizedToGlobal(end)

        try await moveCursorGlobal(to: startGlobal, dragButton: nil)
        try ensureNotHalted()
        try postMouseEvent(type: .leftMouseDown, location: startGlobal, button: .left, clickState: 1)
        try await Task.sleep(for: .milliseconds(35))
        try await moveCursorGlobal(to: endGlobal, dragButton: .left)
        try ensureNotHalted()
        try postMouseEvent(type: .leftMouseUp, location: endGlobal, button: .left, clickState: 1)
    }

    /// Sends smooth scroll wheel events at an optional normalized location.
    public func scroll(deltaX: Int32, deltaY: Int32, at location: NormalizedPoint? = nil) async throws {
        try ensureNotHalted()
        if let location {
            try await moveCursor(to: location)
        }
        try ensureNotHalted()
        guard let source = CGEventSource(stateID: .hidSystemState),
              let event = CGEvent(
                  scrollWheelEvent2Source: source,
                  units: .pixel,
                  wheelCount: 2,
                  wheel1: deltaY,
                  wheel2: deltaX,
                  wheel3: 0
              ) else {
            throw InputSynthesisError.eventCreationFailed
        }
        event.setIntegerValueField(.eventSourceUserData, value: SyntheticEventTag.userDataValue)
        event.post(tap: .cghidEventTap)
    }

    /// Types arbitrary UTF-8 text including full Turkish Q characters (`ğ, ü, ş, ı, İ, ö, ç`).
    /// - Short single-line text: `CGEventKeyboardSetUnicodeString`
    /// - Long text or multi-line code blocks: preserves user's `NSPasteboard`, pastes via `Cmd+V`, then restores original clipboard.
    public func typeText(
        _ text: String,
        expectedBundleID: String? = nil
    ) async throws {
        guard !text.isEmpty else { return }
        try ensureNotHalted()
        try await ensureFocus(expectedBundleID: expectedBundleID)

        let limit = configLock.withLock { $0.unicodeDirectTypingLimit }
        let containsMultilineOrTab = text.contains("\n") || text.contains("\r") || text.contains("\t")

        if !containsMultilineOrTab && text.count <= limit {
            try await typeUnicodeDirect(text)
        } else {
            try await pastePreservingClipboard(text)
        }
    }

    /// Sends a keyboard shortcut (e.g. `key: "c"`, `modifiers: ["cmd"]`).
    /// Hard-enforces FocusGuard and Finder destructive shortcut protection.
    public func pressShortcut(
        key: String,
        modifiers: [String] = [],
        expectedBundleID: String? = nil,
        destructiveApprovalToken: String? = nil
    ) async throws {
        try ensureNotHalted()
        try await ensureFocus(expectedBundleID: expectedBundleID)

        let actualFrontBundle = await MainActor.run {
            NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        }
        let targetBundle = expectedBundleID ?? actualFrontBundle

        if let violation = FinderDestructiveShortcutDetector.detectViolation(
            frontmostBundleID: targetBundle,
            key: key,
            modifiers: modifiers
        ) {
            try verifySingleUseTokenOrBlock(token: destructiveApprovalToken, reason: violation)
        }

        // Also re-check actual frontmost app in case Finder is currently focused regardless of expectedBundleID.
        if let actualViolation = FinderDestructiveShortcutDetector.detectViolation(
            frontmostBundleID: actualFrontBundle,
            key: key,
            modifiers: modifiers
        ) {
            try verifySingleUseTokenOrBlock(token: destructiveApprovalToken, reason: actualViolation)
        }

        guard let keyCode = Self.virtualKeyCode(for: key) else {
            throw InputSynthesisError.unknownKey(key)
        }
        var flags = Self.eventFlags(for: modifiers)
        // macOS HID arrow / navigation keys require .maskSecondaryFn + .maskNumericPad so WindowServer & Dock
        // reliably recognize Mission Control and Space-switching shortcuts (Ctrl+Left/Right/Up/Down).
        if Self.isArrowOrNavigationKey(keyCode) {
            flags.insert(.maskSecondaryFn)
            flags.insert(.maskNumericPad)
        }

        let modifierKeyCodes = Self.modifierVirtualKeyCodes(for: modifiers)
        var runningFlags: CGEventFlags = []
        for modCode in modifierKeyCodes {
            try ensureNotHalted()
            runningFlags.insert(Self.flagForModifierKeyCode(modCode))
            try postKeyEvent(keyCode: modCode, keyDown: true, flags: runningFlags)
            try await Task.sleep(for: .milliseconds(12))
        }

        try ensureNotHalted()
        try postKeyEvent(keyCode: keyCode, keyDown: true, flags: flags)
        try await Task.sleep(for: .milliseconds(32))
        try ensureNotHalted()
        try postKeyEvent(keyCode: keyCode, keyDown: false, flags: flags)

        for modCode in modifierKeyCodes.reversed() {
            try await Task.sleep(for: .milliseconds(10))
            runningFlags.remove(Self.flagForModifierKeyCode(modCode))
            try postKeyEvent(keyCode: modCode, keyDown: false, flags: runningFlags)
        }
    }

    // MARK: - Private Helpers

    private func verifySingleUseTokenOrBlock(token: String?, reason: String) throws {
        guard let token, !token.isEmpty,
              let verifier = tokenVerifierLock.withLock({ $0 }),
              verifier.consumeSingleUseToken(token, forActionSummary: reason) else {
            throw InputSynthesisError.blockedByDestructiveGuard(reason: reason)
        }
    }

    private func moveCursorGlobal(to end: CGPoint, dragButton: CGMouseButton?) async throws {
        let start = CGEvent(source: nil)?.location ?? .zero
        let distance = hypot(end.x - start.x, end.y - start.y)
        if distance < 1.5 {
            killSwitch.registerSyntheticCursorMove(to: end)
            let eventType: CGEventType = (dragButton == .left) ? .leftMouseDragged : .mouseMoved
            try postMouseEvent(type: eventType, location: end, button: dragButton ?? .left, clickState: 0)
            return
        }

        let speed = configLock.withLock { $0.cursorSpeedMultiplier }
        // Natural, smooth human-like Bezier duration (100 ms to 420 ms at 1.0x speed).
        let baseDuration = min(0.42, max(0.10, Double(distance) / 2200.0)) / speed
        let hz = 120.0
        let totalSteps = max(4, Int((baseDuration * hz).rounded()))
        let stepNanos = UInt64((1.0 / hz) * 1_000_000_000)

        // Subtle organic perpendicular arc for quadratic Bézier curve.
        let mid = CGPoint(x: (start.x + end.x) * 0.5, y: (start.y + end.y) * 0.5)
        let dx = end.x - start.x
        let dy = end.y - start.y
        let norm = max(1.0, hypot(dx, dy))
        let arcOffset = min(45.0, distance * 0.12) * ((Int(end.x + end.y) % 2 == 0) ? 1.0 : -1.0)
        let control = CGPoint(
            x: mid.x + (-dy / norm) * arcOffset,
            y: mid.y + (dx / norm) * arcOffset
        )

        let eventType: CGEventType = (dragButton == .left) ? .leftMouseDragged : .mouseMoved

        for step in 1...totalSteps {
            try ensureNotHalted()
            let linearT = Double(step) / Double(totalSteps)
            // Cubic ease-out: fast start, smooth deceleration onto target.
            let t = 1.0 - pow(1.0 - linearT, 3.0)
            let oneMinusT = 1.0 - t

            let x = oneMinusT * oneMinusT * Double(start.x)
                + 2.0 * oneMinusT * t * Double(control.x)
                + t * t * Double(end.x)
            let y = oneMinusT * oneMinusT * Double(start.y)
                + 2.0 * oneMinusT * t * Double(control.y)
                + t * t * Double(end.y)

            let pt = CGPoint(x: x, y: y)
            killSwitch.registerSyntheticCursorMove(to: pt)
            try postMouseEvent(type: eventType, location: pt, button: dragButton ?? .left, clickState: 0)

            if step < totalSteps {
                try await Task.sleep(nanoseconds: stepNanos)
            }
        }
    }

    private func postMouseEvent(
        type: CGEventType,
        location: CGPoint,
        button: CGMouseButton,
        clickState: Int64
    ) throws {
        guard let source = CGEventSource(stateID: .hidSystemState),
              let event = CGEvent(
                  mouseEventSource: source,
                  mouseType: type,
                  mouseCursorPosition: location,
                  mouseButton: button
              ) else {
            throw InputSynthesisError.eventCreationFailed
        }
        event.setIntegerValueField(.eventSourceUserData, value: SyntheticEventTag.userDataValue)
        if clickState > 0 {
            event.setIntegerValueField(.mouseEventClickState, value: clickState)
        }
        event.post(tap: .cghidEventTap)
    }

    private func typeUnicodeDirect(_ text: String) async throws {
        guard let source = CGEventSource(stateID: .hidSystemState) else {
            throw InputSynthesisError.eventCreationFailed
        }
        for scalar in text.unicodeScalars {
            try ensureNotHalted()
            var utf16 = Array(String(scalar).utf16)
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else {
                throw InputSynthesisError.eventCreationFailed
            }
            down.setIntegerValueField(.eventSourceUserData, value: SyntheticEventTag.userDataValue)
            up.setIntegerValueField(.eventSourceUserData, value: SyntheticEventTag.userDataValue)
            down.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
            up.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)

            down.post(tap: .cghidEventTap)
            try await Task.sleep(for: .milliseconds(10))
            up.post(tap: .cghidEventTap)
            try await Task.sleep(for: .milliseconds(14))
        }
    }

    private func pastePreservingClipboard(_ text: String) async throws {
        let backup = await MainActor.run { () -> PasteboardSnapshot in
            let pb = NSPasteboard.general
            var captured: [[PasteboardSnapshot.ItemRepresentation]] = []
            for item in pb.pasteboardItems ?? [] {
                var reps: [PasteboardSnapshot.ItemRepresentation] = []
                for type in item.types {
                    if let data = item.data(forType: type) {
                        reps.append(.init(type: type.rawValue, data: data))
                    }
                }
                if !reps.isEmpty {
                    captured.append(reps)
                }
            }
            pb.clearContents()
            pb.setString(text, forType: .string)
            return PasteboardSnapshot(items: captured)
        }

        defer {
            Task { @MainActor in
                // Allow target app a brief settle window if interrupted early.
                let pb = NSPasteboard.general
                pb.clearContents()
                if !backup.items.isEmpty {
                    let restoredItems: [NSPasteboardItem] = backup.items.map { reps in
                        let pbItem = NSPasteboardItem()
                        for rep in reps {
                            pbItem.setData(rep.data, forType: NSPasteboard.PasteboardType(rep.type))
                        }
                        return pbItem
                    }
                    pb.writeObjects(restoredItems)
                }
            }
        }

        try ensureNotHalted()
        // Virtual key 9 = 'V' on ANSI/Turkish Q hardware layout (Cmd+V).
        try postKeyEvent(keyCode: CGKeyCode(kVK_ANSI_V), keyDown: true, flags: .maskCommand)
        try await Task.sleep(for: .milliseconds(30))
        try postKeyEvent(keyCode: CGKeyCode(kVK_ANSI_V), keyDown: false, flags: .maskCommand)
        // Give the receiving application time to read the clipboard before restoration.
        try await Task.sleep(for: .milliseconds(95))
    }

    private func postKeyEvent(keyCode: CGKeyCode, keyDown: Bool, flags: CGEventFlags) throws {
        guard let source = CGEventSource(stateID: .hidSystemState),
              let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: keyDown) else {
            throw InputSynthesisError.eventCreationFailed
        }
        event.flags = flags
        event.setIntegerValueField(.eventSourceUserData, value: SyntheticEventTag.userDataValue)
        event.post(tap: .cghidEventTap)
    }

    public static func eventFlags(for modifiers: [String]) -> CGEventFlags {
        var flags: CGEventFlags = []
        for mod in modifiers {
            switch mod.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) {
            case "cmd", "command", "meta", "super":
                flags.insert(.maskCommand)
            case "shift":
                flags.insert(.maskShift)
            case "opt", "option", "alt":
                flags.insert(.maskAlternate)
            case "ctrl", "control":
                flags.insert(.maskControl)
            case "fn", "function":
                flags.insert(.maskSecondaryFn)
            default:
                break
            }
        }
        return flags
    }

    private static func isArrowOrNavigationKey(_ keyCode: CGKeyCode) -> Bool {
        let navCodes: Set<CGKeyCode> = [
            CGKeyCode(kVK_LeftArrow),
            CGKeyCode(kVK_RightArrow),
            CGKeyCode(kVK_UpArrow),
            CGKeyCode(kVK_DownArrow),
            CGKeyCode(kVK_Home),
            CGKeyCode(kVK_End),
            CGKeyCode(kVK_PageUp),
            CGKeyCode(kVK_PageDown)
        ]
        return navCodes.contains(keyCode)
    }

    private static func modifierVirtualKeyCodes(for modifiers: [String]) -> [CGKeyCode] {
        var codes: [CGKeyCode] = []
        for mod in modifiers {
            switch mod.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) {
            case "ctrl", "control":
                codes.append(CGKeyCode(kVK_Control))
            case "opt", "option", "alt":
                codes.append(CGKeyCode(kVK_Option))
            case "shift":
                codes.append(CGKeyCode(kVK_Shift))
            case "cmd", "command", "meta", "super":
                codes.append(CGKeyCode(kVK_Command))
            default:
                break
            }
        }
        return codes
    }

    private static func flagForModifierKeyCode(_ code: CGKeyCode) -> CGEventFlags {
        switch Int(code) {
        case kVK_Control: return .maskControl
        case kVK_Option: return .maskAlternate
        case kVK_Shift: return .maskShift
        case kVK_Command: return .maskCommand
        default: return []
        }
    }

    public static func virtualKeyCode(for key: String) -> CGKeyCode? {
        let k = key.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        switch k {
        case "a": return CGKeyCode(kVK_ANSI_A)
        case "b": return CGKeyCode(kVK_ANSI_B)
        case "c": return CGKeyCode(kVK_ANSI_C)
        case "d": return CGKeyCode(kVK_ANSI_D)
        case "e": return CGKeyCode(kVK_ANSI_E)
        case "f": return CGKeyCode(kVK_ANSI_F)
        case "g": return CGKeyCode(kVK_ANSI_G)
        case "h": return CGKeyCode(kVK_ANSI_H)
        case "i": return CGKeyCode(kVK_ANSI_I)
        case "j": return CGKeyCode(kVK_ANSI_J)
        case "k": return CGKeyCode(kVK_ANSI_K)
        case "l": return CGKeyCode(kVK_ANSI_L)
        case "m": return CGKeyCode(kVK_ANSI_M)
        case "n": return CGKeyCode(kVK_ANSI_N)
        case "o": return CGKeyCode(kVK_ANSI_O)
        case "p": return CGKeyCode(kVK_ANSI_P)
        case "q": return CGKeyCode(kVK_ANSI_Q)
        case "r": return CGKeyCode(kVK_ANSI_R)
        case "s": return CGKeyCode(kVK_ANSI_S)
        case "t": return CGKeyCode(kVK_ANSI_T)
        case "u": return CGKeyCode(kVK_ANSI_U)
        case "v": return CGKeyCode(kVK_ANSI_V)
        case "w": return CGKeyCode(kVK_ANSI_W)
        case "x": return CGKeyCode(kVK_ANSI_X)
        case "y": return CGKeyCode(kVK_ANSI_Y)
        case "z": return CGKeyCode(kVK_ANSI_Z)
        case "0": return CGKeyCode(kVK_ANSI_0)
        case "1": return CGKeyCode(kVK_ANSI_1)
        case "2": return CGKeyCode(kVK_ANSI_2)
        case "3": return CGKeyCode(kVK_ANSI_3)
        case "4": return CGKeyCode(kVK_ANSI_4)
        case "5": return CGKeyCode(kVK_ANSI_5)
        case "6": return CGKeyCode(kVK_ANSI_6)
        case "7": return CGKeyCode(kVK_ANSI_7)
        case "8": return CGKeyCode(kVK_ANSI_8)
        case "9": return CGKeyCode(kVK_ANSI_9)
        case "return", "enter": return CGKeyCode(kVK_Return)
        case "tab": return CGKeyCode(kVK_Tab)
        case "space", " ": return CGKeyCode(kVK_Space)
        case "backspace", "delete", "⌫": return CGKeyCode(kVK_Delete)
        case "forwarddelete", "forward_delete", "del", "⌦": return CGKeyCode(kVK_ForwardDelete)
        case "escape", "esc": return CGKeyCode(kVK_Escape)
        case "left", "leftarrow": return CGKeyCode(kVK_LeftArrow)
        case "right", "rightarrow": return CGKeyCode(kVK_RightArrow)
        case "up", "uparrow": return CGKeyCode(kVK_UpArrow)
        case "down", "downarrow": return CGKeyCode(kVK_DownArrow)
        case "home": return CGKeyCode(kVK_Home)
        case "end": return CGKeyCode(kVK_End)
        case "pageup": return CGKeyCode(kVK_PageUp)
        case "pagedown": return CGKeyCode(kVK_PageDown)
        case "f1": return CGKeyCode(kVK_F1)
        case "f2": return CGKeyCode(kVK_F2)
        case "f3": return CGKeyCode(kVK_F3)
        case "f4": return CGKeyCode(kVK_F4)
        case "f5": return CGKeyCode(kVK_F5)
        case "f6": return CGKeyCode(kVK_F6)
        case "f7": return CGKeyCode(kVK_F7)
        case "f8": return CGKeyCode(kVK_F8)
        case "f9": return CGKeyCode(kVK_F9)
        case "f10": return CGKeyCode(kVK_F10)
        case "f11": return CGKeyCode(kVK_F11)
        case "f12": return CGKeyCode(kVK_F12)
        case "-", "minus": return CGKeyCode(kVK_ANSI_Minus)
        case "=", "equal": return CGKeyCode(kVK_ANSI_Equal)
        case "[", "leftbracket": return CGKeyCode(kVK_ANSI_LeftBracket)
        case "]", "rightbracket": return CGKeyCode(kVK_ANSI_RightBracket)
        case ";", "semicolon": return CGKeyCode(kVK_ANSI_Semicolon)
        case "'", "quote": return CGKeyCode(kVK_ANSI_Quote)
        case ",", "comma": return CGKeyCode(kVK_ANSI_Comma)
        case ".", "period": return CGKeyCode(kVK_ANSI_Period)
        case "/", "slash": return CGKeyCode(kVK_ANSI_Slash)
        case "\\", "backslash": return CGKeyCode(kVK_ANSI_Backslash)
        case "`", "grave": return CGKeyCode(kVK_ANSI_Grave)
        default: return nil
        }
    }
}
