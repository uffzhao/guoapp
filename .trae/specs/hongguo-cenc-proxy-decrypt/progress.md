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

## Round 4–6 (Implementation, Task 12, 2026-11-05)

- Task 12（CENC 代理 Range 语义硬化与 mdat 失败可观测性）完成并经模拟器回归；Round 4 出代码与单测，Round 5 模拟器全量 fallback 暴露新根因，Round 6 完成 prepare 头部拉取硬化与最终取证。所有改动本轮提交前一直未提交（基线 HEAD 972baaa）。
- Round 4 生产改动（`native/core/app_stream.go`、`native/core/mp4_cenc.go`）：
  - 新增 `parseCENCRange(rangeHeader, total)`：`bytes=-N` 按 RFC 7233 后缀范围返回输出末尾 N 字节（旧实现误作 0..N）；`bytes=N-` 开区间；多区间取首个；畸形头按无 Range 返回 200 全量明文；越界返回 416。
  - CENC serve 改为先拉取并解密 mdat 成功后再写响应头；失败统一 502 + `stream.cenc_decrypt_failed`（`mdat_no_sample`/`mdat_fetch:`/`mdat_read:`/`mdat_upstream_status=`/`mdat_short_body`/`mdat_decrypt:`），删除 flush 206 后零填充的行为与 `cencErr` 死字段/不可达分支。
  - 删除 0 调用的 `isCENCSSupported`；stz2 field_size 改读 `p[7]` 且不 `&0x0f`；删两个不可达防御分支。`mp4_cenc.go` 全部 17 函数行覆盖率 100%。
- Round 5 根因（r5 日志全 fallback、无 ready）：红果 CDN 偶发传输中途断连——响应头声明 `Content-Length=6492535`，`io.ReadAll` 实得 3472108 且 read error 被 `_` 丢弃；半截头使 mdat box size 越出 buffer，旧代码直接 `fallback("moov_or_mdat_out_of_head")` 清空 key，整会话永久回退 libmpv（表现「能出画但无 CENC 日志」）。同一 URL 数分钟前曾完整拉取，属瞬时截断，正确行为是重试。临时 `diag_head`/`diag_boxes` 插桩定位后已全部删除（grep 无残留）。
- Round 6 修复（`nativePrepareCENC`）：父 context 30s 兜底 + 每次尝试独立 10s context（r7 共享 15s ctx 被首次连接卡死饿死重试，实证 `upstream_deadline`），最多 3 次间隔 100ms；每尝试按 Content-Length 校验完整性，缺失 CL 时用新增 `parseContentRangeSpan(Content-Range)` 的跨度；读错/截断重试，非 200/206 立即 `head_status=<code>` 不可恢复回退；三试皆败按末次原因回退（`upstream_<err>`/`head_read:<err>`/`head_short_body=<got>/<want>`）。
- 测试：`TestParseCENCRange*` 全分支、`TestParseContentRangeSpan` 8 例、`TestNativeCENCHeadFetchRobustness` 9 子用例（Hijack writeRaw 裸 HTTP 制造截断/close 定界短体/403/无 CL；attempt 计数必须 atomic.Int64，handler 在独立 goroutine，普通 int 触发 -race；`t.Fatalf` 用 `attempts.Load()` 避 go vet noCopy）；mp4_cenc 解析器边界（co64/stz2/截断 box/size=0,1/enca 缺 sinf/frma）补至 100%。
- 门禁：`gofmt -l`/`go vet` 干净；`go test -race -count=1 ./...` ok 40.1s（core 56.0%；新函数覆盖率见 tasks.md）；`flutter analyze` No issues；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 137/137；Kotlin `:app:testDebugUnitTest` BUILD SUCCESSFUL。
- 模拟器回归（最终 .so → release APK 32.3MB 装 emulator-5554，证据 gitignored 的 `build/verify/cenc/r6/`、`r7/`、`r8/`、`r9/`）：r8 冷启动 pid 25787 播《持械入宋：第一季》第 100 集，干净窗口 21:28:37–21:30:30 `ready session=7fa245e51b5d tracks=2 samples=9440 header_out=142334 mdat_orig=218182 total=5988692`，3 次 decrypt（9440→18880→28320 samples，累计 17,311,530B），`session_end requests=3 samples=28320 bytes=17311530` 闭合，窗口内 0 fallback/0 cenc_decrypt_failed/0 Error decoding/0 decryption_key/0 EGL_BAD；像素 f1–f3 mean 52–56、diff 12–37、chg 22–66%，seek 30%→85% diff 64.16/chg 67.39%（thumbX 203→476），seek 后运动帧 diff 59.47/chg 87.05%；21:34 网络恢复后第二会话 6d84200da30b 同样 ready+3 decrypt。
- 如实记录环境干扰：r7/r9 及 r8 中段 21:32:33 出现 `upstream_deadline`/`head_read:deadline` fallback 并伴随 libmpv 转圈黑屏；宿主 `curl baidu.com` 三次均 60ms/200，判定为模拟器→红果 CDN 链路阶段性劣化（回退路径同样无法出画），非代码缺陷。结论口径为「干净播放窗口 0 fallback」。
- 文件：`native/core/app_stream.go`（parseCENCRange、parseContentRangeSpan、prepare 重试、serve 先解密后写头/502）、`native/core/mp4_cenc.go`（stz2/删死代码）、`native/core/app_stream_cenc_test.go`、`native/core/mp4_cenc_test.go`；文档 tasks.md/progress.md/AGENTS.md。
- 下一步：Task 12 已关闭，spec 全部任务完成；无遗留代码问题。

## Round 5 (Implementation regression, Task 13, 2026-11-05)

- 全新会话复验 HEAD 67b4d62（工作树干净、零生产代码改动）：spec 12 个任务均已闭环，本轮新增并完成 Task 13（本地模拟器回归）。
- 门禁全绿：`gofmt -l`/`go vet` 干净；`go test -race -count=1 ./...` ok 39.6s；`flutter analyze` No issues；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 137/137；Kotlin `:app:testDebugUnitTest` BUILD SUCCESSFUL。重编 `libduanju_core.so`（15,704,208B）+ release APK（32.3MB，5 个必需 .so 齐全），装 emulator-5554 冷启动 pid 27044。
- 设备 E2E（自动连播 ep91→ep100，日志总计 7 ready / 12 fallback / 8 decrypt / 6 session_end，证据 gitignored 的 `build/verify/cenc/r10/`）：
  - **代理解密会话**：ep91 98da ready(tracks=2 samples=6565)+3 decrypt，session_end `requests=3 samples=19695 bytes=16899033` 闭合；ep96 71d1 ready+1 decrypt 闭合（7947 samples/4,063,173B）；ep100 4033 ready(samples=9440 total=5988692)+4 decrypt——整文件、尾部 range（5843269-5912844/229 samples）、**两次 seek 的 mid-mdat range（4108976-5912844/2428 samples、1066257-5912844/7662 samples）**，一直播到「第一季完」终幕。
  - **12 个 fallback 全部 reason=head_read:deadline**，集中在 21:54:31–21:57:37、22:01:10–22:04:57 两段 CDN 路由劣化窗口（宿主 baidu 57–60ms、模拟器 ping AliDNS 8–18ms/0 丢包；同代码同设备窗口内外 ready/fallback 交错）。劣化期间 ep92-95/97-99 走 libmpv key 回退照常播放，零 `Error decoding`——现场再验 AC-6。全程 0 cenc_decrypt_failed / 0 parse·strip·variant 拒绝 / 0 decryption_key / 0 EGL_BAD / 0 FATAL。
  - 新观测：App 为下一集做 preload（nativeOpen 预建索引不 serve：`ready` 后 `session_end requests=0`，如 5c21/d289/b9ae/431670），切集时丢弃重建，属正常行为。
- 像素：ep95 p0–p4 5/5 出画（mean 21.9–49.5、diff 30.3–51.1、chg 54.6–74.7%，thumb 431→518）；ep100 代理会话 seek 前/后 ts1、ts2、t4–t6 全部出画（mean 42.7–92.4、diff 38.5–59.8、chg 70–84%），Range decrypt 日志与 seek 动作一一对应；截图人眼复核人物/字幕/弹幕清晰无花屏。
- 操作校准（已并入 AGENTS.md）：播放器进度条 y≈2136（y=2160 点到选集面板）；详情页选集格 ep91≈(139,1550)，点格直接起播；拖动进度条后可能暂停，点中央播放钮恢复；终幕卡片使末次 session_end 延迟到 player 销毁。
- 结论：HEAD 67b4d62 在全新会话重建包上回归通过，AC-1–AC-8 维持满足；无遗留代码问题，spec 全部任务（1–13）闭环。

## Round 6 (Implementation regression, Task 14, 2026-11-05)

