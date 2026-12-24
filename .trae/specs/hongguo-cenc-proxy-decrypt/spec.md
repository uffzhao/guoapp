# 红果 CENC 视频代理解密播放 - Product Requirement Document

## Overview
- **Summary**: 将红果（hongguo）CENC-AES-CTR 加密视频的解密环节从「播放器 libmpv 通过 `decryption_key` 解密」改为「Go 本地代理（nativeStreamServer）在流式转发时解密，输出明文 MP4 给播放器」。播放器不再持有解密密钥，直接播放明文流。
- **Purpose**: 让解密逻辑收敛在 Go 原生核心侧，播放器侧无需感知加密；为后续跨平台播放一致性、密钥隔离、以及不依赖 libmpv `decryption_key` 行为铺路。
- **Target Users**: 红果鉴 App 的在线播放用户（红果短剧源）。

## Goals
- 红果 CENC 加密视频由 Go 本地代理流式解密，向播放器输出明文 MP4。
- 支持在线拖动（HTTP Range 请求），解密按 sample 独立进行，可随机访问。
- 不改变非红果源（HLS-AES-128、明文 MP4 等）的现有播放链路。
- 下载链路（FFmpeg `-decryption_key`）保持不变，本次只改在线播放。

## Non-Goals (Out of Scope)
- 不改下载解密流程（仍由 FFmpeg `-decryption_key` 处理）。
- 不实现 CENC subsample 加密（实测红果为 full-sample encryption，`senc flags=0x0`）；如遇到 subsample 加密则回退到原 `decryption_key` 路径。
- 不处理 moov 在文件末尾的 MP4（红果 CDN 视频实测 moov 在前）。
- 不改动红果以外的站源解析逻辑。
- 不引入外部 MP4 解析库，使用 Go 标准库自行解析所需 box。

## Background & Context
### 现状
- 红果视频为单文件 MP4（`ftyp → moov → mdat`，非 fMP4 分片），CENC-AES-CTR 加密。
- `provider_hongguo_native_media.go` / `provider_hongguo_playback.go` 解析出 16 字节 `CENCKey`，经 `app_playback_routes.go` 以 hex 写入 `nativePlan.Key`，Dart 侧 `playback_session.dart` 通过 `demuxer-lavf-o=decryption_key=<hex>` 传给 libmpv，由 libmpv 内部解密。
- 本地代理 `app_stream.go` 当前对 MP4 仅做字节透传（不解密）。

### 实测加密特征（2026-11-05 抓样本验证）
- 容器：单文件 MP4，`moov` 在前、`mdat` 在后，无 `moof`。
- `senc` box：`version=0, flags=0x0` → per-sample IV 8 字节，**full-sample encryption**（无 subsample）。
- 无 `tenc` box，加密元数据在 `senc` + `saio`/`saiz`。
- `sgpd`/`sbgp` 存在（Sample Group，描述加密方案）。
- 解密：AES-CTR，IV 左补 8 字节 0 凑 16 字节 counter；CTR 不改变 sample 大小，故 `stco` 偏移无需修改。

## Functional Requirements
- **FR-1**: 当 `providerMedia.CENCKey` 非空且媒体为 MP4 时，本地代理在 `nativeOpen` 时记录该密钥，并标记该会话走 CENC 代理解密路径。
- **FR-2**: 代理首次访问会话时，拉取文件开头的 `moov`，解析出每个 track 的 sample 表（`stco` 偏移 + `stsz` 大小 + `senc` IV）。
- **FR-3**: 播放器请求 `moov` 区间时，代理返回**剥离加密 box**（`senc`、`saio`、`saiz`、`sgpd`、`sbgp`、`stsd` 内的 `sinf`）后的明文 moov。
- **FR-4**: 播放器请求 `mdat` 区间（含 HTTP Range）时，代理按 sample 边界解密重叠的 sample（AES-CTR，per-sample IV），返回对应明文字节；支持任意 Range 随机访问。
- **FR-5**: Dart 侧对走代理解密的会话不再向 libmpv 传 `decryption_key`（`plan.Key` 留空或新增标志位）。
- **FR-6**: 非 CENC 媒体（HLSKey、明文 MP4、无密钥）保持原有透传/重写行为不变。
- **FR-7**: 如遇到不支持的 CENC 变体（subsample 加密、moov 在后、解析失败），回退到原 `decryption_key` 路径，保证播放不中断。

## Non-Functional Requirements
- **NFR-1 (性能)**: 解密在 sample 级流式进行，不缓存整个文件到内存；单次 Range 响应延迟 ≤ 上游 RTT + 解密耗时（AES-CTR 软件解密，单集 1080p 可实时）。
- **NFR-2 (正确性)**: 解密后的明文流可被标准播放器（ffprobe/libmpv）无密钥解码，音视频同步正常。
- **NFR-3 (兼容性)**: 模拟器（emulator-5554）与真机均可正常播放红果视频。
- **NFR-4 (可观测)**: 新增日志 tag（如 `CENCDecrypt`）记录解析/解密关键事件，便于排障。
- **NFR-5 (测试)**: Go 单测覆盖 MP4 box 解析、sample 索引构建、CTR 解密正确性；端到端用 FFmpeg 生成的 CENC MP4 验证代理输出可被无密钥解码。

