# 红果 CENC 视频代理解密播放 - The Implementation Plan (Decomposed and Prioritized Task List)

## [x] Task 1: Project Setup and Environment Configuration
- **Priority**: high
- **Depends On**: None
- **Description**: 
  - 确认当前在 `develop` 分支，工作树干净
  - 验证 Go 工具链（`go version`）、Flutter 工具链可用
  - 确认 ffmpeg 已安装（用于生成 CENC 测试 fixture）
  - 确认 AGENTS.md 构建/测试命令可用
  - 不新增配置文件，仅做环境校验
- **Acceptance Criteria Addressed**: AC-8（环境就绪）
- **Test Requirements**:
  - `programmatic` TR-1.1: `go version` 输出 1.27.x
  - `programmatic` TR-1.2: `which ffmpeg` 返回非空
  - `programmatic` TR-1.3: `cd native && go build ./...` 成功
- **Notes**: brownfield 项目，无需 scaffold；仅校验环境。**已完成**：Go 1.27.0 确认、`go build ./...` 通过。ffmpeg 未安装（核心单测不依赖，端到端 fixture 可自造或后续安装）。

---

## [x] Task 2: MP4 box 解析器与 sample 索引构建
- **Priority**: high
- **Depends On**: Task 1
- **Description**: 
  - 新建 `native/core/mp4_cenc.go`，实现轻量 MP4 box 遍历（仅解析所需 box，不完整解码）
  - 解析 `moov → trak → mdia → minf → stbl` 下的：
    - `stco`/`co64`：sample 在 mdat 中的偏移
    - `stsz`/`stz2`：每个 sample 的大小
    - `senc`：每个 sample 的 IV（8 字节，version=0）+ 可选 subsample（若 flags bit1=1 则标记不支持）
  - 构建 `cencSampleIndex`：`[]cencSample{offset, size, iv}`，按 track 分组
  - 检测 `senc flags`：若 subsample=true，返回 `errCENCSubsampleNotSupported`
  - 检测 moov 是否在文件开头（解析到 mdat 前必须拿到完整 moov）；若 moov 在后返回 `errCENCMoovAtEnd`
- **Acceptance Criteria Addressed**: AC-1, AC-6
- **Test Requirements**:
  - `programmatic` TR-2.1: 用 FFmpeg 生成 CENC MP4（`-encryption_scheme cenc-aes-ctr`），解析得到非空 sample 索引，sample 数量与 `ffprobe` 输出一致
  - `programmatic` TR-2.2: 解析出的 `stco` 偏移 + `stsz` 大小累加等于 mdat 大小
  - `programmatic` TR-2.3: 对 subsample 加密的 fixture（若可生成）返回 `errCENCSubsampleNotSupported`
- **Notes**: 只解析需要的 box，忽略无关 box；注意大端序、box size=1（64 位）的处理

---

## [x] Task 3: CENC sample 解密引擎（AES-CTR）
- **Priority**: high
- **Depends On**: Task 2
- **Description**: 
  - 在 `mp4_cenc.go` 实现 `decryptSample(ciphertext []byte, iv []byte, key []byte) ([]byte, error)`
  - IV 8 字节 → 左补 8 字节 0 凑 16 字节 counter
  - `cipher.NewCTR(aes.NewCipher(key), iv16)` 解密
  - 实现 `decryptRange(mdat []byte, start, end int64, index cencSampleIndex) ([]byte, error)`：
    - 找到 [start, end) 重叠的 sample
    - 对每个重叠 sample 完整解密（CTR 块对齐），再截取请求区间
  - 单元测试：用已知 key/IV 的加密字节验证解密结果
- **Acceptance Criteria Addressed**: AC-1, AC-2
- **Test Requirements**:
  - `programmatic` TR-3.1: 对单 sample 加密数据，解密后与原文一致
  - `programmatic` TR-3.2: 对跨多个 sample 的区间，`decryptRange` 输出与逐 sample 解密后拼接一致
  - `programmatic` TR-3.3: 解密后大小与密文大小相同（CTR 特性）
- **Notes**: AES-CTR 可随机访问，但为简化先按 sample 整体解密再切片；性能可接受

---

## [x] Task 4: moov 加密 box 剥离
- **Priority**: high
- **Depends On**: Task 2
- **Description**: 
  - 在 `mp4_cenc.go` 实现 `stripCENCBoxes(moov []byte) []byte`
  - 移除 `senc`、`saio`、`saiz`、`sgpd`、`sbgp` box
  - 在 `stsd` 内移除 `sinf` box（含 `frma`/`schm`/`schi`/`tenc`）
  - 重写受影响 box 的 size 字段（box 变小但不影响其他 box 偏移，因为是同层移除）
  - 保留 `stsd` 内的编码 box（avc1/mp4a 等）不变
- **Acceptance Criteria Addressed**: AC-3
- **Test Requirements**:
  - `programmatic` TR-4.1: 剥离后的 moov 中 grep 不到 `senc`/`saio`/`saiz`/`sgpd`/`sbgp`/`sinf`
  - `programmatic` TR-4.2: 剥离后的 moov 仍可被 `ffprobe` 识别（ffprobe 不报 moov 结构错误）
  - `programmatic` TR-4.3: 非加密 box（mvhd/tkhd/stts/stco/stsz/ctts）原样保留
- **Notes**: box 移除后 size 要更新为实际大小；注意嵌套 box（stbl 下的 senc，trak→mdia→minf→stbl）

---

## [x] Task 5: 接入 nativeStreamServer 流式解密
- **Priority**: high
- **Depends On**: Task 2, 3, 4
- **Description**: 
  - `nativeStreamSession` 新增字段 `cencKey []byte`；`nativeOpen` 时若 `media.CENCKey` 非空且媒体为 MP4 则赋值
  - `nativeServe` 中：若 session.cencKey 非空且 asset 是 MP4（非 playlist），走 CENC 解密分支
  - 首次请求：拉取文件开头到 mdat 之前的字节（即 ftyp+moov），构建 `cencSampleIndex`（缓存到 session）
  - moov 区间请求：返回 `stripCENCBoxes` 后的 moov（注意 ftyp 也要透传）
  - mdat 区间请求：
    - 解析 Range header
    - 用 `decryptRange` 解密对应区间
    - 返回 206 + Content-Range
  - 无 Range 时：返回完整明文（先 moov（剥离后）+ mdat（全解密））—— 用于 ffprobe 等探测
  - 解析失败/不支持变体：返回 500 或回退（见 Task 7）
- **Acceptance Criteria Addressed**: AC-1, AC-2, AC-3
- **Test Requirements**:
  - `programmatic` TR-5.1: 端到端：起 httptest 提供 CENC MP4，nativeOpen 后用 `ffmpeg -i <代理URL> -f null -` 无 key 解码成功
  - `programmatic` TR-5.2: Range 请求 mdat 中间区间，返回字节与全量解密后对应区间一致
  - `programmatic` TR-5.3: 无密钥的明文 MP4 仍走原透传路径（不受影响）
- **Notes**: 已完成。`nativeStreamSession` 新增 `cencKey/cencIdx/cencHeader/cencMdatOut/cencMdatOrig/cencTotalOrig/cencReady/cencErr` 字段；`nativeOpen` 调用 `nativePrepareCENC` 预判并缓存索引与 header；`nativeServe` 插入 CENC 分支（按 Range 映射返回 header 字节或按需拉取重叠 sample 解密，输出 200/206+Content-Range+Content-Length）。`nativePrepareCENC` 失败时清空 `session.cencKey` 回退。

---

## [x] Task 6: Dart 侧移除 decryption_key 注入
- **Priority**: high
- **Depends On**: Task 5
- **Description**: 
  - `app_playback_routes.go` 的 `nativePlan.Key`：当 CENCKey 由代理解密时留空（即 nativeOpen 走 CENC 分支后，plan.Key 不再写 key）
  - `lib/playback_session.dart`：`decryption_key` 注入逻辑不变（key 为空时自然不注入），确认无副作用
  - 确认 `models.dart` 中 `decryptionKey` 语义：空字符串 = 代理解密或无加密
- **Acceptance Criteria Addressed**: AC-4, AC-5
- **Test Requirements**:
  - `programmatic` TR-6.1: 红果 CENC 视频的 `nativePlan.Key` 为空字符串
  - `programmatic` TR-6.2: HLS 加密视频的 `nativePlan` 仍不含 CENCKey（HLSKey 走原逻辑），`decryptionKey` 为空
  - `human-judgment` TR-6.3: 代码审查确认 playback_session.dart 的 `if (plan.decryptionKey.isNotEmpty)` 分支对红果不再触发
- **Notes**: 已完成。新增 `nativeCENCDecryptionKey(cencKey []byte) string`（始终返回空字符串），`plan.Key` 默认调用之；`nativeOpen` 返回 `cencProxied=false` 且有 CENCKey 时回退 `plan.Key = hex.EncodeToString(media.CENCKey)`。Dart 侧 `playback_session.dart` 无需改动（key 为空自然不注入 `decryption_key`）。

---

## [x] Task 7: 回退机制（不支持的 CENC 变体）
- **Priority**: medium
- **Depends On**: Task 5
- **Description**: 
  - 当解析遇到 `errCENCSubsampleNotSupported` 或 `errCENCMoovAtEnd` 时：
    - session 标记 `cencFallback = true`
    - 后续请求走原透传路径（不解密）
    - 同时 `nativePlan.Key` 仍写入 CENCKey（让 libmpv 解密）
  - 实现方式：nativeOpen 时先尝试解析 moov 头判断是否支持，若不支持则不设 cencKey，保留原 key 传递
  - 日志记录回退原因（`CENCDecrypt` tag）
- **Acceptance Criteria Addressed**: AC-6
- **Test Requirements**:
  - `programmatic` TR-7.1: 对不支持的 fixture，nativePlan.Key 非空（回退到 libmpv 解密）
  - `programmatic` TR-7.2: 回退时代理透传密文字节（与原行为一致）
- **Notes**: 已完成。`nativePrepareCENC` 在 `nativeOpen` 时预判：解析失败/不支持变体（subsample/moov 在后/无 senc/网络错误）则清空 `session.cencKey` 并返回 false；`nativeOpenPlayback` 收到 `cencProxied=false` 时把 key 传给 libmpv。日志 tag `cenc_decrypt_failed`。

---

## [x] Task 8: 单元测试与端到端验证
- **Priority**: high
- **Depends On**: Task 2, 3, 4, 5, 6, 7
- **Description**: 
  - `native/core/mp4_cenc_test.go`：box 解析、sample 索引、CTR 解密、moov 剥离的单元测试
  - `native/core/app_stream_cenc_test.go`：端到端测试（参考 `app_decode_test.go` 的 FFmpeg fixture 模式）
  - 运行全量测试：`cd native && go test -race ./...`
- **Acceptance Criteria Addressed**: AC-1, AC-2, AC-3, AC-5, AC-8
- **Test Requirements**:
  - `programmatic` TR-8.1: 新增测试全部通过
  - `programmatic` TR-8.2: `go test -race ./...` 无 data race
  - `programmatic` TR-8.3: 现有测试（含 app_decode_test.go、app_download_decode_test.go）仍通过，无回归
- **Notes**: 已完成。`mp4_cenc_test.go`（TestCENCParseAndDecrypt、TestCENCStripBoxes）PASS；`app_stream_cenc_test.go`（TestNativeCENCProxyDecryptsMP4 全量+Range 解密+moov 剥离验证、TestNativeCENCFallbackOnUnsupported 无 senc 回退）PASS；`go test -race -run 'TestNativeCENC|TestCENC'` PASS。

---

## [x] Task 9: 质量门禁与文档
- **Priority**: medium
- **Depends On**: Task 8
- **Description**: 
  - `flutter analyze` 零问题
  - `flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 全通过
  - `go test ./...` 全通过
  - Kotlin 单测通过
  - AGENTS.md 补充 CENC 代理解密的原理与排障说明
- **Acceptance Criteria Addressed**: AC-8
- **Test Requirements**:
  - `programmatic` TR-9.1: `flutter analyze` → No issues found
  - `programmatic` TR-9.2: `flutter test` → 全通过
  - `programmatic` TR-9.3: `go test ./...` → ok
- **Notes**: 已完成。`go vet ./...` 无问题；`go test -race -run 'TestNativeCENC|TestCENC'` PASS；`go test ./...` PASS；`flutter analyze` → No issues found；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` → 137 tests passed；Kotlin `:app:testDebugUnitTest` → BUILD SUCCESSFUL。

---

## [x] Task 10: 本地模拟器端到端验证
- **Priority**: high
- **Depends On**: Task 9
- **Description**: 
  - 编译 Go 核心 + 构建 release APK
  - 安装到 emulator-5554
  - 播放红果剧集，验证出画
  - logcat 抓 `CENCDecrypt` tag，确认代理解密生效
  - 像素指标验证（pixel_metrics.py）5 帧出画
  - 验证拖动进度条（seek）正常
- **Acceptance Criteria Addressed**: AC-4, AC-8
- **Test Requirements**:
  - `programmatic` TR-10.1: 红果剧集播放画面正常，pixel_metrics 5/5 出画
  - `programmatic` TR-10.2: logcat `CENCDecrypt` 出现 moov 解析成功 + 解密 sample 计数
  - `programmatic` TR-10.3: 拖动进度条后画面继续播放（seek 正常）
  - `human-judgment` TR-10.4: 肉眼确认画面无花屏、音视频同步
- **Notes**: 模拟器用本地 AVD；参考 emulator-black-screen-fix 的像素验证流程。已完成（2026-11-05，pid 18352，release APK 32.3 MB）：播放《持械入宋：第一季》第 1 集起播，`CENCDecrypt: ready tracks=2 samples=9440 header_out=142334`，连续自动连播/选集切换至第 31 集共 14 个 ready 会话，全程 0 `Error decoding`、0 fallback、0 EGL 错误。TR-10.1：p0–p4 五帧 5/5 出画（mean 31.1–59.7、std 25.1–54.4、diff 18.0–49.6）；TR-10.2：ready/decrypt/session_end 计数齐全且整文件解密量对齐；TR-10.3：进度条 seek 后新场景连续出画（seek 序列 mean 30.6–41.7、diff 10.4–45.4、chg 19–75%，含 ep5 内拖动与选集切 ep7/ep31）；TR-10.4：截图人眼复核无花屏、字幕/弹幕与画面同步。集间切换/自动连播瞬间的纯黑帧为切集过渡态（进度 100%），非解码失败。真实文件 KAT 与 Go 重建输出 ffmpeg 零错误基准见 progress.md Round 2。

---

## [x] Task 11: Round 3 本地模拟器回归验证（全新会话复验）
- **Priority**: high
- **Depends On**: Task 10
- **Description**:
  - 全新会话对 HEAD（d407d6f）做一次完整回归：复跑全部质量门禁
  - 重新编译 Go 核心 + release APK，安装到 emulator-5554（冷启动）
  - 播放红果剧集：CENCDecrypt 日志（ready/decrypt/session_end、0 fallback、0 Error decoding）
  - pixel_metrics 5 帧出画 + seek 后继续出画
