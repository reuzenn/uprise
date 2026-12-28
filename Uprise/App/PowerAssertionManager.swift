import Foundation
import IOKit.pwr_mgt
import os

/// Prevents macOS display sleep and App Nap during active autonomous tasks using:
/// 1. `IOPMAssertionCreateWithName` (`kIOPMAssertionTypePreventUserIdleDisplaySleep`)
/// 2. `ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleDisplaySleepDisabled])`
/// Releases immediately upon task completion or Double-Esc Kill Switch.
public final class PowerAssertionManager: @unchecked Sendable {
    private struct State: @unchecked Sendable {
        var assertionID: IOPMAssertionID = 0
        var hasIOPMAssertion: Bool = false
        var activityToken: NSObjectProtocol?
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    deinit {
        release()
    }

    public var isActive: Bool {
        lock.withLock { $0.hasIOPMAssertion || $0.activityToken != nil }
    }

    /// Engages both IOKit display sleep assertion and ProcessInfo App Nap prevention.
    public func acquire(reason: String = "Uprise otonom görev yürütülüyor") {
        lock.withLock { state in
            if !state.hasIOPMAssertion {
                var id: IOPMAssertionID = 0
                let assertionType = "PreventUserIdleDisplaySleep" as CFString
                let result = IOPMAssertionCreateWithName(
                    assertionType,
                    IOPMAssertionLevel(kIOPMAssertionLevelOn),
                    reason as CFString,
                    &id
                )
                if result == kIOReturnSuccess {
                    state.assertionID = id
                    state.hasIOPMAssertion = true
                }
            }

            if state.activityToken == nil {
                state.activityToken = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiated, .idleDisplaySleepDisabled],
                    reason: reason
                )
            }
        }
    }

    /// Immediately releases both IOKit and ProcessInfo assertions (e.g., on completion or Double-Esc).
    public func release() {
        lock.withLock { state in
            if state.hasIOPMAssertion {
                IOPMAssertionRelease(state.assertionID)
                state.assertionID = 0
                state.hasIOPMAssertion = false
            }
            if let token = state.activityToken {
                ProcessInfo.processInfo.endActivity(token)
                state.activityToken = nil
            }
        }
    }
}
