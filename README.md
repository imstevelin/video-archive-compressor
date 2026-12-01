# 智慧影音封存壓縮器

在 macOS 和 Windows 11 上封存多個影音專案，支援本機、SMB 和 NAS，以及 RAW 相片的三檔有損 DNG／JPEG XL 封存（distance 0.2／0.5／1.0），保留 RAW 後製能力並至少縮小 5%。依素材類型套用封存方案，保留專案目錄結構，並記錄每個檔案的處理結果。

| 目錄 | 內容 | 建置入口 |
| --- | --- | --- |
| [`macOS/`](macOS/README.md) | SwiftUI 應用程式、SwiftPM 測試、資源及打包腳本 | `macOS/scripts/build-app.sh` |
| [`Windows/`](Windows/README.md) | WinUI 3 介面、封存核心、MSI 安裝專案及測試 | `Windows/build.ps1` |
| `dist/` | 本機產物，按平台與版本放置，由 Git 忽略 | |

兩個平台的發行版本都讀自根目錄的 [VERSION](VERSION)。macOS 產出 App，Windows 產出 MSI 安裝包和可攜式 ZIP。

## 關於與版本更新（1.7.0）

macOS 側邊欄／App 選單與 Windows 側邊欄均提供「關於」頁面：作者林久翔、[聯絡信箱](mailto:imstevelin@gmail.com)、項目簡介與 [GitHub 專案](https://github.com/imstevelin/video-archive-compressor)。

「自動檢查版本更新」預設開啟，每天至多查詢一次 GitHub 最新正式 Release，也可關閉或隨時手動檢查。只接受較新的三段數字版本，忽略草稿與預先發行版，選擇對應平台的安裝資產。使用者同意後才下載安裝；下載會顯示進度並可取消。SHA-256／檔案大小不符、缺少平台安裝檔或忙於封存時均不安裝。GitHub API 權杖不會送往重新導向的下載主機。

私人儲存庫需在「私人 GitHub 專案存取設定」輸入具備該儲存庫 **Contents: read** 的 fine-grained token；macOS 儲存在鑰匙圈，Windows 儲存在認證管理員，皆不寫入設定 JSON 或打包進程式。公開儲存庫可不提供權杖。GitHub 回報無權存取、網路錯誤或查詢上限會明確顯示失敗，不會當成「已是最新版本」。

Mac 以經驗證的 ZIP 安裝，檢查 App 識別、版本與程式碼簽章後，等舊程序結束才替換並重啟，保留先前 App 備份。Windows 安裝版採 MSI 升級及 Windows Installer 回復機制，ZIP 可攜版替換程式目錄並保留舊目錄；設定、工作紀錄與封存輸出不在替換範圍。安裝位置必須可寫入；失敗會顯示原因並留下安裝記錄。

Windows 的 GitHub Actions 工作流程可建置 MSI／ZIP，執行核心、原生介面與安裝測試，並提供測試截圖。影音工具沿用經 GitHub SHA-256 驗證的 1.6.1 發行資產，且要求 RAW-RUNTIME.json 完全相同；應用程式由目前原始碼重新編譯。