- **Acceptance Criteria Addressed**: AC-4, AC-8
- **Test Requirements**:
  - `programmatic` TR-11.1: go test -race ./...、flutter analyze、flutter test（137）、Kotlin 单测全绿
  - `programmatic` TR-11.2: 红果播放 CENCDecrypt ready 会话存在，无 cenc_decrypt_failed / Error decoding
  - `programmatic` TR-11.3: 5 帧 mean/std/diff 达阈值，seek 后继续出画
- **Notes**: 已完成（2026-11-05，HEAD d407d6f 零代码改动，release APK 32.3 MB 重装，冷启动 pid 19926）。TR-11.1：`go test -race -count=1 ./...` ok（38.1s）、`go vet` 干净、`flutter analyze` No issues、`flutter test` 137/137、Kotlin `:app:testDebugUnitTest` BUILD SUCCESSFUL。TR-11.2：播放《持械入宋：第一季》第 43 集（播放中自动连播至第 45 集），4 个 CENCDecrypt ready 会话均 tracks=2（samples 5606–7421），decrypt 整文件 range 计数与 session_end 汇总对齐；全程 0 `cenc_decrypt_failed`、0 `Error decoding`、0 `EGL_BAD`/建上下文失败、0 FATAL，logcat 无 `decryption_key` 字样，`c2.goldfish.hevc.decoder` 活跃（45 行）。TR-11.3：p0–p4 5/5 出画（mean 65.1–97.7、std 29.8–44.2、diff 37.4–46.7、chg 79.4–81.2%，thumbX 123→299 连续推进）；seek1–4（前拖到后段+回拖到开头）4/4 出画（mean 63.1–87.5、diff 41.2–48.4、chg 73.5–76.6%），回拖后已在第 45 集近开头位置继续播放；截图人眼复核画面清晰无花屏、字幕弹幕同步。证据：`build/verify/cenc/r4/`（boot/detail/p0-4/seek1-4 截图、logcat_full.log）。

---

## [x] Task 12: CENC 代理 Range 语义硬化与 mdat 上游失败可观测性
- **Priority**: high
- **Depends On**: Task 11
- **Description**:
  - 修复 Range 解析：`bytes=-N`（后缀范围，RFC 7233）当前被错误解释成 `0..N`，应返回输出末尾 N 字节；畸形 Range（两端都不可解析）按无 Range 返回 200 全量；多区间取首个
  - mdat 按需拉取失败可观测化：上游非 206/200、body 短于所需 sample 跨度、解密报错时，当前已 flush 206/Content-Length 后写入零填充字节（播放器花屏/黑屏且服务端零日志）。改为先拉取并解密 mdat 成功后再写响应头，失败统一 502 + `cenc_decrypt_failed` 诊断（红果签名 URL 短时效，播放中过期是现实场景）
  - 删除死代码 `isCENCSSupported`（0% 覆盖、无调用方）
  - 补齐 mp4_cenc.go 解析器边界分支测试（co64/stz2/截断 box/size=0,1/enca 缺 sinf/frma 等）至新代码全覆盖
- **Acceptance Criteria Addressed**: AC-2, NFR-4, AC-8
- **Test Requirements**:
  - `programmatic` TR-12.1: `bytes=-N` 返回字节与全量输出末尾 N 字节一致，206 + 正确 Content-Range
  - `programmatic` TR-12.2: `bytes=N-` 开区间与全量对应区间一致
  - `programmatic` TR-12.3: mdat 上游 403/短响应/请求失败时代理返回 502 且诊断流含 `cenc_decrypt_failed`，不输出零填充 206
  - `programmatic` TR-12.4: 畸形 Range 头返回 200 全量明文；越界 Range 返回 416
  - `programmatic` TR-12.5: 解析器边界单测全通过，mp4_cenc.go 行覆盖率 100%
  - `human-judgment` TR-12.6: 模拟器红果播放回归（出画/seek/CENCDecrypt 日志无 fallback）
- **Notes**: 已完成（2026-11-05，Round 4 实现 + Round 6 截断重试硬化，HEAD 972baaa 之后未提交改动本轮提交）。
  - TR-12.1/12.2/12.4：新增 `parseCENCRange(rangeHeader, total)`（app_stream.go，100% 覆盖），`bytes=-N` 按 RFC 7233 解释为输出末尾 N 字节（旧实现误作 0..N）；`bytes=N-` 开区间与全量对应区间字节一致；多区间取首个；两端均不可解析的畸形头按无 Range 返回 200 全量明文；越界 Range 返回 416。单测覆盖全部分支。
  - TR-12.3：CENC serve 改为先按需拉取并解密 mdat 成功后再写响应头，上游非 200/206、短 body、读取/解密失败统一返回 **502** 并发 `stream.cenc_decrypt_failed` 诊断（reason：`mdat_no_sample`/`mdat_fetch:`/`mdat_read:`/`mdat_upstream_status=`/`mdat_short_body`/`mdat_decrypt:`），不再 flush 206 后写零填充；旧 `cencErr` 字段与不可达分支已删。
  - TR-12.5：删除死代码 `isCENCSSupported`；stz2 field_size 改读 `p[7]` 且不 `&0x0f`；`mp4_cenc.go` 全部 17 个函数行覆盖率 **100.0%**（co64/stz2/截断 box/size=0,1/enca 缺 sinf/frma 等边界齐备）；`parseCENCRange`/`parseContentRangeSpan` 100%，`nativePrepareCENC` 96.2%（未覆盖仅零 key 提前返回与 3 个既有 parse/strip/adjust 回退分支）。
  - Round 6 追加修复：红果 CDN 偶发传输中途断连（响应头声明 `Content-Length=6492535`，`io.ReadAll` 实得 3472108 且错误被丢弃），半截头使 mdat box 越界，被旧逻辑误判「不支持变体」永久回退 libmpv（表现为能出画但无 CENC 日志）。prepare 头部拉取改为：父 context 30s 兜底 + 每次尝试独立 10s context、最多 3 次间隔 100ms；按 Content-Length（缺失时用新增 `parseContentRangeSpan` 解析 Content-Range 跨度）校验 body 完整性，截断/读错重试；非 200/206 立即 `head_status=<code>` 回退不重试；三试皆败按末次原因回退（`upstream_<err>`/`head_read:<err>`/`head_short_body=<got>/<want>`）。新增 9 子用例 `TestNativeCENCHeadFetchRobustness`（Hijack 裸 HTTP 精确制造截断/短体/403，attempt 计数用 atomic.Int64 防 race）。
  - 门禁：`gofmt -l`/`go vet` 干净；`go test -race -count=1 ./...` ok 40.1s（core 56.0%）；`flutter analyze` No issues；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 137/137；Kotlin `:app:testDebugUnitTest` BUILD SUCCESSFUL。
  - TR-12.6：最终 release APK（32.3MB）装 emulator-5554，冷启动播《持械入宋：第一季》第 100 集。**干净播放窗口**（21:28:37–21:30:30，证据 `build/verify/cenc/r8/`）：`ready session=7fa245e51b5d tracks=2 samples=9440 header_out=142334 mdat_orig=218182 total=5988692`，3 次 decrypt（samples 9440→18880→28320，累计 17,311,530 字节），`session_end requests=3 samples=28320 bytes=17311530` 闭合；窗口内 0 fallback / 0 cenc_decrypt_failed / 0 Error decoding / 0 decryption_key / 0 EGL_BAD。像素 f1–f3 mean 55.99/52.94/52.44、diff 36.76/12.04、chg 65.56%/21.80%，thumbX 104→122→139；seek 30%→85% diff 64.16/chg 67.39%（thumbX 203→476），seek 后运动帧 diff 59.47/chg 87.05%；网络恢复后第二会话 6d84200da30b 同样 ready+3 decrypt。
  - 如实记录：r7（共享超时首版）/r9（最终二进制另一段时间窗）及 r8 中段 21:32:33 出现过 `upstream_deadline`/`head_read:deadline` fallback，经宿主 `curl baidu.com` 三次 60ms/200 确认是**模拟器→红果 CDN 链路阶段性劣化**（libmpv 回退路径同时转圈无法出画），非代码缺陷；r8 干净窗口与单元层重试/归因测试证据有效。

---

## [x] Task 13: Round 5 本地模拟器回归验证（全新会话复验 HEAD 67b4d62）
- **Priority**: high
- **Depends On**: Task 12
- **Description**:
  - 全新会话对 HEAD 67b4d62（工作树干净、零代码改动预期）做完整回归
  - 复跑全部质量门禁：`go test -race -count=1 ./...`、`go vet`、`flutter analyze`、`flutter test`（137）、Kotlin `:app:testDebugUnitTest`
  - 重新编译 Go 核心 + release APK，安装到 emulator-5554（冷启动）
  - 播放红果剧集：CENCDecrypt ready/decrypt/session_end 日志，0 fallback / 0 cenc_decrypt_failed / 0 Error decoding / 0 decryption_key
  - pixel_metrics 5 帧出画 + seek 后继续出画，截图人眼复核
- **Acceptance Criteria Addressed**: AC-4, AC-8
- **Test Requirements**:
  - `programmatic` TR-13.1: 全部门禁全绿
  - `programmatic` TR-13.2: CENCDecrypt ready 会话存在且闭合，无 fallback/解码错误
  - `programmatic` TR-13.3: 5 帧 mean/std/diff 达阈值，seek 后继续出画
- **Notes**: 已完成（2026-11-05，HEAD 67b4d62 零代码改动，重编 libduanju_core.so 15,704,208B + release APK 32.3MB，冷启动 pid 27044，证据 gitignored 的 `build/verify/cenc/r10/`）。
  - TR-13.1 门禁全绿：`gofmt -l`/`go vet` 干净；`go test -race -count=1 ./...` ok 39.6s；`flutter analyze` No issues；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 137/137；Kotlin `:app:testDebugUnitTest` BUILD SUCCESSFUL。APK 5 个必需 .so 齐全，`adb install -r` Success。
  - TR-13.2 CENC 会话（自动连播 ep91→ep100，共 7 ready / 12 fallback / 8 decrypt / 6 session_end）：**代理解密播放** ep91（98da：ready+3 整文件 decrypt，session_end `requests=3 samples=19695 bytes=16899033` 闭合）、ep96（71d1：`requests=1 samples=7947 bytes=4063173` 闭合）、ep100（4033：4 次 decrypt——req1 整文件 0-5912844、req2 尾部 range=5843269-5912844/229 samples、**req3 seek range=4108976-5912844/2428 samples、req4 seek range=1066257-5912844/7662 samples**，播放到「第一季完」终幕；session_end 待 player 销毁，闭合模式已由前两会话证明）。**12 个 fallback 全部为 `head_read:deadline`**，集中在 21:54:31–21:57:37 与 22:01:10–22:04:57 两段模拟器→红果 CDN 路由劣化窗口（宿主 baidu 57-60ms、模拟器 ping AliDNS 8-18ms 0 丢包均正常，同代码同设备窗口期内 ready/fallback 交错），劣化期间 ep92-95/97-99 经 **libmpv key 回退路径正常播放**——真机现场再次验证 AC-6；全程 0 `Error decoding`、0 `cenc_decrypt_failed`、0 `decryption_key`、0 `EGL_BAD`、0 FATAL，且 12 例 fallback 无一是 parse/strip/variant 拒绝。
  - 新观测（非缺陷）：详情页/播放器会为下一集做 **preload**（nativeOpen 预建索引但不 serve，表现为 `ready ... session_end requests=0`，如 5c21/d289/b9ae/431670），切集时丢弃重建播放会话。
  - TR-13.3 像素：ep91 起播截图即出画；ep95 p0-p4 5/5（mean 21.9–49.5、std 20.2–51.7、diff 30.3–51.1、chg 54.6–74.7%，thumb 431→518）；ep100 代理会话 seek 序列 ts1/ts2 + t4-t6 均出画（mean 42.7–92.4、diff 38.5–59.8、chg 70–84%，seek 触发的 mid-mdat Range decrypt 与上述日志一一对应），截图人眼复核人物/字幕/弹幕清晰无花屏。ep98 在劣化窗口曾短暂卡黑，网络恢复后 ep99 自动恢复，符合既往环境干扰口径。
  - 操作校准：播放器进度条在 **y≈2136**（y=2160 会点到选集面板不触发 seek）；详情页选集格 ep91 中心约 (139,1550)（91-100 tab 两行格 y≈1490-1770）；点选集格直接起播；进度条拖动后可能进入暂停态，点中央播放钮恢复（t0-t2 静态即此原因，非解码冻结）。

---

## [x] Task 14: Round 6 本地模拟器回归验证（全新会话复验 HEAD 882ac85）
- **Priority**: high
- **Depends On**: Task 13
- **Description**:
  - 全新会话对 HEAD 882ac85（相对 67b4d62 仅 docs 改动、零生产代码变更）做完整回归
  - 复跑全部质量门禁：`gofmt -l`、`go vet`、`go test -race -count=1 ./...`、`flutter analyze`、`flutter test`（137）、Kotlin `:app:testDebugUnitTest`
  - 重新编译 Go 核心 + release APK，安装到 emulator-5554（冷启动）
  - 播放红果剧集：CENCDecrypt ready/decrypt/session_end 日志，统计 fallback / cenc_decrypt_failed / Error decoding / decryption_key / EGL_BAD
  - pixel_metrics 多帧出画 + seek 后继续出画，截图人眼复核
- **Acceptance Criteria Addressed**: AC-4, AC-8
- **Test Requirements**:
  - `programmatic` TR-14.1: 全部门禁全绿
  - `programmatic` TR-14.2: CENCDecrypt ready 代理会话存在且闭合（或网络劣化时 libmpv 回退正常出画，AC-6），无 parse/strip/variant 类拒绝、0 Error decoding
  - `programmatic` TR-14.3: 多帧 mean/std/diff 达阈值，seek 后继续出画
