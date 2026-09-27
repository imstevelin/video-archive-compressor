# GPU 加速 x265 軟體編碼：開發中

**歷史研究，已停止作為 App 交付方向（2026-09-28）**：使用者將目標改為
Metal 畫面處理搭配 CPU 軟體編碼，見 `../RENDERING-GOAL.md`。
以下保留原研究紀錄。未完成的 DCT 修改已保存至具名 Git stash，未整合 App。

## 目標與目前狀態

把編碼器的主要運算移到通用 Metal GPU 核心，維持軟體 HEVC 編碼；禁止使用 VideoToolbox 等固定功能編碼器。CPU仍處理必要的檔案／封裝／流程協調。這個目標**尚未完成**，不是把GPU縮放重新命名為GPU編碼。

目前第一階段直接修改x265 4.2的 `MotionEstimate::motionEstimate`，在 **full integer search** 分支，以Metal計算所有整數候選的SAD；x265採用這些數值決定運動向量。MVD位元成本、相同列優先遍歷與嚴格小於的tie規則保持CPU原演算法。次像素搜尋、SATD、模式決策、變換、量化及熵編碼仍在CPU；medium預設的hex搜尋尚未接入。沒有整合至App，也沒有修改已交付的1.4.7套件。

這是有意先固定演算法的正確性基準；**full搜尋不是medium原本的hex，不能拿兩者速度比較宣稱GPU加速**。

## 可重建來源

官方x265 tag4.2對應commit `e444744c03978c1fb4e037168967020cf2648427`，使用 `scripts/build-metal-x265.py` 克隆並驗證commit。源碼、可重現注入及Metal核心保留於本分支。GPL-2.0-or-later。

```sh
python3 scripts/build-metal-x265.py
clang++ -std=c++11 -O2 -I Research/GPU/X265 -I .build/x265-metal/source/source/encoder \
  Research/GPU/X265/test_metal_sad.cpp Research/GPU/X265/metal_sad.mm \
  -framework Foundation -framework Metal -o .build/x265-metal/test-metal-sad
.build/x265-metal/test-metal-sad
python3 Research/GPU/X265/compare_encoder.py --input /path/10bit.yuv \
  --size 320x180 --chroma i422 --range full --frames 24 --output /tmp/x265-metal-new
```

builder預設為10-bit獨立CLI／library；`--multilib`可建立8/10-bit共享函式庫。8/10-bit encoder與獨立FFmpeg整合已通過小尺寸正確性驗證；App整合及整體效能驗證待完成。開關為程序環境 `X265_METAL_ME=1`，預設關閉；同一binary以0與1比較。支援8/10-bit、最大64×64區塊、最大256×256候選窗口；超出範圍保留CPU且不算GPU工作。GPU初始化／配置／命令失敗會明確失敗，不偽裝成功。

每個worker持有獨立shared source/reference/output buffer。打包候選reference tile包含必要border，GPU命令完成前不重用。整數運算防止10-bit精度流失。GPU裝置名稱、呼叫數、候選數及非零command時間記錄到stderr；測試要求編碼過程真正執行GPU，並驗證完整HEVC檔案SHA相同。

## 初步證據（2026-09-28）

- M1上48個SAD網格、8/10-bit、矩形區塊、負運動向量、padded stride及最大差異值；10,800候選全部與獨立scalar CPU逐值一致。
- 合成320×192、10-bit420、24幀：CPU／GPU三輪HEVC位元流完全相同；GPU每輪10,498次呼叫／6,560,700個候選，command累計約0.42秒。完整CPU中位數0.226秒，GPU3.124秒，**GPU明顯慢**。
- Sony真實素材另以320×180、10-bit422、full range、24幀驗證；逐輪結果見同目錄JSON。
- 測試固定frame threads1／pools1／WPP off／no-info，以排除輸出非決定性。速度只是這個正確性配置，不代表正式App或全核效能。

## 仍需完成

1. 跨區塊／候選批次排程與更有效的GPU核心；消除每個PU立即wait，保留重建參考影格依賴。
2. 接入預設hex／其他搜尋、次像素與SATD；相同參數CPU對照，逐值與位元流驗證。
3. 逐步處理前瞻、模式分析、變換／量化／重建／迴路濾波等主要編碼工作。不可用添加無用濾鏡提高GPU利用率。
4. 8/10-bit multilib、獨立FFmpeg helper與App選項；清楚顯示實際GPU/CPU分工，不宣稱全部GPU。
5. 真實Sony4K422與Podcast完整流程交替測試，保留色彩／位深／音訊／品質；驗證暫停、恢復、取消、佇列與封裝App。只有證明收益後才預設開啟。

目前較慢的初版不是交付成果；後續以批次排程與實際x265核心運算繼續推進。

## 整幀AQ批次（2026-09-28，開發中）

新增 `X265_METAL_AQ=1`：每幀一次GPU提交，批次計算Y/Cb/Cr各AQ區塊的sum／sum-of-squares。`calcAdaptiveQuantFrame` 的 `acEnergyCu` 真正使用GPU結果，影響量化／weighted prediction統計；保留原CPU浮點Qp運算及更新次數。scope退出即撤銷快取，避免Frame重用／跨工作污染。

GPU整數統計與x265的var primitive相同：回傳 `sum | (ssd << 32)`，支援8/10-bit、mono／420／422／444、qg8與其餘qg16步距（包含qg32）；對422遵循原x265使用方形chroma區塊的行為，不自作修改成8×16。每worker資源獨立，AQ buffer與SAD buffer分開。

- 新增48個AQ整幀網格獨立scalar檢查，包含不足整區塊的尺寸／padding、極值與scope失效；全部逐值一致。
- Sony 320×180／10-bit422／full range、24幀，**預設hex搜尋**：CPU／GPU三輪完整HEVC SHA一致。每GPU輪24次AQ提交，5,760個區塊。
- 合成320×192／qg8：23,040個AQ區塊，CPU／GPU位元流相同。
- 小尺寸測例GPU仍慢，不能把AQ接入當作已完成加速或已移植完整編碼器。SAD運動搜尋仍需跨區塊排程／次像素／預設hex整合。

使用者正在Resolve剪輯。測試降低nice優先權（15），編譯限兩個工作；本輪仅做24幀小尺寸正確性驗證，沒有跑4K壓力測試。新增 `system_load.py` 同步記錄背景CPU、Resolve程序、load average、vm_stat記憶體及IOAccelerator整機GPU counters；程序名不記錄文件路徑。GPU是裝置總量，包含剪輯與測試，無法分離各程序。ps的CPU值為rolling取樣，load包含測試本身；pmset沒有警告紀錄也不等於保證沒有降頻。

所有本輪耗時標註 `background_editing=true`，不能作為穩定加速的證據。負載與正確性紀錄見 `aq-batch-2026-09-28.json`。

