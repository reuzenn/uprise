import CoreGraphics
import Foundation
import Testing
#if canImport(CoreControl)
@testable import CoreControl
@testable import CoreCapture
#else
@testable import Uprise
#endif

@Suite("CoordinateMapper, KillSwitch & FrameDiff Tests")
struct CoordinateMapperTests {
    private let mapper = CoordinateMapper()

    // Simulated multi-monitor macOS setup:
    // 1. Primary MacBook Pro 14" Retina with notch at (0, 0, 1512, 982), 2x scale (3024x1964 px)
    // 2. External 4K monitor positioned to the LEFT (negative X) at (-1920, -100, 1920, 1080), 2x scale
    // 3. External monitor positioned ABOVE (negative Y) at (0, -1080, 1920, 1080), 1x scale
    private var virtualDisplays: [DisplayDescriptor] {
        [
            DisplayDescriptor(
                displayID: 1,
                bounds: CGRect(x: 0, y: 0, width: 1512, height: 982),
                pixelWidth: 3024,
                pixelHeight: 1964,
                scaleFactor: 2.0,
                isPrimary: true,
                safeTopInset: 38,
                hasNotch: true
            ),
            DisplayDescriptor(
                displayID: 2,
                bounds: CGRect(x: -1920, y: -100, width: 1920, height: 1080),
                pixelWidth: 3840,
                pixelHeight: 2160,
                scaleFactor: 2.0,
                isPrimary: false
            ),
            DisplayDescriptor(
                displayID: 3,
                bounds: CGRect(x: 0, y: -1080, width: 1920, height: 1080),
                pixelWidth: 1920,
                pixelHeight: 1080,
                scaleFactor: 1.0,
                isPrimary: false
            )
        ]
    }

    @Test("Primary notched display normalized 0..1000 maps accurately to CGDisplayBounds")
    func primaryNotchedDisplayMapping() {
        let displays = virtualDisplays
        let center = NormalizedPoint(x: 500, y: 500, displayID: 1)
        let cgPoint = mapper.normalizedToGlobal(center, in: displays)

        #expect(abs(cgPoint.x - 756.0) < 0.001)
        #expect(abs(cgPoint.y - 491.0) < 0.001)

        // Round-trip back to normalized space
        let roundTrip = mapper.globalToNormalized(cgPoint, display: displays[0])
        #expect(abs(roundTrip.x - 500.0) < 0.001)
        #expect(abs(roundTrip.y - 500.0) < 0.001)
        #expect(roundTrip.displayID == 1)
    }

    @Test("Left external monitor with negative X and Y coordinates maps cleanly")
    func negativeOriginLeftMonitorMapping() {
        let displays = virtualDisplays
        let topLeft = NormalizedPoint(x: 0, y: 0, displayID: 2)
        let center = NormalizedPoint(x: 500, y: 500, displayID: 2)
        let bottomRight = NormalizedPoint(x: 1000, y: 1000, displayID: 2)

        let pTL = mapper.normalizedToGlobal(topLeft, in: displays)
        let pCenter = mapper.normalizedToGlobal(center, in: displays)
        let pBR = mapper.normalizedToGlobal(bottomRight, in: displays)

        #expect(pTL == CGPoint(x: -1920, y: -100))
        #expect(pCenter == CGPoint(x: -960, y: 440))
        #expect(pBR == CGPoint(x: 0, y: 980))

        // Verify display lookup for a point inside negative-X external display
        let owner = mapper.displayContaining(globalPoint: CGPoint(x: -1200, y: 200), in: displays)
        #expect(owner.displayID == 2)
    }

