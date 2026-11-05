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
