import CoreGraphics
import Foundation
import AppKit

/// Normalized coordinate in the AI's 0...1000 display space.
public struct NormalizedPoint: Codable, Sendable, Equatable, Hashable {
    public let x: Double
    public let y: Double
    public let displayID: CGDirectDisplayID?

    public init(x: Double, y: Double, displayID: CGDirectDisplayID? = nil) {
        self.x = x
        self.y = y
        self.displayID = displayID
    }
}

/// Normalized rectangle in the AI's 0...1000 display space.
public struct NormalizedRect: Codable, Sendable, Equatable, Hashable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double
    public let displayID: CGDirectDisplayID?

    public init(
        x: Double,
        y: Double,
        width: Double,
        height: Double,
        displayID: CGDirectDisplayID? = nil
    ) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.displayID = displayID
    }

    public var center: NormalizedPoint {
        NormalizedPoint(x: x + width * 0.5, y: y + height * 0.5, displayID: displayID)
    }
}

/// Hardware display geometry derived strictly from CGDisplayBounds (top-left global origin).
public struct DisplayDescriptor: Sendable, Equatable, Hashable {
    public let displayID: CGDirectDisplayID
    /// Global CoreGraphics bounds (top-left origin of primary display is (0, 0), Y increases downward).
    public let bounds: CGRect
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let scaleFactor: CGFloat
    public let isPrimary: Bool
    /// Top inset occupied by camera housing (notch) or menu bar safe area, if any.
    public let safeTopInset: CGFloat
    public let hasNotch: Bool

    public init(
        displayID: CGDirectDisplayID,
        bounds: CGRect,
        pixelWidth: Int,
        pixelHeight: Int,
        scaleFactor: CGFloat,
        isPrimary: Bool,
        safeTopInset: CGFloat = 0,
        hasNotch: Bool = false
    ) {
        self.displayID = displayID
        self.bounds = bounds
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.scaleFactor = scaleFactor
        self.isPrimary = isPrimary
        self.safeTopInset = safeTopInset
        self.hasNotch = hasNotch
    }
}

/// Pure, multi-monitor, HiDPI, and notch-aware coordinate transformer.
/// Never mixes NSScreen.frame (bottom-left) with CGEvent / CGDisplayBounds (top-left).
public struct CoordinateMapper: Sendable {
    public static let normalizedScale: Double = 1000.0

    public init() {}

    /// Enumerates all currently active macOS displays using CoreGraphics APIs exclusively for bounds.
    public func activeDisplays() -> [DisplayDescriptor] {
        var displayCount: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &displayCount) == .success, displayCount > 0 else {
            let mainID = CGMainDisplayID()
            return [Self.descriptor(for: mainID)]
        }

        var displayIDs = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        guard CGGetActiveDisplayList(displayCount, &displayIDs, &displayCount) == .success else {
            let mainID = CGMainDisplayID()
            return [Self.descriptor(for: mainID)]
        }

