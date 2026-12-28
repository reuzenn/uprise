import AppKit
import CoreGraphics
import Foundation
#if canImport(CoreControl)
import CoreControl
#endif

/// Native CoreGraphics drawing surface for Window 1 (`AnnotationCanvasWindow`).
/// Renders normalized 0...1000 circles, boxes, arrows, labels, and virtual cursors cleanly on Retina displays.
@MainActor
private final class AnnotationDrawingView: NSView {
    private struct TimedPrimitive {
        let primitive: OverlayPrimitive
        let expiresAt: Date?
    }

    private var entries: [TimedPrimitive] = []
    private var displayDescriptor: DisplayDescriptor
    private let mapper = CoordinateMapper()
    private var cleanupTimer: Timer?

    init(frame: NSRect, displayDescriptor: DisplayDescriptor) {
        self.displayDescriptor = displayDescriptor
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var isFlipped: Bool { true }

    func updateDisplay(_ descriptor: DisplayDescriptor) {
        self.displayDescriptor = descriptor
        needsDisplay = true
    }

    func apply(command: OverlayDrawingCommand) {
        if command.clearExisting {
            entries.removeAll()
        }
        let expiry = command.durationSeconds.map { Date().addingTimeInterval($0) }
        for primitive in command.primitives {
            entries.append(TimedPrimitive(primitive: primitive, expiresAt: expiry))
        }
        scheduleCleanupTimer()
        needsDisplay = true
    }

    func clearAll() {
        entries.removeAll()
        cleanupTimer?.invalidate()
        cleanupTimer = nil
        needsDisplay = true
    }

    private func scheduleCleanupTimer() {
        cleanupTimer?.invalidate()
        guard entries.contains(where: { $0.expiresAt != nil }) else { return }
        cleanupTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let now = Date()
                let before = self.entries.count
                self.entries.removeAll { entry in
                    if let exp = entry.expiresAt {
                        return now >= exp
                    }
                    return false
                }
                if self.entries.count != before {
                    self.needsDisplay = true
                }
                if !self.entries.contains(where: { $0.expiresAt != nil }) {
                    self.cleanupTimer?.invalidate()
                    self.cleanupTimer = nil
                }
            }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(bounds)
        guard !entries.isEmpty else { return }

        let now = Date()
        for entry in entries {
            if let exp = entry.expiresAt, now >= exp { continue }
            drawPrimitive(entry.primitive, in: ctx)
        }
    }

    private func localPoint(from normalized: NormalizedPoint) -> CGPoint {
        let global = mapper.normalizedToGlobal(normalized, display: displayDescriptor)
        return CGPoint(
            x: global.x - displayDescriptor.bounds.origin.x,
            y: global.y - displayDescriptor.bounds.origin.y
        )
    }

    private func localRect(from normalized: NormalizedRect) -> CGRect {
        let global = mapper.normalizedRectToGlobal(normalized, display: displayDescriptor)
        return CGRect(
            x: global.origin.x - displayDescriptor.bounds.origin.x,
            y: global.origin.y - displayDescriptor.bounds.origin.y,
            width: global.width,
            height: global.height
        )
    }

    private func drawPrimitive(_ primitive: OverlayPrimitive, in ctx: CGContext) {
        ctx.saveGState()
        defer { ctx.restoreGState() }

        switch primitive {
        case .circle(let center, let radiusNorm, let hex, let label):
            let pt = localPoint(from: center)
            let radius = CGFloat(radiusNorm / CoordinateMapper.normalizedScale) * min(bounds.width, bounds.height)
            let color = nsColor(fromHex: hex)
            let rect = CGRect(x: pt.x - radius, y: pt.y - radius, width: radius * 2, height: radius * 2)

            ctx.setFillColor(color.withAlphaComponent(0.14).cgColor)
            ctx.fillEllipse(in: rect)
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(3.0)
            ctx.strokeEllipse(in: rect)

            if let label, !label.isEmpty {
                drawTag(label, at: CGPoint(x: pt.x, y: max(18, pt.y - radius - 14)), accentColor: color)
            }

        case .box(let normRect, let hex, let label):
            let rect = localRect(from: normRect)
            let color = nsColor(fromHex: hex)
            let path = CGPath(roundedRect: rect, cornerWidth: 8, cornerHeight: 8, transform: nil)

            ctx.setFillColor(color.withAlphaComponent(0.12).cgColor)
            ctx.addPath(path)
            ctx.fillPath()

            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(2.8)
            ctx.addPath(path)
            ctx.strokePath()

            if let label, !label.isEmpty {
                drawTag(label, at: CGPoint(x: rect.midX, y: max(18, rect.minY - 14)), accentColor: color)
            }

        case .arrow(let fromNorm, let toNorm, let hex, let label):
            let start = localPoint(from: fromNorm)
            let end = localPoint(from: toNorm)
            let color = nsColor(fromHex: hex)

            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(3.2)
            ctx.setLineCap(.round)
            ctx.move(to: start)
            ctx.addLine(to: end)
            ctx.strokePath()

            let angle = atan2(end.y - start.y, end.x - start.x)
            let headLength: CGFloat = 15.0
            let spread: CGFloat = .pi / 6.0
            let p1 = CGPoint(x: end.x - headLength * cos(angle - spread), y: end.y - headLength * sin(angle - spread))
            let p2 = CGPoint(x: end.x - headLength * cos(angle + spread), y: end.y - headLength * sin(angle + spread))

            ctx.setFillColor(color.cgColor)
            ctx.move(to: end)
            ctx.addLine(to: p1)
            ctx.addLine(to: p2)
            ctx.closePath()
            ctx.fillPath()

            if let label, !label.isEmpty {
                let mid = CGPoint(x: (start.x + end.x) * 0.5, y: (start.y + end.y) * 0.5 - 16)
                drawTag(label, at: mid, accentColor: color)
            }

        case .label(let atNorm, let text, let hex):
            let pt = localPoint(from: atNorm)
            drawTag(text, at: pt, accentColor: nsColor(fromHex: hex))

        case .virtualCursor(let atNorm, let hex):
            let pt = localPoint(from: atNorm)
            let color = nsColor(fromHex: hex)
            let outer = CGRect(x: pt.x - 14, y: pt.y - 14, width: 28, height: 28)
            let inner = CGRect(x: pt.x - 5, y: pt.y - 5, width: 10, height: 10)
            ctx.setFillColor(color.withAlphaComponent(0.25).cgColor)
            ctx.fillEllipse(in: outer)
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(2.0)
            ctx.strokeEllipse(in: outer)
            ctx.setFillColor(color.cgColor)
            ctx.fillEllipse(in: inner)
        }
    }

