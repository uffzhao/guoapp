# 红果 CENC 代理解密 iOS 编译链与真机验证 - Product Requirement Document

## Overview
- **Summary**: 在已通过 20 轮 Android 模拟器回归的 hongguo-cenc-proxy-decrypt 能力基础上，完成 iOS 端编译链验证（Go c-archive → DuanjuCore.xcframework → Flutter release 构建）并在通过 USB 连接的 iPhone 真机上完成端到端播放验证，确认 CENC 本地代理解密方案在 iOS 端同样生效。
- **Purpose**: 当前 CENC 代理解密的全部证据（20 轮 Ralph Loop）仅覆盖 Android 模拟器；代码层虽为跨端设计（纯 Go net/http + crypto/aes，平台隔离仅 cencPlatformLog），但从未在 iOS 上实际构建和运行。需要消除"代码支持、验证空白"的风险，并补齐 iOS 取证通道。
- **Target Users**: 开发者（赵腾飞）及后续维护该跨端播放链路的工程师。

## Goals
- 证明 iOS 编译链完整可用：`scripts/build_ios.py` 能从 Go 源码编出 arm64 真机 xcframework 并产出可安装的 release 包。
- 在已连接真机（ChaoZhang的iPhone，iPhone 14，iOS 27.0.1，UDID 00008110-001A40DA01D9401E）上安装、启动并播放红果 CENC 加密剧集（基线 ep100）。
- 在 iOS 上取得与 Android 同口径的 CENC 证据：ready 基线值、decrypt 请求序列与 samples/bytes 平衡、0 fallback、0 cenc_decrypt_failed。
- 验证 iOS 真机起播、双向 seek（Range/206 按需解密）、自动连播出画正常，音画同步无花屏。
- 补齐 iOS 平台的 CENC 日志出口（当前非 Android 平台 cencPlatformLog 为空操作）。

## Non-Goals (Out of Scope)
- 不改动 CENC 解密业务逻辑（MP4 box 解析、AES-CTR、Range 映射、prepare 重试均已冻结）。
- 不做 App Store 上架审核合规处理（版权抓取/解密类应用的审核风险另行评估）。
- 不做 iPad 适配专项验证、不做 iOS 后台恢复/挂起行为专项测试。
- 不做 iOS 性能基准（功耗、首帧耗时与 Android 的横向对比）。
- 不重复 Android 侧 20 轮全量回归；Android 仅受构建标签隔离保护，靠既有自动化门禁担保。
- 不改动下载链路（FFmpeg -decryption_key）与 HLS/其他站源逻辑。

## Background & Context
- 架构：Go 核心（native/core）在本机起 HTTP 代理（127.0.0.1 随机端口），预先拉取 MP4 头、解析 senc/stco/stsz/stsc 索引、剥离 moov 加密 box；播放器（libmpv via media_kit）只拿到明文 MP4 HTTP 流，无 decryption_key；mdat 请求按 Range 逐 sample 做 AES-CTR 解密透传。
- 跨端接线已存在：
  - scripts/build_ios.py 以 GOOS=ios、-buildmode=c-archive 编 iphoneos arm64（target arm64-apple-ios15.1），合成 ios/DuanjuCore/DuanjuCore.xcframework；Podfile 以本地 pod 引用。
  - ios/Runner/Info.plist 已含 NSAllowsArbitraryLoads + NSAllowsLocalNetworking，loopback 代理在 ATS 下合法。
  - 平台隔离点仅 native/core/cenc_log_android.go（logcat）与 cenc_log_other.go（//go:build !android，空操作）。
  - iOS 播放器走默认 vo=gpu；mediacodec_embed 仅 Android 模拟器注入，与解密正交。
- 勘察事实（2026-11-06）：
  - 设备：xcrun devicectl 显示 iPhone14,7 / iOS 27.0.1 connected；flutter devices 可见。
  - 签名：钥匙串含 "Apple Development: Tengfei Zhao (NY3H32GXUU)"；pbxproj 为 Automatic 签名但未写 DEVELOPMENT_TEAM。
  - 工具链：Xcode 27.2、Go 1.27.0、CocoaPods 已装、Flutter 3.47.9（~/flutter/bin）；无 libimobiledevice/ios-deploy。
  - ios/DuanjuCore/DuanjuCore.xcframework 当前不存在（未被 gitignore，是尚未构建），必须先跑核心构建，否则 pod install/编译失败。
  - 取证：Go 诊断 JSONL 落于 getApplicationSupportDirectory()/logs/app.log（iOS 容器内 Library/Application Support），含 cenc_decrypt_ready / cenc_fallback / cenc_decrypt_failed 事件；App 内"我的→设置→诊断"可读。但每笔 decrypt 与 session_end 汇总仅经 cencPlatformLog 输出，iOS 上为空操作，无法做 samples/bytes 平衡审计。
  - 稳定基线（ep100 ready）：tracks=2 samples=9440 header_out=142334 mdat_orig=218182 total=5988692；输出文件 totalOut=5912844。

