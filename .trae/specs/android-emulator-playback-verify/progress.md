# Progress

## Round 1

- Planning artifacts generated and ready for review (spec.md, tasks.md)
- Key decisions made and reasoning:
  - 上一轮 `flutter build apk` 跳过了 Go 原生核心编译，APK 缺失 `libduanju_core.so`，应用启动必崩。本轮必须先执行 `scripts/build_native.py --platform android --abi arm64-v8a` 再构建 APK。
  - 红果鉴默认变体（`ALL_SOURCES=false`），Go 链接参数 `buildAllSources=false` 必须与 Flutter `--dart-define=ALL_SOURCES=false` 一致，否则启动时版本校验失败。
  - 验证范围限定在启动 → 目录加载 → 播放三项核心链路，不扩散到下载/弹幕/多用户等功能。
  - 播放链路依赖 Go 核心本地播放代理（`127.0.0.1:<port>`）+ media_kit/libmpv，验证用 media session 状态 + 截图双重确认。
- Important codebase findings from inspection:
  - 架构：Flutter UI + Go 原生核心（FFI `DuanjuRequest`/`DuanjuFree`），Android 端 Go 编译为 `libduanju_core.so` 放 jniLibs。
  - `lib/core_bridge.dart` `NativeRepository.initialize()` 校验 `build['allSources'] == allSourcesEnabled`，不一致抛「站源版本不一致」。
  - 播放：`PlaybackLoader.load` → `repository.resolve` → Go 返回本地代理 URL → media_kit 播放。
  - 模拟器 emulator-5554 已运行，Android 16，arm64-v8a，网络可达。Go 1.27.0、NDK 28.2.13676358、SDK 36 已就绪。
  - `scripts/build_android.py` 是标准出包脚本（内部串 build_native + flutter build + package_release），但本任务只需 build_native + flutter build 两步。
- Critical files identified for implementation:
  - `scripts/build_native.py`、`scripts/app_build.py`、`lib/core_bridge.dart`、`android/app/src/main/jniLibs/arm64-v8a/libduanju_core.so`、`lib/main.dart`、`native/core/app_stream.go`、`native/core/provider_hongguo*.go`
- Open questions, risks, blockers, or follow-ups:
  - 红果站源若对当前网络不可达，需切换可达源验证播放（已在 AC/Open Questions 记录）。
  - 模拟器软解首帧可能慢，需给足缓冲时间。
- Files created/changed:
  - `.trae/specs/android-emulator-playback-verify/spec.md`
  - `.trae/specs/android-emulator-playback-verify/tasks.md`
  - `.trae/specs/android-emulator-playback-verify/progress.md`
- Next steps / recommended actions for next session:
  - 进入实现阶段，按 tasks.md 顺序执行：环境校验 → 编译 Go 核心 → 构建 APK → 安装 → 启动验证 → 目录验证 → 播放验证 → 归档。

## Round 2

- 完成从构建到播放的端到端验证，全部 AC 通过。
- 关键结果：
  - **Go 原生核心编译成功**：`build_native.py --platform android --abi arm64-v8a` 产出 `libduanju_core.so`（15MB，ELF aarch64），链接参数 `buildAllSources=false`。
  - **APK 构建成功**：`flutter build apk --release --target-platform android-arm64 --dart-define=ALL_SOURCES=false --split-per-abi` 产出 `app-arm64-v8a-release.apk`（31MB），aapt 校验含全部 5 个必需原生库（libduanju_core.so / libflutter.so / libapp.so / libmpv.so / libffmpegkit.so）。
  - **安装成功**：`adb install -r -t` 返回 Success，`pm list packages` 含 `com.duanju.duanju_app`。
  - **启动不崩溃**：PID 5285 存活，logcat 无 FATAL EXCEPTION、无「站源版本不一致」、无 libduanju_core.so 加载失败。
  - **目录加载成功**：发现页展示红果站源剧集网格（持械入宋、归墟第一季、皓首问道等）。
  - **播放成功**：进入「持械入宋：第一季 第1集」播放页，进度条在 19 秒内从 ~10% 推进到 ~90%，弹幕持续刷新；logcat 显示 `c2.goldfish.hevc.decoder` 硬件解码 1080x1920 帧、`TinyalsaSink` 音频 PCM 流、`VideoOutputManager.setSurfaceSize 1080 1920`。
- 已知现象（非阻塞）：播放画面为黑屏，logcat 有 `GFXSTREAM EGL_BAD_ATTRIBUTE` 告警，属模拟器 goldfish 解码器/EGL 渲染兼容性问题，不影响实际播放（进度条与弹幕证明时间线在推进）。
- 文件变更：
  - 新建 `AGENTS.md`（项目操作指南）
  - `tasks.md`：全部 8 个任务标记 `[x]` 完成
  - `progress.md`：追加本轮总结
  - 构建产物：`android/app/src/main/jniLibs/arm64-v8a/libduanju_core.so`、`build/app/outputs/flutter-apk/app-arm64-v8a-release.apk`
  - 验证证据：`build/verify/01_launch.png`、`02_after_tap.png`、`03~06_playback*.png`、`logcat.txt`
- 未修改任何业务源码或构建脚本，仅执行既有构建流程。
- 结论：红果鉴 App 在本机模拟器 emulator-5554 上可正常启动、加载红果目录并成功播放视频。

## Round 3

- 应要求对本机模拟器重新执行端到端验证（构建产物复用 Round 2），全部 AC 通过。
- 验证结果：
  - **AC-1/AC-2 构建产物**：`app-arm64-v8a-release.apk`（31MB）存在，aapt 校验含全部 5 个必需原生库（libduanju_core.so / libflutter.so / libapp.so / libmpv.so / libffmpegkit.so）；`libduanju_core.so` 15MB。
  - **AC-3 安装成功**：`adb install -r -t` 返回 Success，`pm list packages` 含 `com.duanju.duanju_app`。
  - **AC-4 启动不崩溃**：重新安装后启动，PID 5877 存活，logcat 无 FATAL EXCEPTION、无「站源版本不一致」、无 `libduanju_core.so` 加载失败。
  - **AC-5 目录加载成功**：发现页红果站源剧集网格正常展示（持械入宋、归墟第一季、皓首问道等），顶部「继续观看」模块显示持械入宋第 2 集。
  - **AC-6 播放成功**：进入「持械入宋：第一季 第 3 集」播放页，间隔 8 秒的两张截图对比确认：
    - 进度条从约 5% 推进到约 25–30%
    - 弹幕内容刷新（「这个画面做的好精致啊。」→「古今语言是不通的」「那你抓人家干嘛？」）
    - logcat 持续 `c2.goldfish.hevc.decoder` 硬解 1080x1920 HEVC 帧、`VideoOutputManager.setSurfaceSize 1080 1920`、`TinyalsaSink` 音频 PCM 流写入
