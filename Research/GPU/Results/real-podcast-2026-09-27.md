# 真實 Podcast 素材 CPU／GPU 比較（2026-09-27）

素材來自使用者指定專案的 `畫面/A/C9944.MP4`，約一分鐘處以 stream copy 擷取短片。Sony S-Log3／S-Gamut3.Cine（XML 確認）、1920×1080、29.97fps、8-bit 4:2:0、full range。

## 方法

這是直接呼叫 FFmpeg 的單一工作測試，並未操作完整 App 工作流程；1080p 參考命令省略 App 的等尺寸 scale 與額外 metadata mappings，不是整個 App 的精確耗時比較。

每次處理相同 600 幀（20.02 秒），軟體解碼、libx265 medium／CRF20、AAC 192kbps、單一工作。三輪交替先後順序，先暖機。耗時包含 FFmpeg 啟動及封裝，排除擷取、暖機與 ffprobe 檢查。重設裁切片段的影音起始時間，避免 GOP preroll 造成少編幀。原始專案未修改。

- 正常封存：保留 1080p；舊版／研究版都不需要縮放，且 cameraOriginal 禁用 Metal。此機兩個 App 都會選用系統 FFmpeg，因此使用同一 CPU 路徑。
- 額外比較：1080p → 720p，強制直接呼叫研究版 bundle 的 CPU Lanczos／Metal 濾鏡。這繞過 App 的相機母檔保護策略，只測試縮放能力，不是 App 對此專案的預設行為，也沒有 Log → Rec.709 轉換。兩種模式都先使用相同 full-range planar format conversion，再進行縮放。

## 結果

| 工作 | 中位數秒 | 最小～最大秒 |
|---|---:|---:|
| 正常 1080p／系統 CPU FFmpeg | 16.408 | 15.047～22.183 |
| 正常 1080p／bundle CPU FFmpeg（無 GPU） | 16.309 | 15.519～20.351 |
| 720p／bundle CPU Lanczos | 8.367 | 8.162～9.689 |
| 720p／bundle Metal | 8.022 | 7.956～9.999 |

| 輪次 | CPU 720p 秒 | GPU 720p 秒 |
|---|---:|---:|
| 1 | 8.367 | 8.022 |
| 2 | 8.162 | 7.956 |
| 3 | 9.689 | 9.999 |

GPU 720p 中位數少 4.12% 耗時；第三輪 GPU 較慢，且整體背景負載明顯變動，不能宣稱穩定提升。本次沒有觀察到其他轉碼程序，但 `dasd`、`duetexpertd`、瀏覽器與 Codex 程序出現 CPU 峰值；不是完全空閒或隔離的基準環境。完整負載取樣在 `.build/real-project-benchmark/report.json`。

## 輸出驗證

所有輸出 600 幀、HEVC 8-bit full range，含雙聲道 48kHz AAC。Metal 每輪有正值 GPU 計時與 600 幀完成證據。

- 縮放後／編碼前，CPU 對 GPU SSIM：0.999970。
- CPU 編碼結果對 CPU 縮放參考 SSIM：0.982119。
- GPU 編碼結果對同一參考 SSIM：0.982125。
- 兩份編碼結果彼此 SSIM：0.991667；有微小像素與編碼決策差異，不是逐位元一致。

SSIM 只代表本段素材的數值比較，不取代視覺檢查。測试及輸出在 `.build/real-project-benchmark`，其中 `run.py` 可重現此本機速度實驗。

結論：這個專案按目前 App 策略不會有 GPU 加速；實驗性 720p 縮放的速度接近 CPU、小幅改善跡象仍不足以證明穩定收益。