- 全新会话复验 HEAD 882ac85（工作树干净；`git diff 67b4d62..HEAD` 仅 progress.md/tasks.md/AGENTS.md 三个文档，零生产代码改动）：spec 13 个任务均已闭环，本轮新增并完成 Task 14（本地模拟器回归）。
- 门禁全绿：`gofmt -l`/`go vet ./...` 干净；`go test -race -count=1 ./...` ok 39.7s 无 race；`flutter analyze` No issues；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 137/137；Kotlin `cleanTestDebugUnitTest testDebugUnitTest` BUILD SUCCESSFUL（XML 22:19 新鲜，8 tests/0 failures）。重编 `libduanju_core.so`（15,704,208B）+ release APK（32.3MB，5 个必需 .so 齐全），install Success，冷启动 pid 28981。教训：`build_native.py` 必须导出 `ANDROID_HOME`，漏设时脚本直接报错、jniLibs 里只留下旧 .so（ls 易误判成功）。
- 设备 E2E（22:20–22:43，约 23 分钟；ep41 手动起播，手动跳 ep50/60/75/80 + 自动连播至 ep77，证据 gitignored 的 `build/verify/cenc/r11/`）：CENCDecrypt 共 **6 ready / 4 decrypt / 6 session_end / 32 fallback**。3 个代理播放会话全部闭合——ep41 `c7d7`（requests=1 samples=4757 bytes=3,870,998）、`8e22`（requests=2：整文件 + tail Range 4937439-5164382/229 samples，samples=6837 bytes=5,291,319）、`15d5`（requests=1 samples=5606 bytes=5,617,451）；另 3 个 ready（`cce1`/`ac1a`/`9b5f`）为下一集 preload，session_end requests=0 丢弃，符合 Task 13 既有观测。
- **32 个 fallback 全部 reason=`head_read:deadline`**，0 个 parse/strip/variant 拒绝；全程 0 `cenc_decrypt_failed`、0 `Error decoding`、0 `decryption_key`、0 `EGL_BAD`/建上下文失败、0 Fatal；`c2.goldfish.hevc.decoder` 248 行活跃。劣化窗口（22:22–22:43，prepare 10s×3 仍超时）内 ep42–45/50/60/75/77 均走 **libmpv key 回退正常出画**（AC-6 现场再验证），ep70/75 最差转圈数十秒后自行恢复。网络分诊：宿主 baidu 39–41ms/200，模拟器 ping AliDNS 与 douyin.com（cdnbuild.net）0% 丢包 8–13ms——ICMP/DNS 正常，仅到媒体 CDN 的 HTTP 路径阶段性劣化，与 Task 12/13 记录同型；快速手动切集会成倍放大 fallback/preload 日志数量。
- 像素：ep41 起播 p0–p4 5/5 出画（mean 73.1–88.5、std 45.7–59.7、diff 45.3–61.8、chg 78.9–88.2%，thumbX 111→380）；seek 两组——ep42 拖到 ~85% 新场景 s1 出画后自动连播 ep44（s3/s4 mean 90–126、diff 86–127）；ep60 seek 后 k1/k2 出画（thumb 323→465→486、chg 66–68%）。截图人眼复核人物/字幕/弹幕清晰无花屏。
- 如实记录：本轮未抓到「用户 seek 触发的代理 mid-mdat Range 解密」（8e22 的 Range 为 libmpv 尾部重取）；该行为由 Go 单测（parseCENCRange/decryptRange 100% 覆盖）与 Task 13 ep100 两次 mid-mdat seek Range e2e 持续担保。
- 文件：无生产代码改动；仅 tasks.md（新增并关闭 Task 14）与本文件。AGENTS.md 无需更新（所有现象均在既有「先网络后变体」分诊章节覆盖）。
- 结论：HEAD 882ac85 在全新会话重建包上回归通过，AC-1–AC-8 维持满足；无遗留代码问题，spec 全部任务（1–14）闭环。

## Round 7 (Implementation regression, Task 15, 2026-11-05)

- 全新会话复验 HEAD 7d6fa17（工作树干净；`git diff 882ac85..HEAD` 仅 docs 提交，零生产代码改动）：spec 14 个任务均已闭环，本轮新增并完成 Task 15（本地模拟器回归）。
- 门禁全绿：`gofmt -l`/`go vet ./...` 干净；`go test -race -count=1 ./...` ok 39.6s 无 race（core）；`flutter analyze` No issues；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 137/137；Kotlin `cleanTestDebugUnitTest testDebugUnitTest` 8 tests/0 failures（XML 22:48 新鲜）。重编 `libduanju_core.so`（15,704,208B）+ release APK（32.3MB，5 个必需 .so 齐全），install Success，冷启动 pid 3278，证据 gitignored 的 `build/verify/cenc/r12/`。
- 设备 E2E（22:50–23:15，ep79 手动起播，自动连播 ep80→ep100 终幕）：CENCDecrypt 合计 **24 ready / 21 decrypt / 23 session_end / 8 fallback**。**13 个代理播放会话全部闭合**（requests=1–3，samples/bytes 平衡）：含 2e04d76b0aae（req1 整文件 8281 samples/9.0MB）、b1ed954f71a1（requests=2：tail Range 8460733-8644455/229 + 全量重取）、fef1db0819c6（requests=3，含**自然发生的 mid-mdat Range 3333101-3553112/431 samples**）、1e1ab8c919f99（total=6492535，即 Task 12 记录的截断易发文件，本次 prepare 一次 ready）、ep100 会话 7e71efe05f46（整文件+tail 229，播到终幕）。
- **8 个 fallback 全部 reason=head_read:deadline**，集中在 22:50:48–22:52:35 开场劣化窗口（ICMP/DNS 正常、宿主 baidu 203ms，仅到媒体 CDN HTTP 路径劣化，与 Task 12–14 同型）；劣化期 ep79–84 走 **libmpv key 回退正常播放**（AC-6 现场再验证）；0 个 parse/strip/variant 拒绝。全程 0 `cenc_decrypt_failed`、0 `Error decoding video`、0 `decryption_key`、0 `EGL_BAD`、0 FATAL；`c2.goldfish.hevc.decoder` 473 行。2 条 "Failed initializing" 是系统 Google TTS（pid 3105）非 App。
- 新观察（非缺陷）：3933 条 `Error decoding audio`（Flutter Diary，~293/s）严格集中在两个切集瞬间 23:00:20–24 与 23:03:19–27（劣化恢复后首集打开；叠加我在切集瞬间连做 seek 滑动），同时刻日志可见视频解码器 teardown/recreate（ComponentModule unload、setOutputSurface 迁移）与 AudioTrack 21→25 建/销风暴；23:03:28 后约 12 分钟 11+ 个代理会话（含 23:12:46 受控 seek）零新增，AudioTrack 持续投递数百万帧（如 track 33 4,107,370 frames），视频全程 0 错误无花屏。判定为切集/seek 竞态 reconfig 良性噪声（同已知 BAD_INDEX/discarded 噪声类），非明文损坏（对照 Round 2 IV 错误：视频花屏+音频错误持续）。分诊判据已补入 AGENTS.md。
- 像素：代理会话 q0–q2 3/3 出画（mean 88.5–96.2、std 67.5–69.6、diff 37–62、chg 55–76%、thumbX 189→223）；seek k0→k1（ep88 7%→78%，diff 77.3/chg 86.1%/thumbX 331→451）、k2→k3（ep90 35%→85%，diff 53.5/chg 76.3%/thumbX 222→493）、s1→s2（回拖 thumbX 493→75，diff 82/chg 88.5%）；ep99 u0/u1 出画（thumbX 180→197）；起播期 p2–p4 出画（p5/p6 全黑为片尾切集过渡）；ep100 终幕末帧人物特写清晰。截图人眼复核无花屏、字幕弹幕同步。
- 文件：无生产代码改动；tasks.md（新增并关闭 Task 15）、AGENTS.md（audio 突发分诊条目）、本文件。结论：HEAD 7d6fa17 回归通过，AC-1–AC-8 维持满足；无遗留问题。

## Round 8 (Implementation regression, Task 16, 2026-11-05)

- 全新会话复验 HEAD c72805b（工作树干净；零生产代码改动）：spec 15 个任务均已闭环，本轮新增并完成 Task 16（本地模拟器回归）。
- 门禁全绿：`gofmt -l`/`go vet ./...` 干净；`go test -race -count=1 ./...` ok 39.6s 无 race（core）；`flutter analyze` No issues；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 137/137；Kotlin `cleanTestDebugUnitTest testDebugUnitTest` 8 tests/0 failures（XML 23:22 新鲜）。重编 `libduanju_core.so`（15,704,208B）+ release APK（32.3MB，5 个必需 .so 齐全），install Success，冷启动 pid 5866，证据 gitignored 的 `build/verify/cenc/r13/`。
- 设备 E2E（23:24–23:36，约 12 分钟；ep61 手动起播，ep65/ep67 受控 seek，自动连播至 ep73）：CENCDecrypt 合计 **19 ready / 24 decrypt / 17 session_end**。**11 个代理播放会话全部 samples/bytes 平衡闭合**（requests=1–3；ep61 a069 requests=1/4,130,645B、38da requests=2/5,877,228B、c960 ep65 requests=1/7,324,168B、993d ep67 requests=3/18,902,445B、8b1e（详情页 ep100 预建后被实际 serve）requests=3/17,311,530B）；6 个 `requests=0` 为下一集 preload 丢弃，2 会话在役。自然 Range 1 例：264f req1 tail `5482661-5580002/117 samples`（libmpv 尾部探测）后 req2 全量。
- **本轮网络全程干净**：0 fallback、0 `cenc_decrypt_failed`、0 `head_read:deadline`/`upstream_deadline`/`head_status`/`head_short_body`（既往轮次的 CDN 阶段性劣化本轮一次未现）；0 parse/strip/variant 拒绝；全程 0 `Error decoding video`、0 `decryption_key`、0 `EGL_BAD`/`Could not create EGL`、0 FATAL；`c2.goldfish.hevc.decoder` 340 行活跃。
- `Error decoding audio` 1713 条严格集中在两个切集秒级窗口：23:26:18–22（1351 条，ep61 seek 到 ~85% 触发 ep61→62→63 快速连播 teardown/recreate 风暴）与 23:32:17–18（362 条，自动连播切集）；切集外约 10 分钟、10+ 干净代理会话（含两次受控 seek）零新增，0 视频错误、截图无花屏——符合 AGENTS.md 既有 reconfig 良性噪声判据。
- 像素：ep61 p0–p4 5/5 出画（mean 38.8–48.2、std 29.7–40.1、diff 18.8–37.6、chg 46–76%、thumbX 338→409）；ep67 q0–q4 5/5（mean 39.5–59.2、diff 29.7–34.8、chg 67.5–72.5%、thumbX 214→292）；seek——ep65 前拖 ~70%（k2 三人营地新场景）、ep67 回拖开头 s1/s2（mean 40.6/61.2、diff 47.9、chg 85%、thumbX 126→147 重新推进）；ep72 片尾过渡卡纯黑（进度 100% 的正常切集过渡），ep73 u1/u2 起播即出画（mean 63.5/131.3、diff 84.5、chg 92.7%，城门马队）。截图人眼复核人物/字幕/弹幕清晰无花屏。
- 如实记录：本轮用户 seek 均命中 req1 整文件解密后的播放器缓冲（单集 3–7.4MB 一次 serve），未产生用户触发的 mid-mdat Range decrypt；该路径由 Go 单测（parseCENCRange/decryptRange 100% 覆盖）、本轮自然 tail Range 及 Round 5/7 两次 mid-mdat seek e2e 持续担保。
- 文件：无生产代码改动；tasks.md（新增并关闭 Task 16）与本文件。AGENTS.md 无需更新（所有现象均在既有分诊条目覆盖）。
- 结论：HEAD c72805b 在全新会话重建包上回归通过，AC-1–AC-8 维持满足；无遗留问题。