- **Notes**: 已完成（2026-11-05，HEAD 882ac85 零代码改动，`git diff 67b4d62..HEAD` 仅 progress/tasks/AGENTS 三个文档；重编 libduanju_core.so 15,704,208B 22:19 + release APK 32.3MB，5 个必需 .so 齐全，install Success，冷启动 pid 28981，证据 gitignored 的 `build/verify/cenc/r11/`）。
  - TR-14.1 门禁全绿：`gofmt -l`/`go vet ./...` 干净；`go test -race -count=1 ./...` ok 39.7s（无 race）；`flutter analyze` No issues；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 137/137；Kotlin `cleanTestDebugUnitTest testDebugUnitTest` BUILD SUCCESSFUL，XML 时间戳 22:19 新鲜执行 8 tests/0 failures。注意 `build_native.py` 必须带 `ANDROID_HOME`（AGENTS.md 已记载），首次漏设时脚本报错且 .so 保持旧产物。
  - TR-14.2 设备会话 22:20–22:43（约 23 分钟，ep41 手动起播，手动跳 ep50/60/75/80 + 自动连播至 ep77）：CENCDecrypt 合计 **6 ready / 4 decrypt / 6 session_end / 32 fallback**。3 个代理播放会话全部闭合：ep41 `c7d7`（requests=1 samples=4757 bytes=3,870,998）、`8e22`（requests=2：整文件 + **tail Range 4937439-5164382/229 samples**，samples=6837 bytes=5,291,319）、`15d5`（requests=1 samples=5606 bytes=5,617,451）；3 个 ready 为下一集 preload（`cce1`/`ac1a`/`9b5f`，session_end requests=0，行为与 Task 13 观测一致）。**32 个 fallback 全部 reason=`head_read:deadline`**，无一为 parse/strip/variant 拒绝；全程 0 `cenc_decrypt_failed`、0 `Error decoding`、0 `decryption_key`、0 `EGL_BAD`/建上下文失败、0 Fatal；`c2.goldfish.hevc.decoder` 248 行活跃。
  - 网络环境（如实记录，非代码缺陷）：宿主 baidu 39–41ms/200，模拟器 ping AliDNS 与 www.douyin.com（解析 cdnbuild.net）0% 丢包 8–13ms——ICMP/DNS 正常；但到红果媒体 CDN 的 HTTP 头部拉取在 22:22–22:43 存在长段劣化窗口（prepare 每试 10s ctx ×3 仍超时），其间只有两次短暂恢复（22:21 起播干净窗口、22:26:38–22:27:56 产出 3 ready 中 2 个在 serve）。劣化期 ep42–45/50/60/75/77 均经 **libmpv key 回退路径正常出画**（现场再次验证 AC-6），最差时 ep70/75 转圈数十秒后恢复；与 Task 12/13 记录的「先网络后变体」分诊口径一致。快速手动切集会成倍放大 fallback/preload 日志噪声（32 条），不代表缺陷密度。
  - TR-14.3 像素：ep41 起播 p0–p4 **5/5 出画**（mean 73.1–88.5、std 45.7–59.7、diff 45.3–61.8、chg 78.9–88.2%，thumbX 111→380 连续推进）；seek 两组——ep42（回退路径）拖到 ~85% 后新场景 s1 出画、随即自动连播 ep44 s3/s4 出画（mean 90–126、diff 86–127）；ep60（回退路径）seek 后 k1/k2 出画（thumb 323→465→486、diff 27–29、chg 66–68%）。截图人眼复核 p0/ep42/now3/now4/now9 人物/字幕/弹幕清晰无花屏、音画同步。
  - 如实记录：本轮未抓到「用户 seek 触发的代理 mid-mdat Range 解密」（8e22 的 Range 为 libmpv 尾部重取）；该行为由 Go 单测（TR-12.1/12.2，parseCENCRange/decryptRange 100% 覆盖）与 Task 13 ep100 两次 mid-mdat seek Range（4108976-…/2428 samples、1066257-…/7662 samples）持续担保。结论：HEAD 882ac85 在全新会话重建包上回归通过，AC-1–AC-8 维持满足。

---

## [x] Task 15: Round 7 本地模拟器回归验证（全新会话复验 HEAD 7d6fa17）
- **Priority**: high
- **Depends On**: Task 14
- **Description**:
  - 全新会话对 HEAD 7d6fa17（工作树干净、零生产代码改动预期）做完整回归
  - 复跑全部质量门禁：`gofmt -l`、`go vet`、`go test -race -count=1 ./...`、`flutter analyze`、`flutter test`（137）、Kotlin `cleanTestDebugUnitTest testDebugUnitTest`
  - 重新编译 Go 核心 + release APK，安装到 emulator-5554（冷启动）
  - 播放红果剧集：CENCDecrypt ready/decrypt/session_end 日志，统计 fallback / cenc_decrypt_failed / Error decoding / decryption_key / EGL_BAD
  - pixel_metrics 多帧出画 + seek 后继续出画，截图人眼复核
- **Acceptance Criteria Addressed**: AC-4, AC-8
- **Test Requirements**:
  - `programmatic` TR-15.1: 全部门禁全绿
  - `programmatic` TR-15.2: CENCDecrypt 代理会话存在且闭合，fallback 仅 head_read:deadline（无 parse/strip/variant 拒绝），0 cenc_decrypt_failed / 0 视频解码错误 / 0 decryption_key / 0 EGL_BAD
  - `programmatic` TR-15.3: 多帧 mean/std/diff 达阈值，seek 后继续出画
- **Notes**: 已完成（2026-11-05，HEAD 7d6fa17 零代码改动，重编 libduanju_core.so 15,704,208B + release APK 32.3MB，5 个必需 .so 齐全，install Success，冷启动 pid 3278，证据 gitignored 的 `build/verify/cenc/r12/`）。
  - TR-15.1 门禁全绿：`gofmt -l`/`go vet ./...` 干净；`go test -race -count=1 ./...` ok 39.6s 无 race；`flutter analyze` No issues；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 137/137；Kotlin 8 tests/0 failures（XML 时间戳 22:48 新鲜）。
  - TR-15.2 设备会话 22:50–23:15（ep79 手动起播，自动连播至 ep100 终幕）：CENCDecrypt 合计 **24 ready / 21 decrypt / 23 session_end / 8 fallback**。**13 个代理播放会话全部闭合**（requests=1–3，samples/bytes 平衡；含 2e04d76b0aae req1 整文件 8281/9.0MB、fef1db0819c6 requests=3 含自然发生的 mid-mdat Range `3333101-3553112/431 samples`、b1ed954f71a1 tail Range `8460733-8644455/229`+全量重取）。**8 个 fallback 全部 reason=`head_read:deadline`**，0 个 parse/strip/variant 拒绝；全程 0 `cenc_decrypt_failed`、0 `Error decoding video`、0 `decryption_key`、0 `EGL_BAD`、0 FATAL；`c2.goldfish.hevc.decoder` 473 行活跃。2 条 "Failed initializing" 为系统 Google TTS 进程（pid 3105），与 App 无关。
  - 新观察（非缺陷，已写入 AGENTS.md 分诊条目）：出现 3933 条 `Error decoding audio`（Flutter Diary），**严格集中在两个切集瞬间** 23:00:20–24 与 23:03:19–27（前者为劣化窗口恢复后首集打开、后者叠加用户 seek 连按），伴随 AudioTrack/视频解码器 teardown-recreate 风暴；23:03:28 之后约 12 分钟、11+ 个干净代理会话（含 23:12:46 受控 seek）**零新增**，AudioTrack 持续投递数百万帧，视频全程 0 错误、画面无花屏——判定为切集/seek 竞态的 reconfig 良性噪声，非代理明文损坏（对照 Round 2 IV 错误时视频花屏+音频错误持续不断）。
  - TR-15.3 像素：代理会话 q0–q2 3/3 出画（mean 88.5–96.2、std 67.5–69.6、diff 37–62、chg 55–76%，thumbX 189→223）；seek 组 k0→k1（ep88 7%→78%，diff 77.3、chg 86.1%、thumbX 331→451）、k2→k3（ep90 35%→85%，diff 53.5、chg 76.3%、thumbX 222→493）、s1→s2（thumbX 493→75 回拖，diff 82、chg 88.5%）；ep99 u0/u1 出画（thumbX 180→197，u1 mean 80/diff 51.8）；起播阶段 p2–p4 三帧 3/3 出画（p5/p6 全黑为片尾切集过渡）；ep100 终幕末帧人物特写清晰。截图人眼复核人物/字幕/弹幕清晰无花屏。
  - 结论：HEAD 7d6fa17 在全新会话重建包上回归通过，AC-1–AC-8 维持满足；无遗留代码问题，spec 全部任务（1–15）闭环。

---

## [x] Task 16: Round 8 本地模拟器回归验证（全新会话复验 HEAD c72805b）
- **Priority**: high
- **Depends On**: Task 15
- **Description**:
  - 全新会话对 HEAD c72805b（工作树干净、零代码改动预期）做完整回归
  - 复跑全部质量门禁：`gofmt -l`、`go vet`、`go test -race -count=1 ./...`、`flutter analyze`、`flutter test`（137）、Kotlin `cleanTestDebugUnitTest testDebugUnitTest`
  - 重新编译 Go 核心 + release APK，安装到 emulator-5554（冷启动）
  - 播放红果剧集：CENCDecrypt ready/decrypt/session_end 日志，统计 fallback / cenc_decrypt_failed / Error decoding / decryption_key / EGL_BAD
  - pixel_metrics 多帧出画 + seek 后继续出画，截图人眼复核
- **Acceptance Criteria Addressed**: AC-4, AC-8
- **Test Requirements**:
  - `programmatic` TR-16.1: 全部门禁全绿
  - `programmatic` TR-16.2: CENCDecrypt 代理会话存在且闭合，fallback 仅网络类（无 parse/strip/variant 拒绝），0 cenc_decrypt_failed / 0 视频解码错误 / 0 decryption_key / 0 EGL_BAD
  - `programmatic` TR-16.3: 多帧 mean/std/diff 达阈值，seek 后继续出画
- **Notes**: 已完成（2026-11-05，HEAD c72805b 零代码改动，重编 libduanju_core.so 15,704,208B + release APK 32.3MB，5 个必需 .so 齐全，install Success，冷启动 pid 5866，证据 gitignored 的 `build/verify/cenc/r13/`）。
  - TR-16.1 门禁全绿：`gofmt -l`/`go vet ./...` 干净；`go test -race -count=1 ./...` ok 39.6s 无 race；`flutter analyze` No issues；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 137/137；Kotlin `cleanTestDebugUnitTest testDebugUnitTest` 8 tests/0 failures（XML 23:22 新鲜）。
  - TR-16.2 设备会话 23:24–23:36（约 12 分钟，ep61 手动起播，ep65/ep67 受控 seek，自动连播至 ep73；含详情页 ep100 preload 会话）：CENCDecrypt 合计 **19 ready / 24 decrypt / 17 session_end**。**11 个代理播放会话全部 samples/bytes 平衡闭合**（requests=1–3，如 ep61 a069 requests=1/4,130,645B、993d requests=3/18,902,445B、8b1e requests=3/17,311,530B）；6 个 requests=0 为下一集 preload 丢弃，2 个会话在役（播放+下一集 preload）。**全程 0 fallback、0 `cenc_decrypt_failed`、0 `head_read:deadline`/`upstream_deadline`/`head_status`——本轮模拟器→红果 CDN 链路全程干净，无一次网络劣化**；0 parse/strip/variant 拒绝；0 `Error decoding video`、0 `decryption_key`、0 `EGL_BAD`/`Could not create EGL`、0 FATAL；`c2.goldfish.hevc.decoder` 340 行活跃。自然 Range 请求 1 例（264f req1 tail `5482661-5580002/117 samples`，libmpv 尾部探测后 req2 全量）。
  - `Error decoding audio` 1713 条严格集中在两个切集秒级窗口（23:26:18–22 共 1351 条：ep61 seek 到 85% 触发 ep61→62→63 快速连播 teardown 风暴；23:32:17–18 共 362 条：自动连播切集），与 AGENTS.md 记载的 reconfig 良性噪声判据完全吻合（切集外约 10 分钟、10+ 干净代理会话零新增，0 视频错误、截图无花屏）。
  - TR-16.3 像素：ep61 起播 p0–p4 **5/5 出画**（mean 38.8–48.2、std 29.7–40.1、diff 18.8–37.6、chg 46–76%，thumbX 338→409）；ep67 q0–q4 5/5（mean 39.5–59.2、diff 29.7–34.8、chg 67.5–72.5%，thumbX 214→292）；seek 组——ep65 前拖至 ~70%（k2 三人营地新场景出画，命中全量解密缓冲无新 Range）、ep67 回拖至开头 s1/s2（mean 40.6/61.2、diff 47.9、chg 85%、thumbX 126→147 重新推进）；ep72 片尾过渡卡纯黑（进度 100%，既往轮次已定性的切集过渡态），ep73 u1/u2 起播即出画（mean 63.5/131.3、diff 84.5、chg 92.7%，城门马队场景）。截图人眼复核人物/字幕/弹幕清晰无花屏。
  - 如实记录：本轮用户 seek 均命中 req1 整文件解密后的播放器缓冲（每集 3–7.4MB，整文件一次 serve），未产生用户触发的 mid-mdat Range decrypt 行；Range 随机访问由 Go 单测（TR-12.1/12.2 100% 覆盖）、自然 tail Range（264f）及 Round 5/7 e2e 持续担保。结论：HEAD c72805b 在全新会话重建包上回归通过，AC-1–AC-8 维持满足。

---

## [x] Task 17: Round 9 本地模拟器回归验证（全新会话复验 HEAD 5335504）
- **Priority**: high
- **Depends On**: Task 16
- **Description**:
  - 全新会话对 HEAD 5335504（相对 c72805b 仅 progress/tasks 文档改动、零生产代码变更）做完整回归
  - 复跑全部质量门禁：`gofmt -l`、`go vet`、`go test -race -count=1 ./...`、`flutter analyze`、`flutter test`（137）、Kotlin `cleanTestDebugUnitTest testDebugUnitTest`
  - 重新编译 Go 核心 + release APK，安装到 emulator-5554（冷启动）
  - 播放红果剧集：CENCDecrypt ready/decrypt/session_end 日志，统计 fallback / cenc_decrypt_failed / Error decoding / decryption_key / EGL_BAD
  - pixel_metrics 多帧出画 + seek 后继续出画，截图人眼复核
- **Acceptance Criteria Addressed**: AC-4, AC-8
- **Test Requirements**:
  - `programmatic` TR-17.1: 全部门禁全绿
  - `programmatic` TR-17.2: CENCDecrypt 代理会话存在且闭合，fallback 仅网络类（无 parse/strip/variant 拒绝），0 cenc_decrypt_failed / 0 视频解码错误 / 0 decryption_key / 0 EGL_BAD
  - `programmatic` TR-17.3: 多帧 mean/std/diff 达阈值，seek 后继续出画