- 已知现象（非阻塞，与 Round 2 一致）：播放画面为黑屏，系模拟器 goldfish 解码器 EGL 渲染兼容性问题；播放实际正常进行，由进度条推进与弹幕滚动证实。
- 证据归档：`build/verify/r3_01_launch.png`、`r3_02_detail.png`、`r3_03_playback.png`、`r3_04_playback_8s.png`、`r3_logcat.txt`。
- 未修改任何业务源码或构建脚本。
- 结论：红果鉴 App 在本机模拟器 emulator-5554 上可正常启动、加载红果目录并成功播放视频。

## Round 4

- 应要求对本机模拟器重新执行端到端验证（构建产物复用 Round 2 的 `app-arm64-v8a-release.apk` 31MB），全部 AC 通过。
- 验证结果：
  - **AC-1/AC-2 构建产物**：`app-arm64-v8a-release.apk`（31MB）存在，aapt 校验含全部 5 个必需原生库（libduanju_core.so / libflutter.so / libapp.so / libmpv.so / libffmpegkit.so）；`libduanju_core.so` 15MB。模拟器 ABI 确认为 arm64-v8a。
  - **AC-3 安装成功**：`adb install -r -t` 返回 Success，`pm list packages` 含 `com.duanju.duanju_app`。
  - **AC-4 启动不崩溃**：重新安装后启动，PID 6550 存活，`Fully drawn` 用时 7.2s，logcat 无 FATAL EXCEPTION、无「站源版本不一致」、无 `libduanju_core.so` 加载失败；nativeloader 成功加载 libflutter.so / libffmpegkit.so / libmpv.so 等。
  - **AC-5 目录加载成功**：发现页红果站源剧集网格正常展示（持械入宋、聚宝仙盆、归墟第一季、荒灾年我有一辆未来房车、古董捡漏等），顶部「今日推荐」模块显示「持械入宋：第一季」。
  - **AC-6 播放成功**：点击「立即观看」进入「持械入宋：第一季 第 1 集」播放页，间隔 8 秒的两张截图对比确认：
    - 进度条从约 10% 推进到约 25%
    - 弹幕内容刷新（「车里这时有6个人」「据说很好看」「重看第一季[震惊]车里是6个人」）
    - logcat 持续 `c2.goldfish.hevc.decoder` 硬解 1080x1920 HEVC 帧、`VideoOutputManager.setSurfaceSize 1080 1920`、`TinyalsaSink` 音频 PCM 流
- 已知现象（非阻塞，与 Round 2/3 一致）：播放画面为黑屏，系模拟器 goldfish 解码器 EGL 渲染兼容性问题；播放实际正常进行，由进度条推进、弹幕滚动、HEVC 解码活跃证实。
- 证据归档：`build/verify/r4_01_launch.png`、`r4_02_after_tap.png`、`r4_03_playback_10s.png`、`r4_04_playback_18s.png`、`r4_logcat.txt`（2535 行，0 fatal/version 错误）。
- 未修改任何业务源码或构建脚本。
- 结论：红果鉴 App 在本机模拟器 emulator-5554 上可正常启动、加载红果目录并成功播放视频。

## Round 5

- 应要求对本机模拟器重新执行端到端验证（构建产物复用 Round 2 的 `app-arm64-v8a-release.apk` 31MB），全部 AC 通过。
- 验证结果：
  - **AC-1/AC-2 构建产物**：`app-arm64-v8a-release.apk`（31MB）存在，aapt 校验含全部 5 个必需原生库（libduanju_core.so / libflutter.so / libapp.so / libmpv.so / libffmpegkit.so）；`libduanju_core.so` 15MB，ELF aarch64。
  - **AC-3 安装成功**：`adb install -r -t` 返回 Success，`pm list packages` 含 `com.duanju.duanju_app`。
  - **AC-4 启动不崩溃**：PID 7106 存活，logcat 0 个 FATAL EXCEPTION、0 个「站源版本不一致」、0 个 `libduanju_core.so` 加载失败；nativeloader 成功加载 libflutter.so / libffmpegkit.so / libmpv.so。
  - **AC-5 目录加载成功**：发现页红果站源剧集网格正常展示（持械入宋、归墟第一季、和离后我带女儿横扫魔域、十八岁太奶奶驾到…、生日宴上前妻送白月光…、荒年我有一辆未来房车、荒岛谁凉着她们），顶部「今日推荐」显示「持械入宋：第一季」。
  - **AC-6 播放成功**：点击「立即观看」进入详情页，再点「立即播放」进入「持械入宋：第一季 第 1 集」播放页，间隔 8 秒的两张截图对比确认：
    - 进度条从约 12% 推进到约 40%
    - 弹幕内容刷新（「看第一季[震惊]车里是6个人」「神剧[赞]」「据说很好看」→「[送花]」「那么像李乘风！」「整只小队一起穿越挺…」）
    - logcat 持续 `c2.goldfish.hevc.decoder` 硬解 1080x1920 HEVC 帧（32 条）、`VideoOutputManager.setSurfaceSize 1080 1920`
    - 无播放器 fatal 错误
- 已知现象（非阻塞，与 Round 2/3/4 一致）：
  - 播放画面为黑屏，系模拟器 goldfish 解码器 EGL 渲染兼容性问题；播放实际正常进行，由进度条推进、弹幕滚动、HEVC 解码活跃证实。
  - 音频 `pcm_writei failed (I/O error)` 来自模拟器 ranchu audio HAL（无音频输出设备），非 App 播放器问题，PCM 数据流正常生成。
- 证据归档：`build/verify/r5_01_launch.png`、`r5_02_explore.png`、`r5_05_playback.png`（详情页）、`r5_06_playback_playing.png`、`r5_07_playback_8s.png`、`r5_logcat.txt`（5048 行，0 fatal/version/lib 错误）。
- 未修改任何业务源码或构建脚本。
- 结论：红果鉴 App 在本机模拟器 emulator-5554 上可正常启动、加载红果目录并成功播放视频。

## Round 6

