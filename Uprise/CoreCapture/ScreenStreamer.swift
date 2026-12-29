import Accelerate
import CoreGraphics
import CoreMedia
import CoreText
import CoreVideo
import Foundation
import ImageIO
import os
import ScreenCaptureKit
import UniformTypeIdentifiers
#if canImport(CoreControl)
import CoreControl
#endif

/// Configuration for change-gated macOS screen streaming.
public struct ScreenStreamConfig: Sendable, Equatable {
    /// Maximum frames per second captured by SCStream (default: 1.0 FPS).
    public var maxFPS: Double
    /// Target long edge in pixels for streamed model frames (1280...1440).
    public var maxLongEdgePixels: Int
    /// JPEG compression quality (default: 0.72).
    public var jpegQuality: CGFloat
    /// Minimum changed pixel ratio required to emit a new frame (default: 0.005 = 0.5%).
    public var minimumDiffFraction: Double
    /// Target display ID (`nil` selects primary display).
    public var displayID: CGDirectDisplayID?

    public init(
        maxFPS: Double = 1.0,
        maxLongEdgePixels: Int = 1440,
        jpegQuality: CGFloat = 0.72,
        minimumDiffFraction: Double = 0.005,
        displayID: CGDirectDisplayID? = nil
    ) {
        self.maxFPS = max(0.2, min(2.0, maxFPS))
        self.maxLongEdgePixels = max(1280, min(1440, maxLongEdgePixels))
        self.jpegQuality = max(0.3, min(0.95, jpegQuality))
        self.minimumDiffFraction = max(0.0, min(1.0, minimumDiffFraction))
        self.displayID = displayID
    }
}

/// An encoded display frame emitted by ScreenStreamer.
public struct CapturedFrame: Sendable {
    public let jpegData: Data
    public let width: Int
    public let height: Int
    public let displayID: CGDirectDisplayID
    public let timestamp: Date
    public let diffFraction: Double
    public let isForced: Bool
    /// Compact 160x90 planar grayscale fingerprint used for stuck detection and Resume Diff.
    public let lumaFingerprint: [UInt8]

    public init(
        jpegData: Data,
        width: Int,
        height: Int,
        displayID: CGDirectDisplayID,
        timestamp: Date = Date(),
        diffFraction: Double,
        isForced: Bool,
        lumaFingerprint: [UInt8]
    ) {
        self.jpegData = jpegData
        self.width = width
        self.height = height
        self.displayID = displayID
        self.timestamp = timestamp
        self.diffFraction = diffFraction
        self.isForced = isForced
        self.lumaFingerprint = lumaFingerprint
    }
}

/// Hardware-accelerated (`Accelerate` / `vImage` + `vDSP`) resizer, JPEG encoder, and pixel diff analyzer.
public enum FrameDiffAnalyzer {
    public static let fingerprintWidth = 160
    public static let fingerprintHeight = 90
    public static let perPixelNoiseFloor: Float = 8.0

    /// Scales a BGRA8888 CVPixelBuffer to `targetWidth x targetHeight` using `vImageScale_ARGB8888`
    /// and returns a CGImage ready for JPEG encoding, plus its 160x90 planar luma fingerprint.
    public static func processPixelBuffer(
        _ pixelBuffer: CVPixelBuffer,
        maxLongEdge: Int
    ) -> (scaledImage: CGImage, fullImage: CGImage, fingerprint: [UInt8])? {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let srcWidth = CVPixelBufferGetWidth(pixelBuffer)
        let srcHeight = CVPixelBufferGetHeight(pixelBuffer)
        let srcRowBytes = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard srcWidth > 0, srcHeight > 0 else { return nil }

        var srcBuffer = vImage_Buffer(
            data: baseAddress,
            height: vImagePixelCount(srcHeight),
            width: vImagePixelCount(srcWidth),
            rowBytes: srcRowBytes
        )

        // Build full-resolution CGImage copy (safe after pixelBuffer unlock) for 1:1 Retina RegionZoomer.
        guard let fullImage = makeCGImageFromBGRA(buffer: srcBuffer) else { return nil }

        // Compute target dimensions clamped to maxLongEdge.
        let (dstWidth, dstHeight) = scaledDimensions(
            srcWidth: srcWidth,
            srcHeight: srcHeight,
            maxLongEdge: maxLongEdge
        )

        let scaledImage: CGImage
        if dstWidth == srcWidth && dstHeight == srcHeight {
            scaledImage = fullImage
        } else if let resized = scaleBGRABuffer(&srcBuffer, targetWidth: dstWidth, targetHeight: dstHeight) {
            scaledImage = resized
        } else {
            scaledImage = fullImage
        }

        let fingerprint = computeLumaFingerprint(fromBGRA: &srcBuffer)
        return (scaledImage, fullImage, fingerprint)
    }

