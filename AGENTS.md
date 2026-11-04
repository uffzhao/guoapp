# AGENTS.md — 红果鉴 (guoapp) 操作指南

## 项目概览

Flutter 3.47.9 + Go 1.27.0 原生核心架构：Dart 负责界面与播放器（media_kit/libmpv），Go（`native/core`）负责站源请求、解析、缓存、下载调度与本地播放代理。Android 端 Go 核心编译为 `libduanju_core.so`。

## 环境变量

```sh
export ANDROID_HOME="$HOME/Library/Android/sdk"
export PATH="$HOME/flutter/bin:$ANDROID_HOME/platform-tools:$ANDROID_HOME/cmdline-tools/latest/bin:$ANDROID_HOME/build-tools/36.0.0:/opt/homebrew/bin:$PATH"
```

- Flutter 3.47.9、Go 1.27.0、NDK 28.2.13676358、Android SDK 36、JDK 17
- 模拟器：emulator-5554（Android 16，arm64-v8a，1080x2400）

## 构建（红果鉴，ALL_SOURCES=false）

**关键**：必须先编译 Go 原生核心，再构建 APK，否则 APK 缺失 `libduanju_core.so`，启动必崩。

```sh
# 1. 编译 Go 原生核心（arm64-v8a，红果鉴默认变体）
python3 scripts/build_native.py --platform android --abi arm64-v8a
# 产物：android/app/src/main/jniLibs/arm64-v8a/libduanju_core.so

# 2. 构建 APK（split-per-abi，仅 arm64-v8a，体积更小）
flutter build apk --release --target-platform android-arm64 \
  --dart-define=ALL_SOURCES=false --split-per-abi --no-pub
# 产物：build/app/outputs/flutter-apk/app-arm64-v8a-release.apk
```

**版本一致性**：Go 链接参数 `buildAllSources=false`（脚本默认）必须与 Flutter `--dart-define=ALL_SOURCES=false` 一致，否则 `NativeRepository.initialize()` 抛「站源版本不一致」。

## 安装与启动

```sh
adb -s emulator-5554 install -r -t build/app/outputs/flutter-apk/app-arm64-v8a-release.apk
adb -s emulator-5554 shell am start -n com.duanju.duanju_app/.MainActivity
```

## 校验 APK 原生库

```sh
aapt list <apk> | grep -E "lib/arm64-v8a/(libduanju_core|libflutter|libapp|libmpv|libffmpegkit)\.so"
```

必须包含：`libduanju_core.so`、`libflutter.so`、`libapp.so`、`libmpv.so`、`libffmpegkit.so`。

## 播放链路

Dart `PlaybackLoader.load` → Go 核心返回本地代理地址（`http://127.0.0.1:<port>/...`，`app_stream.go` 的 `nativeStreamServer`）→ media_kit/libmpv 拉流播放。播放验证可通过：
- 进度条持续推进
- 弹幕文本刷新
- logcat 中 `c2.*.decoder` 硬件解码活跃
- 注意：模拟器 goldfish 解码器可能有 `EGL_BAD_ATTRIBUTE` 渲染告警，画面可能黑屏但播放实际在进行。

## UI 交互（adb input tap 坐标定位）

Flutter 应用无法通过 uiautomator 获取控件坐标。`adb shell input tap` 可正常工作，但需精确像素坐标。推荐用 Python PIL 分析截图定位按钮（蓝色像素聚类）：

```python
from PIL import Image
img = Image.open('screenshot.png')
pixels = img.load()
# 扫描蓝色像素（Material 蓝：b > r+30 且 b > g+10 且 b > 100）
# 按 y 分组找连续蓝色行即为按钮，取 x/y 中心作为点击坐标
```

已知坐标（1080x2400 分辨率）：
- 发现页「继续第 N 集」按钮：约 (620, 827)
- 详情页「继续播放·第 N 集」按钮：约 (623, 2226)

## 测试

```sh
flutter test --dart-define=DISABLE_REMOTE_IMAGES=true
cd native && go test -race ./...
```
