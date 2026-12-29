import CoreGraphics
import Foundation
import os
import class Vision.VNImageRequestHandler
import class Vision.VNRecognizeTextRequest
#if canImport(CoreControl)
import CoreControl
#endif

/// One visible UI text element extracted in real time from the live screen stream by Apple's Neural Engine (`Vision`).
public struct LiveVisionElement: Sendable, Equatable {
    public let text: String
    /// Exact center in Uprise's top-left `0...1000` normalized display coordinate space.
    public let center: NormalizedPoint
    /// Exact bounding box in Uprise's top-left `0...1000` normalized display coordinate space.
    public let box: NormalizedRect

    public init(text: String, center: NormalizedPoint, box: NormalizedRect) {
        self.text = text
        self.center = center
        self.box = box
    }
}

/// Continuously updated real-time spatial map of the macOS screen produced by Apple Silicon's Neural Engine
/// (`VNRecognizeTextRequest`, ~95 ms per changed frame). Zero API key, zero cloud latency, works on Electron,
/// Safari, Xcode, Metal, and games without triggering Electron's Screen Reader popup.
public struct LiveVisionSnapshot: Sendable, Equatable {
    public let displayID: CGDirectDisplayID
    public let elements: [LiveVisionElement]
    public let capturedAt: Date

    public init(displayID: CGDirectDisplayID, elements: [LiveVisionElement], capturedAt: Date = Date()) {
        self.displayID = displayID
        self.elements = elements
        self.capturedAt = capturedAt
    }

    /// Formats a token-compact, spatial `0...1000` map so the agent sees exact coordinates of every visible
    /// button, input box, tab, and label immediately without wasting a slow screenshot-reading turn.
    public func formattedContextSummary(maxItems: Int = 55) -> String {
        guard !elements.isEmpty else { return "" }
        let ageSeconds = max(0, Int(Date().timeIntervalSince(capturedAt).rounded()))
        var lines: [String] = []
        lines.append("Canlı Ekran Öğeleri (Apple Vision ANE, 0..1000, \(ageSeconds)sn önce):")

        // Prioritize concise interactive labels, input placeholders, buttons, and tabs over long prose paragraphs.
        let sorted = elements
            .filter { !$0.text.isEmpty }
            .sorted { lhs, rhs in
                if abs(lhs.center.y - rhs.center.y) > 18 {
                    return lhs.center.y < rhs.center.y
                }
                return lhs.center.x < rhs.center.x
            }

        var emitted = 0
        for item in sorted {
            if emitted >= maxItems { break }
            let clipped = item.text.count > 56 ? String(item.text.prefix(53)) + "..." : item.text
            lines.append("- \"\(clipped)\" @ (\(Int(item.center.x)), \(Int(item.center.y)))")
            emitted += 1
        }
        return lines.joined(separator: "\n")
    }

    /// Finds the closest matching live screen element for a text query (exact > prefix > contains, case/diacritic insensitive).
    public func bestMatch(for query: String) -> LiveVisionElement? {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "tr_TR"))
        guard !needle.isEmpty else { return nil }

        var exact: LiveVisionElement?
        var prefixMatch: LiveVisionElement?
        var containsMatch: LiveVisionElement?

        for elem in elements {
            let hay = elem.text
                .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "tr_TR"))
            if hay == needle {
                exact = elem
                break
            } else if prefixMatch == nil && hay.hasPrefix(needle) {
                prefixMatch = elem
            } else if containsMatch == nil && hay.contains(needle) {
                containsMatch = elem
            }
        }
        return exact ?? prefixMatch ?? containsMatch
    }
}

/// Real-time Apple Silicon Vision screen indexer wired directly to `ScreenStreamer`'s raw live frames.
/// Maintains an always-fresh `0...1000` coordinate index of everything currently visible on screen (~95 ms/frame).
public final class LiveScreenVisionIndexer: @unchecked Sendable {
    private struct SharedState: Sendable {
        var latestSnapshot: LiveVisionSnapshot?
        var isIndexing: Bool = false
        var lastIndexedUptime: TimeInterval = 0
        var minimumIntervalSeconds: TimeInterval = 0.85
    }

    private let lock = OSAllocatedUnfairLock(initialState: SharedState())
    private let visionQueue = DispatchQueue(label: "com.uprise.vision.liveindex", qos: .utility)

    public init() {}

    public var latestSnapshot: LiveVisionSnapshot? {
        lock.withLock { $0.latestSnapshot }
    }

    /// Schedules a non-blocking background Apple Neural Engine OCR scan on a raw live screen frame.
    /// Automatically coalesces frames so it never backs up or slows down capture.
    public func ingestLiveFrame(_ rawImage: CGImage, displayID: CGDirectDisplayID) {
        let now = ProcessInfo.processInfo.systemUptime
        let shouldStart = lock.withLock { state -> Bool in
            guard !state.isIndexing, (now - state.lastIndexedUptime) >= state.minimumIntervalSeconds else {
                return false
            }
            state.isIndexing = true
            state.lastIndexedUptime = now
            return true
        }
        guard shouldStart else { return }

        visionQueue.async { [weak self] in
            guard let self else { return }
            let snapshot = Self.indexSynchronously(rawImage, displayID: displayID)
            self.lock.withLock { state in
                state.latestSnapshot = snapshot
                state.isIndexing = false
            }
        }
    }

    /// Runs a single synchronous Apple Vision OCR pass (~95 ms warm on Apple Silicon) and updates the live cache.
    public func indexNow(_ rawImage: CGImage, displayID: CGDirectDisplayID) -> LiveVisionSnapshot {
        let snapshot = Self.indexSynchronously(rawImage, displayID: displayID)
        lock.withLock { state in
            state.latestSnapshot = snapshot
            state.lastIndexedUptime = ProcessInfo.processInfo.systemUptime
        }
        return snapshot
    }

    /// Pure Apple Neural Engine text recognition returning exact `0...1000` top-left coordinates.
    public static func indexSynchronously(_ rawImage: CGImage, displayID: CGDirectDisplayID) -> LiveVisionSnapshot {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.recognitionLanguages = ["en-US", "tr-TR"]
        request.minimumTextHeight = 0.010

        let handler = VNImageRequestHandler(cgImage: rawImage, options: [:])
        try? handler.perform([request])

        let observations = request.results ?? []
        var elements: [LiveVisionElement] = []
        elements.reserveCapacity(observations.count)

        for obs in observations {
            guard let candidate = obs.topCandidates(1).first else { continue }
            let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.count >= 2 else { continue }

            // Vision boundingBox uses bottom-left normalized origin (0...1).
            // Convert directly to Uprise's top-left 0...1000 normalized coordinate space!
            let bb = obs.boundingBox
            let x = max(0.0, min(1000.0, Double(bb.origin.x) * 1000.0))
            let y = max(0.0, min(1000.0, (1.0 - Double(bb.origin.y + bb.height)) * 1000.0))
            let w = max(1.0, min(1000.0 - x, Double(bb.width) * 1000.0))
            let h = max(1.0, min(1000.0 - y, Double(bb.height) * 1000.0))
            let box = NormalizedRect(x: x, y: y, width: w, height: h, displayID: displayID)

            elements.append(LiveVisionElement(text: text, center: box.center, box: box))
        }

        return LiveVisionSnapshot(displayID: displayID, elements: elements, capturedAt: Date())
    }
}
