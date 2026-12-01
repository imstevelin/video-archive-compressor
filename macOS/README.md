# 智慧影音封存壓縮器 · macOS

## 智慧分類

- 完成片優先依「輸出」、`output`、`export`、`final` 等專案路徑判斷。
- 相機母檔依 XAVC／MXF 封裝、相機資料軌、10-bit、全範圍色階、內嵌 PCM、4K 與「畫面／素材」路徑綜合評分。不依賴經常缺失的 Log transfer 標籤。
- Sony 同名 `M01.XML` 側錄檔若含 `CaptureGammaEquation` 與 `CaptureColorPrimaries`，會直接確認 S-Log／色域；XML、XMP、BIM 與 `.cube` LUT 會原檔複製到封存結果。
- 沒有側錄資訊時，「相機母檔／可能 Log」仍是保守的風險分類，不聲稱可百分之百識別每家相機的 Log profile。
- WAV／AIFF／CAF 及 PCM 音訊視為母檔；MP3、M4A、AAC、Opus、FLAC 與 WavPack 不重複轉碼，直接複製。
- 掃描所有一般檔案，包含 DOCX、專案附件、隱藏檔、套件內檔案與 `.pkf` 波形快取（排除 Finder 的 `.DS_Store`）；附件直接複製並保留原檔名與相對路徑。
- 圖片支援 JPEG、PNG、HEIC／HEIF、TIFF、BMP、GIF、WebP、AVIF 等格式的偵測與封存。單張圖片以原格式重編碼並驗證尺寸、透明度、位深、色彩與 EXIF／GPS；WebP 壓縮使用可選的 `cwebp`。系統缺乏編碼器、動畫、多頁、SVG 與分層圖片會完整複製，不丟失影格或圖層。
- 轉碼失敗或輸出未變小時，會將原檔複製到新專案，記錄為完成；原檔不會自動刪除。
- 暫停後可取消封存，選擇刪除本批產生的檔案或保留已完成輸出；先停止處理程序，再清除未完成檔案，並保留來源及輸出資料夾內其他檔案。
- 掃描後的工作區採主資料夾分組的原生表格，可收合專案、排序欄位、逐檔或整個專案勾選封存；詳細路徑與處理資訊只在選取檔案後顯示。摘要採「6 個音訊」格式，僅顯示數量大於零的類別。勾選欄位於名稱前方，無標題且固定為勾選框寬度，資料夾與檔案勾選框垂直對齊；其餘欄位可拖曳標題間的分隔線調整寬度。
- 工作區與轉碼紀錄的檔案明細可單選或使用 Command／Shift 多選失敗、略過或取消的任務，右鍵「重新加入隊列」。加入後等待手動開始，其他任務不受影響。
- 轉碼紀錄採原生表格，預設最新完成專案在上方；可點欄位排序、搜尋專案／檔名／路徑、選取專案檢視檔案，並在 Finder 顯示輸出。

## 三套自適應方案

| 方案 | 相機母檔／可能 Log | 完成影片 | 原始 WAV | 用途 |
| --- | --- | --- | --- | --- |
| 智慧最無損（高畫質） | 原解析度、x265 CRF 18／medium／`tune grain` | 原解析度、CRF 18／medium | WavPack 無損，可還原 32-bit float | 保留 4K、10-bit、Log 與後製彈性；影片仍為有損 HEVC |
| 智慧中等壓縮（預設） | 最高 1080p、x265 CRF 20／medium | 最高 1080p、CRF 22／medium | Opus 96 kbps | 芬園奇譚專案預估節省約 93% |
| 智慧極致壓縮 | 最高 1080p、x265 CRF 24／medium | 最高 1080p、CRF 26／medium | Opus 64 kbps | 芬園奇譚專案預估節省約 96% |

`tune grain` 是 x265 針對顆粒與高頻成分的官方 tune。芬園奇譚的五段 S-Log3 實測顯示它會把大量感光雜訊也保留下來，因此只套用在「最無損」；中等與極致檔使用 x265 預設的感知最佳化。CRF 越高代表量化越強、畫質越低，三檔不再用反向 CRF 補償 preset。手動改用 x264 或 SVT-AV1 時仍使用各自獨立的 CRF 尺度；SVT-AV1 固定使用 `tune=0`。

