# 红果鉴 模拟器视频黑屏根因定位与跨端修复 - Product Requirement Document

## Overview
- **Summary**: 定位「红果鉴」App 在本机 Android 模拟器上播放视频时画面纯黑、但在真机上播放正常的根因，并实施最小范围的修复，使**本地模拟器**也能正常显示视频画面，同时保证**已连接的真机**播放与硬解能力不回退；最终在这两类指定设备上完成对照验证。
- **Purpose**: 已完成 20 轮模拟器端到端验证，播放进度、弹幕、音频、HEVC 解码器日志都证明“播放确实在进行”，唯独视频画面黑屏，此前只能以间接信号判定成功。需要把“能听到/能解码但看不到”的状态变成“模拟器上也能真正看到画面”，并给出可复用、可解释的根因结论与处置方案。
- **Target Users**: 开发者本人（本地模拟器调试）及后续在模拟器/虚拟设备上使用本应用的开发者。

## Goals
- 给出经日志与受控实验证实的黑屏根因结论（定位到具体环节，而非停留在“模拟器兼容性差”）。
- 通过“模拟器 GPU 模式 × libmpv 硬解模式”的对照实验，确定能让模拟器出画的最小处置（优先零代码的环境方案，其次模拟器专用的应用内回退）。
- 在本地模拟器（`Medium_Phone_API_36.1`，arm64-v8a）上播放时，视频区域出现**随时间变化的真实画面**（非纯黑、非静态）。
- 修复严格限定在“Android 模拟器”场景；真机默认仍走硬件解码，画面、性能、画质不回退。
- 在当前连接电脑的真机（HUAWEI BAL-AL00 / Adreno 660）上回归确认播放与硬解均正常。

## Non-Goals (Out of Scope)
- 不修改 Go 原生核心（`native/core`）、本地播放代理、站源解析或网络链路。
- 不改动 iOS / macOS / Windows 端播放器行为。
- 不尝试向上游 goldfish / gfxstream / libmpv / media_kit 提交修复，也不替换播放器框架。
- 不关闭真机硬件解码、不改变真机默认渲染路径。
- 不新增模拟器系统镜像、不做正式签名、不重构播放器结构；尽量不引入新依赖。
- 不处理与本问题无关的音频 `pcm_writei I/O error` 告警（模拟器虚拟音频噪声，不影响出画结论）。

## Background & Context