- **Notes**: 已完成（2026-11-05，HEAD 5335504 零代码改动，`git diff c72805b..HEAD` 仅 progress/tasks 两个文档；重编 libduanju_core.so 15,704,208B + release APK 32.3MB，5 个必需 .so 齐全，install Success，冷启动 pid 7441，证据 gitignored 的 `build/verify/cenc/r14/`）。
  - TR-17.1 门禁全绿：`gofmt -l`/`go vet ./...` 干净；`go test -race -count=1 ./...` ok 39.5s 无 race（core）；`flutter analyze` No issues；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 137/137；Kotlin `cleanTestDebugUnitTest testDebugUnitTest` 8 tests/0 failures（XML 23:42 新鲜）。
  - TR-17.2 设备会话 23:44–23:55（约 11 分钟，ep79 手动起播，受控 seek，自动连播至 ep87）：CENCDecrypt 合计 **15 ready / 14 decrypt / 13 session_end**。**7 个代理播放会话全部 samples/bytes 平衡闭合**：ep79 `bb9a` requests=3/21,443 samples/15,015,711B；ep80 `d16a` requests=3/20,832/18,549,311B；ep81 `44c4` requests=1/7,436/5,166,845B；ep82 `e69e` requests=2（自然 tail Range `4266708-4406832/278 samples` + 全量重取）/10,225/4,397,236B；`e332` requests=1/7,767/6,203,315B；`9034` requests=1/8,281/9,023,856B；`179c` requests=2（自然 tail `8460733-8644455/229 samples`，与 Round 7 b1ed 同型）/7,331/8,720,769B。6 个 `requests=0` 为下一集 preload 丢弃；force-stop 时在播 f16f 与 preload 68ab 未闭合（预期）。
  - **本轮网络全程干净**：0 fallback、0 `cenc_decrypt_failed`、0 `head_read:deadline`/`upstream_deadline`/`head_status`/`head_short_body`；0 parse/strip/variant 拒绝（`moov_or_mdat` 0）；全程 0 `Error decoding video`、0 `decryption_key`、0 `EGL_BAD`/`Could not create EGL`、0 FATAL/SIGABRT/panic；`c2.goldfish.hevc.decoder` 206 行活跃。
  - `Error decoding audio` 2223 条严格集中在 3 个切集秒级窗口（23:46:39–41 共 737、23:48:13–15 共 340、23:52:18–21 共 1146，均 ~293/s，与 Round 7 同速率），分别由「seek 至 80% 快速触底切集」「seek 至 85% 切集」「自然连播切集」触发；窗口外约 8 分钟、7 个干净代理会话（含受控 seek）零新增，0 视频错误、截图无花屏——符合 AGENTS.md 既有 reconfig 良性噪声判据。
  - TR-17.3 像素：ep79 起播 p0–p4 **5/5 出画**（mean 28.4–109.3、std 24.4–50.9、diff 23.2–72.4、chg 57.4–93.6%，thumbX 188→296→321→348→374）；ep79 seek ~80% k1 出画（mean 63.5/chg 57.4% 新场景），k2 纯黑为 ep79→80 切集过渡（23:46:23–41 间隙）；ep80 k3/k4/k5 3/3（mean 50.3–73.5、diff 51.0/50.6、chg 81.8/82.4%，thumb 190→315→338）；ep82 s1 切集黑帧→s2 出画（84.9/53.6/diff 84.9/chg 94.8%）；ep83/84 t1/t2 出画（69.4/77.1、diff 56、chg 81.5%，thumb 68→307）；ep86 u1 出画，seek ~80% v1/v2 3/3（62.7/69.7、diff 47.7/50.9、chg 75.4/87.3%，thumb 296→489→510，特写「散开」）。人眼复核 p0/k1/k3/s2/t2/u1/v1 人物/字幕/弹幕清晰无花屏、音画同步。
  - 如实记录：用户 seek（ep80/ep86）均命中 req1 整文件解密后的播放器缓冲（单集 4.4–9.0MB 一次 serve），未新增代理 Range 行；本轮 Range 证据为起播期 libmpv 重叠 mid-mdat Range（ep79 `1284912-`/`1115015-`、ep80 `1417353-`/`1291169-`）与两次自然 tail Range（278/229 samples），用户 seek 随机访问继续由 Go 单测（parseCENCRange/decryptRange 100% 覆盖）及 Round 5/7 mid-mdat seek e2e 担保。结论：HEAD 5335504 在全新会话重建包上回归通过，AC-1–AC-8 维持满足。

---

## [x] Task 18: Round 10 本地模拟器回归验证（全新会话复验 HEAD eb63e92）
- **Priority**: high
- **Depends On**: Task 17
- **Description**:
  - 全新会话对 HEAD eb63e92（相对 5335504 仅 progress/tasks 文档改动、零生产代码变更预期）做完整回归
  - 复跑全部质量门禁：`gofmt -l`、`go vet`、`go test -race -count=1 ./...`、`flutter analyze`、`flutter test`（137）、Kotlin `cleanTestDebugUnitTest testDebugUnitTest`
  - 重新编译 Go 核心 + release APK，安装到 emulator-5554（冷启动）
  - 播放红果剧集：CENCDecrypt ready/decrypt/session_end 日志，统计 fallback / cenc_decrypt_failed / Error decoding / decryption_key / EGL_BAD
  - pixel_metrics 多帧出画 + seek 后继续出画，截图人眼复核
- **Acceptance Criteria Addressed**: AC-4, AC-8
- **Test Requirements**:
  - `programmatic` TR-18.1: 全部门禁全绿
  - `programmatic` TR-18.2: CENCDecrypt 代理会话存在且闭合，fallback 仅网络类（无 parse/strip/variant 拒绝），0 cenc_decrypt_failed / 0 视频解码错误 / 0 decryption_key / 0 EGL_BAD
  - `programmatic` TR-18.3: 多帧 mean/std/diff 达阈值，seek 后继续出画
- **Notes**: 已完成（2026-11-06 凌晨，HEAD eb63e92 零代码改动，`git diff 5335504..HEAD` 仅 progress/tasks 两个文档；重编 libduanju_core.so 15,704,208B + release APK 32.3MB，5 个必需 .so 齐全，install Success，冷启动 pid 8554，证据 gitignored 的 `build/verify/cenc/r15/`）。
  - TR-18.1 门禁全绿：`gofmt -l`/`go vet ./...` 干净；`go test -race -count=1 ./...` ok 39.8s 无 race（core）；`flutter analyze` No issues；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 137/137；Kotlin `cleanTestDebugUnitTest testDebugUnitTest` 8 tests/0 failures（XML 00:01 新鲜）。
  - TR-18.2 设备会话 00:06–00:23（约 17 分钟，ep88 手动起播，受控 seek 4 次，自动连播至 ep100 终幕卡）：CENCDecrypt 合计 **16 ready / 20 decrypt / 15 session_end / 0 fallback**。**10 个代理播放会话全部 samples/bytes 平衡闭合**：0040（ep88）requests=3/16,266 samples/20,189,105B、65af（ep89）requests=3/24,426/16,545,900B、cc57（ep90）1/6,565/5,633,011B、ecf3（ep91）2/11,140/9,034,698B、c4d9（ep92）3/6,611/4,061,798B、9d06（ep93）1/8,242/3,428,594B、2239（ep94）2/7,762/4,066,673B、a404（ep95 区）1/7,947/4,063,173B、5539 2/7,024/3,099,809B、aa9f（ep99 区，total=6,492,535 即历史截断易发文件，本次 prepare 一次 ready）1/9,910/6,263,569B；5 个 `requests=0` 为下一集 preload 丢弃（5e8d/712c/31b9/c9ad/91e1）；ep100 终幕会话 e1d8（samples=9440）force-stop 时在播未闭合（预期，终幕卡保持 player 存活）。
  - **本轮网络全程干净**：0 fallback、0 `cenc_decrypt_failed`、0 `head_read:deadline`/`upstream_deadline`/`head_status`/`head_short_body`；0 parse/strip/variant 拒绝（`moov_or_mdat` 0）；全程 0 `Error decoding video`、0 `decryption_key`、0 `EGL_BAD`/`Could not create EGL`、0 FATAL/SIGABRT/panic；`c2.goldfish.hevc.decoder` 299 行活跃。
  - Range 证据（本轮直接抓到用户 seek 触发的代理 mid-mdat 解密）：seek 跨切集重建 c4d9 req1 `range=3488102-3658208/273 samples`、2239 req1 `range=4020897-4100886/212 samples`；自然 tail Range c4d9 req3 585 samples、5539 req2 `2926925-3064848/229 samples`；起播期 libmpv 重叠 mid-mdat Range 5 次（0040 req2/req3、65af req2/req3、ecf3 req2）。集内 seek（ep99 两次）命中 req1 整文件解密后的播放器缓冲（单集 3–6.3MB 一次 serve），与 Round 8/9 观测一致。
  - `Error decoding audio` 2083 条严格集中在 2 个切集秒级窗口（00:09:55–57 共 738、00:11:26–30 共 1345，均 ~293/s）；窗口后约 11.5 分钟、含 4 次受控 seek 与 ep92→ep100 全部代理会话零新增，0 视频错误、截图无花屏——符合 AGENTS.md reconfig 良性噪声判据。
  - TR-18.3 像素：ep88 起播 p0–p4 **5/5 出画**（mean 76.3–147.3、std 44.1–62.9、diff 57.0–91.4、chg 79.6–93.0%，thumbX 194→280 连续推进）；seek 组 k1–k4 4/4（80% 前拖触切集到 ep93 再回拖，mean 29.9–91.3、diff 25.2–75.8、thumbX 366→488→513→136→160）；ep99 s1/s2（thumb 215→370→386，城门骑马→室内茶桌新场景，chg 74.6/54.0%）与 v1/v2（thumb 148→346→360）均出画；ep100 w0 出画（mean 53.7）、w1 终幕卡「第一季完·第二季即将上线」完整（黑底白字 mean 15.5/std 49.4/diff 56.2/chg 89.5%）。截图人眼复核 p2/k2/s1/v1/w0/w1 人物/字幕/弹幕清晰无花屏、音画同步。
  - 取证注意：后台重定向 `adb logcat > file` 落盘有约 1–2 分钟延迟，最终以 force-stop 后 `adb logcat -d` 全量 dump（`logcat_final.log`，10,979 行）为准。
  - 结论：HEAD eb63e92 在全新会话重建包上回归通过，AC-1–AC-8 维持满足；无遗留代码问题，spec 全部任务（1–18）闭环。

---

## [x] Task 19: Round 11 本地模拟器回归验证（全新会话复验 HEAD a86180b）
- **Priority**: high
- **Depends On**: Task 18
- **Description**:
  - 全新会话对 HEAD a86180b（相对 eb63e92 仅 progress/tasks 文档改动、零生产代码变更预期）做完整回归
  - 复跑全部质量门禁：`gofmt -l`、`go vet`、`go test -race -count=1 ./...`、`flutter analyze`、`flutter test`（137）、Kotlin `cleanTestDebugUnitTest testDebugUnitTest`
  - 重新编译 Go 核心 + release APK，安装到 emulator-5554（冷启动）
  - 播放红果剧集：CENCDecrypt ready/decrypt/session_end 日志，统计 fallback / cenc_decrypt_failed / Error decoding / decryption_key / EGL_BAD
  - pixel_metrics 多帧出画 + seek 后继续出画，截图人眼复核
- **Acceptance Criteria Addressed**: AC-4, AC-8
- **Test Requirements**:
  - `programmatic` TR-19.1: 全部门禁全绿
  - `programmatic` TR-19.2: CENCDecrypt 代理会话存在且闭合，fallback 仅网络类（无 parse/strip/variant 拒绝），0 cenc_decrypt_failed / 0 视频解码错误 / 0 decryption_key / 0 EGL_BAD
  - `programmatic` TR-19.3: 多帧 mean/std/diff 达阈值，seek 后继续出画
- **Notes**: 已完成（2026-11-06，HEAD a86180b 零代码改动，`git diff eb63e92..HEAD` 仅 progress/tasks 两个文档；重编 libduanju_core.so 15,704,208B 00:30 + release APK 32.3MB，5 个必需 .so 齐全，install Success，冷启动 pid 9872，证据 gitignored 的 `build/verify/cenc/r16/`，最终 dump `logcat_final.log` 9,883 行）。
  - TR-19.1 门禁全绿：`gofmt -l`/`go vet ./...` 干净；`go test -race -count=1 ./...` ok 39.97s 无 race（core）；`flutter analyze` No issues；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 137/137；Kotlin `cleanTestDebugUnitTest testDebugUnitTest` BUILD SUCCESSFUL，8 tests/0 failures（XML 00:29 新鲜）。
  - TR-19.2 设备会话 00:31–00:49（约 18 分钟，ep91 手动起播，4 次受控 seek，自动连播 ep91→ep100 终幕卡，含终幕后手动重播 ep100）：CENCDecrypt 合计 **16 ready / 21 decrypt / 15 session_end / 0 fallback**。**11 个在服代理会话全部 samples/bytes 平衡**：ep91 `e2e02d` requests=3/19,695 samples/16,899,033B、ep92 `1eb85d` 2/11,140/9,034,698B、ep93 `32af` 3/6,611/4,061,798B（req2 `3488102-3658208/273 samples` + req3 `3337330-3658208/585 samples`）、`b47d` 1/8,242/3,428,594B、`0b4a` 2（**req1 即 mid-mdat Range `4020897-4100886/212 samples`**，与 Round 10 seek 跨切集同型同范围，后接 req2 全量）/7,762/4,066,673B、`bfb7` 1/7,947/4,063,173B、`614a` 2（tail `2926925-3064848/229 samples`）/7,024/3,099,809B、ep99 `4f37`（total=6,492,535 历史截断易发文件，本次 prepare 一次 ready）1/9,910/6,263,569B、ep100 `43ba` 2（tail `5843269-5912844/229 samples`）/9,669/5,840,085B、ep100 重播 `9da0` 1/9,440/5,770,510B（force-stop 时在终幕卡、player 存活未闭合，预期）；详情页当前集预取 `b238`（ep100 文件）3/28,320/17,311,530B。5 个 `requests=0` 为下一集 preload 丢弃（b21eb/29b8/7acc/b584/ba108）。
  - **本轮网络全程干净**：0 CENC fallback（全日志 6 条 "fallback" 字样均为系统 WindowManager `display-area-from-default-fallback` 噪声）、0 `cenc_decrypt_failed`、0 `head_read:deadline`/`upstream_deadline`/`head_status`/`head_short_body`；0 parse/strip/variant 拒绝（`moov_or_mdat` 0）；全程 0 `Error decoding video`、0 `decryption_key`、0 `EGL_BAD`/`Could not create EGL`/`vo=gpu-next`、0 FATAL/SIGABRT/panic；`c2.goldfish.hevc.decoder` 284 行活跃。
  - `Error decoding audio` 1222 条严格集中在单个切集秒级窗口 00:34:02–06（293/s×4 秒 + 50，ep91 seek 交互后首次自动连播切集），窗口后约 15 分钟、含 4 次受控 seek 与 ep92→ep100 全部代理会话零新增，0 视频错误、截图无花屏——符合 AGENTS.md reconfig 良性噪声判据。
  - TR-19.3 像素：ep91 起播 p0–p4 **5/5 出画**（mean 65.17–93.18、std 46.43–50.36、diff 47.82–54.68、chg 73.27–82.30%，thumbX 84→273→309→346→382 连续推进）；受控 seek 4/4——ep91 前拖 70% k1（thumbX 444，mean 91.68/diff 64.34/chg 88.43%）、回拖 30% k2（thumbX 228，80.87/42.81/72.16%）、ep95 前拖 ~80% k3（thumbX 464，69.75/54.20/79.48%，特写「靠你一把枪也未必顶得住」）、回拖 ~10% k4（thumbX 112，34.19/46.81/69.84%）；ep100 重播 w1 出画（65.35/58.49/41.97/66.40%），w2 终幕卡「第一季完·第二季即将上线·敬请关注」完整（黑底白字 mean 15.46/std 49.38/diff 66.02/chg 93.71%，实时弹幕在飞）。集内 seek 命中 req1 整文件解密后的播放器缓冲（与 Round 8/9 同机制），用户 seek 随机访问由 Go 单测（parseCENCRange/decryptRange 100% 覆盖）、本轮 `0b4a` mid-mdat Range 及 Round 5/7/10 e2e 持续担保。人眼复核 p0/k3/now4/w1/w2 人物/字幕/弹幕清晰无花屏、音画同步。
  - 结论：HEAD a86180b 在全新会话重建包上回归通过，AC-1–AC-8 维持满足；无遗留代码问题，spec 全部任务（1–19）闭环。