```sh
nice -n 15 python3 Research/GPU/X265/compare_encoder.py --input /path/sony-422-10bit.yuv \
  --size 320x180 --chroma i422 --range full --kernel aq --search hex \
  --background-editing --output /tmp/aq-test-new
```

## 8/10-bit FFmpeg整合（2026-09-28）

`build-metal-x265.py --multilib` 先建立10-bit private API，再連結8-bit公開API／共享庫。GPU核心用執行時depth參數，同時處理8與10-bit。独立FFmpeg建置於 `.build/gpu-encoder-ffmpeg`，目前App與原縮放helper保持原狀。

```sh
nice -n 15 python3 scripts/build-metal-x265.py --multilib
nice -n 15 python3 scripts/build-gpu-ffmpeg.py --metal-encoder
nice -n 15 python3 Research/GPU/X265/check_ffmpeg_encoder.py \
  --input8 .build/x265-metal/synthetic-8bit.yuv \
  --input10 .build/x265-metal/sony-422-10bit.yuv --output /tmp/ffmpeg-encoder-new
```

測試24幀小尺寸8-bit420 limited及Sony10-bit422 full，編碼器為libx265、軟體解碼（raw輸入）、GPU每幀AQ。兩種位深CPU／GPU的完整MP4 SHA皆一致；實際輸出位深、色度、range、幀數及AAC48kHz皆驗證。音訊為加入的測試音，**不是原始攝影錄音完整保留驗證**。本輪沒有測量FFmpeg速度，背景剪輯負載仍被記錄。

發現並修正CLI驗證陷阱：multilib預設output-depth8，input-depth10不足以保留10-bit。compare_encoder.py現明確指定output-depth並逐輪ffprobe驗證。早期未指定output-depth的multilib10測試其實是8-bit422，作廢；本次depthchecked報告才是10-bit422證據。舊single10bit CLI測試不受該預設陷阱影響。

FFmpeg configure不會正確解除pkgconf對非ASCII絕對路徑的跳脫；研究helper使用私有pkgconfig相對建置路徑解決，不修改Homebrew套件。Runtime以rpath選用本機自訂libx265；GPU AQ實際執行計數驗證選到自訂庫。Homebrew其他codecs仍需macOS26；未宣稱此helper可在macOS14分發。

完整證據：`multilib-ffmpeg-2026-09-28.json`。主要運動搜尋／次像素／模式決策／變換量化／熵編碼仍需移植；未達成完整GPU軟體編碼，不宣稱加速。

## 前瞻幀內預測／SATD／搜尋移植（2026-09-28）

`X265_METAL_INTRA=1` 將 `LookaheadTLD::lowresIntraEstimate` 的8×8 DC／planar／angular prediction、reference filtering、4×4 Hadamard SATD及候選模式搜尋移到Metal。每幀一次提交，每GPU threadgroup處理一個區塊；原CPU coarse-to-fine順序為DC、planar、5/10/15/20/25/30，再±2／±1，共12次成本計算，保留tie的嚴格小於規則與minus/plus在更新前計算的順序。GPU回傳原始成本與mode，CPU正常分支不再計算預測或SATD，只更新既有cost／AQ／row欄位及固定penalty。

這是**前瞻分析**移植，不是所有主編碼模式分析／運動搜尋的移植；後者仍待完成。GPU四個4×4 Hadamard的和與x265 SATD一致，沒有改用SAD近似。

`X265_METAL_VERIFY_INTRA=1` 使用額外35-mode GPU網格，逐區塊、逐模式與原x265 CPU primitives比較，再核對GPU選擇的mode／cost與原CPU coarse-to-fine結果；此模式做額外CPU/GPU工作，只供正確性驗證，不能測加速。未開驗證的正常GPU分支也以完整HEVC／MP4 SHA核對。

驗證：

- Sony小尺寸10-bit422、24幀，201,600個模式成本全部等於原CPU；GPU最終mode／cost也相同，完整HEVC相同。
- 8/10-bit的零值、最大值、兩種棋盤、梯度及隨機素材，6幀各10,080成本，CPU原始選擇與GPU一致。
- 正常分支的合成10-bit420及FFmpeg8-bit420／Sony10-bit422，完整HEVC／MP4 SHA一致，幀数、位深、range及AAC測試音訊正常。
- 原SAD與AQ的48+48 scalar回歸測試通過。

```sh
nice -n 15 python3 scripts/build-metal-x265.py --multilib
nice -n 15 python3 Research/GPU/X265/test_intra_encoder.py \
  --encoder .build/x265-metal/multilib/x265 --output /tmp/intra-extreme-new
nice -n 15 python3 Research/GPU/X265/check_ffmpeg_encoder.py --intra \
  --input8 .build/x265-metal/synthetic-8bit.yuv --input10 .build/x265-metal/sony-422-10bit.yuv \
  --output /tmp/ffmpeg-intra-new
```

FFmpeg研究helper動態連結自訂multilib，API版本未改，因此本輪重建multilib後即可驗證新核心。`compare_encoder.py --kernel intra`、`aq-intra`、`all` 分別啟用前瞻、AQ+前瞻、以及加上full-search SAD（最後一項仍需指定full才能觸發ME）。

負載仍在記錄，所有耗時為剪輯期間的觀察值，小尺寸測試方向反覆，不作穩定加速結論。App尚未替換；完整GPU軟體編碼、代表性速度、source音訊與最終封裝仍待完成。原始證據：`intra-batch-2026-09-28.json`。


## 2026-09-28：四張前瞻半像素影格由 GPU 產生

`X265_METAL_LOWRES=1` 將 `Lowres::init` 的 `frameInitLowres` 及 HME／temporal-filter 使用的 `frameInitLowerRes` 移至 Metal compute。每個執行緒產生一個位置的四種相位，逐次帶進位的平均與原 C／NEON primitive 相同；沒有改成一次平均，也沒有使用硬體編碼器。一次 dispatch 產生四張平面，工作執行緒私有共享緩衝區同步完成後複製回原 x265 平面。邊界延伸與 host 複製仍在 CPU。

支援 8/10-bit、目的尺寸 1..4096；不支援的請求回原 CPU primitive，GPU 執行失敗則明確中止。`X265_METAL_VERIFY_LOWRES=1` 用原 x265 primitive 計算獨立平面，逐像素比較四張結果；正常路徑不做這份 CPU 計算。此驗證開關只用於正確性，不能用其耗時計算加速比。

驗證結果：

- 36 個 scalar 像素網格：8/10-bit、奇數尺寸、全最大值、棋盤、隨機資料、填充 stride；四平面逐值相同且輸出 padding／guard 未改動。原 SAD／AQ 回歸亦通過。
- 128×96、六幀極值／梯度／隨機資料：每個位深 73,728 個前瞻像素均等於原 primitive，完整 HEVC 相同。
- 960×544 HME、六幀：每個位深兩層共 3,916,800 個前瞻像素均相同，12 次 GPU 產生記錄，完整 HEVC 相同。x265 在低於 540p 的素材自動停用 HME，因此比較工具會拒絕使用該尺寸冒充兩層驗證。
- 正常非診斷 FFmpeg 路徑：8-bit420 與 Sony 小尺寸 10-bit422，全程啟用低解析度 GPU 產生＋GPU AQ＋GPU 幀內前瞻分析，CPU/GPU MP4 SHA 一致；24 幀、位深、色度、range 與合成 AAC 測試音訊通過。未驗證原素材音訊。

