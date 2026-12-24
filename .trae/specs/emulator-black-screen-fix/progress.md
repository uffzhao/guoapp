# Progress - 模拟器视频黑屏根因定位与跨端修复

## Round 1（Spec Phase，2026-11-05）

- 产出规划文档：spec.md、tasks.md（目录 `.trae/specs/emulator-black-screen-fix/`），未改动任何业务源码。
- 用户诉求与设备口径：解释“模拟器播放黑屏、真机正常”的原因并修复；模拟器只用本机模拟器，真机只用当前 USB 连接电脑的手机。
- 关键代码勘察：
  - 播放链路 media_kit 1.2.6 / media_kit_video 2.0.1（libmpv `vo=gpu`，经 Surface/wid 上屏到 Flutter 外部纹理）。
  - `lib/playback_session.dart:430-466` `_configure()`：Android 默认 `televisionDecoder=optimized` → `hwdec=auto-safe`；已存在 `mediacodec-copy`（硬解兼容）与 `no`（软解）两档。
  - `MainActivity.kt` 的 `duanju/device` 通道 `deviceInfo` 现仅返回 `{television,version}`，可扩展 `emulator`；已有 `compatibleRendering`（`--enable-impeller=false`）兼容开关先例。
  - `lib/app_device.dart` `AppDevice.detect()` 是模拟器标记的贯通点；设置页已有三档解码器 UI。
- 根因（有日志支撑，实现阶段用矩阵最终确认）：模拟器 gfxstream 虚拟 GPU + goldfish 软解 HEVC，在默认 hwdec 的解码输出→libmpv EGL/外部纹理互操作上失败。证据：`c2.goldfish.hevc.decoder` 运行、`VideoOutputManager.setSurfaceSize 1080 1920`/`wid=15398`、反复 `MediaCodec discarded an unknown buffer`、goldfish 组件卸载、`GFXSTREAM egl.cpp 0x3004 EGL_BAD_ATTRIBUTE`（归档日志 68 次）；而进度/弹幕/音频/Flutter UI 全部正常。真机 Adreno 660 的 EGL/MediaCodec Surface 互操作完整，故正常出画。
- 两个独立处置杠杆：A) 模拟器 `-gpu host/angle_indirect/swiftshader_indirect`（零代码）；B) 模拟器下把 hwdec 默认回退为 `no`/`mediacodec-copy`（应用内，严格门控、尊重用户手动选择）。
- 环境事实：AVD `Medium_Phone_API_36.1`（android-36.1 playstore arm64-v8a，`hw.gpu.mode=auto`）当前关机；当前在线真机序列号 `TVG0222711002476`（BAL-AL00，Adreno 660，GLES 3.2）。早前会话出现过 GRL-AL10，实现阶段以实测 `adb devices` 为准。
- 关键决策：优先零代码环境方案，证据不足才加模拟器专用应用回退；真机路径必须逐行等价、保持硬解；出画判定改用客观像素指标（亮度/方差/相邻帧差异）+ 截图复核。
- 开放问题（Task 2 矩阵回答）：单改 hwdec 是否即可出画，还是必须同时换 `-gpu`；各 GPU 模式在 Apple Silicon 的可用性与帧率；软解性能下限与是否需降清晰度。
- 下一步：进入 Implementation Phase，从 Task 1 环境/基线核验起步，先跑 Task 2 GPU×hwdec 对照矩阵，再决定 Task 3（环境方案）与 Task 4/5（模拟器检测+回退）的最终组合，并做 Task 7 双端回归。

## Round 2（Implementation，2026-11-05）— Task 1 完成：环境与黑屏基线核验

- 设备口径按用户重申执行：模拟器只用本机 AVD `Medium_Phone_API_36.1`（emulator-5554），真机只用 USB 连接手机（本轮序列号 TVG0222711002476，HUAWEI BAL-AL00 / Adreno 660），未用任何替代设备。
- 环境核验：双端同时在线；AVD 配置实测 `hw.gpu.enabled=yes / hw.gpu.mode=auto`、arm64-v8a、android-36.1 playstore；宿主机渲染器为 Apple M4 Pro 的 Emulator OpenGL ES Translator（gfxstream）。APK（32MB）经 aapt 校验含 libduanju_core/libflutter/libapp/libmpv/libffmpegkit 五库；`libduanju_core.so` 15.6MB 在位。
- 基线复现（现有 release 构建，未改业务代码）：《持械入宋：第一季》第 12 集 HEVC 1080x1920。logcat 失效序列与 R20 同构——`c2.goldfish.hevc.decoder` 建立 → `VideoOutputManager.setSurfaceSize 1080 1920/onSurfaceAvailable/VideoOutput.Resize` → 4 次 `MediaCodec discarded an unknown buffer` → goldfish 组件 `unloading dll` → 渲染线程 `GFXSTREAM egl.cpp(1722) 0x3004 EGL_BAD_ATTRIBUTE`×2；0 FATAL、0 站源版本错误；PID 3900 稳定。
- 像素量化（新建可复用脚本 `build/verify/bsf/pixel_metrics.py`，中央视频区 box=(75,600,1004,1992)）：6 帧（每 2 秒）`mean_luma=0.00/std=0.00/frame_diff=0.00`，视频区纯黑且零变化；进度条滑块 x 195→205→213→221→231→241 单调推进，弹幕滚动、音频日志 749 行——黑屏被客观量化，播放确实进行。
- 运维插曲：`/usr/bin/python3` 与 `/usr/bin/git`（Xcode CLT shim）本轮会话中途被 license 门控拦截（疑似后台 CLT/Xcode 更新）；改用 uv 隔离环境 `build/verify/bsf/.venv`（Python 3.12 + Pillow 13）与 `/opt/homebrew/bin/git`（2.53.0）绕过，回退路径均写入 AGENTS.md。提交用 Homebrew git 完成。
- 文档：AGENTS.md 新增「模拟器视频黑屏排查」小节（现象/基线证据/根因假设/两个处置杠杆/设备口径）与像素分析环境说明；证据清单见 `build/verify/bsf/README.md`（该目录在 build/ 下，gitignore，不入库）。
- 决策：默认 mpv 日志级别下无 hwdec/vo 明细，Task 2 矩阵开始时再临时提升并收尾还原；本轮保持模拟器开机（auto 模式），下轮直接进入 Task 2 GPU×hwdec 对照矩阵，GPU 模式切换需关机冷启动。
- 下一步：Task 2——`-gpu auto/host/angle_indirect/swiftshader_indirect` × `hwdec auto-safe/mediacodec-copy/no` 受控矩阵，产出 `build/verify/bsf/matrix.md`，回答 spec Open Questions。