---

## [x] Task 20: Round 12 本地模拟器回归验证（全新会话复验 HEAD d9d0d61）
- **Priority**: high
- **Depends On**: Task 19
- **Description**:
  - 全新会话对 HEAD d9d0d61（相对 a86180b 仅 progress/tasks 文档改动、零生产代码变更预期）做完整回归
  - 复跑全部质量门禁：`gofmt -l`、`go vet`、`go test -race -count=1 ./...`、`flutter analyze`、`flutter test`（137）、Kotlin `cleanTestDebugUnitTest testDebugUnitTest`
  - 重新编译 Go 核心 + release APK，安装到 emulator-5554（冷启动）
  - 播放红果剧集：CENCDecrypt ready/decrypt/session_end 日志，统计 fallback / cenc_decrypt_failed / Error decoding / decryption_key / EGL_BAD
  - pixel_metrics 多帧出画 + seek 后继续出画，截图人眼复核
- **Acceptance Criteria Addressed**: AC-4, AC-8
- **Test Requirements**:
  - `programmatic` TR-20.1: 全部门禁全绿
  - `programmatic` TR-20.2: CENCDecrypt 代理会话存在且闭合，fallback 仅网络类（无 parse/strip/variant 拒绝），0 cenc_decrypt_failed / 0 视频解码错误 / 0 decryption_key / 0 EGL_BAD
  - `programmatic` TR-20.3: 多帧 mean/std/diff 达阈值，seek 后继续出画
- **Notes**: 已完成（2026-11-06，HEAD d9d0d61 零代码改动，`git diff a86180b..HEAD` 仅 progress/tasks 文档；重编 libduanju_core.so 15,704,208B 00:57 + release APK 32,305,013B，5 个必需 .so 齐全，install Success，冷启动 pid 11284，证据 gitignored 的 `build/verify/cenc/r17/`，最终 dump `logcat_final.log` 9,069 行）。
  - TR-20.1 门禁全绿：`gofmt -l`/`go vet ./...` 干净；`go test -race -count=1 ./...` ok 40.5s 无 race（core）；`flutter analyze` No issues；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 137/137；Kotlin `cleanTestDebugUnitTest testDebugUnitTest` BUILD SUCCESSFUL，8 tests/0 failures（XML 00:56 新鲜）。
  - TR-20.2 设备会话 00:58–01:09（约 11 分钟，详情页选集格 ep91 手动起播，4 次受控 seek，自动连播 ep91→ep99）：CENCDecrypt 合计 **16 ready / 21 decrypt / 14 session_end**。**9 个已闭合在服会话全部 samples/bytes 平衡**，另有 ep99 在服会话（4973c9，force-stop 时 player 存活未 END，预期）；6 个 `requests=0` 为下一集 preload 丢弃。Range 证据：**用户 seek 触发 a56251 req1 mid-mdat `2171166-2259704/233 samples`**；c14390 req2 `4020897-4100886/212 samples`（与 Round 10/11 seek 跨切集范围同型）；d7e267 req2/req3 `3488102-3658208/273 samples` ×2；a8d938 req1 自然 tail `2926925-3064848/229 samples`；其余整文件/近整文件重叠请求。ep99 文件 total=6,492,535（历史截断易发文件）prepare 一次 ready。
  - **本轮网络全程干净**：0 CENC fallback（全日志 6 处 "fallback" 字样均为系统 WindowManager `display-area-from-default-fallback` 启动噪声，pid 668）、0 `cenc_decrypt_failed`、0 `head_read:deadline`/`upstream_deadline`/`head_status`/`head_short_body`；0 parse/strip/variant 拒绝（`moov_or_mdat` 0）；0 `Error decoding video`、0 `decryption_key`、0 `EGL_BAD`/`Could not create EGL`/`Failed initializing any suitable GPU`、0 FATAL/SIGABRT/panic/`vo=gpu-next`；`c2.goldfish.hevc.decoder` 311 行活跃。BAD_INDEX 140 / discarded 112 为已知 reconfig 良性噪声。
  - 新观察（仅日志计数瑕疵，非播放缺陷，登记 Issue 1）：cb064b 会话 `session_end requests=2` 日志时间戳（00:59:50.698）比 req3 decrypt（00:59:50.715）早 17ms——teardown 汇总与在途请求的日志顺序竞争；解密数据本身平衡（3×9440 samples/5,770,510B，累计 28,320/17,311,530B），不影响播放。
  - `Error decoding audio` 1861 条严格集中在两个切集秒级窗口 01:01:22–25 与 01:02:58–01:03:00（均 ~293/s，快速连播/seek 切集 teardown 风暴）；01:03 后约 6 分钟、含 4 次受控 seek 与 6+ 干净代理会话零新增，0 视频错误、截图无花屏——符合 AGENTS.md reconfig 良性噪声判据。
  - TR-20.3 像素：ep91 起播 p0/p1/p3/p4 **4/4 出画**（mean 48.3–104.9、diff 46.3–60.5、chg 76.9–86.0%、thumbX 106→527→71→103；p2 为 ep93 加载转圈过渡黑帧）；受控 seek——k2（恢复播放，66.6/48.4/thumb547）、k3 回拖（29.4/33.8/thumb158）、k4 前拖（68.9/47.7/thumb455）、u0/u1 自动连播新集（80.8/63.4）、v1 ep99 seek ~65%（60.7/48.5/thumb378）、w0 seek 后保持帧（与 v1 同帧、暂停覆盖层）全部出画。人眼复核 p0/k4/u1/w0 人物/字幕/弹幕清晰无花屏、音画同步。
  - 结论：HEAD d9d0d61 在全新会话重建包上回归通过，AC-1–AC-8 维持满足；spec 全部任务（1–20）闭环，仅余 Issue 1 低优先级日志计数瑕疵。

---

## [x] Issue 1: session_end 汇总行可能早于最后一个在途 decrypt 记录（日志顺序竞争）
- **Discovered During**: Task 20
- **Blocks Current Task**: No
- **Description**:
  - 会话 teardown 时 `session_end requests=N samples=.. bytes=..` 汇总偶尔在最后一个 in-flight `decrypt` 请求日志之前打印（实测早 17ms），导致汇总行 requests/samples/bytes 比实际解密计数少最后一笔。
  - 期望：汇总要么在所有在途请求落账后打印，要么文档明确该计数为 teardown 时刻快照。
- **Evidence / Signals**:
  - `build/verify/cenc/r17/logcat_final.log`：session cb064b8009f6 `session_end requests=2 samples=18880 bytes=11541020` @00:59:50.698，随后 `decrypt req=3 ... cum_samples=28320 cum_bytes=17311530` @00:59:50.715；解密数据本身 3×9440/5,770,510 完全平衡。
- **Notes**: 已修复（2026-11-06，Round 13，commit 0f5ccb1）。`nativeStreamSession` 新增 `serveWG sync.WaitGroup`：`nativeServe` 在 `stream.mu` 临界区内对命中会话 `Add(1)`（defer `Done()`），`nativeRelease` 在同一把锁内删除会话后、锁外 goroutine 调用 `emitCENCSessionEnd(3s)` → `cencSummary` 等待 WG 归零再读原子计数，保证 session_end 不早于最后一笔 decrypt 且不阻塞平台线程；超过 3s 仍有在途请求则输出快照并追加 ` inflight=1 snapshot=1`。新增 3 个单测（等待落账/超时快照/release 不阻塞在途请求，后两者含真实阻塞 HTTP 链路，-race 通过），新增函数行覆盖 100%。模拟器复验见 Task 21。

---

## [x] Task 21: Round 13 Issue 1 修复 + 本地模拟器回归验证（HEAD 0f5ccb1）
- **Priority**: high
- **Depends On**: Task 20
- **Description**:
  - 修复 Issue 1（session_end 汇总早于最后一笔在途 decrypt 的日志顺序竞争），TDD 先行
  - 复跑全部质量门禁：`gofmt -l`、`go vet`、`go test -race -count=1 ./...`、`flutter analyze`、`flutter test`（137）、Kotlin `cleanTestDebugUnitTest testDebugUnitTest`
  - 重新编译 Go 核心 + release APK，安装到 emulator-5554（冷启动）
  - 播放红果剧集：重点验证 session_end 在同会话全部 decrypt 之后打印且计数闭合；统计 fallback / cenc_decrypt_failed / Error decoding / decryption_key / EGL_BAD
  - pixel_metrics 多帧出画 + seek（前拖/回拖）后继续出画，截图人眼复核
- **Acceptance Criteria Addressed**: AC-4, AC-8（NFR-4 可观测性）
- **Test Requirements**:
  - `programmatic` TR-21.1: 全部门禁全绿；新增 3 个单测通过、-race 无 data race、新增代码行覆盖 100%
  - `programmatic` TR-21.2: 每个 session_end 的 requests/samples/bytes 与该会话全部 decrypt 累计一致，且时间戳不早于同会话最后一笔 decrypt；0 fallback / 0 cenc_decrypt_failed / 0 视频解码错误 / 0 decryption_key / 0 EGL_BAD
  - `programmatic` TR-21.3: 多帧 mean/std/diff 达阈值，双向 seek 后继续出画
- **Notes**: 已完成（2026-11-06，HEAD 0f5ccb1；重编 libduanju_core.so 15,706,832B + release APK 32,306,141B，5 个必需 .so 齐全，install Success，冷启动 pid 12726，证据 gitignored 的 `build/verify/cenc/r18/`，tag 过滤持续抓取 `cenc.log` + 最终 `logcat_final.log`）。
  - TR-21.1 门禁全绿：`gofmt -l`/`go vet ./...` 干净；`go test -race -count=1 ./...` ok 40.3s 无 race（core 56.1%，nativeRelease/cencSummary/emitCENCSessionEnd 100%）；`flutter analyze` No issues；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 137/137；Kotlin 8 tests/0 failures（XML 01:32 新鲜）。
  - TR-21.2 设备会话 01:34–01:38（ep99 起播→自动连播 ep100→受控 seek→BACK 退出）：**2 ready / 6 decrypt / 2 session_end / 0 fallback**。ep99 `41b8ea8c25d4`（total=6,492,535 历史截断易发文件，prepare 一次 ready）3 笔 decrypt（3434+9910+3747 samples），01:35:42.765 `session_end requests=3 samples=17091 bytes=9395707` 严格晚于最后一笔 decrypt（01:34:36.827）且完全闭合；ep100 `4e2fb8d84a92` 3 笔 decrypt（9440×3=28320、5,770,510×3=17,311,530），BACK 退出后 01:38:30.928 `session_end requests=3 samples=28320 bytes=17311530` 同样晚于 req3（01:35:42.838）闭合。无 `inflight=1 snapshot=1` 快照分支（在途请求均在 3s 窗口内落账）。全程 0 `cenc_decrypt_failed`/`head_read:deadline`/`upstream_deadline`/`head_status`/`head_short_body`/`moov_or_mdat`、0 `Error decoding video`、0 `decryption_key`、0 `EGL_BAD`/`Could not create EGL`、0 FATAL/panic/SIGABRT；`Error decoding audio` 本轮 0；`c2.goldfish.hevc.decoder` 活跃。
  - TR-21.3 像素：ep99 起播 p0–p4 **5/5 出画**（mean 47.76–64.52、std 35.62–62.29、diff 38.86–46.47、chg 61.85–69.69%，thumbX 430→537 推进后 ep99 播完自动连播 ep100 thumb 复位 48→67）；ep100 受控 seek——前拖 ~85% k1（现代军装林昭京推门新场景，diff 52.62/chg 77.59%）、回拖 ~3% k2（diff 41.74/chg 74.31%，thumbX 103）；截图人眼复核人物/字幕/弹幕清晰无花屏、音画同步；BACK 后发现页「看到第 100 集」状态正确。本轮 seek 命中 req1/req2 整文件解密后的播放器缓冲，未产生新代理 Range 行；Range 随机访问由 Go 单测（parseCENCRange/decryptRange 100%）及 Round 5/7/10/12 e2e 持续担保。
  - 结论：HEAD 0f5ccb1 回归通过，Issue 1 关闭，AC-1–AC-8 维持满足，spec 任务 1–21 + Issue 1 全部闭环。

---

## [x] Task 22: Round 14 本地模拟器回归验证（全新会话复验 HEAD 452f835）
- **Priority**: high
- **Depends On**: Task 21
- **Description**:
  - 全新会话对 HEAD 452f835（相对 0f5ccb1 仅 docs 改动、零生产代码变更预期）做完整回归
  - 复跑全部质量门禁：`gofmt -l`、`go vet`、`go test -race -count=1 ./...`、`flutter analyze`、`flutter test`（137）、Kotlin `cleanTestDebugUnitTest testDebugUnitTest`
  - 重新编译 Go 核心 + release APK，安装到 emulator-5554（冷启动）
  - 播放红果剧集：CENCDecrypt ready/decrypt/session_end 日志，重点复核 Issue 1 修复后 session_end 闭合同序；统计 fallback / cenc_decrypt_failed / Error decoding / decryption_key / EGL_BAD
  - pixel_metrics 多帧出画 + seek（前拖/回拖）后继续出画，截图人眼复核
- **Acceptance Criteria Addressed**: AC-4, AC-8
- **Test Requirements**:
  - `programmatic` TR-22.1: 全部门禁全绿
  - `programmatic` TR-22.2: CENCDecrypt 代理会话存在且闭合（session_end 晚于最后一笔 decrypt 且计数一致，无 `inflight=1 snapshot=1`），fallback 仅网络类（无 parse/strip/variant 拒绝），0 cenc_decrypt_failed / 0 视频解码错误 / 0 decryption_key / 0 EGL_BAD
  - `programmatic` TR-22.3: 多帧 mean/std/diff 达阈值，双向 seek 后继续出画
