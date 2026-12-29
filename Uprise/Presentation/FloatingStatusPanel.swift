import AppKit
import CoreGraphics
import Foundation
import SwiftUI
#if canImport(CoreControl)
import CoreControl
#endif

/// Callbacks triggered when the user clicks buttons inside the FloatingStatusPanel.
public struct FloatingHUDActions: Sendable {
    public var onApprove: (@Sendable (_ requestID: String, _ permanentDelete: Bool) -> Void)?
    public var onDeny: (@Sendable (_ requestID: String) -> Void)?
    public var onResumePaused: (@Sendable () -> Void)?
    public var onDismiss: (@Sendable () -> Void)?
    public var onToggleVoice: (@Sendable () -> Void)?
    public var onStopAndSendVoice: (@Sendable () -> Void)?
    public var onCancelVoice: (@Sendable () -> Void)?
    public var onToggleScreenWatch: (@Sendable () -> Void)?
    public var onOpenSettings: (@Sendable () -> Void)?

    public init(
        onApprove: (@Sendable (_ requestID: String, _ permanentDelete: Bool) -> Void)? = nil,
        onDeny: (@Sendable (_ requestID: String) -> Void)? = nil,
        onResumePaused: (@Sendable () -> Void)? = nil,
        onDismiss: (@Sendable () -> Void)? = nil,
        onToggleVoice: (@Sendable () -> Void)? = nil,
        onStopAndSendVoice: (@Sendable () -> Void)? = nil,
        onCancelVoice: (@Sendable () -> Void)? = nil,
        onToggleScreenWatch: (@Sendable () -> Void)? = nil,
        onOpenSettings: (@Sendable () -> Void)? = nil
    ) {
        self.onApprove = onApprove
        self.onDeny = onDeny
        self.onResumePaused = onResumePaused
        self.onDismiss = onDismiss
        self.onToggleVoice = onToggleVoice
        self.onStopAndSendVoice = onStopAndSendVoice
        self.onCancelVoice = onCancelVoice
        self.onToggleScreenWatch = onToggleScreenWatch
        self.onOpenSettings = onOpenSettings
    }
}

/// Live ambient telemetry displayed in the always-visible idle & listening HUD pill.
public struct FloatingHUDTelemetry: Sendable, Equatable {
    public var isScreenWatching: Bool
    public var watchedFrameCount: Int
    public var backendLabel: String
    public var alwaysShowIdlePill: Bool
    public var liveTranscript: String

    public init(
        isScreenWatching: Bool = false,
        watchedFrameCount: Int = 0,
        backendLabel: String = "Antigravity Pro",
        alwaysShowIdlePill: Bool = true,
        liveTranscript: String = ""
    ) {
        self.isScreenWatching = isScreenWatching
        self.watchedFrameCount = watchedFrameCount
        self.backendLabel = backendLabel
        self.alwaysShowIdlePill = alwaysShowIdlePill
        self.liveTranscript = liveTranscript
    }
}

@MainActor
private final class FloatingHUDViewModel: ObservableObject {
    @Published var state: UpriseHUDState = .idle
    @Published var telemetry = FloatingHUDTelemetry()
    @Published var liveAudioLevel: Float = 0.0
    @Published var allowPermanentDelete: Bool = false
    var actions = FloatingHUDActions()
}

/// NSVisualEffectView wrapper providing native macOS frosted glass material.
private struct VisualEffectGlassBackground: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .hudWindow
    var cornerRadius: CGFloat = 18

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = .behindWindow
        view.state = .active
        view.wantsLayer = true
        view.layer?.cornerRadius = cornerRadius
        view.layer?.masksToBounds = true
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.layer?.cornerRadius = cornerRadius
    }
}

private struct FloatingHUDContentView: View {
    @ObservedObject var viewModel: FloatingHUDViewModel

