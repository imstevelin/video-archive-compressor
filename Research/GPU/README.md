# GPU 渲染＋FFmpeg 軟體編碼研究

**2026-09-28 目標修正**：交付目標為預設 Metal 畫面處理與 CPU 軟體編碼，
不再要求全面 GPU 編碼。最新範圍與缺口見 [RENDERING-GOAL.md](RENDERING-GOAL.md)。
研究版 App 現為 1.4.8／build 35，含去交錯、色彩／特效與影格率轉換。
低背景負載下的新版 CPU／Metal 實測見
[Results/idle-current-2026-09-28.md](Results/idle-current-2026-09-28.md)。

## 新增 Metal 去交錯（原始碼已驗證）

`metal_bwdif` 沿用 pinned FFmpeg 8.1.1 的 BWDIF/YADIF 排程與選項，
各平面的空間／時間插值、限制與保留行均在 GPU 上運算；每個輸出影格的
所有平面使用同一個 command buffer。CPU 仍管理影格、複製資料與軟體編碼。
App 的 GPU 選項已可選擇 `metal_bwdif`，支援不縮放與去交錯後 Metal 縮放。

驗證：24 組 CPU/GPU 的像素與 PTS 完全相同，涵蓋 8/10/16-bit、
4:2:0/4:2:2/4:4:4、TFF/BFF、send_frame/send_field 與短片尾端；
另有 8/10-bit 去交錯接縮放的兩組核對，以及 6-frame 8/10-bit 小尺寸素材
經 libx265 + 合成 AAC 音訊產生完全相同 MP4，音／畫時長差小於 40 ms。
6 個 Metal 相關 App 測試通過。
證據：[metal-bwdif-2026-09-28.json](metal-bwdif-2026-09-28.json)。
這些是正確性測試，不能當作 4K 品質或速度收益的證據。

```sh
nice -n 15 python3 scripts/build-gpu-ffmpeg.py
nice -n 15 python3 Research/GPU/test_deinterlace.py .build/gpu-ffmpeg/bin/ffmpeg-metal --output /tmp/vac-bwdif-new
nice -n 15 swift test -j 2 --filter Metal
```

去交錯的 Metal 初始化／執行失敗會記錄 CPU 回退；本輪成功測試均確認無回退。
目前資料複製與同步仍可優化，尚未證明真實 4K 編碼會加速。
使用者已取消 LUT 功能，後續畫面處理不包含 LUT。

## 色彩與特效（影片與研究版 App 已整合）

`metal_effects` 濾鏡執行 GPU YUV/RGB 轉換、色彩與空間效果；每個影格
使用單一 command buffer，輸出由 AVBufferRef 持有且不重用 encoder 仍持有的記憶體。
色度上採樣使用來源位置與 bilinear，輸出 box 下採樣並標記 centered chroma。
中性設定直接傳遞原 AVFrame，保留所有像素，避免不必要的往返轉換。
只調色時使用兩個 RGB 工作 buffer；空間特效依需要增加工作 buffer。

App 工作設定已有曝光、對比、飽和度、模糊與銳化控制，預設關閉。
調色要求完整 Rec.709 SDR 標記；空間特效支援已知 BT.709/BT.601/BT.2020 NCL 矩陣。
未知色彩不猜測，套用不支援的調整會清楚回報失敗。效果需要 x265 軟體編碼；
Metal 不適用或關閉時，以 CPU GEQ／GBlur／Unsharp 處理 8／10-bit，工作狀態標示
CPU 效果近似。調色仍要求 Rec.709 SDR 標記。

新證據：[metal-effects-native-2026-09-28.json](metal-effects-native-2026-09-28.json)：
72 組 YUV/RGB 核對，42 組實際 FFmpeg 原始像素核對（最多 1 LSB）、PTS 保留、
中性參數完全一致，以及 8/10-bit 的去交錯→縮放→色彩/特效→CPU libx265 + AAC 完整鏈。
這兩個合成短片的色彩標記、影格數、音畫時長與 PTS 均已核對；App 的 9 個 Metal 測試通過。
這些測試不構成真實 4K 速度收益證據。研究版 App 的設定畫面已檢查，
使用者既有佇列保持暫停狀態，未拿既有專案執行新一輪轉碼。

## 影格率轉換與完整鏈

