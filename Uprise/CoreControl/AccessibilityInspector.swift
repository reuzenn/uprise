import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Summary of an interactive accessibility element extracted from the frontmost macOS window.
public struct AccessibleElementSummary: Codable, Sendable, Equatable {
    public let role: String
    public let subrole: String?
    public let title: String
    public let valuePreview: String?
    public let identifier: String?
    public let normalizedRect: NormalizedRect
    public let isEnabled: Bool

    public init(
        role: String,
        subrole: String?,
        title: String,
        valuePreview: String?,
        identifier: String?,
        normalizedRect: NormalizedRect,
        isEnabled: Bool
    ) {
        self.role = role
        self.subrole = subrole
        self.title = title
        self.valuePreview = valuePreview
        self.identifier = identifier
        self.normalizedRect = normalizedRect
        self.isEnabled = isEnabled
    }
}

/// Snapshot of the frontmost application's window and interactive accessibility hierarchy.
public struct FrontmostAppSnapshot: Codable, Sendable, Equatable {
    public let pid: pid_t
    public let bundleIdentifier: String
    public let applicationName: String
    public let windowTitle: String
    public let displayID: CGDirectDisplayID
    public let windowNormalizedRect: NormalizedRect?
    public let elements: [AccessibleElementSummary]
    /// True for Metal/OpenGL/3D engines (e.g. Blender, games) where AX tree is empty or opaque,
    /// signaling the agent to use `zoom_region` for 1:1 Retina inspection.
    public let isLikelyOpaqueRenderSurface: Bool
    /// Snapshot of visible top-level on-screen windows (0...1000 normalized boxes) so the agent
    /// immediately knows where every app sits on screen (even background Electron windows).
    public let visibleWindowsSummary: [String]
    public let capturedAt: Date

    public init(
        pid: pid_t,
        bundleIdentifier: String,
        applicationName: String,
        windowTitle: String,
        displayID: CGDirectDisplayID,
        windowNormalizedRect: NormalizedRect?,
        elements: [AccessibleElementSummary],
        isLikelyOpaqueRenderSurface: Bool,
        visibleWindowsSummary: [String] = [],
        capturedAt: Date = Date()
    ) {
        self.pid = pid
        self.bundleIdentifier = bundleIdentifier
        self.applicationName = applicationName
        self.windowTitle = windowTitle
        self.displayID = displayID
        self.windowNormalizedRect = windowNormalizedRect
        self.elements = elements
        self.isLikelyOpaqueRenderSurface = isLikelyOpaqueRenderSurface
        self.visibleWindowsSummary = visibleWindowsSummary
        self.capturedAt = capturedAt
    }

    /// Concise, token-efficient summary injected into the agent's context on each observation step.
    public func formattedContextSummary(maxElements: Int = 45) -> String {
        var lines: [String] = []
        lines.append("Aktif Uygulama: \(applicationName) (\(bundleIdentifier), PID \(pid))")
        lines.append("Pencere: \(windowTitle.isEmpty ? "(Başlıksız)" : windowTitle) | DisplayID: \(displayID)")
        if !visibleWindowsSummary.isEmpty {
            lines.append("Görünür Pencereler (0..1000): " + visibleWindowsSummary.joined(separator: " | "))
        }
        if isLikelyOpaqueRenderSurface {
            lines.append("Not: AX ağacı zayıf/Metal-OpenGL yüzeyi algılandı — detaylı inceleme için `zoom_region` kullanın.")
        }
        if elements.isEmpty {
            lines.append("Etkileşimli AX Elemanları: (yok)")
        } else {
            lines.append("Etkileşimli AX Elemanları (\(min(elements.count, maxElements))/\(elements.count)):")
            for elem in elements.prefix(maxElements) {
                let c = elem.normalizedRect.center
                let label = elem.title.isEmpty ? (elem.identifier ?? elem.role) : elem.title
                let valSuffix = elem.valuePreview.map { " = \"\($0)\"" } ?? ""
                let stateSuffix = elem.isEnabled ? "" : " [pasif]"
                lines.append(
                    "- [\(elem.role)] \"\(label)\"\(valSuffix)\(stateSuffix) @ (\(Int(c.x)), \(Int(c.y))) box=(\(Int(elem.normalizedRect.x)),\(Int(elem.normalizedRect.y)),\(Int(elem.normalizedRect.width)),\(Int(elem.normalizedRect.height)))"
                )
            }
        }
        return lines.joined(separator: "\n")
    }
}

/// Inspects the macOS Accessibility hierarchy (`AXUIElement`) of the frontmost app and translates
/// all element frames into Uprise's normalized 0...1000 coordinate system.
public final class AccessibilityInspector: Sendable {
    private let mapper: CoordinateMapper
    private let maxDepth: Int
    private let maxElements: Int
    private let maxVisitedNodes: Int
    private let maxInspectionDuration: TimeInterval