1080p 縮放使用 Lanczos、精確捨入與完整色度插值；輸出會保留來源幀率、10-bit 像素格式、full／limited range 與可辨識的色彩標記。Apple Compressor 的「Preserve camera log encoding」原則同樣是不在封存階段套 LUT，而是保留 Log 訊號供後製解讀。

### 芬園奇譚專案實測

在 Apple M1／16 GB 上，從 `C9465.MP4` 的五個時間點取樣比較；相機中等與極致檔的 VMAF 以同一個 Lanczos 1080p 參考影像計算。

| 相機 Log 檔位 | 平均速度 | 平均影片位元率 | 平均 VMAF |
| --- | ---: | ---: | ---: |
| 最無損：4K CRF 18 + grain | 3.96 fps | 22.38 Mb/s | 95.70 |
| 中等：1080p CRF 20 | 23.88 fps | 1.78 Mb/s | 95.19 |
| 極致：1080p CRF 24 | 23.53 fps | 0.99 Mb/s | 93.45 |

完成片另取五個時間點，CRF 18／22／26 的平均 VMAF 分別為 97.84／96.71／94.76。以整個 43.66 GB 專案的實測平均位元率與音訊取樣估算，三檔輸出約為 20.41 GB、2.97 GB、1.76 GB，分別節省約 53.2%、93.2%、96.0%；CRF 輸出的實際容量仍會依畫面複雜度浮動。