`metal_framerate` 沿用 FFmpeg 8.1.1 `framerate` 的影格排程、場景切換門檻與
時間戳；GPU 執行多平面像素混合與場景 SAD 平行計算。這是影格混合插值，
並非光流。未指定目標影格率時保留來源時間戳與 VFR。
23 組 CPU／Metal 比對涵蓋 8／10／12-bit、420／422／444、場景切換、
VFR、短片 EOF，像素與 PTS 完全一致。8／10-bit 全鏈另核對
去交錯→縮放→色彩與特效→影格率轉換→libx265＋AAC，成品各 6 影格，
保留 8／10-bit、Rec.709／full 或 limited range 與時間戳。
CPU 畫面調整回退也在同一全鏈通過 8／10-bit 測試；其 YUV 域運算與
Metal RGB 效果有可見差異，不作逐像素相同的承諾。
摘要證據：[metal-framerate-2026-09-28.json](metal-framerate-2026-09-28.json)。
另以 Sony C9425.MP4 的 4K／10-bit 4:2:2 高碼率素材做 6 個輸出影格的低優先序
核對：Metal 縮放處理 6 個來源影格、Metal 影格混合執行 3 次，x265 軟體編碼輸出
1920×1080／10-bit 4:2:2／full range／120 fps，六個 PTS 遞增。
短片檢查只證明真實格式可運作，不作速度比較。

```sh
nice -n 15 python3 Research/GPU/test_framerate.py .build/gpu-ffmpeg/bin/ffmpeg-metal --output /tmp/vac-framerate-new
nice -n 15 python3 Research/GPU/test_effects_pipeline.py .build/gpu-ffmpeg/bin/ffmpeg-metal --output /tmp/vac-full-chain-new --framerate
nice -n 15 python3 Research/GPU/test_effects_pipeline.py .build/gpu-ffmpeg/bin/ffmpeg-metal --output /tmp/vac-cpu-effects-new --cpu-effects --framerate
```

```sh
nice -n 15 swift Research/GPU/test_effects_yuv.swift Research/GPU/FFmpeg/metal_effects.metal /tmp/vac-yuv-new.json
nice -n 15 python3 Research/GPU/test_effects_native.py .build/gpu-ffmpeg/bin/ffmpeg-metal --output /tmp/vac-effects-native-new
nice -n 15 python3 Research/GPU/test_effects_pipeline.py .build/gpu-ffmpeg/bin/ffmpeg-metal --output /tmp/vac-effects-chain-new
```

### 初始 RGB 核心證據

`FFmpeg/metal_effects.metal` 包含 Rec.709 曝光、對比、飽和度、可分離
Gaussian 模糊與 unsharp 銳化。曝光在 inverse BT.709 OETF 數值上運算，
對比以編碼 RGB 的 0.5 為中點，飽和度使用 BT.709 亮度權重；
不自動將 Log/HDR 當作 Rec.709，也不宣稱與 Lumetri 運算完全相同。
中性參數不做 transfer 往返，float RGB 精確保持不變。

15 項小尺寸 GPU 檢查通過：獨立 Double 數值參考、直接二維模糊參考、
常數與脈衝、邊界、alpha、padding 與來源不被修改。
證據：[metal-effects-kernels-2026-09-28.json](metal-effects-kernels-2026-09-28.json)。
上述初始核心核對不涵蓋影片轉換與量化；後續影片核對見本節的新證據，App 操作仍待驗證。

```sh
nice -n 15 swift Research/GPU/test_effects.swift Research/GPU/FFmpeg/metal_effects.metal /tmp/vac-effects-new.json
```

分支：`codex/gpu-render-research`。本分支現已包含可編譯的 GPU 研究版 App；正式 main 沒有切換到此實驗路徑。
研究從 `main` 已提交版本建立，原工作目錄的未提交修改仍保留在原處。

## GPU 研究版 App

產物：`dist/影片歸檔壓縮器 GPU 研究版.app`，另有同名 ZIP。研究版覆寫 bundle 版本為 1.4.8／build 35，含 main 的 `c7e8fbc` 修正。
此本機封裝為 **Apple Silicon、macOS 26 或更新版本**；連結的 Homebrew codec libraries 最低版本為 macOS 26，不能因 Swift target 為 macOS 14 就宣稱此套件支援 macOS 14。

App 已內建 FFmpeg 8.1.1／ffprobe 及所需 codec dylibs，所有非系統 load path 已改為 bundle 相對路徑；不需要為此研究版另裝 Homebrew FFmpeg。
Bundle identifier 為 `local.videotools.archive-compressor.gpu-research`，工作紀錄使用 `Application Support/VideoArchiveCompressor-GPUResearch`，與正式版本分開。