## Constraints
- **Technical**: Go 1.27、Flutter 3.47.9、libmpv（media_kit）。仅用 Go 标准库 `crypto/aes` + `crypto/cipher`，不引入第三方 MP4 库。
- **Business**: 必须保持红果在线播放可用；改动仅限在线播放链路，不影响下载。
- **Dependencies**: 红果 CDN 支持 HTTP Range（实测支持）。

## Assumptions
- 红果 CENC 视频均为 full-sample encryption（`senc flags=0x0`），无 subsample。
- 红果 MP4 的 `moov` 在文件开头（faststart）。
- 红果视频 `senc version=0`（8 字节 per-sample IV）。
- 上游 CDN 支持 Range 请求。

## Acceptance Criteria

### AC-1: 代理解密输出可被无密钥播放器解码
- **Given**: 一个 CENC-AES-CTR 加密的 MP4（FFmpeg `-encryption_scheme cenc-aes-ctr` 生成）和对应 16 字节密钥
- **When**: 通过本地代理（携带 CENCKey）请求该 MP4，输出写入临时文件
- **Then**: `ffprobe`/`ffmpeg -i <输出> -f null -` 无需 `-decryption_key` 即可解码，无报错
- **Verification**: `programmatic`

### AC-2: 支持 Range 随机访问
- **Given**: 已建立 CENC 解密会话
- **When**: 发起 `Range: bytes=N-M` 请求落在 mdat 区间
- **Then**: 返回 206，Content-Range 正确，解密后的明文字节与整文件解密后对应区间字节完全一致
- **Verification**: `programmatic`

### AC-3: moov 剥离加密 box
- **Given**: CENC 加密 MP4 的 moov 含 senc/saio/saiz/sgpd/sbgp
- **When**: 通过代理请求 moov 区间
- **Then**: 返回的 moov 中不含 senc/saio/saiz/sgpd/sbgp，stsd 中不含 sinf，其余 box（mvhd/tkhd/stts/stco/stsz 等）保持不变
- **Verification**: `programmatic`

### AC-4: 红果真机播放出画且走代理解密
- **Given**: 红果剧集在线播放
- **When**: 启动播放
- **Then**: 画面正常出画，logcat 中 `CENCDecrypt` 标签出现 moov 解析成功/解密计数，libmpv 未收到 `decryption_key`
- **Verification**: `programmatic`

### AC-5: 非红果源不受影响
- **Given**: HLS-AES-128 加密视频或明文 MP4
- **When**: 播放
- **Then**: 走原有链路（HLSKey 注入 / 明文透传），行为与改动前一致
- **Verification**: `programmatic`

### AC-6: 不支持的 CENC 变体回退
- **Given**: 遇到 subsample 加密或 moov 在后的 MP4
- **When**: 代理解析发现不支持
- **Then**: 回退到原 `decryption_key` 路径（Dart 传 key 给 libmpv），播放不中断
- **Verification**: `programmatic`

### AC-7: 下载链路不变
- **Given**: 红果剧集下载
- **When**: 下载并转换
- **Then**: 仍由 FFmpeg `-decryption_key` 解密，输出明文 MP4，与改动前一致
- **Verification**: `programmatic`

### AC-8: 质量门禁全绿
- **Given**: 改动完成
- **When**: 运行 `flutter analyze`、`flutter test`、`go test ./...`、Kotlin 单测
- **Then**: 全部通过，无新增 warning/error
- **Verification**: `programmatic`

## Open Questions
- [ ] 红果是否存在 moov 在后的视频？（实测样本 moov 在前，暂按假设处理，遇到再回退）
- [ ] 是否需要同时支持 CENC version=1（16 字节 IV）？（实测为 version=0，暂不实现，遇到回退）
- [ ] Dart 侧如何判断「代理已解密」？方案：`nativePlan.Key` 留空即表示代理解密，或新增字段。推荐留空（最简单）。

## Critical Files for Implementation
- `native/core/app_stream.go` — 本地代理，核心改动点：注入 CENC 解密、moov 剥离、mdat Range 解密
- `native/core/provider_hongguo_native_media.go` — 红果媒体解析，设置 CENCKey（已存在，确认入口）
- `native/core/app_playback_routes.go` — `nativeOpenPlayback`，决定是否传 key 给 Dart
- `native/core/provider_media.go` — `providerMedia` 结构（CENCKey 字段）
- `lib/playback_session.dart` — 移除/条件化 `decryption_key` 注入
- `lib/models.dart` — `nativePlan` / `PlaybackPlan` 的 key 字段语义