- **Notes**: 已完成（2026-11-06，HEAD 452f835 零代码改动，`git diff 0f5ccb1..HEAD` 仅 progress/tasks/AGENTS 三个文档；重编 libduanju_core.so 15,706,832B 01:46 + release APK 32,306,129B，5 个必需 .so 齐全，install Success，冷启动 pid 13382，证据 gitignored 的 `build/verify/cenc/r19/`，最终 dump `logcat_final.log` 3,205 行）。
  - TR-22.1 门禁全绿：`gofmt -l`/`go vet ./...` 干净；`go test -race -count=1 ./...` ok 40.5s 无 race（core）；`flutter analyze` No issues；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 137/137；Kotlin `cleanTestDebugUnitTest testDebugUnitTest` BUILD SUCCESSFUL，8 tests/0 failures（XML 01:45 新鲜）。
  - TR-22.2 设备会话 01:47–01:57（约 10 分钟，详情页自动起播 ep100→全屏继续播放→ep100 完整播至终幕卡→BACK→选集格起播 ep99→双向 seek→BACK）：CENCDecrypt 合计 **4 ready / 9 decrypt / 3 session_end / 0 fallback**。e43f15112c01（ep100，samples=9440，total=5,988,692）4 笔 decrypt（req1 整文件 9440；req2 起播期 libmpv 重叠 mid-mdat `537660-5912844/8804`；**req3/req4 为前拖 85% 后恢复播放序列的用户交互触发拉取：tail `5843269-5912844/229 samples` 与近整文件 `537660-5912844/8804 samples`（01:49:58.398/.423），随后回拖 10% 命中已解密缓冲**），BACK 后 01:54:35.820 `session_end requests=4 samples=27277 bytes=16590453`（9440+8804+229+8804=27277；5,770,510+5,375,184+69,575+5,375,184=16,590,453）严格晚于最后一笔 decrypt（01:49:58.423）且完全闭合。39faa039b282（ep99，total=6,492,535 历史截断易发文件，本次 prepare 一次 ready）2 笔（整文件 9910/6,263,569 + 近全量 `149358-6412927/9910`），session_end `requests=2 samples=19820 bytes=12527138` 闭合；9de054b1f6ec（ep100 preload）`requests=0` 丢弃；560afa807303（BACK 回详情页后当前集 ep99 重建的在服会话）3 笔（整文件 + mid-mdat `3289985-6412927/6856` ×2，cum 23,622 平衡），force-stop 时在播无 session_end（预期）。无 `inflight=1 snapshot=1`。
  - **本轮网络全程干净**：0 `cenc_decrypt_failed`、0 CENC fallback、0 `head_read:deadline`/`upstream_deadline`/`head_status`/`head_short_body`；0 parse/strip/variant 拒绝（`moov_or_mdat` 0）；全程 0 `Error decoding video`、**0 `Error decoding audio`**、0 `decryption_key`、0 `EGL_BAD`/`Could not create EGL`、0 FATAL/SIGABRT/panic；`c2.goldfish.hevc.decoder` 71 行活跃。
  - TR-22.3 像素：ep100 起播 p0–p4 **5/5 出画**（mean 54.52–99.71、std 27.78–78.54、diff 38.51–73.87、chg 71.91–82.15%，thumbX 127→235）；前拖 85% k1 有效帧（mean 56.03/std 43.82，木门战术角色新场景，已知暂停态）、恢复 k3 烛桌三人场景（43.56/32.01）、回拖 10% k4（55.90/43.53/diff 38.88/chg 75.57%，thumbX 98，字幕「家主和少主一夜横亡」）；w1–w3 持续播放 thumbX 98→195→293→411 三帧 3/3，w5 终幕卡「第一季完·第二季即将上线·敬请关注」完整（进度 100%，弹幕在飞）。ep99 e99_0–2 + s1（前拖 ~75%，字幕「也就糊弄过去了」）/s2/s3（回拖 ~20%，城门双骑「门后就是偏院」）/s4（恢复 mean 94.91/diff 61.62/chg 90.41%，thumb 148→163）**7/7 出画**。截图人眼复核人物/字幕/弹幕清晰无花屏、音画同步。
  - 补充观察：进入详情页即对当前集起建在服 CENC 会话（与 Round 12 cb064b 同型），全屏播放器复用同一会话；ep100 前拖 85% 后的恢复序列直接产生代理 tail/近整文件 Range decrypt（req3/req4），ep99 双向 seek 命中整文件解密后的播放器缓冲（与 Round 8/9 同机制），Range 随机访问在设备现场再次实证。
  - 结论：HEAD 452f835 在全新会话重建包上回归通过，AC-1–AC-8 维持满足；spec 任务 1–22 全部闭环，无遗留问题。

---

## [x] Task 23: Round 15 本地模拟器回归验证（全新会话复验 HEAD 413906d）
- **Priority**: high
- **Depends On**: Task 22
- **Description**:
  - 全新会话对 HEAD 413906d（相对 452f835 仅 progress/tasks 文档改动、零生产代码变更预期）做完整回归
  - 复跑全部质量门禁：`gofmt -l`、`go vet`、`go test -race -count=1 ./...`、`flutter analyze`、`flutter test`（137）、Kotlin `cleanTestDebugUnitTest testDebugUnitTest`
  - 重新编译 Go 核心 + release APK，安装到 emulator-5554（冷启动）
  - 播放红果剧集：CENCDecrypt ready/decrypt/session_end 日志，复核 session_end 闭合同序（Issue 1 修复持续有效）；统计 fallback / cenc_decrypt_failed / Error decoding / decryption_key / EGL_BAD
  - pixel_metrics 多帧出画 + seek（前拖/回拖）后继续出画，截图人眼复核
- **Acceptance Criteria Addressed**: AC-4, AC-8
- **Test Requirements**:
  - `programmatic` TR-23.1: 全部门禁全绿
  - `programmatic` TR-23.2: CENCDecrypt 代理会话存在且闭合（session_end 晚于最后一笔 decrypt 且计数一致，无 `inflight=1 snapshot=1`），fallback 仅网络类（无 parse/strip/variant 拒绝），0 cenc_decrypt_failed / 0 视频解码错误 / 0 decryption_key / 0 EGL_BAD
  - `programmatic` TR-23.3: 多帧 mean/std/diff 达阈值，双向 seek 后继续出画
- **Notes**: 已完成（2026-11-06，HEAD 413906d 零代码改动，`git diff 452f835..HEAD` 仅 progress/tasks 文档；重编 libduanju_core.so 15,706,832B 02:08 + release APK 32,306,125B，5 个必需 .so 齐全，install Success，冷启动 pid 14479，证据 gitignored 的 `build/verify/cenc/r20/`，最终 dump `logcat_final.log` 9,849 行）。
  - TR-23.1 门禁全绿：`gofmt -l`/`go vet ./...` 干净；`go test -race -count=1 ./...` ok 40.2s 无 race（core）；`flutter analyze` No issues；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 137/137；Kotlin `cleanTestDebugUnitTest testDebugUnitTest` BUILD SUCCESSFUL，8 tests/0 failures（XML 02:07 新鲜）。
  - TR-23.2 设备会话 02:10–02:27（约 17 分钟；详情页自动起播当前集 ep99 → 选集格起播 ep91 → ep93/ep97 两组受控双向 seek → 自动连播 ep91→ep100 近片尾 → BACK）：CENCDecrypt 合计 **15 ready / 21 decrypt / 15 session_end / 0 fallback**。**10 个在服会话全部 samples/bytes 平衡闭合**（脚本逐会话核对 reqMatch/bal/endAfterDec 全 True）：`fbe55f`（进详情页自动起播 ep99，total=6,492,535 历史截断易发文件 prepare 一次 ready）3/23,853/12,885,585；ep91 `c8b58d` 3/19,695/16,899,033；`f9f457` 3/16,710/13,552,047；`0eafca` 3（**mid-mdat `3488102-3658208/273 samples`** + 全量 5753 + tail 585）/6,611/4,061,798；`98d886` 1/8,242/3,428,594；`74b648` 2（**mid-mdat `4020897-4100886/212 samples`** + 全量）/7,762/4,066,673；`128d6a` 1/7,947/4,063,173；`e474e0` 2（tail `2926925-3064848/229 samples`）/7,024/3,099,809；`62657f`（ep99 文件）1/9,910/6,263,569；ep100 `7910d6` 2（tail `5843269-5912844/229 samples` + 全量 9440）/9,669/5,840,085。5 个 `requests=0` 为下一集 preload 丢弃（d9238d/c5632a/894c0a/03d38a/b933fd）。**所有 session_end 时间戳严格晚于同会话最后一笔 decrypt 且计数一致，0 个 `inflight=1 snapshot=1`**——Issue 1 的 serveWG 闭合同序持续有效。
  - **本轮网络全程干净**：app pid 0 fallback（全日志 "fallback" 字样 0 条命中）、0 `cenc_decrypt_failed`、0 `head_read:deadline`/`upstream_deadline`/`head_status`/`head_short_body`；0 parse/strip/variant 拒绝（`moov_or_mdat` 0，无任何 cenc fail/error 行）；0 `Error decoding video`、0 `decryption_key`/demuxer-lavf key、0 `EGL_BAD`/`Could not create EGL`、0 FATAL/SIGABRT/panic/vo=gpu-next；`c2.goldfish.hevc.decoder` 269 行活跃；BAD_INDEX/discarded 218 行为已知 reconfig 良性噪声。
  - `Error decoding audio` 1367 条**严格集中在单个切集窗口 02:12:19.278–02:12:23.296**（~293/s×4s，ep91→ep92/93 连播 teardown 风暴，c8b58d end 02:12:19.203 与 f9f457 ready 02:12:19.808 之间）；窗口后约 15 分钟、含两组受控 seek 与 13 个后续会话零新增，0 视频错误、截图无花屏——符合 AGENTS.md reconfig 良性噪声判据。
  - TR-23.3 像素：ep91 起播 p0–p4 **5/5 出画**（mean 63.25–93.96、std 41.73–51.58、diff 39.25–53.82、chg 67.59–81.27%、thumbX 82→319 连续推进）；ep93 seek 组 k1–k4 4/4（前拖 thumbX 319→499≈80% k1 夜戏棺木铺、恢复 k2，回拖→82≈10% k3 林昭京特写/k4 thumb115 重新推进）；ep97 seek 组 s1–s3 3/3（前拖 51→488≈80% 茶桌三人、回拖→136≈20% 烛桌、恢复→159）；ep100 w0 近片尾出画（mean 42.61/diff 34.22/chg 68.75%/thumb547）。截图人眼复核 k1/k3/s1/s2/w0 人物/字幕/弹幕清晰无花屏、音画同步。受控 seek 多命中整文件解密后的播放器缓冲（与 Round 8/9/14 同机制），mid-mdat 随机访问由本轮切集重建会话两笔（273/212 samples，范围与 Round 10/11/12 同型）、两笔自然 tail（229 samples）及 Go 单测（parseCENCRange/decryptRange 100%）持续担保。
  - 结论：HEAD 413906d 在全新会话重建包上回归通过，AC-1–AC-8 维持满足；spec 任务 1–23 全部闭环，无遗留问题。

---

## [x] Task 24: Round 16 本地模拟器回归验证（全新会话复验 HEAD f5031e2）
- **Priority**: high
- **Depends On**: Task 23
- **Description**:
  - 全新会话对 HEAD f5031e2（相对 413906d 仅 progress/tasks 文档改动、零生产代码变更预期）做完整回归
  - 复跑全部质量门禁：`gofmt -l`、`go vet`、`go test -race -count=1 ./...`、`flutter analyze`、`flutter test`（137）、Kotlin `cleanTestDebugUnitTest testDebugUnitTest`
  - 重新编译 Go 核心 + release APK，安装到 emulator-5554（冷启动）
  - 播放红果剧集：CENCDecrypt ready/decrypt/session_end 日志，复核 session_end 闭合同序（Issue 1 修复持续有效）；统计 fallback / cenc_decrypt_failed / Error decoding / decryption_key / EGL_BAD
  - pixel_metrics 多帧出画 + seek（前拖/回拖）后继续出画，截图人眼复核
- **Acceptance Criteria Addressed**: AC-4, AC-8
- **Test Requirements**:
  - `programmatic` TR-24.1: 全部门禁全绿
  - `programmatic` TR-24.2: CENCDecrypt 代理会话存在且闭合（session_end 晚于最后一笔 decrypt 且计数一致，无 `inflight=1 snapshot=1`），fallback 仅网络类（无 parse/strip/variant 拒绝），0 cenc_decrypt_failed / 0 视频解码错误 / 0 decryption_key / 0 EGL_BAD
  - `programmatic` TR-24.3: 多帧 mean/std/diff 达阈值，双向 seek 后继续出画
- **Notes**: 已完成（2026-11-06，HEAD f5031e2 零代码改动，`git diff 413906d..HEAD` 仅 progress/tasks 两个文档；重编 libduanju_core.so 15,706,832B 02:36 + release APK 32,306,129B，5 个必需 .so 齐全，install Success，冷启动 pid 15846，证据 gitignored 的 `build/verify/cenc/r21/`，最终 dump `logcat_final.log` 12,415 行）。
  - TR-24.1 门禁全绿：`gofmt -l`/`go vet ./...` 干净；`go test -race -count=1 ./...` ok 40.4s 无 race（core）；`flutter analyze` No issues；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 137/137；Kotlin `cleanTestDebugUnitTest testDebugUnitTest` BUILD SUCCESSFUL，8 tests/0 failures（XML 02:35 新鲜）。
  - TR-24.2 设备会话 02:37–02:59（约 22 分钟；进详情页自动起播 ep100 → 选集格起播 ep91 → 前拖 85%/回拖/连播 ep91→ep100 → ep100 重播走至终幕卡）：CENCDecrypt 合计 **17 ready / 26 decrypt / 17 session_end / 0 fallback**。**12 个在服会话全部 samples/bytes 平衡闭合**（脚本逐会话核对 reqMatch/bal/endAfterDec 全 OK，0 个 `inflight=1 snapshot=1`）：5ce388（详情页自动 ep100）3/28,320/17,311,530；b1dd（ep91）3/19,695/16,899,033；ea4b 3/16,710/13,552,047；2478 3（**mid-mdat `3488102-3658208/273 samples`**+全量+tail 585）/6,611/4,061,798；140b 2（**用户 seek `2171166-2259704/233 samples`**+全量）/5,986/2,260,847；12ae 3/24,726/10,285,782；7dca 2（**切集重建 `4020897-4100886/212 samples`**+全量）/7,762/4,066,673；c39e 1/7,947/4,063,173；a4e2 2（自然 tail `2926925-3064848/229 samples`）/7,024/3,099,809；d78b（ep99，total=6,492,535 历史截断易发文件，prepare 一次 ready）1/9,910/6,263,569；5445（ep100）2（tail `5843269-5912844/229 samples`+全量）/9,669/5,840,085；b38d（ep100 重播）1/9,440/5,770,510。5 个 `requests=0` 为下一集 preload 丢弃（b426/9813/d587/29c1/398396）。**所有 session_end 时间戳严格晚于同会话最后一笔 decrypt 且 requests/samples/bytes 一致**——Issue 1 serveWG 闭合同序持续有效。
  - **本轮网络全程干净**：0 `cenc_decrypt_failed`、0 CENC fallback、0 `head_read:deadline`/`upstream_deadline`/`head_status`/`head_short_body`；0 parse/strip/variant 拒绝（`moov_or_mdat` 0）；全程 0 `Error decoding video`、0 `decryption_key`/demuxer-lavf key、0 `EGL_BAD`/`Could not create EGL`、0 FATAL/SIGABRT/panic/`vo=gpu-next`；`c2.goldfish.hevc.decoder` 336 行活跃。全日志 7 处 "fallback" 字样均与 App 无关（6 条系统 WindowManager pid 668 启动噪声、1 条 bsjy pid 16301 其他进程）；BAD_INDEX/discarded 280 行为已知 reconfig 良性噪声。
  - `Error decoding audio` 1345 条**严格集中在单个切集秒级窗口 02:39:48–02:39:52**（293/293/293/293/173，ep91 前拖 85% 后快速触底连播 ep92 的 teardown 风暴）；窗口后约 20 分钟、含双向受控 seek、ep92→ep100 全部 11 个后续代理会话零新增，0 视频错误、截图无花屏——符合 AGENTS.md reconfig 良性噪声判据。
  - TR-24.3 像素：ep91 起播 p0–p4 **5/5 出画**（mean 78.09–114.47、std 47.07–59.77、diff 48.01–62.82、chg 76.02–86.55%，thumbX 94→472 连续推进）；受控双向 seek s1（回拖 thumbX 141≈15%，mean 27.02）→s2（前拖 thumbX 443≈80% ep95，mean 42.56）→s3（回拖 thumbX 146）→s4（恢复推进 thumbX 166，diff 24.97/chg 52.38%）全部出画；ep100 w1（85%）/w2（「秦州馆子」章节卡）/w3 终幕卡「第一季完·第二季即将上线·敬请关注」（mean 15.46/std 49.38/diff 66.25/chg 94.36%，实时弹幕在飞）。人眼复核 p0/s2/s4/w2/w3 人物/字幕/弹幕清晰无花屏、音画同步。用户 seek 多命中整文件解密后的播放器缓冲，mid-mdat 随机访问另由本轮三笔 seek/tail Range（273/233/212/229 samples）及 Go 单测（parseCENCRange/decryptRange 100% 覆盖）持续担保。
  - 结论：HEAD f5031e2 在全新会话重建包上回归通过，AC-1–AC-8 维持满足；spec 任务 1–24 全部闭环，无遗留问题。

