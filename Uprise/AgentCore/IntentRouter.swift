import Foundation

/// Execution mode selected by IntentRouter:
/// - `quick`: 1–10 step single-shot actions creating ZERO plan/ledger files on disk.
/// - `project`: Multi-app, long-horizon workflows tracked via `uprise_plan.md`.
public enum ExecutionMode: String, Codable, Sendable, Equatable {
    case quick
    case project
}

/// Classification outcome with transparent rationale and detected capabilities/apps.
public struct RoutingDecision: Sendable, Equatable {
    public let mode: ExecutionMode
    public let confidence: Double
    public let rationale: String
    public let detectedProjectHints: [String]
    public let suggestedMCPServers: [String]

    public init(
        mode: ExecutionMode,
        confidence: Double,
        rationale: String,
        detectedProjectHints: [String] = [],
        suggestedMCPServers: [String] = []
    ) {
        self.mode = mode
        self.confidence = confidence
        self.rationale = rationale
        self.detectedProjectHints = detectedProjectHints
        self.suggestedMCPServers = suggestedMCPServers
    }
}

/// Reason why an ongoing Quick Mode task automatically escalated to Project Mode.
public enum EscalationTrigger: Sendable, Equatable {
    case stepLimitExceeded(steps: Int)
    case repeatedObstacles(stuckCount: Int)
    case externalMCPRequired(serverID: String)
    case multiAppWorkflowDetected(appCount: Int)
}

/// Intelligent router separating lightweight 1–10 step Quick Mode tasks from multi-app,
/// long-horizon Project Mode workflows — with automatic runtime escalation.
public struct IntentRouter: Sendable {
    public let quickModeMaxSteps: Int

    private static let projectKeywords: [(keyword: String, weight: Int)] = [
        ("proje", 3), ("project", 3),
        ("oyun", 3), ("game", 3),
        ("kodla", 3), ("uygulama geliştir", 3), ("uygulama yaz", 3), ("build an app", 3), ("create an app", 3),
        ("blender", 3), ("3d model", 3), ("3d sahne", 3),
        ("mcp kur", 3), ("mcp sunucusu", 3), ("install mcp", 3),
        ("antigravity", 2), ("xcode", 2), ("unity", 3), ("unreal", 3), ("godot", 3),
        ("test et", 2), ("derle", 2), ("compile", 2), ("refactor", 2),
        ("mimari", 2), ("veritabanı", 2), ("backend", 2), ("frontend", 2),
        ("sıfırdan", 3), ("from scratch", 3), ("tam uygulama", 3), ("baştan sona", 3),
        ("rapor hazırla", 2), ("otomasyon kur", 2), ("deploy", 2)
    ]

    private static let quickActionKeywords: [String] = [
        "aç", "çal", "oynat", "kapat", "sesi", "parlaklığı", "ara", "bul",
        "mesaj gönder", "mail at", "ekran görüntüsü", "not al", "hatırlat",
        "open", "play", "pause", "mute", "search", "volume", "close"
    ]

    private static let knownAppNames: [String] = [
        "safari", "chrome", "youtube", "spotify", "blender", "xcode",
        "antigravity", "vscode", "cursor", "terminal", "finder", "slack",
        "discord", "figma", "notion", "unity", "godot", "unreal"
    ]

    private static let mcpMatchers: [(serverID: String, keywords: [String])] = [
        ("blender-mcp", ["blender", "3d model", "3d sahne", "mesh", "render", "shader"]),
        ("xcode-mcp", ["xcode", "xcodeproj", "ios simulator", "xcodebuild"]),
        ("git-mcp", ["git mcp", "commit geçmişi"]),
        ("filesystem-mcp", ["filesystem mcp"])
    ]

    public init(quickModeMaxSteps: Int = 10) {
        self.quickModeMaxSteps = max(3, quickModeMaxSteps)
    }

    /// Classifies an incoming user prompt into `.quick` or `.project`.
    public func classify(_ prompt: String) -> RoutingDecision {
        let lower = prompt.lowercased(with: Locale(identifier: "tr_TR"))
        var score = 0
        var hints: [String] = []

        for (kw, weight) in Self.projectKeywords {
            if lower.contains(kw) {
                score += weight
                hints.append(kw)
            }
        }

        // Detect multi-app orchestration (2+ distinct applications mentioned).
        let mentionedApps = Self.knownAppNames.filter { lower.contains($0) }
        let nonWebApps = mentionedApps.filter { $0 != "youtube" && $0 != "spotify" }
        if nonWebApps.count >= 2 {
            score += 3
            hints.append("çoklu-uygulama:\(nonWebApps.joined(separator: "+"))")
        }

        // Detect multi-clause chained instructions (commas / "sonra" / "ardından" / "ve" chains).
        let clauseCount = lower
            .components(separatedBy: CharacterSet(charactersIn: ",;\n"))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.count > 4 }
            .count
        if clauseCount >= 3 {
            score += 2
            hints.append("çok-aşamalı(\(clauseCount))")
        }

        if prompt.count > 180 {
            score += 2
            hints.append("uzun-spesifikasyon")
        }

        // Identify recommended trusted MCP servers from prompt intent.
        var suggestedMCPs: [String] = []
        for entry in Self.mcpMatchers {
            if entry.keywords.contains(where: { lower.contains($0) }) {
                suggestedMCPs.append(entry.serverID)
            }
        }
        if !suggestedMCPs.isEmpty {
            score += 2
        }

        if score >= 4 {
            return RoutingDecision(
                mode: .project,
                confidence: min(0.98, 0.65 + Double(score) * 0.05),
                rationale: "Çok aşamalı veya uzun soluklu görev algılandı; uprise_plan.md ile Proje Modu başlatılıyor.",
                detectedProjectHints: hints,
                suggestedMCPServers: suggestedMCPs
            )
        }

        let hasQuickHint = Self.quickActionKeywords.contains { lower.contains($0) }
        return RoutingDecision(
            mode: .quick,
            confidence: hasQuickHint ? 0.90 : 0.72,
            rationale: "Tek seferlik kısa görev; diskte dosya oluşturmadan doğrudan Hızlı Modda yürütülüyor.",
            detectedProjectHints: hints,
            suggestedMCPServers: suggestedMCPs
        )
    }

    /// Evaluates whether an active Quick Mode session must auto-escalate to Project Mode.
    public func evaluateAutoEscalation(
        currentMode: ExecutionMode,
        completedSteps: Int,
        stuckEvents: Int,
        distinctAppsTouched: Int,
        requestedMCPServerID: String? = nil
    ) -> EscalationTrigger? {
        guard currentMode == .quick else { return nil }

        if completedSteps > quickModeMaxSteps {
            return .stepLimitExceeded(steps: completedSteps)
        }
        if stuckEvents >= 2 {
            return .repeatedObstacles(stuckCount: stuckEvents)
        }
        if let server = requestedMCPServerID, !server.isEmpty {
            return .externalMCPRequired(serverID: server)
        }
        if distinctAppsTouched >= 3 {
            return .multiAppWorkflowDetected(appCount: distinctAppsTouched)
        }
        return nil
    }
}