```sh
nice -n 15 python3 scripts/build-metal-x265.py --multilib
nice -n 15 python3 Research/GPU/X265/test_intra_encoder.py --lowres --hme --size 960x544 \
  --encoder .build/x265-metal/multilib/x265 --output /tmp/lowres-hme-new
nice -n 15 python3 Research/GPU/X265/check_ffmpeg_encoder.py --lowres --intra \
  --input8 .build/x265-metal/synthetic-8bit.yuv --input10 .build/x265-metal/sony-422-10bit.yuv \
  --output /tmp/ffmpeg-lowres-new
```

原始結果及背景 CPU／GPU／記憶體／thermal 觀察存於 `lowres-batch-2026-09-28.json`。本輪期間使用者正在剪輯，測試採 nice15、建置 j2；所有耗時只作觀察，不證明加速。主編碼運動搜尋、subpel、transform／quantization、重建、熵編碼與軟體解碼仍需 GPU 化；App 尚未替換，完整目標保持未完成。


## 2026-09-28：降採樣與前瞻邊界延伸合併 dispatch

本輪取代上一輪 GPU 降採樣後再 CPU `extendPicBorder` 的流程。`vac_metal_lowres` 新增 marginX/Y，GPU 以夾住的影格座標直接產生四相位像素及左／右／上／下邊界，單次 dispatch 同時完成兩項像素工作。主體及邊界結果複製回 x265；stride 尾端原本不屬於有效像素的對齊資料，依原 `extendPicBorder` 的整列拷貝行為，從首／末主體列保留並複製至上下 margin。正常 GPU 路徑不再呼叫 CPU 前瞻 `extendRowBorder` 或 `extendPicBorder`。未啟用／不支援的路徑仍執行原 primitive 及原邊界函式。

`X265_METAL_VERIFY_LOWRES=1` 的 oracle 改為原 CPU 降採樣＋原邊界延伸，逐值比較完整 stride、四平面及上下 margin；驗證日誌新增 `border_pixels`。一層與 HME 二層 8/10-bit 的完整 HEVC、正常 FFmpeg 8-bit420／Sony 10-bit422 的完整 MP4 仍相同。獨立 scalar 測試擴增至 108 組，包含 margin 0/5/73、窄／奇數影格、三種值分布、不同首末列尾端值及 guard；原 SAD/AQ 48+48 回歸通過。重現命令沿用上一節，新增 evidence 為 `lowres-border-2026-09-28.json`。

這只是前瞻影格產生階段的合併，沒有改動主編碼或硬體編碼器。Host 複製仍存在，未宣稱 zero-copy 或整體加速。使用者仍在剪輯；建置 j2、測試 nice15，背景負載載於 JSON。完整 GPU 軟體編碼及 App 整合仍未完成。


## 2026-09-28：原運動搜尋的單／三／四候選 SAD 移至 GPU

`X265_METAL_CANDIDATES=1` 新增任意參考 tile 的 SAD 核心，保留 caller 給定順序。MotionEstimate 的直接單 SAD、sad_x3、sad_x4 呼叫改經 wrapper，包含原 hex／dia／umh／star 搜尋的該類候選與 bufSAD。每個 GPU command 支援 1..4 個候選，GPU 做差值絕對值與 reduction；CPU 保留原 MV cost、邊界判斷、搜尋順序與 tie 規則。沒有改成全域 full search，也沒有改預設搜尋方法。

`X265_METAL_VERIFY_CANDIDATES=1` 對每個 GPU 結果呼叫原 x265 單／三／四 SAD primitive 並逐值比對。setSourcePU 分別標記 lookahead 與正式 Yuv 編碼 PU；`main_candidates` 計數可證明正式編碼已消費 GPU 結果。這不是所有主編碼計算：subpelCompare 經 function pointer 的 SAD/SATD、interpolation、SEA 的特殊分區 primitive、transform／quantization／重建／熵編碼仍在 CPU。原 full-search cost grid 與新批次開關相互獨立。

此小批次原型保持預設停用，不適合直接交付作為加速設定。128×96 六幀 10-bit 極值測試雖完整 HEVC 相同，卻有 15,764 次同步 dispatch、49,598 個候選（31,047 個正式編碼候選），整體觀察耗時約 2.93 秒，CPU 約 0.070 秒；command GPU 時間合計约 0.566 秒。背景剪輯使時間不可視為隔離基準，但數量及等待成本明確要求下一階段擴大批次或重用同一 PU 的成本，不能以這個實作宣稱加速。

```sh
nice -n 15 python3 scripts/build-metal-x265.py --multilib
nice -n 15 python3 Research/GPU/X265/test_intra_encoder.py --candidates --lowres \
  --encoder .build/x265-metal/multilib/x265 --output /tmp/candidates-extreme-new
nice -n 15 python3 Research/GPU/X265/check_ffmpeg_encoder.py --candidates --lowres --intra \
  --input8 .build/x265-metal/synthetic-8bit.yuv --input10 .build/x265-metal/sony-422-10bit.yuv \
  --output /tmp/ffmpeg-candidates-new
```

GPU runtime 每個工作執行緒私有緩衝區，同步完成前不重用；每個 reference 只複製原 caller 已可讀的區域，沒有提前讀尚未重建的參考列。8/10-bit、最大 64×64 的支援範圍外回原 CPU；GPU 命令失敗明確中止。144 組獨立 scalar 候選測試（含 1/3/4、非方形、重複/tie、guard）及原 lowres/SAD/AQ 回歸通過。8/10-bit 六幀 encode 的每次 SAD 原 primitive 比對與完整 HEVC SHA 通過。App 不變，完整 GPU 軟體編碼未完成。

正常 FFmpeg 8-bit420 與 Sony 小尺寸 10-bit422（24 幀及合成 AAC tone）也通過；完整 MP4 與 CPU SHA 一致、main_candidates > 0，格式／range／幀數正常。完整結果見 `motion-candidates-2026-09-28.json`。GPU 小批次未得到速度改善，後續必須處理每 PU/參考的成本重用與較大批次，不能將本輪成果標成已完成或直接置換 App。


## 2026-09-28：單次 motionEstimate 的 GPU SAD 成本重用

`X265_METAL_CANDIDATE_CACHE=1` 搭配候選 GPU 開關，以單次 `MotionEstimate::motionEstimate` 為 scope。來源指標、來源 stride、尺寸及位深都符合 scope 時，才依參考 tile 指標＋參考 stride 重用已由 GPU 算出的整數 SAD；同一批的重複指標也只計算一次。只 dispatch 缺少的成本，再按照原 caller 候選順序填回；全部命中時不送 GPU command。沒有以 CPU 重新計算 SAD 來假冒 GPU 路徑。

