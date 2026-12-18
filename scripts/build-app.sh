#!/bin/bash
# Build HeavyLock.app.
#   scripts/build-app.sh [--universal] [--out DIR]
# Environment:
#   SIGN_IDENTITY       codesign identity (default "-" = ad-hoc, fine for building from source)
#   SPARKLE_PUBLIC_KEY  EdDSA public key; enables in-app updates (release builds only)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/dist"
UNIVERSAL=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --universal) UNIVERSAL=1 ;;
    --out) OUT="$2"; shift ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
  shift
done
VERSION="$(sed -n 's/^HEAVY_VERSION="\(.*\)"/\1/p' "$ROOT/bin/heavy")"
BUILD="${BUILD_NUMBER:-$(git -C "$ROOT" rev-list --count HEAD 2>/dev/null || echo 1)}"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"

cd "$ROOT/app"
if (( UNIVERSAL )); then
  swift build -c release --arch arm64 --arch x86_64
  BIN_DIR="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)"
else
  swift build -c release
  BIN_DIR="$(swift build -c release --show-bin-path)"
fi

APP="$OUT/HeavyLock.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Frameworks" "$APP/Contents/Resources/bin"
cp "$BIN_DIR/HeavyLock" "$APP/Contents/MacOS/HeavyLock"
# heavyd sits next to the app executable; bin/heavy finds it from Contents/Resources/bin (heavy daemon install)
cp "$BIN_DIR/heavyd" "$APP/Contents/MacOS/heavyd"
chmod +x "$APP/Contents/MacOS/heavyd"
cp -R "$BIN_DIR/Sparkle.framework" "$APP/Contents/Frameworks/"
cp -R "$ROOT/app/Resources/"*.lproj "$APP/Contents/Resources/"
cp "$ROOT/app/Resources/AppIcon.icns" "$APP/Contents/Resources/"
cp "$ROOT/bin/heavy" "$APP/Contents/Resources/bin/heavy"
cp "$ROOT/share/claude-md-block.md" "$APP/Contents/Resources/"
chmod +x "$APP/Contents/Resources/bin/heavy"

cat >"$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>io.github.fantasywind.heavylock</string>
  <key>CFBundleName</key><string>HeavyLock</string>
  <key>CFBundleDisplayName</key><string>HeavyLock</string>
  <key>CFBundleExecutable</key><string>HeavyLock</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key><array><string>en</string><string>zh-Hant</string></array>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSHumanReadableCopyright</key><string>MIT License</string>
  <key>SUFeedURL</key><string>https://github.com/fantasywind/heavylock/releases/latest/download/appcast.xml</string>
  <key>SUPublicEDKey</key><string>${SPARKLE_PUBLIC_KEY:-}</string>
  <key>SUEnableAutomaticChecks</key><true/>
</dict></plist>
PLIST

# sign inside out; hardened runtime and timestamps only matter for Developer ID (notarization)
opts=(--force --sign "$SIGN_IDENTITY")
[[ "$SIGN_IDENTITY" != "-" ]] && opts+=(--options runtime --timestamp)
SP="$APP/Contents/Frameworks/Sparkle.framework/Versions/B"
for item in "$SP/XPCServices/Installer.xpc" "$SP/XPCServices/Downloader.xpc" "$SP/Autoupdate" "$SP/Updater.app" \
            "$APP/Contents/Frameworks/Sparkle.framework" "$APP/Contents/Resources/bin/heavy" "$APP/Contents/MacOS/heavyd"; do
  [[ -e "$item" ]] && codesign "${opts[@]}" "$item"
done
codesign "${opts[@]}" "$APP"
codesign --verify --deep --strict "$APP"
echo "$APP ($VERSION build $BUILD, signed with $SIGN_IDENTITY)"