## Functional Requirements
- **FR-1**: iOS 真机 Go 核心编译通过，产出含 arm64 iphoneos slice 的 DuanjuCore.xcframework 且 CGo 导出符号完整。
- **FR-2**: Flutter iOS release 构建通过并产出 Runner.app / unsigned IPA，校验含 Runner 可执行文件与 _DuanjuRequest/_DuanjuFree FFI 符号（build_ios.py 既有校验）。
- **FR-3**: 使用本机 Apple Development 证书完成自动签名，在连接的 iPhone 14（iOS 27.0.1）上安装并冷启动 App 成功。
- **FR-3a**: 非 Android 平台 cencPlatformLog 改为输出到 stderr（带 CENCDecrypt 前缀），使 iOS 设备 syslog（flutter logs / Console.app）可见 ready/decrypt/session_end 全量事件；Android 行为零变化。
- **FR-4**: iOS 真机播放 ep100 时代理 ready 事件出现，tracks=2、samples=9440、total=5988692 与 Android 基线一致。
- **FR-5**: iOS 真机播放期间 0 cenc_decrypt_failed、0 CENC fallback；所有在服会话 requests 序列正常、samples/bytes 累计平衡，session_end 不早于最后一笔 decrypt。
- **FR-6**: iOS 真机进度条 seek 产生 mid-mdat 或 tail Range 请求并正常出画（若命中整文件缓冲则记录，由自然 tail Range 与 Go 单测担保，口径同 Android 轮次）。
- **FR-7**: iOS 真机起播、连播、seek 画面清晰无花屏、音画同步、弹幕与进度正常（人眼复核 + 截图留证）。

## Non-Functional Requirements
- **NFR-1**: iOS 新增的日志改动不得影响 Android 既有行为；通过构建标签隔离，go test -race 全绿。
- **NFR-2**: 日志输出不得包含上游 URL 明文以外的敏感信息（密钥不落日志，沿用既有 redact 与"不打印 key"纪律；本次仅输出既有格式的会话/计数信息）。
- **NFR-3**: 整个流程可重复：从干净 xcframework 到真机安装的命令序列写入 AGENTS.md，后续轮次可直接复用。
- **NFR-4**: 验证过程不修改任何 CENC 解密生产逻辑；如 iOS 暴露真实缺陷，单独记录 Issue 而非在验证轮中夹带改动。

## Constraints
- **Technical**: macOS + Xcode 27.2；Go 1.27.0（build_ios.py 要求 1.24.1+）；Flutter 3.47.9；iOS 部署目标 15.1；仅 arm64 真机 slice 为必需（模拟器 slice 可选）。
- **Business**: 使用现有个人开发证书签名；真机需开启开发者模式并信任证书；不涉及付费 Apple Developer 计划能力。
- **Dependencies**: 红果 CDN 网络可达（同 Android 验证窗口口径，网络劣化记为环境因素而非代码缺陷）；libimobiledevice 如需截图可经 brew 安装（非必需）。
- **设备约束**: 当前连接真机显示名为"ChaoZhang的iPhone"（非本机主常用名），UDID 00008110-001A40DA01D9401E，安装前需确认设备已解锁、已信任此电脑。

## Assumptions
- 自动签名用 NY3H32GXUU team 可为此设备完成 provisioning（Xcode -allowProvisioningDeviceRegistration 或 Xcode 首次登录已就绪）。
- iOS 27.0.1 对 deployment target 15.1 的 Go c-archive 与现有 media_kit/libmpv pod 兼容（无源码级 API 废弃阻断）。
- Go ios/c-archive 下 net/http 本机 TCP 监听 127.0.0.1 与 crypto/aes CTR 行为与 Android/linux 一致（Go 标准库同实现）。
- App 内诊断页可读取 logs/app.log；如需容器外取文件，可用 Xcode → Devices and Simulators → Download Container。
- stderr（fd 2）输出可被 flutter logs / Console.app 捕获（iOS 传统行为；若不可见则降级为仅 JSONL 事件 + 播放表现取证，并在 progress 记录）。

## Acceptance Criteria

### AC-1: iOS Go 核心编译链通过
- **Given**: 干净的 native/build 与 ios/DuanjuCore/DuanjuCore.xcframework
- **When**: 执行 python3 scripts/build_ios.py --core-only
- **Then**: 生成含 iphoneos arm64 slice 的 DuanjuCore.xcframework（lipo/xcframework 结构校验通过），无编译错误
- **Verification**: `programmatic`

### AC-2: iOS release 包构建通过
- **Given**: xcframework 已生成、pod install 成功
- **When**: 执行 python3 scripts/build_ios.py（默认无签名 IPA 流程）
- **Then**: flutter build ios --release 成功，产出 unsigned IPA，脚本校验 Runner 可执行、arm64 架构、_DuanjuRequest/_DuanjuFree 符号存在、无 embedded.mobileprovision
- **Verification**: `programmatic`