    /// Computes a 160x90 planar luma fingerprint from any CGImage using `vImage`.
    public static func computeLumaFingerprint(from cgImage: CGImage) -> [UInt8] {
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else { return [] }

        let bytesPerRow = width * 4
        var rawBytes = [UInt8](repeating: 0, count: bytesPerRow * height)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

        guard let ctx = CGContext(
            data: &rawBytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return []
        }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        return rawBytes.withUnsafeMutableBytes { ptr in
            var buf = vImage_Buffer(
                data: ptr.baseAddress,
                height: vImagePixelCount(height),
                width: vImagePixelCount(width),
                rowBytes: bytesPerRow
            )
            return computeLumaFingerprint(fromBGRA: &buf)
        }
    }

    /// Computes a 160x90 grayscale fingerprint from an existing BGRA8888 vImage_Buffer using `vImage`.
    public static func computeLumaFingerprint(fromBGRA source: inout vImage_Buffer) -> [UInt8] {
        let thumbW = fingerprintWidth
        let thumbH = fingerprintHeight
        let thumbRowBytes = thumbW * 4
        var thumbBGRA = [UInt8](repeating: 0, count: thumbRowBytes * thumbH)

        let scaleErr: vImage_Error = thumbBGRA.withUnsafeMutableBytes { ptr in
            var dst = vImage_Buffer(
                data: ptr.baseAddress,
                height: vImagePixelCount(thumbH),
                width: vImagePixelCount(thumbW),
                rowBytes: thumbRowBytes
            )
            return vImageScale_ARGB8888(&source, &dst, nil, vImage_Flags(kvImageNoFlags))
        }
        guard scaleErr == kvImageNoError else { return [] }

        var planar = [UInt8](repeating: 0, count: thumbW * thumbH)
        // BGRA byte order in memory: [B, G, R, A]. BT.601 luma weights scaled by 256: B=29, G=150, R=77, A=0.
        let coefficients: [Int16] = [29, 150, 77, 0]
        let matrixErr: vImage_Error = thumbBGRA.withUnsafeMutableBytes { srcPtr in
            planar.withUnsafeMutableBytes { dstPtr in
                var srcBuf = vImage_Buffer(
                    data: srcPtr.baseAddress,
                    height: vImagePixelCount(thumbH),
                    width: vImagePixelCount(thumbW),
                    rowBytes: thumbRowBytes
                )
                var dstBuf = vImage_Buffer(
                    data: dstPtr.baseAddress,
                    height: vImagePixelCount(thumbH),
                    width: vImagePixelCount(thumbW),
                    rowBytes: thumbW
                )
                return vImageMatrixMultiply_ARGB8888ToPlanar8(
                    &srcBuf,
                    &dstBuf,
                    coefficients,
                    256,
                    nil,
                    0,
                    vImage_Flags(kvImageNoFlags)
                )
            }
        }
        guard matrixErr == kvImageNoError else { return [] }
        return planar
    }