「編碼與效能」中的 **Metal GPU 畫面處理（研究模式）** 首次啟動預設開啟，舊工作紀錄未指定選項時也預設開啟；明確關閉的設定保持關閉。編碼器仍為 libx265。
支援需要縮小的 planar 4:2:0 8／10-bit 與 4:2:2 10-bit；自動格式保留來源 4:2:2。相機母檔可使用此路徑，僅縮放 Y/U/V 數值，不套用 LUT 或猜測缺失的 transfer／primaries。HDR、已知特殊 transfer、不需縮放及不支援格式使用既有 CPU 路徑，工作狀態顯示實際選用方式。
Sony S-Log3／S-Gamut3.Cine 的已測素材未帶 transfer／primaries VUI，保留其未知標記；這是技術驗證，不是廣泛攝影母檔品質保證。
使用者可以關閉此選項比較 CPU 路徑。Metal 裝置失敗時回報失敗，不會偷偷改成硬體編碼。

重建：

```sh
GPU_RESEARCH=1 ./scripts/build-app.sh
```

`scripts/build-gpu-ffmpeg.py` 下載官方 FFmpeg 8.1.1 原始碼並驗證固定 SHA-256，加入 `Research/GPU/FFmpeg` 的 Metal 濾鏡，編譯 FFmpeg／ffprobe。
此濾鏡由 Metal runtime 編譯 shader，不需安裝額外 Metal Toolchain；FFmpeg 的離線 Metal shader compiler feature 關閉，不代表此自訂濾鏡使用 CPU。
`scripts/bundle-gpu-runtime.py` 封裝相依函式庫、修正 load paths、簽署及附上 FFmpeg licenses；重建可處理來源唯讀 dylibs。
FFmpeg helper 更新使用 atomic replace，避免正在使用舊 helper 的程序看到未寫完的 executable。
原始碼與修改來源均在本分支，FFmpeg 使用 GPL 組態並連結 x265／x264。

## 目標與界線

```
FFmpeg 軟體解碼 → YUV 影格 → Metal GPU 去交錯／縮放／色彩與特效／影格混合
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

- `MetalScale.swift`：兩階段抗鋸齒 Lanczos-3，逐平面處理 Y/U/V；權重預先快取、直接 buffer I/O、最多三幀重疊；使用 Metal compute commands，無 CPU fallback。
- `benchmark.py`：自動生成 4K SDR 10-bit 素材，交替執行 CPU／GPU 三次；分別測量縮放、編碼與完整串流。
- `stream.py`：實際 FFmpeg 解碼 → Metal → FFmpeg libx265 管線，可處理符合限制的影片片段。
- `test_scale.py`：檢查像素、固定平面、截斷影格、尺寸拒絕，以及 1／2／3 組 buffer 的幀順序、重用與 broken pipe。
- `compare.py`：在同一輪交替比較原版 GPU、優化版、單程序 CPU 與拆成兩個程序的 CPU，包含逐像素差異及完整串流。
- `ComparePixels.swift`：以固定大小區塊比對 raw 像素，避免逐樣本 Python loop 干擾測試時間。
- `Results/apple-m1-2026-09-27.json`：此次實測的逐次數據、GPU 計時及輸出驗證。

FFmpeg 與 Metal 間透過 rawvideo pipe 傳送影格，不產生未壓縮的完整影片中介檔。
獨立縮放基準使用暫存 raw 檔，目的是分離階段耗時；完整串流基準另外使用 FFV1 壓縮輸入與管線。
GPU 輸入／輸出 buffer 使用 shared storage，scratch 使用 private storage。優化版以 POSIX read／write 直接讀寫 buffer，移除 Swift Data 的兩次複製；仍存在跨程序 pipe 的核心態傳輸，並非端到端零拷貝。三組 buffer 依序送出，輸出完成後才釋放該組 buffer 供下一幀重用；reader 可以與 GPU／writer 重疊。

## 重現測試

需要 macOS、Metal GPU、Swift 編譯器，以及含 libx265 的 FFmpeg／ffprobe。
所有工具以參數陣列啟動，不經 shell 插入檔名。

在研究 worktree 根目錄執行：

```sh
python3 Research/GPU/benchmark.py --output /tmp/vac-gpu-new-run --frames 60 --repeat 3
python3 Research/GPU/test_scale.py /tmp/vac-gpu-new-run/metal-scale

