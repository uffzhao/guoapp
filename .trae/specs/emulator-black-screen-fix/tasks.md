# 红果鉴 模拟器视频黑屏根因定位与跨端修复 - The Implementation Plan (Decomposed and Prioritized Task List)

> 设备口径（用户指定）：模拟器只用本机 `Medium_Phone_API_36.1`（arm64-v8a）；真机只用当前 USB 连接电脑的手机（实测以 `adb devices` 为准，现为 HUAWEI BAL-AL00 / Adreno 660）。
> 策略顺序：先用受控实验把根因钉死并优先尝试零代码环境方案；仅当环境方案不足时才落地“模拟器专用”应用内回退；真机路径必须逐行保持等价。

---

## [x] Task 1: Project Setup and Environment Configuration（环境与基线核验）
- **完成于**: Round 2（2026-11-05）。证据归档 `build/verify/bsf/`：TR-1.1 双端在线（emulator-5554 + USB 真机 TVG0222711002476/BAL-AL00，AVD 确为 gpu=auto/arm64-v8a）；TR-1.2 APK 含全部 5 个原生库；TR-1.3 基线复现并量化（logcat：discarded unknown buffer×4、unloading dll×1、EGL_BAD_ATTRIBUTE×2、0 FATAL；视频区 mean/std/diff 全 0，进度滑块 12s 内 195→241）；TR-1.4 目录含截图序列/logcat/README/指标脚本。另：`/usr/bin/python3` 被 Xcode license 门控，已建 `build/verify/bsf/.venv`（Pillow）并记入 AGENTS.md。
- **Priority**: high
- **Depends On**: None
- **Description**:
  - 确认仓库干净、复用既有构建链：`build_native.py` 产出的 `libduanju_core.so` 与现有 `app-arm64-v8a-release.apk` 在位（缺失则按 AGENTS.md 重新构建，Go `buildAllSources=false` 与 `--dart-define=ALL_SOURCES=false` 保持一致）。
  - `export ANDROID_HOME`/`PATH`（Flutter、platform-tools、build-tools、emulator），核对 `flutter doctor`、`adb devices`（确认真机在线序列号）、`emulator -list-avds`。
  - 冷启动本地模拟器（默认 `hw.gpu.mode=auto`），安装现有 APK，复现“播放黑屏”基线；保存截图与全量 logcat 到 `build/verify/bsf/`。
  - 在 AGENTS.md 既有“播放链路”基础上新增本特性的排查小节占位（仅文档）。
- **Acceptance Criteria Addressed**: FR-1，AC-1（基线证据）
- **Test Requirements**:
  - `programmatic` TR-1.1: `adb devices` 同时能识别（或可在需要时分别识别）本机模拟器与 USB 真机；`emulator -list-avds` 含 `Medium_Phone_API_36.1`
  - `programmatic` TR-1.2: 现有 APK 含 5 个必需原生库（`aapt list | grep`：libduanju_core/libflutter/libapp/libmpv/libffmpegkit）
  - `programmatic` TR-1.3: 基线复现：播放窗口 logcat 命中 `GFXSTREAM ... EGL_BAD_ATTRIBUTE` 与 `MediaCodec discarded an unknown buffer`，截图视频区为黑
  - `human-judgment` TR-1.4: 证据归档目录结构清晰（截图 + logcat + 简短记录），可被后续轮次复用
- **Notes**: 模拟器当前为关机状态；不修改任何业务源码，仅环境核验与证据采集。

---

