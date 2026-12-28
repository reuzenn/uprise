import Foundation
import os

/// Five-stage task status machine persisted in `uprise_plan.md`.
public enum LedgerTaskStatus: String, Codable, Sendable, Equatable, CaseIterable {
    case pending = "[BEKLİYOR]"
    case inProgress = "[ÇALIŞILIYOR]"
    case completedAwaitingTest = "[TAMAMLANDI - TEST BEKLİYOR]"
    case testedAndVerified = "[TEST EDİLDİ & ONAYLANDI]"
    case paused = "[DURAKLATILDI]"
}

/// Structured read-only checkpoint record saved inside `uprise_plan.md` when Double-Esc pauses a Project Mode session.
public struct LedgerCheckpointRecord: Codable, Sendable, Equatable {
    public let pausedAt: Date
    public let activeEnvironment: String
    public let activeBundleID: String
    public let activeWindowTitle: String
    public let exactStoppingPoint: String
    public let firstResumeAction: String
    public let interruptedCommand: String
    public let recentActions: [String]
    public let screenshotFilename: String?
    public let lumaFingerprintBase64: String?

    public init(
        pausedAt: Date = Date(),
        activeEnvironment: String,
        activeBundleID: String,
        activeWindowTitle: String,
        exactStoppingPoint: String,
        firstResumeAction: String,
        interruptedCommand: String,
        recentActions: [String] = [],
        screenshotFilename: String? = nil,
        lumaFingerprintBase64: String? = nil
    ) {
        self.pausedAt = pausedAt
        self.activeEnvironment = activeEnvironment
        self.activeBundleID = activeBundleID
        self.activeWindowTitle = activeWindowTitle
        self.exactStoppingPoint = exactStoppingPoint
        self.firstResumeAction = firstResumeAction
        self.interruptedCommand = interruptedCommand
        self.recentActions = recentActions
        self.screenshotFilename = screenshotFilename
        self.lumaFingerprintBase64 = lumaFingerprintBase64
    }
}

/// Individual step tracked inside `uprise_plan.md`.
public struct LedgerTaskItem: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public var title: String
    public var status: LedgerTaskStatus
    public var verificationProof: String?
    public var verifiedInTurnID: Int?
    public var notes: String?
    public var updatedAt: Date

    public init(
        id: String,
        title: String,
        status: LedgerTaskStatus = .pending,
        verificationProof: String? = nil,
        verifiedInTurnID: Int? = nil,
        notes: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.status = status
        self.verificationProof = verificationProof
        self.verifiedInTurnID = verifiedInTurnID
        self.notes = notes
        self.updatedAt = updatedAt
    }
}

/// Errors enforcing strict proof-backed verification in TaskLedger.
public enum TaskLedgerError: Error, LocalizedError, Sendable, Equatable {
    case taskNotFound(String)
    case missingVerificationProof(taskID: String)
    case verificationNotPerformedInCurrentTurn(taskID: String, currentTurn: Int, lastVerifiedTurn: Int?)
    case cannotVerifyPendingTaskDirectly(taskID: String)
    case ledgerPersistenceFailed(String)

    public var errorDescription: String? {
        switch self {
        case .taskNotFound(let id):
            return "Görev defterinde '\(id)' kimlikli adım bulunamadı."
        case .missingVerificationProof(let id):
            return "Adım '\(id)' için [TEST EDİLDİ & ONAYLANDI] geçişi reddedildi: somut doğrulama kanıtı (proof) zorunludur."
        case .verificationNotPerformedInCurrentTurn(let id, let cur, let last):
            return "Adım '\(id)' için [TEST EDİLDİ & ONAYLANDI] geçişi reddedildi: bu turda (\(cur)) taze gözlem/test doğrulaması yapılmadı (son doğrulama turu: \(last.map(String.init) ?? "yok"))."
        case .cannotVerifyPendingTaskDirectly(let id):
            return "Adım '\(id)' henüz çalışılmadan veya tamamlanmadan doğrudan [TEST EDİLDİ & ONAYLANDI] yapılamaz."
        case .ledgerPersistenceFailed(let detail):
            return "uprise_plan.md kaydedilemedi: \(detail)"
        }
    }
}

/// Manages `uprise_plan.md` for Project Mode workflows with:
/// 1. Two-stage proof-enforced completion (`[TAMAMLANDI - TEST BEKLİYOR]` → `[TEST EDİLDİ & ONAYLANDI]`).
/// 2. Mandatory same-turn verification proof check (rejects unverified transitions in Swift core).
/// 3. Automatic Markdown serialization & context rendering injected on every single execution turn.
/// 4. Read-only `[DURAKLATILDI]` checkpoint storage & reload for Resume Diff.
public final class TaskLedger: @unchecked Sendable {
    public static let planFilename = "uprise_plan.md"

