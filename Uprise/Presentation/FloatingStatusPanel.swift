import AppKit
import CoreGraphics
import Foundation
import SwiftUI
#if canImport(CoreControl)
import CoreControl
#endif

/// Callbacks triggered when the user clicks buttons inside the expanded interactive FloatingStatusPanel card.
public struct FloatingHUDActions: Sendable {
    public var onApprove: (@Sendable (_ requestID: String, _ permanentDelete: Bool) -> Void)?
    public var onDeny: (@Sendable (_ requestID: String) -> Void)?
    public var onResumePaused: (@Sendable () -> Void)?
    public var onDismiss: (@Sendable () -> Void)?

    public init(
        onApprove: (@Sendable (_ requestID: String, _ permanentDelete: Bool) -> Void)? = nil,
        onDeny: (@Sendable (_ requestID: String) -> Void)? = nil,
        onResumePaused: (@Sendable () -> Void)? = nil,
        onDismiss: (@Sendable () -> Void)? = nil
    ) {
        self.onApprove = onApprove
        self.onDeny = onDeny
        self.onResumePaused = onResumePaused
        self.onDismiss = onDismiss
    }
}

@MainActor
private final class FloatingHUDViewModel: ObservableObject {
    @Published var state: UpriseHUDState = .idle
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
                    .strokeBorder(borderColor, lineWidth: 1.0)
            )

            contentBody
                .padding(.horizontal, viewModel.state.requiresExpandedInteractiveCard ? 16 : 14)
                .padding(.vertical, viewModel.state.requiresExpandedInteractiveCard ? 14 : 9)
        }
        .shadow(color: .black.opacity(0.28), radius: 16, y: 6)
    }

    private var borderColor: Color {
        switch viewModel.state {
        case .awaitingApproval(let req) where req.isDestructive:
            return Color.red.opacity(0.65)
        case .paused:
            return Color.orange.opacity(0.60)
        case .listening:
            return Color.cyan.opacity(0.60)
        default:
            return Color.white.opacity(0.18)
        }
    }

    @ViewBuilder
    private var contentBody: some View {
        switch viewModel.state {
        case .idle:
            EmptyView()

        case .listening(let level):
            HStack(spacing: 10) {
                Circle()
                    .fill(Color.cyan)
                    .frame(width: 9, height: 9)
                Text("Dinleniyor...")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
                GeometryReader { geo in
                    Capsule()
                        .fill(Color.white.opacity(0.15))
                        .overlay(alignment: .leading) {
                            Capsule()
                                .fill(Color.cyan)
                                .frame(width: max(8, geo.size.width * CGFloat(min(1, max(0.05, level)))))
                        }
                }
                .frame(width: 72, height: 6)
            }

        case .shortStatus(let text):
            if text.count <= 120 && !text.contains("\n") {
                HStack(spacing: 8) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.cyan)
                    Text(text)
                        .font(.system(size: 13, weight: .medium))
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
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.mint.opacity(0.18), in: Capsule())
                Text(label)
                    .font(.system(size: 13, weight: .medium))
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
                        .foregroundStyle(req.isDestructive ? .red : .primary)
                    Spacer()
                }

                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(req.summary)
                            .font(.system(size: 12.5))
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
/// - Compact top-center frosted glass pill (`ignoresMouseEvents = true`) for short status / listening / progress.
/// - Smoothly expands into a scrollable interactive card (`ignoresMouseEvents = false`) for long notes, Markdown,
///   checkpoints, or destructive deletion approval cards.
/// - Automatically hides whenever external DynaMac HUD is connected over `/tmp/uprise_hud.sock`.
@MainActor
public final class FloatingStatusPanel: NSPanel {
    private let viewModel = FloatingHUDViewModel()
    private let hostingView: NSHostingView<FloatingHUDContentView>
    private let mapper = CoordinateMapper()
    private var autoHideTask: Task<Void, Never>?

    public init(actions: FloatingHUDActions = FloatingHUDActions()) {
        self.viewModel.actions = actions
        let contentView = FloatingHUDContentView(viewModel: viewModel)
        self.hostingView = NSHostingView(rootView: contentView)

        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 340, height: 42),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        self.level = .floating
        self.isFloatingPanel = true
        self.hidesOnDeactivate = false
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.ignoresMouseEvents = true
        self.isMovableByWindowBackground = false
        self.isReleasedWhenClosed = false
        self.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .ignoresCycle
        ]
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

    /// Updates HUD state and respects DynaMac takeover (`shouldShowLocally == false` automatically hides panel).
    public func apply(state: UpriseHUDState, shouldShowLocally: Bool) {
        autoHideTask?.cancel()
        viewModel.state = state

        guard shouldShowLocally else {
            orderOut(nil)
            return
        }

        if case .idle = state {
            orderOut(nil)
            return
        }

        let expanded = state.requiresExpandedInteractiveCard
        self.ignoresMouseEvents = !expanded

        let targetSize: CGSize
        switch state {
        case .idle:
            targetSize = CGSize(width: 280, height: 40)
        case .listening:
            targetSize = CGSize(width: 250, height: 40)
        case .shortStatus(let txt) where !expanded:
            let estimatedW = min(520, max(210, CGFloat(txt.count) * 7.6 + 66))
            targetSize = CGSize(width: estimatedW, height: 40)
        case .projectProgress(_, _, let label):
            let estimatedW = min(560, max(280, CGFloat(label.count) * 7.4 + 130))
            targetSize = CGSize(width: estimatedW, height: 42)
        case .awaitingApproval(let req):
            let extraTargetHeight = CGFloat(min(req.destructiveTargets.count, 4) * 34)
            targetSize = CGSize(width: 520, height: min(390, 240 + extraTargetHeight))
        case .paused:
            targetSize = CGSize(width: 500, height: 240)
        case .longNote, .shortStatus:
            targetSize = CGSize(width: 540, height: 320)
        }

        let targetFrame = computeTopCenterFrame(for: targetSize)
        if !isVisible {
            setFrame(targetFrame, display: true)
            alphaValue = 0.0
            orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.20
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                self.animator().alphaValue = 1.0
            }
        } else {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                self.animator().setFrame(targetFrame, display: true)
                self.animator().alphaValue = 1.0
            }
        }

        // Auto-fade ephemeral short statuses after 5 seconds (never auto-hide approvals/pauses/long notes).
        if case .shortStatus(let text) = state, !expanded, !text.hasSuffix("...") {
            autoHideTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(5))
                guard let self, !Task.isCancelled else { return }
                if case .shortStatus(let current) = self.viewModel.state, current == text {
                    self.orderOut(nil)
                }
            }
        }
    }

    private func computeTopCenterFrame(for size: CGSize) -> NSRect {
        let displays = mapper.activeDisplays()
        let primary = mapper.resolveDisplay(displayID: nil, in: displays)
        let primaryHeight = mapper.primaryDisplayHeight(in: displays)

        // Place directly below menu bar / notch safe inset on the primary display using CGDisplayBounds math.
        let topMargin: CGFloat = max(36.0, primary.safeTopInset + 10.0)
        let cgOriginX = primary.bounds.origin.x + (primary.bounds.width - size.width) * 0.5
        let cgOriginY = primary.bounds.origin.y + topMargin
        let cgRect = CGRect(x: cgOriginX, y: cgOriginY, width: size.width, height: size.height)
        return mapper.globalRectToAppKit(cgRect, primaryDisplayHeight: primaryHeight)
    }
}
