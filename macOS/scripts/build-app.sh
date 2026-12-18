#!/bin/zsh
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
REPO_DIR="$(dirname "$PROJECT_DIR")"
APP_VERSION="$(cat "$REPO_DIR/VERSION")"
APP_DIR="$REPO_DIR/dist/macOS-$APP_VERSION/媒體專案壓縮工具.app"
BIN_DIR="$APP_DIR/Contents/MacOS"
RESOURCES_DIR="$APP_DIR/Contents/Resources"
APP_ICON="$PROJECT_DIR/Support/DISK.icon"
ICON_INFO_PLIST="$PROJECT_DIR/.build/AppIcon-Info.plist"

cd "$PROJECT_DIR"
zsh scripts/prepare-raw-runtime.sh
# Always package the runtime rebuilt above from pinned sources.
export RAW_TOOLS_DIRECTORY="$REPO_DIR/dist/raw-tools/bin"
swift_options=()
if [[ "${SWIFT_BUILD_DISABLE_SANDBOX:-0}" == "1" ]]; then
  swift_options+=(--disable-sandbox -debug-info-format none)
fi
PAIRING_MANIFEST="$REPO_DIR/Shared/RemotePairing/Cargo.toml"
PAIRING_TARGET="$PROJECT_DIR/.build/pairing"
MACOSX_DEPLOYMENT_TARGET=14.0 cargo build --locked --release --manifest-path "$PAIRING_MANIFEST" --target-dir "$PAIRING_TARGET"
swift build -c release -j 2 "${swift_options[@]}"

mkdir -p "$BIN_DIR" "$RESOURCES_DIR"
cp ".build/release/VideoArchiveCompressor" "$BIN_DIR/媒體專案壓縮工具"
cp "$PROJECT_DIR/Support/Info.plist" "$APP_DIR/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :CFBundleShortVersionString string $APP_VERSION" "$APP_DIR/Contents/Info.plist"
chmod +x "$BIN_DIR/媒體專案壓縮工具"
python3 scripts/bundle-runtime.py "$APP_DIR"
mkdir -p "$APP_DIR/Contents/Frameworks"
PAIRING_LIBRARY="$APP_DIR/Contents/Frameworks/libarchive_pairing.dylib"
cp "$PAIRING_TARGET/release/libarchive_pairing.dylib" "$PAIRING_LIBRARY"
install_name_tool -id @rpath/libarchive_pairing.dylib "$PAIRING_LIBRARY"
python3 "$REPO_DIR/Shared/RemotePairing/copy-licenses.py" "$RESOURCES_DIR/Media-Licenses/RemotePairing" "$(rustc -vV | sed -n 's/^host: //p')"

xcrun actool "$APP_ICON" \
  --compile "$RESOURCES_DIR" \
  --platform macosx \
  --minimum-deployment-target 14.0 \
  --app-icon DISK \
  --output-partial-info-plist "$ICON_INFO_PLIST"

codesign --force --deep --sign - "$APP_DIR"
echo "$APP_DIR"