RAII 在所有 return 路徑清除 scope。快取不跨 PU／參考搜尋／影格或 Frame pool；參考內容須在 scope 內保持不變，沒有以指標永久判定影格相同，也沒有提前讀更多參考像素。來源不符時只執行一般 GPU 批次，不污染快取。巢狀 scope 明確拒絕。CPU 與原未啟用快取的 GPU 路徑保持原行為。此處只重用已算出的成本，未新增大型預取網格、變更搜尋策略或完成 subpel／熵編碼 GPU 化。

獨立測試涵蓋重複／全部命中、不同來源、不同 reference stride、結束 scope 後修改同一來源／參考位址、scope 外再次修改內容；每筆輸出都以 scalar 真值比對。原 144 candidate、108 lowres、48 SAD 及48 AQ 回歸測試通過。`X265_METAL_VERIFY_CANDIDATES=1` 仍對包括命中在內的每次 wrapper 結果呼叫原 x265 SAD 比對。快取日誌新增 scopes／queries／hits／skipped_commands，以結構性計數證明工作重用，不能只靠觀察耗時宣稱改善。

重現命令是在上一節兩個編碼測試各加 `--candidate-cache`；FFmpeg helper 可加 `--frames 6` 以減少剪輯期間負載（預設仍24幀）。原始素材維持唯讀；App未更新，所有效能時間在背景剪輯負載下只作觀察。

同一新版 multilib 的 8/10-bit 極值素材，CPU、GPU 未啟用快取與 GPU 啟用快取完整 HEVC SHA 相同；啟用時每次包括命中的 SAD 均通過原 primitive 比對。8-bit dispatch 15,631→15,559（少0.461%），10-bit 15,764→15,695（少0.438%）。這顯示單次搜尋重複候選太少，純 memoization 不足以解決同步等待；後續須處理更大的候選成本批次／安全參考範圍，而不能宣稱此快取已得到實用加速。FFmpeg 六幀 8-bit420／Sony10-bit422，含合成 AAC tone、所有已完成 GPU 階段及 scope 快取，完整 MP4 SHA 與 CPU 相同，GPU 正式編碼及命中／跳過 command 計數均為正。證據 `motion-cache-2026-09-28.json`。


## 2026-09-28：局部候選成本預先批次計算

`X265_METAL_CANDIDATE_TILES=1` 搭配候選及 scope 快取，在同一次 `motionEstimate` 內遇到尚未計算的整數候選時，以該候選為中心（左／上4，右／下3）產生最多8×8的 SAD grid。GPU 同時計算整個 grid，後續原 hex／其他搜尋的單／三／四候選查表取得成本。首次版本以 MV 下界對齊固定 grid，常令 hex 鄰近點跨區；最終改為首次查詢中心，避免這種固定邊界。搜尋順序、MVCost、嚴格 tie 判斷仍由原程式執行，没有替換成 full-search 搜尋策略。

reference scope 在原 motionEstimate 取得 fref／stride 後綁定 mvmin/max；只有參考 stride 相同、指標位移可唯一還原為界限内的 (x,y)、且界限寬度小於 stride 時才預先算 grid。每個 grid 裁切至原 x265 MV 界限，未讀取界限外的額外候選或尚不可用的參考列；超界或無法還原的原 caller 查詢走原單／三／四 GPU tile 路徑。scope 在所有 return 清除，沒有跨幀假定同址內容相同。支援範圍外的 CPU fallback 尚在，因此仍不是全部 GPU 編碼。

獨立 scalar 驗證逐一查詢 grid 的每個成本，含負座標、裁切角落、界限外單次 GPU fallback、8/16/64 方塊、8/10-bit及同位址不同內容的新 scope。原 cache identity、144 candidate／108 lowres／48 SAD／48 AQ 回歸通過。編碼診斷仍用原 x265 primitive 驗證所有實際採用的成本，而非只比較最終 mode。

測試工具 `--candidate-tiles` 自動啟用候選＋scope 快取；`tile_calls/tile_costs/tile_gpu_seconds` 與所有 candidate_calls（包括預先計算 grid）一併記錄，不能只以 skipped_commands 冒稱沒有 GPU command。較多預先算出的成本可能增加 GPU 工作量，必須同時看呼叫數及實際結果；背景剪輯期間的時間仍不作隔離加速證明。App尚未替換，主編碼 subpel/transform/quantization/重建/熵編碼與解碼仍未GPU化。

最終 centered 版本在同一 multilib 的CPU／原逐批 GPU／tiled GPU比較中，8/10-bit六幀極值完整 HEVC SHA 相同，所有實際採用的 SAD 與原 primitive 一致。正常 FFmpeg六幀8-bit420／Sony小尺寸10-bit422含合成AAC tone完整MP4亦與CPU相同。所有dispatch（prefetch＋剩餘直接batch）計數約減半，但預算成本更多，仍未比CPU快；觀察時間在剪輯／診斷負載下不證明穩定加速。證據及精確計數 `motion-tiles-2026-09-28.json`。尚需降低每PU/參考搜尋的command與host成本，並完成其餘GPU編碼階段；App未更新。


## 2026-09-28：完整成本區塊儲存與查表

GPU預先計算的最多64個成本改以 `CandidateTile` 一個連續陣列儲存，不再逐點插入樹狀map。每次查詢從最新小區塊直接找座標；逐筆GPU fallback成本仍使用原scope map。容量由各工作執行緒重用，scope結束清空有效項目，保留的容量不代表成本仍可用。reference重新綁定會清除兩種快取；新增同scope參考位址偏移的scalar驗證，避免誤用舊區塊的相同座標。

本輪unit保留所有負座標／裁切／guard／scope重用測試，並檢查reference rebind。8/10-bit極值六幀每次實際使用成本與原primitive相同，完整HEVC相同；相較上一版centered grid的dispatch、computed costs、main costs、tile calls及tile costs完全相同，證明没有改預算候選或搜尋策略。正常FFmpeg六幀8-bit420／Sony小尺寸10-bit422含合成AAC tone，完整MP4與CPU相同。

這移除了每個GPU grid最多64次map插入的CPU管理工作，但不降低GPU同步command數；觀察時間包含背景剪輯與診斷，不聲稱隔離加速。原始結果 `motion-tile-store-2026-09-28.json`，重現命令沿用 `--candidate-tiles`。現有GPU原型仍慢於CPU，主編碼subpel/transform/quantization/重建/熵編碼與解碼還未GPU化，App尚未更新，完整目標未完成。


## 2026-09-28：主編碼亮度次像素插值與 SAD/SATD