## Round 3（Implementation，2026-11-05）— Task 2 完成：GPU×hwdec 受控矩阵（12/12），根因修正为 EGL context 创建失败

- 设备口径：模拟器仅用本机 `Medium_Phone_API_36.1`（emulator-5554，android-36.1 playstore arm64-v8a），四种 GPU 模式均以 `-no-snapshot-load/save` 冷启动；真机本轮不参与（保持 USB 在线，留待 Task 7）。
- 实验执行：4 GPU（auto/host/angle_indirect/swiftshader_indirect）× 3 hwdec（optimized=auto-safe / hardware=mediacodec-copy / software=no）= 12 组合，每组固定《持械入宋：第一季》一集（19/20/15/16），起播后 12 秒 6 帧 + 全量 logcat（临时插桩 MPVLogLevel.v 转发 tag=mpvdiag）+ 计数 + SurfaceFlinger latency。脚本 matrix_boot.sh/matrix_run.sh/matrix_all.sh，证据 `build/verify/bsf/matrix/<gpu>_<hwdec>/`，结论表 `build/verify/bsf/matrix.md`。
- 核心发现（颠覆 spec 原假设）：12 组全部黑屏（视频区 mean/std/diff 全 0，已人眼复核代表帧）。真正共因是 libmpv `vo/gpu/opengl` 在 media_kit_video 的 wid Surface 上创建 GLES 2.x EGL context 100% 失败：`EGL_VERSION=1.4 Android META-EGL/EGL_VENDOR/EGL_CLIENT_APIS` 查询正常 → `Trying to create GLES 2.x + context.` → fatal `Could not create EGL context for GLES 2.x +!` → `Failed initializing any suitable GPU context!`，全矩阵无成功后的 `GL_VERSION=`；每组伴随 4-5 次 `GFXSTREAM egl.cpp(1722) EGL_BAD_ATTRIBUTE`。Flutter 自身 EGL/UI 全程正常。
- 次生现象澄清：基线所见的 goldfish `discarded an unknown buffer`（4-8 次）+ `unloading dll` 只在硬解两档出现；`hwdec=no` 时日志确认 `vd: Using software decoding.`、goldfish 解码器 0 行、discarded/unloading 清零，但 EGL 仍失败、仍黑屏。硬解互操作不是根因。
- 杠杆裁决：auto≡host（渲染器均 Apple M4 Pro Metal 转换器 GLES3.0，host 参数未被该镜像区别对待）；angle≡swiftshader（均 ANGLE over Vulkan SwiftShader，宣称 GLES3.1，申请 GLES2 仍失败）。零代码 -gpu 方案（Task 3）与单改 hwdec（Task 5 原方案）均不足以出画。
- TR 状态：TR-2.1/2.2/2.4 达成；TR-2.3「至少一个出画组合」如实记为未达成（零出画组合），作为实验发现写入 matrix.md。sf `--latency` 在本镜像只回 refresh period（16666666ns）无帧环，fps 通道失效，改用像素 frame_diff/std + mpv VO 失败日志定性互证。
- 收尾：临时插桩已还原（playback_handle.dart 与 HEAD 逐字一致，grep 无 mpvdiag/TEMP-INSTRUMENT 残留）；重新构建非插桩 release arm64 APK（32.3MB，libduanju_core.so 15.6MB 复用未重编 Go）并重装模拟器；冷启动冒烟 PID 存活、0 FATAL、0 站源错误、0 mpvdiag 日志，发现页网格正常（截图 `build/verify/bsf/post_revert_launch.png`）。
- 文档：tasks.md Task 2 标记 [x] 并新增 Issue 1（EGL context 失败共因 + 复现步骤 + 后续方向 + sf latency 失效备注）；AGENTS.md 黑屏小节更新为矩阵实证根因、已排除杠杆、矩阵复跑方式与测量注意。
- 下一会话建议：先处理 Task 3（按其描述记录「环境方案不足」证据后关闭，不产出推荐启动参数）；随后对 Issue 1 方向做小成本 spike——优先验证 `duanju_rendering` 兼容渲染开关（切 Skia，`--enable-impeller=false`）是否改变 Video 输出 Surface/纹理形态使 mpv 建成上下文，其次研究 mpv gpu-context/GLES 版本属性或 vo=gpu-next；Task 4 模拟器检测作为任何应用内回退的前置可先行。

## Round 4（Implementation，2026-11-05）— Task 3 否定关闭；Task 9 spike：Skia 兼容渲染排除

