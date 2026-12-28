import CoreGraphics
import Foundation
import os

/// Reason why the kill switch or safety pause halted input synthesis.
public enum KillSwitchTriggerReason: String, Sendable, Equatable {
    case doubleEscape
    case physicalCursorIntervention
    case manualStop
}

/// Tag stored in CGEvent's eventSourceUserData so the event tap can distinguish
/// Uprise's own synthetic mouse/keyboard events from physical user hardware input.
public enum SyntheticEventTag {
    /// ASCII hex for "UPRISE" (0x555052495345).
    public static let userDataValue: Int64 = 0x5550_5249_5345
}

/// Pure state machine for Double-Esc (<350 ms) and physical mouse intervention (>50 pt),
/// factored so it can be deterministically verified in unit tests and guarded by OSAllocatedUnfairLock.
public struct KillSwitchStateMachine: Sendable {
    public let doubleEscapeWindowSeconds: TimeInterval
    public let cursorInterventionThresholdPoints: CGFloat
    public let syntheticTrackingWindowSeconds: TimeInterval

    public private(set) var isAgentActive: Bool = false
    public private(set) var isHalted: Bool = false
    public private(set) var haltReason: KillSwitchTriggerReason?
    public private(set) var lastEscapeTimestamp: TimeInterval?
    public private(set) var lastSyntheticCursorPosition: CGPoint?
    public private(set) var lastSyntheticCursorTimestamp: TimeInterval?
    public private(set) var isPushToTalkPressed: Bool = false

    public init(
        doubleEscapeWindowSeconds: TimeInterval = 0.350,
        cursorInterventionThresholdPoints: CGFloat = 50.0,
        syntheticTrackingWindowSeconds: TimeInterval = 0.600
    ) {
        self.doubleEscapeWindowSeconds = doubleEscapeWindowSeconds
        self.cursorInterventionThresholdPoints = cursorInterventionThresholdPoints
        self.syntheticTrackingWindowSeconds = syntheticTrackingWindowSeconds
    }

    public mutating func setAgentActive(_ active: Bool) {
        isAgentActive = active
        if active {
            isHalted = false
            haltReason = nil
            lastEscapeTimestamp = nil
            lastSyntheticCursorPosition = nil
            lastSyntheticCursorTimestamp = nil
        } else {
            lastEscapeTimestamp = nil
            lastSyntheticCursorPosition = nil
            lastSyntheticCursorTimestamp = nil
        }
    }

    public mutating func resetHalt() {
        isHalted = false
        haltReason = nil
        lastEscapeTimestamp = nil
    }

    public mutating func tripManually() {
        isHalted = true
        haltReason = .manualStop
    }

    public mutating func recordSyntheticCursorMove(to point: CGPoint, at timestamp: TimeInterval) {
        lastSyntheticCursorPosition = point
        lastSyntheticCursorTimestamp = timestamp
    }

    /// Processes a physical Escape keyDown event.
    /// - Returns: `true` if Double-Esc tripped the kill switch (< 350 ms while agent is active).
    ///            Single Escape always returns `false` so it passes through untouched to Blender/IDE.
    public mutating func handleEscapeKeyDown(at timestamp: TimeInterval) -> Bool {
        guard isAgentActive else {
            lastEscapeTimestamp = nil
            return false
        }
        if let prev = lastEscapeTimestamp, (timestamp - prev) < doubleEscapeWindowSeconds {
            isHalted = true
            haltReason = .doubleEscape
            lastEscapeTimestamp = nil
            return true
        }
        lastEscapeTimestamp = timestamp
        return false
    }

    /// Processes a physical (non-synthetic) mouse move/drag event.
    /// - Returns: Deviation in points if physical user intervention exceeded threshold (> 50 pt) while agent is moving the mouse.
    public mutating func handlePhysicalMouseEvent(at point: CGPoint, timestamp: TimeInterval) -> CGFloat? {
        guard isAgentActive, !isHalted else { return nil }
        guard let expected = lastSyntheticCursorPosition,
              let synthTime = lastSyntheticCursorTimestamp,
              (timestamp - synthTime) <= syntheticTrackingWindowSeconds else {
            return nil
        }
        let delta = hypot(point.x - expected.x, point.y - expected.y)
        if delta > cursorInterventionThresholdPoints {
            isHalted = true
            haltReason = .physicalCursorIntervention
            return delta
        }
        return nil
    }

