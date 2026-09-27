# GPU 加速 x265 軟體編碼：開發中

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

目前builder為10-bit獨立CLI／library，不可替換App內原multilib。8-bit Metal核心由獨立測試驗證；8-bit encoder及FFmpeg/App整合待完成。開關為程序環境 `X265_METAL_ME=1`，預設關閉；同一binary以0與1比較。支援8/10-bit、最大64×64區塊、最大256×256候選窗口；超出範圍保留CPU且不算GPU工作。GPU初始化／配置／命令失敗會明確失敗，不偽裝成功。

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