`X265_METAL_SUBPEL=1` 在 `MotionEstimate::subpelCompare` 的非色度 SAD／SATD 路徑，將亮度四分之一像素插值及兩種成本交給 Metal。在同一 command 先產生預測像素，再以4×4 Hadamard計算 SATD及 SAD，GPU reduction得出兩種成本。正常路徑直接回傳選定成本，不做原CPU luma_hpp/vpp/hvpp或CPU distortion。原MV cost、搜尋順序與tie仍由CPU執行。

實作保留x265 8-tap係數、pp帶進位取整、hps的14-bit internal precision／8192偏移、vsp final shift／clip，不改為浮點或近似filter。只複製本次實際相位所需的參考區域：零相位不增加halo，水平／垂直相位各增加原8-tap的左上3／右下4；未為尚未請求的其他相位提前讀额外halo。支援8/10-bit、4的倍數尺寸且最多64×64；含chroma SATD、其他比較器或不支援尺寸回CPU原路徑。GPU執行失敗明確中止。

`X265_METAL_VERIFY_SUBPEL=1` 另外執行原x265插值與NEON SAD/SATD，逐像素及兩個成本比較，成功後仍回GPU成本。此診斷時間含CPU工作，不可作加速證據。獨立 `test_subpel.cpp` 以integer插值及Walsh矩陣oracle檢查576組（所有16相位×8/10-bit×6種含矩形尺寸×隨機／极值／梯度），每個像素及成本均一致。实际8/10-bit六幀診斷同時啟用所有已完成GPU階段，完整HEVC與CPU SHA一致；正常FFmpeg六幀8-bit420／Sony小尺寸10-bit422含合成AAC tone完整MP4亦一致。

```sh
nice -n 15 python3 scripts/build-metal-x265.py --multilib
nice -n 15 python3 Research/GPU/X265/test_intra_encoder.py --subpel --verify-subpel --candidate-tiles --candidates --lowres \
  --encoder .build/x265-metal/multilib/x265 --output /tmp/subpel-extreme-new
nice -n 15 python3 Research/GPU/X265/check_ffmpeg_encoder.py --frames 6 --subpel --candidate-tiles --lowres --intra \
  --input8 .build/x265-metal/synthetic-8bit.yuv --input10 .build/x265-metal/sony-422-10bit.yuv \
  --output /tmp/ffmpeg-subpel-new
```

本輪仍是一相位一個同步command；10-bit極值六幀共有19,541次次像素GPU呼叫，2,471,360個預測像素，耗時觀察約7.86秒／CPU約0.056秒（背景使用與診斷，非隔離速度比較）。這證明此小批次原型尚未實用加速；後續需要安全的相位批次或scope成本重用，不能直接加入App當成優化完成。证據 `subpel-luma-2026-09-28.json`。主編碼含chroma的路徑、lowresQPelCost、主搜尋決策、transform／quantization／重建／熵編碼及解碼仍需GPU化；App未更新，完整目標未完成。


## 2026-09-28：次像素成本及預測像素的搜尋 scope 重用

`X265_METAL_SUBPEL_CACHE=1` 在單次 motionEstimate 的 immutable 來源／參考 scope 內，依參考指標＋stride＋x/y相位，保存已由GPU計算的兩種成本及tight預測像素。來源指標、來源stride、尺寸與位深須符合scope；命中直接提供同一GPU結果，不重算CPU成本，也不送command。保留像素讓 `X265_METAL_VERIFY_SUBPEL=1` 即使命中，也能對原x265的每個預測像素及SAD/SATD核對。

各worker使用自己的slot/vector，結束scope或reference rebind時有效數歸零，容量可重用。沒有跨PU或Frame pool按指標永久快取；scope外及來源不符仍執行原單相位GPU路徑。未提前計算其他相位或增加參考halo。新scope可只啟用subpel＋subpel cache，不必啟用integer候選GPU。原CPU設定預設仍停用。

獨立測試涵蓋全部16相位、來源／參考stride不符、保存的預測像素、reference rebind、同位址不同內容的新scope與scope外請求；每個命中結果對比未啟用快取的GPU成本及像素，再保留原576組scalar逐像素及Walsh成本oracle。重現原次像素測試時加 `--subpel-cache`（自動啟用subpel），診斷加 `--verify-subpel`。記錄queries/hits及實際subpel_calls，避免只看時間或把命中等同整體GPU編碼已完成。

此scope只覆蓋motionEstimate；其他入口例如refineMV沒有建立同一scope時不重用。Chroma／lowresQPelCost等仍在CPU。使用者背景負載仍在記錄，實際完整GPU軟體編碼及App交付尚未完成。

同一multilib的CPU／未啟用快取GPU／啟用快取GPU之8/10-bit六幀完整HEVC SHA一致，所有命中亦通過原x265逐像素及兩種成本比對。8-bit subpel commands 20,530→18,505（少9.86%，命中2,025），10-bit 19,541→17,301（少11.46%，命中2,240）；命中數精確等於減少的command數。正常FFmpeg六幀8-bit420／Sony10-bit422及合成AAC tone完整MP4與CPU一致。仍慢於CPU，這只能證明較少重複command，無法取代較大相位批次、主編碼其餘GPU階段與代表性全流程驗證。證據 `subpel-cache-2026-09-28.json`。


## 2026-09-28：相同參考讀取範圍內的次像素相位批次

`X265_METAL_SUBPEL_BATCH=1` 搭配subpel scope cache，在同一command計算尚未快取的相位。只以当前請求已需讀取的halo為依據：零相位只算原一相位；水平非零／垂直零時可算四個水平相位；垂直非零／水平零時可算四個垂直相位；兩者非零時可算16種。已算過的相位跳過。没有因批次增加source或reference讀取範圍，也未靠猜測參考列ready來提前讀其他halo。

每個相位的預測及SAD/SATD使用原GPU核心，prediction→distortion間明確buffer barrier，phase各有buffer offset；所有相位同一command完成後保存成本及預測像素。原CPU搜尋順序／MVCost／tie不變；快取命中仍可診斷逐像素比較。單一scope及reference rebind生命週期沿用上一節。

独立576組scalar pixel/Walsh oracle改為實際啟用batch scope，所有尺寸、8/10-bit、16相位的被請求結果逐值相同；另驗證其他預先算出的相位後續命中，與單相位GPU像素／成本一致。原source/stride/rebind/scope同址重用驗證通過。

同一multilib的cache-only與batch六幀極值8/10-bit，完整HEVC與CPU SHA相同，所有被採用預測與兩種成本與原x265 primitive一致；正常FFmpeg六幀8-bit420／Sony小尺寸10-bit422及合成AAC tone完整MP4亦相同。工具 `--subpel-batch` 自動啟用subpel與cache，其餘命令沿用上一節；新增batched_commands／computed_phases，既記錄較少command，也記錄增加的預算相位，不以cache hits冒充運算量減少。

背景負載及诊断使時間不能視為隔離速度；小片段仍顯著慢於CPU，App未更新。完整GPU軟體編碼所需的chroma、lowres fractional、主決策、transform/quantization/重建/熵編碼及解碼仍未完成。證據 `subpel-batch-2026-09-28.json`。