    var body: some View {
        ZStack {
            VisualEffectGlassBackground(
                material: .hudWindow,
                cornerRadius: viewModel.state.requiresExpandedInteractiveCard ? 18 : 22
            )
            .overlay(
                RoundedRectangle(cornerRadius: viewModel.state.requiresExpandedInteractiveCard ? 18 : 22)
                    .fill(Color.black.opacity(0.28))
            )
            .overlay(
                RoundedRectangle(cornerRadius: viewModel.state.requiresExpandedInteractiveCard ? 18 : 22)
                    .strokeBorder(borderColor, lineWidth: 1.2)
            )

            contentBody
                .padding(.horizontal, viewModel.state.requiresExpandedInteractiveCard ? 16 : 14)
                .padding(.vertical, viewModel.state.requiresExpandedInteractiveCard ? 14 : 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .shadow(color: .black.opacity(0.32), radius: 14, y: 5)
    }

    private var borderColor: Color {
        switch viewModel.state {
        case .awaitingApproval(let req) where req.isDestructive:
            return Color.red.opacity(0.75)
        case .paused:
            return Color.orange.opacity(0.70)
        case .listening:
            return Color.cyan.opacity(0.75)
        case .idle:
            return viewModel.telemetry.isScreenWatching
                ? Color.green.opacity(0.45)
                : Color.white.opacity(0.24)
        default:
            return Color.cyan.opacity(0.45)
        }
    }

    @ViewBuilder
    private var contentBody: some View {
        switch viewModel.state {
        case .idle:
            HStack(spacing: 9) {
                Circle()
                    .fill(viewModel.telemetry.isScreenWatching ? Color.green : Color.orange)
                    .frame(width: 8, height: 8)

                Image(systemName: "sparkles")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.cyan)

                Text("Uprise")
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundStyle(.white)

                Text(viewModel.telemetry.isScreenWatching ? "Ekran İzleniyor" : "İzleme Kapalı")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(viewModel.telemetry.isScreenWatching ? Color.green.opacity(0.95) : Color.white.opacity(0.72))

                Spacer(minLength: 4)

                Button {
                    viewModel.actions.onToggleScreenWatch?()
                } label: {
                    Image(systemName: viewModel.telemetry.isScreenWatching ? "eye.fill" : "eye.slash")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(viewModel.telemetry.isScreenWatching ? .green : .white.opacity(0.75))
                }
                .buttonStyle(.plain)
                .help("Ekran İzlemeyi Aç / Kapa")

                Button {
                    viewModel.actions.onToggleVoice?()
                } label: {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.cyan)
                }
                .buttonStyle(.plain)
                .help("Sesli Dinle (veya Sağ Option'a basılı tutun)")

                Button {
                    viewModel.actions.onOpenSettings?()
                } label: {
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.8))
                }
                .buttonStyle(.plain)
                .help("Uprise Ayarları ve İzinler")
            }