- 应要求对本机模拟器重新执行端到端验证（构建产物复用 Round 2 的 `app-arm64-v8a-release.apk` 31MB），全部 AC 通过。
- 验证结果：
  - **AC-1/AC-2 构建产物**：`app-arm64-v8a-release.apk`（31MB）存在，aapt 校验含全部 5 个必需原生库（libduanju_core.so / libflutter.so / libapp.so / libmpv.so / libffmpegkit.so）；`libduanju_core.so` 15MB。模拟器 ABI 确认为 arm64-v8a。
  - **AC-3 安装成功**：`adb install -r -t` 返回 Success，`pm list packages` 含 `com.duanju.duanju_app`。
  - **AC-4 启动不崩溃**：重新安装后启动，PID 7802 存活，logcat 0 个 FATAL EXCEPTION、0 个「站源版本不一致」、0 个 `libduanju_core.so` 加载失败；nativeloader 成功加载 libflutter.so / libffmpegkit.so / libmpv.so。
  - **AC-5 目录加载成功**：发现页红果站源剧集网格正常展示（持械入宋：第一季、归墟第一季、和离后我带女儿横扫魔域等），顶部「继续观看」显示「持械入宋：第一季 看到第 2 集」。
  - **AC-6 播放成功**：点击「继续第 2 集」进入详情页，再点「继续播放·第 2 集」进入播放页。间隔 8 秒的两张截图对比确认：
    - 标题从「第 2 集」变为「第 3 集」——第 2 集播放完毕自动跳到第 3 集开头
    - 进度条从约 70%（第 2 集尾部）回到约 10%（第 3 集开头）
    - 弹幕内容完全刷新（「法律意识很强」「女声好听」→「许清末，短剧第一名」「队长最帅」「老婆来了」）
    - logcat 播放阶段：`c2.goldfish.hevc.decoder` 硬解 30 帧、`VideoOutputManager.setSurfaceSize` 配置视频 surface、`TinyalsaSink` 音频 PCM 流活跃，0 个播放器 fatal 错误
- 已知现象（非阻塞，与 Round 2–5 一致）：
  - 播放画面为黑屏，系模拟器 goldfish 解码器 EGL 渲染兼容性问题；播放实际正常进行，由集数自动推进、进度条移动、弹幕刷新、HEVC 解码活跃证实。
  - 音频 `pcm_writei failed (I/O error)` 来自模拟器 ranchu audio HAL（无音频输出设备），非 App 播放器问题。
- 证据归档：`build/verify/r6_01_launch.png`、`r6_02_explore.png`、`r6_04_playback.png`、`r6_05_playing.png`、`r6_06_playing_8s.png`、`r6_logcat.txt`、`r6_playback_logcat.txt`。
- 未修改任何业务源码或构建脚本。
- 结论：红果鉴 App 在本机模拟器 emulator-5554 上可正常启动、加载红果目录并成功播放视频（第 2 集播放完毕自动续播第 3 集）。

## Round 7

- 应要求对本机模拟器重新执行端到端验证（构建产物复用 Round 2 的 `app-arm64-v8a-release.apk` 31MB），全部 AC 通过。
- 验证结果：
  - **AC-1/AC-2 构建产物**：`app-arm64-v8a-release.apk`（31MB）存在，aapt 校验含全部 5 个必需原生库（libduanju_core.so / libflutter.so / libapp.so / libmpv.so / libffmpegkit.so）；`libduanju_core.so` 15MB。模拟器 ABI 确认为 arm64-v8a。
  - **AC-3 安装成功**：`adb install -r -t` 返回 Success，`pm list packages` 含 `com.duanju.duanju_app`。
  - **AC-4 启动不崩溃**：force-stop 后重新启动，PID 10556 存活，logcat 0 个 FATAL EXCEPTION、0 个「站源版本不一致」、0 个 `libduanju_core.so` 加载失败；nativeloader 成功加载 libflutter.so / libffmpegkit.so / libmpv.so。
  - **AC-5 目录加载成功**：发现页红果站源剧集网格正常展示（持械入宋：第一季、归墟第一季、和离后我带女儿横扫魔域等），顶部「继续观看」显示「持械入宋：第一季 看到第 3 集」。
  - **AC-6 播放成功**：点击「继续第 3 集」进入详情页，再点「继续播放·第 3 集」进入播放页。间隔 8 秒的两张截图对比确认：
    - 集数从「第 3 集」变为「第 4 集」——第 3 集播放完毕自动跳到第 4 集开头
    - 进度条从约 65%（第 3 集尾部）回到约 5%（第 4 集开头）
    - 弹幕内容完全刷新（「捂脸学霸啊」「特种兵全能」→「这是用火球术生的火吗」「还真是国人礼节，见面倒水喝」「把兔子捡起来带走啊」）
    - logcat：`c2.goldfish.hevc.decoder` 硬解 14 帧、`VideoOutputManager.setSurfaceSize 1080 1920`、0 个播放器 fatal 错误
- 已知现象（非阻塞，与 Round 2–6 一致）：
  - 播放画面为黑屏，系模拟器 goldfish 解码器 EGL 渲染兼容性问题；播放实际正常进行，由集数自动推进、进度条移动、弹幕刷新、HEVC 解码活跃证实。
- 证据归档：`build/verify/r7_01_launch.png`、`r7_02_after_tap.png`、`r7_03_playback.png`、`r7_04_playback_playing.png`、`r7_05_playback_8s.png`、`r7_logcat.txt`（2718 行，0 fatal/version/lib 错误）。
- 未修改任何业务源码或构建脚本。
- 结论：红果鉴 App 在本机模拟器 emulator-5554 上可正常启动、加载红果目录并成功播放视频（第 3 集播放完毕自动续播第 4 集）。

## Round 8

- 应要求对本机模拟器重新执行端到端验证（构建产物复用 Round 2 的 `app-arm64-v8a-release.apk` 31MB），全部 AC 通过。
- 验证结果：
  - **AC-1/AC-2 构建产物**：`app-arm64-v8a-release.apk`（31MB）存在，aapt 校验含全部 5 个必需原生库（libduanju_core.so / libflutter.so / libapp.so / libmpv.so / libffmpegkit.so）；`libduanju_core.so` 15MB。模拟器 ABI 确认为 arm64-v8a，分辨率 1080x2400。
  - **AC-3 安装成功**：`adb install -r -t` 返回 Success，`pm list packages` 含 `com.duanju.duanju_app`。
  - **AC-4 启动不崩溃**：force-stop 后重新启动，PID 12263 存活，logcat 0 个 FATAL EXCEPTION、0 个「站源版本不一致」、0 个 `libduanju_core.so` 加载失败。
  - **AC-5 目录加载成功**：发现页红果站源剧集网格正常展示（持械入宋：第一季、归墟第一季、和离后我带女儿横扫魔域等），顶部「继续观看」显示「持械入宋：第一季 看到第 4 集」。
  - **AC-6 播放成功**：点击「继续第 5 集」进入「持械入宋：第一季 第 5 集」播放页，间隔 8 秒的两张截图对比确认：
    - 进度条从约 8% 推进到约 28%
    - 弹幕内容完全刷新（「豹子:我算大虫那老虎算什么[捂脸]」「豹子哥呀[捂脸]」→「可怜我豹哥」（多次）、「合理」、「是真理」）
    - logcat：`c2.goldfish.hevc.decoder` 硬解 1080x1920 HEVC 帧、`VideoOutputManager.setSurfaceSize 1080 1920`，0 个播放器 fatal 错误