    /// Calculates the fraction (0.0...1.0) of pixels differing beyond the noise floor between two fingerprints
    /// using `Accelerate` (`vDSP`).
    public static func diffFraction(between lhs: [UInt8], and rhs: [UInt8]) -> Double {
        guard !lhs.isEmpty, lhs.count == rhs.count else { return 1.0 }
        let count = lhs.count

        var lhsF = [Float](repeating: 0, count: count)
        var rhsF = [Float](repeating: 0, count: count)
        var diff = [Float](repeating: 0, count: count)

        vDSP_vfltu8(lhs, 1, &lhsF, 1, vDSP_Length(count))
        vDSP_vfltu8(rhs, 1, &rhsF, 1, vDSP_Length(count))
        vDSP_vsub(rhsF, 1, lhsF, 1, &diff, 1, vDSP_Length(count))
        vDSP_vabs(diff, 1, &diff, 1, vDSP_Length(count))

        var changedPixels = 0
        for value in diff where value > perPixelNoiseFloor {
            changedPixels += 1
        }
        return Double(changedPixels) / Double(count)
    }

    /// Resizes a CGImage to fit within `maxLongEdge` while preserving aspect ratio.
    public static func resizeImage(_ cgImage: CGImage, maxLongEdge: Int) -> CGImage {
        let srcW = cgImage.width
        let srcH = cgImage.height
        let (dstW, dstH) = scaledDimensions(srcWidth: srcW, srcHeight: srcH, maxLongEdge: maxLongEdge)
        if dstW == srcW && dstH == srcH { return cgImage }

        let srcRowBytes = srcW * 4
        var srcBytes = [UInt8](repeating: 0, count: srcRowBytes * srcH)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

        guard let ctx = CGContext(
            data: &srcBytes,
            width: srcW,
            height: srcH,
            bitsPerComponent: 8,
            bytesPerRow: srcRowBytes,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return cgImage
        }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: srcW, height: srcH))

        return srcBytes.withUnsafeMutableBytes { ptr in
            var srcBuf = vImage_Buffer(
                data: ptr.baseAddress,
                height: vImagePixelCount(srcH),
                width: vImagePixelCount(srcW),
                rowBytes: srcRowBytes
            )
            return scaleBGRABuffer(&srcBuf, targetWidth: dstW, targetHeight: dstH) ?? cgImage
        }
    }

    /// Draws an ultra-clean, non-obstructive 0...1000 normalized coordinate ruler & hairline guide grid
    /// onto a copy of `cgImage` so vision models click exact coordinates on the first try.
    /// Raw full-resolution images and luma fingerprints remain completely untouched.
    public static func annotateWithCoordinateRuler(_ cgImage: CGImage) -> CGImage {
        let width = cgImage.width
        let height = cgImage.height
        guard width >= 320, height >= 200 else { return cgImage }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return cgImage
        }

        // Draw base image (CGContext origin is bottom-left; normalized y=0 is top-left).
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        // Flip context to top-left origin so (x, y) matches normalized 0...1000 directly!
        ctx.saveGState()
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1, y: -1)

        // 1. Subtle 100-unit hairline guide lines (barely visible, never obscures text/icons).
        ctx.setStrokeColor(CGColor(red: 0.0, green: 0.85, blue: 1.0, alpha: 0.18))
        ctx.setLineWidth(1.0)
        for step in stride(from: 100, through: 900, by: 100) {
            let x = (CGFloat(step) / 1000.0) * CGFloat(width)
            let y = (CGFloat(step) / 1000.0) * CGFloat(height)
            ctx.move(to: CGPoint(x: x, y: 0))
            ctx.addLine(to: CGPoint(x: x, y: CGFloat(height)))
            ctx.move(to: CGPoint(x: 0, y: y))
            ctx.addLine(to: CGPoint(x: CGFloat(width), y: y))
        }
        ctx.strokePath()

        // 2. Tiny 50-unit edge tick marks along top and left borders.
        ctx.setStrokeColor(CGColor(red: 0.0, green: 0.90, blue: 1.0, alpha: 0.55))
        ctx.setLineWidth(1.0)
        for step in stride(from: 50, through: 950, by: 50) {
            let x = (CGFloat(step) / 1000.0) * CGFloat(width)
            let y = (CGFloat(step) / 1000.0) * CGFloat(height)
            let tickLen: CGFloat = (step % 100 == 0) ? 8.0 : 4.0
            ctx.move(to: CGPoint(x: x, y: 0))
            ctx.addLine(to: CGPoint(x: x, y: tickLen))
            ctx.move(to: CGPoint(x: 0, y: y))
            ctx.addLine(to: CGPoint(x: tickLen, y: y))
        }
        ctx.strokePath()

        // 3. Crisp compact 100..900 numeric pill badges along all 4 edges using pure thread-safe CoreText
        // (100% safe on background capture queues and headless `--mcp-stdio` without NSApplication).
        let fontSize = max(10.0, CGFloat(width) * 0.0085)
        let ctFont = CTFontCreateWithName("Menlo-Bold" as CFString, fontSize, nil)
        let textColor = CGColor(red: 0.45, green: 0.96, blue: 1.0, alpha: 0.96)
        let pillBg = CGColor(red: 0.05, green: 0.07, blue: 0.10, alpha: 0.74)
        let attrs: [CFString: Any] = [
            kCTFontAttributeName: ctFont,
            kCTForegroundColorAttributeName: textColor
        ]

        // Restore unflipped CGContext (bottom-left origin) for crisp upright CoreText glyph rendering.
        ctx.restoreGState()

        func drawBadge(_ text: String, topLeftCenter pt: CGPoint) {
            guard let attrStr = CFAttributedStringCreate(kCFAllocatorDefault, text as CFString, attrs as CFDictionary) else {
                return
            }
            let line = CTLineCreateWithAttributedString(attrStr)
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            var leading: CGFloat = 0
            let textW = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
            let textH = ascent + descent

            let padX: CGFloat = 3.0
            let padY: CGFloat = 1.5
            let boxW = textW + padX * 2
            let boxH = textH + padY * 2

            // Convert top-left Y into CGContext bottom-left Y.
            let cgCenterY = CGFloat(height) - pt.y
            let boxX = max(1, min(CGFloat(width) - boxW - 1, pt.x - boxW * 0.5))
            let boxY = max(1, min(CGFloat(height) - boxH - 1, cgCenterY - boxH * 0.5))
            let box = CGRect(x: boxX, y: boxY, width: boxW, height: boxH)

            ctx.setFillColor(pillBg)
            ctx.fill(box)
            ctx.textMatrix = .identity
            ctx.textPosition = CGPoint(x: box.minX + padX, y: box.minY + padY + descent)
            CTLineDraw(line, ctx)
        }

        for step in stride(from: 100, through: 900, by: 100) {
            let label = "\(step)"
            let x = (CGFloat(step) / 1000.0) * CGFloat(width)
            let y = (CGFloat(step) / 1000.0) * CGFloat(height)
            // Top & bottom X ruler labels
            drawBadge(label, topLeftCenter: CGPoint(x: x, y: 10))
            drawBadge(label, topLeftCenter: CGPoint(x: x, y: CGFloat(height) - 10))
            // Left & right Y ruler labels
            drawBadge(label, topLeftCenter: CGPoint(x: 15, y: y))
            drawBadge(label, topLeftCenter: CGPoint(x: CGFloat(width) - 15, y: y))
        }

        return ctx.makeImage() ?? cgImage
    }

    /// Encodes a CGImage to JPEG Data using ImageIO.
    public static func encodeJPEG(_ cgImage: CGImage, quality: CGFloat) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            data as CFMutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality
        ]
        CGImageDestinationAddImage(dest, cgImage, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    private static func scaledDimensions(srcWidth: Int, srcHeight: Int, maxLongEdge: Int) -> (Int, Int) {
        let longEdge = max(srcWidth, srcHeight)
        guard longEdge > maxLongEdge, maxLongEdge > 0 else {
            return (srcWidth, srcHeight)
        }
        let scale = Double(maxLongEdge) / Double(longEdge)
        return (
            max(1, Int((Double(srcWidth) * scale).rounded())),
            max(1, Int((Double(srcHeight) * scale).rounded()))
        )
    }

    private static func scaleBGRABuffer(
        _ src: inout vImage_Buffer,
        targetWidth: Int,
        targetHeight: Int
    ) -> CGImage? {
        let dstRowBytes = targetWidth * 4
        var dstBytes = [UInt8](repeating: 0, count: dstRowBytes * targetHeight)
        let err: vImage_Error = dstBytes.withUnsafeMutableBytes { ptr in
            var dst = vImage_Buffer(
                data: ptr.baseAddress,
                height: vImagePixelCount(targetHeight),
                width: vImagePixelCount(targetWidth),
                rowBytes: dstRowBytes
            )
            return vImageScale_ARGB8888(&src, &dst, nil, vImage_Flags(kvImageHighQualityResampling))
        }
        guard err == kvImageNoError else { return nil }

        let data = Data(dstBytes)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let bitmapInfo = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
        return CGImage(
            width: targetWidth,
            height: targetHeight,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: dstRowBytes,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    private static func makeCGImageFromBGRA(buffer: vImage_Buffer) -> CGImage? {
        guard let base = buffer.data else { return nil }
        let byteCount = Int(buffer.height) * buffer.rowBytes
        let data = Data(bytes: base, count: byteCount)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let bitmapInfo = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
        return CGImage(
            width: Int(buffer.width),
            height: Int(buffer.height),
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: buffer.rowBytes,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }
}

/// Errors emitted by ScreenStreamer.
public enum ScreenStreamError: Error, LocalizedError, Sendable {
    case displayNotFound(CGDirectDisplayID?)
    case screenshotEncodingFailed
    case screenCapturePermissionRequired

    public var errorDescription: String? {
        switch self {
        case .displayNotFound(let id):
            return "Hedef ekran bulunamadı (displayID: \(id.map(String.init) ?? "birincil"))."
        case .screenshotEncodingFailed:
            return "Ekran görüntüsü JPEG olarak kodlanamadı."
        case .screenCapturePermissionRequired:
            return "macOS Ekran Kaydı izni verilmedi."
        }
    }
}

/// ScreenCaptureKit live screen streamer featuring:
/// - Automatic self-blindness (excludes all Uprise windows AND DynaMac windows via SCContentFilter).
/// - 1 FPS cap, 1280–1440px long-edge downscaling, JPEG 0.72 encoding.
/// - `Accelerate` (`vImage` + `vDSP`) frame diff filter suppressing frames with <0.5% change.
/// - Forced pre/post-action and full-Retina snapshot capture for RegionZoomer and Checkpoints.
public final class ScreenStreamer: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private struct State: @unchecked Sendable {
        var config: ScreenStreamConfig
        var excludedWindowIDs: Set<CGWindowID> = []
        var activeDisplayID: CGDirectDisplayID = CGMainDisplayID()
        var lastSentFingerprint: [UInt8] = []
        var latestFrame: CapturedFrame?
        var latestFullResImage: CGImage?
        var forceNextFrame: Bool = true
        var isStreaming: Bool = false
        var onFrame: (@Sendable (CapturedFrame) -> Void)?
        var onError: (@Sendable (Error) -> Void)?
    }

    private let stateLock: OSAllocatedUnfairLock<State>
    private let sampleQueue = DispatchQueue(label: "com.uprise.screencapture.sample", qos: .userInitiated)
    private let streamActorQueue = DispatchQueue(label: "com.uprise.screencapture.control", qos: .userInitiated)
    private var activeStream: SCStream?

    /// Real-time Apple Silicon Vision indexer continuously mapping visible screen elements to 0...1000 coordinates.
    public let liveVisionIndexer = LiveScreenVisionIndexer()

    public init(config: ScreenStreamConfig = ScreenStreamConfig()) {
        self.stateLock = OSAllocatedUnfairLock(initialState: State(config: config))
        super.init()
    }

    /// Registers Uprise HUD/overlay window IDs so SCContentFilter strictly excludes them from capture.
    public func setExcludedWindowIDs(_ windowIDs: Set<CGWindowID>) {
        let shouldRefresh = stateLock.withLock { state -> Bool in
            state.excludedWindowIDs = windowIDs
            return state.isStreaming
        }
        if shouldRefresh {
            Task { [weak self] in
                try? await self?.refreshContentFilter()
            }
        }
    }

    public func setFrameHandler(_ handler: (@Sendable (CapturedFrame) -> Void)?) {
        stateLock.withLock { $0.onFrame = handler }
    }

    public func setErrorHandler(_ handler: (@Sendable (Error) -> Void)?) {
        stateLock.withLock { $0.onError = handler }
    }

    public func updateConfig(_ config: ScreenStreamConfig) {
        stateLock.withLock { $0.config = config }
    }

    /// Marks the next stream tick to bypass the 0.5% diff threshold.
    public func requestImmediateFrame() {
        stateLock.withLock { $0.forceNextFrame = true }
    }

    public var isStreaming: Bool {
        stateLock.withLock { $0.isStreaming }
    }

    public var latestCapturedFrame: CapturedFrame? {
        stateLock.withLock { $0.latestFrame }
    }

    public var latestFullResolutionImage: CGImage? {
        stateLock.withLock { $0.latestFullResImage }
    }

    /// Starts the ScreenCaptureKit SCStream at 1 FPS with Uprise + DynaMac window exclusion.
    public func startStreaming(displayID: CGDirectDisplayID? = nil) async throws {
        let cfg = stateLock.withLock { state -> ScreenStreamConfig in
            if let displayID {
                state.config.displayID = displayID
            }
            return state.config
        }

        let (display, filter) = try await buildContentFilter(targetDisplayID: cfg.displayID)
        let desc = CoordinateMapper.descriptor(for: display.displayID)

        // Scale directly in WindowServer hardware to maxLongEdgePixels (even integers) for 4x lower CPU/memory load.
        let rawW = max(Int(display.width), desc.pixelWidth)
        let rawH = max(Int(display.height), desc.pixelHeight)
        let maxStreamLongEdge = cfg.maxLongEdgePixels
        let scale = max(rawW, rawH) > maxStreamLongEdge
            ? Double(maxStreamLongEdge) / Double(max(rawW, rawH))
            : 1.0
        let safeW = max(2, (Int((Double(rawW) * scale).rounded()) / 2) * 2)
        let safeH = max(2, (Int((Double(rawH) * scale).rounded()) / 2) * 2)

        let streamConfig = SCStreamConfiguration()
        streamConfig.width = safeW
        streamConfig.height = safeH
        // Exact fractional frame interval (e.g., 1.0 FPS = 1/1s, 0.5 FPS = 2/1s).
        streamConfig.minimumFrameInterval = CMTime(seconds: 1.0 / cfg.maxFPS, preferredTimescale: 600)
        streamConfig.pixelFormat = kCVPixelFormatType_32BGRA
        streamConfig.showsCursor = true
        streamConfig.queueDepth = 2

        let resolvedDisplayID = display.displayID
        let stream = SCStream(filter: filter, configuration: streamConfig, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        try await stream.startCapture()

        stateLock.withLock { state in
            state.activeDisplayID = resolvedDisplayID
            state.isStreaming = true
            state.forceNextFrame = true
        }
        streamActorQueue.sync {
            self.activeStream = stream
        }
    }

    /// Stops live screen streaming cleanly.
    public func stopStreaming() async {
        let stream: SCStream? = streamActorQueue.sync {
            let s = self.activeStream
            self.activeStream = nil
            return s
        }
        stateLock.withLock { state in
            state.isStreaming = false
        }
        if let stream {
            try? await stream.stopCapture()
        }
    }

    /// Updates SCContentFilter live (e.g., when HUD windows appear/recreate or DynaMac launches).
    public func refreshContentFilter() async throws {
        let stream: SCStream? = streamActorQueue.sync { self.activeStream }
        guard let stream else { return }
        let targetDisplay = stateLock.withLock { $0.config.displayID ?? $0.activeDisplayID }
        let (_, filter) = try await buildContentFilter(targetDisplayID: targetDisplay)
        try await stream.updateContentFilter(filter)
    }

    /// Captures a guaranteed forced frame (before/after any tool execution or for Checkpoint / Resume Diff).
    /// Captures directly at hardware-scaled `maxLongEdgePixels` (~90 ms) while excluding Uprise & DynaMac windows.
    public func captureForcedFrame(displayID: CGDirectDisplayID? = nil) async throws -> CapturedFrame {
        let cfg = stateLock.withLock { $0.config }
        let targetID = displayID ?? cfg.displayID
        let (overviewImage, resolvedDisplayID) = try await captureOverviewImage(
            displayID: targetID,
            maxLongEdge: cfg.maxLongEdgePixels
        )

        let fingerprint = FrameDiffAnalyzer.computeLumaFingerprint(from: overviewImage)
        // Continuously update Apple Neural Engine live coordinate map on the RAW un-annotated frame.
        liveVisionIndexer.ingestLiveFrame(overviewImage, displayID: resolvedDisplayID)
        let annotated = FrameDiffAnalyzer.annotateWithCoordinateRuler(overviewImage)
        guard let jpegData = FrameDiffAnalyzer.encodeJPEG(annotated, quality: cfg.jpegQuality) else {
            throw ScreenStreamError.screenshotEncodingFailed
        }

        let diff = stateLock.withLock { state -> Double in
            let d = state.lastSentFingerprint.isEmpty
                ? 1.0
                : FrameDiffAnalyzer.diffFraction(between: state.lastSentFingerprint, and: fingerprint)
            state.lastSentFingerprint = fingerprint
            state.activeDisplayID = resolvedDisplayID
            state.forceNextFrame = false
            return d
        }

        let frame = CapturedFrame(
            jpegData: jpegData,
            width: overviewImage.width,
            height: overviewImage.height,
            displayID: resolvedDisplayID,
            timestamp: Date(),
            diffFraction: diff,
            isForced: true,
            lumaFingerprint: fingerprint
        )

        let handler = stateLock.withLock { state -> (@Sendable (CapturedFrame) -> Void)? in
            state.latestFrame = frame
            return state.onFrame
        }
        handler?(frame)
        return frame
    }

    private func captureOverviewImage(
        displayID: CGDirectDisplayID?,
        maxLongEdge: Int
    ) async throws -> (image: CGImage, displayID: CGDirectDisplayID) {
        let (display, filter) = try await buildContentFilter(targetDisplayID: displayID)
        let desc = CoordinateMapper.descriptor(for: display.displayID)

        let rawW = max(Int(display.width), desc.pixelWidth)
        let rawH = max(Int(display.height), desc.pixelHeight)
        let scale = max(rawW, rawH) > maxLongEdge
            ? Double(maxLongEdge) / Double(max(rawW, rawH))
            : 1.0
        let safeW = max(2, (Int((Double(rawW) * scale).rounded()) / 2) * 2)
        let safeH = max(2, (Int((Double(rawH) * scale).rounded()) / 2) * 2)

        let shotConfig = SCStreamConfiguration()
        shotConfig.width = safeW
        shotConfig.height = safeH
        shotConfig.pixelFormat = kCVPixelFormatType_32BGRA
        shotConfig.showsCursor = true

        let cgImage = try await SCScreenshotManager.captureImage(
            contentFilter: filter,
            configuration: shotConfig
        )
        return (cgImage, display.displayID)
    }

    /// Captures a native 1:1 Retina CGImage of the target display (excluding Uprise & DynaMac windows).
    public func captureFullResolutionImage(
        displayID: CGDirectDisplayID? = nil
    ) async throws -> (image: CGImage, displayID: CGDirectDisplayID) {
        let (display, filter) = try await buildContentFilter(targetDisplayID: displayID)
        let desc = CoordinateMapper.descriptor(for: display.displayID)

        let shotConfig = SCStreamConfiguration()
        shotConfig.width = max(Int(display.width), desc.pixelWidth)
        shotConfig.height = max(Int(display.height), desc.pixelHeight)
        shotConfig.pixelFormat = kCVPixelFormatType_32BGRA
        shotConfig.showsCursor = true

        let cgImage = try await SCScreenshotManager.captureImage(
            contentFilter: filter,
            configuration: shotConfig
        )
        stateLock.withLock { state in
            state.latestFullResImage = cgImage
        }
        return (cgImage, display.displayID)
    }

    // MARK: - SCStreamOutput

    public func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard type == .screen else { return }
        guard CMSampleBufferIsValid(sampleBuffer),
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }

        let snapshotConfig = stateLock.withLock { ($0.config, $0.activeDisplayID) }
        guard let processed = FrameDiffAnalyzer.processPixelBuffer(
            pixelBuffer,
            maxLongEdge: snapshotConfig.0.maxLongEdgePixels
        ) else {
            return
        }

        let decision = stateLock.withLock { state -> (shouldEmit: Bool, diff: Double, forced: Bool, handler: (@Sendable (CapturedFrame) -> Void)?) in
            state.latestFullResImage = processed.fullImage
            let diff = state.lastSentFingerprint.isEmpty
                ? 1.0
                : FrameDiffAnalyzer.diffFraction(between: state.lastSentFingerprint, and: processed.fingerprint)
            let forced = state.forceNextFrame
            let shouldEmit = forced || state.lastSentFingerprint.isEmpty || diff >= state.config.minimumDiffFraction
            if shouldEmit {
                state.lastSentFingerprint = processed.fingerprint
                state.forceNextFrame = false
            }
            return (shouldEmit, diff, forced, state.onFrame)
        }

        guard decision.shouldEmit else { return }
        // Feed RAW scaled screen frame into Apple Silicon Vision ANE live indexer (~95 ms background, zero capture blocking).
        liveVisionIndexer.ingestLiveFrame(processed.scaledImage, displayID: snapshotConfig.1)
        let annotated = FrameDiffAnalyzer.annotateWithCoordinateRuler(processed.scaledImage)
        guard let jpegData = FrameDiffAnalyzer.encodeJPEG(
            annotated,
            quality: snapshotConfig.0.jpegQuality
        ) else {
            return
        }

        let frame = CapturedFrame(
            jpegData: jpegData,
            width: processed.scaledImage.width,
            height: processed.scaledImage.height,
            displayID: snapshotConfig.1,
            timestamp: Date(),
            diffFraction: decision.diff,
            isForced: decision.forced,
            lumaFingerprint: processed.fingerprint
        )

        stateLock.withLock { state in
            state.latestFrame = frame
        }
        decision.handler?(frame)
    }

    // MARK: - SCStreamDelegate

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        let handler = stateLock.withLock { state -> (@Sendable (Error) -> Void)? in
            state.isStreaming = false
            return state.onError
        }
        handler?(error)
    }

    // MARK: - SCContentFilter Construction (Self-Blindness + DynaMac Exclusion)

    private func buildContentFilter(
        targetDisplayID: CGDirectDisplayID?
    ) async throws -> (SCDisplay, SCContentFilter) {
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            throw ScreenStreamError.screenCapturePermissionRequired
        }

        let desiredID = targetDisplayID ?? CGMainDisplayID()
        guard let display = content.displays.first(where: { $0.displayID == desiredID })
                ?? content.displays.first else {
            throw ScreenStreamError.displayNotFound(targetDisplayID)
        }

        let myPID = ProcessInfo.processInfo.processIdentifier
        let explicitExcludedIDs = stateLock.withLock { $0.excludedWindowIDs }

        let excludedWindows = content.windows.filter { window in
            if explicitExcludedIDs.contains(window.windowID) {
                return true
            }
            if let app = window.owningApplication {
                if app.processID == myPID {
                    return true
                }
                let bundle = app.bundleIdentifier.lowercased()
                let name = app.applicationName.lowercased()
                if bundle == "com.uprise.app" || name == "uprise" {
                    return true
                }
                if bundle.contains("dynamac") || name.contains("dynamac") {
                    return true
                }
            }
            return false
        }

        let filter = SCContentFilter(display: display, excludingWindows: excludedWindows)
        return (display, filter)
    }
}