    private static let interactiveRoles: Set<String> = [
        "AXButton",
        "AXTextField",
        "AXTextArea",
        "AXSearchField",
        "AXMenuItem",
        "AXMenuButton",
        "AXPopUpButton",
        "AXCheckBox",
        "AXRadioButton",
        "AXTab",
        "AXLink",
        "AXComboBox",
        "AXSlider",
        "AXToolbarButton",
        "AXDisclosureTriangle",
        "AXSegmentedControl",
        "AXCell",
        "AXRow",
        "AXStaticText"
    ]

    private static let knownOpaqueBundlePrefixes: [String] = [
        "org.blenderfoundation.blender",
        "com.unity3d.",
        "com.epicgames.UnrealEditor",
        "org.godotengine.godot",
        "com.valvesoftware.steam"
    ]

    public init(
        mapper: CoordinateMapper = CoordinateMapper(),
        maxDepth: Int = 4,
        maxElements: Int = 45,
        maxVisitedNodes: Int = 180,
        maxInspectionDuration: TimeInterval = 0.18
    ) {
        self.mapper = mapper
        self.maxDepth = maxDepth
        self.maxElements = maxElements
        self.maxVisitedNodes = maxVisitedNodes
        self.maxInspectionDuration = maxInspectionDuration
    }

    /// Returns whether the process currently holds macOS Accessibility trust (non-prompting).
    public static func isAccessibilityTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    /// Captures the frontmost application's window title, PID, and interactive AX elements.
    public func inspectFrontmostApplication() -> FrontmostAppSnapshot? {
        guard let app = NSWorkspace.shared.frontmostApplication else {
            return nil
        }
        return inspectApplication(
            pid: app.processIdentifier,
            bundleIdentifier: app.bundleIdentifier ?? "unknown.bundle",
            applicationName: app.localizedName ?? "Unknown"
        )
    }

    /// Inspects a specific running application by PID.
    public func inspectApplication(
        pid: pid_t,
        bundleIdentifier: String,
        applicationName: String
    ) -> FrontmostAppSnapshot {
        let displays = mapper.activeDisplays()
        let appElement = AXUIElementCreateApplication(pid)

        // Enable accessibility tree for Electron/Chromium apps (Antigravity, VS Code, Chrome, Slack, Discord).
        if AXIsProcessTrusted() {
            AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }

        let focusedWindow = copyElementAttribute(appElement, attribute: kAXFocusedWindowAttribute as CFString)
            ?? copyElementAttribute(appElement, attribute: kAXMainWindowAttribute as CFString)

        let windowTitle = focusedWindow.flatMap { copyStringAttribute($0, attribute: kAXTitleAttribute as CFString) } ?? ""
        let windowFrame = focusedWindow.flatMap { copyFrame($0) }

        let targetDisplay: DisplayDescriptor
        if let frame = windowFrame {
            let center = CGPoint(x: frame.midX, y: frame.midY)
            targetDisplay = mapper.displayContaining(globalPoint: center, in: displays)
        } else {
            targetDisplay = mapper.resolveDisplay(displayID: nil, in: displays)
        }

        let windowNormalized = windowFrame.map { mapper.globalRectToNormalized($0, display: targetDisplay) }
        let visibleWindows = collectVisibleWindowBoxes(display: targetDisplay, limit: 6)

        var collected: [AccessibleElementSummary] = []
        if let root = focusedWindow, AXIsProcessTrusted() {
            var visitedCount = 0
            let deadline = ProcessInfo.processInfo.systemUptime + maxInspectionDuration
            traverse(
                element: root,
                depth: 0,
                display: targetDisplay,
                deadline: deadline,
                visitedCount: &visitedCount,
                results: &collected
            )
        }

        let matchesOpaqueBundle = Self.knownOpaqueBundlePrefixes.contains {
            bundleIdentifier.lowercased().hasPrefix($0.lowercased())
        }
        let isLargeWindowWithSparseAX = (windowFrame?.width ?? 0) > 400 &&
            (windowFrame?.height ?? 0) > 300 &&
            collected.count < 3

        return FrontmostAppSnapshot(
            pid: pid,
            bundleIdentifier: bundleIdentifier,
            applicationName: applicationName,
            windowTitle: windowTitle,
            displayID: targetDisplay.displayID,
            windowNormalizedRect: windowNormalized,
            elements: collected,
            isLikelyOpaqueRenderSurface: matchesOpaqueBundle || isLargeWindowWithSparseAX,
            visibleWindowsSummary: visibleWindows
        )
    }