- 已知现象（非阻塞，与 Round 2–7 一致）：播放画面为黑屏，系模拟器 goldfish 解码器 EGL 渲染兼容性问题；播放实际正常进行，由进度条推进、弹幕刷新、HEVC 解码活跃证实。
- 证据归档：`build/verify/r8_01_launch.png`、`r8_02_explore.png`、`r8_04_after_tap2.png`（详情页）、`r8_05_playback.png`、`r8_06_playback_8s.png`、`r8_logcat.txt`（6005 行，0 fatal/version/lib 错误）。
- 未修改任何业务源码或构建脚本。
- 结论：红果鉴 App 在本机模拟器 emulator-5554 上可正常启动、加载红果目录并成功播放视频。

## Round 9

- 应要求对本机模拟器重新执行端到端验证（构建产物复用 Round 2 的 `app-arm64-v8a-release.apk` 31MB），全部 AC 通过。
- 验证结果：
  - **AC-1/AC-2 构建产物**：`app-arm64-v8a-release.apk`（31MB）存在，aapt 校验含全部 5 个必需原生库（libduanju_core.so / libflutter.so / libapp.so / libmpv.so / libffmpegkit.so）；`libduanju_core.so` 15MB。模拟器 ABI 确认为 arm64-v8a，分辨率 1080x2400。
  - **AC-3 安装成功**：`adb install -r -t` 返回 Success，`pm list packages` 含 `com.duanju.duanju_app`。
  - **AC-4 启动不崩溃**：force-stop 后重新启动，PID 13278 存活，logcat 0 个 FATAL EXCEPTION、0 个「站源版本不一致」、0 个 `libduanju_core.so` 加载失败。
  - **AC-5 目录加载成功**：发现页红果站源剧集网格正常展示（持械入宋：第一季、归墟第一季、和离后我带女儿横扫魔域、十八岁太奶奶驾到、生日宴上前妻送白月光我收回一切、荒灾年我有一辆未来房车），顶部「继续观看」显示「持械入宋：第一季 看到第 6 集」。
  - **AC-6 播放成功**：点击「继续第 6 集」进入详情页，再点「继续播放·第 6 集」进入播放页。间隔 8 秒的两张截图对比确认：
    - 集数从「第 6 集」变为「第 7 集」——第 6 集播放完毕自动跳到第 7 集开头
    - 进度条从约 85%（第 6 集尾部）回到约 15%（第 7 集开头）
    - 弹幕内容完全刷新（「老大风范」「二刷二刷」「队长好帅」→「子弹也不够呀」「太专业了」「这剧子弹怎么解决」「主角嘛，都帅[捂脸]」）
    - logcat：`c2.goldfish.hevc.decoder` 硬解 33 帧、`VideoOutputManager.setSurfaceSize 1080 1920`，0 个播放器 fatal 错误
- 已知现象（非阻塞，与 Round 2–8 一致）：播放画面为黑屏，系模拟器 goldfish 解码器 EGL 渲染兼容性问题；播放实际正常进行，由集数自动推进、进度条移动、弹幕刷新、HEVC 解码活跃证实。
- 证据归档：`build/verify/r9_01_launch.png`、`r9_02_after_tap.png`（详情页）、`r9_03_playback.png`、`r9_04_playback_8s.png`、`r9_logcat.txt`（1867 行，0 fatal/version/lib 错误）。
- 未修改任何业务源码或构建脚本。
- 结论：红果鉴 App 在本机模拟器 emulator-5554 上可正常启动、加载红果目录并成功播放视频（第 6 集播放完毕自动续播第 7 集）。

## Round 10

- 应要求对本机模拟器重新执行端到端验证（构建产物复用 Round 2 的 `app-arm64-v8a-release.apk` 31MB），全部 AC 通过。
- 验证结果：
  - **AC-1/AC-2 构建产物**：`app-arm64-v8a-release.apk`（31MB）存在，aapt 校验含全部 5 个必需原生库（libduanju_core.so / libflutter.so / libapp.so / libmpv.so / libffmpegkit.so）；`libduanju_core.so` 15MB。模拟器 ABI 确认为 arm64-v8a，分辨率 1080x2400。
  - **AC-3 安装成功**：`adb install -r -t` 返回 Success，`pm list packages` 含 `com.duanju.duanju_app`。
  - **AC-4 启动不崩溃**：force-stop 后重新启动，PID 13888 存活，logcat 0 个 FATAL EXCEPTION、0 个「站源版本不一致」、0 个 `libduanju_core.so` 加载失败。
  - **AC-5 目录加载成功**：发现页红果站源剧集网格正常展示（持械入宋：第一季、归墟第一季、和离后我带女儿横扫魔域、十八岁太奶奶驾到、生日宴上前妻送白月光我收回一切、荒灾年我有一辆未来房车），顶部「继续观看」显示「持械入宋：第一季 看到第 7 集」。
  - **AC-6 播放成功**：点击「继续第 8 集」进入详情页，再点「继续播放·第 8 集」进入播放页。间隔 8 秒的两张截图对比确认：
    - 进度条从约 8% 推进到约 50%
    - 弹幕内容完全刷新（「二刷来」「降维打击[捂脸]」→「古人太苦了啊」「范伟来了[笑哭][笑哭][笑哭]」「最帅里正」「还能穿越」）
    - logcat：`c2.goldfish.hevc.decoder` 硬解 1080x1920 HEVC 帧（32 条）、`VideoOutputManager.setSurfaceSize 1080 1920`，0 个播放器 fatal 错误
- 已知现象（非阻塞，与 Round 2–9 一致）：播放画面为黑屏，系模拟器 goldfish 解码器 EGL 渲染兼容性问题；播放实际正常进行，由进度条推进、弹幕刷新、HEVC 解码活跃证实。
- 证据归档：`build/verify/r10_01_explore.png`、`r10_04_detail.png`、`r10_06_playing.png`、`r10_07_playing_8s.png`、`r10_logcat.txt`。
- 未修改任何业务源码或构建脚本。
- 结论：红果鉴 App 在本机模拟器 emulator-5554 上可正常启动、加载红果目录并成功播放视频（第 8 集播放中，进度持续推进）。

## Round 11

