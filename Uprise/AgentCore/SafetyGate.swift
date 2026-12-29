import Foundation
import os
#if canImport(CoreControl)
import CoreControl
#endif
#if canImport(Presentation)
import Presentation
#endif

/// Single-use cryptographic approval token granted exclusively after explicit user confirmation.
public struct SingleUseApprovalToken: Sendable, Equatable {
    public let token: String
    public let actionSummary: String
    public let allowPermanentDelete: Bool
    public let issuedAt: Date
    public let expiresAt: Date

    public init(
        token: String = UUID().uuidString,
        actionSummary: String,
        allowPermanentDelete: Bool = false,
        ttlSeconds: TimeInterval = 30.0
    ) {
        self.token = token
        self.actionSummary = actionSummary
        self.allowPermanentDelete = allowPermanentDelete
        self.issuedAt = Date()
        self.expiresAt = self.issuedAt.addingTimeInterval(ttlSeconds)
    }

    public var isExpired: Bool {
        Date() > expiresAt
    }
}

/// Resolution returned when an approval card is answered by the user (button or explicit voice consent).
public struct ApprovalDecision: Sendable, Equatable {
    public let approved: Bool
    public let singleUseToken: SingleUseApprovalToken?
    public let permanentDeleteApproved: Bool
    public let reason: String

    public init(
        approved: Bool,
        singleUseToken: SingleUseApprovalToken? = nil,
        permanentDeleteApproved: Bool = false,
        reason: String
    ) {
        self.approved = approved
        self.singleUseToken = singleUseToken
        self.permanentDeleteApproved = permanentDeleteApproved
        self.reason = reason
    }
}

/// Central execution authorization gate combining:
/// - Normal Mode vs Turbo Mode policy.
/// - Unbypassable Swift `DestructiveGuard` across Shell, GUI/Finder, and MCP (NEVER bypassed in Turbo Mode).
/// - Untrusted MCP server gating (always requires user approval even in Turbo Mode).
/// - Single-use approval token lifecycle (UI red "Evet, Sil" button OR explicit voice consent phrase).
public final class SafetyGate: DestructiveApprovalTokenVerifier, @unchecked Sendable {
    private struct PendingApproval {
        let request: ApprovalRequest
        let continuation: CheckedContinuation<ApprovalDecision, Never>
    }

    private struct SharedState: @unchecked Sendable {
        var profile: ExecutionProfile
        var pending: [String: PendingApproval] = [:]
        var activeTokens: [String: SingleUseApprovalToken] = [:]
    }

    public let destructiveGuard: DestructiveGuard
    public let headlessFailClosed: Bool
    private let hudBridge: HUDStateBridge?
    private let lock: OSAllocatedUnfairLock<SharedState>

    public init(
        profile: ExecutionProfile = .normal,
        destructiveGuard: DestructiveGuard = DestructiveGuard(),
        hudBridge: HUDStateBridge? = nil,
        headlessFailClosed: Bool = false
    ) {
        self.destructiveGuard = destructiveGuard
        self.headlessFailClosed = headlessFailClosed
        self.hudBridge = hudBridge
        self.lock = OSAllocatedUnfairLock(initialState: SharedState(profile: profile))
    }

    public var profile: ExecutionProfile {
        lock.withLock { $0.profile }
    }

    public func setProfile(_ profile: ExecutionProfile) {
        lock.withLock { $0.profile = profile }
    }

    /// Evaluates whether a shell command may proceed immediately or requires explicit confirmation.
    /// Destructive commands ALWAYS require explicit user approval even in Turbo Mode.
    public func authorizeShellCommand(
        _ command: String,
        workingDirectory: String? = nil
    ) async -> ApprovalDecision {
        // 1. Hardcoded Swift deletion lock — ALWAYS runs regardless of Turbo Mode.
        if case .blocked(let violation) = destructiveGuard.inspectShellCommand(
            command,
            workingDirectory: workingDirectory
        ) {
            return await requestDestructiveApproval(for: violation)
        }

        // 2. Non-destructive shell command: flows automatically in Turbo Mode; asks in Normal Mode.
        if profile == .turbo {
            return ApprovalDecision(approved: true, reason: "Turbo Mod: güvenli kabuk komutu otomatik onaylandı.")
        }

        let request = ApprovalRequest(
            title: "Terminal Komutu Onayı",
            summary: command,
            channel: .shell,
            isDestructive: false
        )
        return await requestUserApproval(request)
    }

    /// Evaluates an MCP tool call. Destructive MCP calls are ALWAYS blocked pending explicit approval.
    public func authorizeMCPToolCall(
        serverID: String,
        toolName: String,
        arguments: [String: String],
        workingDirectory: String? = nil
    ) async -> ApprovalDecision {
        if case .blocked(let violation) = destructiveGuard.inspectMCPToolCall(
            serverID: serverID,
            toolName: toolName,
            arguments: arguments,
            workingDirectory: workingDirectory
        ) {
            return await requestDestructiveApproval(for: violation)
        }

        // Non-destructive MCP tool calls run smoothly in both Turbo and Normal modes.
        return ApprovalDecision(approved: true, reason: "Güvenli MCP araç çağrısı onaylandı.")
    }

