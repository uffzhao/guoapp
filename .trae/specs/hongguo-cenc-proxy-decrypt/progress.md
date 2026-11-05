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