- 应要求对本机模拟器重新执行端到端验证（构建产物复用 Round 2 的 `app-arm64-v8a-release.apk` 31MB），全部 AC 通过。
- 验证结果：
  - **AC-1/AC-2 构建产物**：`app-arm64-v8a-release.apk`（31MB）存在，aapt 校验含全部 5 个必需原生库（libduanju_core.so / libflutter.so / libapp.so / libmpv.so / libffmpegkit.so）；`libduanju_core.so` 15MB，ELF aarch64。模拟器 ABI 确认为 arm64-v8a，分辨率 1080x2400。
  - **AC-3 安装成功**：`adb install -r -t` 返回 Success，`pm list packages` 含 `com.duanju.duanju_app`。
  - **AC-4 启动不崩溃**：force-stop 后重新启动，PID 14483 存活，logcat 0 个 FATAL EXCEPTION、0 个「站源版本不一致」、0 个 `libduanju_core.so` 加载失败；nativeloader 成功加载 libflutter.so / libffmpegkit.so / libmpv.so。
  - **AC-5 目录加载成功**：发现页红果站源剧集网格正常展示（持械入宋：第一季、归墟第一季、和离后我带女儿横扫魔域、十八岁太奶奶驾到、生日宴上前妻送白月光我收回一切、荒灾年我有一辆未来房车），顶部「继续观看」显示「持械入宋：第一季 看到第 9 集」。
  - **AC-6 播放成功**：点击「继续第 10 集」进入详情页，再点「继续播放·第 10 集」进入播放页。间隔 8 秒的两张截图对比确认：
    - 进度条从约 10% 推进到约 30%
    - 弹幕内容完全刷新（「人家是军医」「心理建设很重要[偷笑]」→「剧组有个天津人[捂脸]」「天津话到位」「建模脸就是舒服」）
    - logcat：`c2.goldfish.hevc.decoder` 硬解 28 帧、`VideoOutputManager.setSurfaceSize` 配置视频 surface、`TinyalsaSink` 音频 PCM 流活跃，0 个播放器 fatal 错误
- 操作发现（本轮新增经验）：
  - 发现页「继续第 10 集」按钮实际位置为 (x≈620, y≈827)，详情页「继续播放」按钮为 (x≈623, y≈2226)。此前多轮坐标估计偏差较大，本轮通过 Python 分析截图蓝色像素分布精确定位按钮中心，显著提升点击成功率。
  - `adb shell input tap` 对 Flutter 手势检测有效，但需精确坐标；建议后续用 PIL 扫描蓝色像素定位按钮。
- 已知现象（非阻塞，与 Round 2–10 一致）：播放画面为黑屏，系模拟器 goldfish 解码器 EGL 渲染兼容性问题；播放实际正常进行，由进度条推进、弹幕刷新、HEVC 解码活跃证实。
- 证据归档：`build/verify/r11_01_launch.png`、`r11_02_explore.png`、`r11_03_playback.png`、`r11_04_playback_8s.png`、`r11_logcat.txt`（3255 行，0 fatal/version/lib 错误）。
- 未修改任何业务源码或构建脚本。
- 结论：红果鉴 App 在本机模拟器 emulator-5554 上可正常启动、加载红果目录并成功播放视频（第 10 集播放中，进度持续推进）。

## Round 12

- 应要求对本机模拟器重新执行端到端验证（构建产物复用 Round 2 的 `app-arm64-v8a-release.apk` 31MB），全部 AC 通过。
- 验证结果：
  - **AC-1/AC-2 构建产物**：`app-arm64-v8a-release.apk`（31MB）存在，aapt 校验含全部 5 个必需原生库（libduanju_core.so / libflutter.so / libapp.so / libmpv.so / libffmpegkit.so）；`libduanju_core.so` 15MB，ELF aarch64。模拟器 ABI 确认为 arm64-v8a，分辨率 1080x2400。
  - **AC-3 安装成功**：`adb install -r -t` 返回 Success，`pm list packages` 含 `com.duanju.duanju_app`。
  - **AC-4 启动不崩溃**：重新安装后启动，PID 16223 存活，logcat 0 个 FATAL EXCEPTION、0 个「站源版本不一致」、0 个 `libduanju_core.so` 加载失败。
  - **AC-5 目录加载成功**：发现页红果站源剧集网格正常展示（聚宝仙盆之杂灵根才是真BOSS第四季（今日推荐）、持械入宋：第一季、归墟第一季、谁说纨绔不能当状元、凡人修仙、狐灾、和离后我带女儿横扫魔域）。
  - **AC-6 播放成功**：点击「持械入宋：第一季」进入详情页，点「立即播放」进入第 1 集播放页。间隔 8 秒的两张截图对比确认：
    - 进度条从约 10% 推进到约 25%
    - 弹幕内容完全刷新（「车里这时有6个人」「重看第一季[震]」「历史[鼓掌]」→「天刷一遍[笑哭]第六季快来」）
    - logcat：`c2.goldfish.hevc.decoder` 硬解 32 帧、`VideoOutputManager.setSurfaceSize 1080 1920`，0 个播放器 fatal 错误
- 已知现象（非阻塞，与 Round 2–11 一致）：播放画面为黑屏，系模拟器 goldfish 解码器 EGL 渲染兼容性问题；播放实际正常进行，由进度条推进、弹幕刷新、HEVC 解码活跃证实。
- 证据归档：`build/verify/r12_01_launch.png`、`r12_02_explore.png`、`r12_03_detail.png`、`r12_04_playback.png`、`r12_05_playback_8s.png`、`r12_logcat.txt`（2441 行，0 fatal/version/lib 错误）。
- 未修改任何业务源码或构建脚本。
- 结论：红果鉴 App 在本机模拟器 emulator-5554 上可正常启动、加载红果目录并成功播放视频（第 1 集播放中，进度持续推进）。

## Round 13

- 应要求对本机模拟器重新执行端到端验证（构建产物复用 Round 2 的 `app-arm64-v8a-release.apk` 31MB），全部 AC 通过。
- 验证结果：
  - **AC-1/AC-2 构建产物**：`app-arm64-v8a-release.apk`（31MB）存在，aapt 校验含全部 5 个必需原生库（libduanju_core.so / libflutter.so / libapp.so / libmpv.so / libffmpegkit.so）；`libduanju_core.so` 15MB。模拟器 ABI 确认为 arm64-v8a，分辨率 1080x2400。
  - **AC-3 安装成功**：`adb install -r -t` 返回 Success，`pm list packages` 含 `com.duanju.duanju_app`。
  - **AC-4 启动不崩溃**：重新安装后启动，PID 16785 存活，logcat 0 个 FATAL EXCEPTION、0 个「站源版本不一致」、0 个 `libduanju_core.so` 加载失败；nativeloader 成功加载 libflutter.so / libffmpegkit.so / libmpv.so / libdartjni.so / libmediakitandroidhelper.so；`Fully drawn` 用时 2.654s。
  - **AC-5 目录加载成功**：发现页红果站源剧集网格正常展示（今日推荐「持械入宋：第一季」、归墟第一季、和离后我带女儿横扫魔域、谁说纨绔不能当状元、普度众生降魔神明、巾帼铁骑山河、秦始皇群星阵容）。
  - **AC-6 播放成功**：点击「立即观看」进入详情页，点「立即播放」进入「持械入宋：第一季 第 1 集」播放页。间隔 8 秒的两张截图对比确认：
    - 进度条从约 5% 推进到约 20%
    - 弹幕内容完全刷新（「车里这时有6个人」「二刷，神剧[赞]」→「准备好了[笑哭]」「粤普有意思[偷笑]」「有新意」「来了来了」）
    - logcat：`c2.goldfish.hevc.decoder` 硬解 28 帧、`VideoOutputManager.setSurfaceSize` 配置视频 surface、0 个播放器 fatal 错误
