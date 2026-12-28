import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import Foundation
import ScreenCaptureKit

/// Snapshot of macOS TCC permissions required by Uprise.
public struct PermissionStatusSnapshot: Sendable, Equatable {
    public let screenRecording: Bool
    public let accessibility: Bool
    public let microphone: Bool

    public init(screenRecording: Bool, accessibility: Bool, microphone: Bool) {
        self.screenRecording = screenRecording
        self.accessibility = accessibility
        self.microphone = microphone
    }

    public var allGranted: Bool {
        screenRecording && accessibility && microphone
    }
}

/// Checks, requests, and opens exact System Settings panes for:
/// 1. Screen Recording (`CGPreflightScreenCaptureAccess` + real `SCShareableContent` verification)
/// 2. Accessibility (`AXIsProcessTrustedWithOptions`)
/// 3. Microphone (`AVCaptureDevice`)
@MainActor
public final class PermissionManager: ObservableObject {
    @Published public private(set) var status = PermissionStatusSnapshot(
        screenRecording: false,
        accessibility: false,
        microphone: false
    )

    public init() {}

    /// Verifies all 3 macOS permissions accurately (including a live SCShareableContent check).
    @discardableResult
    public func refreshPermissions() async -> PermissionStatusSnapshot {
        let preflightScreen = CGPreflightScreenCaptureAccess()
        let verifiedScreen: Bool
        if preflightScreen {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                verifiedScreen = !content.displays.isEmpty
            } catch {
                verifiedScreen = false
            }
        } else {
            verifiedScreen = false
        }

        let axTrusted = AXIsProcessTrusted()
        let micGranted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized

        let snapshot = PermissionStatusSnapshot(
            screenRecording: verifiedScreen,
            accessibility: axTrusted,
            microphone: micGranted
        )
        self.status = snapshot
        return snapshot
    }

    /// Triggers the macOS Screen Recording permission prompt and opens Privacy -> Screen Recording if needed.
    public func requestScreenRecordingPermission() {
        _ = CGRequestScreenCaptureAccess()
        openScreenRecordingSettings()
    }

    /// Prompts macOS Accessibility trust dialog (concurrency-safe string key) and opens Privacy -> Accessibility.
    public func requestAccessibilityPermission() {
        let promptKey = "AXTrustedCheckOptionPrompt" as CFString
        let options = [promptKey: kCFBooleanTrue as Any] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        openAccessibilitySettings()
    }

    /// Requests native Microphone permission via AVFoundation.
    public func requestMicrophonePermission() async {
        let granted = await AVCaptureDevice.requestAccess(for: .audio)
        if !granted {
            openMicrophoneSettings()
        }
        _ = await refreshPermissions()
    }

    public func openScreenRecordingSettings() {
        openSystemSettingsURL("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
    }

    public func openAccessibilitySettings() {
        openSystemSettingsURL("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    }

    public func openMicrophoneSettings() {
        openSystemSettingsURL("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
    }

    private func openSystemSettingsURL(_ rawURL: String) {
        guard let url = URL(string: rawURL) else { return }
        NSWorkspace.shared.open(url)
    }
}