    private func collectVisibleWindowBoxes(display: DisplayDescriptor, limit: Int) -> [String] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var results: [String] = []
        var seenApps: Set<String> = []
        for info in list {
            let layer = (info[kCGWindowLayer as String] as? Int) ?? 0
            guard layer == 0 else { continue }
            guard let owner = info[kCGWindowOwnerName as String] as? String, !owner.isEmpty else { continue }
            let lowerOwner = owner.lowercased()
            if lowerOwner == "uprise" || lowerOwner == "dynamac" || lowerOwner == "window server" {
                continue
            }
            guard let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  rect.width >= 80, rect.height >= 60 else {
                continue
            }
            let norm = mapper.globalRectToNormalized(rect, display: display)
            guard norm.width >= 30, norm.height >= 30 else { continue }
            let title = (info[kCGWindowName as String] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let dedupKey = "\(owner)|\(Int(norm.x))|\(Int(norm.y))"
            if seenApps.contains(dedupKey) { continue }
            seenApps.insert(dedupKey)

            let titlePart = title.isEmpty ? "" : " \"\(title.prefix(24))\""
            results.append("\(owner)\(titlePart) box=(\(Int(norm.x)),\(Int(norm.y)),\(Int(norm.width)),\(Int(norm.height)))")
            if results.count >= limit { break }
        }
        return results
    }

    private func traverse(
        element: AXUIElement,
        depth: Int,
        display: DisplayDescriptor,
        deadline: TimeInterval,
        visitedCount: inout Int,
        results: inout [AccessibleElementSummary]
    ) {
        guard depth <= maxDepth,
              results.count < maxElements,
              visitedCount < maxVisitedNodes,
              ProcessInfo.processInfo.systemUptime < deadline else { return }
        visitedCount += 1

        let role = copyStringAttribute(element, attribute: kAXRoleAttribute as CFString) ?? ""

        if Self.interactiveRoles.contains(role), let frame = copyFrame(element), frame.width >= 4, frame.height >= 4 {
            let title = copyStringAttribute(element, attribute: kAXTitleAttribute as CFString)
                ?? copyStringAttribute(element, attribute: kAXDescriptionAttribute as CFString)
                ?? copyStringAttribute(element, attribute: kAXHelpAttribute as CFString)
                ?? ""
            let identifier = copyStringAttribute(element, attribute: kAXIdentifierAttribute as CFString)
            let subrole = copyStringAttribute(element, attribute: kAXSubroleAttribute as CFString)
            let rawValue = copyStringAttribute(element, attribute: kAXValueAttribute as CFString)
            let valuePreview = rawValue.map { String($0.prefix(60)) }
            let isEnabled = copyBoolAttribute(element, attribute: kAXEnabledAttribute as CFString) ?? true

            let isStaticTextWithoutContent = (role == "AXStaticText" && title.isEmpty && (valuePreview ?? "").isEmpty)
            if !isStaticTextWithoutContent {
                let normRect = mapper.globalRectToNormalized(frame, display: display)
                if normRect.width > 0 && normRect.height > 0 {
                    results.append(
                        AccessibleElementSummary(
                            role: role,
                            subrole: subrole,
                            title: title.isEmpty ? (valuePreview ?? "") : title,
                            valuePreview: (role == "AXStaticText") ? nil : valuePreview,
                            identifier: identifier,
                            normalizedRect: normRect,
                            isEnabled: isEnabled
                        )
                    )
                }
            }
        }

        guard let children = copyChildren(element) else { return }
        for child in children {
            if results.count >= maxElements || visitedCount >= maxVisitedNodes || ProcessInfo.processInfo.systemUptime >= deadline {
                break
            }
            traverse(
                element: child,
                depth: depth + 1,
                display: display,
                deadline: deadline,
                visitedCount: &visitedCount,
                results: &results
            )
        }
    }

    private func copyElementAttribute(_ element: AXUIElement, attribute: CFString) -> AXUIElement? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard result == .success, let unwrapped = value else { return nil }
        guard CFGetTypeID(unwrapped) == AXUIElementGetTypeID() else { return nil }
        return (unwrapped as! AXUIElement)
    }

    private func copyChildren(_ element: AXUIElement) -> [AXUIElement]? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value)
        guard result == .success, let array = value as? [AXUIElement] else { return nil }
        return array
    }

    private func copyStringAttribute(_ element: AXUIElement, attribute: CFString) -> String? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard result == .success, let str = value as? String else { return nil }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func copyBoolAttribute(_ element: AXUIElement, attribute: CFString) -> Bool? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard result == .success else { return nil }
        if let num = value as? NSNumber {
            return num.boolValue
        }
        return nil
    }

    private func copyFrame(_ element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef,
              let sizeVal = sizeRef,
              CFGetTypeID(posVal) == AXValueGetTypeID(),
              CFGetTypeID(sizeVal) == AXValueGetTypeID() else {
            return nil
        }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posVal as! AXValue, .cgPoint, &point),
              AXValueGetValue(sizeVal as! AXValue, .cgSize, &size) else {
            return nil
        }
        return CGRect(origin: point, size: size)
    }
}
