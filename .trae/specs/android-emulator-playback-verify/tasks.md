# 红果鉴 Android 模拟器运行与播放验证 - The Implementation Plan

## [x] Task 1: Project Setup and Environment Configuration
- **Priority**: high
- **Depends On**: None
- **Description**: 
  - 确认构建工具链就绪：Flutter 3.47.9、Go 1.27.0、Python 3.9+、NDK 28.2.13676358、Android SDK 36、JDK 17
  - 确认环境变量：`ANDROID_HOME=$HOME/Library/Android/sdk`，`PATH` 含 `$HOME/flutter/bin`、`$ANDROID_HOME/platform-tools`、`$ANDROID_HOME/cmdline-tools/latest/bin`
  - 确认模拟器 emulator-5554 在线、arm64-v8a、网络可达
  - 创建 `AGENTS.md`（项目操作指南：构建命令、验证步骤、注意事项）
  - 清理上一轮不完整构建残留（不删源码，仅清 build 缓存中可能冲突的旧产物）
- **Acceptance Criteria Addressed**: 基础设施就绪（为 AC-1/AC-2 铺垫）
- **Test Requirements**:
  - `programmatic` TR-1.1: `flutter --version` 输出 3.47.x，`go version` 输出 go1.2x，`$ANDROID_HOME/ndk/28.2.13676358` 存在
  - `programmatic` TR-1.2: `adb devices` 列出 `emulator-5554 device`，`adb -s emulator-5554 shell getprop ro.product.cpu.abi` 输出 `arm64-v8a`
  - `programmatic` TR-1.3: `AGENTS.md` 存在于项目根目录
  - `human-judgment` TR-1.4: 模拟器 ping 公网成功，屏幕解锁可操作
- **Notes**: 上一轮已安装 Flutter/NDK/cmdline-tools，本任务以校验为主；模拟器需保持运行状态。

---

## [x] Task 2: 编译 Go 原生核心 (libduanju_core.so) for arm64-v8a
- **Priority**: high
- **Depends On**: Task 1
- **Description**: 
  - 执行 `python3 scripts/build_native.py --platform android --abi arm64-v8a`（红果鉴默认变体，不带 `--all-sources`）
  - 脚本内部设置 `GOPROXY=https://goproxy.cn,direct`、`GOSUMDB=off`、`CGO_ENABLED=1`，用 NDK clang 交叉编译
  - 链接参数 `-X duanjuapp/native/core.buildAllSources=false` 必须与后续 Flutter `--dart-define=ALL_SOURCES=false` 一致
  - 产物路径：`android/app/src/main/jniLibs/arm64-v8a/libduanju_core.so`
- **Acceptance Criteria Addressed**: AC-1
- **Test Requirements**:
  - `programmatic` TR-2.1: `ls -lh android/app/src/main/jniLibs/arm64-v8a/libduanju_core.so` 文件存在且大小 > 1MB
  - `programmatic` TR-2.2: `file` 命令确认该 so 为 ELF 64-bit LSB shared object ARM aarch64
  - `human-judgment` TR-2.3: 构建日志无 error，`DuanjuRequest`/`DuanjuFree` 符号导出（可选 `nm -D` 校验）
- **Notes**: 若 Go 模块下载失败，检查 `GOPROXY` 与网络；若 NDK 编译器找不到，确认 `ANDROID_NDK_HOME` 或 NDK 版本路径。

---

## [x] Task 3: 构建完整 arm64-v8a release APK
- **Priority**: high
- **Depends On**: Task 2
- **Description**: 
  - 执行 `flutter pub get`（确保依赖与 jniLibs 就绪）
  - 执行 `flutter build apk --release --target-platform android-arm64 --dart-define=ALL_SOURCES=false --no-pub`
  - 产物：`build/app/outputs/flutter-apk/app-release.apk`（fat）或 `app-arm64-v8a-release.apk`
  - 用 `aapt` 校验 APK 内含 `lib/arm64-v8a/libduanju_core.so`、`libflutter.so`、`libapp.so`、`libmpv.so`、`libffmpegkit.so`
- **Acceptance Criteria Addressed**: AC-2
- **Test Requirements**:
  - `programmatic` TR-3.1: `build/app/outputs/flutter-apk/` 下存在 release APK 且大小 > 50MB
  - `programmatic` TR-3.2: `aapt list <apk> | grep "lib/arm64-v8a/libduanju_core.so"` 有输出
  - `programmatic` TR-3.3: `aapt list <apk> | grep -E "libflutter.so|libapp.so|libmpv.so|libffmpegkit.so"` 五个库均存在于 arm64-v8a 目录
- **Notes**: 上一轮 fat APK 81MB；若用 `--split-per-abi` 则产物名为 `app-arm64-v8a-release.apk`。优先用 split-per-abi 减小体积与验证范围。

---

## [x] Task 4: 安装 APK 到模拟器
- **Priority**: high
- **Depends On**: Task 3
- **Description**: 
  - 卸载可能存在的旧版本：`adb -s emulator-5554 uninstall com.duanju.duanju_app`（忽略不存在错误）
  - 安装：`adb -s emulator-5554 install -r -t <apk>`
  - 确认包已安装：`adb -s emulator-5554 shell pm list packages | grep duanju`
