# 媒體專案壓縮工具 · macOS 開發

使用方式與格式限制請見 [主說明](../README.md)。此目錄包含 SwiftUI 應用程式、SwiftPM 測試、原始圖示與打包腳本。

## 環境

- Apple Silicon Mac、Xcode／Swift 工具鏈。Swift 原始碼最低支援 macOS 14；正式安裝包依隨附函式庫要求，目前需 macOS 26。
- 開發／建置電腦需 FFmpeg、WebP、CMake、Rust；使用者安裝正式版不需額外安裝這些工具。

```bash
brew install ffmpeg webp cmake rust
cargo build --locked --release --manifest-path Shared/RemotePairing/Cargo.toml --target-dir macOS/.build/pairing
export ARCHIVE_PAIRING_LIBRARY="$PWD/macOS/.build/pairing/release/libarchive_pairing.dylib"
swift run --package-path macOS
swift test --package-path macOS
```

## 打包與驗證

在儲存庫根目錄執行，版本統一讀取 `VERSION`：

```bash
MEDIA_TOOLS_DIRECTORY="$PWD/dist/media-runtime-macos26/Tools" ./macOS/scripts/build-app.sh
python3 macOS/scripts/verify-bundled-runtime.py "dist/macOS-$(cat VERSION)/媒體專案壓縮工具.app"
```

`MEDIA_TOOLS_DIRECTORY` 可省略，改用建置電腦安裝的媒體工具；此時最低系統版本可能隨相依函式庫提高。RAW 工具每次從固定來源增量建置，避免誤用來源未經確認的舊 runtime。

打包會包含 FFmpeg、ffprobe、cwebp、DNGLab、JPEG XL、ExifTool、非系統函式庫及第三方授權。驗證腳本會複製 App 到暫存位置，在禁止讀取 Homebrew 的環境實際測試媒體處理。正式發布前，另須啟動打包後的 App 驗證操作及升級，詳見 [開發與發布規範](../AGENTS.md)。

```bash
ditto -c -k --sequesterRsrc --keepParent "dist/macOS-$(cat VERSION)/媒體專案壓縮工具.app" "dist/VideoArchiveCompressor-macOS-arm64.zip"
```

## 平台差異

macOS 以 x265 CPU 編碼為預設，可手動選 Apple HEVC 硬體管線；硬體模式不複製章節與字幕。圖片使用系統編碼器及隨附 cwebp，無法安全轉換的格式原檔複製。多選使用 Command／Shift，輸出可在 Finder 顯示。

工作區、設定與紀錄保留既有 Application Support 識別，不因產品改名變更。舊版更新時可能仍以原 App 路徑執行；以「關於」內的版本及名稱確認更新結果。


## 遠端操控迴路測試

建置上方的配對函式庫後，`swift test --package-path macOS --filter RemoteControlTests` 使用 127.0.0.1 與合成專案，驗證配對、掃描、封存、PIN 更新、重連和撤銷。也可啟動兩個 App 程序，為兩個程序各自設置不同的 `VIDEO_ARCHIVE_DATA_DIR` 暫存路徑，以隔離工作區與配對資料。在主機程序設定 `VIDEO_ARCHIVE_REMOTE_LOOPBACK_ONLY=1`，可將接收連線綁定至 127.0.0.1。若預設連接埠已使用，可為兩個測試程序同時設定 `VIDEO_ARCHIVE_REMOTE_LOOPBACK_ONLY=1` 與不同於正式 App 的 `VIDEO_ARCHIVE_REMOTE_LOOPBACK_PORT`。操作端在「配對裝置」輸入 127.0.0.1 與主機的配對資料。