### 播放渲染链路（Android）
1. Dart `PlaybackLoader` 经 Go 核心拿到本地代理地址（`http://127.0.0.1:<port>/...`）。
2. media_kit/libmpv 打开该地址；[playback_session.dart:430-466](file:///Users/bytedance/Documents/Trae-CN/temp_20261104_01/guoapp/lib/playback_session.dart#L430-L466) 的 `_configure()` 配置解码，Android 默认 `televisionDecoder=optimized` → `hwdec=auto-safe`。
3. media_kit_video 的 `VideoOutputManager` 创建一个由 `SurfaceTexture` 支撑的 Android `Surface`（注册为 Flutter 外部纹理），通过 `wid` 交给 libmpv；libmpv 以 `vo=gpu` 在该 Surface 上建 EGL 上下文/窗口面并上屏，Flutter 用 `Texture` widget 合成。
4. 相关版本：`media_kit 1.2.6`、`media_kit_video 2.0.1`、`media_kit_libs_video ^1.0.7`。

### 已有日志证据（`build/verify/r20_logcat_play.txt` 等归档）
- 解码器为模拟器软解：`c2.goldfish.hevc.decoder`（`video/hevc` → `video/raw`，加载 `goldfish_hevcdec.so`），8-bit、BT.709（`color.matrix=1/primaries=1/transfer=3`），非 HDR/10-bit。
- 媒体面正常建立：`VideoOutputManager.setSurfaceSize ... 1080 1920`、`VideoOutput: onSurfaceAvailable`、`flutter: VideoOutput.Resize ... wid: 15398`。
- 解码输出异常：反复 `CCodecBufferChannel: MediaCodec discarded an unknown buffer`，随后 `GoldfishComponentStore ... unloading dll`（解码组件被拆除）。
- GPU 仿真层报错：渲染线程上 `GFXSTREAM [egl.cpp(1722)] error 0x3004 (EGL_BAD_ATTRIBUTE)`（日志中共 68 次），并伴随 `EGL_SWAP_BEHAVIOR_PRESERVED`。
- 与此同时：播放进度推进、弹幕滚动、音频 `pcmWrite` 持续、Flutter UI 正常渲染。

### 根因结论（待实现阶段用受控矩阵最终确认）
黑屏被隔离在**视频帧的 GPU/Surface 互操作环节**：模拟器虚拟 GPU 使用 **gfxstream**（AVD `hw.gpu.mode=auto`，arm64 镜像走宿主机 GPU 仿真），视频解码为 **goldfish 软件解码器**。在默认 `hwdec=auto-safe` 的 MediaCodec 表面互操作路径下，解码输出帧无法被正确导入 libmpv 的 EGL/外部纹理（“discarded unknown buffer” + 组件卸载），gfxstream 又拒绝了某次 EGL 属性调用（`EGL_BAD_ATTRIBUTE`），导致外部纹理始终拿不到有效帧 → 视频区域纯黑；而解码时钟、音频、Flutter 界面不依赖该互操作，故一切照常。真机 Adreno 660 的 EGL 与 MediaCodec Surface 互操作完整，故同一份代码出画正常。这是**模拟器虚拟 GPU/软解与 libmpv 渲染互操作的兼容问题**，不是网络、解码逻辑或应用业务缺陷。

### 两个相互独立、可分别验证的处置杠杆
- 杠杆 A（零代码，仅启动参数）：模拟器 GPU 模式 `-gpu host | angle_indirect | swiftshader_indirect`。
- 杠杆 B（应用内解码回退）：`hwdec` 由默认 `auto-safe` 改为已存在的 `mediacodec-copy`（设置中“硬解（兼容）”）或 `no`（“软解（兼容）”），`-copy`/软解走 CPU 可读帧，规避直接 Surface 导入。

### 可复用的既有设施
- `duanju/device` MethodChannel 的 `deviceInfo` 当前返回 `{television, version}`（[MainActivity.kt:298-301](file:///Users/bytedance/Documents/Trae-CN/temp_20261104_01/guoapp/android/app/src/main/kotlin/com/duanju/duanju_app/MainActivity.kt#L298-L301)），可扩展 `emulator` 标记（用 `Build.FINGERPRINT/HARDWARE/PRODUCT/BOARD/MANUFACTURER/BRAND` 启发式判定）。
- [app_device.dart](file:///Users/bytedance/Documents/Trae-CN/temp_20261104_01/guoapp/lib/app_device.dart) 的 `AppDevice.detect()` 与模型可增加 `emulator` 字段。
- 已存在三档解码偏好（[playback_preferences.dart:3](file:///Users/bytedance/Documents/Trae-CN/temp_20261104_01/guoapp/lib/playback_preferences.dart#L3) 与设置页 [settings_sections.dart:50-52](file:///Users/bytedance/Documents/Trae-CN/temp_20261104_01/guoapp/lib/ui/settings/settings_sections.dart#L50-L52)），用户可手动选软解。
- 已有“兼容渲染”开关先例（`duanju_rendering` 偏好 + `--enable-impeller=false` + 重启），可作为模拟器回退/用户覆盖的交互范式。

## Functional Requirements
- **FR-1**: 在本地模拟器上以可复现方式复现黑屏基线，并保存截图与 logcat 证据。
- **FR-2**: 执行 GPU 模式（auto/host/angle/swiftshader）× `hwdec`（auto-safe/mediacodec-copy/no）对照实验，记录“是否出画 / EGL 报错 / 解码器是否被拆 / 出画帧率”，形成结论表，唯一定位失效环节。
- **FR-3**: 若某模拟器 `-gpu` 模式在默认硬解下即可出画，沉淀为推荐启动命令（脚本或 AGENTS.md 文档），优先不改应用代码。
- **FR-4**: 若仅环境方案不足，应用需在 Android 上识别“运行于模拟器”，并在播放配置时对模拟器采用经实验验证可出画的解码回退（`no` 或 `mediacodec-copy`）。
- **FR-5**: 模拟器回退仅在“用户未手动选择解码器”时作为默认生效；用户在设置中的显式选择始终优先，且可被覆盖/关闭。
- **FR-6**: 真机（非模拟器）即使安装同一构建，仍解析为 `hwdec=auto-safe` 硬解路径，行为与当前完全一致。
- **FR-7**: 在本地模拟器与已连接真机两端分别播放同一剧集，视频画面可见且随时间变化、进度推进。

## Non-Functional Requirements
- **NFR-1（最小改动）**: 代码改动限定于 Android 模拟器检测与播放配置分支；不新增播放框架依赖，不改公共播放 API 签名。
- **NFR-2（零真机回退）**: 真机默认硬解、首帧时间、播放流畅度、画质不因本改动下降；改动必须由“模拟器标记”门控。
- **NFR-3（可观测验证）**: 出画判定采用客观像素指标（视频区域亮度/方差、相邻帧差异），辅以截图人眼复核，不再仅靠进度/弹幕间接推断。
- **NFR-4（可维护）**: 根因、模拟器推荐 GPU 启动参数、解码回退原因写入 AGENTS.md，便于后续开发者复现。
- **NFR-5（临时插桩可回收）**: 为诊断临时打开的 mpv 详细日志/开关在收尾时还原，不污染发布配置。

## Constraints
- **Technical**: Flutter 3.479/Dart、media_kit 1.2.6 + media_kit_video 2.0.1（libmpv `vo=gpu` 的 Surface/EGL 互操作）；AVD `Medium_Phone_API_36.1`（android-36.1 playstore arm64-v8a，`hw.gpu.enabled=yes`、`hw.gpu.mode=auto`）；真机 HUAWEI BAL-AL00（Adreno 660，OpenGL ES 3.2）。
- **Business**: 红果站源可用性依赖第三方站点与网络；如验证时源不可达，改用本地缓存/其他可播放源，只验证“出画链路”。
- **Dependencies**: 本机 Android Emulator、USB 连接的真机、宿主机 GPU 驱动（决定 `-gpu host/angle` 可用性）。
- **设备口径（用户指定）**: 模拟器一律使用本机模拟器，真机一律使用当前通过 USB 连接电脑的手机，不使用云真机或其他设备替代。

## Assumptions
- 本机可用的模拟器即 `Medium_Phone_API_36.1`（当前处于关机状态，实现阶段需要时再冷启动）。
- 三种 `-gpu` 模式至少其一可在本机启动；Apple Silicon 上 `host/angle/swiftshader` 的实际可用性以实验为准。
- 真机在验证期间保持 USB 调试连接且型号稳定（当前 `TVG0222711002476`/BAL-AL00；早前会话曾出现 GRL-AL10，以实际 `adb devices` 为准）。
- 软件解码在模拟器短剧中低分辨率（720p 及以下）下可达到基本可看帧率；若 720p 软解卡顿，则以 `mediacodec-copy` 或更低清晰度作为模拟器回退。
- 现有 `flutter build apk`（先 `build_native.py`）链路与 Gradle 缓存可复用。

## Acceptance Criteria

### AC-1: 黑屏根因被证据锁定并文档化
- **Given**: 模拟器在默认配置下播放出现黑屏
- **When**: 收集 logcat（含 mpv/媒体/EGL 详细日志）并完成 GPU×hwdec 对照实验
- **Then**: 产出根因结论与实验表，明确失效发生在“goldfish 解码输出→libmpv EGL/外部纹理”的具体互操作环节，并注明哪种组合出画
- **Verification**: `programmatic`（归档日志 + 实验结果表可复查）
- **Notes**: 结论写入 progress.md 与 AGENTS.md，证据保存到 `build/verify/`

### AC-2: 本地模拟器播放可见真实画面
- **Given**: 本地模拟器已启动并安装修复后的构建
- **When**: 进入任一剧集并连续播放 ≥10 秒
- **Then**: 视频区域非纯黑（平均亮度明显高于黑场，且存在颜色/纹理方差），间隔 ≥1 秒的两帧像素差异超过阈值（画面在变化），播放进度持续推进
- **Verification**: `programmatic`（像素分析脚本量化）+ `human-judgment`（截图肉眼复核）

### AC-3: 选定配置下视频路径不再刷 EGL/解码缓冲错误
- **Given**: 模拟器以最终选定的 GPU/hwdec 组合播放
- **When**: 抓取播放窗口内 logcat
- **Then**: 不再出现由视频输出触发的持续 `GFXSTREAM EGL_BAD_ATTRIBUTE` 与 `MediaCodec discarded an unknown buffer` 风暴（允许零星、与 UI 相关的个例），解码组件不被异常反复卸载
- **Verification**: `programmatic`（日志计数对比基线显著下降至阈值内）

### AC-4: 已连接真机播放无回退且画面正常
- **Given**: 同一修复构建安装到当前 USB 连接的真机
- **When**: 播放同一剧集 ≥10 秒
- **Then**: 视频画面可见且随时间变化（像素差异达标）、进度推进、无崩溃、无新增播放错误
- **Verification**: `programmatic`（像素/进度/日志）+ `human-judgment`（真机截图或现场查看）

### AC-5: 真机默认仍走硬件解码
- **Given**: 用户未手动更改解码器偏好
- **When**: 真机播放时检查实际配置与解码器
- **Then**: 应用仍解析为 `hwdec=auto-safe` 且系统走硬件解码（logcat 可见厂商硬解器，如 `c2.qti*`/`OMX.qti*`/硬解路径）；模拟器分支不得影响真机
- **Verification**: `programmatic`（代码分支检查 + logcat 解码器名）

### AC-6: 修复被“模拟器标记”严格门控且尊重用户选择
- **Given**: 应用在任意 Android 设备运行
- **When**: 检查解码配置选择逻辑
- **Then**: 仅当设备被判定为模拟器且用户未显式选择解码器时才启用回退默认；用户手动选择（默认/硬解兼容/软解兼容）始终优先生效；判定为真机时逻辑与现状逐行等价
- **Verification**: `programmatic`（单元/Widget 测试覆盖模拟器与真机两路径）+ `human-judgment`（分支可读性审查）

### AC-7: 工程质量门禁通过
- **Given**: 完成代码改动
- **When**: 运行静态检查与测试
- **Then**: `flutter analyze` 无新增告警，`flutter test`（含 `--dart-define=DISABLE_REMOTE_IMAGES=true`）与 `cd native && go test ./...` 通过
- **Verification**: `programmatic`

### AC-8: 处置方案沉淀为文档
- **Given**: 修复与验证完成
- **When**: 阅读 AGENTS.md
- **Then**: 其中记录黑屏根因一句话结论、推荐模拟器 `-gpu` 启动参数、模拟器默认解码回退及其原因、两端验证方法
- **Verification**: `human-judgment`（文档可操作、无歧义）

## Open Questions
- [ ] 默认 gfxstream 模式下，仅把 `hwdec` 改为 `no`/`mediacodec-copy` 是否就足以出画？还是必须同时切换 `-gpu` 模式？（由 FR-2 实验矩阵回答，决定最终是纯环境方案、纯应用回退，还是二者组合）
- [ ] 三种 `-gpu` 模式在本机 Apple Silicon 上各自的可用性与出画帧率如何？`swiftshader_indirect` 是否可看但帧率过低？
- [ ] 模拟器软解在目标短剧分辨率下的性能下限是多少？是否需要在模拟器默认同时降低首选清晰度？
- [ ] 模拟器回退是“静默自动”还是“首次出画前给一条轻提示”？（倾向静默自动，沿用既有手动解码设置，不新增打扰；实现阶段按最小改动决策）
- [ ] 是否需要把模拟器检测结果（含 GPU/解码器名）打进诊断信息，便于今后远程排障？（默认仅本地日志，不上报）

## Critical Files for Implementation
- `lib/playback_session.dart` — `_configure()`（L430-L466）的 hwdec 选择是核心改动点，需要加入“模拟器 + 用户未手动选择”门控的回退默认
- `android/app/src/main/kotlin/com/duanju/duanju_app/MainActivity.kt` — `duanju/device` 的 `deviceInfo` 返回处，新增基于 `Build.*` 的模拟器判定并回传 `emulator`
- `lib/app_device.dart` — `AppDevice` 模型与 `detect()` 增加 `emulator` 字段并贯通到播放配置可访问的位置
- `lib/playback_preferences.dart` — `TelevisionDecoder` 三档枚举与默认值，用于区分“用户显式选择”与“系统默认”
- `lib/ui/settings/settings_sections.dart` — 既有解码器选项入口（L50-L52、L146-L152），如需在模拟器上补充提示/状态文案在此落地
- `AGENTS.md` — 记录黑屏根因、模拟器推荐 `-gpu` 启动参数与解码回退方案（当前“播放链路”一节已提及 goldfish/EGL 告警，需更新为确定结论与处置）
- `lib/ui/player/playback_handle.dart` — `Player`/`VideoController` 创建处，作为理解渲染面与必要时施加播放器级配置的参照