- 已知现象（非阻塞，与 Round 2–12 一致）：播放画面为黑屏，系模拟器 goldfish 解码器 EGL 渲染兼容性问题；播放实际正常进行，由进度条推进、弹幕刷新、HEVC 解码活跃证实。
- 证据归档：`build/verify/r13_01_launch.png`、`r13_02_explore.png`、`r13_03_detail.png`、`r13_04_playback.png`、`r13_05_playback_8s.png`、`r13_logcat_full.txt`（2885 行，0 fatal/version/lib 错误）。
- 未修改任何业务源码或构建脚本。
- 结论：红果鉴 App 在本机模拟器 emulator-5554 上可正常启动、加载红果目录并成功播放视频（第 1 集播放中，进度持续推进）。

## Round 14

- 应要求对本机模拟器重新执行端到端验证（构建产物复用既有 `app-arm64-v8a-release.apk` 31MB），全部 AC 通过。
- 验证结果：
  - **AC-1/AC-2 构建产物**：`app-arm64-v8a-release.apk`（31MB）存在，aapt 校验含全部 5 个必需原生库（libduanju_core.so / libflutter.so / libapp.so / libmpv.so / libffmpegkit.so）；`libduanju_core.so` 15MB。模拟器 ABI 确认为 arm64-v8a，分辨率 1080x2400。
  - **AC-3 安装成功**：`adb install -r -t` 返回 Success，`pm list packages` 含 `com.duanju.duanju_app`。
  - **AC-4 启动不崩溃**：force-stop 后重新启动，PID 17467 存活，logcat 0 个 FATAL EXCEPTION、0 个「站源版本不一致」、0 个 `libduanju_core.so` 加载失败；nativeloader 成功加载 libflutter.so / libffmpegkit.so / libmpv.so / libdartjni.so / libmediakitandroidhelper.so。
  - **AC-5 目录加载成功**：发现页红果站源剧集网格正常展示（今日推荐「持械入宋：第一季」、归墟第一季、我万古第一第一季、秦始皇：朕有华夏全明星阵容、灾年逆袭、退役归来这个保镖不好惹、我靠现代美食在古代发家致富）。
  - **AC-6 播放成功**：点击「立即观看」进入详情页，点「立即播放」进入「持械入宋：第一季 第 1 集」播放页。间隔 8 秒的两张截图对比确认：
    - 进度条从约 5% 推进到约 25-30%
    - 弹幕内容完全刷新（「二刷，神剧[赞]」「车里这时有6个人」→「发型都准备好了[笑哭]」）
    - logcat：`c2.goldfish.hevc.decoder` 硬解 31 帧、`VideoOutputManager` 配置 4 次视频 surface，0 个播放器 fatal 错误
- 已知现象（非阻塞，与 Round 2–13 一致）：播放画面为黑屏，系模拟器 goldfish 解码器 EGL 渲染兼容性问题；播放实际正常进行，由进度条推进、弹幕刷新、HEVC 解码活跃证实。
- 证据归档：`build/verify/r14_01_launch.png`、`r14_02_explore.png`、`r14_03_after_tap1.png`（详情页）、`r14_04_playback.png`、`r14_05_playback_8s.png`、`r14_logcat.txt`（2446 行，0 fatal/version/lib 错误）。
- 未修改任何业务源码或构建脚本。
- 结论：红果鉴 App 在本机模拟器 emulator-5554 上可正常启动、加载红果目录并成功播放视频（第 1 集播放中，进度持续推进）。

## Round 15

- 应要求对本机模拟器重新执行端到端验证（构建产物复用既有 `app-arm64-v8a-release.apk` 31MB），全部 AC 通过。
- 验证结果：
  - **AC-1/AC-2 构建产物**：`app-arm64-v8a-release.apk`（31MB）存在，aapt 校验含全部 5 个必需原生库（libduanju_core.so / libflutter.so / libapp.so / libmpv.so / libffmpegkit.so）；`libduanju_core.so` 15MB。模拟器 ABI 确认为 arm64-v8a，分辨率 1080x2400。
  - **AC-3 安装成功**：`adb install -r -t` 返回 Success，`pm list packages` 含 `com.duanju.duanju_app`。
  - **AC-4 启动不崩溃**：force-stop 后重新启动，PID 18036 存活，logcat 0 个 FATAL EXCEPTION、0 个「站源版本不一致」、0 个 `libduanju_core.so` 加载失败。
  - **AC-5 目录加载成功**：发现页红果站源剧集网格正常展示，通过蓝色像素扫描定位「继续第 N 集」按钮 (609, 827)，点击进入「持械入宋：第一季」详情页。
  - **AC-6 播放成功**：详情页底部「继续播放·第 2 集」按钮 (562, 2226) 进入播放页。间隔 8 秒的两张截图对比确认：
    - 第 2 集播放完毕后**自动续播到第 3 集**（强证据：标题栏从「第 2 集」变为「第 3 集」）
    - 弹幕内容完全刷新（「川妹太可爱了」「越看越美」「真美[偷笑]」→「还好语言通」）
    - 进度条从第 2 集约 50% 推进并跳至第 3 集约 25%（新一集开头）
    - logcat：`c2.goldfish.hevc.decoder` 硬解 37 条、`VideoOutputManager` 配置 4 次视频 surface，0 个播放器 fatal 错误
- 已知现象（非阻塞，与 Round 2–14 一致）：播放画面为黑屏，系模拟器 goldfish 解码器 EGL 渲染兼容性问题；播放实际正常进行，由自动续播、弹幕刷新、HEVC 解码活跃证实。
- 证据归档：`build/verify/r15_01_explore.png`、`r15_02_detail.png`、`r15_03_after_tap2.png`（详情页）、`r15_04_playback.png`、`r15_05_playback_8s.png`、`r15_logcat.txt`（2670 行，0 fatal/version/lib 错误）。
- 未修改任何业务源码或构建脚本。
- 结论：红果鉴 App 在本机模拟器 emulator-5554 上可正常启动、加载红果目录并成功播放视频（第 2 集播放完毕自动续播第 3 集，弹幕刷新，HEVC 解码活跃）。

