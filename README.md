# Uprise — Native macOS Otonom Bilgisayar Kontrol Ajanı

**Uprise**, Apple Silicon macOS (macOS 15+) üzerinde **%100 Native Swift 6** ile inşa edilmiş, canlı ekran kontrol hızını uzun soluklu otonom proje yürütmeyle birleştiren bilgisayar kontrol ajanıdır.

## Mimari Öne Çıkanlar

- **%100 Native macOS Çekirdeği (Swift 6 Strict Concurrency):** `ScreenCaptureKit`, `Accelerate (vImage + vDSP)`, `CoreGraphics`, `AXUIElement`, `AVFoundation`, `CoreAudio`, `IOKit`, `Security (Keychain)` ve `URLSessionWebSocketTask`. Çekirdekte Python, Electron veya Node.js yoktur.
- **Sesli Konuşma / TTS Yok (Sadece Metin + Görsel HUD):** Gemini Live API `responseModalities = ["TEXT"]` ve `NON_BLOCKING` async tool calling ile çalışır. Kısa onaylar odak çalmayan şeffaf üst hapta, uzun yanıtlar kaydırılabilir kartta görünür; tıklama geçiren tam ekran katmanda daire, kutu, ok ve etiket çizebilir.
- **Kendi Kendini Görmeme & DynaMac Hazırlığı:** `SCContentFilter` hem Uprise HUD pencerelerini hem de çalışıyorsa `DynaMac` pencerelerini otomatik dışlar. Durumlar `/tmp/uprise_hud.sock` (AF_UNIX JSON akışı) + `DistributedNotificationCenter` üzerinden yayınlanır; DynaMac bağlıysa yerel `FloatingStatusPanel` otomatik gizlenir.
- **Çoklu Monitör, Retina HiDPI ve Çentik Matematiği:** Tüm koordinatlar `CGDisplayBounds(displayID)` üzerinden 0..1000 normalize uzayda hesaplanır (negatif koordinatlı sol/üst harici monitörler tam destekli).
- **Hibrit Algı:** Standart macOS uygulamaları için `AccessibilityInspector`, Blender/3D/Metal yüzeyler için 1:1 Retina `zoom_region(x, y, w, h)`.
- **İnsan Gibi Kontrol & Türkçe Q:** 120 Hz quadratik Bézier imleç, kısa metinlerde `CGEventKeyboardSetUnicodeString`, uzun/kod metinlerde `NSPasteboard` yedekli `Cmd+V` + geri yükleme, `FocusGuard` odak doğrulaması ve `NSWorkspace` + `mdfind` anlık uygulama/dosya açılışı.
- **1 ms Çift `Esc` Kill Switch + Salt-Okunur Checkpoint + Resume Diff:** Ayrı `CFRunLoop` thread'inde `CGEventTap`. Tek `Esc` uygulamalara geçer; < 350 ms çift `Esc` veya > 50 pt fiziksel fare müdahalesi ajanı < 1 ms içinde durdurur. Proje Modunda salt-okunur `[DURAKLATILDI]` kaydı alır; *"Devam et"* dediğinizde mevcut ekranı kıyaslayıp kullanıcının elle yaptığı adımları tekrar etmez.
- **Hızlı Mod vs. Proje Modu (`uprise_plan.md`):** Kısa 1–10 adımlık işler diskte dosya bırakmadan çalışır; > 10 adım, engel veya harici MCP gereksiniminde otomatik Proje Moduna yükselir. `[TEST EDİLDİ & ONAYLANDI]` statüsü aynı turda taze doğrulama + somut `proof` kanıtı olmadan Swift çekirdeğinde reddedilir.
- **Kırılmaz 3 Kanallı Silme Kilidi (Turbo Modda Bile Aktif):** `DestructiveGuard` Kabuk (`rm`, `rmdir`, `unlink`, `shred`, `find -delete`, `git clean -fd`, `git reset --hard`, `dd`, `mkfs`, `>`), Finder GUI (`Cmd+Backspace`, `Cmd+Option+Backspace`, `Çöpü Boşalt`) ve MCP kanallarını doğrudan Swift çekirdeğinde bloke eder. Varsayılan silme `FileManager.trashItem` / `~/.uprise/quarantine` kullanır; onay tek kullanımlık token ile çalışır.
- **Çift Yönlü MCP:** Hem Antigravity IDE/CLI için `Uprise --mcp-stdio` / `127.0.0.1:47891` JSON-RPC 2.0 MCP sunucusu hem de Blender MCP gibi harici sunucuları hot-reload ile bağlayan `DynamicMCPHost` (`~/.uprise/mcp_servers.json` + `Config/trusted_mcp_catalog.json`).

## Kurulum ve Derleme

```bash
# Testleri çalıştır
swift test

# Release .app paketi oluştur (dist/Uprise.app)
./Scripts/build_app.sh release

# Uygulamayı başlat
open dist/Uprise.app
```

> **TCC İzin Kararlılığı İçin:** Keychain Access → Certificate Assistant → Create a Certificate ile `Uprise Local Dev` (Self Signed Root / Code Signing) sertifikası oluşturduğunuzda `build_app.sh` otomatik olarak bu sabit imzayı kullanır ve her derlemede Ekran Kaydı / Erişilebilirlik izinlerinin sıfırlanmasını engeller.

### API Anahtarı GEREKTİRMEYEN Varsayılan Mod (Antigravity Pro & App/IDE)

Uprise varsayılan olarak cihazınızdaki oturum açılmış **Antigravity Pro (`~/.gemini/bin/agy`)** hesabına veya **Antigravity / Antigravity IDE** uygulamasına doğrudan bağlanır:
- **Cihaz-içi Ses Tanıma:** Apple `SFSpeechRecognizer` (`tr-TR` / `en-US`) ile sesiniz API key olmadan macOS üzerinde metne çevrilir (Sağ `Option` Bas-Konuş, Aç/Kapa veya medya korumalı Otomatik VAD).
- **Tek Tık MCP Bağlantısı:** Ayarlar → **Antigravity Pro** sekmesindeki *"Uprise'ı Antigravity MCP Olarak Bağla"* düğmesiyle Uprise'ın ekran, 1:1 Retina `zoom_region`, Bézier tıklama ve overlay araçları doğrudan Antigravity'ye bağlanır.
- **Opsiyonel Gemini Live API:** İsteğe bağlı olarak **Ayarlar → Gemini Live (Opsiyonel)** sekmesinden `GEMINI_API_KEY` girerek doğrudan WebSocket Live moduna da geçebilirsiniz.

### Antigravity IDE / CLI MCP Bağlantısı (`~/.gemini/config/mcp_config.json`)

```json
{
  "mcpServers": {
    "uprise": {
      "command": "/Applications/Uprise.app/Contents/MacOS/Uprise",
      "args": ["--mcp-stdio"],
      "env": {
        "UPRISE_MCP_PORT": "47891"
      }
    }
  }
}
```
