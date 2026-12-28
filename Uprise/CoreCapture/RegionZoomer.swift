import CoreGraphics
import Foundation
#if canImport(CoreControl)
import CoreControl
#endif

/// Result returned by the `zoom_region(x, y, w, h)` tool for 1:1 Retina inspection of opaque
/// Metal/OpenGL windows (e.g. Blender, Unity, games) where the Accessibility tree is sparse.
public struct ZoomedRegionResult: Sendable {
    public let jpegData: Data
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let sourceImageWidth: Int
    public let sourceImageHeight: Int
    public let normalizedRect: NormalizedRect
    public let displayID: CGDirectDisplayID

    public init(
        jpegData: Data,
        pixelWidth: Int,
        pixelHeight: Int,
        sourceImageWidth: Int,
        sourceImageHeight: Int,
        normalizedRect: NormalizedRect,
        displayID: CGDirectDisplayID
    ) {
        self.jpegData = jpegData
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.sourceImageWidth = sourceImageWidth
        self.sourceImageHeight = sourceImageHeight
        self.normalizedRect = normalizedRect
        self.displayID = displayID
    }
}

public enum RegionZoomError: Error, LocalizedError, Sendable {
    case invalidRegion
    case croppingFailed
    case encodingFailed

    public var errorDescription: String? {
        switch self {
        case .invalidRegion:
            return "Geçersiz zoom_region koordinatları (genişlik ve yükseklik > 0 olmalı)."
        case .croppingFailed:
            return "Retina görüntü kırpılamadı."
        case .encodingFailed:
            return "Kırpılan bölge JPEG olarak kodlanamadı."
        }
    }
}

/// Crops a normalized `0...1000` rectangle at native 1:1 Retina pixel resolution for opaque/3D apps.
public final class RegionZoomer: Sendable {
    private let screenStreamer: ScreenStreamer
    private let mapper: CoordinateMapper
    private let maxCropLongEdge: Int
    private let jpegQuality: CGFloat

    public init(
        screenStreamer: ScreenStreamer,
        mapper: CoordinateMapper = CoordinateMapper(),
        maxCropLongEdge: Int = 1600,
        jpegQuality: CGFloat = 0.88
    ) {
        self.screenStreamer = screenStreamer
        self.mapper = mapper
        self.maxCropLongEdge = maxCropLongEdge
        self.jpegQuality = jpegQuality
    }

    /// Captures the target display at native Retina resolution (excluding Uprise & DynaMac HUDs)
    /// and crops the specified normalized rectangle at 1:1 sharpness.
    public func zoomRegion(_ rect: NormalizedRect) async throws -> ZoomedRegionResult {
        guard rect.width > 0, rect.height > 0 else {
            throw RegionZoomError.invalidRegion
        }
        let (fullImage, displayID) = try await screenStreamer.captureFullResolutionImage(displayID: rect.displayID)
        return try cropRetinaImage(fullImage, normalizedRect: rect, displayID: displayID)
    }

    /// Pure deterministic Retina cropper operating on an already-captured CGImage (also used by unit tests).
    public func cropRetinaImage(
        _ fullImage: CGImage,
        normalizedRect: NormalizedRect,
        displayID: CGDirectDisplayID
    ) throws -> ZoomedRegionResult {
        guard normalizedRect.width > 0, normalizedRect.height > 0 else {
            throw RegionZoomError.invalidRegion
        }
        let cropRect = mapper.normalizedRectToPixelCrop(
            normalizedRect,
            imageWidth: fullImage.width,
            imageHeight: fullImage.height
        )
        guard !cropRect.isEmpty, let cropped = fullImage.cropping(to: cropRect) else {
            throw RegionZoomError.croppingFailed
        }

        // Preserve 1:1 native Retina pixels unless the requested crop itself exceeds maxCropLongEdge.
        let finalImage = (max(cropped.width, cropped.height) > maxCropLongEdge)
            ? FrameDiffAnalyzer.resizeImage(cropped, maxLongEdge: maxCropLongEdge)
            : cropped

        guard let jpegData = FrameDiffAnalyzer.encodeJPEG(finalImage, quality: jpegQuality) else {
            throw RegionZoomError.encodingFailed
        }

        return ZoomedRegionResult(
            jpegData: jpegData,
            pixelWidth: finalImage.width,
            pixelHeight: finalImage.height,
            sourceImageWidth: fullImage.width,
            sourceImageHeight: fullImage.height,
            normalizedRect: normalizedRect,
            displayID: displayID
        )
    }
}
