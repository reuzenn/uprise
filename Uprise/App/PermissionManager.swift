import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import Foundation
import ScreenCaptureKit
import Speech

/// Snapshot of macOS TCC permissions required by Uprise.
public struct PermissionStatusSnapshot: Sendable, Equatable {
    public let screenRecording: Bool
    public let accessibility: Bool
    public let microphone: Bool
    public let speechRecognition: Bool

    public init(
        screenRecording: Bool,
        accessibility: Bool,
        microphone: Bool,
        speechRecognition: Bool = false
    ) {
        self.screenRecording = screenRecording
        self.accessibility = accessibility
        self.microphone = microphone
        self.speechRecognition = speechRecognition
    }

    public var allGranted: Bool {
        screenRecording && accessibility && microphone && speechRecognition
    }

    /// Core voice-listening permissions needed even in pure Voice → Antigravity mode.
    public var voicePermissionsGranted: Bool {
        microphone && speechRecognition
    }
}

/// Checks, requests, and opens exact System Settings panes for:
/// 1. Screen Recording (`CGPreflightScreenCaptureAccess` + real `SCShareableContent` verification)
/// 2. Accessibility (`AXIsProcessTrustedWithOptions`)
/// 3. Microphone (`AVCaptureDevice`)
/// 4. Speech Recognition (`SFSpeechRecognizer` — on-device voice transcription with zero API key)
@MainActor
public final class PermissionManager: ObservableObject {
    @Published public private(set) var status = PermissionStatusSnapshot(
        screenRecording: false,
        accessibility: false,
        microphone: false,
        speechRecognition: false
    )

    public init() {}

    /// Verifies all 4 macOS permissions accurately (including a live SCShareableContent check).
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
        let speechGranted = SFSpeechRecognizer.authorizationStatus() == .authorized

        let snapshot = PermissionStatusSnapshot(
            screenRecording: verifiedScreen,
            accessibility: axTrusted,
            microphone: micGranted,
            speechRecognition: speechGranted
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

    /// Requests native on-device Apple Speech Recognition permission via Speech.framework.
    /// Uses a `nonisolated` helper so Swift 6 never injects a `@MainActor` queue assertion on Speech.framework's background XPC callback.
    public func requestSpeechRecognitionPermission() async {
        let authStatus = await Self.requestSpeechAuthorizationNonisolated()
        if authStatus != .authorized {
            openSpeechRecognitionSettings()
        }
        _ = await refreshPermissions()
    }

    private nonisolated static func requestSpeechAuthorizationNonisolated() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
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

    public func openSpeechRecognitionSettings() {
        openSystemSettingsURL("x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition")
    }

    private func openSystemSettingsURL(_ rawURL: String) {
        guard let url = URL(string: rawURL) else { return }
        NSWorkspace.shared.open(url)
    }
}