    /// Evaluates installing/connecting an external MCP server.
    /// - Trusted catalog servers: auto-approved in Turbo Mode, ask user in Normal Mode.
    /// - Untrusted/non-catalog servers: ALWAYS ask explicit user approval in BOTH modes.
    public func authorizeMCPServerInstallation(
        serverName: String,
        commandSummary: String,
        isFromTrustedCatalog: Bool
    ) async -> ApprovalDecision {
        if isFromTrustedCatalog && profile == .turbo {
            return ApprovalDecision(
                approved: true,
                reason: "Turbo Mod: güvenilir katalog MCP sunucusu (\(serverName)) otomatik onaylandı."
            )
        }

        let title = isFromTrustedCatalog
            ? "Güvenilir MCP Sunucusu Kurulumu"
            : "Katalog Dışı MCP Kurulumu (Dikkat)"
        let summary = """
        Sunucu: \(serverName)
        Komut: \(commandSummary)
        Kaynak: \(isFromTrustedCatalog ? "Güvenilir Uprise Kataloğu" : "Bilinmeyen / Katalog Dışı Kaynak")
        """
        let request = ApprovalRequest(
            title: title,
            summary: summary,
            channel: .mcp,
            isDestructive: false
        )
        return await requestUserApproval(request)
    }

    /// Evaluates GUI/Finder destructive shortcuts. ALWAYS requires explicit user confirmation & single-use token.
    public func authorizeGUIShortcut(
        frontmostBundleID: String?,
        key: String,
        modifiers: [String],
        selectedPaths: [String] = []
    ) async -> ApprovalDecision {
        if case .blocked(let violation) = destructiveGuard.inspectGUIShortcut(
            frontmostBundleID: frontmostBundleID,
            key: key,
            modifiers: modifiers,
            selectedPaths: selectedPaths
        ) {
            return await requestDestructiveApproval(for: violation)
        }
        return ApprovalDecision(approved: true, reason: "Güvenli klavye kısayolu.")
    }

    /// Evaluates GUI click actions (e.g. Finder Empty Trash). ALWAYS requires explicit approval if destructive.
    public func authorizeGUIClick(
        frontmostBundleID: String?,
        targetLabel: String?,
        selectedPaths: [String] = []
    ) async -> ApprovalDecision {
        if case .blocked(let violation) = destructiveGuard.inspectGUIClick(
            frontmostBundleID: frontmostBundleID,
            targetLabel: targetLabel,
            selectedPaths: selectedPaths
        ) {
            return await requestDestructiveApproval(for: violation)
        }
        return ApprovalDecision(approved: true, reason: "Güvenli GUI tıklaması.")
    }

    // MARK: - User Response Handling (HUD Button & Explicit Voice Approval)

    /// Returns currently awaiting approval requests (for UI inspection & tests).
    public var pendingRequests: [ApprovalRequest] {
        lock.withLock { Array($0.pending.values.map(\.request)) }
    }

    /// Resolves a pending request when the user clicks the red "Evet, Sil" / "Onayla" or "İptal" button.
    public func resolveApproval(
        requestID: String,
        approved: Bool,
        permanentDelete: Bool = false
    ) {
        let pendingItem = lock.withLock { state -> (PendingApproval, SingleUseApprovalToken?)? in
            guard let item = state.pending.removeValue(forKey: requestID) else { return nil }
            var token: SingleUseApprovalToken?
            if approved {
                let issued = SingleUseApprovalToken(
                    actionSummary: item.request.summary,
                    allowPermanentDelete: item.request.isDestructive && permanentDelete
                )
                state.activeTokens[issued.token] = issued
                token = issued
            }
            return (item, token)
        }

        guard let (item, token) = pendingItem else { return }
        hudBridge?.publish(.shortStatus(approved ? "Onaylandı, devam ediliyor." : "İşlem iptal edildi."))
        item.continuation.resume(
            returning: ApprovalDecision(
                approved: approved,
                singleUseToken: token,
                permanentDeleteApproved: token?.allowPermanentDelete ?? false,
                reason: approved ? "Kullanıcı tarafından açıkça onaylandı." : "Kullanıcı tarafından reddedildi."
            )
        )
    }

    /// Cancels all pending approvals (e.g., on Double-Esc Kill Switch).
    public func denyAllPending(reason: String = "Kill Switch ile iptal edildi.") {
        let allPending = lock.withLock { state -> [PendingApproval] in
            let items = Array(state.pending.values)
            state.pending.removeAll()
            state.activeTokens.removeAll()
            return items
        }
        for item in allPending {
            item.continuation.resume(
                returning: ApprovalDecision(approved: false, reason: reason)
            )
        }
    }