## Round 9 (Implementation regression, Task 17, 2026-11-05)

- 全新会话复验 HEAD 5335504（工作树干净；`git diff c72805b..HEAD` 仅 progress.md/tasks.md 两个文档，零生产代码改动）：spec 16 个任务均已闭环，本轮新增并完成 Task 17（本地模拟器回归）。
- 门禁全绿：`gofmt -l`/`go vet ./...` 干净；`go test -race -count=1 ./...` ok 39.5s 无 race（core）；`flutter analyze` No issues；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 137/137；Kotlin `cleanTestDebugUnitTest testDebugUnitTest` 8 tests/0 failures（XML 23:42 新鲜）。重编 `libduanju_core.so`（15,704,208B）+ release APK（32.3MB，5 个必需 .so 齐全），install Success，冷启动 pid 7441，证据 gitignored 的 `build/verify/cenc/r14/`。
- 设备 E2E（23:44–23:55，约 11 分钟；ep79 手动起播，ep79/ep80/ep86 受控 seek，自动连播至 ep87）：CENCDecrypt 合计 **15 ready / 14 decrypt / 13 session_end**。**7 个代理播放会话全部 samples/bytes 平衡闭合**：ep79 `bb9a` requests=3/21,443 samples/15,015,711B（含起播期 libmpv 两个重叠 mid-mdat Range `1284912-`/`1115015-5845282`）；ep80 `d16a` requests=3/20,832/18,549,311B（mid-mdat `1417353-`/`1291169-7127999`）；ep81 `44c4` requests=1/7,436/5,166,845B；ep82 `e69e` requests=2（自然 tail Range `4266708-4406832/278 samples` 后全量重取）/10,225/4,397,236B；`e332` requests=1/7,767/6,203,315B；`9034` requests=1/8,281/9,023,856B；`179c` requests=2（自然 tail `8460733-8644455/229 samples`，与 Round 7 b1ed 同型）/7,331/8,720,769B。6 个 `requests=0` 为下一集 preload 丢弃；force-stop 时在播 f16f/preload 68ab 未闭合（预期）。
- **本轮网络全程干净**：0 fallback、0 `cenc_decrypt_failed`、0 `head_read:deadline`/`upstream_deadline`/`head_status`/`head_short_body`；0 parse/strip/variant 拒绝（`moov_or_mdat` 0）；全程 0 `Error decoding video`、0 `decryption_key`、0 `EGL_BAD`/`Could not create EGL`、0 FATAL/SIGABRT/panic；`c2.goldfish.hevc.decoder` 206 行活跃。
- `Error decoding audio` 2223 条严格集中在 3 个切集秒级窗口（23:46:39–41 共 737：seek 80% 快速触底切集；23:48:13–15 共 340：seek 85% 切集；23:52:18–21 共 1146：自然连播切集；均 ~293/s，与 Round 7 同速率），窗口外约 8 分钟、7 个干净代理会话（含受控 seek）零新增，0 视频错误、截图无花屏——符合 AGENTS.md reconfig 良性噪声判据。
- 像素：ep79 p0–p4 **5/5 出画**（mean 28.4–109.3、std 24.4–50.9、diff 23.2–72.4、chg 57.4–93.6%，thumbX 188→374）；seek ~80% k1 出画（mean 63.5 新场景），k2 纯黑为 ep79→80 切集过渡（session_end 23:46:23→ep80 ready 23:46:41 间隙）；ep80 k3/k4/k5 3/3（mean 50.3–73.5、diff 51.0/50.6、chg 81.8/82.4%，thumb 190→338）；ep82 s2 出画（84.9/53.6/diff 84.9/chg 94.8%）；ep83/84 t1/t2 出画（69.4/77.1、diff 56、chg 81.5%，thumb 68→307）；ep86 u1 出画，seek ~80% v1/v2 3/3（62.7/69.7、diff 47.7/50.9、chg 75.4/87.3%，thumb 296→489→510，特写「散开」）。人眼复核 p0/k1/k3/s2/t2/u1/v1 人物/字幕/弹幕清晰无花屏、音画同步。
- 如实记录：用户 seek（ep80、ep86）均命中 req1 整文件解密后的播放器缓冲（单集 4.4–9.0MB 整文件一次 serve），未新增代理 Range 行；本轮 Range 证据为起播期 libmpv 重叠 mid-mdat Range（ep79/ep80 各 2 个）与两次自然 tail Range（278/229 samples）。用户 seek 随机访问继续由 Go 单测（parseCENCRange/decryptRange 100% 覆盖）与 Round 5/7 mid-mdat seek e2e 担保。
- 文件：无生产代码改动；tasks.md（新增并关闭 Task 17）与本文件。AGENTS.md 无需更新（所有现象均在既有分诊条目覆盖）。
- 结论：HEAD 5335504 在全新会话重建包上回归通过，AC-1–AC-8 维持满足；无遗留问题。

## Round 10 (Implementation regression, Task 18, 2026-11-06)

- 全新会话复验 HEAD eb63e92（工作树干净；`git diff 5335504..HEAD` 仅 progress.md/tasks.md 两个文档，零生产代码改动）：spec 17 个任务均已闭环，本轮新增并完成 Task 18（本地模拟器回归）。
- 门禁全绿：`gofmt -l`/`go vet ./...` 干净；`go test -race -count=1 ./...` ok 39.8s 无 race（core）；`flutter analyze` No issues；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 137/137；Kotlin `cleanTestDebugUnitTest testDebugUnitTest` 8 tests/0 failures（XML 00:01 新鲜）。重编 `libduanju_core.so`（15,704,208B）+ release APK（32.3MB，5 个必需 .so 齐全），install Success，冷启动 pid 8554，证据 gitignored 的 `build/verify/cenc/r15/`。
- 设备 E2E（00:06–00:23，约 17 分钟；ep88 手动起播，4 次受控 seek，自动连播 ep88→ep100 终幕卡）：CENCDecrypt 合计 **16 ready / 20 decrypt / 15 session_end / 0 fallback**。**10 个代理播放会话全部 samples/bytes 平衡闭合**：ep88 `0040` requests=3/16,266 samples/20,189,105B、ep89 `65af` requests=3/24,426/16,545,900B、ep90 `cc57` 1/6,565/5,633,011B、ep91 `ecf3` 2/11,140/9,034,698B、ep92 `c4d9` 3/6,611/4,061,798B、ep93 `9d06` 1/8,242/3,428,594B、ep94 `2239` 2/7,762/4,066,673B、`a404` 1/7,947/4,063,173B、`5539` 2/7,024/3,099,809B、ep99 区 `aa9f`（total=6,492,535，Task 12 记载的截断易发文件，本次 prepare 一次 ready）1/9,910/6,263,569B；5 个 `requests=0` 为下一集 preload 丢弃；ep100 终幕会话 `e1d8`（samples=9440，req1 整文件已 serve）force-stop 时在播未记录 session_end（终幕卡保持 player 存活，预期）。
- **本轮网络全程干净**：0 fallback、0 `cenc_decrypt_failed`、0 `head_read:deadline`/`upstream_deadline`/`head_status`/`head_short_body`；0 parse/strip/variant 拒绝（`moov_or_mdat` 0）；全程 0 `Error decoding video`、0 `decryption_key`、0 `EGL_BAD`/`Could not create EGL`、0 FATAL/SIGABRT/panic；`c2.goldfish.hevc.decoder` 299 行活跃。
- Range 证据（本轮直接观测到用户 seek 触发代理 mid-mdat 解密）：seek 跨切集重建时 c4d9 req1 `range=3488102-3658208/273 samples`、2239 req1 `range=4020897-4100886/212 samples`；自然 tail Range c4d9 req3 585 samples、5539 req2 `2926925-3064848/229 samples`；起播期 libmpv 重叠 mid-mdat Range 5 次（0040 req2/req3、65af req2/req3、ecf3 req2）。集内 seek（ep99 两次，20%→60%）命中 req1 整文件解密后的播放器缓冲（单集 3–6.3MB 一次 serve），与 Round 8/9 机制一致。
- `Error decoding audio` 2083 条严格集中在 2 个切集秒级窗口：00:09:55–57 共 738、00:11:26–30 共 1345（均 ~293/s，自然连播切集 teardown/recreate 风暴）；窗口后约 11.5 分钟、含 4 次受控 seek 与 ep92→ep100 全部代理会话零新增，0 视频错误、截图无花屏——符合 AGENTS.md 既有 reconfig 良性噪声判据。
- 像素：ep88 起播 p0–p4 **5/5 出画**（mean 76.3–147.3、std 44.1–62.9、diff 57.0–91.4、chg 79.6–93.0%，thumbX 194→280）；seek k1–k4 4/4（前拖 80% 触切集到 ep93、再回拖开头，thumbX 366→488→513→136→160，diff 25.2–75.8）；ep99 s1/s2（215→370→386，城门骑马→室内茶桌新场景）、v1/v2（148→346→360）均出画；ep100 w0 出画，w1 终幕卡「第一季完·第二季即将上线·敬请关注」完整（黑底白字 mean 15.5 但 std 49.4/diff 56.2/chg 89.5% 达标）。人眼复核 p2/k2/s1/v1/w0/w1 人物/字幕/弹幕清晰无花屏、音画同步。
- 操作/取证校准：后台重定向 `adb logcat -v time > file` 落盘有 1–2 分钟延迟（r15 早期事件在文件中缺失但 `logcat -d` 实时可见），最终证据以 force-stop 后 `adb logcat -d` 全量 dump（`logcat_final.log` 10,979 行）为准；进度条 y=2136 坐标仍准确，tap 进度条到接近片尾会触发自动连播切集（本轮 k 组因此从 ep91 快速进入 ep93），属产品行为非缺陷。
- 文件：无生产代码改动；tasks.md（新增并关闭 Task 18）与本文件。AGENTS.md 无需更新（所有现象均在既有分诊条目覆盖；仅本轮发现 logcat 重定向落盘延迟的取证注意，已记录于此供后续轮次参考）。
- 结论：HEAD eb63e92 在全新会话重建包上回归通过，AC-1–AC-8 维持满足；无遗留问题，spec 全部任务（1–18）闭环。

