# Progress — hongguo-cenc-proxy-decrypt

## Round 1 (Spec Phase, 2026-11-05)

- 规划产物已生成：spec.md、tasks.md
- 关键决策：
  - 红果视频实测为单文件 MP4 + CENC-AES-CTR + full-sample encryption（senc flags=0x0，8字节 IV），无 subsample，moov 在前
  - 方案：Go 本地代理（nativeStreamServer）流式解密，输出明文 MP4 给播放器；不再向 libmpv 传 decryption_key
  - CTR 解密不改变 sample 大小，stco 偏移无需修改，Range 映射 1:1
  - 不支持的变体（subsample、moov 在后）回退到原 decryption_key 路径
  - 下载链路（FFmpeg -decryption_key）不变
- 代码库发现：
  - 仅红果 provider 设置 CENCKey（provider_hongguo_native_media.go、provider_hongguo_playback.go）
  - app_stream.go 当前对 MP4 仅字节透传；CENCKey 经 app_playback_routes.go → nativePlan.Key → Dart decryption_key → libmpv
  - 无现有 MP4 box 解析器，需新建
  - 现有测试 app_decode_test.go / app_download_decode_test.go 用 FFmpeg 生成 CENC fixture，可复用模式
- 关键文件：app_stream.go、provider_hongguo_native_media.go、app_playback_routes.go、provider_media.go、lib/playback_session.dart
- 待解问题：红果是否存在 moov 在后 / subsample 加密的视频（暂按假设处理，遇到回退）
- 下一步：进入实现阶段，按 tasks.md Task 1→10 执行

## Round 1 — Implementation Progress (Spec verified, mid-implementation)

- **Spec 状态**：spec.md、tasks.md 已复核，内容与当前实现一致，无需修改。
- **已完成**：
  - Task 1：Go 1.27.0、`go build ./...` 通过；ffmpeg 未安装（核心单测不依赖）。
  - Task 2-4：`native/core/mp4_cenc.go` 完整实现（box 解析、parseCENCIndex、decryptSample、decryptRange、stripCENCBoxes、adjustStcoOffsets）。`mp4_cenc_test.go` 两个测试全通过（TestCENCParseAndDecrypt 全量+区间解密、TestCENCStripBoxes 剥离验证）。
  - Task 5 部分：`nativeStreamSession` 新增 `cencKey/cencIdx/cencHeader/cencMdatOut/cencMdatOrig/cencReady/cencErr`；`nativeOpen` 已把 `media.CENCKey` 赋给 `session.cencKey`。
- **当前阻塞（Task 5 待办）**：`nativeServe` 未插入 CENC 解密分支。
  - 插入位置：`app_stream.go` 第 388 行（playlist 处理块 `}` 之后）与第 389 行（`for _, name := range []string{"Content-Type"...` 之前）之间。
  - 分支逻辑：当 `len(session.cencKey) > 0` 且 asset 为 MP4（非 playlist）时：
    1. 首次请求：拉取文件开头到 mdat 前（ftyp+moov），`parseCENCIndex(header)` + `stripCENCBoxes(moov)`，缓存 `cencIdx/cencHeader/cencMdatOut/cencMdatOrig` 到 session。
    2. 无 Range：输出 `cencHeader` + 全量解密 mdat（`decryptRange(mdat, 0, len(mdat), idx)`）。
    3. 有 Range：输出偏移 `p` → 若 `p < cencMdatOut` 返回 header 对应字节；否则 `origOffset = cencMdatOrig + (p - cencMdatOut)`，用 `decryptRange` 解密，返回 206 + Content-Range。
    4. 解析失败/不支持 → 返回 500（Task 7 回退机制后续接入）。
- **Task 6 待办**：`app_playback_routes.go:77` `Key: hex.EncodeToString(media.CENCKey)` → 代理解密时留空。Dart 侧 `lib/playback_session.dart` 无需改动（key 为空自然不注入 decryption_key）。
- **Task 7-10 待办**：回退机制、端到端测试、质量门禁、模拟器验证。
- **验证证据**：`go build ./...` 通过；`go test -run TestCENC ./core/` → 2/2 PASS。
- **下一步**：进入实现阶段，完成 Task 5 的 nativeServe CENC 分支 → Task 6 → Task 7 → Task 8 → Task 9 → Task 10（模拟器验证）。

## Round 1 — Implementation Complete (Task 10 pending)

