#!/bin/zsh
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="$PROJECT_DIR/dist/影片歸檔壓縮器.app"
if [[ "${GPU_RESEARCH:-0}" == "1" ]]; then
  APP_DIR="$PROJECT_DIR/dist/影片歸檔壓縮器 GPU 研究版.app"
fi
BIN_DIR="$APP_DIR/Contents/MacOS"
RESOURCES_DIR="$APP_DIR/Contents/Resources"
APP_ICON="$PROJECT_DIR/Support/DISK.icon"
ICON_INFO_PLIST="$PROJECT_DIR/.build/AppIcon-Info.plist"

cd "$PROJECT_DIR"
if [[ "${GPU_RESEARCH:-0}" == "1" ]]; then
  python3 Scripts/build-gpu-ffmpeg.py
fi
swift build -c release -j 2

mkdir -p "$BIN_DIR" "$RESOURCES_DIR"
cp ".build/release/VideoArchiveCompressor" "$BIN_DIR/影片歸檔壓縮器"
cp "$PROJECT_DIR/Support/Info.plist" "$APP_DIR/Contents/Info.plist"
chmod +x "$BIN_DIR/影片歸檔壓縮器"
if [[ "${GPU_RESEARCH:-0}" == "1" ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier local.videotools.archive-compressor.gpu-research" "$APP_DIR/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleName 影片歸檔壓縮器 GPU 研究版" "$APP_DIR/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString 1.4.10" "$APP_DIR/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion 37" "$APP_DIR/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :LSMinimumSystemVersion 26.0" "$APP_DIR/Contents/Info.plist"
  python3 Scripts/bundle-gpu-runtime.py "$APP_DIR"
fi

xcrun actool "$APP_ICON" \
  --compile "$RESOURCES_DIR" \
  --platform macosx \
  --minimum-deployment-target 14.0 \
  --app-icon DISK \
  --output-partial-info-plist "$ICON_INFO_PLIST"

codesign --force --deep --sign - "$APP_DIR"
echo "$APP_DIR"