        case .listening(let fallbackLevel):
            let level = max(fallbackLevel, viewModel.liveAudioLevel)
            HStack(spacing: 9) {
                // Live 5-bar mic equalizer ALWAYS visible so user instantly verifies mic hears them!
                HStack(alignment: .center, spacing: 2.5) {
                    ForEach(0..<5, id: \.self) { idx in
                        let weights: [Float] = [0.55, 0.9, 1.0, 0.85, 0.5]
                        let barLevel = max(0.16, min(1.0, level * weights[idx] * 1.4))
                        Capsule()
                            .fill(level > 0.06 ? Color.cyan : Color.white.opacity(0.35))
                            .frame(width: 3, height: CGFloat(5.0 + barLevel * 14.0))
                    }
                }
                .frame(width: 24, height: 20)

                if viewModel.telemetry.liveTranscript.isEmpty {
                    Text(level > 0.08 ? "Ses algılandı..." : "Dinleniyor, konuşun...")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(level > 0.08 ? .cyan : .white)
                        .lineLimit(1)
                } else {
                    Text(viewModel.telemetry.liveTranscript)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .truncationMode(.head)
                }

                Spacer(minLength: 4)

                Button {
                    viewModel.actions.onStopAndSendVoice?()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "stop.circle.fill")
                            .font(.system(size: 12, weight: .semibold))
                        Text(viewModel.telemetry.liveTranscript.isEmpty ? "Bitir" : "Gönder")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(.cyan)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.cyan.opacity(0.18), in: Capsule())
                }
                .buttonStyle(.plain)
                .help("Dinlemeyi bitir ve gönder")

                Button {
                    viewModel.actions.onCancelVoice?()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.7))
                }
                .buttonStyle(.plain)
                .help("İptal et ve çık")
            }

        case .shortStatus(let text):
            if text.count <= 120 && !text.contains("\n") {
                HStack(spacing: 8) {
                    Circle()
                        .fill(viewModel.telemetry.isScreenWatching ? Color.green : Color.cyan)
                        .frame(width: 7, height: 7)
                    Image(systemName: "sparkles")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.cyan)
                    Text(text)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            } else {
                longCardView(title: "Uprise", markdown: text)
            }

        case .projectProgress(let step, let total, let label):
            HStack(spacing: 10) {
                Image(systemName: "checklist")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.mint)
                Text("\(step)/\(total)")
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundStyle(.mint)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.mint.opacity(0.18), in: Capsule())
                Text(label)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

        case .longNote(let title, let markdown):
            longCardView(title: title, markdown: markdown)

        case .paused(let summary):
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("Duraklatıldı (Checkpoint Kaydedildi)", systemImage: "pause.circle.fill")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("Kapat") {
                        viewModel.actions.onDismiss?()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                ScrollView {
                    Text(summary)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.white)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 150)

                HStack {
                    Spacer()
                    Button("Devam Et") {
                        viewModel.actions.onResumePaused?()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                    .controlSize(.small)
                }
            }

        case .awaitingApproval(let req):
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Image(systemName: req.isDestructive ? "exclamationmark.triangle.fill" : "shield.lefthalf.filled")
                        .foregroundStyle(req.isDestructive ? .red : .yellow)
                    Text(req.title)
                        .font(.system(size: 13.5, weight: .bold))
                        .foregroundStyle(req.isDestructive ? .red : .white)
                    Spacer()
                }

                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(req.summary)
                            .font(.system(size: 12.5))
                            .foregroundStyle(.white)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        if !req.destructiveTargets.isEmpty {
                            Divider()
                            ForEach(req.destructiveTargets, id: \.fullPath) { target in
                                HStack(alignment: .top, spacing: 6) {
                                    Image(systemName: target.isDirectory ? "folder.fill" : "doc.fill")
                                        .font(.system(size: 11))
                                        .foregroundStyle(.red)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(target.fullPath)
                                            .font(.system(size: 11.5, design: .monospaced))
                                            .foregroundStyle(.white)
                                            .textSelection(.enabled)
                                        Text(target.formattedByteSize)
                                            .font(.system(size: 11))
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                }
                .frame(maxHeight: 185)

                if req.isDestructive && req.allowPermanentDeleteOption {
                    Toggle("Çöp Kutusu yerine kalıcı olarak sil (geri alınamaz)", isOn: $viewModel.allowPermanentDelete)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.white)
                        .toggleStyle(.checkbox)
                }

                HStack(spacing: 10) {
                    Spacer()
                    Button("İptal") {
                        viewModel.allowPermanentDelete = false
                        viewModel.actions.onDeny?(req.id)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)

                    Button(req.isDestructive ? "Evet, Sil" : "Onayla") {
                        let permanent = viewModel.allowPermanentDelete
                        viewModel.allowPermanentDelete = false
                        viewModel.actions.onApprove?(req.id, permanent)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(req.isDestructive ? .red : .accentColor)
                    .controlSize(.regular)
                }
            }
        }
    }

    @ViewBuilder
    private func longCardView(title: String, markdown: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(title, systemImage: "sparkles")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.cyan)
                Spacer()
                Button("Kopyala") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(markdown, forType: .string)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("Kapat") {
                    viewModel.actions.onDismiss?()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            ScrollView {
                Text(localizedMarkdown(markdown))
                    .font(.system(size: 13))
                    .foregroundStyle(.white)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 260)
        }
    }

    private func localizedMarkdown(_ raw: String) -> AttributedString {
        if let attr = try? AttributedString(markdown: raw, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
            return attr
        }
        return AttributedString(raw)
    }
}

