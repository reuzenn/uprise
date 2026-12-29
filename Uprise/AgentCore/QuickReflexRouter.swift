import AppKit
import Foundation
#if canImport(CoreControl)
import CoreControl
#endif

/// Unambiguous local OS reflex command that can execute natively in Swift in < 150 ms
/// with ZERO cloud LLM latency and ZERO API key.
public enum QuickReflexAction: Sendable, Equatable {
    case openApp(String)
    case quitApp(String)
    case openURL(url: String, browser: String?)
    case switchDesktop(direction: String, count: Int)
    case quitUpriseSelf
}

/// Pure classifier + executor for unambiguous instant macOS voice/text commands.
/// Any multi-step, ambiguous, or visual UI command returns `nil` and falls straight through to Antigravity Pro!
public struct QuickReflexRouter: Sendable {
    public init() {}

    /// Classifies simple, single-intent Turkish/English commands for instant local execution.
    /// Strictly conservative: if the prompt contains conjunctions ("ve", "sonra", "tıkla", "yaz", "mouse", "fare", "spotlight")
    /// or multiple clauses, returns `nil` so the AI agent handles the full intent accurately.
    public func match(_ rawPrompt: String) -> QuickReflexAction? {
        let trimmed = rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 90 else { return nil }

        let lower = trimmed
            .lowercased(with: Locale(identifier: "tr_TR"))
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "?", with: "")
            .replacingOccurrences(of: "!", with: "")
            .replacingOccurrences(of: ".", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // Never intercept multi-step, GUI-click, typing, or code/project prompts!
        let complexHints = [
            " ve ", " sonra ", "tıkla", "tikla", "bas ", " bas", "yaz", "mouse", "fare",
            "spotlight", "ara ", "şarkı", "sarki", "müzik aç", "oynat", "kodla", "proje",
            "sil", "kaldır", "kaldir", "ekran", "görüyor", "goruyor", "bul", "ayarla", "kopyala"
        ]
        if complexHints.contains(where: { lower.contains($0) }) {
            return nil
        }

        // 1. Self-close commands ("kendini kapat", "uprise'ı kapat", "uprise kapat")
        let selfClosePatterns = [
            "kendini kapat", "uprise'ı kapat", "upriseı kapat", "uprise kapat",
            "uprise'i kapat", "teşekkürler kendini kapat", "tesekkurler kendini kapat",
            "uygulamayı kapat kendini"
        ]
        if selfClosePatterns.contains(where: { lower == $0 || lower.hasSuffix($0) }) {
            return .quitUpriseSelf
        }

        // 2. Desktop / Spaces switching
        if lower.contains("masaüstü") || lower.contains("masaustu") || lower.contains("ekrana geç") || lower.contains("mission control") {
            if lower.contains("mission control") {
                return .switchDesktop(direction: "mission_control", count: 1)
            }
            if lower.contains("sol") || lower.contains("önceki") || lower.contains("onceki") {
                return .switchDesktop(direction: "left", count: 1)
            }
            if lower.contains("sağ") || lower.contains("sag") || lower.contains("sonraki") {
                return .switchDesktop(direction: "right", count: 1)
            }
            for n in 1...5 {
                if lower.contains("\(n)") {
                    return .switchDesktop(direction: "desktop_\(n)", count: 1)
                }
            }
        }
        if ["sağa geç", "saga gec", "sağdaki masaüstüne geç", "sagdakine gec"].contains(lower) {
            return .switchDesktop(direction: "right", count: 1)
        }
        if ["sola geç", "sola gec", "soldaki masaüstüne geç", "soldakine gec"].contains(lower) {
            return .switchDesktop(direction: "left", count: 1)
        }

        // 3. Direct popular web apps (single-intent)
        if isSimpleOpenVerb(lower) {
            if lower.contains("youtube music") || lower.contains("yt music") {
                return .openURL(url: "https://music.youtube.com", browser: "Safari")
            }
            if lower.contains("youtube") && !lower.contains("music") {
                return .openURL(url: "https://www.youtube.com", browser: "Safari")
            }
        }

        // 4. Direct known macOS app open / quit
        let knownApps: [(aliases: [String], target: String)] = [
            (["safari"], "Safari"),
            (["etkinlik monitörü", "etkinlik monitoru", "activity monitor"], "com.apple.ActivityMonitor"),
            (["finder"], "Finder"),
            (["terminal"], "Terminal"),
            (["xcode"], "Xcode"),
            (["blender"], "Blender"),
            (["notlar", "notes"], "Notes"),
            (["hesap makinesi", "calculator"], "Calculator"),
            (["sistem ayarları", "sistem ayarlari", "ayarlar"], "System Settings"),
            (["takvim", "calendar"], "Calendar"),
            (["mesajlar", "messages"], "Messages"),
            (["spotify"], "Spotify"),
            (["chrome", "google chrome"], "Google Chrome"),
            (["antigravity ide"], "Antigravity IDE"),
            (["antigravity"], "Antigravity"),
            (["iphone yansıtma", "iphone yansitma", "iphone mirroring"], "com.apple.ScreenContinuity")
        ]

        if isSimpleQuitVerb(lower) {
            for entry in knownApps {
                if entry.aliases.contains(where: { lower.contains($0) }) {
                    return .quitApp(entry.target)
                }
            }
        }

        if isSimpleOpenVerb(lower) {
            for entry in knownApps {
                if entry.aliases.contains(where: { lower.contains($0) }) {
                    return .openApp(entry.target)
                }
            }
        }

        return nil
    }

    private func isSimpleOpenVerb(_ lower: String) -> Bool {
        let openSuffixes = [
            " aç", " ac", " açar mısın", " acar misin", " açsana", " acsana",
            " öne getir", " one getir", " getir", " göster", " goster", " başlat", " baslat",
            " masaüstüne geç", " masaustune gec"
        ]
        return openSuffixes.contains(where: { lower.hasSuffix($0) || lower.contains("\($0) ") })
    }

    private func isSimpleQuitVerb(_ lower: String) -> Bool {
        let quitSuffixes = [
            " kapat", " kapatır mısın", " kapatir misin", " kapatsana", " çık", " cik"
        ]
        return quitSuffixes.contains(where: { lower.hasSuffix($0) })
    }

    /// Gracefully quits a running macOS application (equivalent to Cmd+Q — never deletes files).
    @MainActor
    public static func quitRunningApplication(nameOrBundleID query: String) -> String {
        let apps = NSWorkspace.shared.runningApplications
        if let match = apps.first(where: {
            $0.bundleIdentifier?.caseInsensitiveCompare(query) == .orderedSame ||
            $0.localizedName?.caseInsensitiveCompare(query) == .orderedSame
        }) {
            let name = match.localizedName ?? query
            match.terminate()
            return "\(name) kapatıldı."
        }
        return "\(query) zaten açık değil."
    }
}