- **Spec 状态**：spec.md 内容准确，无需修改；tasks.md 已更新 Tasks 1–9 为完成态，仅 Task 10（模拟器端到端验证）待执行。
- **实现状态确认**（代码走读复核）：
  - `native/core/mp4_cenc.go`：box 解析、`parseCENCIndex`（stco 偏移归一化到 mdat payload 起始）、`decryptSample`（8 字节 IV 左补 0）、`decryptRange`、`stripCENCBoxes`（移除 senc/saio/saiz/sgpd/sbgp/stsd.sinf 并 adjustStcoOffsets）。
  - `native/core/app_stream.go`：`nativeStreamSession` 已加 cencKey/cencIdx/cencHeader/cencMdatOut/cencMdatOrig/cencTotalOrig/cencReady/cencErr；`nativeOpen` 调用 `nativePrepareCENC` 预判（拉取前 32MB、解析索引、剥离 moov、构造 cencHeader=ftyp+strippedMoov+mdatBoxHeader）；`nativeServe` CENC 分支按 Range 映射返回 header 字节或按需拉取重叠 sample 解密输出 200/206；失败走 `cenc_decrypt_failed` 日志。
  - `native/core/app_playback_routes.go`：`nativeCENCDecryptionKey` 始终返回空；`nativeOpen` 返回 `cencProxied=false` 且有 CENCKey 时回退传 key 给 libmpv。
  - 测试：`mp4_cenc_test.go`、`app_stream_cenc_test.go` 已存在；5 个既有测试文件已适配 `nativeOpen` 三返回值签名。
- **构建状态**：`libduanju_core.so` 已生成；`app-arm64-v8a-release.apk` 已构建并安装到 emulator-5554（`pm list packages` 确认 `com.duanju.duanju_app`）。
- **质量门禁**（据上轮摘要）：`go vet`、`go test ./...`、`flutter analyze`、`flutter test`（137 passed）、Kotlin 单测均通过。
- **下一步（Implementation Phase）**：执行 Task 10 — 在 emulator-5554 启动 App、播放红果剧集、抓 `cenc_decrypt_failed`/CENC 日志、pixel_metrics.py 验证出画、验证 seek、确认 libmpv 未收到 decryption_key。

## Round 2 (Implementation, Task 10 closed, 2026-11-05)

- **根因（真实文件不可播的唯一决定性 bug）**：CENC 8 字节 IV 在 AES-CTR 128 位计数器中的位置写反。ISO 23001-7 规定 8 字节 IV 占**高 64 位**（`iv||block_counter`，低 64 位为从 0 起的块计数），原实现 `copy(iv16[8:], iv)` 放在低 64 位；全部合成 fixture 沿用同一错误约定，导致单测全绿、真机花屏（设备侧 4987 条 `Error decoding audio`）。修复：`mp4_cenc.go` `decryptSample()` 改 `copy(iv16[:8], iv)`。
- **TDD 闭环**：先把 3 处测试加密助手改为正确约定（mp4_cenc_test.go ×2、app_stream_cenc_test.go），新增 `TestCENCKnownAnswerHongguoRealFile`（HEVC+AAC 两段真实抓包密文 KAT，含 key/iv/明文前缀），确认 5 个失败（RED）→ 生产修复后全绿（GREEN）。合成 round-trip 无法发现约定错误，真实密文 KAT 是唯一可靠守卫。
- **同批修正的真实文件兼容问题**：① stsd 加密 entry 重建——enca(28B 固定字段)/encv(78B) 按 sinf/frma 改回原始格式（实测视频 frma=hvc1 即 HEVC、音频 mp4a）并移除 sinf，替代原先只删 sinf 的递归逻辑；② AAC stsc 每 chunk 1/2 sample 交替（3374 条），新增 `expandSampleOffsets` 按 stsc 展开 sample 偏移，`first_chunk` 修正为 1-based；③ moov 与 mdat 间 free-box 间隔（实测 8 字节）从头输出中丢弃后，`adjustStcoOffsets(-gap)` 修正 stco/co64。
- **真实文件离线验证**：临时 harness（已删，env 驱动 `parseCENCIndex`/`stripCENCBoxes`/`adjustStcoOffsets`/`decryptRange`）重建代理输出，`/opt/homebrew/bin/ffmpeg`（9.0.2）解出 HEVC 1080x1920 + AAC 44100 stereo，零错误；与 ffmpeg `-decryption_key` 参考明文一致。抓包：ep1.mp4 5,988,692B（ftyp+moov 218138+free 8+mdat；senc v0 flags=0 full-sample 9440 sample=3875 视频+5565 音频；双 track 同 KID；mdat 0 gap/overlap/tail）。
- **设备 E2E（emulator-5554，release APK 32.3MB，pid 18352）**：冷启动→选集播第 1 集，`CENCDecrypt: ready tracks=2 samples=9440 header_out=142334 mdat_orig=218182 total=5988692`；自动连播+选集切到第 31 集共 **14 个 ready 会话**，按 pid 过滤全程 **0 `Error decoding`、0 fallback、0 EGL_BAD**。pixel_metrics：p0–p4 5/5 出画（mean 31.06–59.70、std 25.11–54.36、diff 18.02–49.55）；seek 序列（进度条拖动+选集切 ep7/ep31）全部出画（mean 30.55–69.95、diff 10.39–45.43、chg 18.8–75.3%），新场景/字幕连续。切集瞬间纯黑帧（进度 100%）经复核为连播过渡态，非故障。
- **门禁（全部复跑）**：`go test -race -count=1 ./...` ok 37.997s；`gofmt -l`/`go vet` 干净；`flutter analyze` No issues；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 137/137；Kotlin `:app:testDebugUnitTest` BUILD SUCCESSFUL。临时 `debug-upstream` 日志已彻底移除（grep 无残留）。
- **文件**：`native/core/mp4_cenc.go`（IV 修复、expandSampleOffsets、stripStsd/decryptSampleEntry、rebuildBox）、`native/core/app_stream.go`（free-box gap stco 修正）、两对应测试文件（真实 KAT + 约定修正）；证据在 gitignored 的 `build/verify/cenc/r3/`（ep1.mp4、plain_ref.mp4、go_out.mp4、dissect.txt、p0-4/seek*/n0-1 截图、logcat.log）。
- **文档**：AGENTS.md 新增「红果 CENC 代理解密排障」章节（IV 高 64 位铁律、hvc1+AAC/sinf/frma、stsc、gap、ffmpeg、抓包 UA/Referer、调试日志纪律）。
- **结论**：spec 全部 10 个 task 完成，红果 CENC 代理解密在模拟器端到端可用；后续若遇 moov 在后或 subsample 变体走既有 libmpv key 回退路径。