---

## [x] Task 25: Round 17 本地模拟器回归验证（全新会话复验 HEAD e634e7c）
- **Priority**: high
- **Depends On**: Task 24
- **Description**:
  - 全新会话对 HEAD e634e7c（相对 f5031e2 仅 docs 提交、零生产代码变更预期）做完整回归
  - 复跑全部质量门禁：`gofmt -l`、`go vet`、`go test -race -count=1 ./...`、`flutter analyze`、`flutter test`（137）、Kotlin `cleanTestDebugUnitTest testDebugUnitTest`
  - 重新编译 Go 核心 + release APK，安装到 emulator-5554（冷启动）
  - 播放红果剧集：CENCDecrypt ready/decrypt/session_end 日志，复核 session_end 闭合同序（Issue 1 修复持续有效）；统计 fallback / cenc_decrypt_failed / Error decoding / decryption_key / EGL_BAD
  - pixel_metrics 多帧出画 + seek（前拖/回拖）后继续出画，截图人眼复核
- **Acceptance Criteria Addressed**: AC-4, AC-8
- **Test Requirements**:
  - `programmatic` TR-25.1: 全部门禁全绿
  - `programmatic` TR-25.2: CENCDecrypt 代理会话存在且闭合（session_end 晚于最后一笔 decrypt 且计数一致，无 `inflight=1 snapshot=1`），fallback 仅网络类（无 parse/strip/variant 拒绝），0 cenc_decrypt_failed / 0 视频解码错误 / 0 decryption_key / 0 EGL_BAD
  - `programmatic` TR-25.3: 多帧 mean/std/diff 达阈值，双向 seek 后继续出画
- **Notes**: 已完成（2026-11-06，HEAD e634e7c 零代码改动，`git diff f5031e2..HEAD` 仅 progress/tasks 两个文档；重编 libduanju_core.so 15,706,832B 03:09 + release APK 32,306,125B，5 个必需 .so 齐全，install Success，冷启动 pid 17560，证据 gitignored 的 `build/verify/cenc/r22/`，持续 tag 抓取 `cenc.log` 54 行 + 最终 dump `logcat_final.log` 9,658 行）。
  - TR-25.1 门禁全绿：`gofmt -l`/`go vet ./...` 干净；`go test -race -count=1 ./...` ok 41.8s 无 race（core）；`flutter analyze` No issues；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 137/137；Kotlin `cleanTestDebugUnitTest testDebugUnitTest` BUILD SUCCESSFUL，8 tests/0 failures（XML 03:09 新鲜）。
  - TR-25.2 设备会话 03:11–03:25（约 14 分钟；详情页自动起播 ep100 → 选集格起播 ep91 → 前拖 80% → 账号续看位置快速连播 ep93→ep100 → ep95 受控双向 seek → ep99 自然播放 → ep100 重播走至终幕卡 → force-stop）：CENCDecrypt 合计 **16 ready / 22 decrypt / 15 session_end**。脚本逐会话核对：**10 个已闭合在服会话 reqSeq/bal/endAfterDec 全 True、0 个 `inflight=1 snapshot=1`**，5 个 `requests=0` 为下一集 preload 丢弃（1f1c8d/f8db16/274b37/c537d5/d24047），b7cbdc（ep100 重播，03:24:41 ready + req1 整文件 9440/5,770,510）force-stop 时终幕卡在播、player 存活无 END（预期，同历轮终幕卡会话）。代表会话：d74ab2（进详情页自动 ep100）3/28,320/17,311,530；934cf3（ep91）3/19,695/16,899,033；4e9130（ep93）3/16,710/13,552,047；6bb1dd 3（**切集重建 mid-mdat `3488102-3658208/273 samples` + `3337330-3658208/585`**）/6,611/4,061,798；b140c8 2（自然 tail `2926925-3064848/229 samples`+全量）/7,024/3,099,809；d2bdb8（ep99，total=6,492,535 历史截断易发文件）prepare 一次 ready、1/9,910/6,263,569；9305e4（ep100）2（tail `5843269-5912844/229`+全量）/9,669/5,840,085。
  - **本轮网络全程干净**：app pid 0 fallback、0 `cenc_decrypt_failed`、0 `head_read:deadline`/`upstream_deadline`/`head_status`/`head_short_body`；0 parse/strip/variant 拒绝（`moov_or_mdat` 0）；0 `Error decoding video`、0 `decryption_key`/demuxer-lavf key、0 `EGL_BAD`/`Could not create EGL`/`Failed initializing any suitable GPU`、0 FATAL/SIGABRT/panic/`vo=gpu-next`；`c2.goldfish.hevc.decoder` 284 行活跃；BAD_INDEX/discarded 241 行为已知 reconfig 良性噪声。
  - `Error decoding audio` 1226 条**严格集中在单个切集窗口 03:13:06.488–03:13:10.512**（293/293/293/293/54，ep91 前拖 80% 播完后快速连播 ep93 的 teardown 风暴，934cf3 end 03:13:06.422 与 4e9130 ready 03:13:07.249 之间）；窗口后约 12 分钟、含 ep95 双向受控 seek、ep99/ep100 全部代理会话零新增，0 视频错误、截图无花屏——符合 AGENTS.md reconfig 良性噪声判据。
  - 产品行为注记（非缺陷）：ep92 被账号续看位置快速跳过（其 preload 1f1c8d requests=0 丢弃，播放器未 open 媒体，故无 CENC 会话也无 fallback）；ep100 播到末帧进入暂停态，点中央播放钮触发从头重播（与 Round 11 同型）。
  - TR-25.3 像素：ep91 起播 p0–p4 **5/5 出画**（mean 66.86–93.98、std 49.56–52.23、diff 55.28–68.80、chg 82.20–89.96%，thumbX 93→281→307→334→363）；前拖 ~80% k1（thumbX 491，mean 55.68/diff 38.68/chg 69.47%，手部特写）；ep95 受控双向 seek s1 回拖 ~11%（thumbX 120，四人烛桌字幕「李逵」）、s2 前拖 ~85%（子弹排特写「秦州那边」）、s3 恢复推进，3/3 出画；ep99 u1/u2/w0（城门棺椁→室内茶桌血迹）、ep100 w2/w3 出画；w7 终幕卡「第一季完·第二季即将上线·敬请关注」完整（进度 100%，实时弹幕「不换装吗」「太棒了还有」）。u0（ep98 进度 100%）为已知切集过渡纯黑帧。人眼复核 p0/k1/s1/s2/u2/w0/w7 人物/字幕/弹幕清晰无花屏、音画同步。ep95 seek 命中整文件解密后的播放器缓冲（与 Round 8/9/14 同机制），mid-mdat 随机访问由本轮 6bb1dd 两笔（273/585 samples，3488102/3337330 起始偏移与 Round 10/11/12/13 同型）、两笔自然 tail（229 samples）及 Go 单测（parseCENCRange/decryptRange 100% 覆盖）持续担保。
  - 结论：HEAD e634e7c 在全新会话重建包上回归通过，AC-1–AC-8 维持满足；spec 任务 1–25 全部闭环，无遗留问题。

---

## [x] Task 26: Round 18 本地模拟器回归验证（全新会话复验 HEAD c6b7049）
- **Priority**: high
- **Depends On**: Task 25
- **Description**:
  - 全新会话对 HEAD c6b7049（相对 e634e7c 仅 docs 提交、零生产代码变更预期）做完整回归
  - 复跑全部质量门禁：`gofmt -l`、`go vet`、`go test -race -count=1 ./...`、`flutter analyze`、`flutter test`（137）、Kotlin `cleanTestDebugUnitTest testDebugUnitTest`
  - 重新编译 Go 核心 + release APK，安装到 emulator-5554（冷启动）
  - 播放红果剧集：CENCDecrypt ready/decrypt/session_end 日志，复核 session_end 闭合同序（Issue 1 修复持续有效）；统计 fallback / cenc_decrypt_failed / Error decoding / decryption_key / EGL_BAD
  - pixel_metrics 多帧出画 + seek（前拖/回拖）后继续出画，截图人眼复核
- **Acceptance Criteria Addressed**: AC-4, AC-8
- **Test Requirements**:
  - `programmatic` TR-26.1: 全部门禁全绿
  - `programmatic` TR-26.2: CENCDecrypt 代理会话存在且闭合（session_end 晚于最后一笔 decrypt 且计数一致，无 `inflight=1 snapshot=1`），fallback 仅网络类（无 parse/strip/variant 拒绝），0 cenc_decrypt_failed / 0 视频解码错误 / 0 decryption_key / 0 EGL_BAD
  - `programmatic` TR-26.3: 多帧 mean/std/diff 达阈值，双向 seek 后继续出画
- **Notes**: 已完成（2026-11-06，HEAD c6b7049 零代码改动，`git diff e634e7c..HEAD` 仅 progress/tasks 两个文档；重编 libduanju_core.so 15,706,832B 03:33 + release APK 32,306,129B，5 个必需 .so 齐全，install Success，冷启动 pid 18818，证据 gitignored 的 `build/verify/cenc/r23/`，持续 tag 抓取 `cenc.log` 54 行 + 最终 dump `logcat_final.log` 9,840 行）。
  - TR-26.1 门禁全绿：`gofmt -l`/`go vet ./...` 干净；`go test -race -count=1 ./...` ok 40.3s 无 race（core）；`flutter analyze` No issues；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 137/137；Kotlin `cleanTestDebugUnitTest testDebugUnitTest` BUILD SUCCESSFUL，8 tests/0 failures（XML 03:32 新鲜）。
  - TR-26.2 设备会话 03:34–03:51（约 17 分钟；详情页自动起播 ep100 → 选集格 ep91 起播 → 前拖 80% 触发 ep91→ep93 快速连播（ep94 疑被账号续看位置跳过）→ ep97 受控双向 seek → 自动连播至 ep100 → 重播走至终幕卡 → BACK+force-stop）：CENCDecrypt 合计 **16 ready / 21 decrypt / 16 session_end / 0 fallback**。脚本逐会话核对：**11 个在服会话 req 序列/计数平衡/end 不早于末笔 decrypt 全部 OK，0 个 `inflight=1 snapshot=1`**；5 个 `requests=0` 为下一集 preload 丢弃（1a4016/b2edf1/f7de/df58af/26fba8）。代表会话：925ae4（详情页自动 ep100，9440）3/28,320/17,311,530；077ba4（ep91，6565）3/19,695/16,899,033；2b90ef（ep92）2/11,140/9,034,698；ef676e（ep93）3（**用户 seek 触发 mid-mdat `3488102-3658208/273 samples`** req1+req3 各一 + 全量）/6,299/3,911,026；222fad（ep95，8242）1/8,242/3,428,594；e60627（ep96）2（**mid-mdat `4020897-4100886/212 samples`**+全量）/7,762/4,066,673；1104df（ep97）1/7,947/4,063,173；c84553（ep98）2（自然 tail `2926925-3064848/229 samples`+全量）/7,024/3,099,809；208bb7（ep99，total=6,492,535 历史截断易发文件）prepare 一次 ready、1/9,910/6,263,569；309fbf（ep100）2（tail `5843269-5912844/229`+全量）/9,669/5,840,085；273eee（ep100 重播）1/9,440/5,770,510。925ae4 末笔 decrypt 与 session_end 同毫秒（03:35:01.160，decrypt 行在前、同一 M 上等待 goroutine 被唤醒），顺序不违反 Issue 1 保证。
  - **本轮网络全程干净**：0 `cenc_decrypt_failed`、0 CENC fallback（全日志 20 处 "fallback" 字样均为系统 pid 668 RoleController/WindowManager 启动噪声）、0 `head_read:deadline`/`upstream_deadline`/`head_status`/`head_short_body`；0 parse/strip/variant 拒绝（`moov_or_mdat` 0）；0 `Error decoding video`、0 `decryption_key`/demuxer-lavf key、0 `EGL_BAD`/`Could not create EGL`/`Failed initializing any suitable GPU`、0 FATAL/SIGABRT/panic/`vo=gpu-next`；`c2.goldfish.hevc.decoder` 276 行活跃；BAD_INDEX 136 / discarded 96 为已知 reconfig 良性噪声。
  - `Error decoding audio` 973 条**严格集中在单个切集窗口 03:36:43.042–03:36:46.062**（293/293/293/94，~293/s，ep91 前拖 80% 触底快速连播 ep92/93 的 teardown 风暴，077ba4 end 03:36:42.962 与 2b90ef ready 03:36:43.669 之间）；窗口后约 15 分钟、含 ep97 双向受控 seek、ep98→ep100 及重播全部代理会话零新增，0 视频错误、截图无花屏——符合 AGENTS.md reconfig 良性噪声判据。
  - TR-26.3 像素：ep91 起播 p0–p4 **5/5 出画**（mean 81.86–104.03、std 25.95–54.95、diff 18.22–50.88、chg 30.89–87.59%，thumbX 106→208→233→259→284）；前拖/回拖组 k1（thumbX 480，109.22/56.09/86.39%）→k2/k3/k4（快速连播至 ep93，thumbX 50→136→166，k3 为夜间背影 legitimately dark mean 13.17/std 23.44 过阈且人眼复核正常）全部出画；ep97 u1/u2（thumb 311→333）与受控双向 seek s1–s4 **4/4**（前拖 thumbX 495→512≈85% 烛桌林昭京特写「从八品巡检」、回拖 145→168≈15%）；ep100 末帧暂停 w0（42.61/39.78 真实帧非黑）、重播 w2/w3（thumb 402→428）、终幕卡 w4/w5（mean 15.46/std 49.38，「第一季完·第二季即将上线·敬请关注」完整，实时弹幕「不换装吗」「太棒了还有」）。人眼复核 p0/k3/u2/s1/w0/w5 人物/字幕/弹幕清晰无花屏、音画同步。ep91/ep96 的 seek 直接产生代理 mid-mdat Range decrypt（273/212 samples，偏移与 Round 10–17 同型），ep97 seek 命中整文件解密后的播放器缓冲（与 Round 8/9/14 同机制），Range 随机访问另由 Go 单测（parseCENCRange/decryptRange 100% 覆盖）持续担保。
  - 结论：HEAD c6b7049 在全新会话重建包上回归通过，AC-1–AC-8 维持满足；spec 任务 1–26 + Issue 1 全部闭环，无遗留问题。