# 同一輪比較原版與優化版，輸出目錄亦須尚未存在
python3 Research/GPU/compare.py --output /tmp/vac-gpu-compare-new --frames 120 --repeat 3
```

輸出目錄必須尚未存在。裡面會保留各次 MP4、FFmpeg 日誌、GPU JSON 計時及 `report.json`。
60 幀 raw 測試輸入約 1.49 GB，120 幀約 2.99 GB；逐像素比較另需保留兩份 1080p raw 輸出（120 幀合計約 1.49 GB）。放在系統暫存目錄，完成後自動清除。
Metal `gpuStartTime`／`gpuEndTime` 在 command 完成後取值；非零 GPU 計時與完成狀態證明命令實際執行，並非只偵測到 GPU 裝置。多組 buffer 的 command 執行區間可能重疊，累加的 `gpu_seconds` 不等於 GPU 使用率，也可能大於 wall time。
優化版另外記錄 setup、read、slot wait、command encoding、GPU wait 與 write 的 wall time；不同執行緒的時間會重疊，不能相加當成總耗時。read 時間包含上游供應等待及真正的 read 傳輸成本，不能直接全算成 FFmpeg 解碼耗時。

測試自己的**符合以下限制**素材：

```sh
python3 Research/GPU/stream.py /absolute/input.mp4 /absolute/new-output.mp4 \
  --metal /tmp/vac-gpu-new-run/metal-scale --frames 60 --buffers 3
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

## 同日優化後實測

先前的數據屬於原版，不代表優化版。目前優化了：

1. 尺寸不變的 Lanczos 權重在初始化時計算一次並正規化，GPU 每像素只做加權取樣，不再重複 sin／除法／邊界計算。
2. POSIX I/O 直接讀寫 Metal shared buffer，移除每幀 Foundation Data 分配、輸入 memcpy 與輸出 Data copy。
3. 1～3 組獨立 input／scratch／output pool，預設三組；GPU 等待及有序輸出在另外的 serial queue，reader 不需每幀同步等待 GPU。
4. 重用 buffer 之前必須等待該組 GPU 和輸出完成；保持幀順序、固定記憶體上限、斷管與 I/O 失敗回報。

比較資料：`Results/apple-m1-optimized-2026-09-27.json`。同一台 M1，120 幀，三次交替測試，程序啟動包含在內。單獨縮放輸出到 `/dev/null`，與前輪寫入磁碟的基準不同，因此只比較這一輪內的數字：

| 單獨縮放 | 中位數 | 最小～最大 |
| --- | ---: | ---: |
| CPU Lanczos | 1.223 秒 | 0.743～1.512 秒 |
| 原版 GPU | 3.458 秒 | 3.427～3.527 秒 |
| 優化 GPU，1 組 buffer | 1.751 秒 | 1.475～1.799 秒 |
| 優化 GPU，3 組 buffer | 1.119 秒 | 0.724～1.136 秒 |

優化 GPU 的縮放階段相對原版中位數減少約 68%（約 3.09 倍 throughput），相對 CPU 約快 8.5%；CPU 波動較大，這個小幅優勢還不能當成穩定保證。

| 完整串流，含 FFV1 CPU 解碼與 libx265 | 中位數 | 最小～最大 |
| --- | ---: | ---: |
| 單一 FFmpeg CPU（較接近正式 App） | 11.042 秒 | 10.053～12.036 秒 |
| 兩個 FFmpeg CPU，經 raw pipe | 13.117 秒 | 6.868～13.777 秒 |
| 原版 GPU | 11.971 秒 | 7.214～12.992 秒 |
| 優化 GPU，1 組 buffer | 12.328 秒 | 11.415～13.943 秒 |
| 優化 GPU，3 組 buffer | 13.463 秒 | 10.711～14.417 秒 |

這一輪**沒有證明完整轉碼加速**。三組 buffer 的中位數相對單程序 CPU 慢約 22%，但存在明顯背景負載和 run-to-run 波動，不能把它當成 GPU 固定慢 22% 或優化版固定比原版慢的結論。所有 encoder 使用相同 libx265 fast／CRF 24；CPU 和 GPU scaler 並非逐位元一致，輸出 bitrate 也略有差異，這是同設定的工作流程比較。