## Round 11 (Implementation regression, Task 19, 2026-11-06)

- 全新会话复验 HEAD a86180b（工作树干净；`git diff eb63e92..HEAD` 仅 progress.md/tasks.md 两个文档，零生产代码改动）：spec 18 个任务均已闭环，本轮新增并完成 Task 19（本地模拟器回归）。
- 门禁全绿：`gofmt -l`/`go vet ./...` 干净；`go test -race -count=1 ./...` ok 39.97s 无 race（core）；`flutter analyze` No issues；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 137/137；Kotlin `cleanTestDebugUnitTest testDebugUnitTest` 8 tests/0 failures（XML 00:29 新鲜）。重编 `libduanju_core.so`（15,704,208B，00:30）+ release APK（32.3MB，5 个必需 .so 齐全），install Success，冷启动 pid 9872，证据 gitignored 的 `build/verify/cenc/r16/`（最终 dump `logcat_final.log` 9,883 行）。
- 设备 E2E（00:31–00:49，约 18 分钟；ep91 选集格手动起播，4 次受控 seek，自动连播 ep91→ep100 终幕卡，终幕后手动重播 ep100 一次）：CENCDecrypt 合计 **16 ready / 21 decrypt / 15 session_end / 0 fallback**。**11 个在服代理会话全部 samples/bytes 平衡**（10 个正常 session_end 闭合，ep100 重播会话 9da0 force-stop 时在终幕卡 player 存活未闭合，与 Round 10 同型预期）：ep91 `e2e02d` 3/19,695/16,899,033B；ep92 `1eb85d` 2/11,140/9,034,698B；ep93 `32af` 3/6,611/4,061,798B（mid/tail Range 273/585 samples）；`b47d` 1/8,242/3,428,594B；`0b4a` 2/7,762/4,066,673B（**req1 即 mid-mdat Range `4020897-4100886/212 samples`**，与 Round 10 seek 跨切集范围一致）；`bfb7` 1/7,947/4,063,173B；`614a` 2/7,024/3,099,809B（tail 229 samples）；ep99 `4f37`（total=6,492,535 历史截断易发文件）prepare 一次 ready，1/9,910/6,263,569B；ep100 `43ba` 2/9,669/5,840,085B（tail 229）；ep100 重播 `9da0` 1/9,440/5,770,510B；详情页当前集预取 `b238` 3/28,320/17,311,530B。5 个 `requests=0` preload 丢弃。
- **本轮网络全程干净**：0 CENC fallback（全日志 6 处 "fallback" 字样均为系统 WindowManager `display-area-from-default-fallback`）、0 `cenc_decrypt_failed`、0 `head_read:deadline`/`upstream_deadline`/`head_status`/`head_short_body`；0 parse/strip/variant 拒绝；0 `Error decoding video`、0 `decryption_key`、0 `EGL_BAD`/`Could not create EGL`/`vo=gpu-next`、0 FATAL/SIGABRT/panic；`c2.goldfish.hevc.decoder` 284 行活跃。
- `Error decoding audio` 1222 条严格集中在单个切集窗口 00:34:02–06（293/s×4s+50，ep91 seek 交互后首次自动连播）；其后约 15 分钟、含 4 次受控 seek 与 ep92→ep100 全部代理会话零新增，0 视频错误、截图无花屏——符合 AGENTS.md reconfig 良性噪声判据。
- 像素：ep91 p0–p4 **5/5 出画**（mean 65.17–93.18、std 46.43–50.36、diff 47.82–54.68、chg 73.27–82.30%，thumbX 84→382）；受控 seek 4/4（ep91 70% k1 thumbX 444/91.68/64.34/88.43%、30% k2 228/80.87/42.81/72.16%；ep95 80% k3 464/69.75/54.20/79.48%、10% k4 112/34.19/46.81/69.84%）；ep100 重播 w1 出画，w2 终幕卡「第一季完·第二季即将上线」完整（mean 15.46/std 49.38/diff 66.02/chg 93.71%，实时弹幕在飞）。集内 seek 命中整文件解密缓冲（Round 8/9 同机制），用户 seek 随机访问由 Go 单测 100% 覆盖 + 本轮 0b4a mid-mdat Range + Round 5/7/10 e2e 持续担保。人眼复核无花屏、音画同步。
- 文件：无生产代码改动；tasks.md（新增并关闭 Task 19）与本文件。AGENTS.md 无需更新（所有现象均在既有分诊条目覆盖）。
- 结论：HEAD a86180b 在全新会话重建包上回归通过，AC-1–AC-8 维持满足；无遗留问题，spec 全部任务（1–19）闭环。

## Round 12 (Implementation regression, Task 20, 2026-11-06)

- 全新会话复验 HEAD d9d0d61（工作树干净；`git diff a86180b..HEAD` 仅 progress.md/tasks.md 两个文档，零生产代码改动）：spec 19 个任务均已闭环，本轮新增并完成 Task 20（本地模拟器回归）。
- 门禁全绿：`gofmt -l`/`go vet ./...` 干净；`go test -race -count=1 ./...` ok 40.5s 无 race（core）；`flutter analyze` No issues；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 137/137；Kotlin `cleanTestDebugUnitTest testDebugUnitTest` 8 tests/0 failures（XML 00:56 新鲜）。重编 `libduanju_core.so`（15,704,208B，00:57）+ release APK（32,305,013B/32.3MB，5 个必需 .so 齐全），install Success，冷启动 pid 11284，证据 gitignored 的 `build/verify/cenc/r17/`（最终 dump `logcat_final.log` 9,069 行）。
- 设备 E2E（00:58–01:09，约 11 分钟；详情页选集格 ep91 手动起播，4 次受控 seek，自动连播 ep91→ep99）：CENCDecrypt 合计 **16 ready / 21 decrypt / 14 session_end**。**9 个已闭合在服会话 samples/bytes 全部平衡**：cb064b（ep100 文件，进入详情时起播）3 次整文件 28,320 samples/17,311,530B（见下日志顺序注记）；ec2117（ep91）3/19,695/16,899,033；ccf5b4 2/11,140/9,034,698；d7e267 3/6,299/3,911,026（含 mid-mdat `3488102-3658208/273 samples` ×2）；a56251 2/5,986/2,260,847（**req1 即用户 seek 触发 mid-mdat `2171166-2259704/233 samples`**）；36f601 2/16,484/6,857,188；c14390 2/7,762/4,066,673（req2 `4020897-4100886/212 samples`，与 Round 10/11 seek 跨切集范围同型）；283545 1/7,947/4,063,173；a8d938 2/7,024/3,099,809（req1 自然 tail `2926925-3064848/229 samples`）。4973c9（ep99，total=6,492,535 历史截断易发文件）prepare 一次 ready、req1 整文件 9,910/6,263,569，force-stop 时在播未 END（预期）。6 个 `requests=0` 为下一集 preload 丢弃。
- **本轮网络全程干净**：0 CENC fallback（全日志 6 处 "fallback" 均为系统 WindowManager `display-area-from-default-fallback` 启动噪声，pid 668）、0 `cenc_decrypt_failed`、0 `head_read:deadline`/`upstream_deadline`/`head_status`/`head_short_body`；0 parse/strip/variant 拒绝（`moov_or_mdat` 0）；0 `Error decoding video`、0 `decryption_key`、0 `EGL_BAD`/`Could not create EGL`/`Failed initializing any suitable GPU`、0 FATAL/SIGABRT/panic/`vo=gpu-next`；`c2.goldfish.hevc.decoder` 311 行活跃。BAD_INDEX 140 / discarded 112 为已知 reconfig 良性噪声。
- 新观察（登记 tasks.md Issue 1，非播放缺陷）：cb064b 的 `session_end requests=2 ...`（00:59:50.698）比同会话 req3 `decrypt`（00:59:50.715）早打印 17ms——teardown 汇总与在途请求的日志顺序竞争，汇总行少计最后一笔；解密计数本身平衡（3×9440/5,770,510=17,311,530）。建议后续给汇总加闭合同步或改快照语义。
- `Error decoding audio` 1861 条严格集中在两个切集秒级窗口 01:01:22–25 与 01:02:58–01:03:00（均 ~293/s，快速连播 + seek 触底切集 teardown/recreate 风暴）；01:03 后约 6 分钟、含 4 次受控 seek 与 6+ 干净代理会话零新增，0 视频错误、截图无花屏——符合 AGENTS.md reconfig 良性噪声判据。
- 像素：ep91 起播 p0/p1/p3/p4 **4/4 出画**（mean 48.31–104.87、std 35.9–49.2、diff 46.3–60.5、chg 76.9–86.0%，thumbX 106→527→71→103；p2 为 ep93 加载转圈过渡黑帧，header 明示第 93 集 + spinner）；受控 seek k2（66.63/48.30/thumb547，暂停态恢复后）、k3 回拖（29.44/33.82/thumb158）、k4 前拖（68.88/47.72/thumb455，ep95 特写「真要有人盯上你们」）、u0/u1 自动连播（80.80/63.44，ep99 城门骑马「门后就是偏院」）、v1 ep99 seek ~65%（60.74/48.49/thumb378）、w0 seek 后保持帧（与 v1 同帧、暂停覆盖层）全部出画。人眼复核 p0/k4/u1/w0 人物/字幕/弹幕清晰无花屏、音画同步。seek 到接近片尾会触发自动连播且可能进入暂停态（k1=ep94 暂停覆盖层，点中央播放钮恢复），均为 AGENTS.md 已记载的产品行为。
- 文件：无生产代码改动；tasks.md（新增并关闭 Task 20，新增 Issue 1）与本文件。AGENTS.md 无需更新（所有现象均在既有分诊条目覆盖）。
- 结论：HEAD d9d0d61 在全新会话重建包上回归通过，AC-1–AC-8 维持满足；spec 全部任务（1–20）闭环，仅余 Issue 1 低优先级日志计数瑕疵待后续轮次处理。