/// Window 2 of the Two-Window HUD:
/// `.nonactivatingPanel` NSPanel that NEVER steals keyboard focus from the active macOS application.
/// - Positioned cleanly below the macOS menu bar & notch/DynaMac at elevated status-bar level so it is ALWAYS visible.
/// - Stays visible as a compact glass status pill in idle mode (configurable) showing live Screen Watch & Mic status.
/// - Smoothly expands into a scrollable interactive card for long Markdown responses, checkpoints, or deletion locks.
/// - Automatically hides only if an external DynaMac client explicitly connects over `/tmp/uprise_hud.sock`.
@MainActor
public final class FloatingStatusPanel: NSPanel {
    private let viewModel = FloatingHUDViewModel()
    private let hostingView: NSHostingView<FloatingHUDContentView>
    private let mapper = CoordinateMapper()
    private var autoHideTask: Task<Void, Never>?
    private var lastShouldShowLocally: Bool = true
    private var lastAppliedSize: CGSize = .zero

    public init(actions: FloatingHUDActions = FloatingHUDActions()) {
        self.viewModel.actions = actions
        let contentView = FloatingHUDContentView(viewModel: viewModel)
        self.hostingView = NSHostingView(rootView: contentView)

        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 40),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        // Elevate cleanly above normal app windows and menu-bar overlays without blocking full-screen alerts.
        self.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 1)
        self.isFloatingPanel = true
        self.hidesOnDeactivate = false
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.ignoresMouseEvents = false
        self.isMovableByWindowBackground = true
        self.isReleasedWhenClosed = false
        self.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle
        ]

        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        hostingView.autoresizingMask = [.width, .height]
        hostingView.frame = NSRect(origin: .zero, size: CGSize(width: 320, height: 40))
        self.contentView = hostingView
    }

    public override var canBecomeKey: Bool { false }
    public override var canBecomeMain: Bool { false }

    public var cgWindowID: CGWindowID {
        CGWindowID(windowNumber)
    }

    public func setActions(_ actions: FloatingHUDActions) {
        viewModel.actions = actions
    }

    /// Lightweight 12 Hz equalizer-only update that NEVER triggers window resizing, display queries, or IPC.
    public func updateListeningLevel(_ level: Float) {
        guard case .listening = viewModel.state else { return }
        if abs(viewModel.liveAudioLevel - level) >= 0.015 {
            viewModel.liveAudioLevel = level
        }
    }

    /// Updates ambient telemetry (screen watch dot, live transcript, always-visible preference) without frame jitter.
    public func updateTelemetry(_ telemetry: FloatingHUDTelemetry) {
        guard viewModel.telemetry != telemetry else { return }
        let visibilityChanged = (viewModel.telemetry.alwaysShowIdlePill != telemetry.alwaysShowIdlePill)
        viewModel.telemetry = telemetry
        if visibilityChanged || (viewModel.state == .idle && telemetry.alwaysShowIdlePill && !isVisible) {
            apply(state: viewModel.state, shouldShowLocally: lastShouldShowLocally)
        }
    }

    /// Updates HUD state and respects DynaMac takeover (`shouldShowLocally == false` automatically hides panel).
    /// Uses fixed discrete frame geometries per mode so text streaming & status changes NEVER shake or flicker the window.
    public func apply(state: UpriseHUDState, shouldShowLocally: Bool) {
        autoHideTask?.cancel()
        lastShouldShowLocally = shouldShowLocally

        if case .listening(let lvl) = state {
            viewModel.liveAudioLevel = lvl
        }
        if viewModel.state != state {
            viewModel.state = state
        }

        guard shouldShowLocally else {
            lastAppliedSize = .zero
            orderOut(nil)
            return
        }

        if case .idle = state, !viewModel.telemetry.alwaysShowIdlePill {
            lastAppliedSize = .zero
            orderOut(nil)
            return
        }

        let expanded = state.requiresExpandedInteractiveCard
        switch state {
        case .idle, .listening:
            self.ignoresMouseEvents = false
        case .projectProgress:
            self.ignoresMouseEvents = true
        case .shortStatus:
            self.ignoresMouseEvents = !expanded
        case .longNote, .awaitingApproval, .paused:
            self.ignoresMouseEvents = false
        }

        // Fixed stable sizes per mode — prevents overlapping CoreAnimation resize jitter when text streams!
        let targetSize: CGSize
        switch state {
        case .idle:
            targetSize = CGSize(width: 320, height: 38)
        case .listening:
            targetSize = CGSize(width: 440, height: 42)
        case .shortStatus where !expanded:
            targetSize = CGSize(width: 440, height: 40)
        case .projectProgress:
            targetSize = CGSize(width: 460, height: 42)
        case .awaitingApproval(let req):
            let extraTargetHeight = CGFloat(min(req.destructiveTargets.count, 4) * 34)
            targetSize = CGSize(width: 520, height: min(390, 240 + extraTargetHeight))
        case .paused:
            targetSize = CGSize(width: 500, height: 240)
        case .longNote, .shortStatus:
            targetSize = CGSize(width: 560, height: 340)
        }

        if !isVisible {
            let targetFrame = computeTopCenterFrame(for: targetSize)
            setFrame(targetFrame, display: true)
            lastAppliedSize = targetSize
            alphaValue = 1.0
            orderFrontRegardless()
        } else {
            let sizeChanged = abs(lastAppliedSize.width - targetSize.width) > 1
                || abs(lastAppliedSize.height - targetSize.height) > 1
            if sizeChanged {
                let targetFrame = computeTopCenterFrame(for: targetSize)
                lastAppliedSize = targetSize
                // hostingView has autoresizingMask = [.width, .height], so never mutate hostingView.frame out of sync!
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.18
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    self.animator().setFrame(targetFrame, display: true)
                }
            }
        }

        // Return ephemeral short status pills gracefully to idle pill after 6 seconds (never auto-hide cards/approvals/pauses).
        if case .shortStatus(let text) = state, !expanded, !text.hasSuffix("...") {
            autoHideTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(6))
                guard let self, !Task.isCancelled else { return }
                if case .shortStatus(let current) = self.viewModel.state, current == text {
                    self.apply(state: .idle, shouldShowLocally: self.lastShouldShowLocally)
                }
            }
        }
    }

    private func computeTopCenterFrame(for size: CGSize) -> NSRect {
        let displays = mapper.activeDisplays()
        let primary = mapper.resolveDisplay(displayID: nil, in: displays)
        let primaryHeight = mapper.primaryDisplayHeight(in: displays)

        // Place clearly below the macOS menu bar, MacBook notch, and DynaMac notch area (56pt+ top clearance).
        let topMargin: CGFloat = max(56.0, primary.safeTopInset + 20.0)
        let cgOriginX = primary.bounds.origin.x + (primary.bounds.width - size.width) * 0.5
        let cgOriginY = primary.bounds.origin.y + topMargin
        let cgRect = CGRect(x: cgOriginX, y: cgOriginY, width: size.width, height: size.height)
        return mapper.globalRectToAppKit(cgRect, primaryDisplayHeight: primaryHeight)
    }
}
