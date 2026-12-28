import AppKit
import Foundation
import SwiftUI
#if canImport(AgentCore)
import AgentCore
#endif
#if canImport(Backends)
import Backends
#endif
#if canImport(CoreCapture)
import CoreCapture
#endif
#if canImport(CoreControl)
import CoreControl
#endif
#if canImport(Presentation)
import Presentation
#endif

/// Native entrypoint supporting BOTH:
/// 1. Headless `--mcp-stdio` JSON-RPC 2.0 MCP Server mode (for Antigravity IDE / CLI integration).
/// 2. Native macOS MenuBarExtra + Settings + Two-Window HUD desktop application.
@main
struct UpriseMain {
    static func main() {
        if CommandLine.arguments.contains("--mcp-stdio") {
            Task.detached(priority: .userInitiated) {
                let ks = KillSwitchTap()
                let streamer = ScreenStreamer()
                let zoomer = RegionZoomer(screenStreamer: streamer)
                let gate = SafetyGate(profile: .normal)
                let synth = InputSynthesizer(killSwitch: ks, tokenVerifier: gate)
                let ax = AccessibilityInspector()
                let nav = SystemNavigator(inputSynthesizer: synth)
                let bridge = HUDStateBridge()
                let server = AntigravityMCPServer(
                    screenStreamer: streamer,
                    regionZoomer: zoomer,
                    inputSynthesizer: synth,
                    accessibilityInspector: ax,
                    systemNavigator: nav,
                    safetyGate: gate,
                    hudBridge: bridge
                )
                await server.runStdioLoop()
                exit(0)
            }
            dispatchMain()
        }

        UpriseDesktopApp.main()
    }
}

@MainActor
private final class UpriseAppRuntime {
    static let shared = UpriseAppRuntime()

    let coordinator = SessionCoordinator()
    private var settingsWindow: NSWindow?

    func launchBootstrapAndWizard() {
        Task { @MainActor in
            await coordinator.bootstrap()
            if coordinator.needsInitialSetup {
                showSettingsWindow()
            }
        }
    }

    func showSettingsWindow() {
        if let existing = settingsWindow {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let hosting = NSHostingView(
            rootView: UpriseSettingsView(coordinator: coordinator)
                .frame(minWidth: 660, minHeight: 520)
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 540),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Uprise Ayarları ve İzin Sihirbazı"
        window.contentView = hosting
        window.center()
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.settingsWindow = window
    }
}

@MainActor
private final class UpriseAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        UpriseAppRuntime.shared.launchBootstrapAndWizard()
    }
}

struct UpriseDesktopApp: App {
    @NSApplicationDelegateAdaptor(UpriseAppDelegate.self) private var appDelegate
    @ObservedObject private var coordinator = UpriseAppRuntime.shared.coordinator

    var body: some Scene {
        MenuBarExtra {
            UpriseMenuBarView(coordinator: coordinator) {
                UpriseAppRuntime.shared.showSettingsWindow()
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: coordinator.isTaskRunning ? "sparkle.magnifyingglass" : "sparkles")
                if coordinator.isTaskRunning {
                    Text("Uprise")
                }
            }
        }
        .menuBarExtraStyle(.window)
    }
}

// MARK: - Menu Bar Popover