## [x] Task 2: 受控对照实验矩阵，钉死失效环节
- **完成于**: Round 3（2026-11-05）。12/12 组合全部跑完并人眼复核，结论表 `build/verify/bsf/matrix.md`（证据 `build/verify/bsf/matrix/<gpu>_<hwdec>/`，脚本 matrix_boot.sh/matrix_run.sh/matrix_all.sh）。TR-2.1 达成（4 GPU×3 hwdec 同口径证据）；TR-2.2 达成（像素 mean/std/diff + 明确判定；sf --latency 在 Android 16 镜像只回 refresh period 一行，fps 通道失效，已改用像素+mpv 日志定性佐证并注明）；TR-2.4 达成（失效序列原文 + 代表帧复核）。**TR-2.3 未达成且如实记录为实验发现：零出画组合**——12 组视频区 mean/std/diff 全 0。
- **根因修正（颠覆 spec 假设）**：共因是 libmpv `vo/gpu/opengl` 在 media_kit_video 的 Android Surface 上创建 **GLES 2.x EGL context 100% 失败**（EGL_VERSION/VENDOR/CLIENT_APIS 查询正常，无一次成功后的 GL_VERSION），与 GPU 模式、hwdec 均无关；spec 原假设的「goldfish 硬解输出→EGL 互操作失败（discarded buffer/卸载 dll）」只是硬解次生现象——`hwdec=no` 纯 CPU 软解时这些错误清零仍黑屏。auto≡host（M4 Pro Metal 转换器，GLES3.0）、angle≡swiftshader（ANGLE/Vulkan SwiftShader，GLES3.1）。影响：Task 3 零代码 -gpu 方案不成立（按其描述仅记录「环境方案不足」关闭）；Task 5 单靠 hwdec 回退不能出画，需先攻 EGL 建上下文（候选：兼容渲染开关 duanju_rendering/Skia、mpv gpu-context/GLES 版本属性）。另见 Issue 1。
- **Priority**: high
- **Depends On**: Task 1
- **Description**:
  - 在同一剧集/分辨率下，对两个独立杠杆做对照：
    - GPU 模式（启动参数，关机后冷启动生效）：`-gpu host`、`-gpu angle_indirect`、`-gpu swiftshader_indirect`，并保留 `auto` 基线。
    - `hwdec`：默认 `auto-safe`、`mediacodec-copy`（设置“硬解（兼容）”）、`no`（“软解（兼容）”）。可临时用既有设置项切换，或在诊断构建中经 `NativePlayer.setProperty` 强制，避免反复改源码。
  - 临时把 mpv 日志提到可诊断级别（如 `MPVLogLevel.v`/info 或读取 media_kit 日志流），记录 `vo/gpu`、EGL、hwdec 实际取值；收尾还原为 `error`。
  - 每个组合采集：是否出画（像素亮度/方差/相邻帧差异）、`EGL_BAD_ATTRIBUTE` 计数、`discarded an unknown buffer` 计数、解码组件是否卸载、约 10 秒平均帧率。
  - 产出结论表（`build/verify/bsf/matrix.md`）：唯一标注“失效环节”和“最小可出画组合”，回答 spec 的 Open Questions。
- **Acceptance Criteria Addressed**: FR-2，AC-1，AC-3
- **Test Requirements**:
  - `programmatic` TR-2.1: 至少覆盖 4(GPU)×3(hwdec) 中可行的组合，每组合有同口径日志与截图
  - `programmatic` TR-2.2: 像素分析脚本能对每组合输出 `mean_luma/std_luma/frame_diff/fps`，并明确“出画/黑屏”判定
  - `programmatic` TR-2.3: 至少识别出一个“出画组合”，并给出该组合相较基线的 EGL/缓冲错误计数下降
  - `human-judgment` TR-2.4: 结论表能让未参与者据以复述“卡在解码输出→EGL/外部纹理的哪一步”
- **Notes**: 这是把“分析原因”从推断升级为实证的关键任务；swiftshader 可能可出画但帧率低，需如实记录。

---

## [x] Task 3: 落地零代码环境方案（若实验证明足够）
- **完成于**: Round 4（2026-11-05）。按描述的否定分支关闭：Task 2 矩阵（`build/verify/bsf/matrix.md`）证明 4 种 `-gpu` 模式（auto/host/angle_indirect/swiftshader_indirect）在默认 `hwdec=auto-safe` 下**零出画**（视频区 mean/std/diff 全 0），且每组 libmpv GLES2 EGL context 创建失败（见 Issue 1）。TR-3.1 不适用（无出画组合，无法固化启动命令）；TR-3.2 以否定形式满足——AGENTS.md「模拟器视频黑屏排查」已明确记录「换 GPU 模式无效（auto≡host、angle≡swiftshader）」，避免后续开发者重复尝试。零代码环境方向的剩余候选转为 Issue 1 spike（Task 9：应用内既有兼容渲染开关，非新代码）。
- **Priority**: high
- **Depends On**: Task 2
- **Description**:
  - 若矩阵显示某 `-gpu` 模式在默认 `hwdec=auto-safe` 下即可稳定出画：固化为推荐启动方式（提供只读/可执行的启动命令或辅助脚本，不改应用代码），并在 AGENTS.md 写清启动命令、冷启动要求与取舍。
  - 若没有任何 GPU 模式能在默认硬解下出画，则本任务仅记录“环境方案不足”的证据，转入 Task 4/5 的应用内回退。
- **Acceptance Criteria Addressed**: FR-3，AC-2，AC-3
- **Test Requirements**:
  - `programmatic` TR-3.1: 用文档中的启动命令冷启动模拟器，默认硬解下视频区 `frame_diff` 达到出画阈值且 EGL 错误在阈值内（连续 2 次启动可复现）
  - `human-judgment` TR-3.2: AGENTS.md 的启动说明可被照做且无歧义（含 GPU 模式与宿主机前提）
- **Notes**: 环境方案与应用内回退不是互斥；最终可“文档推荐 GPU 模式 + 应用内模拟器回退”双保险，但以最小必要为准。

---