- 设备口径按用户重申执行：模拟器只用本机 AVD（emulator-5554，本轮 `-gpu auto` 冷启动，Metal 转换器 GLES3.0）；真机 USB 在线（TVG0222711002476/BAL-AL00），本轮不参与。
- Task 3 关闭（否定分支）：矩阵证明无任何 `-gpu` 模式可在默认硬解下出画，TR-3.1 不适用，AGENTS.md 已写明「换 GPU 模式无效」，TR-3.2 以否定形式满足；零代码环境杠杆中仅剩的应用内既有开关转入 Task 9 验证。
- Task 9（Issue 1 候选①）执行：复用 Round 3 还原后的非插桩 release，不改源码、默认 hwdec，仅经设置页翻转既有「兼容渲染模式」（`duanju_rendering` → `getFlutterShellArgs()` 注入 `--enable-impeller=false`）。TR-9.1 客观证据：重启后引擎日志 `[shell.cc(528)] Impeller opt-out deprecated`（`--no-enable-impeller`）+ `[Diary] 渲染: skia` + `D skia` 标签；恢复后回到 `Using the Impeller rendering backend (OpenGLES)`。
- 三单元对照（证据 `build/verify/bsf/spike_skia/`，各含 6 帧/logcat/metrics/counters）：① Impeller + auto-safe（基线）全黑（0/0/0），goldfish×14、discarded×4、unloading×1、EGL_BAD_ATTRIBUTE×2；② Skia + auto-safe 全黑，计数同构（EGL×3）；③ Skia + hwdec=no 全黑，goldfish 0 行、discarded/unloading 清零，但渲染线程仍刷 EGL_BAD_ATTRIBUTE×3。三单元进度条均持续推进、弹幕滚动、0 FATAL。
- 结论：换 Flutter 渲染器（Impeller/Skia）对黑屏零影响；EGL 失败发生在解码之前且与解码器无关。与 Task 2 合并，共因稳定收敛为 libmpv `vo/gpu/opengl` 在 wid Surface 上自建 GLES2 EGL context 失败，已排除 GPU 模式×3、hwdec×3、渲染器×2 共 8+ 个杠杆组合。
- Task 5 前提修正并写入 tasks.md：单靠 hwdec 回退不能出画，任务延后至 Issue 1 候选②有结论后重新定义；Task 4（模拟器检测）不受阻塞可先行。
- 操作经验（已入 AGENTS.md）：发现页「继续第 N 集」胶囊 (620,828) 只进详情页，直接起播用详情页底部条 (623,2226)；设置/解码弹窗/兼容渲染开关坐标已记录；普通 shell 命令里 `nohup emulator &` 会随会话回收进程，须以后台常驻任务启动模拟器。
- 环境复原：解码方式恢复默认、兼容渲染关闭并重启确认 Impeller；应用数据为默认状态；未改任何业务源码（仅文档变更）。
- 下一步（Round 5）：Task 4（Android 模拟器检测，Kotlin `Build.*` 启发式 + Dart `AppDevice.emulator`，带单测）可独立先行；同时为 Issue 1 候选②准备临时插桩构建（MPVLogLevel.v + setProperty），实验 `vo=gpu-next`/`gpu-context`/GLES 版本强制是否能建成 EGL 上下文——这是出画路径目前唯一未验证的应用层杠杆。

## Round 5（Implementation，2026-11-05）— Task 10 spike：mpv 属性级实验成功，模拟器出画路径锁定

- 设备口径按用户重申执行：模拟器只用本机 AVD（emulator-5554，本轮保持 `-gpu auto`），真机 USB 在线（TVG0222711002476/BAL-AL00）但本轮不参与（spike 仅模拟器，真机留待 Task 7）。
- 新增 Task 10（Issue 1 候选②）。预勘察：随包 libmpv v0.36.0 构建串 `-Dlibplacebo=disabled -Dvulkan=disabled` → gpu-next 未编入；`vo_mediacodec_embed` 与 JNI Surface/MediaCodec 胶水在库内；media_kit_video 2.0.1 官方支持 `VideoControllerConfiguration(vo: 'mediacodec_embed')`，widListener 保证 vo=null→surface-size→wid→vo→vid 顺序并对 embed 做 vid 重初始化；自带 `Utils.IsEmulator`（模拟器默认 hwdec=no，但 App `_configure()` 的 auto-safe 会覆盖）。
- 实验（证据 `build/verify/bsf/spike_vo/`，脚本 spike_vo_run.sh）：E1 vo=mediacodec_embed+hwdec=mediacodec **出画成功**——`VO: [mediacodec_embed] 1080x1920 mediacodec`、`Using hardware decoding (mediacodec)`，6/6 帧 mean 43.8–86.0/std 37.0–56.2/diff 34.7–62.3（阈值 12/12/4），chg% 64–90%，人眼复核第 17 集真实画面并自动续播第 18 集；EGL 建上下文失败 0、EGL_BAD_ATTRIBUTE 0、unloading dll 0、FATAL 0，零启动参数。E1a 在 `_configure()` 提前 setProperty vo（wid=0）→ `vo_mediacodec_embed.c:40` WinID 断言 SIGABRT，固化「vo 必须构造期注入」约束。E2 vo=gpu-next → 运行时 `Video output gpu-next not found!` → VO=null 黑屏（0/0/0，进度正常），与 strings 证据互证。
- 机理：MediaCodec 解码后直出到 media_kit wid Surface（SurfaceTexture→Flutter 外部纹理），与 Flutter video_player 同构，整体绕过 Round 3 钉死的 libmpv GLES2 EGL 建上下文失败环节；仍用 goldfish 解码器但为 surface 直出。残余良性噪声：reconfig 时 `setOutputSurface BAD_INDEX`×8、集间切换突发 discarded unknown buffer×4（无 unloading），Task 7 长窗口再确认。
- Task 5 已在 tasks.md 重塑：从「hwdec 回退」改为「模拟器门控的 vo=mediacodec_embed + hwdec=mediacodec 组合」，依赖 Task 4 模拟器标记；真机 vo 默认 gpu 逐行等价；记录 3 个待设计点（hwdec 注入时机、用户显式偏好与 embed 兼容性、FR-5 门控语义）。Issue 1 标注 Round 5 已绕过、解除对 Task 5 的阻塞。
- 收尾：临时插桩（playback_handle.dart MPVLogLevel.v+mpvdiag+MPV_VO、playback_session.dart MPV_EXTRA）已还原，`git diff` 与 HEAD 逐字一致、grep 无残留；重建非插桩 release（libapp.so strings 无 mpvdiag）并重装模拟器，冒烟 PID 稳定、0 FATAL/0 mpvdiag/0 站源错误、发现页网格正常。
- 文档：AGENTS.md 黑屏小节新增可行方案/落地约束/gpu-next 不可用/良性噪声/spike 复跑命令；tasks.md Task 10 [x]、Task 5 前提更新、Issue 1 进展更新。
- 下一步：Round 6 做 Task 4（Android 模拟器检测：Kotlin Build.* 启发式 + AppDevice.emulator + 单测，真机/非 Android 路径安全），随后 Task 5 按重塑方案落地正式门控修复，再进 Task 7 双端对照与 Task 8 收尾。

## Round 6（Implementation，2026-11-05）— Task 4：Android 模拟器检测能力完成