## Round 13

- Task completed: Issue 1（session_end 汇总早于最后一笔在途 decrypt 的日志顺序竞争），TDD 修复 + 全量门禁 + 模拟器回归（Task 21）。
- Root cause: `nativeRelease` 在 `stream.mu` 临界区内直接读原子计数打印 session_end，而在途 `nativeServe` 在写完响应体后才 Add 计数（实测可晚 17ms），汇总少计最后一笔；仅日志可读性问题，解密数据本身平衡。
- Fix (commit 0f5ccb1, native/core/app_stream.go): `nativeStreamSession` 新增 `serveWG sync.WaitGroup`；`nativeServe` 命中会话时在 `stream.mu` 临界区内 `Add(1)`、defer `Done()`（Add 与 release 的 Wait 经同一把锁串行化，无 WaitGroup 误用）；`nativeRelease` 删会话后在锁外 goroutine 调 `emitCENCSessionEnd(3s)`——`cencSummary` 等待 WG 归零再读计数，不阻塞平台线程；超时则输出快照并追加 ` inflight=1 snapshot=1`。
- Tests: 新增 TestCENCSessionSummaryWaitsForInFlightServe / ...SnapshotWhenInFlightStalls / TestNativeReleaseDoesNotBlockOnInFlightServe（真实阻塞 HTTP 上游，-race 验证 Add/Wait/Done 顺序），nativeRelease/cencSummary/emitCENCSessionEnd 行覆盖 100%。门禁：gofmt/vet 干净；go test -race -count=1 ./... ok 40.3s（core 56.1%）；flutter analyze No issues；flutter test 137/137；Kotlin 8/0。
- Build/device: libduanju_core.so 15,706,832B + release APK 32,306,141B（5 个必需 .so 齐全）install Success，emulator-5554 冷启动 pid 12726，证据 build/verify/cenc/r18/。
- 设备验证 01:34–01:38（ep99→自动连播 ep100→双向 seek→BACK）：2 ready / 6 decrypt / 2 session_end / 0 fallback。两个会话 session_end 均严格晚于同会话最后一笔 decrypt 且计数完全闭合：41b8(ep99) requests=3 samples=17091(3434+9910+3747) bytes=9395707；4e2f(ep100) requests=3 samples=28320(9440×3) bytes=17311530(5770510×3)；无 snapshot 后缀。0 cenc_decrypt_failed / 0 deadline / 0 variant 拒绝 / 0 Error decoding video / 0 Error decoding audio / 0 decryption_key / 0 EGL_BAD / 0 FATAL；c2.goldfish.hevc.decoder 活跃。
- 像素：p0–p4 5/5 出画（mean 47.8–64.5、diff 38.9–46.5、chg 61.9–69.7%）；ep100 前拖 85% k1（diff 52.6/chg 77.6% 新场景）、回拖 k2（diff 41.7/chg 74.3%）均出画，人眼复核无花屏。
- Next: spec 任务 1–21 + Issue 1 全部闭环，无遗留；如继续 loop，可做新的改进项或常规回归轮。

## Round 14 (Implementation regression, Task 22, 2026-11-06)

- 全新会话复验 HEAD 452f835（工作树干净；`git diff 0f5ccb1..HEAD` 仅 progress/tasks/AGENTS 三个文档，零生产代码改动）：spec 21 个任务 + Issue 1 均已闭环，本轮新增并完成 Task 22（本地模拟器回归）。
- 门禁全绿：`gofmt -l`/`go vet ./...` 干净；`go test -race -count=1 ./...` ok 40.5s 无 race（core）；`flutter analyze` No issues；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 137/137；Kotlin `cleanTestDebugUnitTest testDebugUnitTest` BUILD SUCCESSFUL，8 tests/0 failures（XML 01:45 新鲜）。重编 `libduanju_core.so`（15,706,832B，01:46）+ release APK（32,306,129B/32.3MB，5 个必需 .so 齐全），install Success，冷启动 pid 13382，证据 gitignored 的 `build/verify/cenc/r19/`（最终 dump `logcat_final.log` 3,205 行）。
- 设备 E2E（01:47–01:57，约 10 分钟；详情页自动起播 ep100 → 全屏继续 → ep100 完整播至终幕卡 → BACK → 选集格起播 ep99 → 双向 seek → BACK）：CENCDecrypt 合计 **4 ready / 9 decrypt / 3 session_end / 0 fallback**。e43f15112c01（ep100，samples=9440，total=5,988,692）4 笔：req1 整文件 9440、req2 起播期重叠 mid-mdat `537660-5912844/8804`、req3/req4 前拖 85% 后恢复序列的用户交互触发（tail `5843269-5912844/229` + 近整文件 `537660-5912844/8804`，01:49:58.398/.423），BACK 后 01:54:35.820 `session_end requests=4 samples=27277 bytes=16590453`（9440+8804+229+8804；5,770,510+5,375,184+69,575+5,375,184）严格晚于最后一笔 decrypt 且完全闭合。39faa039b282（ep99，total=6,492,535 历史截断易发文件，prepare 一次 ready）2 笔（整文件 9910/6,263,569 + 近全量 `149358-6412927/9910`），session_end `requests=2 samples=19820 bytes=12527138` 闭合；9de054b1f6ec（ep100 preload）`requests=0` 丢弃；560afa807303（BACK 回详情页后 ep99 从已看位置自动续播的重建会话）3 笔（整文件 + mid-mdat `3289985-6412927/6856` ×2，cum 23,622 平衡），force-stop 时在播无 session_end（预期）。无 `inflight=1 snapshot=1`——Issue 1 的 serveWG 闭合同序在设备现场再次验证。
- **本轮网络全程干净**：0 `cenc_decrypt_failed`、0 CENC fallback、0 `head_read:deadline`/`upstream_deadline`/`head_status`/`head_short_body`；0 parse/strip/variant 拒绝（`moov_or_mdat` 0）；0 `Error decoding video`、**0 `Error decoding audio`**（本轮无切集 teardown 风暴，音频亦零错误）、0 `decryption_key`、0 `EGL_BAD`/`Could not create EGL`、0 FATAL/SIGABRT/panic；`c2.goldfish.hevc.decoder` 71 行活跃。
- 像素：ep100 p0–p4 **5/5 出画**（mean 54.52–99.71、std 27.78–78.54、diff 38.51–73.87、chg 71.91–82.15%，thumbX 127→235）；前拖 85% k1 有效帧（56.03/43.82，木门战术角色，暂停态为已知产品行为）、恢复 k3 烛桌三人场景、回拖 10% k4（55.90/43.53/diff 38.88/chg 75.57%，thumbX 98，字幕「家主和少主一夜横亡」）；w1–w3 持续播放 thumbX 98→411 三帧 3/3，w5 终幕卡「第一季完·第二季即将上线·敬请关注」完整（进度 100%，实时弹幕）。ep99 e99_0–2 + s1（前拖 ~75%，「也就糊弄过去了」）/s2/s3（回拖 ~20%，城门双骑「门后就是偏院」）/s4（恢复 94.91/61.62/90.41%，thumb 148→163）**7/7 出画**。人眼复核无花屏、音画同步。
- Range 证据：ep100 用户交互（前拖 85% 恢复序列）直接产生代理 tail 229 + 近整文件 8804 samples 两笔 mid-mdat/tail decrypt；ep99 双向 seek 命中 req1 整文件解密后的播放器缓冲（与 Round 8/9 同机制）；Range 随机访问另由 Go 单测（parseCENCRange/decryptRange 100%）与历轮 e2e 担保。
- 文件：无生产代码改动；tasks.md（新增并关闭 Task 22）与本文件。AGENTS.md 无需更新（所有现象均在既有分诊条目覆盖）。
- 结论：HEAD 452f835 在全新会话重建包上回归通过，AC-1–AC-8 维持满足；spec 任务 1–22 全部闭环，无遗留问题。

## Round 15 (Implementation regression, Task 23, 2026-11-06)