## 2026-09-28：次像素色度4-tap插值及 SATD

`X265_METAL_CHROMA=1` 在含chroma SATD的主編碼次像素搜尋，將Cb／Cr插值及SAD/SATD交給Metal，使用原8種相位的4-tap係數、14-bit internal precision、hps/vsp偏移／取整與clip；沒有使用浮點近似。原luma核心共用dispatch，shape新增taps=8/4，source/reference margin依tap數精確設定（色度左上1／右下2），未擴大到8-tap halo。正常主編碼GPU路徑回luma選定成本＋Cb／Cr SATD，原CPU主搜尋順序與MV cost未改。

GPU色度不沿用亮度scope快取（來源及尺寸不同），本輪仍每個plane一個同步command；批次與cache只作用於luma，色度phase0..7／尺寸4倍數且<=64。含不支援色度尺寸時仍回原CPU路徑。只有啟用色度成本的設定才可驗證此功能，使用 `--subme 3`，原medium的subme2没有改為3。

獨立 `test_chroma.cpp` 的2304組（8/10-bit、全部64相位、6種矩形尺寸、隨機／極值／梯度）逐像素及scalar Walsh SAD/SATD一致；原576組luma及phase cache/batch/rebind回歸通過。主編碼診斷 `--verify-subpel` 對含色度的完整原x265 combined cost核對；luma non-chroma路徑仍逐像素及兩種成本核對。這不是chroma在所有主RDO重建／transform路徑的GPU化，只涵蓋subpelCompare內的預測與成本。

```sh
nice -n 15 python3 scripts/build-metal-x265.py --multilib
nice -n 15 python3 Research/GPU/X265/test_intra_encoder.py --gpu-chroma --subme 3 --subpel-batch --verify-subpel --candidate-tiles --candidates --lowres \
  --encoder .build/x265-metal/multilib/x265 --output /tmp/chroma-extreme-new
nice -n 15 python3 Research/GPU/X265/check_ffmpeg_encoder.py --frames 6 --gpu-chroma --subme 3 --subpel-batch --candidate-tiles --lowres --intra \
  --input8 .build/x265-metal/synthetic-8bit.yuv --input10 .build/x265-metal/sony-422-10bit.yuv \
  --output /tmp/ffmpeg-chroma-new
```

新增chroma_calls/pixels/gpu_seconds，要求實際色度GPU活動不能只靠luma的device訊息。此原型增加大量plane同步等待，仍慢於CPU，需合併Cb/Cr與後續批次，不能當作實用加速成果加入App。負載照常記錄，完整GPU主決策、lowres fractional、transform/quantization/重建/熵編碼及解碼仍未完成，App未更新。

8/10-bit極值六幀主編碼原combined-cost診斷通過，完整HEVC SHA與CPU相同。正常FFmpeg六幀8-bit420／Sony10-bit422及合成AAC tone完整MP4也相同；格式、range、位深及幀數正常，實際chroma_calls均為正（8-bit55,642／10-bit4,588）。這些是小尺寸正確性素材而非4K效能證明，耗時記錄含背景負載，新增色度原型仍明顯慢於CPU。證據 `subpel-chroma-2026-09-28.json`。


## 2026-09-28：Cb/Cr成對提交

`X265_METAL_CHROMA_PAIR=1` 搭配色度GPU開關，在同一command encoder中依序產生Cb及Cr預測與各自SAD/SATD，phase及4-tap halo沿用原請求。source/reference/prediction/output用各平面独立offset；prediction→distortion間明確buffer barrier。一個GPU完成等待取代原兩個plane各一次完成等待，主編碼回傳luma成本＋Cb SATD＋Cr SATD。pair停用／不支援時仍走原單plane GPU路徑，再依原支援範圍回CPU；没有變更subme、搜尋、MV cost或CPU品質設定。

`test_chroma.cpp` 對2304組相位／位深／尺寸／值分布增加互補的第二組來源及參考，分别比較兩個plane的全部預測像素與SAD/SATD，防止混用offset或來源。原primary scalar pixel/Walsh oracle繼續檢查；pair結果與各plane單獨GPU結果逐值一致。`chroma_pairs` commands／planes另記錄，chroma_calls仍代表總色度command數（包括paired與單plane），chroma_pixels代表兩個plane的實際總像素。

重現原chroma編碼測試改加 `--chroma-pair`（自動啟用chroma＋luma，仍需subme3才能實際觸發），其餘診斷／批次參數相同。背景使用時的耗時仍不作隔離速度比較；這只是减少同步等待，未完成整體GPU軟體編碼。App未更新，lowres fractional、主決策、transform/quantization/重建/熵編碼及解碼仍待移植。

8/10-bit六幀極值原x265 combined-cost診斷與完整HEVC SHA通過；與上一版單plane原始紀錄對照，chroma command精確減半，實際chroma pixels及bitstream相同。正常FFmpeg六幀8-bit420／Sony10-bit422含合成AAC tone完整MP4與CPU及上一版一致，色度command也減半而像素量相同。此結構性減少不需要以混雜負載的時間推論；時間仍記錄且整體慢於CPU。證據 `subpel-chroma-pair-2026-09-28.json`，App未更新，完整GPU軟體編碼未完成。


## 2026-09-28：搜尋範圍內的成對色度快取

成對色度路徑搭配 `X265_METAL_SUBPEL_CACHE=1`，在既有 immutable motion scope 內重用已完成的GPU預測與兩平面SAD/SATD。色度使用獨立cache，不以亮度來源或尺寸做key；兩個source、兩個reference、各stride、寬高、位深及x/y phase全部相同才命中。結束scope或reference rebind清除有效範圍，scope外仍直接GPU計算。保存緊密排列的兩個prediction，其他GPU路徑覆寫共享buffer不會破壞快取；vector容量重用，舊scope的內容不可存取。

沿用 `--chroma-pair --subpel-batch --subme 3` 的測試命令，新增chroma_cache_queries/hits計數。命中省去整個pair command與同步等待，不預算額外相位，也不改搜尋順序或MVCost。獨立2,304組逐像素／成本測試另檢查重複請求、共享buffer被覆寫、reference重新綁定、同址跨scope換來源內容。完整GPU主決策、lowres fractional、transform/quantization/重建/熵編碼及解碼仍未完成，App未更新；背景剪輯下的耗時不能作隔離加速證明。

8/10-bit六幀極值診斷與完整HEVC SHA一致；色度pair commands為24,430／22,811，原請求27,978／26,232，命中3,548／3,421，省去約12.68%／13.04%的色度提交。FFmpeg六幀8-bit420及Sony小尺寸10-bit422完整MP4與CPU及上一版相同，實際命中也為正，位深／range／幀數及合成AAC正常。比較只使用結構計數和完整輸出，不以不同負載的時間作加速證明。證據 `subpel-chroma-cache-2026-09-28.json`。


## 2026-09-28：lookahead次像素預測與成本核心

