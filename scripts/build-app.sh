#!/usr/bin/env bash
# Builds Snatch Cam.app (release) into ./dist. Ad-hoc signed: fine for this Mac. macOS asks for camera, mic and
# screen/system-audio permission the first time the app itself records (permissions belong to the app bundle).
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release --product SnatchCam
swift build -c release --product snatch
app="dist/Snatch Cam.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp .build/release/SnatchCam "$app/Contents/MacOS/SnatchCam"
cp .build/release/snatch "$app/Contents/MacOS/snatch"       # CLI + MCP server inside the bundle
# App icon: assets/AppIcon.png (1024², transparent, 824² body per the macOS grid) → AppIcon.icns
iconset=$(mktemp -d)/AppIcon.iconset; mkdir -p "$iconset"
for s in 16 32 128 256 512; do
  sips -z $s $s assets/AppIcon.png --out "$iconset/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) assets/AppIcon.png --out "$iconset/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$app/Contents/Resources/AppIcon.icns"
# Crash reporting: your Sentry DSN from $SENTRY_DSN or a git-ignored .sentry-dsn file (never committed).
# Without one, the app reports only to Sentry Local on this Mac.
dsn="${SENTRY_DSN:-$( [ -f .sentry-dsn ] && tr -d '[:space:]' < .sentry-dsn )}"
dsn_plist=""
[ -n "$dsn" ] && dsn_plist="<key>SentryDSN</key><string>$dsn</string>"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Snatch Cam</string>
  <key>CFBundleDisplayName</key><string>Snatch Cam</string>
  <key>CFBundleIdentifier</key><string>com.snatchcam.app</string>
  <key>CFBundleExecutable</key><string>SnatchCam</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  $dsn_plist
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSCameraUsageDescription</key><string>Records your cameras.</string>
  <key>NSMicrophoneUsageDescription</key><string>Records your microphones.</string>
  <key>NSAudioCaptureUsageDescription</key><string>Records system audio.</string>
  <key>NSSpeechRecognitionUsageDescription</key><string>Transcribes your takes on this Mac.</string>
</dict></plist>
PLIST
# Sign with a real identity when there is one: macOS remembers privacy permissions by the signing identity, so
# they survive rebuilds. Ad-hoc signatures are tied to the exact build, and every rebuild asks again.
# Override with SIGN_IDENTITY="..." (or "-" for ad hoc).
identity="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development|Developer ID Application/ {print $2; exit}')}"
identity="${identity:--}"
codesign --force --sign "$identity" "$app/Contents/MacOS/snatch"
codesign --force --sign "$identity" "$app"
echo "built $app (signed: $([ "$identity" = - ] && echo "ad hoc — permissions reset on every rebuild" || echo "$identity"))"
