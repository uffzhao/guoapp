# 红果鉴 Android 模拟器运行与播放验证 - Product Requirement Document

## Overview
- **Summary**: 在本机已运行的 Android 模拟器（emulator-5554，Android 16，arm64-v8a）上构建、安装并验证「红果鉴」App 能否正常启动、加载红果站源内容、并成功播放视频。
- **Purpose**: 上一轮直接用 `flutter build apk` 产出的 APK 缺少 Go 原生核心库 `libduanju_core.so`，应用启动时 `DynamicLibrary.open('libduanju_core.so')` 会失败，无法验证任何功能。本次需按项目标准构建流程（先编译 Go 原生核心，再打包 Flutter）产出完整可运行的包，并在模拟器上完成从启动到播放的端到端验证。
- **Target Users**: 开发者本人（本地功能验证）。

## Goals
- 按项目标准流程构建包含 `libduanju_core.so` 的完整 arm64-v8a release APK（红果鉴，ALL_SOURCES=false）。
- 在 emulator-5554 上成功安装并启动应用，不崩溃、不报「原生核心站源版本不一致」。
- 红果站源目录能正常拉取，发现页展示剧集列表。
- 选剧进入播放页后视频能实际播放（画面渲染、播放进度推进、非无限缓冲）。

## Non-Goals (Out of Scope)
- 不验证 iOS、Windows、macOS 平台。
- 不验证真果鉴（全源版），只验证红果鉴默认变体。
- 不验证下载、弹幕、追剧、多用户、备份等非核心播放链路功能。
- 不做正式签名（使用 debug 签名即可安装测试）。
- 不修改任何业务源码或构建脚本（仅执行既有构建流程）。
- 不验证真机（TVG0222711002476），仅用模拟器。

## Background & Context
- 项目是 Flutter + Go 原生核心架构：Dart 负责界面与播放器（media_kit/libmpv），Go（`native/core`，经 FFI 导出 `DuanjuRequest`/`DuanjuFree`）负责站源请求、解析、缓存、下载调度与播放代理。
- Android 端 Go 核心编译为 `libduanju_core.so`，放置于 `android/app/src/main/jniLibs/<abi>/`，由 Flutter 打包进 APK。
- 标准构建脚本：`scripts/build_android.py` 内部先调用 `build_native.py --platform android` 编译 Go 核心，再 `flutter build apk --release --split-per-abi`。上一轮跳过了 `build_native.py`，导致 APK 缺失 `libduanju_core.so`。
- 应用启动时 `NativeRepository.initialize()` 会调用 Go 核心的 `initialize` action，并校验返回的 `allSources` 与 Dart 编译期常量 `allSourcesEnabled`（来自 `--dart-define=ALL_SOURCES`）一致，否则抛「应用与原生核心的站源版本不一致」。因此 Go 核心编译参数（`-X ...buildAllSources=false`）与 Flutter `--dart-define=ALL_SOURCES=false` 必须一致。
- 播放链路：Dart `PlaybackLoader.load` → `repository.resolve` → Go 核心返回本地播放代理地址（`http://127.0.0.1:<port>/...`，由 `app_stream.go` 的 `nativeStreamServer` 提供，重写 HLS playlist 并透传媒体流）→ media_kit/libmpv 从该本地地址拉流播放。
- 模拟器环境：emulator-5554 已运行，Android 16，arm64-v8a，网络可达（ping 百度 10ms）。Go 1.27.0、NDK 28.2.13676358、Android SDK 36 均已就绪。

## Functional Requirements
- **FR-1**: 执行 `python3 scripts/build_native.py --platform android --abi arm64-v8a` 成功生成 `android/app/src/main/jniLibs/arm64-v8a/libduanju_core.so`。
- **FR-2**: 基于该 jniLibs 构建 arm64-v8a release APK，APK 内必须包含 `lib/arm64-v8a/libduanju_core.so`、`libflutter.so`、`libapp.so`、`libmpv.so`、`libffmpegkit.so`。
- **FR-3**: APK 通过 `adb install` 成功安装到 emulator-5554，无 `INSTALL_FAILED_NO_MATCHING_ABIS` 等错误。
- **FR-4**: 通过 `adb shell am start` 启动 `com.duanju.duanju_app/.MainActivity`，应用进程存活且主界面渲染（非白屏/崩溃）。
- **FR-5**: 应用启动后原生核心 initialize 成功，红果站源目录可拉取，发现页展示剧集封面与标题。
- **FR-6**: 从发现页或搜索进入任一剧集详情，选择一集后进入播放页，视频开始播放，进度推进。

## Non-Functional Requirements
- **NFR-1**: 构建产物 APK 体积合理（预期 60–100MB，与上一轮 fat APK 相当）。
- **NFR-2**: 应用启动到发现页可交互时间 < 15 秒（含首次目录拉取）。
- **NFR-3**: 播放验证时视频画面渲染且播放位置持续推进（通过 media session 状态或截图确认），非持续缓冲态超过 20 秒。
- **NFR-4**: 整个验证过程不修改任何已提交源码或构建脚本。