## [x] Task 4: Android 模拟器检测能力
- **Priority**: high
- **Depends On**: Task 2
- **完成（Round 6）**: TR-4.1/4.2/4.3 全部通过。
  - TR-4.1 双端实证（release APK, 2026-11-05）：模拟器 emulator-5554（hardware=ranchu, brand=google）原生日志 `DuanjuDevice: deviceInfo emulator=true` 且 Dart Diary 显示「设备: 模拟器」；USB 真机 HUAWEI BAL-AL00（hardware=qcom, brand=HUAWEI）`DuanjuDevice: deviceInfo emulator=false`。证据 `build/verify/bsf/task4_device_detect/r6_{emu,phone}_*`。
  - TR-4.2: `EmulatorDetectorTest` 8 个 JVM 单测全过（含两台设备真实 getprop 快照），XML tests=8 failures=0。
  - TR-4.3: `test/app_device_test.dart` 7 个测试覆盖非 Android/缺字段/非 bool 全部回退 false；全量 flutter test 128 通过。
- **Description**:
  - 在 [MainActivity.kt](file:///Users/bytedance/Documents/Trae-CN/temp_20261104_01/guoapp/android/app/src/main/kotlin/com/duanju/duanju_app/MainActivity.kt) 的 `duanju/device` → `deviceInfo` 返回中新增 `emulator` 布尔；用稳健启发式：`Build.FINGERPRINT/PRODUCT/MODEL/BRAND/DEVICE/HARDWARE/BOARD` 命中 `generic|ranchu|goldfish|sdk_gphone|sdk_google|emulator|vbox|genymotion`，或 `Build.HARDWARE in [goldfish,ranchu]`，多信号组合避免误判真机。
  - 在 [app_device.dart](file:///Users/bytedance/Documents/Trae-CN/temp_20261104_01/guoapp/lib/app_device.dart) 的 `AppDevice` 增加 `final bool emulator` 与 `detect()` 解析（缺失/异常默认 false，保证非 Android 与真机不受影响）。
  - 将该标记以最小侵入方式提供给播放配置（启动期检测一次并随既有 AppScope/初始化注入，避免每播放器实例异步查询）。
- **Acceptance Criteria Addressed**: FR-4，AC-6
- **Test Requirements**:
  - `programmatic` TR-4.1: 模拟器上 `deviceInfo` 返回 `emulator=true`；真机上返回 `emulator=false`
  - `programmatic` TR-4.2: 判定逻辑单元测试覆盖：典型 goldfish/ranchu 指纹→true；含真实厂商关键字（HUAWEI/qcom 等）→false；字段缺失→false
  - `programmatic` TR-4.3: 非 Android 平台 `detect()` 不抛异常且 `emulator=false`
- **Notes**: 参考既有 `compatibleRendering` 的通道与降级写法，保持风格一致。

---

## [x] Task 5: 模拟器专用解码回退（严格门控）
- **完成于**: Round 7（2026-11-05）。TR-5.1/5.2/5.3/5.4 全部通过。
  - TR-5.1（模拟器默认出画）：release 构建装 emulator-5554，默认偏好下 `DuanjuDevice: deviceInfo emulator=true hardware=ranchu brand=google`，像素指标 f1 mean=67.4 std=49.6、f2 mean=52.2 std=37.4 diff=40.4（阈值 12/12/4），两帧均判定「出画」且画面随时间变化；日志 `Could not create EGL context`=0、`EGL_BAD_ATTRIBUTE`=0、`unloading dll`=0、FATAL=0（残余 `discarded an unknown buffer`=11 为集间/reconfig 良性噪声，无组件卸载）。证据 `build/verify/bsf/task5/`。
  - TR-5.2（用户选择不被覆盖）：`resolveHwdec` 单测覆盖模拟器 + optimized→`mediacodec`、hardware→`mediacodec-copy`、software→`no`。
  - TR-5.3（真机逐行等价）：单测覆盖 emulator=false + optimized→`auto-safe`、hardware→`mediacodec-copy`、software→`no`；iOS/macOS/Windows/Linux 路径与改动前完全一致（emulator 标记被忽略）。
  - TR-5.4：单一入口 `resolveHwdec()` 纯函数 + `playback_handle.dart` 一处 vo 注入，无散落魔法判断。
- **实现要点**：① [playback_handle.dart](file:///Users/bytedance/Documents/Trae-CN/temp_20261104_01/guoapp/lib/ui/player/playback_handle.dart) 构造期对 `emulator=true` 注入 `VideoControllerConfiguration(vo: 'mediacodec_embed')`（main+standby 共用），真机 vo 保持默认 `gpu`；② [playback_session.dart](file:///Users/bytedance/Documents/Trae-CN/temp_20261104_01/guoapp/lib/playback_session.dart) 抽出纯函数 `resolveHwdec(decoder, isAndroid, isIOS, isMacOS, isWindows, isEmulator)`，仅在 `isAndroid && isEmulator && decoder==optimized` 时回退为 `mediacodec`（surface 模式，配合 embed 出画），其余分支与原 switch 逐行等价；hwdec 仍在 `_configure()` 经 `setProperty` 下发（vo 必须构造期注入，hwdec setProperty 不依赖 wid）。用户显式选 hardware/software 时尊重原取值（embed 仅支持 surface mediacodec，非默认档位在模拟器可能不出画，属用户主动选择，留 Task 6 文案提示）。
- **Priority**: high
- **Depends On**: Task 4, Task 2
- **Description**:
  - 在 [playback_session.dart](file:///Users/bytedance/Documents/Trae-CN/temp_20261104_01/guoapp/lib/playback_session.dart#L430-L466) `_configure()` 中加入门控：仅当 `Platform.isAndroid && device.emulator == true && 偏好==默认(optimized，即用户未手动选择)` 时，把 hwdec 默认替换为矩阵验证可出画的值（优先 `no`；若实验显示 `mediacodec-copy` 出画且性能更好则用之）。
  - 用户显式选择 `hardware/software` 时一律尊重，不被覆盖；真机路径与现状逐行等价（仍 `auto-safe`）。
  - 必要时按实验结论追加 mpv 出画相关安全选项（仅限模拟器分支，例如降低/规避直接 Surface 互操作）；任何额外属性必须有实验依据。
  - 若矩阵同时建议特定 `-gpu` 模式，应用回退与环境方案组合后再次验证。
- **Acceptance Criteria Addressed**: FR-4，FR-5，FR-6，AC-2，AC-3，AC-5，AC-6
- **Test Requirements**:
  - `programmatic` TR-5.1: 模拟器 + 默认偏好下，实际下发的 `hwdec` 属性值为回退值（可经日志或测试替身断言），播放出画且错误计数达标
  - `programmatic` TR-5.2: 模拟器 + 用户手动选“默认/硬解/软解”时分别解析为用户所选，回退不覆盖
  - `programmatic` TR-5.3: 真机（emulator=false）任意偏好组合下 `_configure` 输出与改动前完全一致（快照/映射表断言），且真机 logcat 走厂商硬解器
  - `human-judgment` TR-5.4: 分支条件可读、单一入口，无散落的“if 模拟器”魔法判断
- **Notes**: 这是本任务唯一的核心业务改动点；保持范围最小，禁止顺手重构。

---

## [x] Task 6: 模拟器体验提示与覆盖入口（按需，轻量）
- **完成于**: Round 10（2026-11-05）。TR-6.1/6.2 全部通过。
  - TR-6.1（文案准确、不干扰真机）：设置页「解码方式」副标题由纯函数 `decoderSubtitle({required bool emulator})` 生成；真机（emulator=false）返回原始文案 `有声音没画面或卡顿时可换兼容方式，下次打开视频时生效`，逐字未变；模拟器在前面追加 `模拟器默认使用兼容解码以保证画面；`，用户仍可手动切换三档，未新增弹窗。
  - TR-6.2（真机不出现模拟器文案）：`test/settings_sections_test.dart` 3 个用例——真机不含「模拟器」字样、模拟器含「模拟器/兼容解码」、模拟器文案为真机文案的前缀（`endsWith` 断言真机 tail 不被改写）。
- **改动**：[settings_sections.dart](file:///Users/bytedance/Documents/Trae-CN/temp_20261104_01/guoapp/lib/ui/settings/settings_sections.dart) 新增 `decoderSubtitle` 纯函数；`_playback` 读 `AppScope.of(context).emulator` 并传给解码器 `ValueTile` 的 subtitle。无新增依赖、不改三档选项语义。
- **门禁**：`flutter analyze` No issues found；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 137 passed（含 3 新增）；`cd native && go test ./...` ok；无插桩残留。
- **Priority**: low
- **Depends On**: Task 5
- **Description**:
  - 若回退为静默自动：仅在设置 → 播放的解码器项上，为模拟器环境追加一行说明（如“模拟器默认使用兼容解码以保证画面”），不新增弹窗/打扰。
  - 不新增依赖、不改既有三档选项语义；用户仍可手动改回硬解/软解。
- **Acceptance Criteria Addressed**: FR-5，AC-6
- **Test Requirements**:
  - `human-judgment` TR-6.1: 模拟器设置页说明准确且不干扰真机文案
  - `programmatic` TR-6.2: 真机上不出现该模拟器专属文案
- **Notes**: 实现阶段判断有必要落地——用户在模拟器手动切到硬解/软解时 `vo=mediacodec_embed` 可能不出画（属主动选择），轻量提示让用户理解默认兼容解码的原因。本 spec 全部任务（1-10）与 Issue 1 至此全部 `[x]` 闭环。

---

## [x] Task 7: 双端对照回归验证（本地模拟器 + USB 真机）
- **完成于**: Round 8（2026-11-05）。TR-7.1/7.2/7.3/7.4 全部通过。证据 `build/verify/bsf/task7/emu/` 与 `task7/phone/`。
  - **TR-7.1（模拟器出画）**：5 帧 mean 69.9–105.1 / std 42.9–74.7 / diff 44.3–74.9（阈值 12/12/4），全部判定「出画」；进度条 thumbX 211→233→255→274→294 单调推进。
  - **TR-7.2（模拟器无视频路径错误）**：`EGL_BAD_ATTRIBUTE`=0、`Could not create EGL context`=0、`discarded an unknown buffer`=0、`unloading dll`=0、`FATAL EXCEPTION`=0；`DuanjuDevice: emulator=true hardware=ranchu brand=google`。
  - **TR-7.3（真机出画 + 硬解）**：5 帧 mean 59.5–126.3 / std 40.6–78.8 / diff 29.1–64.9，全部「出画」；`DuanjuDevice: emulator=false hardware=qcom brand=HUAWEI`；定向捕获 `CCodec: Created component [c2.qti.hevc.decoder]`（Qualcomm 硬解）；`FATAL EXCEPTION`=0、`EGL_BAD_ATTRIBUTE`=0。
  - **TR-7.4（人眼复核）**：模拟器 frame_01/frame_05 为不同真实场景（古装人物→村中行走），真机 frame_01/frame_05 为不同动画场景，两端均非黑屏且画面随时间变化。
- **设备口径执行**：模拟器仅用本机 `emulator-5554`（Medium_Phone_API_36.1, arm64-v8a, -gpu auto）；真机仅用 USB 连接的 HUAWEI BAL-AL00（序列号 TVG0222711002476, Adreno 660, hardware=qcom）。APK（32.3MB, 含 5 个必需 so, libapp.so 含 `mediacodec_embed`）为 Task 5 修复后的 release arm64 构建。
- **Priority**: high
- **Depends On**: Task 3, Task 5
- **Acceptance Criteria Addressed**: FR-7，AC-2，AC-3，AC-4，AC-5
- **Notes**: 真机首次点击「立即观看」坐标命中下方卡片，改点海报进入详情；真机播放为横屏（2790x1188），像素脚本按比例区域自动适配。

---

## [x] Task 8: 质量门禁、临时插桩回收与文档收尾
- **完成于**: Round 9（2026-11-05）。TR-8.1/8.2/8.3 全部通过。
  - **TR-8.1（门禁全绿）**：`flutter analyze` → `No issues found!`；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` → 134 passed（含 resolveHwdec 6 用例与 app_device 7 用例）；`cd native && go test ./...` → ok；Kotlin JVM `./gradlew :app:testDebugUnitTest` → BUILD SUCCESSFUL（EmulatorDetectorTest 8/8）。
  - **TR-8.2（无残留插桩）**：grep `mpvdiag|MPVLogLevel\.v|MPV_EXTRA|MPV_VO|TEMP-INSTRUMENT` 在 lib/ 与 android/ 零命中；仅余生产日志 `Log.i("DuanjuDevice", ...)`（设备检测，Task 4 有意保留）与 `diary_service.dart` 的 `debugPrint('[Diary] ...')`（应用标准日志服务）。
  - **TR-8.3（AGENTS.md 四要素齐全）**：① 根因一句话——libmpv `vo/gpu/opengl` 在 wid Surface 上 GLES2 EGL context 100% 失败；② 推荐启动——`-gpu auto`（默认即可，换 GPU 模式无效）；③ 回退及原因——模拟器 `vo=mediacodec_embed`+`hwdec=mediacodec` 绕过 EGL；④ 双端验证——`pixel_metrics.py` 阈值 + 真机 logcat 硬解器名。
- **Priority**: medium
- **Depends On**: Task 5, Task 7
- **Description**:
  - 还原诊断期临时日志级别/开关；确认无残留调试代码。
  - 运行 `flutter analyze`、`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true`、`cd native && go test ./...`。
  - 更新 AGENTS.md：黑屏根因一句话结论、模拟器推荐 `-gpu` 启动参数、模拟器解码回退及原因、两端验证方法。
  - 在本 spec 的 progress.md 追加实现轮次总结；按用户意愿决定是否提交（默认不自动 commit）。
- **Acceptance Criteria Addressed**: NFR-1，NFR-4，NFR-5，AC-7，AC-8
- **Test Requirements**:
  - `programmatic` TR-8.1: `flutter analyze` 无新增问题，测试套件全绿
  - `programmatic` TR-8.2: 代码中无遗留的临时 mpv 诊断级别/硬编码实验参数
  - `human-judgment` TR-8.3: AGENTS.md 根因/启动/回退/验证四要素齐全且可独立照做
- **Notes**: 严格遵守“仅在用户要求时提交 git”。本 spec 全部任务（Task 1-10）与 Issue 1 均已闭环（Task 6 于 Round 10 完成）。

---

## [x] Task 9: Spike — 兼容渲染开关（Skia / --enable-impeller=false）能否让模拟器出画
- **完成于**: Round 4（2026-11-05）。**结论：候选①排除（不出画）**。证据 `build/verify/bsf/spike_skia/`（README + 三单元 frame/logcat/metrics/counters + 引擎渲染器切换原文）。TR-9.1 达成：开启开关后引擎日志确认 `Impeller opt-out deprecated`/`--no-enable-impeller`/`[Diary] 渲染: skia`，关闭后回到 `Using the Impeller rendering backend (OpenGLES)`。TR-9.2/9.3 达成：Impeller+auto-safe（基线）、Skia+auto-safe、Skia+hwdec=no 三单元视频区 mean/std/diff 均为 0、人眼全黑；Skia 软解单元 goldfish 解码器 0 行、discarded/unloading 清零，但渲染线程仍刷 `GFXSTREAM EGL_BAD_ATTRIBUTE`（2-3 次），证明 EGL 失败与 Flutter 渲染器、解码器均无关。设备已恢复默认（Impeller + 默认解码）。下一方向为 Issue 1 候选②（mpv 属性级插桩实验）。
- **Priority**: high
- **Depends On**: Task 2
- **Description**:
  - Issue 1 的头号候选方向：应用已存在「兼容渲染模式」开关（SharedPreferences `duanju_rendering` → `getFlutterShellArgs()` 注入 `--enable-impeller=false` 并重启，见 MainActivity.kt L112-L134 与设置页 `_RenderingTile`）。本 spike 在**不改源码、默认 hwdec（auto-safe）**下，仅翻转该开关，验证 libmpv 在 media_kit_video Surface 上能否建成 EGL context 并出画。
  - 步骤：冷启动本机模拟器（默认 `-gpu auto`）→ 安装 Round 3 还原后的非插桩 release 构建 → 记录 Impeller 基线（快速复现黑屏）→ 设置页开启兼容渲染、确认重启 → 校验引擎实际渲染器（logcat/启动日志确认为 Skia）→ 播放同一剧集 ≥12 秒，采集截图序列、像素指标（`pixel_metrics.py`）、全量 logcat（GFXSTREAM EGL_BAD_ATTRIBUTE 计数、mpv VO/EGL 信号、解码器、FATAL）。
  - 判定：视频区 mean≥12、std≥12、frame_diff≥4（AC-2 口径）且人眼复核为真实画面 = spike 成功；否则保持黑屏 = 该方向排除，Issue 1 转候选②（mpv gpu-context/gpu-next，需插桩构建）。
  - 证据归档 `build/verify/bsf/spike_skia/`；spike 只产出结论，不在本轮落地默认值门控（那是 Task 4/5 重塑后的后续任务）。
- **Acceptance Criteria Addressed**: AC-1（根因进一步收敛），为 AC-2/FR-4 的方案选型提供实证
- **Test Requirements**:
  - `programmatic` TR-9.1: 开关后有客观证据表明引擎实际运行在 Skia（非仅偏好已保存）
  - `programmatic` TR-9.2: Skia 条件下像素指标与 logcat 同口径采集，并与 Impeller 基线（matrix/auto_optimized）对照
  - `human-judgment` TR-9.3: 代表帧人眼复核，结论（出画/仍黑屏）写入 tasks.md 与 progress.md
- **Notes**: 不插桩、不重构建（复用 Round 3 重装的非插桩 APK）；若 mpv error 级日志不足以确认 EGL 成功与否，以像素指标 + GFXSTREAM 计数为准，verbose 日志留待候选②。

---

## [x] Task 10: Spike — mpv 属性级实验能否绕过 EGL 失败（Issue 1 候选②）
- **完成于**: Round 5（2026-11-05）。**结论：找到应用层可行出画路径**——`vo=mediacodec_embed` + `hwdec=mediacodec`（surface 直出，完全绕过 libmpv 自建 EGL）。证据 `build/verify/bsf/spike_vo/`（README 结论表 + 三变体 e1a/e1/e2 的帧/logcat/metrics/counters + 复跑脚本 spike_vo_run.sh）。
- **变体结果**：E1（`VideoControllerConfiguration(vo:'mediacodec_embed')` + MPV_EXTRA `hwdec=mediacodec`）→ 出画，6/6 帧 mean 43.8–86.0 / std 37.0–56.2 / diff 34.7–62.3（阈值 12/12/4），人眼复核第 17→18 集真实画面并自动续播；日志 `VO: [mediacodec_embed] 1080x1920 mediacodec`、`Using hardware decoding (mediacodec)`，EGL 建上下文失败 0、EGL_BAD_ATTRIBUTE 0、unloading dll 0、FATAL 0，默认 `-gpu auto` 零启动参数。E1a（在 `_configure()` 提前 setProperty vo，wid=0）→ `vo_mediacodec_embed.c:40 assertion WinID!=0` SIGABRT，固化顺序约束。E2（`vo=gpu-next`）→ 运行时 `Video output gpu-next not found!` → VO=null 黑屏（libmpv v0.36.0 构建串 `-Dlibplacebo=disabled -Dvulkan=disabled`，gpu-next 未编入）。
- **关键工程事实**：media_kit_video 2.0.1 官方支持 mediacodec_embed（`android_video_controller/real.dart:55-70` widListener 保证 vo=null→surface-size→wid→vo→vid 顺序并对 embed 做 vid 重初始化）；vo 必须在 `VideoController(...)` 构造期注入，不能走 `_configure()` 的 setProperty；media_kit_video 自带 `Utils.IsEmulator`（模拟器默认 hwdec=no），但 App `_configure()` 的 auto-safe 会覆盖它。残余噪声不影响出画：`setOutputSurface ... BAD_INDEX`×8（reconfig 时）、discarded unknown buffer×4（集间切换一次突发，无 unloading）。
- **TR 状态**：TR-10.1/10.2/10.3 全部达成（同口径日志/指标、失败点明确、代表帧人眼复核）。
- **收尾**：两处临时插桩（playback_handle.dart 的 MPVLogLevel.v/mpvdiag/MPV_VO、playback_session.dart 的 MPV_EXTRA）已还原并与 HEAD 逐字一致；重建非插桩 release（libapp.so 无 mpvdiag 字符串）重装模拟器，冒烟 PID 稳定、0 FATAL/0 mpvdiag/0 站源错误、发现页正常。
- **Priority**: high
- **Depends On**: Task 9
- **Description**:
  - Task 2/9 已排除 `-gpu`×3、`hwdec`×3、Flutter 渲染器×2；本 spike 验证应用层仅剩的非 GL 出画路径与属性杠杆，全部通过临时插桩（`MPVLogLevel.v` + `mpvdiag` 日志转发 + `--dart-define=MPV_EXTRA=k=v,k=v` 在 `_configure()` 末尾覆盖属性），用后还原。
  - 预勘察（libmpv.so v0.36.0，构建串 `-Dlibplacebo=disabled -Dvulkan=disabled`）：**`vo=gpu-next` 未编入**（strings 无 gpu-next）；`vo=mediacodec_embed`（`video/out/vo_mediacodec_embed.c`）与 JNI `android/view/Surface`/MediaCodec 胶水在库内。
  - 变体：E1 `vo=mediacodec_embed,hwdec=mediacodec`（MediaCodec surface 直出 wid Surface → SurfaceTexture → Flutter 纹理，完全绕过 libmpv 自建 EGL）；E2 `vo=gpu-next`（预期不支持，作为对照证据）；必要时追加变体。
  - 每变体：release arm64 构建 → 装 emulator-5554（`-gpu auto` 默认）→ 播放同一剧集 ≥12 秒 → 6 帧截图 + 像素指标（mean≥12/std≥12/diff≥4）+ 全量 logcat（VO 选择、`Using hardware decoding`、GL/EGL、MediaCodec/JNI、hidden API、FATAL）。
  - 证据归档 `build/verify/bsf/spike_vo/`；spike 只产出结论，不落地默认值。
- **Acceptance Criteria Addressed**: AC-1（根因/可行性收敛），为 Task 5 重塑与 FR-4 选型提供实证
- **Test Requirements**:
  - `programmatic` TR-10.1: 每个变体有同口径 logcat/帧/指标，mpv 实际 VO 与 hwdec 取值可从日志确认
  - `programmatic` TR-10.2: E1 若出画，像素指标全部达标且无视频路径 EGL 错误；若失败，日志给出明确失败点（VO 初始化/JNI/hidden API/codec surface）
  - `human-judgment` TR-10.3: 代表帧人眼复核，结论写入 tasks.md 与 progress.md
- **Notes**: 若 E1 成功，Task 5 从「hwdec 回退」重塑为「模拟器下 vo=mediacodec_embed + hwdec=mediacodec」组合（仍由模拟器标记 + 用户偏好门控）；若 E1/E2 均失败，Issue 1 转候选③（gfxstream/镜像层限制，超应用层范围，升级决策）。真机本轮不参与，保持 USB 在线留待 Task 7。

---

## [x] Issue 1: libmpv 在模拟器 Surface 上 GLES2 EGL context 创建 100% 失败（黑屏共因）
- **Discovered During**: Task 2
- **Blocks Current Task**: 否。Task 3 已否定关闭；**Round 5/Task 10 已找到应用层出画路径（绕过而非修复 EGL）**，Task 5 解除阻塞并重塑为 `vo=mediacodec_embed + hwdec=mediacodec` 的模拟器门控组合。EGL 失败本身仍未被“修复”（gfxstream/镜像层），但不再阻塞业务目标。
- **关闭说明（Round 11）**: 本 issue 以「绕过」方式闭环，非平台层修复。落地态（Task 5）：模拟器默认 `vo=mediacodec_embed` + `hwdec=mediacodec`（MediaCodec surface 直出 media_kit wid Surface → SurfaceTexture → Flutter 外部纹理），整体绕开 libmpv 自建 GLES2 EGL context；真机仍 `vo=gpu` + `hwdec=auto-safe` 逐行等价。Task 7 双端回归验证：模拟器出画且 `EGL_BAD_ATTRIBUTE`/建上下文失败归零，真机走 Qualcomm 硬解 `c2.qti.hevc.decoder`。gfxstream/镜像层的 EGL 兼容缺陷本身未修复，若未来需要 `vo=gpu` 画质特性再按平台问题向上游升级。本 spec 全部任务与 issue 至此闭环。
- **Description**:
  - 现象：4 种 `-gpu` 模式（auto/host/angle_indirect/swiftshader_indirect）× 3 档 hwdec（auto-safe/mediacodec-copy/no）共 12 组合视频区全部纯黑（mean/std/diff 全 0）。
  - 实际失效点：libmpv `vo/gpu/opengl` 在 media_kit_video 提供的 wid Surface 上 `Trying to create GLES 2.x + context.` 后立即 `Could not create EGL context for GLES 2.x +!` → `Failed initializing any suitable GPU context!` → VO 初始化失败；EGL Display 查询正常（EGL_VERSION=1.4 Android META-EGL），全矩阵无一次成功后的 `GL_VERSION=`。
  - 预期：至少一种组合能建成上下文并出画；实际零组合。
  - 硬解路径的 `MediaCodec discarded an unknown buffer`（4-8 次）与 `unloading dll`（1 次）是次生现象：`hwdec=no`（日志 `vd: Using software decoding.`，goldfish 解码器 0 行）时二者清零但仍黑屏。
- **Evidence / Signals**:
  - 结论表：`build/verify/bsf/matrix.md`；原始证据：`build/verify/bsf/matrix/*/logcat.txt`（搜索 `Could not create EGL context`、`GL_VERSION=`）、counters.txt、metrics.txt、frame_0..5.png。
  - 系统层伴随：每组 4-5 次 `GFXSTREAM [egl.cpp(1722)] error 0x3004 (EGL_BAD_ATTRIBUTE)`，与 mpv 建上下文尝试时序相邻；ANGLE 模式（宣称 GLES 3.1）下申请 GLES2 同样失败。
  - Flutter 自身 EGL/UI 全程正常，故障仅限 libmpv 自建上下文。
- **Steps to Reproduce**:
  1. 冷启动 `Medium_Phone_API_36.1`（任一 `-gpu` 模式），安装诊断构建（MPVLogLevel.v + 日志转发）。
  2. 设置中任选一档解码方式，播放红果站源任一 HEVC 剧集。
  3. logcat 观察 `vo/gpu/opengl: Could not create EGL context for GLES 2.x +!`，截图视频区全黑。
- **Notes**:
  - 候选方向进展：① ~~验证既有兼容渲染开关 `duanju_rendering`（`--enable-impeller=false` 切 Skia）~~ → **Round 4/Task 9 已排除**：Skia（auto-safe）与 Skia+软解均黑屏，软解单元 discarded/unloading 清零但 `EGL_BAD_ATTRIBUTE` 仍在（证据 `build/verify/bsf/spike_skia/`）。② ~~下一方向：研究 media_kit/libmpv android gpu-context 属性~~ → **Round 5/Task 10 已解决（绕过）**：`vo=mediacodec_embed`+`hwdec=mediacodec` 经 `VideoControllerConfiguration` 构造期注入，MediaCodec surface 直出，EGL 环节被整体绕过，模拟器默认 `-gpu auto` 出画（证据 `build/verify/bsf/spike_vo/`）；`vo=gpu-next` 不可用（定制 libmpv v0.36.0 `-Dlibplacebo=disabled`，运行时 `Video output gpu-next not found!`）。③ gfxstream/镜像层 EGL 兼容缺陷本身不再需要上游修复即不影响出画；如未来需要 vo=gpu 画质特性，再按平台问题升级。
  - 测量备注：`dumpsys SurfaceFlinger --latency <BLAST>` 在 Android 16 gfxstream 镜像只返回 refresh period（16666666ns）无帧环，后续验证 fps 需换通道（如 mpv 内部 fps/掉帧日志或 Choreographer）。

