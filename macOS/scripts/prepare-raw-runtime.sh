#!/bin/zsh
set -euo pipefail
REPO_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
RAW_DIR="$REPO_DIR/dist/raw-tools"
mkdir -p "$RAW_DIR/bin"
checkout() {
  local name="$1" repository="$2" revision="$3"
  if [[ ! -d "$RAW_DIR/$name/.git" ]]; then
    git clone "$repository" "$RAW_DIR/$name"
  fi
  git -C "$RAW_DIR/$name" checkout --detach "$revision"
  [[ "$(git -C "$RAW_DIR/$name" rev-parse HEAD)" == "$revision" ]]
}
checkout dnglab-source https://github.com/dnglab/dnglab.git e3f7cded75f550efe4432ec99080464952d5bb16
checkout libjxl-source https://github.com/libjxl/libjxl.git 794a5dcf0d54f9f0b20d288a12e87afb91d20dfc
git -C "$RAW_DIR/libjxl-source" submodule update --init --recursive
# The pinned libpng checks TARGET_OS_MAC as if it meant classic Mac OS.
# Modern Apple SDKs define it too, but no longer ship the classic fp.h header.
python3 - "$RAW_DIR/libjxl-source/third_party/libpng/pngpriv.h" <<'PYPNG'
from pathlib import Path
import sys
path = Path(sys.argv[1])
path.write_text(path.read_text().replace(" || defined(TARGET_OS_MAC)", ""))
PYPNG
checkout exiftool https://github.com/exiftool/exiftool.git 3d7a0538324e9b04aa8930201b007009491321d2
# Older Rust strip output can produce a misaligned LINKEDIT string pool rejected
# by the macOS 27 loader when loading proc-macro dylibs. Keep build symbols.
CARGO_PROFILE_RELEASE_STRIP=none MACOSX_DEPLOYMENT_TARGET=14.0 cargo build --release --locked --manifest-path "$RAW_DIR/dnglab-source/Cargo.toml" -p dnglab
cmake -S "$RAW_DIR/libjxl-source" -B "$RAW_DIR/libjxl-build" -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
  -DBUILD_TESTING=OFF -DJPEGXL_BUNDLE_LIBPNG=ON -DCMAKE_DISABLE_FIND_PACKAGE_JPEG=TRUE -DJPEGXL_ENABLE_OPENEXR=OFF -DJPEGXL_ENABLE_JPEGLI=OFF \
  -DJPEGXL_ENABLE_SKCMS=ON -DJPEGXL_ENABLE_SJPEG=OFF -DJPEGXL_ENABLE_BENCHMARK=OFF \
  -DJPEGXL_ENABLE_EXAMPLES=OFF -DJPEGXL_ENABLE_MANPAGES=OFF -DJPEGXL_ENABLE_DOXYGEN=OFF -DJPEGXL_ENABLE_JNI=OFF
cmake --build "$RAW_DIR/libjxl-build" --target cjxl djxl -j 4
cp "$RAW_DIR/dnglab-source/target/release/dnglab" "$RAW_DIR/bin/dnglab"
ln -sf "$RAW_DIR/libjxl-build/tools/cjxl" "$RAW_DIR/bin/cjxl"
ln -sf "$RAW_DIR/libjxl-build/tools/djxl" "$RAW_DIR/bin/djxl"
ln -sf "$RAW_DIR/exiftool/exiftool" "$RAW_DIR/bin/exiftool"
mkdir -p "$RAW_DIR/bin/lib"
ln -sf "$RAW_DIR/libjxl-build/lib/libjxl.0.11.dylib" "$RAW_DIR/bin/lib/libjxl.0.11.dylib"
echo "RAW runtime: $RAW_DIR/bin"
