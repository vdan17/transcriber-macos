#!/usr/bin/env bash
# Builds dist/Cheapukvitsa.app and dist/Cheapukvitsa-<version>-macOS-arm64.dmg (ad-hoc signed, Apple Silicon).
# On Russian systems Finder shows the app as «Чипуквица» (Resources/ru.lproj/InfoPlist.strings).
# The dmg is made with dmgbuild (Python), installed on first use into .build/dmg-venv; the layout is in
# scripts/dmg_settings.py and the background in Resources/dmg-background.tiff.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

APP_NAME="Cheapukvitsa"
DIST="$ROOT/dist"
APP="$DIST/$APP_NAME.app"
PLIST="$ROOT/Resources/Info.plist"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PLIST")"
DMG="$DIST/Cheapukvitsa-$VERSION-macOS-arm64.dmg"
VENV="$ROOT/.build/dmg-venv"

echo "==> Building (release, arm64)…"
swift build -c release --product Transcriber --arch arm64
BIN_DIR="$(swift build -c release --product Transcriber --arch arm64 --show-bin-path)"
BIN="$BIN_DIR/Transcriber"
[ -x "$BIN" ] || { echo "Built binary not found: $BIN" >&2; exit 1; }

echo "==> Assembling the .app…"
rm -rf "$APP" "$DMG"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Transcriber"
# Drop debug symbols: they carry absolute build paths of the machine that built the app.
strip -S -x "$APP/Contents/MacOS/Transcriber"
cp "$PLIST" "$APP/Contents/Info.plist"
cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
# Localized app name (Finder, Dock, menu bar): one .lproj folder per language.
cp -R "$ROOT/Resources/en.lproj" "$APP/Contents/Resources/en.lproj"
cp -R "$ROOT/Resources/ru.lproj" "$APP/Contents/Resources/ru.lproj"
printf 'APPL????' > "$APP/Contents/PkgInfo"

echo "==> Signing (ad-hoc)…"
codesign --force --deep --sign - "$APP"
codesign --verify --deep --strict "$APP"

echo "==> Disk image…"
if [ ! -x "$VENV/bin/dmgbuild" ]; then
  echo "    installing dmgbuild into $VENV (first run only)…"
  python3 -m venv "$VENV"
  # Pinned: dmgbuild 2.0.0 failed to eject the scratch image on macOS 15 (Volume failed to eject).
  "$VENV/bin/pip" install --quiet "dmgbuild==1.6.5"
fi
"$VENV/bin/dmgbuild" -s "$ROOT/scripts/dmg_settings.py" \
  -D app="$APP" \
  -D background="$ROOT/Resources/dmg-background.tiff" \
  -D icon="$ROOT/Resources/AppIcon.icns" \
  "Cheapukvitsa" "$DMG"
# The dmg is left unsigned on purpose: Gatekeeper assesses signed disk images on open, and an
# ad-hoc signature fails that check; an unsigned image mounts normally and only the app is assessed.

echo
echo "Done:"
echo "  $APP"
echo "  $DMG"