`X265_METAL_LOWRES_QPEL=1` 將 `ReferencePlanes::lowresQPelCost` 的8×8預測与SAD/SATD交給Metal。奇數qpel位移依原x265取得兩個half-pel plane/offset，以 `(a+b+1)>>1` 產生像素；偶數位移傳同一block兩次，結果逐值等於原參考。GPU同一核心產生64個預測值、差值、4個4×4 Hadamard SATD以及SAD歸約，不需要prediction與distortion間的第二個dispatch。CPU仍推導原MV對應的plane及offset，保留原搜尋順序、MVCost与tie處理；此項沒有改用完整窗口暴力搜尋。

`X265_METAL_VERIFY_LOWRES_QPEL=1` 以原x265 pixelavg及SAD/SATD primitive逐像素及被請求成本核對。新工具 `--lowres-qpel` 控制此項、明確清除CPU對照的開關；CLI搭配 `--verify-lowres` 開啟次像素診斷。独立 `test_lowres_cost.cpp` 使用整數平均及scalar Walsh oracle，涵蓋294組8/10-bit、負／正／奇／偶MV、随机／極值／梯度、不連續stride。主流程支援normal/HME兩層之原8×8成本，`lowresMC` 的其他prediction用途尚未移植。

```sh
nice -n 15 python3 scripts/build-metal-x265.py --multilib
nice -n 15 python3 Research/GPU/X265/test_intra_encoder.py --lowres-qpel --lowres --candidates --candidate-tiles --subpel-batch --verify-subpel --chroma-pair --subme 3 --encoder .build/x265-metal/multilib/x265 --output /tmp/lowres-qpel-new
nice -n 15 python3 Research/GPU/X265/check_ffmpeg_encoder.py --frames 6 --lowres-qpel --lowres --intra --candidate-tiles --subpel-batch --chroma-pair --subme 3 --input8 .build/x265-metal/synthetic-8bit.yuv --input10 .build/x265-metal/sony-422-10bit.yuv --output /tmp/ffmpeg-lowres-qpel-new
```

單一成本仍需同步command；此輪新增GPU運算覆蓋，不能推論整體加速，後續要將搜尋與成本批次化。低優先序、短片段、系統負載／thermal記錄沿用既有工具，剪輯時的耗時不作隔離速度證據。主決策、transform/quantization/重建/熵編碼與解碼仍CPU，完整GPU軟體編碼與App整合未完成。

完整8/10-bit六幀極值診斷與HEVC SHA通過，實際成本calls為10,248／10,258；FFmpeg六幀8-bit420及Sony小尺寸10-bit422含合成AAC tone完整MP4與CPU及前版完全相同，GPU costs為21,952／46,560。另960×544六幀HME兩層診斷與完整HEVC SHA通過（每位深12個downsample frames），實際GPU costs為547,582／549,004；HME小片段仍明顯慢於CPU，這些數據顯示需要合併候選搜尋工作，不能解讀成加速成功。證據 `lowres-qpel-2026-09-28.json`。


## 2026-09-28：lookahead搜尋候選批次

`X265_METAL_LOWRES_QPEL_BATCH=1` 搭配lowres qpel GPU開關，把原 `MotionEstimate::motionEstimate` lowres分支的半像素鄰點一次提交、四分之一像素中心及鄰點另一次提交。CPU按原順序建立有效MV清單，完全保留原y範圍跳過條件、半像素後更新中心、SAD→SATD轉換、MVCost以及strict `<` tie。沒有計算額外鄰點，也沒有改搜尋方式或品質設定。未啟用／不支援時原單成本API按原序逐項處理。

每批1..9個candidate，各一個64-thread GPU group，source共用，兩個half-pel reference、prediction、SAD/SATD各有candidate offset。所有group一次dispatch、一次wait，原整數平均／Hadamard核心不變。新增lowres_qpel_candidates及batched_commands，命令數與實際運算候選數分别記錄；單成本也計入候選數。批次診斷直接呼叫原CPU pixelavg和cost primitive核對每candidate的完整64像素及被採用metric，不會因驗證額外發GPU command。

`test_lowres_cost.cpp` 保留294組獨立scalar平均／Walsh oracle，另覆蓋1..9不同candidate數的2,646批（13,230預測），8/10-bit、非tight strides、負／正／奇偶MV、隨機／極值／梯度以及CPU輸出陣列guard；每個candidate的完整預測及兩個cost都由獨立oracle核對。

原單成本CLI／FFmpeg測試命令將 `--lowres-qpel` 換為 `--lowres-qpel-batch`（自動啟用前者），HME用 `test_intra_encoder.py --size 960x544 --hme --lowres --lowres-qpel-batch`，其餘參數維持。测试仍低優先序、短片段，負載／thermal記錄；不同負載的耗時不能支持隔離加速結論。CPU主決策／MVCost、lowresMC其他用途、transform/quantization/重建/熵編碼与解碼仍未移植，完整GPU軟體編碼及App整合未完成。

完整8/10-bit六幀極值診斷及HEVC SHA一致，原10,248／10,258項成本仍逐項計算，但commands均降至3,144（約69%減少）。FFmpeg六幀8-bit420／Sony小尺寸10-bit422含合成AAC完整MP4與CPU及上一版相同，cost候選數保持21,952／46,560，commands降至9,172／14,640。960×544六幀HME兩層原primitive診斷及完整HEVC SHA亦通過；8/10-bit commands由547582／549004降至167896／167874，候選數不變。結構性减少得到驗證，但整體仍慢於CPU；背景負載／診斷使耗時不能作隔離加速證據。記錄 `lowres-qpel-batch-2026-09-28.json`。


## 2026-09-28：主編碼亮度與色度共同提交

`X265_METAL_SUBPEL_FUSED=1` 搭配subpel及chroma開關，`subpelCompare` 在含chroma SATD的候選比較，把當次luma與Cb/Cr的插值和SAD/SATD放在同一command、一次wait。三個plane各有獨立來源／參考stride、寬高、tap數、phase、halo與buffer offset，沿用原8-tap luma及4-tap chroma整數核心、prediction→distortion明確barrier。正常返回選定luma metric＋Cb SATD＋Cr SATD；原搜尋、MVCost、tie及subme不變。

本路徑只算請求的三個phase，没有沿用分開路徑的預算相位與cache；因此需同時比較總command與實際pixel工作量。unsupported仍回既有分開GPU路徑及原CPU範圍，非chroma比較維持既有luma路徑。新的fused commands／planes／pixels／gpu_seconds與既有counter分開，工具在fused模式明確要求實際三平面GPU活動，同时記錄仍發生的分開路徑（可為0）；不能以只有luma的device訊息當成色度GPU化。

`test_subpel_fused.cpp` 的6,912組逐像素、六個SAD/SATD與獨立scalar整數插值／Walsh oracle核對，涵蓋8/10-bit、420/422/444、矩形與64×64、不同plane資料及stride、全部亮度與色度相位、隨機／極值／梯度，並核對輸出guard及拒絕不合法luma相位。主編碼 `--verify-subpel` 沿用原x265 combined-cost診斷；正常FFmpeg比對完整MP4。

