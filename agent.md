# 媒體專案壓縮工具：開發、驗證與發布規範

本文件適用於此儲存庫的所有開發者與自動化代理。將專案視為對使用者資料負責的正式產品；商業品質要求不代表第三方授權已允許閉源或任意再散布。

## 開始工作

1. 閱讀本文件、`README.md`、所涉及平台 README、`VERSION` 與相關程式／測試。
2. 檢查 `git status`、目前分支、遠端與最近提交；保留既有未提交修改。先確認網路、憑證、Mac 工具鏈與 Steve-PC 是否可用，盡早揭露阻礙。
3. 說明本次範圍與驗證方法。修復問題後持續完成已授權的工作；不要擅自發布未驗證版本。

## 產品一致性

- 對外唯一正式名稱為「媒體專案壓縮工具」，涵蓋影片、音訊、一般照片與 RAW。
- 變更名稱或功能時，同步檢查 README、關於頁、視窗／選單、錯誤提示、App metadata、Windows EXE Product、MSI 名稱與開始功能表捷徑、測試、GitHub description 與 Release 說明。
- 使用者文件先解釋安裝、操作、方案、輸出、恢復與限制；建置和測試細節放平台 README，流程放本文件。不要用歷次開發紀錄或未標明條件的效能測試代替使用手冊。
- UI 採繁體中文。只顯示有助使用者操作的訊息；認證、權杖、實作架構與除錯細節不常駐於關於頁。畫質或容量宣稱必須符合實際行為；有損編碼不得宣稱無損。
- 雙平台允許原生互動差異，需在文件如實說明，不可把某平台能力寫成全平台保證。

## 相容性與資料保護

- 對外改名時保留 bundle identifier、Windows UpgradeCode、應用程式資料路徑、序列化值與更新資產名稱；如要變更，必須先實作並驗證遷移。
- 目前相容性識別：`local.videotools.archive-compressor`、MSI UpgradeCode `A49C924D-50E5-4157-8E97-F337FEE7825A`、Windows 資料目錄 `VideoArchiveCompressor`。
- Windows 1.7.x 與更早可攜版的已安裝 updater 會檢查舊 ProductName，因此跨產品改名時須手動下載 ZIP；不得宣稱該舊 updater 能自動升級。MSI 以 UpgradeCode 驗證，需另行實測。
- 更新資產固定為 `VideoArchiveCompressor-macOS-arm64.zip`、`VideoArchiveCompressor-Windows-x64.msi`／`.zip`，以供既有版本升級。
- 原檔預設保留，先暫存、驗證，再發布輸出；失敗或容量未改善時保留原檔。不得覆寫來源、使用者既有輸出或附件。
- 測試使用合成素材與隔離工作區；不得用使用者真實媒體或日常安裝作為可刪除測試資料。涉及刪除、清理與安裝時辨識所有權，保留回復方法。

## 程式與資源管理

- `macOS/` 存 SwiftUI／SwiftPM；`Windows/` 存 WinUI、核心與 MSI；`Tests/` 僅放必要的跨平台測試素材。
- 重用現有模組與原生控制項，避免為小改動引入大型相依。修正需有可重現的驗證；不為文字修飾新增鏡像式單元測試。
- Windows 圖示由匯出腳本產生多尺寸 ICO，去除 macOS 留白；macOS 保留原平台圖示。不得只替換其中一處圖示。
- `dist/`、`.build/`、`bin/`、`obj/`、快取、截圖、安裝記錄、研究產物與本機備份不得提交。暫時檔案使用系統暫存目錄；正式測試證據保存在對應 CI artifact 或當版 `dist/`。
- 清理前列出候選項，僅移除已確認可重建的產物。真實素材、必要測試 fixture、第三方授權、建置所需固定來源與使用者紀錄不是垃圾。
- 第三方 runtime 依 `RAW-RUNTIME.json` 與建置腳本固定版本及校驗。重用 runtime 必須確認來源／版本及授權，不能直接信任任意舊產物。