串流 GPU 的幾份計時顯示 GPU command 總區間約 1.1 秒，read 卻約 9.1～11.1 秒、pool 等待幾乎為零。可確認 GPU 不是該串流的主要等待點，瓶頸已在影格供應／跨程序路徑與軟體編碼。尚未分離 pipe 成本與解碼成本，不宣稱其中某一項是唯一原因。下一個值得優化的架構是單一程序內的 libavfilter／AVFrame→Metal→libx265，以減少跨程序 rawvideo 傳輸。

畫質與安全驗證：

- 完整 120 幀逐樣本比較優化版與原版 GPU：最大差異 **1／1023**，平均差異 **0.00000748** 個 10-bit 數值單位；僅約 **0.000748%** 的樣本改變。這是正規化與浮點計算順序的微小差異，沒有以降低 bit depth 或改用 bilinear 換取速度。
- 15 份完整串流輸出都驗證 120 幀、HEVC、1920×1080、10-bit、BT.709、limited range、`libx265` encoder tag。
- 原尺寸 identity、固定 Y/U/V、截斷與尺寸拒絕、24 幀的 pool 深度 1／2／3 順序與重用、broken pipe 都通過。
- 優化版的獨立 CLI 也完成 4 幀 tagged SDR 串流，驗證上述 codec／bit depth／色彩／幀數。
- 未接入正式 App，原工作目錄仍未變動。真實攝影素材、HDR／Log、長時間、功耗與音訊同步限制維持原研究界線。

## 單程序 FFmpeg Metal 濾鏡（App 採用版本）

新的 `metal_scale` 把解碼／GPU 影格處理／軟體編碼留在同一程序：

```
FFmpeg software decode → AVFrame → Metal Lanczos → AVFrame → libx265
```

解碼影格逐行複製到重用的 shared input buffer，避免跨程序 rawvideo pipe。
GPU 輸出直接以 AVBufferRef 包裝 Metal shared buffer，交給 encoder，不再另外複製到 raw pipe／Foundation Data；buffer 的釋放與 AVFrame reference lifetime 綁定，encoder 使用期間不會重用或釋放。
輸出 row stride 有 64-byte alignment，並保留尾端 padding；支援所有偶數尺寸，不再要求是 4 的倍數。
此濾鏡仍有 input copy 及每幀 command completion 等待，沒有宣稱完全零拷貝。
Frame properties、PTS、SAR 保留，FFmpeg 的原有 audio／metadata／subtitles／chapter maps、progress、SIGSTOP／SIGCONT／SIGINT 控制流程沿用。
GPU 縮放輸出也另外檢查來源已知的 transfer／primaries／matrix，驗證不符會失敗。

實測檔：`Results/apple-m1-native-2026-09-27.json`。
4K30 H.264 10-bit 合成素材，120 幀，完整 BT.709 limited-range 標記、48kHz AAC；CPU 與 GPU 使用同一個 FFmpeg build、libx265 fast／CRF24，三次交替測試：

| 完整轉碼 | 中位數 | 最小～最大 |
| --- | ---: | ---: |
| 單程序 CPU | 3.534 秒 | 3.389～3.916 秒 |
| 單程序 Metal GPU | 3.386 秒 | 3.374～4.051 秒 |
| 前版跨程序 GPU pipe | 4.175 秒 | 4.076～4.341 秒 |

移除跨程序傳輸後，中位數比前版 pipe 約少 19% 耗時；相對 CPU 的小幅差距約 4.2%，仍落在非隔離背景負載的波動中，**尚不能承諾穩定超越 CPU**。
與前面 FFV1 輸入的基準不同，不能跨表直接比較絕對時間。
單程序 CPU／GPU 輸出均保留音訊及 title；舊 pipe prototype 僅輸出影片，反而少做了音訊工作。
Raw scaler CPU／GPU SSIM 為 `All:1.000000 (64.500336)`，仍有微小差異，並非逐位元一致。GPU 工作由非零 command 計時和完成幀數確認。

驗證與重現：

```sh
python3 Research/GPU/native_compare.py --output /tmp/vac-native-new --frames 120 --repeat 3
python3 Research/GPU/test_native.py .build/gpu-ffmpeg/bin/ffmpeg-metal .build/gpu-ffmpeg/bin/ffprobe

# 驗證已封裝的 App 後端，輸入須為帶完整 BT.709 標記的 4K SDR 素材
"dist/影片歸檔壓縮器 GPU 研究版.app/Contents/MacOS/影片歸檔壓縮器" \
  --gpu-self-test /absolute/tagged-input.mp4 /absolute/new-output.mp4
```

