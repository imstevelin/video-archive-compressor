# 智慧影音封存壓縮器 · Windows 11

Windows 版使用 WinUI 3、Windows App SDK 與 Windows 11 的 Fluent 控制項，支援 x64 電腦。開啟 `VideoArchiveCompressor-Windows-x64.msi` 安裝到目前使用者帳戶，再從開始功能表啟動「智慧影音封存壓縮器」。如需解除安裝，前往「設定 → 應用程式 → 已安裝的應用程式」，在這個程式的選單選擇「解除安裝」。

安裝包內含 .NET、Windows App SDK、FFmpeg 與 ffprobe。工作區與轉碼紀錄儲存在 `%LOCALAPPDATA%\VideoArchiveCompressor`，與安裝目錄分開。解除安裝會保留這些資料和使用者的封存檔案。ZIP 可攜版則可直接解壓整個資料夾後執行 `VideoArchiveCompressor.exe`。

## 封存流程

1. 在左側選擇「工作區」。用「加入資料夾」多選或分批加入來源，也可從檔案總管拖放。來源會先留在待掃描清單，可移除或清空後再選。
2. 檢查掃描前摘要，再按「開始掃描」。掃描完成後，所有專案會依來源分組顯示在同一張清單，可搜尋與排序檔案、調整欄寬，或用 Ctrl／Shift 多選。從「管理來源」可檢視與移除已掃描或待掃描的來源。
3. 從左側「封存設定」選擇智慧方案和輸出位置。預設使用 x265 軟體 HEVC；也可選 x264、SVT-AV1、MP4／MOV／MKV，以及硬體 HEVC 的 NVIDIA NVENC、Intel Quick Sync 或 AMD AMF。硬體選項取決於顯示卡、驅動程式和來源位深。
4. 返回工作區，確認已選檔案和預估容量後按「開始封存」。視窗和 Windows 工作列會顯示整批進度。暫停後可繼續，也可取消並決定是否保留本批輸出。
5. 封存結束會顯示「工作結果」，包含完成、失敗、取消或略過的檔案，以及輸出容量。按「新工作」可直接回到空白的來源準備頁，本次紀錄與檔案仍可查找。
6. 在左側「轉碼紀錄」查看結果、開啟輸出或重新加入待處理檔案。共用資料夾可使用磁碟機代號或 UNC 路徑，位置變更時可重新連接來源、輸出或兩者。掃描會略過資料夾連結與接合點。

每個專案保留原相對路徑並產生 `智慧影音封存報告.json`。新結果先暫存，驗證後才發佈正式檔案。編碼失敗、影像格式無法安全重編碼或結果較大時，會封存原檔。PNG、JPEG 與 WebP 可原格式壓縮並驗證像素或中繼資料。動畫、多頁、分層圖片及其餘圖片格式保留原檔。RAW 相片依方案輸出有損 DNG、無損 DNG（JPEG XL）或有損 JPEG XL。原檔預設保留，確認開啟刪除後仍會保護相機母檔、圖片、側錄和附件。

Windows 暫停會保留編碼程序的開啟檔案，因此運作中的輸出資料夾會保留「壓縮中」名稱。安全停止並釋放檔案後，才改為「壓縮暫停」。重新啟動後會保留已發佈的輸出，未完成檔案從頭執行。NAS 本機暫存會在回寫後比對 SHA-256。Windows 工作區及轉碼紀錄各自儲存，macOS 工作階段目前無法匯入。

## 在 Windows 建置與驗證

使用 Windows 11 x64、.NET 10 SDK、Git、Rust 與其 Windows linker 工具鏈 和 Windows 內建的 PowerShell、`tar.exe`。在儲存庫根目錄執行：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\Windows\build.ps1 -Test -InstallerSmoke
```

預設在 `dist/Windows-<版本>/` 產生 `VideoArchiveCompressor-Windows-x64.msi` 與同名 ZIP。程式版本讀自儲存庫根目錄的 [`VERSION`](../VERSION)，MSI 沿用程式版本。建置會透過 NuGet 還原 WiX 6.0.2 SDK。腳本會核對內建 FFmpeg 的 SHA-256 和編碼器清單。可透過 `-MediaArchive` 指定已下載的同版 FFmpeg 檔。`-Test` 執行混合影音轉碼整合測試，`-DesktopSmoke` 另在互動式桌面啟動 WinUI 3，透過 Windows UI Automation 驗證左側導覽、多來源手動掃描、啟動封存、報告與輸出、重新開啟後的完成頁，以及「新工作」與轉碼紀錄。`-InstallerSmoke` 會在沒有既有 MSI 安裝的測試帳戶中，驗證安裝登錄、開始功能表捷徑、安裝後的桌面流程，以及解除安裝。

拆出核心測試執行時，可給定本機的 FFmpeg 與 ffprobe 路徑：

```powershell
dotnet run --project .\Windows\Tests\Tests.csproj -c Release -- C:\ffmpeg\bin\ffmpeg.exe C:\ffmpeg\bin\ffprobe.exe
```

內建 FFmpeg 9.1 Windows x64 由 Gyan 發行，採 GPL v3。套件附有授權和建置資訊。 [FFmpeg 對應原始碼](https://github.com/FFmpeg/FFmpeg/commit/74e4393595) · [Windows 完整建置](https://github.com/GyanD/codexffmpeg/releases/tag/9.1)

## RAW 相片（1.6.0）

最高畫質輸出有損 DNG 1.7.1（JPEG XL distance 0.5），標準輸出無損 DNG 1.7.1（JPEG XL distance 0），兩者保留 RAW 感光資料、相機色彩與白平衡的調整能力。標準檔會解碼並以 SHA-256 核對感光像素，輸出 tile 新增的補邊不納入比較。DNG 需使用支援 1.7.1／JPEG XL 的後製軟體。

最佳容量輸出有損 `.jxl`（16-bit sRGB，distance 1），保留顯影尺寸並烘焙 EXIF 方向，不保留 RAW 調整能力。RAW 白平衡與相機色彩已完成顯影，不額外降噪或銳化；可轉移的拍攝 EXIF、GPS 與 XMP 會保留，MakerNotes 不轉移至 RGB 圖片。

未知相機、損壞素材、無法通過資料驗證或輸出未縮小時，會保留原始格式封存。無損 DNG 保存解碼後的感光像素，不保證可重建相機原始容器；無法逐樣本核對的浮點 RAW 保留原檔。RAW 圖片永遠不會自動刪除。XMP 等側錄仍完整複製。輸出檔名包含來源副檔名與方案，以區分同名檔案。

`prepare-raw-runtime.ps1` 從根目錄 `RAW-RUNTIME.json` 指定的版本建置 DNGLab，並核對下載的 JPEG XL 0.11.1 與 ExifTool 13.64 x64 套件 SHA-256。這些工具、DLL 和授權隨 MSI／ZIP 打包，使用者不需安裝 Rust 或其他工具。可重用已準備的 runtime：

```powershell
.\Windows\prepare-raw-runtime.ps1 -DnglabExecutable C:\build\dnglab.exe
.\Windows\build.ps1 -Test -DesktopSmoke -RawRuntimeDirectory .\dist\raw-tools-windows\runtime
```

`-Test` 另驗證三種 RAW 編碼、無損感光像素、EXIF／GPS、輸出發布、容量未縮小回退、損壞 RAW 及原檔保護。