    /// Checks a spoken user transcript against strict explicit deletion consent phrases.
    /// Casual "evet" or "tamam" is intentionally rejected for destructive deletion locks.
    public static func isExplicitDestructiveVoiceConsent(_ transcript: String) -> Bool {
        let normalized = transcript
            .lowercased(with: Locale(identifier: "tr_TR"))
            .replacingOccurrences(of: "[^a-zçğıöşü0-9\\s]", with: " ", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")

        let acceptedPhrases = [
            "evet kesinlikle silebilirsin",
            "onaylıyorum sil",
            "silmeyi onaylıyorum",
            "evet silmeyi onaylıyorum",
            "kesinlikle sil",
            "yes definitely delete it",
            "i approve delete",
            "confirm delete"
        ]
        return acceptedPhrases.contains { normalized.contains($0) }
    }

    /// Checks if a spoken user transcript rejects the pending request.
    public static func isVoiceDenial(_ transcript: String) -> Bool {
        let normalized = transcript.lowercased(with: Locale(identifier: "tr_TR"))
        let denialPhrases = ["hayır", "iptal", "silme", "vazgeç", "dur", "cancel", "no don't", "abort"]
        return denialPhrases.contains { normalized.contains($0) }
    }

    /// Routes spoken transcript to resolve the oldest pending approval if it matches strict consent/denial rules.
    /// - Returns: `true` if the transcript resolved a pending approval.
    @discardableResult
    public func handleVoiceTranscriptForPendingApproval(_ transcript: String) -> Bool {
        let oldest = lock.withLock { state -> ApprovalRequest? in
            state.pending.values.map(\.request).sorted(by: { $0.createdAt < $1.createdAt }).first
        }
        guard let req = oldest else { return false }

        if Self.isVoiceDenial(transcript) {
            resolveApproval(requestID: req.id, approved: false)
            return true
        }

        if req.isDestructive {
            if Self.isExplicitDestructiveVoiceConsent(transcript) {
                let wantsPermanent = transcript.lowercased().contains("kalıcı") || transcript.lowercased().contains("permanently")
                resolveApproval(requestID: req.id, approved: true, permanentDelete: wantsPermanent)
                return true
            }
            return false
        } else {
            let norm = transcript.lowercased(with: Locale(identifier: "tr_TR"))
            if norm.contains("evet") || norm.contains("onaylıyorum") || norm.contains("tamam") || norm.contains("approve") {
                resolveApproval(requestID: req.id, approved: true)
                return true
            }
            return false
        }
    }

    // MARK: - DestructiveApprovalTokenVerifier (Single-Use Consumption)

    /// Verifies AND permanently consumes a single-use approval token so it can NEVER be replayed.
    public func consumeSingleUseToken(_ token: String, forActionSummary summary: String) -> Bool {
        lock.withLock { state in
            guard let record = state.activeTokens.removeValue(forKey: token) else {
                return false
            }
            return !record.isExpired
        }
    }

    // MARK: - Private

    private func requestDestructiveApproval(for violation: DestructiveViolation) async -> ApprovalDecision {
        var targetLines = violation.targets.map { target in
            "• \(target.fullPath) (\(target.isDirectory ? "Klasör" : "Dosya"), \(target.formattedByteSize))"
        }
        if targetLines.isEmpty {
            targetLines = ["• Hedef yol ayrıştırılamadı — ham komut: \(violation.rawCommandOrAction)"]
        }

        let summary = """
        \(violation.reason)

        Etkilenecek Hedefler:
        \(targetLines.joined(separator: "\n"))

        Varsayılan Güvenlik: Onaylarsanız dosyalar önce macOS Çöp Kutusu'na (~/.uprise/quarantine yedeğiyle) taşınır.
        Onay için kırmızı "Evet, Sil" düğmesine basın veya "evet kesinlikle silebilirsin" / "onaylıyorum sil" deyin.
        """

        let request = ApprovalRequest(
            title: "SİLME KİLİDİ — Onay Gerekli",
            summary: summary,
            channel: violation.channel,
            isDestructive: true,
            destructiveTargets: violation.targets
        )
        return await requestUserApproval(request)
    }

    private func requestUserApproval(_ request: ApprovalRequest) async -> ApprovalDecision {
        // In headless --mcp-stdio subprocesses with no interactive HUD window, fail closed immediately
        // instead of suspending forever waiting for a UI click.
        if headlessFailClosed {
            return ApprovalDecision(
                approved: false,
                reason: "Kırılmaz Silme Kilidi: '\(request.title)' işlemi headless MCP kanalında açık kullanıcı onayı olmadan engellendi."
            )
        }
        hudBridge?.publish(.awaitingApproval(request))
        return await withCheckedContinuation { continuation in
            lock.withLock { state in
                state.pending[request.id] = PendingApproval(request: request, continuation: continuation)
            }
        }
    }
}