## Round 3 (Implementation regression, Task 11, 2026-11-05)

- 全新会话复验 HEAD d407d6f（工作树干净，零代码改动）：spec Tasks 1–10 均已闭环，本轮新增并完成 Task 11（本地模拟器回归）。
- 门禁全绿：`go vet ./...` 干净；`go test -race -count=1 ./...` ok 38.1s；`flutter analyze` No issues；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 137/137；Kotlin `:app:testDebugUnitTest` BUILD SUCCESSFUL。
- 重建：`build_native.py --platform android --abi arm64-v8a` 重编 `libduanju_core.so`（15,699,760B）；`flutter build apk --release --target-platform android-arm64 --dart-define=ALL_SOURCES=false --split-per-abi --no-pub` 产出 app-arm64-v8a-release.apk（32.3 MB），aapt 核验 5 个必需 .so 齐全，`adb install -r` Success，冷启动新 pid 19926。
- 设备 E2E（emulator-5554）：发现页「继续第 43 集」→ 详情页起播《持械入宋：第一季》第 43 集，观察期内自动连播至第 45 集。`CENCDecrypt` 共 4 个 ready 会话（3d7bd436/cf356db4/f5f3d4d0/c39adba2，均 tracks=2，samples 5606–7421，total 3.56–5.75 MB），decrypt 均为整文件 range 拉取、cum_bytes 与文件大小对齐，session_end requests/samples/bytes 汇总闭合。全程 0 `cenc_decrypt_failed`、0 `Error decoding`、0 `EGL_BAD`/建上下文失败、0 FATAL，logcat 全文无 `decryption_key`；`c2.goldfish.hevc.decoder` 45 行活跃（模拟器 mediacodec_embed 直出路径）。
- 像素证据：p0–p4 5/5 出画（mean 65.1–97.7、std 29.8–44.2、diff 37.4–46.7、chg 79.4–81.2%，thumbX 123→299 持续推进）；seek 序列 seek1–4（进度条前拖到后段、再回拖近开头）4/4 出画（mean 63.1–87.5、diff 41.2–48.4、chg 73.5–76.6%），回拖后第 45 集新场景连续播放；截图人眼复核无花屏、字幕/弹幕与画面同步。
- 文件：无生产代码改动；仅更新 `.trae/specs/.../tasks.md`（新增并关闭 Task 11）与本文件。证据在 gitignored 的 `build/verify/cenc/r4/`（boot/detail/p0-4/seek1-4 截图、logcat_full.log）。AGENTS.md 无需更新（流程与既有文档完全一致）。
- 结论：红果 CENC 代理解密在全新会话重建的 release 包上模拟器端到端复验通过，AC-1–AC-8 维持满足；无遗留问题。