- 全新会话复验 HEAD 413906d（工作树干净；`git diff 452f835..HEAD` 仅 progress.md/tasks.md 两个文档，零生产代码改动）：spec 22 个任务 + Issue 1 均已闭环，本轮新增并完成 Task 23（本地模拟器回归）。
- 门禁全绿：`gofmt -l`/`go vet ./...` 干净；`go test -race -count=1 ./...` ok 40.2s 无 race（core）；`flutter analyze` No issues；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 137/137；Kotlin `cleanTestDebugUnitTest testDebugUnitTest` BUILD SUCCESSFUL，8 tests/0 failures（XML 02:07 新鲜）。重编 `libduanju_core.so`（15,706,832B，02:08）+ release APK（32,306,125B/32.3MB，5 个必需 .so 齐全），install Success，冷启动 pid 14479，证据 gitignored 的 `build/verify/cenc/r20/`（最终 dump `logcat_final.log` 9,849 行，逐会话脚本核对 reqMatch/bal/endAfterDec 全 True）。
- 设备 E2E（02:10–02:27，约 17 分钟；进详情页自动起播当前集 ep99 → 选集格起播 ep91 → ep93/ep97 两组受控双向 seek → 自动连播 ep91→ep100 近片尾 → BACK）：CENCDecrypt 合计 **15 ready / 21 decrypt / 15 session_end / 0 fallback**。**10 个在服会话全部 samples/bytes 平衡闭合**：fbe55f（详情页自动起播 ep99，total=6,492,535 历史截断易发文件 prepare 一次 ready）3/23,853/12,885,585；ep91 c8b58d 3/19,695/16,899,033；f9f457 3/16,710/13,552,047；0eafca 3（**mid-mdat 3488102-3658208/273 samples**+全量+tail 585）/6,611/4,061,798；98d886 1/8,242/3,428,594；74b648 2（**mid-mdat 4020897-4100886/212 samples**+全量）/7,762/4,066,673；128d6a 1/7,947/4,063,173；e474e0 2（tail 2926925-3064848/229）/7,024/3,099,809；62657f（ep99 文件）1/9,910/6,263,569；ep100 7910d6 2（tail 5843269-5912844/229+全量 9440）/9,669/5,840,085。5 个 requests=0 为下一集 preload 丢弃。**所有 session_end 严格晚于同会话最后一笔 decrypt 且计数一致，0 个 inflight=1 snapshot=1**——Issue 1 serveWG 闭合同序再次验证。
- **本轮网络全程干净**：app pid 0 fallback、0 cenc_decrypt_failed、0 head_read:deadline/upstream_deadline/head_status/head_short_body；0 parse/strip/variant 拒绝（moov_or_mdat 0，全日志无任何 cenc fail/error 行）；0 Error decoding video、0 decryption_key/demuxer-lavf key、0 EGL_BAD/Could not create EGL、0 FATAL/SIGABRT/panic/vo=gpu-next；c2.goldfish.hevc.decoder 269 行活跃；BAD_INDEX/discarded 218 行为已知 reconfig 良性噪声。
- Error decoding audio 1367 条严格集中在单个切集窗口 02:12:19.278–02:12:23.296（~293/s×4s，ep91→ep92/93 自动连播 teardown 风暴）；窗口后约 15 分钟、含两组受控 seek 与 13 个后续会话零新增，0 视频错误、截图无花屏——符合 AGENTS.md reconfig 良性噪声判据。
- 像素：ep91 p0–p4 **5/5 出画**（mean 63.25–93.96、std 41.73–51.58、diff 39.25–53.82、chg 67.59–81.27%、thumbX 82→319）；ep93 seek 组 k1–k4 4/4（前拖 thumbX 319→499≈80%、回拖→82≈10%、恢复→115）；ep97 seek 组 s1–s3 3/3（51→488≈80%→136≈20%→159）；ep100 w0 近片尾出画（42.61/39.78/34.22/68.75%）。人眼复核 k1/k3/s1/s2/w0 人物/字幕/弹幕清晰无花屏、音画同步。受控 seek 多命中整文件解密后的播放器缓冲（Round 8/9/14 同机制），mid-mdat 随机访问由切集重建会话两笔（273/212 samples，与 Round 10/11/12 同范围）、两笔自然 tail（229 samples）及 Go 单测 100% 覆盖持续担保。
- 文件：无生产代码改动；tasks.md（新增并关闭 Task 23）与本文件。AGENTS.md 无需更新（所有现象均在既有分诊条目覆盖）。
- 结论：HEAD 413906d 在全新会话重建包上回归通过，AC-1–AC-8 维持满足；无遗留问题，spec 全部任务（1–23）闭环。

## Round 16 (Implementation regression, Task 24, 2026-11-06)

- 全新会话复验 HEAD f5031e2（工作树干净；`git diff 413906d..HEAD` 仅 progress.md/tasks.md 两个文档，零生产代码改动）：spec 23 个任务 + Issue 1 均已闭环，本轮新增并完成 Task 24（本地模拟器回归）。
- 门禁全绿：`gofmt -l`/`go vet ./...` 干净；`go test -race -count=1 ./...` ok 40.4s 无 race（core）；`flutter analyze` No issues；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 137/137；Kotlin `cleanTestDebugUnitTest testDebugUnitTest` BUILD SUCCESSFUL，8 tests/0 failures（XML 02:35 新鲜）。重编 `libduanju_core.so`（15,706,832B，02:36）+ release APK（32,306,129B/32.3MB，5 个必需 .so 齐全），install Success，冷启动 pid 15846，证据 gitignored 的 `build/verify/cenc/r21/`（最终 dump `logcat_final.log` 12,415 行，逐会话脚本核对 reqMatch/bal/endAfterDec 全 OK）。
- 设备 E2E（02:37–02:59，约 22 分钟；进详情页自动起播 ep100 → 选集格 ep91 → 前拖 85%/回拖 15%/80% → 自动连播 ep91→ep100 → ep100 末尾重播走至终幕卡）：CENCDecrypt 合计 **17 ready / 26 decrypt / 17 session_end / 0 fallback**。**12 个在服会话全部 samples/bytes 平衡闭合**，0 个 `inflight=1 snapshot=1`；5 个 requests=0 为下一集 preload 丢弃。所有 session_end 严格晚于同会话最后一笔 decrypt 且计数一致（如 5445 end 02:56:24 vs 末笔 decrypt 02:53:06；b38d end 02:59:43 vs 02:56:31）——Issue 1 serveWG 闭合同序持续有效。
- Range 证据：2478 mid-mdat `3488102-3658208/273 samples`（+tail 585）、140b 用户 seek `2171166-2259704/233 samples`、7dca 切集重建 `4020897-4100886/212 samples`、a4e2/5445 自然 tail `2926925-3064848/229` 与 `5843269-5912844/229`；ep99（total=6,492,535 历史截断易发文件）prepare 一次 ready。
- **本轮网络全程干净**：0 `cenc_decrypt_failed`/head_read:deadline/upstream_deadline/head_status/head_short_body、0 parse/strip/variant 拒绝（moov_or_mdat 0）、0 `Error decoding video`、0 `decryption_key`、0 `EGL_BAD`/`Could not create EGL`、0 FATAL/SIGABRT/panic/vo=gpu-next；c2.goldfish.hevc.decoder 336 行活跃。7 处 "fallback" 字样均非 App（6 条 WindowManager pid 668 启动噪声、1 条 bsjy pid 16301）；BAD_INDEX/discarded 280 行为已知 reconfig 良性噪声。
- `Error decoding audio` 1345 条严格集中在单个切集窗口 02:39:48–52（293/293/293/293/173，ep91 前拖 85% 触底快速连播 teardown 风暴）；窗口后约 20 分钟、含双向 seek 与 11 个后续代理会话零新增，0 视频错误、截图无花屏——符合 AGENTS.md reconfig 良性噪声判据。
- 像素：ep91 p0–p4 **5/5 出画**（mean 78.1–114.5、std 47.1–59.8、diff 48.0–62.8、chg 76.0–86.6%，thumbX 94→472）；双向 seek s1(thumb141)→s2(443)→s3(146)→s4(166 推进帧) 全出画；ep100 终幕卡 w3「第一季完·第二季即将上线·敬请关注」完整（mean 15.46/std 49.38/diff 66.25/chg 94.36%，实时弹幕）。人眼复核无花屏、音画同步。
- 文件：无生产代码改动；tasks.md（新增并关闭 Task 24）与本文件。AGENTS.md 无需更新（所有现象均在既有分诊条目覆盖）。
- 结论：HEAD f5031e2 在全新会话重建包上回归通过，AC-1–AC-8 维持满足；无遗留问题，spec 全部任务（1–24）闭环。

## Round 17 (Implementation regression, Task 25, 2026-11-06)

