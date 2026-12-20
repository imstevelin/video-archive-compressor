# 媒體專案壓縮工具 · Windows 開發

使用方式與格式限制請見 [主說明](../README.md)。此目錄包含 WinUI 3 介面、封存核心、MSI 安裝專案與測試。

## 桌面介面

左側依序為工作區、遠端操控、封存設定、轉碼紀錄與關於。工作區的「來源」可管理待掃描與已掃描資料夾。遠端操控會在同一側欄顯示已配對裝置，可拖曳排序，並記住上次選取的主機。側欄會保持展開，方便隨時選取來源與裝置。

瀏覽共享資料夾時，單擊選取、Ctrl 多選、雙擊開啟。上方路徑列可回到父資料夾，底部顯示掃描範圍。掃描後自動切換到佇列。介面使用 WinUI 3 的 NavigationView、BreadcrumbBar、Mica 與系統主題資源。

## 環境

Windows 11 x64、.NET 10 SDK、Git、PowerShell、Python 3、Rust 與 Windows linker 工具鏈，以及內建 `tar.exe`。WiX SDK 透過 NuGet 還原。

在儲存庫根目錄執行：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\Windows\build.ps1 -Test -DesktopSmoke -InstallerSmoke
```

版本讀取根目錄 `VERSION`，產物放在 `dist/Windows-<版本>/`：

- `VideoArchiveCompressor-Windows-x64.msi`
- `VideoArchiveCompressor-Windows-x64.zip`

`-Test` 包含混合媒體、RAW 三檔、容量回退、更新驗證及原檔保護；`-DesktopSmoke` 在互動式桌面驗證導覽、掃描、封存、完成結果與紀錄；`-InstallerSmoke` 驗證安裝、捷徑、登錄、實際啟動及解除安裝，**僅可在沒有既有安裝的測試帳戶執行**。不要在日常使用者帳戶解除安裝既有軟體來遷就測試。

可重用經校驗且符合 `RAW-RUNTIME.json` 的工具：

```powershell
.\Windows\build.ps1 -MediaToolsDirectory C:\verified-runtime\tools -RawRuntimeDirectory C:\verified-runtime\tools -Test -DesktopSmoke
```

核心測試可獨立執行：

```powershell
dotnet run --project .\Windows\Tests\Tests.csproj -c Release -- C:\ffmpeg\bin\ffmpeg.exe C:\ffmpeg\bin\ffprobe.exe
```

獨立 installer CI 另以 v1.7.1 正式 MSI 驗證改名升級：核對舊安裝包 SHA-256、登錄與 EXE 版本、舊捷徑移除、新捷徑建立、合成設定及工作資料保留，再啟動升級後介面。`upgrade-smoke.ps1` 限用可丟棄的 GitHub Actions 帳戶。CI 截圖與桌面 smoke 不代表 Steve-PC 實機或不同 DPI 的視覺驗收已完成。

## 平台差異

Windows 預設使用 x265 CPU 編碼，另提供 NVIDIA NVENC、Intel Quick Sync 與 AMD AMF HEVC，需對應硬體及驅動。PNG、JPEG、WebP 可重編碼，其餘無法安全壓縮的圖片保留原檔。支援磁碟機代號、UNC 路徑及 Ctrl／Shift 多選，掃描略過資料夾連結和接合點。暫停期間編碼器仍持有輸出檔案，安全停止後才會更新輸出資料夾名稱。

設定與紀錄保留在 `%LOCALAPPDATA%\VideoArchiveCompressor`，與安裝目錄分開；解除安裝保留工作資料。macOS 與 Windows 工作區不能直接互匯。

## 圖示與授權

`App.ico` 為 EXE、視窗、工作列、MSI 與開始功能表的共同圖示，包含 16–256 px 各尺寸。從 macOS 原圖匯出時會移除平台專用外圍留白，避免 Windows 顯示過小。在 Mac 執行：

```bash
python3 Windows/scripts/sync-macos-icon.py /path/to/媒體專案壓縮工具.app
```

Windows 一般建置直接使用已提交的 ICO，無需 Mac。FFmpeg、RAW 工具與 DLL、授權一併打包；FFmpeg Windows 發行版採 GPL v3，發布時必須保留對應來源連結及授權。[FFmpeg 對應原始碼](https://github.com/FFmpeg/FFmpeg/commit/74e4393595) · [Gyan Windows 建置](https://github.com/GyanD/codexffmpeg/releases/tag/9.1)
