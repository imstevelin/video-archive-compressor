# 智慧影音封存壓縮器

在 macOS 和 Windows 11 上封存多個影音專案，支援本機、SMB 和 NAS，以及 RAW 相片的三檔有損 DNG／JPEG XL 封存（distance 0.2／0.5／1.0），保留 RAW 後製能力並至少縮小 5%。依素材類型套用封存方案，保留專案目錄結構，並記錄每個檔案的處理結果。

| 目錄 | 內容 | 建置入口 |
| --- | --- | --- |
| [`macOS/`](macOS/README.md) | SwiftUI 應用程式、SwiftPM 測試、資源及打包腳本 | `macOS/scripts/build-app.sh` |
| [`Windows/`](Windows/README.md) | WinUI 3 介面、封存核心、MSI 安裝專案及測試 | `Windows/build.ps1` |
| `dist/` | 本機產物，按平台與版本放置，由 Git 忽略 | |

兩個平台的發行版本都讀自根目錄的 [VERSION](VERSION)。macOS 產出 App，Windows 產出 MSI 安裝包和可攜式 ZIP。