---

## [x] Task 27: Round 19 本地模拟器回归验证（全新会话复验 HEAD f626350）
- **Priority**: high
- **Depends On**: Task 26
- **Description**:
  - 全新会话对 HEAD f626350（相对 c6b7049 仅 docs 提交、零生产代码变更预期）做完整回归
  - 复跑全部质量门禁：`gofmt -l`、`go vet`、`go test -race -count=1 ./...`、`flutter analyze`、`flutter test`（137）、Kotlin `cleanTestDebugUnitTest testDebugUnitTest`
  - 重新编译 Go 核心 + release APK，安装到 emulator-5554（冷启动）
  - 播放红果剧集：CENCDecrypt ready/decrypt/session_end 日志，复核 session_end 闭合同序（Issue 1 修复持续有效）；统计 fallback / cenc_decrypt_failed / Error decoding / decryption_key / EGL_BAD
  - pixel_metrics 多帧出画 + seek（前拖/回拖）后继续出画，截图人眼复核
- **Acceptance Criteria Addressed**: AC-4, AC-8
- **Test Requirements**:
  - `programmatic` TR-27.1: 全部门禁全绿
  - `programmatic` TR-27.2: CENCDecrypt 代理会话存在且闭合（session_end 晚于最后一笔 decrypt 且计数一致，无 `inflight=1 snapshot=1`），fallback 仅网络类（无 parse/strip/variant 拒绝），0 cenc_decrypt_failed / 0 视频解码错误 / 0 decryption_key / 0 EGL_BAD
  - `programmatic` TR-27.3: 多帧 mean/std/diff 达阈值，双向 seek 后继续出画
- **Notes**: 已完成（2026-11-06，HEAD f626350 零代码改动，`git diff c6b7049..HEAD` 仅 progress/tasks 两个文档；重编 libduanju_core.so 15,706,832B 04:00 + release APK 32,306,141B，5 个必需 .so 齐全，install Success，冷启动 pid 20209，证据 gitignored 的 `build/verify/cenc/r24/`，持续全量抓取 `logcat_live.log` + 最终 dump `logcat_final.log` 9,498 行；审计脚本 audit.py 逐会话核对闭合）。
  - TR-27.1 门禁全绿：`gofmt -l`/`go vet ./...` 干净；`go test -race -count=1 ./...` ok 40.15s 无 race（core）；`flutter analyze` No issues；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 137/137；Kotlin `cleanTestDebugUnitTest testDebugUnitTest` BUILD SUCCESSFUL，8 tests/0 failures（XML 03:59 新鲜）。
  - TR-27.2 设备会话 04:01:11–04:16:15（约 15 分钟；详情页自动起播 ep100 → 选集格 ep91 起播 → 前拖 ~65% 触发 ep91→ep93 快速连播（ep94 被续看位置跳过，与 Round 18 同型）→ ep93 回拖 → ep95 受控双向 seek → 自动连播 ep96→ep100 → 终幕卡 → 手动重播 → BACK×2 + force-stop）：CENCDecrypt 合计 **16 ready / 22 decrypt / 16 session_end / 0 fallback**。audit.py 逐会话核对：**全部 16 个会话 req 序列/计数平衡/end 不早于末笔 decrypt 全部 OK，0 个 `inflight=1 snapshot=1`**；4 个 `requests=0` 为下一集 preload（58c2d0/890bb3/78b869/ef2d1e）。代表会话：2fa32a（详情页自动 ep100，9440）3/28,320/17,311,530；9f2836（ep91，6565）3/19,695/16,899,033；680d22（ep92）2/11,140/9,034,698；616638（ep93）3（**用户 seek 跨切集 mid-mdat `3488102-3658208/273 samples`** req1+req3 各一 + req2 全量）/6,299/3,911,026；3e0694（ep95，8242）1/8,242/3,428,594；bd447f（ep96）2（**mid-mdat `4020897-4100886/212 samples`**+全量）/7,762/4,066,673；b20397（ep97）1/7,947/4,063,173；2f4cee（ep98）2/7,024/3,099,809；34140d（ep99，total=6,492,535 历史截断易发文件）prepare 一次 ready、1/9,910/6,263,569；ep100 链 a42db4/62a98e 各 1/9,440/5,770,510；重播 0d603b 2/17,386/10,740,778（BACK 释放后闭合）。
  - **本轮网络全程干净**：0 `cenc_decrypt_failed`、0 CENC fallback（全日志 10 处 "fallback" 字样均为系统 pid 668 RoleController/WindowManager 启动噪声）、0 `head_read:deadline`/`upstream_deadline`/`head_status`/`head_short_body`；0 parse/strip/variant 拒绝（`moov_or_mdat` 0）；全程 0 `Error decoding video`、0 `decryption_key`/demuxer-lavf-o、0 `EGL_BAD`/`Could not create EGL`/`Failed initializing any suitable GPU`、0 FATAL/SIGABRT/panic/`vo=gpu-next`；`c2.goldfish.hevc.decoder` 279 行活跃；BAD_INDEX 135 / discarded 98 为已知 reconfig 良性噪声。
  - `Error decoding audio` 1233 条**严格集中在单个切集窗口 04:02:57–04:03:01**（293/293/293/293/61，~246–293/s，ep91 前拖触底快速连播 ep92/93 的 teardown 风暴）；窗口后约 13 分钟、含 ep95 双向受控 seek、ep96→ep100、终幕卡与重播全部代理会话零新增，0 视频错误、截图无花屏——符合 AGENTS.md reconfig 良性噪声判据。
  - TR-27.3 像素：ep91 起播 p0–p4 **5/5 出画**（mean 63.68–92.80、std 45.72–55.46、diff 26.49–69.21、chg 49.94–90.95%，thumbX 96→277→302→328→354）；前拖 k1 落 ep93 战术装具近景「诊金药钱都已有人付过了」（40.90/51.19/48.91/81.74%），回拖 k2 落 ep95 烛桌绿衫女（35.06/29.05/42.84/74.48%）；ep95 受控双向 seek s1（~80% 男主近景「我明白了」，33.63/32.94/33.83/69.71%，thumb 426）→s2（~15% 回到烛桌同场景，34.96/29.16/33.76/69.53%，thumb 175）**2/2**；ep100 u1 茶桌血迹场景（52.85/45.04/42.69/76.76%）；终幕卡 w1「第一季完·第二季即将上线·敬请关注」完整（mean 15.46/std 49.38/diff 53.40/chg 88.71%，实时弹幕「不换装吗」「[捂脸]看完一季，还有…太棒了还有」）；重播 w2/w3（65.35→52.89，thumb 51→154 推进）。人眼复核 p0/k1/k2/s1/s2/u1/w1 人物/字幕/弹幕清晰无花屏、音画同步。ep93/ep96 的 seek 直接产生代理 mid-mdat Range decrypt（273/212 samples，偏移与 Round 10–18 完全同型），ep95 集内 seek 命中 req1 整文件解密后的播放器缓冲（与 Round 8/9/14 同机制），Range 随机访问另由 Go 单测（parseCENCRange/decryptRange 100% 覆盖）持续担保。
  - 结论：HEAD f626350 在全新会话重建包上回归通过，AC-1–AC-8 维持满足；spec 任务 1–27 + Issue 1 全部闭环，无遗留问题。

---

## [x] Task 28: Round 20 本地模拟器回归验证（全新会话复验 HEAD 94ed75c）
- **Priority**: high
- **Depends On**: Task 27
- **Description**:
  - 全新会话对 HEAD 94ed75c（相对 f626350 仅 docs 提交、零生产代码变更预期）做完整回归
  - 复跑全部质量门禁：`gofmt -l`、`go vet`、`go test -race -count=1 ./...`、`flutter analyze`、`flutter test`（137）、Kotlin `cleanTestDebugUnitTest testDebugUnitTest`
  - 重新编译 Go 核心 + release APK，安装到 emulator-5554（冷启动）
  - 播放红果剧集：CENCDecrypt ready/decrypt/session_end 日志，复核 session_end 闭合同序（Issue 1 修复持续有效）；统计 fallback / cenc_decrypt_failed / Error decoding / decryption_key / EGL_BAD
  - pixel_metrics 多帧出画 + seek（前拖/回拖）后继续出画，截图人眼复核
- **Acceptance Criteria Addressed**: AC-4, AC-8
- **Test Requirements**:
  - `programmatic` TR-28.1: 全部门禁全绿
  - `programmatic` TR-28.2: CENCDecrypt 代理会话存在且闭合（session_end 晚于最后一笔 decrypt 且计数一致，无 `inflight=1 snapshot=1`），fallback 仅网络类（无 parse/strip/variant 拒绝），0 cenc_decrypt_failed / 0 视频解码错误 / 0 decryption_key / 0 EGL_BAD
  - `programmatic` TR-28.3: 多帧 mean/std/diff 达阈值，双向 seek 后继续出画
- **Notes**: 已完成（2026-11-06，HEAD 94ed75c 零代码改动，`git diff f626350..HEAD` 仅 progress/tasks 两个文档；重编 libduanju_core.so 15,706,832B 04:26 + release APK 32,306,125B，5 个必需 .so 齐全，install Success，冷启动 pid 21503，证据 gitignored 的 `build/verify/cenc/r25/`（持续 tag 抓取 `cenc.log` 47 行 + 全量 `logcat_live.log`/最终 dump `logcat_final.log` 11,352 行，audit.py 逐会话核对 req 序列/平衡/endAfterDec 全 OK）。
  - TR-28.1 门禁全绿：`gofmt -l`/`go vet ./...` 干净；`go test -race -count=1 ./...` ok 40.2s 无 race（core）；`flutter analyze` No issues；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 137/137；Kotlin `cleanTestDebugUnitTest testDebugUnitTest` BUILD SUCCESSFUL，8 tests/0 failures（XML 04:25 新鲜）。
  - TR-28.2 设备会话 04:27:20–04:44:33（约 17 分钟；详情页预开 ep100（ce9f6c 含 mid-range 942576-5912844/7946）→ 全屏重播 ep100（e578d5）→ 选集格起播 ep91 → 前拖 ~80%（命中整文件解密缓冲）播完跳过 ep92 连播 ep93 → ep93 回拖手势跨切集跳过 ep94 到 ep95 → ep95 受控双向 seek（前拖 ~80%、回拖 ~20%）→ 自动连播 ep96→ep100 → 终幕卡 → BACK 退出 force-stop）：CENCDecrypt 合计 **14 ready / 19 decrypt / 14 session_end / 0 fallback**。audit.py 逐会话核对：**全部 14 个会话 req 序列/计数平衡/end 不早于末笔 decrypt 全部 OK，0 个 `inflight=1 snapshot=1`**；4 个 `requests=0` 为下一集 preload（74ab=ep92、1d56=ep94、07c25=ep96、525f7b=ep98）。在服 10 会话：ce9f6c 2/17,386/10,740,778；e578d5 3/15,236/9,805,400；3de1f9（ep91，6565）2/13,130/11,266,022；9ab1（ep93）2/11,140/9,034,698；90fadb（ep95，8242）3/24,726/10,285,782；131cef（ep96）2（**切集重建 mid-mdat `4020897-4100886/212 samples`** + 全量）/7,762/4,066,673；3a2953（ep97）1/7,947/4,063,173；7423c8（ep98）2（**自然 tail `2926925-3064848/229 samples`** + 全量）/7,024/3,099,809；914f4d（ep99，total=6,492,535 历史截断易发文件）prepare 一次 ready、1/9,910/6,263,569；65ae74（ep100）1/9,440/5,770,510（BACK 退出后 04:44:33 闭合）。
  - **本轮网络全程干净**：0 `cenc_decrypt_failed`、App pid 0 CENC fallback（全日志 11 处 "fallback" 字样：10 条系统 pid 668 RoleController/WindowManager、1 条 pid 2002 WellbeingSettingsProvider TimeoutException，均非 App）、0 `head_read:deadline`/`upstream_deadline`/`head_status`/`head_short_body`；0 parse/strip/variant 拒绝（`moov_or_mdat` 0）；全程 0 `Error decoding video`、0 `decryption_key`/demuxer-lavf-o、0 `EGL_BAD`/`Could not create EGL`/`Failed initializing any suitable GPU`、0 FATAL/SIGABRT/panic/`vo=gpu-next`；`c2.goldfish.hevc.decoder` 241 行活跃；BAD_INDEX 118 / discarded 82 为已知 reconfig 良性噪声。
  - `Error decoding audio` 2886 条分布在**两个切集窗口**：04:31:24–28（1,345，ep91 前拖 80% 播完跳过 ep92 连播 ep93 teardown）与 04:32:42–47（1,541，ep93→ep95 跨切集/seek teardown，峰值 ~293/s）；两窗口外（含 ep95 双向受控 seek、ep96–ep100、终幕卡，约 12 分钟）**零新增**，0 视频错误、截图无花屏——符合 AGENTS.md reconfig 良性噪声判据。
  - TR-28.3 像素：ep100 预开 u0–u3 **4/4 出画**（mean 52.5–87.0、diff 40.9–58.8、chg 67–87%）；ep91 起播 p0–p4 **5/5 出画**（75.65/42.06 → 61.36/diff55.65/chg89.93% → 65.71 → 96.35 → 63.99，thumbX 49→117），前拖 ~80% 帧（战场「重伤的立刻扶上马」，thumbX≈838）出画；ep93 k3/k4（37.77/44.75、60.98/54.40 diff52.88）出画（k2 为切集过渡纯黑帧）；ep95 回拖 t2（37.04/44.00 diff53.92/chg80.75%「驿站房间·这边不能久留」）、前拖 s1（~80% 特写「靠你一把枪也未必顶得住」）、回拖 s3/s4（~20%「你放心」/「女眷我一个不动」）**4/4**；ep97 a3/a4（「村中上下待我有活命之恩」/烛桌「从八品巡检」）、ep99 a5（「我们抓到一个活口」）、ep100 a6（茶桌双人）、w1 全出画；终幕卡 w2「第一季完·第二季即将上线·敬请关注」完整（实时弹幕「不换装吗」「[捂脸]看完一季…太棒了还有」）。人眼复核 u3/k4/t2/s1/s3/s4/a3/a4/a5/a6/w2 人物/字幕/弹幕清晰无花屏、音画同步。本轮用户 seek 多命中整文件解密后的播放器缓冲（与 Round 8/9/14 同机制），Range 随机访问由切集重建 mid-mdat 212 samples、自然 tail 229 samples 及 Go 单测（parseCENCRange/decryptRange 100% 覆盖）持续担保。注：ep91 前拖截图 s1/s2 在后续 ep95 seek 采样时被同名覆盖，其像素数值与画面已在当轮工具输出/会话中留证。
  - 结论：HEAD 94ed75c 在全新会话重建包上回归通过，AC-1–AC-8 维持满足；spec 任务 1–28 + Issue 1 全部闭环，无遗留问题。