private struct UpriseMenuBarView: View {
    @ObservedObject var coordinator: SessionCoordinator
    let openSettingsWindow: () -> Void
    @State private var commandText: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Uprise", systemImage: "sparkles")
                    .font(.headline)
                Spacer()
                Text(coordinator.executionProfile == .turbo ? "TURBO" : "NORMAL")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        (coordinator.executionProfile == .turbo ? Color.orange : Color.blue).opacity(0.2),
                        in: Capsule()
                    )
                    .foregroundStyle(coordinator.executionProfile == .turbo ? .orange : .blue)
            }

            HStack(spacing: 6) {
                TextField("Komut yazın (örn. Safari'de müzik aç)...", text: $commandText)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        runCommand()
                    }
                Button {
                    runCommand()
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 18))
                }
                .buttonStyle(.plain)
                .disabled(commandText.trimmingCharacters(in: .whitespaces).isEmpty)
            }

            HStack(spacing: 8) {
                Picker("Profil", selection: $coordinator.executionProfile) {
                    ForEach(ExecutionProfile.allCases, id: \.self) { profile in
                        Text(profile.rawValue).tag(profile)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            HStack(spacing: 8) {
                if coordinator.voiceInputMode == .toggle {
                    Button {
                        coordinator.toggleMicrophone()
                    } label: {
                        Label(
                            coordinator.isToggleMicListening ? "Mikrofonu Kapat" : "Mikrofonu Aç",
                            systemImage: coordinator.isToggleMicListening ? "mic.fill" : "mic"
                        )
                    }
                    .buttonStyle(.bordered)
                } else {
                    Label(coordinator.voiceInputMode.rawValue, systemImage: "mic.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if coordinator.isTaskRunning {
                    Button(role: .destructive) {
                        coordinator.emergencyStop()
                    } label: {
                        Label("Durdur (2x Esc)", systemImage: "stop.circle.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                } else if coordinator.hasPausedProject {
                    Button {
                        coordinator.resumePausedProject()
                    } label: {
                        Label("Devam Et", systemImage: "play.circle.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                }
            }

            if coordinator.isVADSuppressedByMedia {
                Label("Medya çalınıyor — VAD bastırıldı (yalnızca Bas-Konuş aktif)", systemImage: "music.note")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }

            Divider()

            HStack {
                permissionDot(granted: coordinator.permissionManager.status.screenRecording, title: "Ekran")
                permissionDot(granted: coordinator.permissionManager.status.accessibility, title: "Erişilebilirlik")
                permissionDot(granted: coordinator.permissionManager.status.microphone, title: "Mikrofon")
                Spacer()
                if coordinator.isDynaMacConnected {
                    Text("DynaMac Aktif")
                        .font(.caption2)
                        .foregroundStyle(.mint)
                }
            }

            Text("Durum: \(coordinator.lastStatusSummary)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)

            Divider()

            HStack {
                Button("Ayarlar ve İzinler...") {
                    openSettingsWindow()
                }
                Spacer()
                Button("Çıkış") {
                    Task {
                        await coordinator.shutdown()
                        NSApp.terminate(nil)
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 340)
    }

    private func runCommand() {
        let cmd = commandText
        commandText = ""
        coordinator.submitTextCommand(cmd)
    }

    private func permissionDot(granted: Bool, title: String) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(granted ? Color.green : Color.red)
                .frame(width: 7, height: 7)
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Settings & Permission Wizard

private struct UpriseSettingsView: View {
    @ObservedObject var coordinator: SessionCoordinator
    @State private var apiKeyInput: String = ""
    @State private var apiKeyStatus: String = ""
    @State private var mcpActionMessage: String = ""
    @State private var snippetCopied: Bool = false

    var body: some View {
        TabView {
            permissionsTab
                .tabItem { Label("İzin Sihirbazı", systemImage: "checkmark.shield") }

            generalTab
                .tabItem { Label("Genel & Güvenlik", systemImage: "slider.horizontal.3") }

            geminiTab
                .tabItem { Label("Gemini Live", systemImage: "network") }

            mcpTab
                .tabItem { Label("MCP & DynaMac", systemImage: "puzzlepiece.extension") }
        }
        .padding(18)
        .onAppear {
            if let existing = coordinator.secretStore.readGeminiAPIKey(), !existing.isEmpty {
                apiKeyStatus = "Anahtar hazır (Keychain veya GEMINI_API_KEY ortam değişkeni)."
            } else {
                apiKeyStatus = "Henüz GEMINI_API_KEY tanımlanmadı."
            }
        }
    }

    private var permissionsTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("macOS TCC İzin Sihirbazı")
                .font(.title3.bold())
            Text("Uprise'ın ekranı canlı görebilmesi, insan gibi imleç/klavye kontrolü yapabilmesi ve mikrofonunuzu dinleyebilmesi için aşağıdaki 3 iznin açık olması gerekir. Sabit yerel imza (Uprise Local Dev) sayesinde yeni derlemelerde izinler sıfırlanmaz.")
                .font(.callout)
                .foregroundStyle(.secondary)

            permissionRow(
                title: "Ekran Kaydı (ScreenCaptureKit)",
                detail: "Canlı ekran akışı, 1:1 Retina zoom_region ve kendini/DynaMac'i gizleme için gereklidir.",
                granted: coordinator.permissionManager.status.screenRecording
            ) {
                coordinator.permissionManager.requestScreenRecordingPermission()
            }

            permissionRow(
                title: "Erişilebilirlik (AXUIElement & CGEventTap)",
                detail: "İmleç/klavye sentezi, UI ağacı taraması ve 1 ms Çift Esc Kill Switch için gereklidir.",
                granted: coordinator.permissionManager.status.accessibility
            ) {
                coordinator.permissionManager.requestAccessibilityPermission()
            }

            permissionRow(
                title: "Mikrofon (16 kHz Mono PCM)",
                detail: "Tek yönlü sesli komut girişi içindir (Uprise sesli konuşma/TTS üretmez).",
                granted: coordinator.permissionManager.status.microphone
            ) {
                Task { await coordinator.permissionManager.requestMicrophonePermission() }
            }

            Spacer()

            HStack {
                Button("İzinleri Yeniden Denetle") {
                    Task { await coordinator.refreshPermissionsAndServices() }
                }
                .buttonStyle(.borderedProminent)
                Spacer()
                Text(coordinator.permissionManager.status.allGranted ? "Tüm izinler hazır." : "Eksik izinler var.")
                    .font(.callout)
                    .foregroundStyle(coordinator.permissionManager.status.allGranted ? .green : .orange)
            }
        }
    }

    private func permissionRow(title: String, detail: String, granted: Bool, action: @escaping () -> Void) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .font(.title2)
                .foregroundStyle(granted ? .green : .orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button(granted ? "Ayarlar" : "İzin Ver") {
                action()
            }
            .buttonStyle(.bordered)
        }
        .padding(10)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
    }

    private var generalTab: some View {
        Form {
            Section("Çalışma Profili") {
                Picker("Güvenlik Modu", selection: $coordinator.executionProfile) {
                    ForEach(ExecutionProfile.allCases, id: \.self) { profile in
                        Text(profile.rawValue).tag(profile)
                    }
                }
                Text("Kırılmaz Swift Silme Kilidi (Kabuk, Finder GUI, MCP) Turbo Modda dahi ASLA devre dışı bırakılamaz. Varsayılan silme macOS Çöp Kutusu / ~/.uprise/quarantine kullanır.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Ses Girişi (Sesli Yanıt / TTS Kapalı)") {
                Picker("Mikrofon Modu", selection: $coordinator.voiceInputMode) {
                    ForEach(VoiceInputMode.allCases, id: \.self) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                Text("Otomatik VAD modunda macOS'ta müzik/medya çalındığı CoreAudio üzerinden algılanırsa VAD otomatik bastırılır ve yalnızca Sağ Option Bas-Konuş kabul edilir.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("İmleç ve Proje Dizini") {
                HStack {
                    Text("Bézier İmleç Hızı (\(String(format: "%.2fx", coordinator.cursorSpeed)))")
                    Slider(value: $coordinator.cursorSpeed, in: 0.5...2.5, step: 0.1)
                }
                TextField("Varsayılan Proje Dizini (boş ise ~/.uprise/plans/)", text: $coordinator.workspacePath)
            }
        }
        .formStyle(.grouped)
    }

    private var geminiTab: some View {
        Form {
            Section("API Anahtarı (macOS Keychain)") {
                SecureField("GEMINI_API_KEY girin...", text: $apiKeyInput)
                HStack {
                    Button("Keychain'e Kaydet") {
                        if coordinator.secretStore.saveGeminiAPIKey(apiKeyInput) {
                            apiKeyStatus = "Keychain'e güvenle kaydedildi."
                            apiKeyInput = ""
                        } else {
                            apiKeyStatus = "Keychain kaydı başarısız oldu."
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(apiKeyInput.trimmingCharacters(in: .whitespaces).isEmpty)

                    Text(apiKeyStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Gemini Live Model ve Uç Nokta (Yalnızca TEXT Modu)") {
                Picker("Hazır Modeller", selection: $coordinator.modelName) {
                    ForEach(BackendConfiguration.presetModels, id: \.self) { model in
                        Text(model).tag(model)
                    }
                }
                TextField("Özel Model Adı", text: $coordinator.modelName)
                TextField("Özel WebSocket Uç Noktası (opsiyonel)", text: $coordinator.customWebSocketEndpoint)
            }
        }
        .formStyle(.grouped)
    }

    private var mcpTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Güvenilir MCP Kataloğu (Hot-Reload)")
                    .font(.headline)

                ForEach(coordinator.trustedCatalog) { entry in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.name).font(.subheadline.bold())
                            Text(entry.description).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Kur & Bağla") {
                            Task {
                                mcpActionMessage = await coordinator.ensureTrustedMCPServer(id: entry.id)
                            }
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding(8)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
                }

                if !mcpActionMessage.isEmpty {
                    Text(mcpActionMessage)
                        .font(.caption)
                        .foregroundStyle(.cyan)
                }

                Divider()

                Text("Antigravity IDE / CLI MCP Yapılandırması (~/.gemini/config/mcp_config.json)")
                    .font(.headline)

                Text(coordinator.antigravityConfigSnippet())
                    .font(.system(size: 11.5, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))

                HStack {
                    Button(snippetCopied ? "Kopyalandı!" : "Yapılandırmayı Kopyala") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(coordinator.antigravityConfigSnippet(), forType: .string)
                        snippetCopied = true
                    }
                    .buttonStyle(.borderedProminent)

                    Spacer()

                    Text("DynaMac IPC: \(HUDStateBridge.defaultSocketPath) (\(coordinator.isDynaMacConnected ? "Bağlı" : "Yerel HUD Aktif"))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}