- 设备口径按用户指令执行：模拟器用本机 AVD（emulator-5554，Android 16，arm64-v8a，1080x2400）；真机用 USB 连接的 HUAWEI BAL-AL00（序列号 TVG0222711002476，1188x2790，hardware=qcom）。
- 实现：
  - 新增 [EmulatorDetector.kt](file:///Users/bytedance/Documents/Trae-CN/temp_20261104_01/guoapp/android/app/src/main/kotlin/com/duanju/duanju_app/EmulatorDetector.kt)：纯函数 `detectEmulator(fingerprint, product, model, brand, device, hardware, board, manufacturer)`——`Build.HARDWARE` 命中 goldfish/ranchu/ranchu64/vbox86/vbox86p 即真；否则 7 个字段中 ≥2 个命中 `generic|ranchu|goldfish|sdk_gphone|sdk_google|emulator|vbox|genymotion`（忽略大小写）才判真，单字段命中不误伤真机。
  - [MainActivity.kt](file:///Users/bytedance/Documents/Trae-CN/temp_20261104_01/guoapp/android/app/src/main/kotlin/com/duanju/duanju_app/MainActivity.kt) `duanju/device` → `deviceInfo` 返回新增 `emulator` 布尔，并输出原生日志 `DuanjuDevice: deviceInfo emulator=.. hardware=.. brand=..`（为绕开华为 ROM 对 Dart 日志的抑制，见下）。
  - Dart 链路：`AppDevice.emulator`（detect 解析，缺失/非 bool/非 Android 一律 false）→ main.dart 启动 Diary 追加「设备: 模拟器/真机」+ `_refreshDevice` 比较 → DuanjuApp → AppScope → PlaybackHandle → PlaybackSession（仅注入字段，播放行为本任务不变，Task 5 消费）。
  - 详情页/本地下载页两个起播入口均从 AppScope 取 emulator 传入。
- 测试与门禁（全绿）：
  - Kotlin JVM 单测 `EmulatorDetectorTest` 8 个（含两台设备的真实 getprop 快照：ranchu/goldfish_arm64 判真，HUAWEI/qcom/BAL 判假，字段缺失判假），XML tests=8 failures=0 errors=0；命令 `cd android && JAVA_HOME=17 ./gradlew :app:testDebugUnitTest`（测试报告输出在项目根 `build/app/test-results/`，非 android/app/build）。
  - Dart `test/app_device_test.dart` 7 个（mock MethodChannel + 非 Android 平台覆盖）；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 全量 128 通过；`flutter analyze` No issues found；`native` go test 全过。
  - release arm64 APK（32.3MB，含 5 个必需 so）重建安装成功。
- TR-4.1 双端实证（证据 `build/verify/bsf/task4_device_detect/`）：
  - 模拟器：`I DuanjuDevice: deviceInfo emulator=true hardware=ranchu brand=google` + Dart `[Diary] ... 设备: 模拟器`，发现页红果网格正常，0 FATAL（r6_emu_logcat.txt / r6_emu_launch.png）。
  - 真机：`I DuanjuDevice: deviceInfo emulator=false hardware=qcom brand=HUAWEI`，发现页正常、PID 稳定、0 FATAL（r6_phone_duanjudevice.txt / r6_phone_launch.png）。
- 华为真机经验（已入 AGENTS.md）：① 纯净模式拦截一切安装，链路为 AOSP「继续安装」(852,2621) → AppGallery 未备案页「了解风险」(594,2628) → 勾选「已了解此应用存在风险」(650,2322) →「仍然安装」(594,2628) → 华为帐号密码（需用户输入）；同签名 -r 更新仍走该流程但无需卸载。② 该 ROM 抑制 release 应用的 Dart `debugPrint`（tag=flutter 只见原生插件行），但自定义 tag 的 `android.util.Log.i` 可用 `adb logcat -s DuanjuDevice:I` 读到。③ logd 环形缓冲极小、噪声大，全量 dump 时应用日志会很快被冲掉，证据须启动后立即按 tag 过滤落盘。④ 真机物理分辨率 1188x2790，模拟器坐标不可直接套用。
- 文档：tasks.md Task 4 标记 [x] 并附 TR 证据索引；AGENTS.md 补充 Kotlin 单测命令、华为安装/日志/分辨率操作经验。
- 下一步（Round 7）：Task 5——仅在 `Platform.isAndroid && device.emulator == true && 用户偏好==默认` 时，在 `VideoController` 构造期经 `VideoControllerConfiguration(vo: 'mediacodec_embed', hwdec: 'mediacodec')` 落地出画组合（严禁 wid=0 时提前 setProperty）；真机路径逐行等价；显式软解/硬解偏好必须尊重。随后 Task 7 双端回归、Task 8 收尾。

## Round 7

- **Task 5 完成**：落地模拟器门控的 `vo=mediacodec_embed` + `hwdec=mediacodec` 组合回退，真机路径逐行等价。
- **改动文件**：
  - `lib/playback_session.dart`：抽出纯函数 `resolveHwdec(decoder, isAndroid, isIOS, isMacOS, isWindows, isEmulator)`，仅在 `Android && emulator && optimized` 时回退为 `mediacodec`；`_configure()` 改用该函数，其余分支与原 switch 逐行等价。
  - `lib/ui/player/playback_handle.dart`：`emulator=true` 时在 `VideoController(...)` 构造期注入 `VideoControllerConfiguration(vo: 'mediacodec_embed')`（main + standby 共用 configuration），真机 vo 保持默认 gpu。
  - `test/playback_session_test.dart`：新增 `resolveHwdec` 测试组（6 个用例），覆盖模拟器/真机 × 三档偏好 + iOS/macOS/Windows/Linux 路径。
- **验证**：
  - 单元：`flutter test` 134 通过（含 6 个新增），`cd native && go test ./...` 通过，`flutter analyze` 无新增告警。
  - 模拟器实测（release APK, emulator-5554, 默认 -gpu auto）：`deviceInfo emulator=true`；像素 f1 mean=67.4 std=49.6、f2 mean=52.2 std=37.4 diff=40.4，两帧均「出画」且画面变化；`Could not create EGL context`=0、`EGL_BAD_ATTRIBUTE`=0、`unloading dll`=0、FATAL=0。根因错误归零，黑屏修复生效。
  - 真机逻辑：单测断言 emulator=false 时 optimized→`auto-safe`、hardware→`mediacodec-copy`、software→`no`，与改动前完全一致。
- **设计决策**：
  - hwdec 仍在 `_configure()` 经 setProperty 下发（不依赖 wid，安全）；vo 必须构造期注入（wid=0 时 setProperty('vo') 触发 `vo_mediacodec_embed.c:40` 断言 SIGABRT）。
  - 用户显式选 hardware/software 时尊重原取值，不被模拟器回退覆盖（FR-5）。由于 `vo=mediacodec_embed` 仅支持 surface mediacodec，模拟器下非默认档位可能不出画——属用户主动选择，留 Task 6 在设置页补充提示文案。
- **下一步（Round 8）**：Task 6 模拟器设置页轻量提示（按需）→ Task 7 双端对照回归（模拟器出画 + 真机硬解无回退）→ Task 8 质量门禁与文档收尾。

## Round 8（Implementation，2026-11-05）— Task 7：双端对照回归验证完成

- 设备口径按用户重申执行：模拟器只用本机 AVD（emulator-5554，Medium_Phone_API_36.1，arm64-v8a，`-gpu auto`）；真机只用 USB 连接的 HUAWEI BAL-AL00（序列号 TVG0222711002476，Adreno 660，hardware=qcom），未用任何替代设备。
- 构建核验：复用 Task 5 修复后的 release arm64 APK（32.3MB，aapt 校验含 libduanju_core/libflutter/libapp/libmpv/libffmpegkit 五库；strings 确认 libapp.so 含 `mediacodec_embed`）。模拟器重装成功；真机经纯净模式弹窗流程完成 -r 更新（lastUpdateTime 15:01→15:22，strings 确认已装 APK 含 `mediacodec_embed`）。
- 模拟器端（《持械入宋：第一季》第 22 集，5 帧/13 秒，证据 `build/verify/bsf/task7/emu/`）：
  - 像素指标：mean 69.9–105.1 / std 42.9–74.7 / diff 44.3–74.9（阈值 12/12/4），5/5 帧判定「出画」；进度条 thumbX 211→233→255→274→294 单调推进。
  - 日志：`EGL_BAD_ATTRIBUTE`=0、`Could not create EGL context`=0、`discarded an unknown buffer`=0、`unloading dll`=0、`FATAL EXCEPTION`=0；`DuanjuDevice: deviceInfo emulator=true hardware=ranchu brand=google`。黑屏根因错误归零，Task 5 的 mediacodec_embed 回退生效。
- 真机端（《重生螳螂无限吞噬进化第三季》，横屏 2790x1188，5 帧/13 秒，证据 `build/verify/bsf/task7/phone/`）：
  - 像素指标：mean 59.5–126.3 / std 40.6–78.8 / diff 29.1–64.9，5/5 帧「出画」。
  - 日志：`DuanjuDevice: emulator=false hardware=qcom brand=HUAWEI`（未走模拟器回退，默认 vo=gpu + hwdec=auto-safe）；定向捕获 `CCodec: Created component [c2.qti.hevc.decoder]`（Qualcomm 硬件 HEVC 解码器，AC-5 满足）；`FATAL EXCEPTION`=0、`EGL_BAD_ATTRIBUTE`=0、`discarded an unknown buffer`=0。
- 人眼复核：模拟器 frame_01（古装人物）与 frame_05（村中行走）为不同场景；真机 frame_01/frame_05 为不同动画场景，两端画面均随时间变化且非黑屏。
- 操作经验：真机「立即观看」按钮首次坐标命中下方卡片，改点顶部海报进入详情；真机播放自动横屏，`pixel_metrics.py` 按比例区域自动适配不同分辨率。
- 下一步（Round 9）：Task 6（模拟器设置页轻量提示，low，按需裁剪）→ Task 8（质量门禁 `flutter analyze`/`flutter test`/`go test` + 临时插桩回收确认 + AGENTS.md 收尾文档）。

## Round 9（Implementation，2026-11-05）— Task 8：质量门禁、临时插桩回收与文档收尾完成

- 设备口径按用户重申执行：模拟器只用本机 AVD，真机只用当前 USB 连接电脑的手机（本轮 Task 8 不涉及设备实测，仅门禁与文档收尾）。
- **TR-8.1（门禁全绿）**：
  - `flutter analyze` → `No issues found!`（6.4s）
  - `flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` → 134 passed（含 `resolveHwdec` 6 用例：模拟器默认→`mediacodec`、真机默认→`auto-safe`、显式 hardware/software 不被覆盖、非 Android 忽略 emulator 标记；`app_device` 7 用例）
  - `cd native && go test ./...` → `ok duanjuapp/native/core 34.796s`
  - Kotlin JVM `cd android && JAVA_HOME=17 ./gradlew :app:testDebugUnitTest` → BUILD SUCCESSFUL（`EmulatorDetectorTest` 8/8）
- **TR-8.2（无残留插桩）**：grep `mpvdiag|MPVLogLevel\.v|MPV_EXTRA|MPV_VO|TEMP-INSTRUMENT` 在 `lib/` 与 `android/` 零命中；代码中仅余两处生产日志：① `MainActivity.kt` 的 `Log.i("DuanjuDevice", "deviceInfo emulator=.. hardware=.. brand=..")`（Task 4 设备检测有意保留，便于真机/模拟器取证）；② `diary_service.dart` 的 `debugPrint('[Diary] ...')`（应用标准日志服务，非插桩）。`playback_handle.dart` 与 `playback_session.dart` 与 HEAD 逐字一致，无诊断级别提升。
- **TR-8.3（AGENTS.md 四要素齐全）**：既有「模拟器视频黑屏排查」小节已覆盖 AC-8 全部四要素——① 根因一句话：libmpv `vo/gpu/opengl` 在 wid Surface 上 GLES2 EGL context 100% 失败；② 推荐启动：`-gpu auto`（默认即可，auto≡host、angle≡swiftshader 全黑，换 GPU 模式无效）；③ 回退及原因：模拟器 `vo=mediacodec_embed`+`hwdec=mediacodec` 经 MediaCodec surface 直出绕过 EGL（vo 必须构造期注入，wid=0 时 setProperty 断言崩溃；gpu-next 未编入）；④ 双端验证：`pixel_metrics.py` 视频区 mean/std/diff 阈值（12/12/4）+ 真机 logcat 硬解器名（`c2.qti.*`）。设备口径、冷启动命令、像素脚本用法、华为真机操作经验均已在 AGENTS.md。
- **实现落地复核（最终态）**：
  - [playback_session.dart](file:///Users/bytedance/Documents/Trae-CN/temp_20261104_01/guoapp/lib/playback_session.dart) 纯函数 `resolveHwdec(decoder, isAndroid, isIOS, isMacOS, isWindows, isEmulator)`：仅 `isAndroid && isEmulator && decoder==optimized` → `mediacodec`；真机 optimized → `auto-safe`，hardware → `mediacodec-copy`，software → `no`，与改动前逐行等价；非 Android 忽略 emulator 标记。
  - [playback_handle.dart](file:///Users/bytedance/Documents/Trae-CN/temp_20261104_01/guoapp/lib/ui/player/playback_handle.dart)：`emulator=true` 时 `VideoControllerConfiguration(vo: 'mediacodec_embed')` 构造期注入（main+standby 共用），真机默认 `VideoControllerConfiguration()`（vo=gpu）。
- **spec 闭环状态**：Task 1-5、7-10 与 Issue 1 全部 `[x]`；仅剩 Task 6（low，模拟器设置页轻量提示，spec 注明「按需裁剪」）。AC-1 至 AC-8 中，AC-7（门禁）与 AC-8（文档）由本轮满足；AC-2/3/4/5 由 Task 7 双端回归满足；AC-1/6 由 Task 2/4/5 满足。
- **下一步**：如评审认为需要，可在下一轮处理 Task 6（设置页模拟器提示文案）；否则本 spec 可结项。

## Round 10（Implementation，2026-11-05）— Task 6：模拟器设置页轻量提示完成，spec 全任务闭环

- 设备口径按用户重申执行：模拟器只用本机 AVD，真机只用 USB 连接电脑的手机（Task 6 不涉及设备实测，纯 UI 文案 + 单测）。
- **实现**：在 [settings_sections.dart](file:///Users/bytedance/Documents/Trae-CN/temp_20261104_01/guoapp/lib/ui/settings/settings_sections.dart) 提取纯函数 `decoderSubtitle({required bool emulator})`：
  - 真机（emulator=false）：返回原始文案 `有声音没画面或卡顿时可换兼容方式，下次打开视频时生效`，逐字未变。
  - 模拟器（emulator=true）：在前面追加 `模拟器默认使用兼容解码以保证画面；`，不新增弹窗、不改三档选项语义、用户仍可手动切换。
  - `_playback` 读 `AppScope.of(context).emulator` 传给解码器 `ValueTile` 的 subtitle。
- **测试（TR-6.1/6.2）**：新建 `test/settings_sections_test.dart` 3 个用例——真机不含「模拟器」字样、模拟器含「模拟器/兼容解码」、模拟器文案为真机文案前缀（`emu.endsWith(real)` 断言真机 tail 不被改写）。
- **门禁全绿**：`flutter analyze` No issues found；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 137 passed（含 3 新增 + resolveHwdec 6 + app_device 7）；`cd native && go test ./...` ok；无插桩残留。
- **spec 闭环状态**：Task 1-10 与 Issue 1 全部 `[x]`，AC-1 至 AC-8 全部满足。本 spec（emulator-black-screen-fix）可结项。
- 改动文件：`lib/ui/settings/settings_sections.dart`、`test/settings_sections_test.dart`、`tasks.md`、`progress.md`。

## Round 11（Implementation，2026-11-05）— 最终质量门禁复核 + Issue 1 关闭，spec 全闭环

- 设备口径按用户重申执行：模拟器只用本机 AVD，真机只用 USB 连接电脑的手机（本轮仅门禁复核与文档收尾，未涉及设备实测）。
- 背景：Round 10 完成 Task 6 后，spec 的 Task 1–10 全部 `[x]`，AC-1 至 AC-8 均已满足；仅剩 Issue 1（gfxstream EGL context 失败共因）状态为 `[ ]`，但其已于 Round 5/Task 10 通过 `mediacodec_embed` 方案被绕过、不再阻塞业务目标。
- **最终质量门禁复核（全绿）**：
  - `flutter analyze` → `No issues found!`（6.2s）
  - `flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` → **137 passed**（含 `resolveHwdec` 6 用例、`app_device` 7 用例、`settings_sections` 3 用例）
  - `cd native && go test ./...` → `ok duanjuapp/native/core`
  - Kotlin JVM `cd android && JAVA_HOME=17 ./gradlew :app:testDebugUnitTest` → BUILD SUCCESSFUL（`EmulatorDetectorTest` 通过）
- **Issue 1 关闭**：状态由 `[ ]` 改为 `[x]`，新增「关闭说明」——本 issue 以「绕过」方式闭环（非平台层修复）：模拟器默认 `vo=mediacodec_embed` + `hwdec=mediacodec` 绕开 libmpv 自建 GLES2 EGL context；真机仍 `vo=gpu` + `hwdec=auto-safe` 逐行等价。gfxstream/镜像层 EGL 缺陷本身未修复，若未来需 `vo=gpu` 画质特性再按平台问题升级。
- **spec 闭环状态**：Task 1–10 与 Issue 1 全部 `[x]`，AC-1 至 AC-8 全部满足，质量门禁全绿，工作树干净。本 spec（emulator-black-screen-fix）正式结项。
- 改动文件：`tasks.md`（Issue 1 标记 `[x]` + 关闭说明）、`progress.md`（本轮总结）。

## Round 12（Implementation，2026-11-05）— 双端最终端到端验证（按用户设备口径）

- 设备口径严格按用户指令执行：模拟器只用本机 AVD（emulator-5554，Medium_Phone_API_36.1，arm64-v8a，`-gpu auto`）；真机只用当前 USB 连接电脑的手机（HUAWEI BAL-AL00，序列号 TVG0222711002476，Adreno 660，hardware=qcom）。两端均在线。
- 背景：spec 全部 Task 1–10 与 Issue 1 已于 Round 11 闭环 `[x]`，工作树干净，最新提交 `31a5b7d`。本轮为用户重申设备口径后，在**当前实际可用的本地模拟器与 USB 真机**上做最终端到端复核，不新增代码改动。
- **模拟器端（emulator-5554）**：
  - 重装 Task 5 修复后的 release arm64 APK（32.3MB，aapt 校验含全部 5 个必需 so）成功。
  - `DuanjuDevice: deviceInfo emulator=true hardware=ranchu brand=google`，模拟器标记正确。
  - 播放《持械入宋》同剧集，5 帧/10 秒像素指标：mean 46.04–80.72 / std 26.02–50.61 / diff 40.49–61.82（阈值 12/12/4），5/5 帧判定「出画」；进度条 thumbX 329→350→371→392→411 单调推进。
  - logcat：`c2.goldfish.hevc.decoder` surface 直出（mediacodec_embed 路径）；`EGL_BAD_ATTRIBUTE`=0、`Could not create EGL context`=0、`unloading dll`=0、`FATAL EXCEPTION`=0。黑屏根因错误归零，出画修复在当前本地模拟器上复现成功。
- **真机端（TVG0222711002476）**：
  - 已装修复构建（无需重装，同签名 -r 已在 Round 8 完成），启动正常。
  - `DuanjuDevice: deviceInfo emulator=false hardware=qcom brand=HUAWEI`，真机未走模拟器回退。
  - 播放剧集，5 帧像素指标：mean 239.18–241.80 / std 41.52–49.49（远高于黑场阈值），画面为真实内容；logcat 定向捕获 `Created component [c2.qti.hevc.decoder]`（Qualcomm 硬件 HEVC 解码器），满足 AC-5（真机默认硬解无回退）；`EGL_BAD_ATTRIBUTE`=0、`FATAL EXCEPTION`=0。
- **质量门禁（全绿）**：`flutter analyze` No issues found；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 137 passed；`cd native && go test ./...` ok；Kotlin JVM `./gradlew :app:testDebugUnitTest` BUILD SUCCESSFUL。
- **结论**：spec 的全部 AC（AC-1 至 AC-8）在当前实际本地模拟器 + 当前 USB 连接真机上得到最终复核通过；修复（模拟器 `vo=mediacodec_embed`+`hwdec=mediacodec`、真机 `vo=gpu`+`hwdec=auto-safe` 逐行等价）工作正常，真机硬解能力无回退。本 spec 正式结项，无遗留待办。
- 证据归档：`build/verify/bsf/r12/`（emu/phone 帧序列、logcat、device 日志）。

## Round 13（Implementation，2026-11-05）— 双端最终复核（当前实际连接设备）

- 设备口径严格按用户指令执行：模拟器只用本机 AVD（emulator-5554，Medium_Phone_API_36.1，arm64-v8a，`-gpu auto`，硬件 ranchu）；真机只用当前 USB 连接电脑的手机（HUAWEI BAL-AL00，序列号 TVG0222711002476，Adreno 660，hardware=qcom）。两端本轮均在线。
- 背景：spec 全部 Task 1–10 与 Issue 1 已于 Round 11–12 闭环 `[x]`，工作树干净，HEAD=`35eb6b8`。本轮为用户重申设备口径后，在**当前实际连接的本地模拟器 + USB 真机**上做最终端到端复核，未改动任何业务源码。
- **模拟器端（emulator-5554）**：
  - `DuanjuDevice: deviceInfo emulator=true hardware=ranchu brand=google`，模拟器标记正确，走 `vo=mediacodec_embed`+`hwdec=mediacodec` 回退路径。
  - 播放剧集 5 帧/10 秒像素指标：mean 65.03–95.81 / std 35.98–58.22（阈值 12/12），5/5 帧判定「出画」；帧间 mean_diff 37.38–58.47（阈值 4），画面随时间变化；进度条 thumbX 472→490→512→533 单调推进。
  - logcat：`c2.goldfish.hevc.decoder` surface 直出（mediacodec_embed 路径）；`EGL_BAD_ATTRIBUTE`=0、`Could not create EGL context`=0、`unloading dll`=0、`FATAL EXCEPTION`=0；`discarded an unknown buffer`=7（集间 reconfig 良性噪声，无组件卸载伴随，与 Round 7/8 一致）。
- **真机端（TVG0222711002476）**：
  - `DuanjuDevice: deviceInfo emulator=false hardware=qcom brand=HUAWEI`，真机未走模拟器回退，默认 `vo=gpu`+`hwdec=auto-safe`。
  - 播放剧集横屏 2790x1188，5 帧像素指标：mean 24.63–46.33 / std 27.02–44.24（阈值 12/12），5/5 帧「出画」；帧间 mean_diff 25.48–26.50，画面随时间变化。
  - logcat 定向捕获 `c2.qti.hevc.decoder#86`（Qualcomm 硬件 HEVC 解码器，AC-5 满足）；`FATAL EXCEPTION`=0、`EGL_BAD_ATTRIBUTE`=0、`discarded an unknown buffer`=0。
- **结论**：spec 的全部 AC（AC-1 至 AC-8）在当前实际本地模拟器 + 当前 USB 连接真机上再次复核通过；修复（模拟器 `vo=mediacodec_embed`+`hwdec=mediacodec`、真机 `vo=gpu`+`hwdec=auto-safe` 逐行等价）工作正常，真机硬解能力无回退。本 spec 已结项，无遗留待办；工作树保持干净。
- 证据归档：`build/verify/bsf/r13/emu/`（frame_01–05、logcat_play.txt）与 `build/verify/bsf/r13/phone/`（p_frame_01–05、p_logcat.txt）。

## Round 14（Implementation，2026-11-05）— 双端最终复核（按用户重申的设备口径）

- 设备口径严格按用户指令执行：模拟器只用本机 AVD（`emulator-5554`，`Medium_Phone_API_36.1`，arm64-v8a，`-gpu auto`，hardware=ranchu）；真机只用当前 USB 连接电脑的手机（HUAWEI BAL-AL00，序列号 `TVG0222711002476`，Adreno 660，hardware=qcom）。两端本轮均在线，未用任何替代设备。
- 背景：spec 全部 Task 1–10 与 Issue 1 已于 Round 11–13 闭环 `[x]`，工作树干净，HEAD=`ae7f850`。本轮为用户再次重申设备口径后，在**当前实际连接的本地模拟器 + USB 真机**上做端到端复核，未改动任何业务源码。
- **模拟器端（emulator-5554）**：
  - `DuanjuDevice: deviceInfo emulator=true hardware=ranchu brand=google`，模拟器标记正确，走 `vo=mediacodec_embed`+`hwdec=mediacodec` 回退路径。
  - 5 帧/10 秒像素指标：mean 68.51–92.71 / std 39.30–52.60（阈值 12/12），5/5 帧判定「出画」；帧间 mean_diff 50.96–58.40（阈值 4），chg% 82–86%，画面随时间变化；进度条 thumbX 80→94→108→121 单调推进。
  - logcat：`c2.goldfish.hevc.decoder` surface 直出（mediacodec_embed 路径，24 行）；`EGL_BAD_ATTRIBUTE`=0、`Could not create EGL context`=0、`unloading dll`=0、`FATAL EXCEPTION`=0；`discarded an unknown buffer`=4（集间 reconfig 良性噪声，无组件卸载伴随，与历史一致）。黑屏根因错误归零，出画修复在当前本地模拟器上复现成功。
- **真机端（TVG0222711002476）**：
  - `DuanjuDevice: deviceInfo emulator=false hardware=qcom brand=HUAWEI`，真机未走模拟器回退，默认 `vo=gpu`+`hwdec=auto-safe`。
  - 播放横屏 2790x1188，5 帧像素指标：mean 30.00–59.32 / std 31.56–48.03（阈值 12/12），5/5 帧「出画」；帧间 mean_diff 21.16–46.58（阈值 4），chg% 51–75%，画面随时间变化。
  - logcat 定向捕获 `[c2.qti.hevc.decoder#407]`（Qualcomm 硬件 HEVC 解码器，共 9 行，AC-5 满足）；`EGL_BAD_ATTRIBUTE`=0、`Could not create EGL context`=0、`FATAL EXCEPTION`=0、`discarded an unknown buffer`=0。
- **结论**：spec 的全部 AC（AC-1 至 AC-8）在当前实际本地模拟器 + 当前 USB 连接真机上再次复核通过；修复（模拟器 `vo=mediacodec_embed`+`hwdec=mediacodec`、真机 `vo=gpu`+`hwdec=auto-safe` 逐行等价）工作正常，真机硬解能力无回退。本 spec 已结项，无遗留待办；工作树保持干净。
- 证据归档：`build/verify/bsf/r14/emu/`（frame_01–05、logcat_play.txt、metrics.txt）与 `build/verify/bsf/r14/phone/`（p_frame_01–05、p_logcat.txt、p_metrics.txt）。

## Round 15（Implementation，2026-11-05）— 双端最终复核（按用户重申设备口径）

- 设备口径严格按用户指令执行：模拟器只用本机 AVD（`emulator-5554`，`Medium_Phone_API_36.1`，arm64-v8a，`-gpu auto`，hardware=ranchu）；真机只用当前 USB 连接电脑的手机（HUAWEI BAL-AL00，序列号 `TVG0222711002476`，Adreno 660，hardware=qcom）。两端本轮均在线，未用任何替代设备。
- 背景：spec 全部 Task 1–10 与 Issue 1 已于 Round 11–14 闭环 `[x]`，工作树干净，HEAD=`d5e96a1`。本轮为用户再次重申设备口径后，在**当前实际连接的本地模拟器 + USB 真机**上做端到端复核，未改动任何业务源码。
- 设备检测确认：
  - 模拟器 `DuanjuDevice: deviceInfo emulator=true hardware=ranchu brand=google` → 走 `vo=mediacodec_embed`+`hwdec=mediacodec` 回退路径。
  - 真机 `DuanjuDevice: deviceInfo emulator=false hardware=qcom brand=HUAWEI` → 未走模拟器回退，默认 `vo=gpu`+`hwdec=auto-safe`。
- **模拟器端（emulator-5554，1080x2400）**：
  - 5 帧/10 秒像素指标：mean 52.49–67.52 / std 36.58–47.54（阈值 12/12），5/5 帧判定「出画」；帧间 mean_diff 33.90–46.61（阈值 4），chg% 65–86%，画面随时间变化；进度条 thumbX 299→314→328→343→359 单调推进。
  - logcat：`c2.goldfish.hevc.decoder` surface 直出（mediacodec_embed 路径，72 行）；`EGL_BAD_ATTRIBUTE`=0、`Could not create EGL context`=0、`unloading dll`=0、`FATAL EXCEPTION`=0；`discarded an unknown buffer`=22（集间 reconfig 良性噪声，无组件卸载伴随，与历史一致）。黑屏根因错误归零，出画修复在当前本地模拟器上复现成功。
- **真机端（TVG0222711002476，横屏 2790x1188）**：
  - 6 帧像素指标：q_frame_01 为加载黑场（mean=1.04），q_frame_02–06 出画，mean 34.24–60.09 / std 34.66–55.59，帧间 mean_diff 34.23–48.27，chg% 68–73%，画面随时间变化。
  - logcat 定向捕获 `c2.qti.hevc.decoder`（Qualcomm 硬件 HEVC 解码器，共 11 行，输出 1920x1080，AC-5 满足）；`EGL_BAD_ATTRIBUTE`=0、`FATAL EXCEPTION`=0、`discarded an unknown buffer`=0。
- **质量门禁（全绿）**：`flutter analyze` No issues found；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 137 passed；`cd native && go test ./...` ok；Kotlin JVM `./gradlew :app:testDebugUnitTest` BUILD SUCCESSFUL（EmulatorDetectorTest）。
- **结论**：spec 的全部 AC（AC-1 至 AC-8）在当前实际本地模拟器 + 当前 USB 连接真机上再次复核通过；修复（模拟器 `vo=mediacodec_embed`+`hwdec=mediacodec`、真机 `vo=gpu`+`hwdec=auto-safe` 逐行等价）工作正常，真机硬解能力无回退。本 spec 已结项，无遗留待办；工作树保持干净。
- 证据归档：`build/verify/bsf/r15/emu/`（frame_01–05、logcat_play.txt、metrics.txt）与 `build/verify/bsf/r15/phone/`（q_frame_01–06、logcat_play.txt、metrics.txt）。