- **Acceptance Criteria Addressed**: AC-3
- **Test Requirements**:
  - `programmatic` TR-4.1: `adb install` 输出含 `Success`
  - `programmatic` TR-4.2: `pm list packages` 包含 `com.duanju.duanju_app`
- **Notes**: 若报 `INSTALL_FAILED_NO_MATCHING_ABIS`，说明 APK 不含 arm64-v8a 原生库，回退到 Task 2/3 检查。`-t` 允许测试包，`-r` 覆盖安装。

---

## [x] Task 5: 启动应用并验证不崩溃 / 版本校验通过
- **Priority**: high
- **Depends On**: Task 4
- **Description**: 
  - 清空 logcat：`adb -s emulator-5554 logcat -c`
  - 启动：`adb -s emulator-5554 shell am start -n com.duanju.duanju_app/.MainActivity`
  - 等待 8 秒后检查进程：`adb -s emulator-5554 shell pidof com.duanju.duanju_app`
  - 抓 logcat 过滤应用与崩溃：`adb -s emulator-5554 logcat -d | grep -iE "duanju|fatal|exception|站源版本|libduanju"`
  - 截图保存：`adb -s emulator-5554 exec-out screencap -p > build/verify/01_launch.png`
- **Acceptance Criteria Addressed**: AC-4
- **Test Requirements**:
  - `programmatic` TR-5.1: `pidof com.duanju.duanju_app` 返回非空 PID
  - `programmatic` TR-5.2: logcat 中无 `FATAL EXCEPTION`、无「站源版本不一致」、无 `libduanju_core.so` 加载失败
  - `human-judgment` TR-5.3: 启动截图显示应用界面（非系统桌面/ANR 弹窗）
- **Notes**: 若启动即崩，优先检查 `libduanju_core.so` 是否在 APK 内、`buildAllSources` 与 `ALL_SOURCES` 是否一致。

---

## [x] Task 6: 验证红果目录加载
- **Priority**: high
- **Depends On**: Task 5
- **Description**: 
  - 等待发现页加载（最多 15 秒），期间监控 logcat 目录请求日志
  - 截图：`adb -s emulator-5554 exec-out screencap -p > build/verify/02_explore.png`
  - 检查截图中是否有剧集封面网格（非空白/错误提示）
- **Acceptance Criteria Addressed**: AC-5
- **Test Requirements**:
  - `human-judgment` TR-6.1: 截图 `02_explore.png` 可见至少 2 个剧集封面图与标题
  - `programmatic` TR-6.2: logcat 无目录请求相关的网络超时/解析错误关键字
- **Notes**: 若红果源不可达（区域/网络限制），记录并尝试通过设置切换到其他可达源，或在 Open Questions 中记录。封面图可能懒加载，需给足时间。

---

## [x] Task 7: 验证视频播放成功
- **Priority**: high
- **Depends On**: Task 6
- **Description**: 
  - 从发现页点击第一个剧集进入详情，再点击第一集进入播放页（用 `adb shell input tap <x> <y>`，坐标依截图分辨率确定；或用 `am start` deep link 直达）
  - 等待 10 秒让播放器初始化与缓冲
  - 检查播放状态：`adb -s emulator-5554 shell dumpsys media_session | grep -A 30 "com.duanju"`，关注 `state=3`（STATE_PLAYING）与 `position`
  - 间隔 5 秒再取一次 position，确认推进
  - 截图：`adb -s emulator-5554 exec-out screencap -p > build/verify/03_playback.png`
- **Acceptance Criteria Addressed**: AC-6
- **Test Requirements**:
  - `programmatic` TR-7.1: `dumpsys media_session` 中应用的 `PlaybackState` 为 `state=3`（PLAYING）或 position 随时间增长
  - `human-judgment` TR-7.2: 截图 `03_playback.png` 显示视频画面渲染（非纯黑屏/缓冲 spinner/错误页）
  - `programmatic` TR-7.3: logcat 无播放器 fatal 错误，本地播放代理 `127.0.0.1` 有请求命中（可选）
- **Notes**: 模拟器无硬解码可能走软解，首帧较慢；若持续缓冲 > 20 秒，检查网络与源站。点击坐标需根据模拟器分辨率（`wm size`）与截图元素位置推算。

---

## [x] Task 8: 验证证据归档与结果汇总
- **Priority**: medium
- **Depends On**: Task 7
- **Description**: 
  - 将所有截图、关键 logcat 片段、APK 路径汇总到 `build/verify/` 目录
  - 输出验证结论：启动/目录/播放三项是否通过，失败项附原因
  - 清理：卸载应用或保留（默认保留供复测）
- **Acceptance Criteria Addressed**: 汇总 AC-1 至 AC-6 结果
- **Test Requirements**:
  - `human-judgment` TR-8.1: `build/verify/` 下含 01_launch.png、02_explore.png、03_playback.png 及 logcat.txt
  - `programmatic` TR-8.2: 结论文档明确标注每项 AC 通过/失败
- **Notes**: 证据归档便于回溯；若播放失败，保留现场不卸载以便下一轮排查。