參考：[FFmpeg 編碼器文件](https://ffmpeg.org/ffmpeg-codecs.html)、[x265 CRF 與 rate control](https://x265.readthedocs.io/en/master/cli.html#quality-rate-control)、[x265 presets 與 tune grain](https://x265.readthedocs.io/en/stable/presets.html)、[Apple Compressor 的 Log 保留與色彩設定](https://support.apple.com/guide/compressor/cpsr7125fcd0/mac)、[Sony S-Gamut3.Cine／S-Log3 說明](https://helpguide.sony.net/di/pp/v1/en/contents/TP1000756714.html)、[WavPack 官方格式說明](https://www.wavpack.com/)、[Opusenc 官方文件](https://www.opus-codec.org/docs/opus-tools/opusenc.html)。

## 手動備用的 Apple 硬體管線

- 手動選擇「HEVC・Apple 硬體備用」後，AVFoundation 會直接讀寫 MP4／MOV。
- VideoToolbox 會優先使用硬體解碼；對於沒有硬體解碼器但 AVFoundation 可讀的來源，改由系統解碼後送入同一套原生前處理／硬體編碼管線，避免整支素材無法處理。
- VideoToolbox HEVC 編碼規格設為「必須使用硬體編碼器」，啟動時分別驗證 Main 與 Main10，並查詢 `UsingHardwareAcceleratedVideoEncoder`。
- 沒有旋轉的常見素材會把 NV12／P010 解碼影格直接交給 HEVC 編碼器；解析度或 8/10-bit 不同時，由 VideoToolbox 內部的 YUV pixel transfer 完成縮放與位深轉換，省掉 YUV → RGB → YUV 往返與額外的中繼影格配置。
- 只有需要烘焙旋轉或系統無法直接處理的格式才建立 Core Image／Metal context。此回退路徑會依 Rec.709、Display P3、BT.2020、PQ／HLG 建立明確的來源、線性工作與輸出色彩空間。
- AVAssetWriter 以 readiness callback 主動要求下一批影格及音訊，不再以 1 ms 迴圈輪詢；多檔並行時可顯著減少 CPU 喚醒與佇列競爭。
- 會把已知片長同時提供給 AVAssetWriter 與 VideoToolbox，並把 writer 的少量工作暫存導向 Mac 本機，讓編碼器與封裝器可預先規劃資源，避免把額外暫存 I/O 放到 NAS。
- HEVC 編碼與常見縮放／位深轉換通常由 Apple Silicon 的媒體管線完成，旋轉回退才使用 Metal。活動監視器不一定把媒體引擎負載全算進「GPU」圖表，CPU 仍會負責封裝、音訊、磁碟 I/O 與佇列協調。
- 硬體備用的「全速平衡」使用正常 GPU 優先度與 User Initiated QoS，沒有固定限速；介面進度最多每秒更新 5 次。
- 編碼器以 AVAssetWriter readiness 形成背壓；旋轉回退的 Core Video 中繼影格預設再加上 4 張的配置上限，避免記憶體無界成長。
- 4K 輸出中，每張 NV12／P010 約需 12／24 MiB；常見無旋轉路徑不再配置約 32／64 MiB 的 BGRA／RGBAHalf 中繼影格。
- App 會向 VideoToolbox 讀取 `RecommendedParallelizationLimit`，自動模式只依硬體回報建立獨立編碼工作階段；也可手動指定同時 1–4 支影片。
- 「快速／極快」與「全速」模式會明確關閉影格重排並啟用 `PrioritizeEncodingSpeedOverQuality`，對應 Apple High Speed preset 的關鍵行為；背景模式則啟用 `MaximizePowerEfficiency`。
- 進度列直接顯示實測「倍速即時」fps，用實際吞吐量而不是整機瓦數判斷效能。媒體引擎可能在低功耗下已達到最高吞吐。

Apple 備用管線直接連結 macOS 內建框架。預設 CPU 管線優先使用 App 內建的 FFmpeg，並提供 x265、x264、SVT-AV1、MKV、CRF 與軟體 preset 等完整選項。

專案附有可重現的 4K60 → 1080p 前處理 A/B 基準：

```bash
RUN_NATIVE_BENCHMARK=1 swift test --package-path macOS --filter VideoArchiveCompressorTests.testNative4KTo1080pPreprocessingBenchmark
```

最新一次 Apple M1 合成測試為 1.17 倍（先前短片重複測試約落在 1.17–1.30 倍）；實際提升會依來源格式、是否旋轉、儲存裝置、溫度與機型而異。同機雙工作階段測試只有 1080p 1.04 倍、4K 約 1.02 倍，因此自動模式遵守 VideoToolbox 建議的一路並行，不再為「全速」強迫超額建立工作階段；需要時仍可手動選 2–4 支。

## 多專案批次流程

- 轉碼紀錄依來源資料夾分組，按最早處理時間排列資料夾與檔案；展開資料夾不改變排序。每組顯示檔案數、完成數、最後處理與最近完成時間。新版紀錄使用來源資料夾 ID，舊版紀錄以原始路徑歸組。
- 左側邊欄預設顯示，來源與目前工作區段可分別收合；右側設定面板可由頂部按鈕開關，面板內也有收起按鈕。一般操作按鈕使用系統圓角樣式，頂部工具按鈕保留簡潔的無框樣式；設定開關使用原生 switch，檔案勾選仍使用 checkbox。
- 開始後會顯示整批預估剩餘時間。初始模型依影片時長、來源 fps、目標解析度、編碼器／preset、音訊 codec、檔案容量、並行數及來源／目的地是否為遠端卷宗估算；累積至少 3 秒且 1% 的實際進度後，改以本機當批實測速度校正。直接寫入 NAS 的阻塞會自然反映在轉碼速度中，啟用本機暫存時則會另外量測回寫檔案的實際進度。暫停時間不計入速度樣本。
- 總進度採「已完成工作量 ÷ 全部工作量」，不再按檔案數平均。每檔權重使用上述處理時間模型（影片時長、影格率、解析度、編碼設定及讀寫成本；音訊時長／codec；複製與圖片的檔案容量），開始時固定，搭配每檔實際進度累計，避免大量小素材主導百分比或剩餘時間校正造成倒退。驗證及 NAS 回寫仍計入每檔進度，全部所選項目完成或略過才達 100%；失敗與取消不算完成。這是工作量比例，實際耗時仍會受素材複雜度與 I/O 影響。
- 壓縮期間 Dock 圖示底部會顯示與視窗相同的整批加權進度條；進行中使用系統強調色，暫停或安全停止時改為橘色，工作結束後自動恢復原始 App 圖示。
- 「暫停壓縮」會立即凍結 FFmpeg 程序或讓內建 VideoToolbox 影格管線等待；同一次開啟 App 時可從當前檔案的進度繼續。
- 工作階段會自動儲存到 Application Support，包含來源、輸出位置、設定、每檔進度、完成與失敗狀態。完全關閉後重新開啟 App，已完成檔案不會重做；關閉當下正在寫入的那一檔會移除不完整暫存並從頭安全重跑，避免損壞封裝或影格參照。
- 恢復、開始或重試之前，App 會先核對來源專案、每個等待處理的媒體檔案，以及集中輸出根目錄。NAS 或外接磁碟尚未連線時不會啟動任務或改變失敗狀態。
- 磁碟重新掛載到不同路徑時，可使用提示中的「重新連結位置」選取新掛載卷宗或專案資料夾。App 先將舊專案在共享卷宗內的路徑對應到新掛載點並核對檔案；對不上才在背景搜尋檔名與原始容量相符的媒體，只有唯一且完整的配對才更新整批工作。同一舊卷宗的多個專案可共用一次選取；若卷宗範圍太大或有歧義，請直接選取較接近媒體的專案資料夾。
- 失敗或已取消項目可在單檔列直接「重試」，也可在完成摘要一次準備重試所有失敗項目。
- 資料夾選擇器支援 Command／Shift 多選，也可分批加入來源。
- 父、子資料夾同時加入時會依完整路徑去重。
- 可選擇「原專案旁」，在原專案的母資料夾建立完整專案輸出；也可集中到指定位置，為每個原專案建立獨立資料夾。
- 專案資料夾後綴會依目前狀態切換為「壓縮中」、「壓縮暫停」、「壓縮失敗」或「壓縮完成」，不會在處理未完成時誤標為已完成。
- 保留每個專案原有的相對子資料夾結構。
- 影音 metadata 探測使用最多 4 路的有界並行，同時讀取封裝 brand、色彩範圍、資料軌、影片位元率與音訊格式。
- 「智慧影音封存報告.json」會記錄每檔的角色、判斷原因、實際編碼規格、輸入／輸出容量與結果。
- 「NAS 本機暫存加速」只在系統確認目的地是遠端卷宗時生效：先在 Mac 完成轉碼與完整驗證，再以分塊串流寫回 NAS、同步並重新開啟核對容量，最後改名。適合來源與輸出在同一個 SMB 裝置、同時讀寫會互相搶頻寬的情境；需要足夠本機空間。
- NAS／外接磁碟改名或專案搬移後，可在左側來源清單按每個專案旁的「重新連接專案資料夾」，選擇新專案資料夾或新掛載位置。軟體會核對待處理檔案的檔名、相對路徑與容量；選錯位置不會改動原隊列。執行中須先暫停，重新連接會安全停止舊位置的處理程序；按「繼續」後，該未完成檔案會從頭處理，已完成項目仍保留。
- 轉碼紀錄頁選取專案後，可按「重新連接並加入隊列…」選擇搬移後的位置；可先選取單一或多個失敗檔案。核對通過後會回到工作區並加入等待隊列，沿用目前的封存設定。重試會尋找原專案既有的封存資料夾，來源搬移但輸出仍在舊掛載位置時也會沿用原輸出位置；若紀錄顯示已有完成檔案，卻找不到它們，不會另建一份輸出。正式版首次啟動時會合併先前 GPU 研究版的轉碼紀錄，不會改動研究版的檔案或覆蓋正式版原有紀錄。

## 輸出規格

- 智慧影片輸出為 MP4／x265 HEVC，保持來源幀率且永不放大。自動保留 10-bit／HDR 位深與色彩標記。
- 相機母檔的標準與極限方案會縮到最高 1920×1080；母檔保存方案保持原解析度。
- 相機母檔與完成影片會使用不同 CRF 與 preset；影片內嵌音訊轉 AAC。
- 獨立 WAV 依方案輸出 `.wv` WavPack 或 `.opus`；已壓縮音訊保留原檔名與格式。
- 幀率：保持來源時間戳與 VFR。
- Metadata：CPU 管線可選保留檔案 metadata 與章節；MKV 可複製字幕軌。Apple 硬體備用管線目前不複製章節與字幕。
- 預設以歸檔收尾速度優先。只有開啟「網路播放最佳化」時才把 MP4／MOV 索引移到檔頭；FFmpeg 的 `+faststart` 會額外再掃描並搬移一次整個檔案，因此不再預設啟用。
- HDR10／HLG 與 10-bit SDR 會由 x265 以 10-bit 像素格式輸出；手動硬體管線則使用 Main10。Rec.709、Display P3、BT.2020、PQ／HLG 與 YCbCr matrix 標記會傳遞到輸出。
- 預設 CPU 管線使用 FFmpeg 支援的來源格式；手動硬體管線則處理 AVFoundation 可解碼的來源。
- 視窗可縮至 820×480，並依目前螢幕的可見範圍自動避開 Dock、選單列與瀏海區域。
- CPU 模式由 x265 自動使用多核心，批次一次處理一支影片，避免多個 x265 工作互搶 CPU 與記憶體。「低干擾」會降低程序優先度；硬體備用模式才使用 Metal 佇列與 VideoToolbox 建議的並行數。

智慧方案固定為可預測的逐檔決策；進階區保留編碼器、系統資源、NAS 本機暫存與 Metadata 安全選項。

## 安全原則

- 預設保留所有原始影音。
- 先寫入帶有 `videocompressor-partial` 標記的暫存檔，驗證成功才改為正式檔名。
- 影片驗證編碼、解析度、音軌、字幕、時長與容量；音訊驗證 codec、時長、取樣率與聲道。WavPack 整合測試另會解碼後比對 32-bit float PCM。
- 若結果不比原檔小，移除暫存檔並保留原檔。
- 已存在的正式輸出不會覆寫。
- 「驗證後刪除原檔」預設關閉，啟用時會二次確認；SMB／NAS 刪除通常無法復原。
- 被分類為「相機母檔／可能 Log」的檔案永遠不參與自動刪除，即使使用者開啟刪除選項也一樣。

## 執行與建置

以下指令從儲存庫根目錄執行。
目前提供 Apple Silicon（M 系列）／macOS 26 以上版本。打包後的 App 已內建 FFmpeg、ffprobe、cwebp 與所有非系統動態函式庫，使用者不必安裝 Homebrew 或額外套件。支援的 CPU 架構與最低 macOS 版本取決於建置時的工具；打包腳本會依內建函式庫自動提高最低系統版本，並拒絕缺少必要編碼器或外部相依未完整搬移的產物。

以下套件只需安裝在**開發／建置電腦**（Swift 原始碼最低 macOS 14）：

```bash
brew install ffmpeg webp cmake rust
```

只有手動選用 Apple 硬體備用管線時，才需要支援硬體 HEVC 編碼與 Metal 的 Mac。

```bash
swift run --package-path macOS
```

打包腳本從根目錄的 [VERSION](../VERSION) 讀取發行版本，並在 `dist/macOS-<版本>/` 產生 App。

```bash
./macOS/scripts/build-app.sh
open "dist/macOS-$(cat VERSION)/影片歸檔壓縮器.app"
```

驗證搬移後不依賴 Homebrew（會在暫存目錄複製 App，並以沙箱禁止讀取 `/opt/homebrew`、`/usr/local`，實際編碼與解碼影片／音訊及轉換 WebP）：

```bash
python3 macOS/scripts/verify-bundled-runtime.py "dist/macOS-$(cat VERSION)/影片歸檔壓縮器.app"
```

建議第一次先用小型副本、關閉原檔刪除並使用「智慧中等壓縮」。完成後實際播放相機 Log 的暗部、膚色、高頻紋理與動態畫面，再處理大型 NAS 專案。

## RAW 相片封存（1.6.1）

三檔均以 DNG 1.7.1 容器及 JPEG XL 有損壓縮儲存感光資料，保留相機色彩、白平衡、有效裁切區域與 RAW 後製能力，不先顯影成 sRGB、不縮小原始可見解析度、不額外降噪或銳化。

| 方案 | JPEG XL distance | 七張專案樣本合計節省 | 用途 |
| --- | --- | --- | --- |
| 最高畫質／智慧最無損 | 0.2 | 70.9% | 較輕壓縮，重要素材與預期重修的專案 |
| 標準／智慧中等壓縮 | 0.5 | 85.9% | 一般完成專案，兼顧容量與後製 |
| 最佳容量／智慧極致壓縮 | 1.0 | 94.0% | 較強壓縮，少量重修的結案素材 |

這是五張 ARW 與兩張 DNG 的容量測試，並非每張照片的保證或視覺無損認證。三檔都不是無損；壓縮丟失的細節無法還原，極端暗部提亮與強烈調色的餘裕可能降低。DNG 需使用支援 1.7.1／JPEG XL 的後製軟體。已經去馬賽克的 Linear DNG 維持線性資料，不會恢復成原始 CFA。

支援工具可解碼的 ARW、CR2／CR3、NEF、RAF、ORF、RW2、PEF、DNG 等 RAW。輸出經感光資料完整解碼、原始可見尺寸、位深、黑白點、白平衡及拍攝 EXIF／GPS／XMP 驗證後，還必須至少比原檔小 5% 才發布壓縮 DNG；計算使用整數並包含完整中繼資料容量。未達門檻時封存原始檔名與內容，顯示「容量無改善」，未計為壓縮成功。未知相機、損壞或無法驗證的來源也會保留原檔。RAW 永遠不參與自動刪除。MakerNotes 與相機專屬軟體功能不保證完整保留。

輸出保留子目錄，檔名包含來源副檔名及方案，避免同名不同格式相撞。XMP 等專案側錄仍完整複製。RAW 工具固定版本見根目錄 `RAW-RUNTIME.json`，建置腳本會先編譯 DNGLab、JPEG XL，並附上 ExifTool 與授權。安裝者不需安裝任何工具。開發與測試：

```bash
zsh macOS/scripts/prepare-raw-runtime.sh
RAW_TOOLS_DIRECTORY="$PWD/dist/raw-tools/bin" RUN_RAW_TESTS=1 swift test --package-path macOS -j 2
# 指定真實相機 RAW 樣本
RAW_TOOLS_DIRECTORY="$PWD/dist/raw-tools/bin" RUN_RAW_TESTS=1 RAW_TEST_INPUT=/path/to/photo.NEF swift test --package-path macOS --filter RawImageTests.testAllRawRecipesEncodeAndDecode
```

若需要維持既有最低 macOS 版本，可將已驗證的媒體 runtime 目錄傳入 `MEDIA_TOOLS_DIRECTORY`（該 `Tools` 目錄旁需有完整 `Media-Licenses`）。打包會沿用其 FFmpeg、ffprobe、cwebp 與相依函式庫，同時保留授權。RAW 的 JPEG XL 工具另外從固定來源編譯，使用內建 PNG／zlib，避免建置機較新的 Homebrew 套件意外提高系統需求。最終最低版本仍由打包工具逐一核對 Mach-O 相依後決定。

## 容量預估（1.6.2）

RAW 掃描後會依方案估算輸出容量，最高畫質約保留來源的 55%、標準 35%、最佳容量 18%，並計入至少 160 KiB 的 DNG 容器／中繼資料開銷。這是根據真實 ARW 樣本與場景複雜度餘裕的保守模型，不是壓縮比例保證；未知相機、特殊 RAW 與未達 5% 縮減的檔案仍可能封存原檔。一般圖片仍採原容量的保守預估，附件按原容量計算。已完成項目使用真正的輸出位元組數，包含原檔複製的結果。狀態列的說明會提醒這些限制。