        return displayIDs.prefix(Int(displayCount)).map { Self.descriptor(for: $0) }
    }

    /// Resolves a DisplayDescriptor for a specific CGDirectDisplayID (defaults to CGMainDisplayID).
    public static func descriptor(for displayID: CGDirectDisplayID) -> DisplayDescriptor {
        let bounds = CGDisplayBounds(displayID)
        let mode = CGDisplayCopyDisplayMode(displayID)
        let pixelWidth = mode?.pixelWidth ?? Int(bounds.width)
        let pixelHeight = mode?.pixelHeight ?? Int(bounds.height)
        let scale: CGFloat = bounds.width > 0 ? CGFloat(pixelWidth) / bounds.width : 1.0
        let isPrimary = (displayID == CGMainDisplayID())

        // Notch / safe area detection queried strictly as inset metadata (never used as coordinate origin).
        let notchInfo = detectNotchInset(for: displayID)

        return DisplayDescriptor(
            displayID: displayID,
            bounds: bounds,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            scaleFactor: scale,
            isPrimary: isPrimary,
            safeTopInset: notchInfo.topInset,
            hasNotch: notchInfo.hasNotch
        )
    }

    private static func detectNotchInset(for displayID: CGDirectDisplayID) -> (topInset: CGFloat, hasNotch: Bool) {
        // NSScreen.screens / safeAreaInsets must only be accessed on the main thread.
        guard Thread.isMainThread else { return (0, false) }
        let screenNumberKey = NSDeviceDescriptionKey("NSScreenNumber")
        for screen in NSScreen.screens {
            if let num = screen.deviceDescription[screenNumberKey] as? NSNumber,
               CGDirectDisplayID(num.uint32Value) == displayID {
                let topInset = screen.safeAreaInsets.top
                return (topInset, topInset > 0)
            }
        }
        return (0, false)
    }

    /// Resolves the target display from an optional displayID inside a list of displays.
    public func resolveDisplay(
        displayID: CGDirectDisplayID?,
        in displays: [DisplayDescriptor]
    ) -> DisplayDescriptor {
        if let id = displayID, let found = displays.first(where: { $0.displayID == id }) {
            return found
        }
        if let primary = displays.first(where: { $0.isPrimary }) {
            return primary
        }
        if let first = displays.first {
            return first
        }
        return Self.descriptor(for: CGMainDisplayID())
    }

    /// Converts an AI normalized point (0...1000) on a specific display into global CoreGraphics
    /// logical coordinates (top-left origin, negative coordinates supported for left/upper displays).
    public func normalizedToGlobal(
        _ point: NormalizedPoint,
        display: DisplayDescriptor
    ) -> CGPoint {
        let clampedX = Self.clampNormalized(point.x)
        let clampedY = Self.clampNormalized(point.y)

        let globalX = display.bounds.origin.x + (clampedX / Self.normalizedScale) * display.bounds.width
        let globalY = display.bounds.origin.y + (clampedY / Self.normalizedScale) * display.bounds.height
        return CGPoint(x: globalX, y: globalY)
    }

    /// Convenience overload resolving display from the active displays list.
    public func normalizedToGlobal(
        _ point: NormalizedPoint,
        in displays: [DisplayDescriptor]? = nil
    ) -> CGPoint {
        let list = displays ?? activeDisplays()
        let display = resolveDisplay(displayID: point.displayID, in: list)
        return normalizedToGlobal(point, display: display)
    }

    /// Converts a normalized rectangle (0...1000) into global CoreGraphics logical coordinates.
    public func normalizedRectToGlobal(
        _ rect: NormalizedRect,
        display: DisplayDescriptor
    ) -> CGRect {
        let clampedX = Self.clampNormalized(rect.x)
        let clampedY = Self.clampNormalized(rect.y)
        let clampedW = max(0, min(Self.normalizedScale - clampedX, rect.width))
        let clampedH = max(0, min(Self.normalizedScale - clampedY, rect.height))

        let originX = display.bounds.origin.x + (clampedX / Self.normalizedScale) * display.bounds.width
        let originY = display.bounds.origin.y + (clampedY / Self.normalizedScale) * display.bounds.height
        let width = (clampedW / Self.normalizedScale) * display.bounds.width
        let height = (clampedH / Self.normalizedScale) * display.bounds.height
        return CGRect(x: originX, y: originY, width: width, height: height)
    }

    /// Converts a global CoreGraphics logical point back into normalized 0...1000 coordinates for its display.
    public func globalToNormalized(
        _ globalPoint: CGPoint,
        display: DisplayDescriptor
    ) -> NormalizedPoint {
        guard display.bounds.width > 0, display.bounds.height > 0 else {
            return NormalizedPoint(x: 0, y: 0, displayID: display.displayID)
        }
        let nx = ((globalPoint.x - display.bounds.origin.x) / display.bounds.width) * Self.normalizedScale
        let ny = ((globalPoint.y - display.bounds.origin.y) / display.bounds.height) * Self.normalizedScale
        return NormalizedPoint(
            x: Self.clampNormalized(nx),
            y: Self.clampNormalized(ny),
            displayID: display.displayID
        )
    }

    /// Converts a global CoreGraphics logical rectangle into normalized 0...1000 coordinates for its display.
    public func globalRectToNormalized(
        _ globalRect: CGRect,
        display: DisplayDescriptor
    ) -> NormalizedRect {
        guard display.bounds.width > 0, display.bounds.height > 0 else {
            return NormalizedRect(x: 0, y: 0, width: 0, height: 0, displayID: display.displayID)
        }
        let clipped = globalRect.intersection(display.bounds)
        if clipped.isNull || clipped.isEmpty {
            return NormalizedRect(x: 0, y: 0, width: 0, height: 0, displayID: display.displayID)
        }
        let nx = ((clipped.origin.x - display.bounds.origin.x) / display.bounds.width) * Self.normalizedScale
        let ny = ((clipped.origin.y - display.bounds.origin.y) / display.bounds.height) * Self.normalizedScale
        let nw = (clipped.width / display.bounds.width) * Self.normalizedScale
        let nh = (clipped.height / display.bounds.height) * Self.normalizedScale

        return NormalizedRect(
            x: Self.clampNormalized(nx),
            y: Self.clampNormalized(ny),
            width: max(0, min(Self.normalizedScale - nx, nw)),
            height: max(0, min(Self.normalizedScale - ny, nh)),
            displayID: display.displayID
        )
    }

    /// Finds the display containing a global CoreGraphics point (handles negative origins cleanly).
    public func displayContaining(
        globalPoint: CGPoint,
        in displays: [DisplayDescriptor]? = nil
    ) -> DisplayDescriptor {
        let list = displays ?? activeDisplays()
        if let exact = list.first(where: { $0.bounds.contains(globalPoint) }) {
            return exact
        }
        // Fallback: closest display center.
        if let nearest = list.min(by: { lhs, rhs in
            let lc = CGPoint(x: lhs.bounds.midX, y: lhs.bounds.midY)
            let rc = CGPoint(x: rhs.bounds.midX, y: rhs.bounds.midY)
            let ld = hypot(lc.x - globalPoint.x, lc.y - globalPoint.y)
            let rd = hypot(rc.x - globalPoint.x, rc.y - globalPoint.y)
            return ld < rd
        }) {
            return nearest
        }
        return resolveDisplay(displayID: nil, in: list)
    }

    /// Computes exact 1:1 Retina pixel crop rectangle inside a captured display CGImage (top-left pixel origin).
    public func normalizedRectToPixelCrop(
        _ rect: NormalizedRect,
        imageWidth: Int,
        imageHeight: Int
    ) -> CGRect {
        guard imageWidth > 0, imageHeight > 0 else { return .zero }

        let clampedX = Self.clampNormalized(rect.x)
        let clampedY = Self.clampNormalized(rect.y)
        let clampedW = max(1.0, min(Self.normalizedScale - clampedX, rect.width))
        let clampedH = max(1.0, min(Self.normalizedScale - clampedY, rect.height))

        let px = floor((clampedX / Self.normalizedScale) * Double(imageWidth))
        let py = floor((clampedY / Self.normalizedScale) * Double(imageHeight))
        let pw = ceil((clampedW / Self.normalizedScale) * Double(imageWidth))
        let ph = ceil((clampedH / Self.normalizedScale) * Double(imageHeight))

        let bounds = CGRect(x: 0, y: 0, width: Double(imageWidth), height: Double(imageHeight))
        return CGRect(x: px, y: py, width: pw, height: ph).intersection(bounds)
    }

    /// Converts a global CoreGraphics point (top-left origin) into AppKit/Cocoa screen coordinates
    /// (bottom-left origin of primary display). Works accurately across negative-origin monitors.
    public func globalPointToAppKit(
        _ globalPoint: CGPoint,
        primaryDisplayHeight: CGFloat
    ) -> CGPoint {
        CGPoint(x: globalPoint.x, y: primaryDisplayHeight - globalPoint.y)
    }

    /// Converts a global CoreGraphics rectangle (top-left origin) into AppKit/Cocoa screen coordinates
    /// (bottom-left origin of primary display), suitable for NSWindow.setFrame.
    public func globalRectToAppKit(
        _ globalRect: CGRect,
        primaryDisplayHeight: CGFloat
    ) -> CGRect {
        CGRect(
            x: globalRect.origin.x,
            y: primaryDisplayHeight - (globalRect.origin.y + globalRect.height),
            width: globalRect.width,
            height: globalRect.height
        )
    }

    /// Converts an AppKit/Cocoa screen point (bottom-left origin) back to global CoreGraphics coordinates.
    public func appKitPointToGlobal(
        _ appKitPoint: CGPoint,
        primaryDisplayHeight: CGFloat
    ) -> CGPoint {
        CGPoint(x: appKitPoint.x, y: primaryDisplayHeight - appKitPoint.y)
    }

    /// Returns the primary display height in logical points via CGDisplayBounds.
    public func primaryDisplayHeight(in displays: [DisplayDescriptor]? = nil) -> CGFloat {
        let list = displays ?? activeDisplays()
        if let primary = list.first(where: { $0.isPrimary }) {
            return primary.bounds.height
        }
        return CGDisplayBounds(CGMainDisplayID()).height
    }

    private static func clampNormalized(_ value: Double) -> Double {
        max(0.0, min(normalizedScale, value))
    }
}