    private func drawTag(_ text: String, at center: CGPoint, accentColor: NSColor) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let nsStr = text as NSString
        let size = nsStr.size(withAttributes: attrs)
        let paddingX: CGFloat = 10
        let paddingY: CGFloat = 5
        let pillRect = CGRect(
            x: max(8, min(bounds.width - size.width - paddingX * 2 - 8, center.x - (size.width + paddingX * 2) * 0.5)),
            y: max(8, min(bounds.height - size.height - paddingY * 2 - 8, center.y - (size.height + paddingY * 2) * 0.5)),
            width: size.width + paddingX * 2,
            height: size.height + paddingY * 2
        )

        let bgPath = NSBezierPath(roundedRect: pillRect, xRadius: 8, yRadius: 8)
        NSColor(calibratedWhite: 0.08, alpha: 0.86).setFill()
        bgPath.fill()
        accentColor.withAlphaComponent(0.85).setStroke()
        bgPath.lineWidth = 1.5
        bgPath.stroke()

        nsStr.draw(
            at: CGPoint(x: pillRect.origin.x + paddingX, y: pillRect.origin.y + paddingY),
            withAttributes: attrs
        )
    }

    private func nsColor(fromHex hex: String) -> NSColor {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var rgb: UInt64 = 0
        guard Scanner(string: cleaned).scanHexInt64(&rgb) else {
            return NSColor.systemCyan
        }
        if cleaned.count == 6 {
            let r = CGFloat((rgb >> 16) & 0xFF) / 255.0
            let g = CGFloat((rgb >> 8) & 0xFF) / 255.0
            let b = CGFloat(rgb & 0xFF) / 255.0
            return NSColor(red: r, green: g, blue: b, alpha: 1.0)
        }
        return NSColor.systemCyan
    }
}

/// Window 1 of the Two-Window HUD:
/// Full-screen, `.screenSaver` level, transparent, click-through (`ignoresMouseEvents = true`) annotation overlay.
/// Registered with `ScreenStreamer` exclusion list so the AI never sees its own overlay drawings.
@MainActor
public final class AnnotationCanvasWindow: NSWindow {
    private let drawingView: AnnotationDrawingView
    private let mapper = CoordinateMapper()

    public init(displayDescriptor: DisplayDescriptor? = nil) {
        let mapper = CoordinateMapper()
        let displays = mapper.activeDisplays()
        let desc = displayDescriptor ?? mapper.resolveDisplay(displayID: nil, in: displays)
        let primaryHeight = mapper.primaryDisplayHeight(in: displays)
        let appKitFrame = mapper.globalRectToAppKit(desc.bounds, primaryDisplayHeight: primaryHeight)

        let view = AnnotationDrawingView(
            frame: NSRect(origin: .zero, size: appKitFrame.size),
            displayDescriptor: desc
        )
        self.drawingView = view

        super.init(
            contentRect: appKitFrame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )

        self.level = .screenSaver
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.ignoresMouseEvents = true
        self.isReleasedWhenClosed = false
        self.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle
        ]
        self.contentView = view
    }

    public override var canBecomeKey: Bool { false }
    public override var canBecomeMain: Bool { false }

    public var cgWindowID: CGWindowID {
        CGWindowID(windowNumber)
    }

    public func reposition(for displayID: CGDirectDisplayID? = nil) {
        let displays = mapper.activeDisplays()
        let desc = mapper.resolveDisplay(displayID: displayID, in: displays)
        let primaryHeight = mapper.primaryDisplayHeight(in: displays)
        let appKitFrame = mapper.globalRectToAppKit(desc.bounds, primaryDisplayHeight: primaryHeight)
        setFrame(appKitFrame, display: true)
        drawingView.frame = NSRect(origin: .zero, size: appKitFrame.size)
        drawingView.updateDisplay(desc)
    }

    public func render(_ command: OverlayDrawingCommand) {
        if !isVisible {
            orderFrontRegardless()
        }
        drawingView.apply(command: command)
    }

    public func clearAnnotations() {
        drawingView.clearAll()
    }
}