## Constraints
- **Technical**: Flutter 3.47.9、Go 1.27.0、NDK 28.2.13676358、Android SDK 36、JDK 17。模拟器 ABI 为 arm64-v8a，必须构建匹配架构。
- **Business**: 红果站源内容可用性依赖第三方站点及网络，若源站不可达则目录/播放可能失败（属预期外部依赖，需如实记录）。
- **Dependencies**: 红果站源在线 API、本机网络、Android 模拟器。

## Assumptions
- 模拟器 emulator-5554 保持运行且 arm64-v8a ABI 不变。
- 红果站源在验证时网络可达且未对当前 IP 做区域限制。
- Go 模块依赖可通过 `GOPROXY=https://goproxy.cn,direct` 拉取。
- `flutter build apk` 的 Gradle 缓存（上一轮已下载 Gradle 9.3.1 与各依赖）仍可用，无需重新下载。

## Acceptance Criteria

### AC-1: Go 原生核心编译成功
- **Given**: NDK 28.2.13676358 与 Go 1.27.0 已安装，`ANDROID_HOME` 指向 Android SDK
- **When**: 执行 `python3 scripts/build_native.py --platform android --abi arm64-v8a`
- **Then**: `android/app/src/main/jniLibs/arm64-v8a/libduanju_core.so` 文件存在且非空（>1MB）
- **Verification**: `programmatic`

### AC-2: 完整 APK 包含必需原生库
- **Given**: Go 核心已编译到 jniLibs
- **When**: 执行 `flutter build apk --release --target-platform android-arm64 --dart-define=ALL_SOURCES=false`
- **Then**: 产出的 `build/app/outputs/flutter-apk/app-release.apk`（或 split-per-abi 的 `app-arm64-v8a-release.apk`）内包含 `lib/arm64-v8a/libduanju_core.so`、`libflutter.so`、`libapp.so`、`libmpv.so`、`libffmpegkit.so`
- **Verification**: `programmatic`（aapt 列出 APK 内容校验）

### AC-3: APK 成功安装到模拟器
- **Given**: 完整 APK 已构建，emulator-5554 在线
- **When**: 执行 `adb -s emulator-5554 install -r <apk>`
- **Then**: 安装返回 `Success`，`pm list packages` 中出现 `com.duanju.duanju_app`
- **Verification**: `programmatic`

### AC-4: 应用启动不崩溃且版本校验通过
- **Given**: APK 已安装
- **When**: 执行 `adb shell am start -n com.duanju.duanju_app/.MainActivity`，等待 8 秒
- **Then**: 应用进程 `com.duanju.duanju_app` 存活（`pidof com.duanju.duanju_app` 非空），logcat 中无「站源版本不一致」或 `libduanju_core.so` 加载失败的 FATAL 异常
- **Verification**: `programmatic`

### AC-5: 红果目录加载成功
- **Given**: 应用已启动并通过版本校验
- **When**: 观察发现页（等待最多 15 秒）
- **Then**: 发现页展示剧集封面网格（非空白/错误页），logcat 或截图可见至少一个剧集封面图
- **Verification**: `human-judgment`（截图肉眼确认）+ `programmatic`（辅助检查目录请求日志无报错）

### AC-6: 视频播放成功
- **Given**: 发现页已加载剧集
- **When**: 通过 `adb shell input tap` 或直接启动播放页选择一集播放，等待 10 秒
- **Then**: 视频画面渲染（截图非纯黑/缓冲图标），播放进度持续推进（`dumpsys media_session` 显示 `state=PlaybackState {state=3}` 即 STATE_PLAYING，或 position 随时间增长）
- **Verification**: `human-judgment`（截图确认画面）+ `programmatic`（media session 状态/position 推进）

## Open Questions
- [ ] 若红果站源对当前网络/IP 不可达，是否需要切换到可访问的源（如黄豆本地缓存）进行播放验证？（默认先尝试红果，失败则记录并尝试其他可用源）
- [ ] 是否需要保留验证过程的截图与 logcat 作为证据？（默认是，保存到 `build/verify/`）

## Critical Files for Implementation
- `scripts/build_native.py` — Go 原生核心编译入口，决定 `libduanju_core.so` 产出路径与 `buildAllSources` 链接参数
- `scripts/app_build.py` — 定义 `BuildVariant`，保证 Go 链接参数与 Flutter `--dart-define=ALL_SOURCES` 一致
- `lib/core_bridge.dart` — `NativeRepository.initialize()` 校验 `allSources` 一致性；缺失 `libduanju_core.so` 时抛错
- `android/app/src/main/jniLibs/arm64-v8a/libduanju_core.so` — 构建产物，验证必需原生库存在的目标文件
- `lib/main.dart` & `lib/ui/app.dart` — 应用启动与 `AppBootstrap` 初始化流程
- `native/core/app_stream.go` — 本地播放代理，决定播放链路能否成功
- `native/core/provider_hongguo*.go` — 红果站源目录/详情/播放解析