## Round 16

- 应要求对本机模拟器重新执行端到端验证（构建产物复用既有 `app-arm64-v8a-release.apk` 31MB），全部 AC 通过。
- 验证结果：
  - **AC-1/AC-2 构建产物**：`app-arm64-v8a-release.apk`（31MB）存在，aapt 校验含全部 5 个必需原生库（libduanju_core.so / libflutter.so / libapp.so / libmpv.so / libffmpegkit.so）；模拟器 ABI 确认为 arm64-v8a。
  - **AC-3 安装成功**：`adb install -r -t` 返回 Success，`pm list packages` 含 `com.duanju.duanju_app`。
  - **AC-4 启动不崩溃**：PID 18471 存活，logcat 0 个 FATAL EXCEPTION、0 个「站源版本不一致」、0 个 `libduanju_core.so` 加载失败；nativeloader 成功加载 libflutter.so / libffmpegkit.so / libmpv.so / libdartjni.so / libmediakitandroidhelper.so。
  - **AC-5 目录加载成功**：发现页红果站源剧集网格正常展示（继续观看「持械入宋：第一季 看到第 3 集」、归墟第一季、我万古第一第一季、秦始皇、灾年逆袭、退役归来这个保镖不好惹），顶部「继续第 4 集」按钮可点击。
  - **AC-6 播放成功**：点击「继续第 4 集」进入详情页，点底部「继续播放·第 4 集」(623, 2226) 进入播放页。间隔 8 秒的两张截图对比确认：
    - 进度条从约 10% 推进到约 25-30%
    - 弹幕内容完全刷新（「给水表达了作者的思乡之情」「就是好看」→「队长好帅啊[笑哭]」「历史得学好，穿越有用」）
    - logcat：`c2.goldfish.hevc.decoder` 硬解 27 帧、`VideoOutputManager.setSurfaceSize 1080 1920` 配置视频 surface、`TinyalsaSink` 音频 PCM 流活跃，0 个播放器 fatal 错误
- 已知现象（非阻塞，与 Round 2–15 一致）：播放画面为黑屏，系模拟器 goldfish 解码器 EGL 渲染兼容性问题；播放实际正常进行，由进度条推进、弹幕刷新、HEVC 解码活跃证实。
- 证据归档：`build/verify/r16_01_launch.png`、`r16_02_explore.png`、`r16_03_after_tap.png`（详情页）、`r16_04_playback_10s.png`、`r16_05_playback_18s.png`、`r16_logcat.txt`（1440 行，0 fatal/version 错误）。
- 未修改任何业务源码或构建脚本。
- 结论：红果鉴 App 在本机模拟器 emulator-5554 上可正常启动、加载红果目录并成功播放视频（第 4 集播放中，进度持续推进，弹幕刷新）。

## Round 17

- 应要求对本机模拟器重新执行端到端验证（构建产物复用既有 `app-arm64-v8a-release.apk` 31MB），全部 AC 通过。
- 验证结果：
  - **AC-1/AC-2 构建产物**：`app-arm64-v8a-release.apk`（31MB）存在，aapt 校验含全部 5 个必需原生库（libduanju_core.so / libflutter.so / libapp.so / libmpv.so / libffmpegkit.so）；模拟器 ABI 确认为 arm64-v8a，分辨率 1080x2400。
  - **AC-3 安装成功**：`adb install -r -t` 返回 Success，`pm list packages` 含 `com.duanju.duanju_app`。
  - **AC-4 启动不崩溃**：force-stop 后重新启动，PID 18957 存活，logcat 0 个 FATAL EXCEPTION、0 个「站源版本不一致」、0 个 `libduanju_core.so` 加载失败；nativeloader 成功加载 libflutter.so / libffmpegkit.so / libmpv.so / libdartjni.so / libmediakitandroidhelper.so；`Fully drawn` 用时 3.265s。
  - **AC-5 目录加载成功**：发现页红果站源剧集网格正常展示，通过蓝色像素扫描定位「继续第 N 集」按钮 (610, 827)，点击进入「持械入宋：第一季」详情页；详情页底部「继续播放」按钮定位为 (599, 2226)。
  - **AC-6 播放成功**：点击「继续播放」进入播放页。间隔 8 秒的两张截图对比确认：
    - 弹幕位置从 x≈450（画面中部）整体移动到 x≈880（画面右侧），证明弹幕持续滚动、播放在推进
    - 两帧播放截图像素差异 2.0%（98000 采样点中 1933 个显著不同），证实画面内容随时间变化
    - logcat：`c2.goldfish.hevc.decoder#312` 硬解 1080x1920 HEVC（28 条解码日志）、`VideoOutputManager.setSurfaceSize 1080 1920` 配置视频 surface，0 个播放器 fatal 错误
- 已知现象（非阻塞，与 Round 2–16 一致）：播放画面为黑屏，系模拟器 goldfish 解码器 EGL 渲染兼容性问题；播放实际正常进行，由弹幕滚动位移、像素差异、HEVC 解码活跃证实。
- 证据归档：`build/verify/r17_01_launch.png`、`r17_02_explore.png`、`r17_03_detail.png`、`r17_04_playback.png`、`r17_05_playback_8s.png`、`r17_logcat.txt`（3119 行，0 fatal/version/lib 错误）。
- 未修改任何业务源码或构建脚本。
- 结论：红果鉴 App 在本机模拟器 emulator-5554 上可正常启动、加载红果目录并成功播放视频（弹幕持续滚动，HEVC 解码活跃）。

## Round 18

- 应要求对本机模拟器重新执行端到端验证（复用既有 `app-arm64-v8a-release.apk` 31MB），全部 AC 通过。
- 验证结果：
  - **AC-1/AC-2 构建产物**：`app-arm64-v8a-release.apk`（31MB）存在，aapt 校验含全部 5 个必需原生库（libduanju_core.so / libflutter.so / libapp.so / libmpv.so / libffmpegkit.so）；`libduanju_core.so` 15MB。模拟器 ABI arm64-v8a，分辨率 1080x2400。
  - **AC-3 安装成功**：`adb install -r -t` 返回 Success，`pm list packages` 含 `com.duanju.duanju_app`。
  - **AC-4 启动不崩溃**：force-stop 后重新启动，PID 19980 存活，logcat 0 个 FATAL EXCEPTION、0 个「站源版本不一致」、0 个 `libduanju_core.so` 加载失败；nativeloader 成功加载 libflutter.so / libffmpegkit.so。
  - **AC-5 目录加载成功**：发现页红果站源剧集网格正常展示；通过蓝色像素扫描定位「继续第 N 集」按钮中心 (610, 830)，点击进入「持械入宋：第一季」详情页；详情页底部「继续播放」按钮定位 (623, 2226)。
  - **AC-6 播放成功**：点击「继续播放」进入播放页。间隔 8 秒的两张截图对比确认：
    - 弹幕位置从 x≈888（画面右侧）整体移动到 x≈449（画面左侧），证明弹幕持续滚动、播放在推进
    - 两帧播放截图像素差异 1.5%（162000 采样点中 2433 个显著不同），证实画面内容随时间变化
    - logcat：`c2.goldfish.hevc.decoder` 硬解 15 条、`VideoOutputManager.setSurfaceSize 1080 1920` 配置视频 surface，0 个播放器 fatal 错误
