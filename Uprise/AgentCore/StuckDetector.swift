import Foundation
import os
#if canImport(CoreCapture)
import CoreCapture
#endif

/// Diagnosis emitted by StuckDetector after every executed tool step.
public enum StuckDiagnosis: Sendable, Equatable {
    case progressing
    case stuckNoVisualChange(consecutiveSteps: Int, suggestedDirective: String)
    case stuckRepeatedAction(toolName: String, consecutiveCount: Int, suggestedDirective: String)

    public var isStuck: Bool {
        if case .progressing = self { return false }
        return true
    }

    public var directive: String? {
        switch self {
        case .progressing:
            return nil
        case .stuckNoVisualChange(_, let dir), .stuckRepeatedAction(_, _, let dir):
            return dir
        }
    }
}

/// Detects dead loops when:
/// 1. 3 consecutive actions cause virtually no visual screen change (< 0.5% diff), OR
/// 2. 3 consecutive identical tool calls with identical parameters are repeated.
/// Injects a mandatory alternative-strategy directive into the model loop to break out.
public final class StuckDetector: @unchecked Sendable {
    private struct ActionObservation: Sendable {
        let toolName: String
        let canonicalArgs: String
        let diffFraction: Double
        let timestamp: Date
    }

    private struct SharedState: Sendable {
        var history: [ActionObservation] = []
        var totalStuckTriggers: Int = 0
    }

    public let consecutiveThreshold: Int
    public let staticDiffThreshold: Double
    private let lock = OSAllocatedUnfairLock(initialState: SharedState())

    public init(consecutiveThreshold: Int = 3, staticDiffThreshold: Double = 0.005) {
        self.consecutiveThreshold = max(2, consecutiveThreshold)
        self.staticDiffThreshold = staticDiffThreshold
    }

    public var totalStuckTriggers: Int {
        lock.withLock { $0.totalStuckTriggers }
    }

    public func reset() {
        lock.withLock { state in
            state.history.removeAll()
            state.totalStuckTriggers = 0
        }
    }

    /// Records an executed tool action along with the visual screen diff measured after the action.
    public func recordAction(
        toolName: String,
        canonicalArgs: String,
        preFrameFingerprint: [UInt8]?,
        postFrameFingerprint: [UInt8]?,
        explicitDiffFraction: Double? = nil
    ) -> StuckDiagnosis {
        let diff: Double
        if let explicit = explicitDiffFraction {
            diff = explicit
        } else if let pre = preFrameFingerprint, let post = postFrameFingerprint, !pre.isEmpty, pre.count == post.count {
            diff = FrameDiffAnalyzer.diffFraction(between: pre, and: post)
        } else {
            diff = 1.0
        }

        let obs = ActionObservation(
            toolName: toolName,
            canonicalArgs: canonicalArgs,
            diffFraction: diff,
            timestamp: Date()
        )

        return lock.withLock { state -> StuckDiagnosis in
            state.history.append(obs)
            if state.history.count > 20 {
                state.history.removeFirst(state.history.count - 20)
            }

            let tail = Array(state.history.suffix(consecutiveThreshold))
            guard tail.count == consecutiveThreshold else {
                return .progressing
            }

            // Check 1: 3 consecutive identical tool calls with identical parameters.
            let allIdentical = tail.allSatisfy {
                $0.toolName == obs.toolName && $0.canonicalArgs == obs.canonicalArgs
            }
            if allIdentical {
                state.totalStuckTriggers += 1
                // Clear window so the next fresh strategy gets a clean slate.
                state.history.removeAll()
                let directive = """
                [TAKILMA KIRICI UYARISI] '\(obs.toolName)' aracı aynı parametrelerle art arda \(consecutiveThreshold) kez tekrarlandı.
                ZORUNLU STRATEJİ DEĞİŞİKLİĞİ: Aynı çağrıyı tekrarlama! Bunun yerine:
                1. Metal/3D/küçük UI için `zoom_region` ile 1:1 Retina yakınlaştırma yap,
                2. Uygulama/dosya için tıklama yerine `open_app` / `find_files` veya klavye kısayolu kullan,
                3. Mümkünse ilgili MCP aracına veya kabuk komutuna geç.
                """
                return .stuckRepeatedAction(
                    toolName: obs.toolName,
                    consecutiveCount: consecutiveThreshold,
                    suggestedDirective: directive
                )
            }

            // Check 2: 3 consecutive visual UI actions produced < 0.5% screen change.
            let nonPassiveAction = !["wait", "zoom_region", "update_ledger", "overlay_draw"].contains(obs.toolName)
            let allStatic = nonPassiveAction && tail.allSatisfy {
                !["wait", "zoom_region", "update_ledger", "overlay_draw"].contains($0.toolName) &&
                $0.diffFraction < staticDiffThreshold
            }
            if allStatic {
                state.totalStuckTriggers += 1
                state.history.removeAll()
                let directive = """
                [TAKILMA KIRICI UYARISI] Son \(consecutiveThreshold) aksiyon ekranda hiçbir görsel değişiklik (< %0.5) oluşturmadı.
                ZORUNLU STRATEJİ DEĞİŞİKLİĞİ: Hedef pencere odakta olmayabilir veya tıklanan koordinat yanlış olabilir.
                1. Önce hedef uygulamanın gerçekten önde olduğunu doğrula (`open_app`),
                2. Hedef bölgeyi `zoom_region` ile yakından incele veya AX ağacındaki kesin koordinatları kullan,
                3. Alternatif bir klavye kısayolu, terminal veya MCP aracı dene.
                """
                return .stuckNoVisualChange(
                    consecutiveSteps: consecutiveThreshold,
                    suggestedDirective: directive
                )
            }

            return .progressing
        }
    }
}