```sh
nice -n 15 python3 scripts/build-metal-x265.py --multilib
nice -n 15 python3 Research/GPU/X265/test_intra_encoder.py --subpel-fused --lowres-qpel-batch --lowres --candidate-tiles --candidates --subpel-batch --verify-subpel --chroma-pair --subme 3 --encoder .build/x265-metal/multilib/x265 --output /tmp/fused-new
nice -n 15 python3 Research/GPU/X265/check_ffmpeg_encoder.py --frames 6 --subpel-fused --lowres-qpel-batch --lowres --intra --candidate-tiles --subpel-batch --chroma-pair --subme 3 --input8 .build/x265-metal/synthetic-8bit.yuv --input10 .build/x265-metal/sony-422-10bit.yuv --output /tmp/ffmpeg-fused-new
```

這是合併原本的GPU運算與等待，並非硬體編碼；完整GPU主決策、transform/quantization/重建/熵編碼、lowresMC其他用途與解碼尚未完成，App未更新。保持低優先序、短片段、負載／thermal紀錄；背景剪輯時的耗時不作隔離加速證據。

8/10-bit六幀原x265 combined-cost診斷與完整HEVC SHA通過；相關subpel＋chroma總commands從43,405／41,015降至28,594／26,863（約34%减少），同時實際GPU pixel工作量减少。正常FFmpeg六幀8-bit420／Sony小尺寸10-bit422含合成AAC tone完整MP4與CPU及前版相同；另64×64六幀8/10-bit444原primitive診斷与完整HEVC SHA通過。這些是正確性與結構計數證據，耗時保留背景負載，不能當隔離加速結論；整體仍慢CPU。記錄 `subpel-fused-2026-09-28.json`。


## 2026-09-28：lookahead總成本與候選選擇在GPU執行

`X265_METAL_LOWRES_SELECT=1` 搭配lowres-qpel/batch，把每批的 `distortion + MV cost`、最低成本及strict `<` 選擇放在Metal。成本核心後在同一command encoder增加明確buffer barrier與一個小選擇核心，沒有額外command或wait。半像素以原bcost為基準，成本相同時保留基準；四分之一像素以candidate0中心初始化，成本相同時保留中心／最先勝出者。CPU保留MV cost查表、有效MV清單、direction對應及更新MV；並非全部搜尋決策已GPU化。

`lowresQPelCosts` 診斷沿用原primitive的預測／成本核對，另以原序CPU加總及比較，核對GPU選定的index和總cost。range空清單／不支援時維持原逐項路徑。GPU選擇只接受非負MV成本，並檢查足夠的signed int加總空間，避免GPU/CPU溢位語義差異。原編碼及品質設定不改。

独立lowres成本單元增加10,584批GPU選擇核對（1..9 candidate、8/10-bit、SAD/SATD、全部equal total、baseline tie、center tie、不同MV costs與後續候選勝出），成本本身仍核對scalar平均/Walsh oracle。新增lowres_decision_batches，需有正值，不能僅以GPU成本活動冒充GPU決策。

重現上一節CLI／FFmpeg命令加 `--lowres-select`（自動啟用lowres-qpel-batch及qpel），同樣 `--lowres` 的CLI診斷會驗證每次GPU選擇；HME命令使用 `test_intra_encoder.py --size 960x544 --hme --lowres --lowres-select`。保持低優先序、短片段及負載／thermal記錄，耗時不作隔離加速證據。主編碼決策、MV成本查表、lowresMC其他用途、transform/quantization/重建/熵編碼及解碼仍CPU，完整GPU軟體編碼及App整合未完成。

8/10-bit六幀極值原primitive＋GPU選擇診斷與完整HEVC SHA一致，每位深2,040批由GPU加總與選擇，commands 3,144與候選10,248／10,258保持不變。正常FFmpeg六幀8-bit420／Sony小尺寸10-bit422含合成AAC完整MP4一致，3,652／9,120批GPU選擇。960×544六幀HME兩層原primitive／selection及完整HEVC SHA亦通過，GPU選擇109246／109224批，commands及candidate counts與前版完全相同。初始單capture計數parser只取首位已修正，診斷／FFmpeg計數由原GPU log重新導出，HME直接使用修正後parser。整體仍慢於CPU；不能以背景耗時作隔離加速證據。記錄 `lowres-select-2026-09-28.json`。


## 2026-09-28：lookahead MV成本在GPU查表

`X265_METAL_LOWRES_MVCOST=1` 搭配原lowres selection及batch，在同一選擇核心讀取兩軸MV成本表、相加、縮至原 `BitCost::mvcost` 回傳的uint16，再加distortion並依原序strict `<` 選擇。CPU不再對這批逐candidate查表或加總MVCost；只建立有效MV座標與各軸最小／最大範圍，上傳原MVP-shifted成本表的連續片段。典型鄰點只需3／5項軸表，API限1..32項且驗證每個座標在已上傳範圍內。表本身仍由CPU的原QP／lambda程序產生，CPU仍建立MV清單、做原始搜尋與更新方向；不是整個MV成本及搜尋流程已GPU化。

MV座標用int2，buffer offset對齊8bytes；兩軸表連續ushort storage各自有界。原uint16 narrowing是必要的：例如65535+65535變65534，不能改為一般32-bit相加。診斷以原CPU兩軸lookup與uint16規則核對MV costs以及最後cost/index，並沿用原primitive像素／distortion比對。没有增加候選、command或wait；無效table範圍回既有流程。新增lowres_lookup_batches，必須實際為正。

成本unit增加7,938批GPU axis lookup核對，涵蓋負origin、候選index間隙、不同表長／alignment、ushort極值與溢出縮回、baseline／center／different winner，另確認越界坐標被拒絕；原10,584選擇批與scalar pixel/Walsh仍保留。

重現上一節CLI／FFmpeg／HME命令把 `--lowres-select` 改為 `--lowres-mvcost`（自動啟用selection、batch及qpel）。測試維持低優先序與短片段，負載／thermal記錄；不以背景耗時支持隔離速度結論。主編碼決策、變換／量化／重建／熵編碼、其他lowresMC及解碼仍CPU；完整GPU軟體編碼及App整合未完成。

完整8/10-bit六幀極值原primitive／lookup／selection診斷与HEVC SHA一致，各2,040批實際GPU查表；FFmpeg六幀8-bit420／Sony小尺寸10-bit422含合成AAC完整MP4與CPU及前版一致，3,652／9,120批GPU查表。960×544六幀HME兩層診斷与完整HEVC SHA亦通過，109,246／109,224批GPU查表。所有成本commands與candidate counts維持前版數量，沒有增加wait。整體仍慢CPU，耗時含背景負載，未作隔離加速結論。證據 `lowres-mvcost-2026-09-28.json`。