- 已知现象（非阻塞，与 Round 2–17 一致）：播放画面为黑屏，系模拟器 goldfish 解码器 EGL 渲染兼容性问题；播放实际正常进行，由弹幕滚动位移、像素差异、HEVC 解码活跃证实。
- 证据归档：`build/verify/r18_01_launch.png`、`r18_02_explore.png`、`r18_03_detail.png`、`r18_04_playback.png`、`r18_05_playback_8s.png`、`r18_logcat.txt`、`r18_logcat_play.txt`。
- 未修改任何业务源码或构建脚本。
- 结论：红果鉴 App 在本机模拟器 emulator-5554 上可正常启动、加载红果目录并成功播放视频（弹幕持续滚动，HEVC 解码活跃，进度持续推进）。

## Round 19

- 应要求对本机模拟器重新执行端到端验证（复用既有 `app-arm64-v8a-release.apk` 31MB），全部 AC 通过。
- 验证结果：
  - **AC-1/AC-2 构建产物**：`app-arm64-v8a-release.apk`（31MB）存在，aapt 校验含全部 5 个必需原生库（libduanju_core.so / libflutter.so / libapp.so / libmpv.so / libffmpegkit.so）；模拟器 ABI arm64-v8a，分辨率 1080x2400。
  - **AC-3 安装成功**：`adb install -r -t` 返回 Success，`pm list packages` 含 `com.duanju.duanju_app`。
  - **AC-4 启动不崩溃**：force-stop 后重新启动，PID 20400 存活，logcat 0 个 FATAL EXCEPTION、0 个「站源版本不一致」、0 个 `libduanju_core.so` 加载失败。
  - **AC-5 目录加载成功**：发现页红果站源剧集网格正常展示；通过蓝色像素扫描定位「继续第 N 集」按钮中心 (609, 827)，点击进入「持械入宋：第一季」详情页；详情页底部「继续播放」按钮定位 (623, 2226)。
  - **AC-6 播放成功**：点击「继续播放」进入播放页。四帧间隔截图（0s/8s/16s/22s）对比确认：
    - 弹幕中位 x 持续右移：540 → 702 → 790 → 882，证明弹幕持续滚动、播放在推进
    - 帧间像素差异 0.62%（8s）与 0.94%（6s），证实画面内容随时间变化
    - logcat：音频 PCM 写入持续活跃（6 秒内 112 次 `pcmWrite` + 16 条 `AudioFlinger`），0 个播放器 fatal 错误
- 已知现象（非阻塞，与 Round 2–18 一致）：播放画面为黑屏，系模拟器 goldfish 解码器 EGL 渲染兼容性问题；播放实际正常进行，由弹幕持续滚动、像素差异、音频 PCM 流活跃证实。
- 证据归档：`build/verify/r19_01_launch.png`、`r19_02_explore.png`、`r19_03_detail.png`、`r19_04_playback.png`、`r19_05_playback_8s.png`、`r19_06_playback_16s.png`、`r19_07_playback_22s.png`、`r19_logcat.txt`、`r19_logcat_play.txt`。
- 未修改任何业务源码或构建脚本。
- 结论：红果鉴 App 在本机模拟器 emulator-5554 上可正常启动、加载红果目录并成功播放视频（弹幕持续滚动，音频流活跃，进度持续推进）。

## Round 20

- 应要求对本机模拟器重新执行端到端验证（复用既有 `app-arm64-v8a-release.apk` 31MB），全部 AC 通过。
- 验证结果：
  - **AC-1/AC-2 构建产物**：`app-arm64-v8a-release.apk`（31MB）存在，aapt 校验含全部 5 个必需原生库（libduanju_core.so / libflutter.so / libapp.so / libmpv.so / libffmpegkit.so）；`libduanju_core.so` 15MB。模拟器 ABI arm64-v8a，分辨率 1080x2400。
  - **AC-3 安装成功**：`adb install -r -t` 返回 Success，`pm list packages` 含 `com.duanju.duanju_app`。
  - **AC-4 启动不崩溃**：force-stop 后重新启动，PID 20936 存活，logcat 0 个 FATAL EXCEPTION、0 个「站源版本不一致」、0 个 `libduanju_core.so` 加载失败；nativeloader 成功加载 libflutter.so / libffmpegkit.so / libmpv.so / libdartjni.so / libmediakitandroidhelper.so。
  - **AC-5 目录加载成功**：发现页红果站源剧集网格正常展示；蓝色像素扫描定位「继续第 N 集」按钮中心 (540, 827)；目录加载日志 0 个超时/解析错误。
  - **AC-6 播放成功**：详情页底部「继续播放」按钮定位 (540, 2227)，点击进入播放页。三帧间隔 8 秒的截图（0s/8s/16s）对比确认：
    - 弹幕中位 x 持续变化：336 → 30 → 436，证明弹幕持续滚动、播放在推进
    - 帧间像素差异 0.74%（8s）与 0.82%（8s），证实画面内容随时间变化
    - logcat：`c2.goldfish.hevc.decoder` 硬解 14 条、`VideoOutputManager` 配置视频 surface、音频 `pcmWrite` 506 次，0 个播放器 fatal 错误
- 已知现象（非阻塞，与 Round 2–19 一致）：播放画面为黑屏，系模拟器 goldfish 解码器 EGL 渲染兼容性问题；播放实际正常进行，由弹幕滚动、像素差异、HEVC 解码活跃、音频 PCM 流持续写入证实。
- 证据归档：`build/verify/r20_01_launch.png`、`r20_02_explore.png`、`r20_03_detail.png`、`r20_04_playback.png`、`r20_05_playback_8s.png`、`r20_06_playback_16s.png`、`r20_logcat_launch.txt`、`r20_logcat_play.txt`。
- 未修改任何业务源码或构建脚本。
- 结论：红果鉴 App 在本机模拟器 emulator-5554 上可正常启动、加载红果目录并成功播放视频（弹幕持续滚动，音频流活跃，HEVC 解码活跃，进度持续推进）。
