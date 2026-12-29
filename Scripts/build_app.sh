#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="Uprise"
BUNDLE_ID="com.uprise.app"
CONFIG="${1:-release}"
BUILD_DIR="$ROOT_DIR/dist"
APP_BUNDLE="$BUILD_DIR/${APP_NAME}.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
INFO_PLIST="$ROOT_DIR/Config/Info.plist"
ENTITLEMENTS="$ROOT_DIR/Config/Uprise.entitlements"
CATALOG_JSON="$ROOT_DIR/Config/trusted_mcp_catalog.json"
APP_ICON_ICNS="$ROOT_DIR/Config/AppIcon.icns"

PREFERRED_CERT_NAME="${UPRISE_CODESIGN_IDENTITY:-Uprise Local Dev}"

echo "==> [Uprise] Swift paket derlemesi başlatılıyor (${CONFIG}, arm64)..."
cd "$ROOT_DIR"
swift build -c "$CONFIG" --arch arm64

BIN_DIR="$(swift build -c "$CONFIG" --arch arm64 --show-bin-path)"
EXECUTABLE_PATH="$BIN_DIR/$APP_NAME"

if [[ ! -f "$EXECUTABLE_PATH" ]]; then
    echo "HATA: Derlenen ikili dosya bulunamadı: $EXECUTABLE_PATH" >&2
    exit 1
fi

echo "==> [Uprise] .app paketi oluşturuluyor: $APP_BUNDLE"
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$EXECUTABLE_PATH" "$MACOS_DIR/$APP_NAME"
chmod +x "$MACOS_DIR/$APP_NAME"
cp "$INFO_PLIST" "$CONTENTS_DIR/Info.plist"
cp "$CATALOG_JSON" "$RESOURCES_DIR/trusted_mcp_catalog.json"

# AppIcon.icns paketle (varsa Config/AppIcon.icns kopyala, yoksa AppIcon.appiconset'ten üret)
APPICONSET_DIR="$ROOT_DIR/Uprise/Assets.xcassets/AppIcon.appiconset"
if [[ -f "$APP_ICON_ICNS" ]]; then
    cp "$APP_ICON_ICNS" "$RESOURCES_DIR/AppIcon.icns"
elif [[ -d "$APPICONSET_DIR" ]]; then
    TMP_ICONSET="$(mktemp -d)/AppIcon.iconset"
    mkdir -p "$TMP_ICONSET"
    cp "$APPICONSET_DIR"/icon_*.png "$TMP_ICONSET/"
    iconutil -c icns "$TMP_ICONSET" -o "$RESOURCES_DIR/AppIcon.icns"
    rm -rf "$(dirname "$TMP_ICONSET")"
fi

# SwiftPM resource bundles varsa kopyala
for bundle in "$BIN_DIR"/*.bundle; do
    if [[ -d "$bundle" ]]; then
        cp -R "$bundle" "$RESOURCES_DIR/"
    fi
done

# Bundle ID sabitleme doğrulaması
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE_ID" "$CONTENTS_DIR/Info.plist"

echo "==> [Uprise] İmzalama sertifikası denetleniyor..."
SIGN_IDENTITY=""
if security find-identity -v -p codesigning 2>/dev/null | grep -Fq "\"$PREFERRED_CERT_NAME\""; then
    SIGN_IDENTITY="$PREFERRED_CERT_NAME"
    echo "==> Sabit yerel geliştirici sertifikası bulundu: $SIGN_IDENTITY"
else
    DEV_CERT="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development:/ {print $2; exit}')"
    if [[ -n "$DEV_CERT" && "${UPRISE_USE_ADHOC:-0}" != "1" ]]; then
        SIGN_IDENTITY="$DEV_CERT"
        echo "==> '$PREFERRED_CERT_NAME' bulunamadı; TCC izin kararlılığı için Keychain'deki Apple Development sertifikası kullanılıyor:"
        echo "    $SIGN_IDENTITY"
    else
        SIGN_IDENTITY="-"
        echo ""
        echo "================================================================================"
        echo "UYARI: Keychain'de '$PREFERRED_CERT_NAME' sertifikası bulunamadı!"
        echo "Ad-hoc (-) imza kullanılacak; ancak her yeni derlemede macOS TCC izinleri"
        echo "(Ekran Kaydı & Erişilebilirlik) sıfırlanabilir."
        echo ""
        echo "Sabit yerel sertifika oluşturmak için:"
        echo "  1. Keychain Access (Anahtar Zinciri Erişimi) uygulamasını açın."
        echo "  2. Menüden: Keychain Access -> Certificate Assistant -> Create a Certificate..."
        echo "  3. Name: Uprise Local Dev"
        echo "  4. Identity Type: Self Signed Root"
        echo "  5. Certificate Type: Code Signing"
        echo "  6. Create düğmesine tıklayın ve scripti yeniden çalıştırın."
        echo "================================================================================"
        echo ""
    fi
fi

echo "==> [Uprise] codesign uygulanıyor (identity: $SIGN_IDENTITY)..."
if [[ "$SIGN_IDENTITY" == "-" ]]; then
    codesign --force --deep --sign - \
        --identifier "$BUNDLE_ID" \
        --entitlements "$ENTITLEMENTS" \
        "$APP_BUNDLE"
else
    codesign --force --deep --options runtime --timestamp=none \
        --sign "$SIGN_IDENTITY" \
        --identifier "$BUNDLE_ID" \
        --entitlements "$ENTITLEMENTS" \
        "$APP_BUNDLE"
fi

echo "==> [Uprise] İmza ve entitlements doğrulanıyor..."
codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"
codesign -d --entitlements - "$APP_BUNDLE" >/dev/null 2>&1

echo ""
echo "==> [Uprise] BAŞARILI: $APP_BUNDLE hazır."
echo "    Çalıştırmak için: open \"$APP_BUNDLE\""
echo "    Antigravity MCP (stdio) için: \"$MACOS_DIR/$APP_NAME\" --mcp-stdio"
