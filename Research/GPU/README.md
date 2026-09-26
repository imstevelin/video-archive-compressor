# GPU 渲染＋FFmpeg 軟體編碼研究

分支：`codex/gpu-render-research`。這是可執行的獨立研究原型，尚未接入 App。
研究從 `main` 已提交版本建立，原工作目錄的未提交修改仍保留在原處。

## 目標與界線

```
FFmpeg 軟體解碼 → 10-bit YUV 影格 → Metal GPU Lanczos 縮放
                                       ↓
                              FFmpeg libx265 軟體編碼
```

GPU 計算核心負責影格處理，libx265 負責 HEVC 壓縮。
沒有使用 `hevc_videotoolbox`、NVENC 或其他硬體編碼器，串流解碼明確指定 `-hwaccel none`。
GPU 處理與軟體編碼可以並存；這也是 Adobe Mercury GPU rendering 與輸出編碼分工的概念。
x265 目前這條軟體編碼路徑的運算仍在 CPU，不能僅加一個 FFmpeg 選項就把 x265 的運動估計等工作移到 Metal。

現有 `FFmpegService` 的軟體編碼路徑以 CPU `scale`／`bwdif` 處理影格，完整 VideoToolbox 路徑則綁定硬體編碼。
`NativeMediaService` 已有 Core Image／Metal 影格處理，但最後仍由原生硬體編碼器輸出。
本研究把 GPU 影格處理與 FFmpeg 軟體編碼拆開。

## 原型

- `MetalScale.swift`：兩階段抗鋸齒 Lanczos-3，逐平面處理 Y/U/V；使用 Metal compute commands，無 CPU fallback。
- `benchmark.py`：自動生成 4K SDR 10-bit 素材，交替執行 CPU／GPU 三次；分別測量縮放、編碼與完整串流。
- `stream.py`：實際 FFmpeg 解碼 → Metal → FFmpeg libx265 管線，可處理符合限制的影片片段。
- `test_scale.py`：檢查原尺寸像素完全一致、固定 Y/U/V 平面縮放、截斷影格及尺寸拒絕行為。
- `Results/apple-m1-2026-09-27.json`：此次實測的逐次數據、GPU 計時及輸出驗證。

FFmpeg 與 Metal 間透過 rawvideo pipe 傳送影格，不產生未壓縮的完整影片中介檔。
獨立縮放基準使用暫存 raw 檔，目的是分離階段耗時；完整串流基準另外使用 FFV1 壓縮輸入與管線。
GPU buffer 使用 shared storage；每幀仍有 Swift Data 複製、pipe 傳輸與等待，因此不是零拷貝。

## 重現測試

需要 macOS、Metal GPU、Swift 編譯器，以及含 libx265 的 FFmpeg／ffprobe。
所有工具以參數陣列啟動，不經 shell 插入檔名。

在研究 worktree 根目錄執行：

```sh
python3 Research/GPU/benchmark.py --output /tmp/vac-gpu-new-run --frames 60 --repeat 3
python3 Research/GPU/test_scale.py /tmp/vac-gpu-new-run/metal-scale
```

輸出目錄必須尚未存在。裡面會保留各次 MP4、FFmpeg 日誌、GPU JSON 計時及 `report.json`。
預設 raw 測試資料約 0.75 GB，放在系統暫存目錄，完成後自動清除。
Metal `gpuStartTime`／`gpuEndTime` 在 command 完成後取值；非零 GPU 計時與完成狀態證明命令實際執行，並非只偵測到 GPU 裝置。

測試自己的**符合以下限制**素材：

```sh
python3 Research/GPU/stream.py /absolute/input.mp4 /absolute/new-output.mp4 \
  --metal /tmp/vac-gpu-new-run/metal-scale --frames 60
```

只輸出最前面的指定幀數，最多 600 幀；輸出檔必須尚未存在。
限制為 3840×2160、30fps CFR、正方形像素、progressive、明確 BT.709 limited-range SDR、4:2:0 8/10-bit。
前段時間戳會先檢查；不符合者拒絕執行。8-bit 輸入會先由 CPU 轉為 10-bit，此轉換不會增加原始精度。
輸出固定 1920×1080 HEVC Main10、CRF 24、fast preset。
這是 video-only 研究片段，未保留音訊、章節、其他 streams 或來源 metadata。
不支持旋轉、HDR、Log、VFR、非方形像素、交錯掃描及 4:2:2／4:4:4；原始 raw helper 本身不含這些 metadata。
Raw helper 尺寸須為 4 的倍數、最多 8192、只能縮小；8K 支援僅為參數上限，未經效能驗證。