    /// Processes Right Option (keyCode 61) flagsChanged for Push-To-Talk.
    /// - Returns: New PTT pressed state if it changed, else `nil`.
    public mutating func handleRightOptionFlagsChanged(isPressed: Bool) -> Bool? {
        guard isPressed != isPushToTalkPressed else { return nil }
        isPushToTalkPressed = isPressed
        return isPressed
    }
}

/// High-priority background CFRunLoop CGEventTap providing:
/// 1. Sub-1 ms Double-Esc (< 350 ms) hardware kill switch (single Esc passes through to apps).
/// 2. Physical mouse intervention (> 50 pt deviation) graceful pause.
/// 3. Global Right-Option Push-to-Talk signaling.
public final class KillSwitchTap: @unchecked Sendable {
    public struct Callbacks: Sendable {
        public var onDoubleEscape: (@Sendable () -> Void)?
        public var onPhysicalCursorIntervention: (@Sendable (CGFloat) -> Void)?
        public var onPushToTalkChanged: (@Sendable (Bool) -> Void)?

        public init(
            onDoubleEscape: (@Sendable () -> Void)? = nil,
            onPhysicalCursorIntervention: (@Sendable (CGFloat) -> Void)? = nil,
            onPushToTalkChanged: (@Sendable (Bool) -> Void)? = nil
        ) {
            self.onDoubleEscape = onDoubleEscape
            self.onPhysicalCursorIntervention = onPhysicalCursorIntervention
            self.onPushToTalkChanged = onPushToTalkChanged
        }
    }

    private struct SendableBox<T>: @unchecked Sendable {
        let value: T
    }

    private struct SharedState: Sendable {
        var machine = KillSwitchStateMachine()
        var callbacks = Callbacks()
        var eventTapPort: SendableBox<CFMachPort>?
        var runLoop: SendableBox<CFRunLoop>?
        var isRunning: Bool = false
    }

    private let lock = OSAllocatedUnfairLock(initialState: SharedState())
    private let callbackQueue = DispatchQueue(label: "com.uprise.killswitch.notify", qos: .userInteractive)
    private var tapThread: Thread?

    /// KeyCode 53 = Escape, KeyCode 61 = Right Option on macOS HID keyboards.
    private static let escapeKeyCode: Int64 = 53
    private static let rightOptionKeyCode: Int64 = 61

    public init(callbacks: Callbacks = Callbacks()) {
        lock.withLock { state in
            state.callbacks = callbacks
        }
    }

    deinit {
        stop()
    }

    public func updateCallbacks(_ callbacks: Callbacks) {
        lock.withLock { state in
            state.callbacks = callbacks
        }
    }

    /// Starts the CGEventTap on a dedicated high-priority thread with its own CFRunLoop.
    /// - Returns: `true` if tap started successfully (requires Accessibility permission).
    @discardableResult
    public func start() -> Bool {
        let alreadyRunning = lock.withLock { $0.isRunning }
        if alreadyRunning { return true }

        let startupSemaphore = DispatchSemaphore(value: 0)
        let startedFlag = OSAllocatedUnfairLock(initialState: false)

        let thread = Thread { [weak self] in
            guard let self else {
                startupSemaphore.signal()
                return
            }

            let eventMask: CGEventMask =
                (1 << CGEventType.keyDown.rawValue) |
                (1 << CGEventType.flagsChanged.rawValue) |
                (1 << CGEventType.mouseMoved.rawValue) |
                (1 << CGEventType.leftMouseDragged.rawValue) |
                (1 << CGEventType.rightMouseDragged.rawValue)

            let userInfo = Unmanaged.passUnretained(self).toOpaque()
            guard let machPort = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: eventMask,
                callback: KillSwitchTap.eventTapCallback,
                userInfo: userInfo
            ) else {
                startedFlag.withLock { $0 = false }
                startupSemaphore.signal()
                return
            }

            let runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, machPort, 0)
            let currentRunLoop = CFRunLoopGetCurrent()

            let portBox = SendableBox(value: machPort)
            let runLoopBox = currentRunLoop.map { SendableBox(value: $0) }

            self.lock.withLock { state in
                state.eventTapPort = portBox
                state.runLoop = runLoopBox
                state.isRunning = true
            }

            CFRunLoopAddSource(currentRunLoop, runLoopSource, .commonModes)
            CGEvent.tapEnable(tap: machPort, enable: true)

            startedFlag.withLock { $0 = true }
            startupSemaphore.signal()

            CFRunLoopRun()

            CGEvent.tapEnable(tap: machPort, enable: false)
            CFRunLoopRemoveSource(currentRunLoop, runLoopSource, .commonModes)
            CFMachPortInvalidate(machPort)