## 驗證順序

1. 執行 `python3 scripts/check-project.py` 與 `git diff --check`。
2. macOS：`swift test --package-path macOS`，建置正式 App，再執行 `verify-bundled-runtime.py`。以實際 App 檢查啟動、名稱、掃描、選取、三檔方案、影片／音訊／照片／RAW、原檔回退、暫停／恢復／取消、紀錄與關於／更新；涉功能時檢查 NAS 及重新連接。
3. Windows：在 Steve-PC 的隔離工作區或 CI 執行 `Windows/build.ps1 -Test -DesktopSmoke`。在乾淨帳戶額外執行 `-InstallerSmoke`；以安裝後程式確認名稱、圖示在工作列／捷徑及不同 DPI 的大小、操作與工作紀錄。
4. 涉及更新或安裝：驗證舊正式版升級、工作資料保留、中文／空白路徑、驗證失敗拒絕安裝、取消下載、替換失敗回復與解除安裝。產品改名尤其要測試舊捷徑清除及新捷徑建立。
5. 記錄測試環境、commit SHA、命令、結果、略過項及原因。CI、核心跨平台測試與遠端實機驗證分開描述；不得以 Mac 上跑 Windows 核心測試代替 Windows 介面／安裝測試。

## 提交、推送與發布

1. 根目錄 `VERSION` 是版本唯一來源；修補用 patch、功能與產品命名調整用 minor、不相容變更用 major。macOS build number 遞增。
2. 檢查最終 diff、命名、使用手冊、第三方授權及清理結果，提交明確描述成果的 commit。`git status` 應乾淨。
3. 經授權後推送並觸發 Windows build workflow；macOS 與 Windows 必須來自同一 commit，且測試完成後不再重建替換已驗證的安裝包。
4. 建立與該 commit 對應的 `v<VERSION>` draft Release，附三個固定名稱的安裝資產及 SHA-256。Windows 附檔工作流程必須核對 build／installer 都成功、來自相同完整 commit、並驗證 installer 確實測試所選 build 的資產。
5. 發布前依下表逐項確認。任一必要項失敗或不可執行，保留 draft 或本機待發布狀態，向使用者報告具體阻礙，不得宣稱已發布或雙平台驗證完成。
6. 正式發布後重新讀取 GitHub Release，確認 tag、來源 commit、三個資產、大小、digest 與下載可用；確認舊版更新機制仍能選到對應資產。
7. 使用者要求更新本機時，先確認沒有正在壓縮的工作，驗證安裝包，保留舊 App 的可回復副本，安裝、啟動並確認新版本和既有設定／紀錄。清除本次中繼檔及過期可重建產物。
8. 最終回報已修改項、雙平台實際測試結果、Release 連結、安裝版本及未完成事項。缺乏網路／遠端／寫入權限時不可用「已完成」籠統帶過。

| 發布檢核 | 必要證據 |
| --- | --- |
| 產品一致性 | 本機檢核通過、README 與實際介面一致、GitHub description 同步 |
| macOS | 單元／整合測試、正式 App runtime 驗證、實際操作 |
| Windows | 核心／RAW／updater 測試、實際桌面與 MSI 安裝測試、圖示與 DPI 檢查 |
| 升級相容性 | 舊版更新、設定與紀錄保留、失敗回復、名稱與捷徑正確 |
| 發布來源 | 相同 commit、綠燈 CI、資產雜湊及來源／授權 |
| 本機安裝 | 已安裝版本、成功啟動、沒有覆蓋使用者工作 |

## 授權與發布範圍

使用者已明確授權的提交、推送、發布和安裝不需重複請求確認；若後續任務只要求實作或檢查，不能自行擴大為對外發布。遵守執行環境權限，不繞過拒絕或網路限制。商業出貨前必須確認本專案授權、第三方 GPL 等義務、對應來源碼提供方式，以及 macOS 簽章／公證與 Windows 簽章狀態；文件必須如實標示發行限制。