App 診斷入口不恢復或啟動任何已儲存 queue，並強制僅使用 bundle 內的 FFmpeg／ffprobe。
此次實際 bundle 已完成 120 幀 → 1920×1080 HEVC 10-bit、BT.709、limited range、AAC；資料在 `Results/app-bundle-2026-09-27.json`。
單元測試為 63 項、9 項環境限定略過、0 失敗；另通過 native filter 的 8／10-bit 平面、24 幀 lifetime／order、非 4 倍數偶數尺寸、VFR PTS、pause／resume／cancel。
App 與 helpers 的 `codesign --verify --deep --strict` 通過；load dependency audit 確認沒有 Homebrew／workspace 絕對 load path。
原生 UI 檢查工具兩次回報 `Sky Computer Use native pipe closed before response`，因此沒有宣稱完成視覺或 GUI 點擊流程驗證；bundle diagnostic 與後端轉碼驗證已完成。

## 後續研究方向

1. 避開其他運算負載，再用長素材與 Instruments Metal System Trace／Time Profiler 分離 pipe、memcpy、GPU、同步及編碼耗時。
2. 已完成權重快取、buffer pool、多幀重疊及直接 I/O；接著以計時與 Instruments 分離上游等待和 raw pipe 成本。
3. 已完成原生 libavfilter Metal filter 並接入研究版 App；接著再評估減少 input copy／command wait，以及真實素材上的收益。
4. 依實際需求才加入色彩轉換、去交錯或其他可併合的 GPU 操作，不為提高 GPU 使用率增加無用工作。
5. 以真實 SDR／10-bit 素材、品質比較與音訊／timestamp／色彩驗證通過後，再考慮 App 的明確實驗選項。

## 參考資料

- [Adobe：AE rendering 與 Mercury GPU Acceleration](https://helpx.adobe.com/after-effects/desktop/render-and-export/basics-of-rendering-and-exporting/basics-rendering-exporting.html)
- [Adobe：GPU 的 image processing、color conversion、scaling 工作](https://helpx.adobe.com/premiere/desktop/get-started/download-and-install/mercury-playback-engine-gpu-accelerated-in-premiere.html)
- [FFmpeg：libx265 encoder](https://ffmpeg.org/ffmpeg-codecs.html#libx265)
- [FFmpeg：GPU filters 與 hwdownload](https://ffmpeg.org/ffmpeg-filters.html)
- [Apple：GPU command 計時](https://developer.apple.com/documentation/metal/mtlcommandbuffer/gpustarttime)

- [Apple：Triple buffering](https://developer.apple.com/library/archive/documentation/3DDrawing/Conceptual/MTLBestPracticesGuide/TripleBuffering.html)
- [Apple：waitUntilCompleted 會阻塞目前執行緒](https://developer.apple.com/documentation/metal/mtlcommandbuffer/waituntilcompleted())

## 本輪管線改善

- 16×8 threadgroup 快取 Lanczos 鄰近取樣，尺寸與權重只初始化一次。
- 最多三幀有序非同步 GPU 佇列；解碼與 GPU 可重疊，輸出依 PTS 原序。
- Apple unified memory 上以 `newBufferWithBytesNoCopy` 包裝來源平面，保留 AVFrame 直到 GPU 完成；無法包裝時使用複製。輸出 buffer 由 AVBufferRef 管理，encoder 持有期間不重用。
- 原生 `yuv422p10le` 輸入／輸出，無隱含全尺寸 CPU 422→420 轉換。`out_chroma=420` 僅用於明確要求420時。
- `backend=0` 為 App 使用的自訂 Lanczos；`backend=1` 為可直接在 FFmpeg 測試的 MPS 實驗核心，要求 texture pitch／offset 對齊，失敗會報錯。沒有在 App 中預設採用尚未涵蓋所有布局的 MPS。

真實 Sony 4K422 重現：

```sh
python3 Research/GPU/benchmark_pipeline.py --input .build/real-4k-benchmark-idle/sample.mkv --output /tmp/vac-pipeline-new --chroma 422 --repeat 3
# 額外比較 MPS
python3 Research/GPU/benchmark_pipeline.py --input .build/real-4k-benchmark-idle/sample.mkv --output /tmp/vac-mps-new --chroma 422 --repeat 3 --mps
```

最新結果與限制見 `Results/pipeline-2026-09-27.md`。舊420研究數字不能代表目前App的422自動輸出。