### AC-3: 质量门禁保持全绿
- **Given**: iOS 取证改动（cenc_log_other.go）已完成
- **When**: 运行 gofmt/go vet/go test -race、flutter analyze、flutter test（DISABLE_REMOTE_IMAGES）
- **Then**: 全部通过，无新增告警；Android 构建标签分支行为不变
- **Verification**: `programmatic`

### AC-4: 真机安装与冷启动成功
- **Given**: iPhone 14（iOS 27.0.1）已连接、解锁、信任此电脑、开发者模式开启
- **When**: 用 NY3H32GXUU 自动签名安装并启动 App
- **Then**: App 在真机前台启动到发现页无崩溃；devicectl/flutter 可确认进程存活
- **Verification**: `programmatic`

### AC-5: iOS 真机 CENC 会话 ready 且基线一致
- **Given**: App 在真机运行，进入《持械入宋：第一季》第 100 集
- **When**: 触发播放并完成 prepare
- **Then**: 设备日志/JSONL 出现 ready 事件，tracks=2 samples=9440 header_out=142334 mdat_orig=218182 total=5988692
- **Verification**: `programmatic`

### AC-6: iOS 真机解密会话平衡且零失败
- **Given**: ep100 在真机播放（含至少一次 seek/进度观察，覆盖自然连播或 tail Range）
- **When**: 汇总一次完整播放会话的 ready/decrypt/session_end
- **Then**: 0 cenc_decrypt_failed、0 CENC fallback；decrypt 请求 samples/bytes 累计与 session_end 严格平衡，session_end 不早于最后一笔 decrypt；请求 Range 末偏移与 totalOut=5912844 自洽
- **Verification**: `programmatic`
- **Notes**: 审计脚本复用 Android 口径（正则改为匹配 syslog 文本中 CENCDecrypt 前缀）；若 stderr 通道在 iOS 不可见，则以 JSONL 的 ready/fail/fallback 事件 + 播放表现作为降级证据并明确标注。

### AC-7: iOS 真机播放与 seek 出画正常
- **Given**: ep100 在真机播放
- **When**: 起播观察 ≥30 秒、执行至少一次前拖与一次回拖 seek、等待自动连播或 tail Range
- **Then**: 画面连续清晰无花屏/绿屏、音画同步、弹幕与进度条正常、seek 后秒级恢复出画
- **Verification**: `human-judgment`
- **Notes**: 截图留证（工具链可用时 idevicescreenshot，否则手动截图）；真机分辨率与模拟器不同，不套用像素坐标，像素脚本仅作可选辅助。

### AC-8: 流程文档化并提交
- **Given**: iOS 验证完成
- **When**: 更新 AGENTS.md 与 spec progress.md/tasks.md
- **Then**: 记录完整命令序列、签名要点、取证通道（syslog + JSONL + 容器下载）、设备信息与遗留问题；工作树仅含文档与必要的日志通道改动，提交信息规范
- **Verification**: `human-judgment`

## Open Questions
- [ ] 自动签名能否直接为此设备注册 provisioning（证书为个人 Apple Development）？若失败需用户在 Xcode 手动选 Team 或提供导出证书。
- [ ] iOS 27.0.1 上 stderr(fd2) 是否仍被 idevicesyslog/flutter logs 完整捕获？若不可见，是否接受 JSONL 降级取证，还是改为 cgo NSLog/os_log 实现？
- [ ] 真机截图自动化工具选型：devicectl 是否支持截图（实现阶段先探测），否则是否允许 brew install libimobiledevice。
- [ ] iOS 上 libmpv 默认 vo=gpu 在此设备（iPhone 14）能否正常硬解 HEVC（预期可以，因这是标准真机路径而非模拟器 EGL 问题）。

## Critical Files for Implementation
- `native/core/cenc_log_other.go` — 非 Android 平台 CENC 日志出口（当前空操作），iOS 取证通道的唯一生产改动点。
- `scripts/build_ios.py` — Go c-archive → xcframework → Flutter iOS release/IPA 的构建与产物校验入口。
- `ios/Runner.xcodeproj/project.pbxproj` — 自动签名 Team 配置（DEVELOPMENT_TEAM=NY3H32GXUU，预计仅实现阶段本地配置，不提交）。
- `ios/Runner/Info.plist` — ATS loopback 配置已就绪，验证时复核，不需改动。
- `native/core/app_stream.go` — 代理解密主链路（nativePrepareCENC/nativeServe），验证对象，预期零改动。
- `AGENTS.md` — 追加 iOS 构建、签名、真机取证操作章节。
- `.trae/specs/hongguo-cenc-proxy-decrypt/spec.md` — 既有 AC-1–AC-8 与基线值来源，本轮证据与之对照。