## 2026-09-27 實測

Apple M1、macOS 27.0、FFmpeg 8.1.1。4K → 1080p，60 幀，30fps，三次交替執行的中位數：

| 測量 | CPU | Metal GPU |
| --- | ---: | ---: |
| 單獨縮放，含程序啟動／raw I/O | 0.618 秒 | 1.759 秒 |
| 縮放後的 libx265 編碼 | 3.377 秒 | 3.488 秒 |
| 完整串流，含 FFV1 軟體解碼與 libx265 編碼 | 6.497 秒 | 7.557 秒 |

這版 GPU 完整串流約慢 16%，尚未證明加速。此為短合成素材、單一機器、非隔離系統環境；啟動及 GPU shader 編譯時間也包含在內，不能推論所有實拍素材或其他 GPU。
Metal 單獨縮放的 GPU command 總時間為每次 0.550～0.612 秒，但整個縮放程序耗時 1.547～2.265 秒。
這個差距表示 CPU／I/O／啟動與同步成本值得分析；僅靠總時間尚不能量化各項瓶頸。
即使 GPU 算圖改善，x265 的編碼耗時仍然存在；AE 若包含較重的效果／合成，GPU 可分擔的工作比例可能不同。

驗證：

- 六份分階段 CPU／GPU 編碼輸出均由 ffprobe 解碼計數確認 60 幀、1920×1080、HEVC、10-bit、BT.709 與 limited range。
- 六份完整串流輸出確認可解碼、幀數、尺寸、HEVC 與 10-bit。
- GPU 路徑皆記錄 Apple M1 裝置及非零 command GPU 計時，無 CPU fallback。
- FFmpeg encoder logs 顯示 `libx265`。
- 四項 Metal 行為檢查通過；獨立 CLI 的 4 幀 tagged SDR 素材也完成串流。
- 原始縮放影格相對 CPU Lanczos 的 SSIM 顯示 `All:1.000000 (68.728306)`；這是六位小數四捨五入，有限 dB 代表仍有微小差異，並非逐位元相同。
- 尚未完成真實攝影素材、HDR／Log、長時間、VFR、音訊同步、功耗或歸檔畫質等效驗證。

初次測試發現這台 FFmpeg 的 raw→libx265 輸出只指定 FFmpeg color flags 時，ffprobe 缺少 transfer／primaries。
研究腳本因此同時明確設定 x265 VUI color params，重新驗證通過；正式 App 路徑沒有因本研究被修改。

## 後續研究方向

1. 用長素材與 Instruments Metal System Trace／Time Profiler 分離 pipe、memcpy、GPU、同步及編碼耗時。
2. 以 buffer pool／多幀排程降低逐幀等待；預先計算 Lanczos 權重，減少每像素重複三角函數運算。
3. 評估 libavfilter 原生 Metal filter，把影格生命週期留在單一 FFmpeg 程序；保留 libx265，減少跨程序傳輸。
4. 依實際需求才加入色彩轉換、去交錯或其他可併合的 GPU 操作，不為提高 GPU 使用率增加無用工作。
5. 以真實 SDR／10-bit 素材、品質比較與音訊／timestamp／色彩驗證通過後，再考慮 App 的明確實驗選項。

## 參考資料

- [Adobe：AE rendering 與 Mercury GPU Acceleration](https://helpx.adobe.com/after-effects/desktop/render-and-export/basics-of-rendering-and-exporting/basics-rendering-exporting.html)
- [Adobe：GPU 的 image processing、color conversion、scaling 工作](https://helpx.adobe.com/premiere/desktop/get-started/download-and-install/mercury-playback-engine-gpu-accelerated-in-premiere.html)
- [FFmpeg：libx265 encoder](https://ffmpeg.org/ffmpeg-codecs.html#libx265)
- [FFmpeg：GPU filters 與 hwdownload](https://ffmpeg.org/ffmpeg-filters.html)
- [Apple：GPU command 計時](https://developer.apple.com/documentation/metal/mtlcommandbuffer/gpustarttime)