- 全新会话复验 HEAD e634e7c（工作树干净；`git diff f5031e2..HEAD` 仅 progress.md/tasks.md 两个文档，零生产代码改动）：spec 24 个任务 + Issue 1 均已闭环，本轮新增并完成 Task 25（本地模拟器回归）。
- 门禁全绿：`gofmt -l`/`go vet ./...` 干净；`go test -race -count=1 ./...` ok 41.8s 无 race（core）；`flutter analyze` No issues；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 137/137；Kotlin `cleanTestDebugUnitTest testDebugUnitTest` BUILD SUCCESSFUL，8 tests/0 failures（XML 03:09 新鲜）。重编 `libduanju_core.so`（15,706,832B，03:09）+ release APK（32,306,125B/32.3MB，5 个必需 .so 齐全），install Success，冷启动 pid 17560，证据 gitignored 的 `build/verify/cenc/r22/`（持续 tag 抓取 `cenc.log` 54 行 + 最终 dump `logcat_final.log` 9,658 行）。
- 设备 E2E（03:11–03:25，约 14 分钟；详情页自动起播 ep100 → 选集格 ep91 起播 → 前拖 80% → 账号续看位置快速连播 ep93→ep100 → ep95 受控双向 seek → ep99 自然播放 → ep100 重播走至终幕卡 → force-stop）：CENCDecrypt 合计 **16 ready / 22 decrypt / 15 session_end**。脚本逐会话核对：**10 个已闭合在服会话 reqSeq/bal/endAfterDec 全 True，0 个 `inflight=1 snapshot=1`**；5 个 `requests=0` 为下一集 preload 丢弃；b7cbdc（ep100 重播）force-stop 时终幕卡在播、player 存活无 END（预期）。Range 证据：6bb1dd 切集重建 mid-mdat `3488102-3658208/273 samples` + `3337330-3658208/585`（起始偏移与 Round 10/11/12/13 同型），b140c8 自然 tail `2926925-3064848/229`，9305e4（ep100）tail `5843269-5912844/229` + 全量；d2bdb8（ep99，total=6,492,535 历史截断易发文件）prepare 一次 ready、整文件 9,910/6,263,569。
- **本轮网络全程干净**：app pid 0 fallback、0 `cenc_decrypt_failed`、0 `head_read:deadline`/`upstream_deadline`/`head_status`/`head_short_body`；0 parse/strip/variant 拒绝（`moov_or_mdat` 0）；0 `Error decoding video`、0 `decryption_key`/demuxer-lavf key、0 `EGL_BAD`/`Could not create EGL`/`Failed initializing any suitable GPU`、0 FATAL/SIGABRT/panic/`vo=gpu-next`；`c2.goldfish.hevc.decoder` 284 行活跃；BAD_INDEX/discarded 241 行为已知 reconfig 良性噪声。
- `Error decoding audio` 1226 条严格集中在单个切集窗口 03:13:06.488–03:13:10.512（293/293/293/293/54，ep91 前拖 80% 播完后快速连播 ep93 的 teardown 风暴）；窗口后约 12 分钟、含 ep95 双向受控 seek 与 ep99/ep100 全部代理会话零新增，0 视频错误、截图无花屏——符合 AGENTS.md reconfig 良性噪声判据。
- 产品行为注记（非缺陷）：ep92 被账号续看位置快速跳过（preload requests=0 丢弃、播放器未 open 媒体，故无 CENC 会话也无 fallback）；ep100 播到末帧进入暂停态，点中央播放钮从头重播（与 Round 11 同型）。
- 像素：ep91 起播 p0–p4 **5/5 出画**（mean 66.86–93.98、std 49.56–52.23、diff 55.28–68.80、chg 82.20–89.96%，thumbX 93→281→307→334→363）；前拖 ~80% k1（thumbX 491，55.68/38.68/69.47%，手部特写）；ep95 受控双向 seek s1 回拖 ~11%（thumbX 120，四人烛桌「李逵」）、s2 前拖 ~85%（子弹排特写「秦州那边」）、s3 恢复推进 3/3；ep99 u1/u2/w0（城门棺椁「林公子尽可来寻姚某」→茶桌血迹）、ep100 w2/w3 出画；w7 终幕卡「第一季完·第二季即将上线·敬请关注」完整（进度 100%，实时弹幕「不换装吗」「太棒了还有」）；u0（ep98 进度 100%）为已知切集过渡纯黑帧。人眼复核 p0/k1/s1/s2/u2/w0/w7 人物/字幕/弹幕清晰无花屏、音画同步。ep95 seek 命中整文件解密后的播放器缓冲（Round 8/9/14 同机制），mid-mdat 随机访问另由本轮 273/585 samples 切集 Range、两笔自然 tail 229 及 Go 单测（parseCENCRange/decryptRange 100% 覆盖）持续担保。
- 文件：无生产代码改动；tasks.md（新增并关闭 Task 25）与本文件。AGENTS.md 无需更新（所有现象均在既有分诊条目覆盖）。
- 结论：HEAD e634e7c 在全新会话重建包上回归通过，AC-1–AC-8 维持满足；spec 全部任务（1–25）+ Issue 1 闭环，无遗留问题。

## Round 18 (Implementation regression, Task 26, 2026-11-06)

- 全新会话复验 HEAD c6b7049（工作树干净；`git diff e634e7c..HEAD` 仅 progress.md/tasks.md 两个文档，零生产代码改动）：spec 25 个任务 + Issue 1 均已闭环，本轮新增并完成 Task 26（本地模拟器回归）。
- 门禁全绿：`gofmt -l`/`go vet ./...` 干净；`go test -race -count=1 ./...` ok 40.3s 无 race（core）；`flutter analyze` No issues；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 137/137；Kotlin `cleanTestDebugUnitTest testDebugUnitTest` BUILD SUCCESSFUL，8 tests/0 failures（XML 03:32 新鲜）。重编 `libduanju_core.so`（15,706,832B，03:33）+ release APK（32,306,129B/32.3MB，5 个必需 .so 齐全），install Success，冷启动 pid 18818，证据 gitignored 的 `build/verify/cenc/r23/`（持续 tag 抓取 `cenc.log` 54 行 + 最终 dump `logcat_final.log` 9,840 行，逐会话脚本核对 req 序列/平衡/endAfterDec 全 OK）。
- 设备 E2E（03:34–03:51，约 17 分钟；详情页自动起播 ep100 → 选集格 ep91 → 前拖 80% 触发 ep91→ep93 快速连播（ep94 疑被账号续看位置跳过）→ ep97 受控双向 seek → 自动连播 ep98→ep100 → ep100 重播走至终幕卡 → BACK+force-stop）：CENCDecrypt 合计 **16 ready / 21 decrypt / 16 session_end / 0 fallback**。**11 个在服会话全部 req 序列正确、samples/bytes 平衡、session_end 不早于同会话末笔 decrypt**，0 个 `inflight=1 snapshot=1`；5 个 requests=0 为下一集 preload（1a4016/b2edf1/f7de/df58af/26fba8）。925ae4（详情页自动 ep100）末笔 decrypt 与 session_end 同毫秒 03:35:01.160（decrypt 行在前，等待 goroutine 同 M 唤醒，不违反 Issue 1 顺序保证）。
- Range 证据：**用户 seek 直接触发代理 mid-mdat 解密两笔**——ef676e（ep93）req1/req3 `3488102-3658208/273 samples`、e60627（ep96）req1 `4020897-4100886/212 samples`（起始偏移与 Round 10–17 同型）；自然 tail 两笔 c84553（ep98）`2926925-3064848/229`、309fbf（ep100）`5843269-5912844/229`；ep99（208bb7，total=6,492,535 历史截断易发文件）prepare 一次 ready、整文件 9,910/6,263,569；273eee（ep100 重播）1/9,440/5,770,510。
- **本轮网络全程干净**：0 cenc_decrypt_failed、0 CENC fallback（全日志 20 处 "fallback" 字样均为系统 pid 668 RoleController/WindowManager 启动噪声）、0 head_read:deadline/upstream_deadline/head_status/head_short_body；0 parse/strip/variant 拒绝（moov_or_mdat 0）；0 Error decoding video、0 decryption_key/demuxer-lavf key、0 EGL_BAD/Could not create EGL/Failed initializing any suitable GPU、0 FATAL/SIGABRT/panic/vo=gpu-next；c2.goldfish.hevc.decoder 276 行活跃；BAD_INDEX 136 / discarded 96 为已知 reconfig 良性噪声。
- `Error decoding audio` 973 条严格集中在单个切集窗口 03:36:43.042–03:36:46.062（293/293/293/94，~293/s，ep91 前拖 80% 触底快速连播 ep92/93 的 teardown 风暴，077ba4 end 03:36:42.962 与 2b90ef ready 03:36:43.669 之间）；窗口后约 15 分钟、含 ep97 双向受控 seek、ep98→ep100 及重播全部代理会话零新增，0 视频错误、截图无花屏——符合 AGENTS.md reconfig 良性噪声判据。
- 像素：ep91 p0–p4 **5/5 出画**（mean 81.86–104.03、diff 18.22–50.88、chg 30.89–87.59%、thumbX 106→284）；前拖/回拖 k1（thumbX 480≈88%，109.22/56.09/86.39%）→快速连播 ep93 k2/k3/k4（thumb 50→136→166，k3 夜间背影 mean 13.17/std 23.44 过阈、人眼复核正常）；ep97 u1/u2（thumb 311→333）+ 受控双向 seek s1–s4 **4/4**（前拖 495→512≈85% 烛桌林昭京特写字幕「从八品巡检」、回拖 145→168≈15%）；ep100 末帧暂停 w0（42.61/39.78 真实帧）、重播 w2/w3（thumb 402→428）、终幕卡 w4/w5（15.46/49.38，「第一季完·第二季即将上线·敬请关注」完整，实时弹幕「不换装吗」「太棒了还有」）。人眼复核 p0/k3/u2/s1/w0/w5 人物/字幕/弹幕清晰无花屏、音画同步。ep97 seek 命中整文件解密后的播放器缓冲（Round 8/9/14 同机制），Range 随机访问另由 Go 单测 parseCENCRange/decryptRange 100% 覆盖持续担保。
- 文件：无生产代码改动；tasks.md（新增并关闭 Task 26）与本文件。AGENTS.md 无需更新（所有现象均在既有分诊条目覆盖）。
- 结论：HEAD c6b7049 在全新会话重建包上回归通过，AC-1–AC-8 维持满足；spec 任务 1–26 + Issue 1 全部闭环，无遗留问题。

## Round 19 (Implementation regression, Task 27, 2026-11-06)