    @Test("Upper external monitor with negative Y converts accurately between CG and AppKit")
    func upperMonitorCGToAppKitConversion() {
        let displays = virtualDisplays
        let primaryHeight = mapper.primaryDisplayHeight(in: displays) // 982

        // Center of upper display (id=3) in CG coordinates: (960, -540)
        let upperCenter = mapper.normalizedToGlobal(NormalizedPoint(x: 500, y: 500, displayID: 3), in: displays)
        #expect(upperCenter == CGPoint(x: 960, y: -540))

        // In AppKit (bottom-left origin of primary), y = 982 - (-540) = 1522
        let appKitPt = mapper.globalPointToAppKit(upperCenter, primaryDisplayHeight: primaryHeight)
        #expect(abs(appKitPt.x - 960.0) < 0.001)
        #expect(abs(appKitPt.y - 1522.0) < 0.001)

        // Round-trip AppKit -> CG
        let backToCG = mapper.appKitPointToGlobal(appKitPt, primaryDisplayHeight: primaryHeight)
        #expect(abs(backToCG.x - upperCenter.x) < 0.001)
        #expect(abs(backToCG.y - upperCenter.y) < 0.001)

        // Full upper display rect conversion to AppKit NSWindow frame
        let appKitRect = mapper.globalRectToAppKit(displays[2].bounds, primaryDisplayHeight: primaryHeight)
        // CG rect (0, -1080, 1920, 1080) -> bottom edge in CG is y = 0 -> AppKit bottom y = 982 - 0 = 982
        #expect(abs(appKitRect.origin.x - 0) < 0.001)
        #expect(abs(appKitRect.origin.y - 982) < 0.001)
        #expect(abs(appKitRect.width - 1920) < 0.001)
        #expect(abs(appKitRect.height - 1080) < 0.001)
    }

    @Test("Retina 2x RegionZoomer crop rect preserves exact 1:1 pixel bounds")
    func retinaPixelCropRectAccuracy() {
        let rect = NormalizedRect(x: 250, y: 250, width: 500, height: 500, displayID: 1)
        // 3024 x 1964 Retina image
        let crop = mapper.normalizedRectToPixelCrop(rect, imageWidth: 3024, imageHeight: 1964)
        #expect(crop.origin.x == 756)
        #expect(crop.origin.y == 491)
        #expect(crop.width == 1512)
        #expect(crop.height == 982)
    }

    @Test("Out-of-bounds normalized coordinates are safely clamped to 0..1000")
    func clampingOutOfRangeCoordinates() {
        let displays = virtualDisplays
        let p = NormalizedPoint(x: -250, y: 1500, displayID: 1)
        let cg = mapper.normalizedToGlobal(p, in: displays)
        #expect(cg == CGPoint(x: 0, y: 982))
    }

    @Test("KillSwitch state machine trips on Double-Esc < 350ms, ignores single Esc, detects >50pt mouse override")
    func killSwitchStateMachineBehavior() {
        var machine = KillSwitchStateMachine()
        machine.setAgentActive(true)

        // Single Esc does NOT halt (passes through to Blender/IDE)
        #expect(machine.handleEscapeKeyDown(at: 10.0) == false)
        #expect(machine.isHalted == false)

        // Second Esc after 500ms (>= 350ms) does NOT halt
        #expect(machine.handleEscapeKeyDown(at: 10.50) == false)
        #expect(machine.isHalted == false)

        // Third Esc within 200ms (< 350ms) DOES trip kill switch immediately
        #expect(machine.handleEscapeKeyDown(at: 10.70) == true)
        #expect(machine.isHalted == true)
        #expect(machine.haltReason == .doubleEscape)

        // Reset and verify physical cursor intervention (>50 pt deviation)
        machine.resetHalt()
        machine.recordSyntheticCursorMove(to: CGPoint(x: 500, y: 500), at: 20.0)
        // Small 10 pt drift is ignored
        #expect(machine.handlePhysicalMouseEvent(at: CGPoint(x: 510, y: 500), timestamp: 20.05) == nil)
        #expect(machine.isHalted == false)
        // User yanks physical mouse 80 pt away -> halts gracefully
        let deviation = machine.handlePhysicalMouseEvent(at: CGPoint(x: 580, y: 500), timestamp: 20.08)
        #expect(deviation != nil && deviation! > 50.0)
        #expect(machine.isHalted == true)
        #expect(machine.haltReason == .physicalCursorIntervention)
    }

    @Test("Accelerate vDSP FrameDiffAnalyzer detects <0.5% static frames and significant changes")
    func frameDiffAnalyzerThreshold() {
        let pixelCount = FrameDiffAnalyzer.fingerprintWidth * FrameDiffAnalyzer.fingerprintHeight
        let base = [UInt8](repeating: 120, count: pixelCount)
        var tinyNoise = base
        tinyNoise[0] = 123 // Below noise floor (8)

        let staticDiff = FrameDiffAnalyzer.diffFraction(between: base, and: tinyNoise)
        #expect(staticDiff < 0.005)

        var changed = base
        for i in 0..<200 { // 200 / 14400 ≈ 1.39% (> 0.5%)
            changed[i] = 220
        }
        let significantDiff = FrameDiffAnalyzer.diffFraction(between: base, and: changed)
        #expect(significantDiff > 0.005)
    }
}
