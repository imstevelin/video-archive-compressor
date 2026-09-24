#!/bin/zsh
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="$PROJECT_DIR/dist/影片歸檔壓縮器.app"
BIN_DIR="$APP_DIR/Contents/MacOS"
RESOURCES_DIR="$APP_DIR/Contents/Resources"
APP_ICON="$PROJECT_DIR/Support/DISK.icon"
ICON_INFO_PLIST="$PROJECT_DIR/.build/AppIcon-Info.plist"

cd "$PROJECT_DIR"
swift build -c release

mkdir -p "$BIN_DIR" "$RESOURCES_DIR"
cp ".build/release/VideoArchiveCompressor" "$BIN_DIR/影片歸檔壓縮器"
cp "$PROJECT_DIR/Support/Info.plist" "$APP_DIR/Contents/Info.plist"
chmod +x "$BIN_DIR/影片歸檔壓縮器"

xcrun actool "$APP_ICON" \
  --compile "$RESOURCES_DIR" \
  --platform macosx \
  --minimum-deployment-target 14.0 \
  --app-icon DISK \
  --output-partial-info-plist "$ICON_INFO_PLIST"

codesign --force --deep --sign - "$APP_DIR"
echo "$APP_DIR"