    private struct SharedState: Sendable {
        var projectID: String
        var goal: String
        var fileURL: URL
        var items: [LedgerTaskItem]
        var activeCheckpoint: LedgerCheckpointRecord?
        var currentTurnID: Int = 0
        var lastVerificationTurnID: Int?
        var lastVerificationEvidence: String?
        var historyLog: [String] = []
    }

    private let lock: OSAllocatedUnfairLock<SharedState>
    private static func isoString(_ date: Date) -> String {
        date.formatted(.iso8601)
    }

    /// Creates or loads a `TaskLedger` backed by `<directory>/uprise_plan.md`.
    public init(
        projectID: String,
        goal: String,
        directoryURL: URL,
        initialTasks: [String] = []
    ) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let planURL = directoryURL.appendingPathComponent(Self.planFilename)

        let tasks = initialTasks.enumerated().map { idx, title in
            LedgerTaskItem(id: "T\(idx + 1)", title: title, status: .pending)
        }

        self.lock = OSAllocatedUnfairLock(
            initialState: SharedState(
                projectID: projectID,
                goal: goal,
                fileURL: planURL,
                items: tasks
            )
        )
        try persist()
    }

    /// Resolves default plan directory: `<workspaceDirectory>/uprise_plan.md` or `~/.uprise/plans/<projectID>/`.
    public static func defaultDirectory(forProjectID projectID: String, workspaceDirectory: URL? = nil) -> URL {
        if let workspaceDirectory {
            return workspaceDirectory
        }
        let sanitized = projectID
            .lowercased()
            .replacingOccurrences(of: "[^a-z0-9_-]", with: "-", options: .regularExpression)
        let safeID = sanitized.isEmpty ? "project-\(Int(Date().timeIntervalSince1970))" : sanitized
        return URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent(".uprise/plans/\(safeID)", isDirectory: true)
    }

    /// Loads an existing `uprise_plan.md` from disk (e.g., on restart or Resume Diff).
    public static func load(from fileURL: URL) throws -> TaskLedger {
        let content = try String(contentsOf: fileURL, encoding: .utf8)
        return try parse(markdown: content, fileURL: fileURL)
    }

    public var fileURL: URL { lock.withLock { $0.fileURL } }
    public var projectID: String { lock.withLock { $0.projectID } }
    public var goal: String { lock.withLock { $0.goal } }
    public var items: [LedgerTaskItem] { lock.withLock { $0.items } }
    public var activeCheckpoint: LedgerCheckpointRecord? { lock.withLock { $0.activeCheckpoint } }
    public var currentTurnID: Int { lock.withLock { $0.currentTurnID } }

    public var progressSummary: (completed: Int, total: Int, currentLabel: String) {
        lock.withLock { state in
            let done = state.items.filter { $0.status == .testedAndVerified }.count
            let active = state.items.first(where: { $0.status == .inProgress })
                ?? state.items.first(where: { $0.status == .completedAwaitingTest })
                ?? state.items.first(where: { $0.status == .pending })
            return (done, state.items.count, active?.title ?? state.goal)
        }
    }

    /// Advances the turn counter at the start of every Observe → Act → Verify iteration.
    @discardableResult
    public func beginTurn() -> Int {
        lock.withLock { state in
            state.currentTurnID += 1
            return state.currentTurnID
        }
    }

    /// Records that a live visual/command verification was actually performed in the current turn.
    /// Required before any task may transition to `[TEST EDİLDİ & ONAYLANDI]`.
    public func recordVerificationInCurrentTurn(evidence: String) {
        let trimmed = evidence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lock.withLock { state in
            if state.currentTurnID == 0 {
                state.currentTurnID = 1
            }
            state.lastVerificationTurnID = state.currentTurnID
            state.lastVerificationEvidence = trimmed
        }
    }

    /// Appends a new task to `uprise_plan.md`.
    @discardableResult
    public func addTask(title: String, status: LedgerTaskStatus = .pending) throws -> LedgerTaskItem {
        let item = lock.withLock { state -> LedgerTaskItem in
            let nextNum = state.items.count + 1
            let newItem = LedgerTaskItem(id: "T\(nextNum)", title: title, status: status)
            state.items.append(newItem)
            return newItem
        }
        try persist()
        return item
    }

    /// Transitions a task's status while strictly enforcing the two-stage proof rule for `[TEST EDİLDİ & ONAYLANDI]`.
    public func updateTask(
        id: String,
        to newStatus: LedgerTaskStatus,
        proof: String? = nil,
        notes: String? = nil
    ) throws {
        try lock.withLock { state in
            guard let idx = state.items.firstIndex(where: { $0.id == id }) else {
                throw TaskLedgerError.taskNotFound(id)
            }
            let existing = state.items[idx]

            if newStatus == .testedAndVerified {
                // Rule 1: Cannot jump directly from pending without working/completing first.
                if existing.status == .pending {
                    throw TaskLedgerError.cannotVerifyPendingTaskDirectly(taskID: id)
                }
                // Rule 2: Substantive proof text is mandatory.
                let cleanedProof = proof?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard cleanedProof.count >= 8 else {
                    throw TaskLedgerError.missingVerificationProof(taskID: id)
                }
                // Rule 3: Verification MUST have been observed in the SAME execution turn.
                guard state.currentTurnID > 0,
                      state.lastVerificationTurnID == state.currentTurnID else {
                    throw TaskLedgerError.verificationNotPerformedInCurrentTurn(
                        taskID: id,
                        currentTurn: state.currentTurnID,
                        lastVerifiedTurn: state.lastVerificationTurnID
                    )
                }
                state.items[idx].verificationProof = cleanedProof
                state.items[idx].verifiedInTurnID = state.currentTurnID
            } else if let proof, !proof.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                state.items[idx].verificationProof = proof.trimmingCharacters(in: .whitespacesAndNewlines)
            }

            state.items[idx].status = newStatus
            if let notes {
                state.items[idx].notes = notes
            }
            state.items[idx].updatedAt = Date()
            state.historyLog.append(
                "\(Self.isoString(Date())) | \(id) -> \(newStatus.rawValue)\(proof.map { " | Kanıt: \($0)" } ?? "")"
            )
            if state.historyLog.count > 50 {
                state.historyLog.removeFirst(state.historyLog.count - 50)
            }
        }
        try persist()
    }

    /// Saves a read-only Double-Esc checkpoint into `uprise_plan.md` and marks the active task `[DURAKLATILDI]`.
    public func savePauseCheckpoint(_ checkpoint: LedgerCheckpointRecord) throws {
        lock.withLock { state in
            state.activeCheckpoint = checkpoint
            if let activeIdx = state.items.firstIndex(where: { $0.status == .inProgress }) {
                state.items[activeIdx].status = .paused
                state.items[activeIdx].notes = checkpoint.exactStoppingPoint
                state.items[activeIdx].updatedAt = checkpoint.pausedAt
            }
            state.historyLog.append(
                "\(Self.isoString(checkpoint.pausedAt)) | [DURAKLATILDI] \(checkpoint.exactStoppingPoint)"
            )
        }
        try persist()
    }

    /// Clears the active pause checkpoint after Resume Diff completes and restores the paused task to `[ÇALIŞILIYOR]`.
    public func clearPauseCheckpointForResume() throws {
        lock.withLock { state in
            state.activeCheckpoint = nil
            if let pausedIdx = state.items.firstIndex(where: { $0.status == .paused }) {
                state.items[pausedIdx].status = .inProgress
                state.items[pausedIdx].updatedAt = Date()
            }
        }
        try persist()
    }

    /// Renders the complete Markdown document (`uprise_plan.md`), also injected into the AI context on EVERY turn.
    public func renderMarkdown() -> String {
        lock.withLock { state in
            Self.renderMarkdownLocked(state: state)
        }
    }

    /// Returns a compact, authoritative context header injected into every model loop step so the model never forgets its plan.
    public func renderPromptContext() -> String {
        """
        === AKTİF GÖREV DEFTERİ (uprise_plan.md — OTOMATİK ENJEKSİYON) ===
        \(renderMarkdown())
        === KURAL: Bir adımı `[TEST EDİLDİ & ONAYLANDI]` yapmak için bu turda gerçek doğrulama yapıp somut `proof` kanıtı vermelisiniz. ===
        """
    }

    // MARK: - Persistence & Round-Trip Markdown Parser

    private func persist() throws {
        let (url, markdown) = lock.withLock { state -> (URL, String) in
            (state.fileURL, Self.renderMarkdownLocked(state: state))
        }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try markdown.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            throw TaskLedgerError.ledgerPersistenceFailed(error.localizedDescription)
        }
    }

    private static func renderMarkdownLocked(state: SharedState) -> String {
        var lines: [String] = []
        lines.append("# Uprise Proje Planı (`\(state.projectID)`)")
        lines.append("")
        lines.append("- **Hedef:** \(state.goal)")
        lines.append("- **Güncelleme:** \(Self.isoString(Date()))")
        lines.append("- **Tur:** \(state.currentTurnID)")
        lines.append("")
        lines.append("## Görev Adımları")
        lines.append("")

        if state.items.isEmpty {
            lines.append("_Henüz adım tanımlanmadı._")
        } else {
            for item in state.items {
                var line = "- `\(item.id)` \(item.status.rawValue) \(item.title)"
                if let proof = item.verificationProof, !proof.isEmpty {
                    line += " | **Kanıt:** \(proof)"
                }
                if let notes = item.notes, !notes.isEmpty {
                    line += " | **Not:** \(notes)"
                }
                lines.append(line)
            }
        }

        if let cp = state.activeCheckpoint {
            lines.append("")
            lines.append("## [DURAKLATILDI] Checkpoint Kaydı")
            lines.append("")
            lines.append("- **Durma Zamanı:** \(Self.isoString(cp.pausedAt))")
            lines.append("- **Aktif Ortam:** \(cp.activeEnvironment)")
            lines.append("- **Kaldığı Tam Nokta:** \(cp.exactStoppingPoint)")
            lines.append("- **Devam İlk Hamlesi:** \(cp.firstResumeAction)")
            lines.append("- **Kesilen Komut:** \(cp.interruptedCommand)")
            if !cp.recentActions.isEmpty {
                lines.append("- **Son Aksiyonlar:** \(cp.recentActions.joined(separator: " → "))")
            }
            if let encoded = try? JSONEncoder().encode(cp),
               let jsonString = String(data: encoded, encoding: .utf8) {
                lines.append("<!-- UPRISE_CHECKPOINT_JSON:\(jsonString) -->")
            }
        }

        if !state.historyLog.isEmpty {
            lines.append("")
            lines.append("## Son Olaylar")
            for entry in state.historyLog.suffix(10) {
                lines.append("- \(entry)")
            }
        }

        lines.append("")
        return lines.joined(separator: "\n")
    }

    private static func parse(markdown: String, fileURL: URL) throws -> TaskLedger {
        var projectID = fileURL.deletingLastPathComponent().lastPathComponent
        var goal = ""
        var items: [LedgerTaskItem] = []
        var checkpoint: LedgerCheckpointRecord?

        let lines = markdown.components(separatedBy: .newlines)
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("# Uprise Proje Planı (`"), trimmed.hasSuffix("`)") {
                projectID = String(trimmed.dropFirst("# Uprise Proje Planı (`".count).dropLast(2))
            } else if trimmed.hasPrefix("- **Hedef:** ") {
                goal = String(trimmed.dropFirst("- **Hedef:** ".count))
            } else if trimmed.hasPrefix("- `"),
                      let idEnd = trimmed.range(of: "` ", range: trimmed.index(trimmed.startIndex, offsetBy: 3)..<trimmed.endIndex) {
                let id = String(trimmed[trimmed.index(trimmed.startIndex, offsetBy: 3)..<idEnd.lowerBound])
                let remainder = String(trimmed[idEnd.upperBound...])

                if let matchedStatus = LedgerTaskStatus.allCases.first(where: { remainder.hasPrefix($0.rawValue) }) {
                    let afterStatus = String(remainder.dropFirst(matchedStatus.rawValue.count)).trimmingCharacters(in: .whitespaces)
                    let parts = afterStatus.components(separatedBy: " | ")
                    let title = parts.first ?? afterStatus
                    var proof: String?
                    var notes: String?
                    for part in parts.dropFirst() {
                        if part.hasPrefix("**Kanıt:** ") {
                            proof = String(part.dropFirst("**Kanıt:** ".count))
                        } else if part.hasPrefix("**Not:** ") {
                            notes = String(part.dropFirst("**Not:** ".count))
                        }
                    }
                    items.append(
                        LedgerTaskItem(
                            id: id,
                            title: title,
                            status: matchedStatus,
                            verificationProof: proof,
                            notes: notes
                        )
                    )
                }
            } else if trimmed.hasPrefix("<!-- UPRISE_CHECKPOINT_JSON:"), trimmed.hasSuffix(" -->") {
                let jsonStr = String(
                    trimmed.dropFirst("<!-- UPRISE_CHECKPOINT_JSON:".count).dropLast(" -->".count)
                )
                if let data = jsonStr.data(using: .utf8),
                   let decoded = try? JSONDecoder().decode(LedgerCheckpointRecord.self, from: data) {
                    checkpoint = decoded
                }
            }
        }

        let ledger = try TaskLedger(
            projectID: projectID,
            goal: goal,
            directoryURL: fileURL.deletingLastPathComponent(),
            initialTasks: []
        )
        let parsedItems = items
        let parsedCheckpoint = checkpoint
        ledger.lock.withLock { state in
            state.items = parsedItems
            state.activeCheckpoint = parsedCheckpoint
        }
        try ledger.persist()
        return ledger
    }
}