- 全新会话复验 HEAD f626350（工作树干净；`git diff c6b7049..HEAD` 仅 progress.md/tasks.md 两个文档，零生产代码改动）：spec 26 个任务 + Issue 1 均已闭环，本轮新增并完成 Task 27（本地模拟器回归）。
- 门禁全绿：`gofmt -l`/`go vet ./...` 干净；`go test -race -count=1 ./...` ok 40.15s 无 race（core）；`flutter analyze` No issues；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 137/137；Kotlin `cleanTestDebugUnitTest testDebugUnitTest` BUILD SUCCESSFUL，8 tests/0 failures（XML 03:59 新鲜）。重编 `libduanju_core.so`（15,706,832B，04:00）+ release APK（32,306,141B/32.3MB，5 个必需 .so 齐全），install Success，冷启动 pid 20209，证据 gitignored 的 `build/verify/cenc/r24/`（持续全量抓取 `logcat_live.log` + 最终 dump `logcat_final.log` 9,498 行，audit.py 逐会话脚本核对 req 序列/平衡/endAfterDec 全 OK）。
- 设备 E2E（04:01:11–04:16:15，约 15 分钟；详情页自动起播 ep100 → 选集格 ep91 → 前拖 ~65% 触发 ep91→ep93 快速连播（ep94 被续看位置跳过，与 Round 18 同型）→ ep93 回拖 → ep95 受控双向 seek → 自动连播 ep96→ep100 → 终幕卡 → 手动重播 → BACK×2 + force-stop）：CENCDecrypt 合计 **16 ready / 22 decrypt / 16 session_end / 0 fallback**。**全部 16 个会话 req 序列正确、samples/bytes 平衡、session_end 不早于同会话末笔 decrypt**，0 个 `inflight=1 snapshot=1`；4 个 requests=0 为下一集 preload（58c2d0/890bb3/78b869/ef2d1e）；重播会话 0d603b 经 BACK 释放后同样闭合（2/17,386/10,740,778）。
- Range 证据：**用户 seek 直接触发代理 mid-mdat 解密两笔**——616638（ep93）req1/req3 `3488102-3658208/273 samples`（+req2 全量 0-3658208）、bd447f（ep96）req1 `4020897-4100886/212 samples`（+req2 全量）；ep99（34140d，total=6,492,535 历史截断易发文件）prepare 一次 ready、整文件 9,910/6,263,569；ep95 集内双向 seek（thumb 174→426→175）命中 req1 整文件解密后的播放器缓冲（Round 8/9/14 同机制）。
- **本轮网络全程干净**：0 cenc_decrypt_failed、0 CENC fallback（全日志 10 处 "fallback" 字样均为系统 pid 668 RoleController/WindowManager 启动噪声）、0 head_read:deadline/upstream_deadline/head_status/head_short_body；0 parse/strip/variant 拒绝（moov_or_mdat 0）；0 Error decoding video、0 decryption_key/demuxer-lavf-o、0 EGL_BAD/Could not create EGL/Failed initializing any suitable GPU、0 FATAL/SIGABRT/panic/vo=gpu-next；c2.goldfish.hevc.decoder 279 行活跃；BAD_INDEX 135 / discarded 98 为已知 reconfig 良性噪声。
- `Error decoding audio` 1233 条严格集中在单个切集窗口 04:02:57–04:03:01（293/293/293/293/61，~246–293/s，ep91 前拖触底快速连播 ep92/93 的 teardown 风暴）；窗口后约 13 分钟、含 ep95 双向受控 seek、ep96→ep100、终幕卡与重播全部代理会话零新增，0 视频错误、截图无花屏——符合 AGENTS.md reconfig 良性噪声判据。
- 像素：ep91 p0–p4 **5/5 出画**（mean 63.68–92.80、std 45.72–55.46、diff 26.49–69.21、chg 49.94–90.95%，thumbX 96→277→302→328→354）；前拖 k1 落 ep93 战术装具近景字幕「诊金药钱都已有人付过了」（40.90/51.19/48.91/81.74%），回拖 k2 落 ep95 烛桌绿衫女（35.06/29.05/42.84/74.48%）；ep95 受控双向 seek s1（thumb 426≈80% 男主近景「我明白了」33.63/32.94/33.83/69.71%）→s2（thumb 175≈15% 回到烛桌同场景 34.96/29.16/33.76/69.53%）2/2；ep100 u1 茶桌血迹（52.85/45.04/42.69/76.76%）；终幕卡 w1「第一季完·第二季即将上线·敬请关注」完整（15.46/49.38/53.40/88.71%，实时弹幕「不换装吗」「[捂脸]看完一季…太棒了还有」）；重播 w2/w3（65.35→52.89，thumb 51→154 推进）。人眼复核 p0/k1/k2/s1/s2/u1/w1 人物/字幕/弹幕清晰无花屏、音画同步。Range 随机访问另由 Go 单测 parseCENCRange/decryptRange 100% 覆盖持续担保。
- 文件：无生产代码改动；tasks.md（新增并关闭 Task 27）与本文件。AGENTS.md 无需更新（所有现象均在既有分诊条目覆盖）。
- 结论：HEAD f626350 在全新会话重建包上回归通过，AC-1–AC-8 维持满足；spec 任务 1–27 + Issue 1 全部闭环，无遗留问题。

## Round 20 (Implementation regression, Task 28, 2026-11-06)

- 全新会话复验 HEAD 94ed75c（工作树干净；`git diff f626350..HEAD` 仅 progress.md/tasks.md 两个文档，零生产代码改动）：spec 27 个任务 + Issue 1 均已闭环，本轮新增并完成 Task 28（本地模拟器回归）。
- 门禁全绿：`gofmt -l`/`go vet ./...` 干净；`go test -race -count=1 ./...` ok 40.2s 无 race（core）；`flutter analyze` No issues；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 137/137；Kotlin `cleanTestDebugUnitTest testDebugUnitTest` BUILD SUCCESSFUL，8 tests/0 failures（XML 04:25 新鲜）。重编 `libduanju_core.so`（15,706,832B，04:26）+ release APK（32,306,125B/32.3MB，5 个必需 .so 齐全），install Success，冷启动 pid 21503，证据 gitignored 的 `build/verify/cenc/r25/`（持续 tag 抓取 `cenc.log` 47 行 + 全量 `logcat_live.log`/最终 dump `logcat_final.log` 11,352 行；audit.py 逐会话脚本核对 req 序列/平衡/endAfterDec 全 OK；本轮 logcat 为 threadtime 格式，正则相应调整为 `CENCDecrypt: `）。
- 设备 E2E（04:27:20–04:44:33，约 17 分钟；详情页预开 ep100 → 全屏重播 ep100 → 选集格起播 ep91 → 前拖 ~80% 播完跳过 ep92 连播 ep93 → ep93 回拖手势跨切集跳过 ep94 到 ep95 → ep95 受控双向 seek（前拖 ~80%/回拖 ~20%）→ 自动连播 ep96→ep100 → 终幕卡 → BACK 退出 + force-stop）：CENCDecrypt 合计 **14 ready / 19 decrypt / 14 session_end / 0 fallback**。**全部 14 个会话 req 序列正确、samples/bytes 平衡、session_end 不早于同会话末笔 decrypt**，0 个 `inflight=1 snapshot=1`；4 个 `requests=0` 为下一集 preload（74ab=ep92、1d56=ep94、07c25=ep96、525f7b=ep98）。在服 10 会话：ce9f6c（详情页 ep100，含 mid-range 942576-5912844/7946）2/17,386/10,740,778；e578d5（全屏 ep100）3/15,236/9,805,400；3de1f9（ep91）2/13,130/11,266,022；9ab1（ep93）2/11,140/9,034,698；90fadb（ep95）3/24,726/10,285,782；131cef（ep96）2（**切集重建 mid-mdat `4020897-4100886/212 samples`**+全量）/7,762/4,066,673；3a2953（ep97）1/7,947/4,063,173；7423c8（ep98）2（**自然 tail `2926925-3064848/229 samples`**+全量）/7,024/3,099,809；914f4d（ep99，total=6,492,535 历史截断易发文件）prepare 一次 ready、1/9,910/6,263,569；65ae74（ep100）1/9,440/5,770,510（BACK 后 04:44:33 闭合）。
- **本轮网络全程干净**：0 cenc_decrypt_failed、App pid 0 CENC fallback（全日志 11 处 "fallback" 字样：10 条系统 pid 668 RoleController/WindowManager、1 条 pid 2002 WellbeingSettingsProvider TimeoutException）、0 head_read:deadline/upstream_deadline/head_status/head_short_body；0 parse/strip/variant 拒绝（moov_or_mdat 0）；0 Error decoding video、0 decryption_key/demuxer-lavf-o、0 EGL_BAD/Could not create EGL/Failed initializing any suitable GPU、0 FATAL/SIGABRT/panic/vo=gpu-next；c2.goldfish.hevc.decoder 241 行活跃；BAD_INDEX 118 / discarded 82 为已知 reconfig 良性噪声。
- `Error decoding audio` 2886 条分布在两个切集窗口：04:31:24–28（1,345，ep91 前拖 80% 播完跳过 ep92 连播 ep93 teardown）与 04:32:42–47（1,541，ep93→ep95 跨切集/seek，峰值 ~293/s）；两窗口外（含 ep95 双向受控 seek、ep96–ep100、终幕卡，约 12 分钟）零新增，0 视频错误、截图无花屏——符合 AGENTS.md reconfig 良性噪声判据。
- 像素：ep100 u0–u3 4/4（52.5–87.0，chg 67–87%）；ep91 p0–p4 5/5（75.65/42.06→63.99/45.58，diff 15.8–55.7、chg 27.7–89.9%，thumbX 49→117），前拖 ~80% 战场「重伤的立刻扶上马」（thumbX≈838）出画；ep93 k3/k4 出画（k2 切集过渡纯黑帧，已知良性）；ep95 受控 seek t2（回拖落 ~5%「驿站房间·这边不能久留」37.04/44.00/diff53.92）、s1（前拖 ~80%「靠你一把枪也未必顶得住」）、s3/s4（回拖 ~20%「你放心」「女眷我一个不动」）4/4；ep97 a3/a4（「村中上下待我有活命之恩」/烛桌「从八品巡检」）、ep99 a5（「我们抓到一个活口」）、ep100 a6（茶桌双人）、w1 全出画；终幕卡 w2「第一季完·第二季即将上线·敬请关注」完整（实时弹幕「不换装吗」「[捂脸]看完一季…太棒了还有」）。人眼复核 11 帧人物/字幕/弹幕清晰无花屏、音画同步。用户 seek 多命中整文件解密后的播放器缓冲（Round 8/9/14 同机制），Range 随机访问另由 mid-mdat 212/tail 229 实弹与 Go 单测 parseCENCRange/decryptRange 100% 覆盖担保。ep91 前拖 s1/s2 截图被后续同名采样覆盖，数值与画面已在当轮工具输出留证。
- 文件：无生产代码改动；tasks.md（新增并关闭 Task 28）与本文件。AGENTS.md 无需更新（所有现象均在既有分诊条目覆盖）。
- 结论：HEAD 94ed75c 在全新会话重建包上回归通过，AC-1–AC-8 维持满足；spec 任务 1–28 + Issue 1 全部闭环，无遗留问题。