            self.lock.withLock { state in
                state.eventTapPort = nil
                state.runLoop = nil
                state.isRunning = false
            }
        }

        thread.name = "com.uprise.killswitch.cfrunloop"
        thread.qualityOfService = .userInteractive
        self.tapThread = thread
        thread.start()

        startupSemaphore.wait()
        return startedFlag.withLock { $0 }
    }

    public func stop() {
        let runLoopToStop = lock.withLock { state -> SendableBox<CFRunLoop>? in
            state.isRunning = false
            return state.runLoop
        }
        if let rl = runLoopToStop?.value {
            CFRunLoopStop(rl)
        }
        tapThread = nil
    }

    /// Marks an autonomous session as active (arming Double-Esc and cursor intervention guard).
    public func setAgentActive(_ active: Bool) {
        lock.withLock { state in
            state.machine.setAgentActive(active)
        }
    }

    /// Clears halt status when user resumes execution.
    public func clearHalt() {
        lock.withLock { state in
            state.machine.resetHalt()
        }
    }

    /// Immediately trips the atomic kill switch from software (e.g., menu bar emergency stop).
    public func tripManually() {
        lock.withLock { state in
            state.machine.tripManually()
        }
    }

    /// Records the latest synthetic cursor coordinate produced by InputSynthesizer.
    public func registerSyntheticCursorMove(to point: CGPoint) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.withLock { state in
            state.machine.recordSyntheticCursorMove(to: point, at: now)
        }
    }

    /// Lock-guarded, sub-microsecond check queried by InputSynthesizer before every action/tick.
    public var isExecutionHalted: Bool {
        lock.withLock { $0.machine.isHalted }
    }

    public var currentHaltReason: KillSwitchTriggerReason? {
        lock.withLock { $0.machine.haltReason }
    }

    public var isRunning: Bool {
        lock.withLock { $0.isRunning }
    }

    private func handleEvent(
        type: CGEventType,
        event: CGEvent
    ) -> Unmanaged<CGEvent>? {
        // Automatically re-enable the tap if macOS disables it under system load.
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            let port = lock.withLock { $0.eventTapPort }
            if let port = port?.value {
                CGEvent.tapEnable(tap: port, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        // Ignore synthetic events stamped by Uprise itself.
        if event.getIntegerValueField(.eventSourceUserData) == SyntheticEventTag.userDataValue {
            return Unmanaged.passUnretained(event)
        }

        let now = ProcessInfo.processInfo.systemUptime

        switch type {
        case .keyDown:
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            let isAutorepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            if keyCode == Self.escapeKeyCode && !isAutorepeat {
                let (tripped, callback) = lock.withLock { state -> (Bool, (@Sendable () -> Void)?) in
                    let didTrip = state.machine.handleEscapeKeyDown(at: now)
                    return (didTrip, didTrip ? state.callbacks.onDoubleEscape : nil)
                }
                if tripped {
                    if let callback {
                        callbackQueue.async { callback() }
                    }
                    // Swallow only the second Escape that tripped the kill switch.
                    return nil
                }
            }

        case .flagsChanged:
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            if keyCode == Self.rightOptionKeyCode {
                let isPressed = event.flags.contains(.maskAlternate)
                let (changedState, callback) = lock.withLock { state -> (Bool?, (@Sendable (Bool) -> Void)?) in
                    let next = state.machine.handleRightOptionFlagsChanged(isPressed: isPressed)
                    return (next, next != nil ? state.callbacks.onPushToTalkChanged : nil)
                }
                if let pressed = changedState, let callback {
                    callbackQueue.async { callback(pressed) }
                }
            }

        case .mouseMoved, .leftMouseDragged, .rightMouseDragged:
            let location = event.location
            let (deviation, callback) = lock.withLock { state -> (CGFloat?, (@Sendable (CGFloat) -> Void)?) in
                let delta = state.machine.handlePhysicalMouseEvent(at: location, timestamp: now)
                return (delta, delta != nil ? state.callbacks.onPhysicalCursorIntervention : nil)
            }
            if let delta = deviation, let callback {
                callbackQueue.async { callback(delta) }
            }

        default:
            break
        }

        return Unmanaged.passUnretained(event)
    }

    private static let eventTapCallback: CGEventTapCallBack = { _, type, event, userInfo in
        guard let userInfo else {
            return Unmanaged.passUnretained(event)
        }
        let instance = Unmanaged<KillSwitchTap>.fromOpaque(userInfo).takeUnretainedValue()
        return instance.handleEvent(type: type, event: event)
    }
}
