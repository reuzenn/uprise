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
                let gate = SafetyGate(profile: .normal, headlessFailClosed: true)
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
        coordinator.setOpenSettingsHandler { [weak self] in
            self?.showSettingsWindow()
        }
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
                .frame(minWidth: 680, minHeight: 540)
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 560),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Uprise — Antigravity Bağlantısı ve İzin Sihirbazı"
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

    func applicationWillTerminate(_ notification: Notification) {
        UpriseAppRuntime.shared.coordinator.shutdownSynchronously()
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
                Text(backendBadgeTitle)
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.mint.opacity(0.2), in: Capsule())
                    .foregroundStyle(.mint)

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
                TextField("Konuşun (Sağ Option) veya komut yazın...", text: $commandText)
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

            if !coordinator.liveVoiceTranscript.isEmpty {
                Text("🎙️ Canlı: \(coordinator.liveVoiceTranscript)")
                    .font(.caption.bold())
                    .foregroundStyle(.cyan)
                    .lineLimit(3)
            } else if !coordinator.lastRecognizedTranscript.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text("🗣️ Son algılanan söz:")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text("\"\(coordinator.lastRecognizedTranscript)\"")
                        .font(.caption)
                        .textSelection(.enabled)
                        .lineLimit(3)
                }
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.cyan.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
            }

            HStack(spacing: 8) {
                Image(systemName: coordinator.liveMicLevel > 0.08 ? "waveform" : "mic")
                    .font(.caption)
                    .foregroundStyle(coordinator.liveMicLevel > 0.08 ? .cyan : .secondary)
                ProgressView(value: Double(coordinator.liveMicLevel), total: 1.0)
                    .tint(.cyan)
                Toggle("Sadece Test", isOn: $coordinator.voiceTestOnlyMode)
                    .toggleStyle(.checkbox)
                    .font(.caption2)
                    .help("Açıkken söylediklerinizi yalnızca ekrana yazar, Antigravity'ye göndermez")
            }

            Text("Ses: \(coordinator.micDiagnosticStatus)")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(2)

            Picker("Motor", selection: $coordinator.aiBackendMode) {
                ForEach(AIBackendMode.allCases, id: \.self) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.menu)

            if coordinator.aiBackendMode == .antigravityPro {
                Picker("Model", selection: $coordinator.antigravityModelName) {
                    ForEach(AntigravityBridgeClient.presetModels, id: \.self) { model in
                        Text(model).tag(model)
                    }
                }
                .pickerStyle(.menu)
            }

            Picker("Profil", selection: $coordinator.executionProfile) {
                ForEach(ExecutionProfile.allCases, id: \.self) { profile in
                    Text(profile.rawValue).tag(profile)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            HStack(spacing: 8) {
                if coordinator.voiceInputMode == .toggle {
                    Button {
                        coordinator.toggleMicrophone()
                    } label: {
                        Label(
                            coordinator.isToggleMicListening ? "Dinlemeyi Bitir & Gönder" : "Sesli Dinle",
                            systemImage: coordinator.isToggleMicListening ? "mic.fill" : "mic"
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(coordinator.isToggleMicListening ? .cyan : .accentColor)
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

            HStack(spacing: 8) {
                Button {
                    Task { await coordinator.toggleScreenWatching() }
                } label: {
                    Label(
                        coordinator.isScreenWatching ? "Ekran İzleniyor" : "Ekranı İzle",
                        systemImage: coordinator.isScreenWatching ? "eye.fill" : "eye.slash"
                    )
                }
                .buttonStyle(.borderedProminent)
                .tint(coordinator.isScreenWatching ? .green : .gray)

                Button {
                    coordinator.runVisualHUDAndOverlayTest()
                } label: {
                    Label("HUD Test", systemImage: "rectangle.inset.filled.and.person.filled")
                }
                .buttonStyle(.bordered)
            }

            Text("Ekran: \(coordinator.lastScreenSummary)")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)

            Divider()

            HStack(spacing: 10) {
                permissionDot(granted: coordinator.permissionManager.status.screenRecording, title: "Ekran")
                permissionDot(granted: coordinator.permissionManager.status.accessibility, title: "Erişilebilirlik")
                permissionDot(granted: coordinator.permissionManager.status.microphone, title: "Mikrofon")
                permissionDot(granted: coordinator.permissionManager.status.speechRecognition, title: "Konuşma")
                Spacer()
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
        .frame(width: 370)
    }

    private var backendBadgeTitle: String {
        switch coordinator.aiBackendMode {
        case .antigravityPro: return "PRO"
        case .antigravityAppRelay: return "APP/IDE"
        case .geminiLiveAPI: return "LIVE API"
        }
    }

    private func runCommand() {
        let cmd = commandText
        commandText = ""
        coordinator.submitTextCommand(cmd)
    }

    private func permissionDot(granted: Bool, title: String) -> some View {
        HStack(spacing: 3) {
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
    @State private var antigravityActionMessage: String = ""
    @State private var mcpActionMessage: String = ""
    @State private var snippetCopied: Bool = false

    var body: some View {
        TabView {
            antigravityTab
                .tabItem { Label("Antigravity Pro", systemImage: "bolt.shield") }

            permissionsTab
                .tabItem { Label("İzin Sihirbazı", systemImage: "checkmark.shield") }

            generalTab
                .tabItem { Label("Ses & Güvenlik", systemImage: "slider.horizontal.3") }

            mcpTab
                .tabItem { Label("MCP & DynaMac", systemImage: "puzzlepiece.extension") }

            optionalGeminiAPITab
                .tabItem { Label("Gemini Live (Opsiyonel)", systemImage: "network") }
        }
        .padding(18)
        .onAppear {
            if let existing = coordinator.secretStore.readGeminiAPIKey(), !existing.isEmpty {
                apiKeyStatus = "Opsiyonel anahtar kayıtlı."
            } else {
                apiKeyStatus = "Boş — Antigravity Pro modunda API anahtarı gerekmez."
            }
        }
    }

    private var antigravityTab: some View {
        Form {
            Section("Bağlantı Modu (API Anahtarı Gerekmez)") {
                Picker("Çalışma Motoru", selection: $coordinator.aiBackendMode) {
                    ForEach(AIBackendMode.allCases, id: \.self) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }

                if coordinator.aiBackendMode == .antigravityPro {
                    Text("Cihazınızdaki oturum açılmış Antigravity Pro hesabınızı (`~/.gemini/bin/agy`) doğrudan kullanır. Sesiniz Apple cihaz-içi konuşma tanıma ile metne çevrilir, API key veya Gemini Live gerekmez.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Picker("Aktif Model", selection: $coordinator.antigravityModelName) {
                        ForEach(AntigravityBridgeClient.presetModels, id: \.self) { m in
                            Text(m).tag(m)
                        }
                    }

                    Text("Hız ipucu: Günlük hızlı ekran kontrolü için Gemini Helium (Low/Medium) ~1-2 sn yanıt verir; Gemini Neon (XHigh) ağır kodlama/planlama içindir ve daha uzun düşünür.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)

                    Toggle("Opsiyonel: Kısa komutlarda seçili model yerine Gemini Helium (Low) kullan", isOn: $coordinator.fastModelForQuickTasks)

                    Button("Yeni Antigravity Sohbeti Başlat") {
                        coordinator.resetAntigravityConversation()
                    }
                } else if coordinator.aiBackendMode == .antigravityAppRelay {
                    Picker("Hedef Uygulama", selection: $coordinator.desktopRelayTarget) {
                        ForEach(AntigravityDesktopTarget.allCases, id: \.self) { target in
                            Text(target.rawValue).tag(target)
                        }
                    }
                    Text("Sadece sesinizi dinler, cihaz içi metne çevirir ve seçili Antigravity veya Antigravity IDE penceresine doğrudan yapıştırıp gönderir.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Yerel Antigravity Durumu") {
                statusRow(
                    title: "Antigravity CLI (Pro Oturum)",
                    ok: coordinator.localAntigravityStatus.cliPath != nil,
                    detail: coordinator.localAntigravityStatus.cliPath ?? "Bulunamadı (~/.gemini/bin/agy)"
                )
                statusRow(
                    title: "Antigravity.app",
                    ok: coordinator.localAntigravityStatus.hasAntigravityApp,
                    detail: coordinator.localAntigravityStatus.hasAntigravityApp ? "Kurulu (/Applications/Antigravity.app)" : "Kurulu değil"
                )
                statusRow(
                    title: "Antigravity IDE.app",
                    ok: coordinator.localAntigravityStatus.hasAntigravityIDE,
                    detail: coordinator.localAntigravityStatus.hasAntigravityIDE ? "Kurulu (/Applications/Antigravity IDE.app)" : "Kurulu değil"
                )
                statusRow(
                    title: "Uprise MCP Köprüsü",
                    ok: coordinator.localAntigravityStatus.isUpriseMCPRegistered,
                    detail: coordinator.localAntigravityStatus.isUpriseMCPRegistered
                        ? "Antigravity'ye bağlı (ekran, tıklama, zoom_region aktif)"
                        : "Henüz bağlı değil — tek tıkla bağlayın"
                )

                HStack {
                    Button(coordinator.localAntigravityStatus.isUpriseMCPRegistered ? "MCP Bağlantısını Yenile" : "Uprise'ı Antigravity MCP Olarak Bağla") {
                        Task {
                            antigravityActionMessage = await coordinator.registerUpriseMCPInAntigravity()
                        }
                    }
                    .buttonStyle(.borderedProminent)

                    Button("Durumu Yenile") {
                        Task { await coordinator.refreshPermissionsAndServices() }
                    }
                    .buttonStyle(.bordered)
                }

                if !antigravityActionMessage.isEmpty {
                    Text(antigravityActionMessage)
                        .font(.caption)
                        .foregroundStyle(.mint)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func statusRow(title: String, ok: Bool, detail: String) -> some View {
        HStack {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.circle")
                .foregroundStyle(ok ? .green : .orange)
            Text(title).font(.subheadline.bold())
            Spacer()
            Text(detail).font(.caption).foregroundStyle(.secondary)
        }
    }

    private var permissionsTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("macOS TCC İzin Sihirbazı")
                .font(.title3.bold())
            Text("Cihaz-içi ses dinleme ve Antigravity'ye bağlı ekran kontrolü için aşağıdaki izinleri açın. API anahtarı gerekmez.")
                .font(.callout)
                .foregroundStyle(.secondary)

            permissionRow(
                title: "Mikrofon (Ses Girişi)",
                detail: "Sesli komutlarınızı yerel olarak dinlemek için gereklidir (TTS/sesli konuşma yoktur).",
                granted: coordinator.permissionManager.status.microphone
            ) {
                Task { await coordinator.permissionManager.requestMicrophonePermission() }
            }

            permissionRow(
                title: "Konuşma Tanıma (Apple Cihaz-İçi STT)",
                detail: "Sesinizi API anahtarı olmadan doğrudan macOS üzerinde metne çevirir.",
                granted: coordinator.permissionManager.status.speechRecognition
            ) {
                Task { await coordinator.permissionManager.requestSpeechRecognitionPermission() }
            }

            permissionRow(
                title: "Ekran Kaydı (ScreenCaptureKit)",
                detail: "Antigravity'ye canlı ekran karesi ve 1:1 Retina zoom_region sağlamak için gereklidir.",
                granted: coordinator.permissionManager.status.screenRecording
            ) {
                coordinator.permissionManager.requestScreenRecordingPermission()
            }

            permissionRow(
                title: "Erişilebilirlik (AXUIElement & CGEventTap)",
                detail: "Sağ Option Bas-Konuş, Çift Esc Kill Switch ve uygulama kontrolü için gereklidir.",
                granted: coordinator.permissionManager.status.accessibility
            ) {
                coordinator.permissionManager.requestAccessibilityPermission()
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
        .padding(9)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
    }

    private var generalTab: some View {
        Form {
            Section("Ses Dinleme (Sesli Yanıt / TTS Kapalı)") {
                Picker("Mikrofon Modu", selection: $coordinator.voiceInputMode) {
                    ForEach(VoiceInputMode.allCases, id: \.self) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                Picker("Konuşma Dili", selection: $coordinator.speechLocale) {
                    ForEach(SpeechLocaleOption.allCases, id: \.self) { locale in
                        Text(locale.displayName).tag(locale)
                    }
                }
                Text("Otomatik VAD modunda macOS'ta müzik/medya çalındığı CoreAudio üzerinden algılanırsa VAD otomatik bastırılır ve yalnızca Sağ Option Bas-Konuş kabul edilir.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Çalışma Profili ve Güvenlik") {
                Picker("Güvenlik Modu", selection: $coordinator.executionProfile) {
                    ForEach(ExecutionProfile.allCases, id: \.self) { profile in
                        Text(profile.rawValue).tag(profile)
                    }
                }
                Text("Kırılmaz Swift Silme Kilidi (Kabuk, Finder GUI, MCP) Turbo Modda dahi ASLA devre dışı bırakılamaz. Varsayılan silme macOS Çöp Kutusu / ~/.uprise/quarantine kullanır.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("HUD ve Canlı Ekran İzleme") {
                Toggle("Üst HUD Hapını Ekranda Her Zaman Göster", isOn: $coordinator.keepHUDAlwaysVisible)
                Toggle("Açılışta Ekranı Otomatik İzle (1 FPS, vImage %0.5)", isOn: $coordinator.autoWatchScreen)
                HStack {
                    Button(coordinator.isScreenWatching ? "Ekran İzlemeyi Durdur" : "Ekran İzlemeyi Başlat") {
                        Task { await coordinator.toggleScreenWatching() }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(coordinator.isScreenWatching ? .green : .accentColor)

                    Button("HUD & Çizim Katmanını Test Et") {
                        coordinator.runVisualHUDAndOverlayTest()
                    }
                    .buttonStyle(.bordered)
                }
                Text("Canlı Akış: \(coordinator.lastScreenSummary)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("İmleç ve Proje Dizini") {
                HStack {
                    Text("Bézier İmleç Hızı (\(String(format: "%.2fx", coordinator.cursorSpeed)))")
                    Slider(value: $coordinator.cursorSpeed, in: 0.5...2.5, step: 0.1)
                }
                TextField("Varsayılan Çalışma Dizini (opsiyonel)", text: $coordinator.workspacePath)
            }
        }
        .formStyle(.grouped)
    }

    private var mcpTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Güvenilir Harici MCP Kataloğu (Hot-Reload)")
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

                Text("Manuel Antigravity MCP Parçası (~/.gemini/config/mcp_config.json)")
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

    private var optionalGeminiAPITab: some View {
        Form {
            Section("İsteğe Bağlı: Doğrudan Gemini Live WebSocket API") {
                Text("Antigravity Pro hesabınızla kullanırken bu sekme GEREKLİ DEĞİLDİR — boş bırakabilirsiniz. Yalnızca doğrudan Gemini Live WebSocket API kullanmak isterseniz anahtar ekleyin.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                SecureField("GEMINI_API_KEY (opsiyonel)...", text: $apiKeyInput)
                HStack {
                    Button("Keychain'e Kaydet") {
                        if coordinator.secretStore.saveGeminiAPIKey(apiKeyInput) {
                            apiKeyStatus = "Keychain'e kaydedildi."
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
}
