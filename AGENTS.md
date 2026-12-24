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

> 工具链门控：若 `/usr/bin/git` 或 `/usr/bin/python3` 报「You have not agreed to the Xcode license agreements」（系统后台更新 CLT 后常见，勿用 sudo 交互处理），git 改用 `/opt/homebrew/bin/git`，Python/PIL 用 `build/verify/bsf/.venv`。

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

### USB 真机（HUAWEI BAL-AL00，序列号 TVG0222711002476）

- 纯净模式拦截一切安装（`adb install` 与 `pm install` 均弹系统界面）。可后台跑 `adb -s TVG0222711002476 shell pm install -r -t /data/local/tmp/hgj.apk`（先 `adb push <apk> /data/local/tmp/hgj.apk`），再用 `uiautomator dump` 驱动弹窗（物理分辨率 **1188x2790**，勿套用模拟器坐标）：
  1. AOSP 风险提示 →「继续安装」约 (852,2621)
  2. AppGallery「应用未备案」→「了解风险」约 (594,2628)
  3. 勾选「已了解此应用存在风险」约 (650,2322) →「仍然安装」约 (594,2628)
  4. 华为帐号密码框需用户手动输入；同签名 `-r` 更新走完全流程但无需卸载（签名不同时报 `INSTALL_FAILED_UPDATE_INCOMPATIBLE`，需 `adb uninstall` 后重装）
- 该 ROM **抑制 release 应用的 Dart `debugPrint`**（logcat tag `flutter` 只见原生插件行）；原生 `android.util.Log` 自定义 tag 可读，如 `adb logcat -s DuanjuDevice:I`（设备检测输出 `deviceInfo emulator=<bool> hardware=.. brand=..`）。
- logd 环形缓冲极小，全量 `logcat -d` 中应用日志会在十几秒内被系统噪声冲掉：取证要 `logcat -c` → 启动 → 立即 `-s <tag>:I` 落盘，不要依赖事后全量 dump。

## 校验 APK 原生库

```sh
aapt list <apk> | grep -E "lib/arm64-v8a/(libduanju_core|libflutter|libapp|libmpv|libffmpegkit)\.so"
```

必须包含：`libduanju_core.so`、`libflutter.so`、`libapp.so`、`libmpv.so`、`libffmpegkit.so`。

### Android 16 模拟器投屏冒烟（Task 10h/Round 17）

- **冷启动命令（快照易损坏，勿用默认快启）**：`$ANDROID_HOME/emulator/emulator -avd Medium_Phone_API_36.1 -no-snapshot -no-boot-anim -gpu swiftshader_indirect -no-audio -no-metrics -memory 4096 -port 5554`。
  - 快照损坏症状：`Missing section footer for … goldfish_address_space` / `Error -22 while loading VM state`，host GPU 模式还会 SIGSEGV(139) 或卡在 `Enabling Vulkan`；一律 `-no-snapshot -gpu swiftshader_indirect`。
  - 默认 2GB RAM 在软解视频 + Google 系统应用 ANR 风暴下会拖死 system_server（DropBox `system_server_pre_watchdog`，全体进程 `DeadSystemException`，load avg≈35）；`-memory 4096` 并先 `pm disable-user --user 0` 禁掉 `com.google.android.apps.wellbeing/com.google.android.apps.messaging/com.google.android.as/com.google.android.googlequicksearchbox/com.google.android.feedback` 后稳定。
  - swiftshader 软解下模拟器可真实出画（host GPU 模式的 libmpv EGL 黑屏结论不适用软解模式），但整机很慢，操作间隔留足。
- **投屏冒烟结论**：TV 按钮、「投屏到电视」面板、扫描空态/重扫在 Android 运行时均正常且零 FATAL；**模拟器 slirp NAT 不转发 SSDP 多播，扫描必为空，这不是代码问题**——真实发现/出画/Range 206/控制只能在 Task 10d 用同 WiFi 真机+真电视验证。
- 运行时取证：`DuanjuDevice` tag 确认机型（emulator/ranchu）；release 应用 `/proc/<pid>/maps` shell 无权读，库加载以 feed/播放正常供数为证；证据落 gitignored `build/verify/cast-android/rNN/`。

## 播放链路

Dart `PlaybackLoader.load` → Go 核心返回本地代理地址（`http://127.0.0.1:<port>/...`，`app_stream.go` 的 `nativeStreamServer`）→ media_kit/libmpv 拉流播放。播放验证可通过：
- 进度条持续推进
- 弹幕文本刷新
- logcat 中 `c2.*.decoder` 硬件解码活跃
- 注意：模拟器播放画面黑屏是已知问题（libmpv EGL 建上下文失败，非解码失败），排查方法详见下节。

## 红果 CENC 代理解密排障（spec: hongguo-cenc-proxy-decrypt）

红果 MP4 为 CENC AES-CTR full-sample 加密（senc v0 flags=0、8 字节 IV、moov 在前），解密在 Go 本地代理完成（[mp4_cenc.go](file:///Users/bytedance/Documents/Trae-CN/temp_20261104_01/guoapp/native/core/mp4_cenc.go) 的 `parseCENCIndex`/`decryptRange`/`stripCENCBoxes`，[app_stream.go](file:///Users/bytedance/Documents/Trae-CN/temp_20261104_01/guoapp/native/core/app_stream.go) 的 `nativePrepareCENC`），libmpv 只收到明文 MP4、不再传 `decryption_key`；不支持的变体（subsample、moov 在后、解析失败）回退老的 libmpv key 路径。logcat tag `CENCDecrypt`：`ready tracks/samples/header_out/mdat_orig/total` 为索引就绪，`decrypt` 为按需解密计数，`session_end` 为会话汇总。`session_end` 在 `nativeRelease` 后由独立 goroutine 等待全部在途 HTTP 请求（`serveWG`）落账再打印，时间戳必晚于同会话最后一笔 `decrypt`，requests/samples/bytes 与逐笔累计严格闭合；若超过 3s 仍有在途请求则追加 ` inflight=1 snapshot=1` 表示 teardown 快照——看到该后缀先排查卡住的上游请求。

真机文件实证要点（2026-11-05 抓包，证据在 gitignored 的 `build/verify/cenc/r3/`）：

- **8 字节 IV 必须放在 128 位计数器的高 64 位**（`iv||0x00…`，低 64 位为从 0 起的块计数，ISO 23001-7）。写成低 64 位时合成 round-trip 测试照样绿、真机全花屏（设备日志只有海量 `Error decoding audio`）。防回归只能靠真实密文 KAT（`TestCENCKnownAnswerHongguoRealFile`），不要只信自造 fixture。
- 视频轨是 **HEVC（encv 内 frma=hvc1）+ AAC（enca→mp4a）**，两条 track 共用同一 KID；stsd 重建必须按 sinf/frma 改回原始格式并删 sinf（enca 固定字段 28 字节、encv 78 字节）。
- AAC 音频 stsc 多为每 chunk 1/2 sample 交替（3000+ 条目），必须经 `expandSampleOffsets` 展开，不能拿 stco chunk 偏移当 sample 偏移；`first_chunk` 是 1-based。
- faststart 文件 moov 与 mdat 间可能有 free box 间隔，输出头丢间隔后必须用 `adjustStcoOffsets(-gap)` 修正。
- 参考解码：`/opt/homebrew/bin/ffmpeg`（9.0.2，已装）支持 `-decryption_key <hex>` 解 CENC，可对 Go 输出做零错误基准对比。
- 重新抓上游：签名 URL 时效短；请求必须带 iPhone Safari UA（`config_defaults.go`）与 `Referer: https://novel.snssdk.com/`。临时调试日志（如输出上游 URL/key）用后必须删除，不得提交。
- **prepare 头部拉取的半截响应陷阱（Round 5/6 实证）**：红果 CDN 会偶发传输中途断连——响应头声明完整 `Content-Length=6492535`，`io.ReadAll` 实得 3472108 且 read error 曾被丢弃；半截头使 mdat box size 越出 buffer，曾被误判成「不支持变体」（`moov_or_mdat_out_of_head`）清空 key、整会话永久回退 libmpv，表现为「能出画但 logcat 无任何 CENCDecrypt ready」。现行 `nativePrepareCENC` 已硬化：父 ctx 30s 兜底 + 每次尝试独立 10s ctx、最多 3 次间隔 100ms，按 Content-Length（缺失时用 Content-Range 跨度）校验完整性后重试；非 200/206 立即 `head_status=<code>` 不重试。
- **无 ready 先看 fallback reason 分诊**：`head_status=403` 多为签名过期（不可恢复）；`upstream_deadline`/`head_read:deadline` 是网络超时（先确认模拟器→CDN 链路，宿主 `curl` 正常不代表模拟器内正常，libmpv 回退路径会同时转圈）；`head_short_body=<got>/<want>` 为 CDN 截断且三试未恢复；`moov_or_mdat_out_of_head`/`parse:`/`strip:` 才是真正不支持的变体。排查顺序：先网络后变体，不要把网络劣化误记成代码缺陷。
- **切集瞬间的 `Error decoding audio` 突发先按 reconfig 噪声分诊**：劣化窗口恢复后首个代理集打开、或在切集瞬间连做 seek 时，Flutter Diary 可能刷数千条 `Error decoding audio`（~293/s，持续数秒），同时刻伴随视频解码器 teardown/recreate 与 AudioTrack 建/销风暴。判据：错误只集中在切集秒级窗口、之后稳定代理播放（含 seek）零新增、AudioTrack 持续投递数百万帧、**0 `Error decoding video` 且截图无花屏**，即良性 reconfig；真实解密错误（如 Round 2 IV 高低位写反）表现为视频花屏 + 音频错误全程持续不断。

## 模拟器视频黑屏排查（spec: emulator-black-screen-fix）

- 现象：本机模拟器（`Medium_Phone_API_36.1`）播放时进度/弹幕/音频正常，视频区纯黑；真机（USB 连接手机，序列号以 `adb devices` 为准）正常。
- 根因（Round 3 GPU×hwdec 12 组矩阵实证，结论表 `build/verify/bsf/matrix.md`）：libmpv `vo/gpu/opengl` 在 media_kit_video 提供的 Android Surface 上 **GLES 2.x EGL context 创建 100% 失败**（EGL Display 查询正常、无成功后的 `GL_VERSION`，日志 `Could not create EGL context for GLES 2.x +!` → `Failed initializing any suitable GPU context!`），与 `-gpu` 模式、hwdec 档位均无关；Flutter 自身 EGL/UI 正常。硬解路径的 `MediaCodec discarded an unknown buffer`/组件卸载只是次生现象——`hwdec=no` 纯软解时二者清零仍黑屏。
- 已排除的杠杆：四种 `-gpu` 模式全黑且两两等价（auto≡host：Metal 转换器 GLES3.0；angle≡swiftshader：ANGLE/SwiftShader GLES3.1，申请 GLES2 同样失败）；三档 hwdec（auto-safe/mediacodec-copy/no）全黑；**Skia 兼容渲染（`--enable-impeller=false`）同样全黑**——Round 4 实测 Skia+auto-safe 与 Skia+hwdec=no（goldfish 解码器 0 行、discarded/unloading 清零）仍刷 `EGL_BAD_ATTRIBUTE`，证据 `build/verify/bsf/spike_skia/`。即换 GPU 模式、回退解码器、换 Flutter 渲染器三条路都不足以出画。
- **可行出画方案（Round 5/Task 10 实证）**：模拟器下用 `vo=mediacodec_embed` + `hwdec=mediacodec`（MediaCodec surface 直出 media_kit 的 wid Surface → SurfaceTexture → Flutter 外部纹理），整体绕过 libmpv 自建 EGL；默认 `-gpu auto` 即出画，EGL_BAD_ATTRIBUTE/建上下文失败归零（6/6 帧 mean 43.8–86.0、diff 34.7–62.3，证据 `build/verify/bsf/spike_vo/`）。落地约束：① vo 必须在 [playback_handle.dart](file:///Users/bytedance/Documents/Trae-CN/temp_20261104_01/guoapp/lib/ui/player/playback_handle.dart) 的 `VideoController(...)` 构造期经 `VideoControllerConfiguration(vo: 'mediacodec_embed')` 注入——media_kit_video 2.0.1 官方支持该 vo，widListener 保证 `vo=null → android-surface-size → wid → vo → vid` 顺序（`android_video_controller/real.dart:55-70`，embed 还需 vid 重初始化）；wid=0 时提前 `setProperty('vo',...)` 会触发 `vo_mediacodec_embed.c:40` 断言 SIGABRT。② 配套 hwdec 是 surface 模式的 `mediacodec`（不是 mediacodec-copy/no）。③ 随包 libmpv v0.36.0 构建时 `-Dlibplacebo=disabled -Dvulkan=disabled`，`vo=gpu-next` 未编入（运行时报 `Video output gpu-next not found!`），不要走该方向。④ media_kit_video 自带 `Utils.IsEmulator`（模拟器默认 hwdec=no），但 App `_configure()` 的 auto-safe 会覆盖；正式修复以自有模拟器标记门控（spec Task 4/5），真机 vo 保持默认 gpu、逐行等价。已知良性噪声：reconfig 时 `Codec2Client setOutputSurface ... BAD_INDEX`、集间切换瞬间少量 `discarded an unknown buffer`（无组件卸载）。
- 候选方向已收敛：GPU 模式×3、hwdec×3、Flutter 渲染器×2 全部排除（见上）；mpv 属性方向由 Task 10 解决。若未来需要 vo=gpu 画质特性，EGL 失败才需作为 gfxstream/镜像层问题向上游升级。
- spike 复跑：`build/verify/bsf/spike_vo_run.sh <variant>`（诊断构建用临时 dart-define `MPV_VO` + `MPV_EXTRA`，插桩已还原，详见 `build/verify/bsf/spike_vo/README.md`）。
- 矩阵复跑：证据脚本在 `build/verify/bsf/`（该目录被 gitignore）：`matrix_boot.sh <auto|host|angle_indirect|swiftshader_indirect>` 冷启动，`matrix_run.sh <mode> <optimized|hardware|software> <ep_x> <ep_y>` 跑单组合，`matrix_all.sh` 跑全量 12 组；产物在 `matrix/<gpu>_<hwdec>/`。诊断构建曾临时把 [playback_handle.dart](file:///Users/bytedance/Documents/Trae-CN/temp_20261104_01/guoapp/lib/ui/player/playback_handle.dart) 的 `MPVLogLevel.error` 提升到 `.v` 并转发 `player.stream.log`（tag=mpvdiag），用后必须还原。
- 设备口径：模拟器只用本机 AVD，真机只用当前 USB 连接手机，不用云真机替代。
- 测量注意：`dumpsys SurfaceFlinger --latency` 在 Android 16 gfxstream 镜像只回 refresh period 一行、无帧环，fps 需换通道；出画判定用 `pixel_metrics.py` 的视频区 mean/std/frame_diff（阈值 mean≥12、std≥12、diff≥4）+ 截图人眼复核。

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
- 发现页「继续第 N 集」胶囊：约 (620, 828)。注意它**只跳转剧集详情页，不直接起播**；起播需再点详情页底部「继续播放·第 N 集」深色长条 (623, 2226)。
- 详情页「继续播放·第 N 集」按钮：约 (623, 2226)
- 设置路径：我的 tab (900,2230) → 设置行 (480,1530) → 播放项 (500,555) → 解码方式行 (540,848)（弹窗选项 y：默认 1127 / 硬解兼容 1293 / 软解兼容 1456）；兼容渲染开关 (912,1065)，确认重启弹窗「立即重启」(770,1355)。
- 播放器内首次点按往往只唤出控制层，返回箭头 (68,130) 需再点一次才退出。
- 播放器进度条 y≈2136（点 y=2160 会落到选集面板、不触发 seek）；拖动进度条后可能进入暂停态（中央播放钮 (540,1200) 恢复，勿误判为解码冻结）。
- 详情页选集格（91-100 tab）：两行格 y≈1490-1770、每格宽 ~200，ep91 中心约 (139,1550)；**点选集格直接起播**（不是仅选中）。
- CENC 日志里 `ready` 后接 `session_end requests=0` 是下一集 **preload**（预建索引不 serve，切集时丢弃重建），非异常。

模拟器冷启动：勿用 `nohup ... &` 包在普通 shell 命令里——命令会话结束后模拟器进程会被一并回收；用后台常驻方式启动（`emulator -avd Medium_Phone_API_36.1 -gpu auto -no-snapshot-load -no-snapshot-save -no-boot-anim -port 5554`），再 `adb wait-for-device` + 轮询 `sys.boot_completed`。

像素分析环境：若 `/usr/bin/python3` 被 Xcode license 门控拦截，使用 `build/verify/bsf/.venv`（uv 创建，已装 Pillow）；脚本 `build/verify/bsf/pixel_metrics.py` 输出视频区 mean/std/帧间差与进度条滑块位置：

```sh
build/verify/bsf/.venv/bin/python build/verify/bsf/pixel_metrics.py frame0.png frame1.png
```

## 测试

```sh
flutter test --dart-define=DISABLE_REMOTE_IMAGES=true
cd native && go test -race ./...
```

Android Kotlin JVM 单测（需 JDK 17；测试报告输出在项目根 `build/app/test-results/testDebugUnitTest/`）：

```sh
cd android && JAVA_HOME="$(/usr/libexec/java_home -v 17)" ./gradlew :app:testDebugUnitTest
```

## iOS 构建与真机验证（spec: hongguo-cenc-ios-device-verify）

Go 核心在 iOS 编为 c-archive 静态库（GOOS=ios，arm64-apple-ios15.1），合成 `ios/DuanjuCore/DuanjuCore.xcframework`（gitignored），经本地 pod 链入 Runner。必须先编核心再编 App：

```sh
python3 scripts/build_ios.py --core-only   # 产物 ios/DuanjuCore/DuanjuCore.xcframework（ios-arm64/libDuanjuCore.a）
python3 scripts/build_ios.py               # pub get + pod install + flutter build ios --release --no-codesign
# 产物：dist/ios/hongguojian-<ver>-ios-unsigned.ipa 与 build/ios/iphoneos/Runner.app
```

脚本内置校验：Runner 可执行/arm64/无 embedded.mobileprovision/无签名/含 `_DuanjuRequest`/`_DuanjuFree` FFI 符号/IPA zip 完整。Go 链接参数与 `--dart-define=ALL_SOURCES=false` 版本一致性要求同 Android。

### 签名与真机安装

- 真机：ChaoZhang的iPhone（iPhone14,7 / iOS 27.0.1 / UDID `00008110-001A40DA01D9401E`）。
- **Team 坑**：证书名是 `Apple Development: Tengfei Zhao (NY3H32GXUU)`，但真实 Team 是证书 subject 的 **OU=`3MF33VYS33`**；名字里的 NY3H32GXUU 只是个人 id 串，拿它当 DEVELOPMENT_TEAM 会报「No Account for Team」。本机有通配 profile `3MF33VYS33.*`（含目标 UDID）。
- 给 Runner app target 三个 config（Debug `97C147061CF9000F007C117D` / Release `97C147071CF9000F007C117D` / Profile `249021D4217E4FDB00AE95B`）本地加 `CODE_SIGN_STYLE = Automatic;` + `DEVELOPMENT_TEAM = 3MF33VYS33;`，然后：

```sh
flutter run --profile -d 00008110-001A40DA01D9401E --dart-define=ALL_SOURCES=false
```

- **pbxproj / workspace / Podfile.lock 的签名与 pod 集成改动一律不提交**（机器相关、pod install 可再生成）；提交前 `git restore ios/Runner.xcodeproj/project.pbxproj ios/Runner.xcworkspace/contents.xcworkspacedata`，`ios/Podfile.lock` 保持 untracked。

### 取证与自动化（iOS 27 实测）

- **stderr(fd2) 在 iOS 27 上被 `flutter run` 完整捕获**：非 Android 的 `cencPlatformLog`（[cenc_log_other.go](file:///Users/bytedance/Documents/Trae-CN/temp_20261104_01/guoapp/native/core/cenc_log_other.go)）写 `CENCDecrypt: <event>` 到 stderr，无需 cgo NSLog。直接保留 `flutter run` 输出即可拿到 ready/decrypt/session_end 全量事件。
- JSONL 诊断事件（cenc_decrypt_ready/fallback/failed）在容器内 `Library/Application Support/logs/app.log`，用 devicectl 拷出：

```sh
xcrun devicectl device copy from --device 00008110-001A40DA01D9401E \
  --domain-type appDataContainer --domain-identifier com.duanju.duanjuApp \
  --source "Library/Application Support/logs/app.log" --destination .
```

- UI 自动化：设备上 WebDriverAgent 经 go-ios 转发到 `http://127.0.0.1:8100`（屏幕 390×844 points = 1170×2532 px @3x）。零依赖客户端见 gitignored 的 `build/verify/cenc-ios/r1/wda.py`；注意点击端点是 `/session/<sid>/wda/tap`（旧的 `/wda/tap/0` 返回 404）。
- 播放器 seek（WDA 实测）：进度条 y 在 **734–806 points 间随底部选集面板状态变化**（面板展开时约 734–739），不要写死坐标；先截图按粉色像素（r>225、r>g+32）实测进度线 y 与轨道 x 范围（轨道约 x=18–375 points）。横向 `drag` 会被底部手势误识别为弹出「播放设置」面板而非拖动进度；改用 `wda.py tap <x> <实测y>` 点按进度线跳转（点按会同时暂停，再点画面中央约 (195,400) 播放钮恢复）；点面板外上方 (195,300) 可关闭设置面板。tap 进度是否重建播放器不确定：可能生成新 CENC 会话（新 session id，各自独立闭合），也可能留在同一会话——同会话多次 seek 会产生 tail/mid-mdat 重叠 Range（如实测 req2 5843269-EOF 229 samples、req3 691819-EOF 8494 samples），后续 seek 命中已缓冲区间不再发请求；audit.py 对重叠 range 按逐笔累计口径核对，session_end 的 samples/bytes 等于累计值，仍判平衡。
- 会话平衡审计：`build/verify/cenc-ios/r1/audit.py <syslog>`（正则适配 syslog 文本的 `CENCDecrypt:` 前缀），输出每会话 requests/samples/bytes 闭合、ready 基线、Range 末偏移==totalOut，末行 `RESULT: ALL OK`。ep100 基线同 Android：tracks=2 samples=9440 header_out=142334 mdat_orig=218182 total=5988692，totalOut=5912844。
- iOS 真机走 libmpv 默认 vo=gpu + Metal/Impeller，无 Android 模拟器 EGL 黑屏问题；整文件常被单笔 req1 缓冲，seek 不再产生新 CENC 请求（FR-6 允许，平衡仍闭合）。
- **晚高峰 head_read 环境窗口（Round 8 发现 / Round 9 收口）**：若多个全新会话在 prepare 阶段连续 `fallback reason=head_read:deadline`（跨多个 `*-reading-video.qznovelvod.com` edge、跨冷启动，回退耗时约 27–31s），但同一签名 URL 经 libmpv 回退路径在设备上播放清晰、宿主 `curl https://<edge>/` 的 TTFB 仅几十毫秒（403 快速返回），判为设备侧到大范围 body 投递降级的**环境网络**，非代码缺陷（`head_read` 而非 `upstream_` 表示响应头很快、仅 body 读超 10s；Go 代理 HTTP/2 + `Range: bytes=0-32MB` 整段头读受硬期限约束，ffmpeg HTTP/1.1 渐进+预缓冲可容忍）。不要改冻结的解密逻辑，原地隔几分钟重试即可：Round 9 实测窗口约 25 分钟自愈（20:57 最后一笔回退 → 21:18 首个 ready → 21:22 正式播放会话 ready），且成功会话命中的 v95-aw edge 正是 34 分钟前失败的同一集群——**时间性、非 edge 绑定**。重试技巧：退出播放器重进会生成新签名 URL（可能换 edge）；换集播放也会触发下一集的后台预取。取证审计时若 frun.log 混有窗口抖动期的 fallback-only 会话（audit 判 OPEN/PROBLEM），用 `tail -n +<clean-ready 行号> frun.log > frun_proxied.log` 切出干净窗口再跑 audit.py，应得 `RESULT: ALL OK`；全日志结果作为窗口证据一并保留。
- **PlaybackPreloader 行为**：播放当前集时 App 会在后台 prepare 下一集（经 CENC 代理），日志中表现为「ready 但无 decrypt、最终 `session_end requests=0 samples=0 bytes=0`」的会话，属正常（预取未被取用/被新 prepare 取代），审计判 OK，不要误报为泄漏。连播接管时也可能不取预取而新建会话。
- **看门狗换路与 `mdat_read:canceled`（Round 10，见 spec Issue 2）**：播放位置约 20s 不推进时 App 打印 `[Diary] [Play] 自动恢复 原因=position_stalled_20s 处理=alternative 线路=1/10` 并销毁播放器换备用线路；被销毁播放器在途的 mdat Range GET 因 ctx 取消产生 `CENCDecrypt: failed ... error=mdat_read:canceled` 并落 `stream.cenc_decrypt_failed`。这是**客户端主动取消、非解密失败**（通用 helper nativeLogError 本就吞 Canceled，仅 CENC failCENC 漏判，Issue 2 跟踪修复），用户侧无异常（换路后清晰播放）。降级窗口里全量审计因此可能 failed>0/多个 OPEN 会话，仍以干净窗口切片 `RESULT: ALL OK` 为准；窗口持续时间可超 40 分钟，除退出重进外，切到 ep99 播放并等其自动连播 ep100，是命中间歇性 ready（预取/连播新会话）的有效手段。

## 投屏（DLNA）与本机虚拟电视（spec: ios-screen-cast）

播放页 TV 入口 → Dart DLNA 发送端发现/控制 → iPhone 本机 Swift「虚拟电视」接收器（loopback 自测）。规划与任务见 `.trae/specs/ios-screen-cast/`。

- **协议**：仅 DLNA/UPnP MediaRenderer（SSDP 发现 + AVTransport/RenderingControl SOAP）。BDLE/AirPlay/DIAL 与真实局域网电视为后续（Task 10），本轮不做。
- **协议路线决策（Task 10e/Round 15，详见 specs tasks.md）**：真实大陆电视路线 = 自研 DLNA 基线 + 乐播 `LBLelinkKit` 发送端**推送**为主、DLNA 兜底，未来收敛到 `CastTransport` 抽象（落地 Task 10g，受 Multicast entitlement/真机机房/乐播报价三个外部前置约束）；**禁止**自研/内置 AirPlay 接收端（MFi 认证芯片+FairPlay+国行零覆盖）、不逆向私有 Lelink、不引入 Google Cast/Miracast/DIAL；AirPlay **发送端**（AVRoutePickerView）P2 延后——libmpv 不接 AirPlay 路由需另起无头 AVPlayer，且音量只能走系统、cookie/自定义 header 不转发（token 必须在 URL 路径，现状即如此）。
- **端口约定（仅 loopback）**：接收器 SSDP 应答 UDP `127.0.0.1:19001`；设备描述 + SOAP HTTP `127.0.0.1:18080`（`/description.xml`、`/control/avtransport`、`/control/rendering`）。发送端默认探测目标按平台区分（`defaultSsdpTargetsForPlatform()`）：iOS 只探 loopback 19001；Android 只探多播 `239.255.255.250:1900`（不做无意义 loopback 探测）。
- **Android 发送端入口（Task 10f/Round 16，构建与模拟器冒烟见 Task 10h/Round 17）**：TV 按钮门控 `castEntrySupported`=iOS+Android；本机虚拟接收器门控 `castVirtualReceiverSupported`=仅 iOS（设置→诊断调试入口在 Android 隐藏，UiKitView 是 iOS-only）。Go 局域网出口随 `scripts/build_native.py --platform android` 的 c-shared 整包编译进 `libduanju_core.so`，castLan* action 与 iOS 同码路径，无需 Java/Kotlin 改动；Round 17 已用 strings/aapt 与 APK 装机冒烟实证。Android 权限已齐：M-SEARCH 应答是**单播 UDP**（INTERNET 足够，不需要 MulticastLock）；DLNA 明文 HTTP 走 `usesCleartextTraffic=true`。要接收多播 NOTIFY 才需 `CHANGE_WIFI_MULTICAST_STATE`+MulticastLock（平台通道），留 Task 10d。
- **SSDP 收发 socket 模式（Round 16 定稿 + Round 20 增补）**：`IoCastSsdpTransport` 三种模式——① `loopbackOnly`（iOS 无本地网络授权）：主 socket 绑 `127.0.0.1`，只探 loopback 19001；② `physicalLanUnicast`（iOS 有本地网络授权但无 Multicast entitlement，Task 20）：主 socket 绑 `0.0.0.0`、**不 joinMulticast**，对手机 /24 子网（10.0.0.0/8 自适应 /22，上限 /20）逐台发单播 M-SEARCH 到 :1900，失败逐台吞掉，1.2s 后第二轮清扫（Timer，dispose 可靠取消），loopback 探测保留；③ `physicalLan`（iOS 双门禁通过 / Android）：主 socket 绑 `0.0.0.0`、joinMulticast 收 NOTIFY，同时探多播组 + loopback + 单播清扫。**关键事实**：单播 UDP M-SEARCH 只需本地网络隐私授权，不需要 Multicast entitlement——因此模式 ② 可在 Apple 审批落地前发现真实电视。SSDP 应答是电视按 MX（最长约 2s）单播回发送 socket 的，100ms 即关的一次性 socket 必然收不到（Round 10 的 `_sendMulticastIsolated` 已删除）。
- **手动输入设备地址（Task 12/Round 19，无多播兜底路径）**：设备列表弹窗底部常驻「手动输入地址」入口（扫描/列表/空态均可达）。`parseManualDescriptionUrl`（cast_protocol.dart，纯函数、可单测）把 `ip`/`ip:port`/`ip:port/path`/`http(s)://…` 归一为绝对描述 URL，裸 host 默认补 18080 + `/description.xml`，非法输入返 null；`CastDiscovery.resolveManualRenderer` 只初始化 HTTP description fetcher（`_ensureFetcher` 与 `_ensureTransport` 拆开），**绝不绑定 SSDP socket、不发任何多播**，按 UDN 去重并入 `devices`；`CastService.addManualRenderer` 吞掉一切异常返 null 且不改连接状态，设备随后走唯一 `connect()` 路径（LAN 出口/loopback 处理与发现设备一致）。这条路径让真机电视联调（10d）不再被 Apple Multicast entitlement（10b）卡住。Widget 测试坑：`showDialog` 弹出的对话框 pop 后仍有 150ms 反向过渡动画，路由在动画结束前不离开 widget 树（`find` 仍命中）；而弹窗下层的扫描 `CircularProgressIndicator` 无限刷帧，**禁用 `pumpAndSettle`**，取消/成功后用 `pump(Duration(milliseconds: 200))` 推进过渡再断言；若对话框打开后只做零时长 `pump()`（入场动画停在 0），pop 会一帧内完成，两种时序都是正确行为。
- **数据面零 Go 改动**：投屏 URL 直接复用当前会话 `PlaybackPlan.url`（`http://127.0.0.1:<port>/<token>/…` 的 CENC 解密后明文 MP4）。接收器与发送端同机同进程，AVPlayer 经 loopback 拉流（含 Range/206）。**禁止**改 `mp4_cenc.go`/`app_stream.go` 的会话/解密逻辑；loopback 自测路径不新增监听。真实局域网的 `0.0.0.0` 出口只允许走下文「局域网投屏出口」的默认关闭令牌门禁组件，不得另开裸监听或打开 Multicast entitlement。
- **隔离重写**：发送端（纯 `dart:io`）与接收器（Swift + AVFoundation/Network）均按 UPnP 契约独立实现，**不得 vendor/拷贝** `BDByteCast` 或 `screen_cast_virtual_receiver` 源码，不引第三方 Flutter 依赖、不引 KMP/Gradle。
- **新增目录**：`lib/cast/`（发送端内核：device/discovery/dlna_client/service）、`lib/ui/cast/`（设备列表弹窗、控制面板、虚拟电视调试页）、`ios/Runner/CastReceiver/`（Swift 接收器 + PlatformView，加入 Runner target）。
- **接收器生命周期**：默认关闭，仅 设置→诊断「投屏虚拟电视（调试）」可开；全局至多一个实例，随开关/页面销毁可靠 stop（关 SSDP/HTTP、释放 AVPlayer 与端口），回到前台不残留重复监听。
- **HTTP 分帧坑（Task 3 实证）**：`HttpSoapTransport` 用 dart:io 且未设 `contentLength`，SOAP 请求体走 `Transfer-Encoding: chunked`（无 Content-Length）。接收器的最小 HTTP/1.1 必须**同时**解码 chunked 与 Content-Length，否则读到空 body → CurrentURI 缺失 → SOAP 402 → HTTP 500；用带 Content-Length 的 Python/curl 手测会全 200，形成假阴性，务必以真实 Dart 发送端验证。
- **接收器宿主机自检（不入真机即可跑 TR-3.x）**：证据在 gitignored 的 `build/verify/cast-receiver-macos/`（SwiftPM harness：把生产 Swift 拷入 `Sources/CastReceiverCore/`，FakeMediaEngine 墙钟推进位置）。harness 只拷 **Flutter-free 的 8 文件**（`CastDLNAProtocol/CastMediaEngine/CastPlaybackStateMachine/CastAVPlayerEngine/CastSsdpResponder/CastDLNAHttpServer/CastVirtualReceiver/CastReceiverViewRegistry`）；`CastReceiverBridge.swift`/`CastTVPlatformView.swift` 依赖 Flutter+UIKit，**不得**拷入任何 macOS SwiftPM 包。改 Swift 后必须重新拷文件再 `swift build`，再从包根 `flutter test build/verify/cast-receiver-macos/probe_test.dart`（驱动真实 Dart 发送端打真实 Swift 协议栈）。
- **接收器原生 XCTest（Task 16/Round 22 起，随仓库提交）**：`ios/CastReceiverHostTests/` 是唯一提交进 git 的 Swift 测试包（SwiftPM，macOS 宿主运行；其 `Sources/` 与 `.build/` gitignored）。一条命令完成拷贝+测试：`scripts/run_cast_receiver_host_tests.sh`（从 `ios/Runner/CastReceiver` 拷 9 个 Flutter-free 文件到包内 `Sources/CastReceiverCore/` 后 `swift test`，含 Task 14 的 `CastLanPermissionProbe`；新增 Flutter-free 生产 Swift 文件时同步把文件名加进脚本的 `PRODUCTION_FILES` 与 pbxproj）。注意 Swift 6 编译器下 `NSHashTable<T>.weakObjects()` 要求 T 是具体类类型，协议存在体不通过——注册表因此设计为类约束泛型 `CastReceiverViewRegistry<Surface: AnyObject & CastPlayerSurface>`。
- **引擎线程模型（Task 16 实证的楔死根因）**：AVFoundation 的 KVO 闭包在其私有队列回调，旧实现直接在闭包里读写 `wantsToPlay` 并调 `player.play()`，与主线程 load/play 形成数据竞争，readyToPlay 早于 Play 时可把状态楔成 STOPPED 而声音继续。规则：① 所有 transport 决策只允许在主线程发生——KVO 闭包只映射载荷再 `DispatchQueue.main.async` 回主线程；② 决策逻辑集中在纯值类型 `CastPlaybackStateMachine`（无 AVFoundation/无线程，时序类缺陷用有序方法调用在宿主 XCTest 确定性复现，不要 mock AVPlayer）；③ 引擎 `publish(_:)` 带 `dispatchPrecondition(.onQueue(.main))`，快照经 NSLock 发布；④ 晚绑定视图逻辑放 Flutter 无关的 `CastReceiverViewRegistry`（弱表 + add 即绑活 player + 首帧当前 snapshot），Bridge 只做通道委托。
- **iOS 侧 Swift 类型检查**（含 Flutter 依赖的 Bridge/PlatformView，不入 SwiftPM）：`xcrun swiftc -typecheck -sdk $(xcrun --sdk iphonesimulator --show-sdk-path) -target arm64-apple-ios15.1-simulator -F "$HOME/flutter/bin/cache/artifacts/engine/ios/Flutter.xcframework/ios-arm64_x86_64-simulator" ios/Runner/CastReceiver/*.swift`，最终以 `python3 scripts/build_ios.py` 整包编译为准。新增 `ios/Runner/CastReceiver/*.swift` 必须在 pbxproj 四处登记（PBXBuildFile/PBXFileReference/CastReceiver PBXGroup/PBXSourcesBuildPhase，沿用 DCAA/DCAB 固定 ID 序），且仅限文件引用，签名/工作区改动提交前 `git restore`。
- **质量门（与全局一致）**：`flutter analyze`（0 issue）、`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true`、`cd native && go test -race ./...`。新增 Dart 的 SSDP/XML/SOAP/时间换算必须用可注入假端点单测，目标新代码 100% 覆盖。Task 13（Round 20）起 `lib/cast/` 与 `lib/ui/cast/` 全部 10 个文件 lcov 零未覆盖行——LAN 失败/竞态清理分支（grant 撤销、cast-owned 会话 release、出口关停）用 Completer gate 接缝测试：fake 的 `castLanOpen`/客户端 `setUri`/`play` 在记录调用后挂在 gate 上，测试经 `waitUntil`（真实事件循环轮询调用记录）确认进入 pending，再 `disconnect()` 推高 generation 并放开 gate，断言资源释放。注意 gate 必须在 `connect()` 成功后再安装（否则 connect 自身挂死 30s 超时）；pending 中断开后 `_shutdownClient` 已把 `episodeIndex` 复位为 -1，断开口断言只看令牌/会话释放。
- **iOS 权限**：`Info.plist` 已含 `NSAllowsLocalNetworking=true`，新增 `NSLocalNetworkUsageDescription` 与 `NSBonjourServices=(_ssdp._udp)`（后者供后续真实局域网，占位）。loopback 自验不依赖本地网络弹窗/Multicast entitlement。
- **Multicast entitlement 工程化与权限通道（Task 14/Round 23）**：物理 SSDP 多播需要两个独立门禁——① 签名进包的 `com.apple.developer.networking.multicast` entitlement（Apple 人工审批）；② 用户的本地网络隐私授权（系统弹窗，Apple 无公开查询 API）。工程约定：
  - `ios/Runner/Runner.entitlements` 随仓提交但**默认不生效**；`Debug.xcconfig`/`Release.xcconfig` 末尾 `#include? "CastMulticast.local.xcconfig"` 可选注入 `CODE_SIGN_ENTITLEMENTS = Runner/Runner.entitlements`，本地开关文件被 .gitignore 忽略（模板见 `CastMulticast.local.xcconfig.example`，`cp` 即开）。审批落地前主干保持零 entitlement 可自动签名；双向验证用 `xcodebuild -workspace ios/Runner.xcworkspace -scheme Runner -configuration Debug/Release -showBuildSettings | grep CODE_SIGN_ENTITLEMENTS`（无文件时无输出、有文件时两个配置均指向 Runner.entitlements）。
  - Apple 门户申请步骤：App ID `com.duanju.duanjuApp` → 勾 Multicast Networking capability → Account Holder/Admin 提交申请 → 等待人工审批；审批通过后把本地开关文件打开即可，代码无需改动。
  - 原生侧 `CastLanPermissionProbe.swift`（Flutter-free，进宿主 SwiftPM 包）：entitlement 经 dlsym 动态解析私有 SPI `SecTaskCreateFromSelf`/`SecTaskCopyValueForEntitlement` 读取（无 bridging header 依赖、符号缺失安全降级 false）；隐私状态经 link-local `NWConnection`（UDP `169.254.1.1:1900`）探针推断——ready=granted、EACCES/EPERM 或描述含 permission=denied、其余等到 10s 超时=undetermined；`CastLanPermissionController` 缓存状态、新请求取消在途探针（cancel 后保证不回调）。Flutter 薄封装 `CastLanPermissionChannel.swift` 注册 `duanju/cast-lan-permission`（方法 `capabilities`/`requestLocalNetwork`），AppDelegate 与 `duanju/device` 同范式注册。
  - Dart 侧 `lib/cast/cast_lan_permission.dart`：`CastLanCapabilities`（entitlement×localNetwork 双门禁，`physicalMulticastAllowed` 全真才 true）+ `CastLanPermission`（MethodChannel 可注入、`isIOS` 可注入；非 iOS 平台恒报 unrestricted 且不触通道）。宿主测试平台 `Platform.isIOS=false`，默认构造走 Android 短路分支。
  - 新增 Flutter-free 生产 Swift 文件必须同步加入 `scripts/run_cast_receiver_host_tests.sh` 的 `PRODUCTION_FILES` 与 pbxproj 四处登记；Flutter 依赖文件（Channel/PlatformView）只入 pbxproj。
- **加密 plan 不可投屏（Round 10 实证）**：AVPlayer 只解明文。借入的本机 plan 若 `decryptionKey` 非空（Go 代理回退加密透传、仅供 libmpv），`connect()`/`next()` 必须重新 `repository.resolve` 一个 cast-owned 明文 plan 并在失败/陈旧/断连时 release；降级窗口里发起连接本身就是一次新的 ready 尝试，中文错误条兜底。
- **投屏错误文案边界（Round 12 实证）**：Go 桥接的原始英文 error（`context canceled`、`*_deadline`、`*_canceled` 等）禁止直达投屏 UI。resolve 失败一律经 `lib/cast/cast_error_mapper.dart` 的 `castResolveErrorMessage(error, fallback:)` 归一：取消/超时/死线 → 统一网络中断文案，中文精选 `AppFailure` 原样透传，其余英文/未知 → 调用点中文 fallback；原始 error 只进 `DiaryService` 日志。新增 resolve 调用点必须走该 mapper，不得再直接透传 `AppFailure.message`。
- **局域网投屏出口（Task 10a，默认关闭）**：`native/core/cast_lan_exit.go` 的 `castLanExit` 是唯一允许绑 `0.0.0.0` 的投屏组件，与 loopback `nativeStreamServer` 隔离；仅经 FFI action `castLanStart`/`castLanStop`/`castLanOpen`/`castLanRelease` 驱动，没有调用方启动时运行时零局域网端口。安全契约：每授权独立 24 字节随机 hex cast token（恒定时间比较），令牌只反代到登记的精确 loopback 明文 URL（不可越权其他会话），无 token/无效 token/路径不符 → 403，非 GET/HEAD → 405，上游故障 → 502；HLS（.m3u8）拒绝（分片 URL 是 loopback，电视无法回源）。Dart 接线（Task 10c，`cast_service.dart`/`core_bridge.dart`）生命周期约定：仅非 loopback 设备（`CastDevice.isLoopback`）连接时 `castLanStart`，**start 成功即注册 `_lanMode/_lanEndpoint`**（pending 连接被中断也要回收出口）；每集 `castLanOpen` 独立 grant，切集时新 grant 的 setUri/play 成功后才 release 旧 grant，失败释放新 grant 并保留当前投屏；断连/dispose 先 release grant 再 `castLanStop`；loopback 路径直连 plan.url、不经出口。调试页「局域网投屏出口（自检）」卡的启动仅页面保活，离开页面须 best-effort stop——dispose 中用 `Future.sync` 同步发起，不要包 `Future(() => …)`（零延时 timer 在单次 `tester.pump()` 下不触发，真机上也平白延后回收）。测试接缝 `castLanListIfaces`/`castLanRouteIPv4`/`castLanRandRead`/`castLanDefaultBind` 仅供 `cast_lan_exit_test.go` 使用；宿主沙箱禁止自连局域网 IP（实测 EOF），主机测试固定 loopback 通告地址，真实电视回连只能靠真机 TR-10.2 验证。**源地址可达性排名（Task 20 实证）**：OS 接口枚举顺序无意义——真机上 utun 隧道地址（如 192.168.50.21）可能排在 en0 Wi-Fi 前，使电视回连 URL 指向不可达子网。`castLanAdvertiseHost` 选择顺序：① `castLanRouteIPv4` UDP 拨号查系统路由表实际源地址（不发包、不触发隐私弹窗）；② `pickCastLanIPv4` 四档排名（物理 Wi-Fi/有线 RFC1918 私网 > 物理公网 > 未知私网 > 未知公网，排除 lo/utun/tun/pdp_ip/awdl 等虚拟/蜂窝接口）；③ 127.0.0.1 兜底。Dart 侧 `selectPreferredLanIPv4` 同策略。
- **真机取证通道（Round 10/11 实证）**：`flutter run` 控制台卡顿后，以 devicectl 拷容器 `Library/Application Support/logs/app.log`（JSONL：`cenc_decrypt_ready`/`cenc_fallback`/`cenc_decrypt_failed`/`session_cancel`，UTC 时间）为可靠侧信道，轮询 ready 事件捕捉间歇窗口；Swift 接收器事件看 go-ios syslog 的 `castdiag` 标记（`ssdp reply`、`http req ... -> 200`、`av load/play/ready/tick/seek/volume/stop`、`loopback=true`）。Go `session_end`/release 只走 `flutter run` stderr，syslog 与 app.log 都看不到，release 正确性以单测断言 + 多轮循环池不耗尽为准，勿在 syslog 里追。
- **提交约束**：沿用 iOS 章节——`project.pbxproj`、`Runner.xcworkspace/contents.xcworkspacedata` 的签名/工作区改动提交前 `git restore`，`ios/Podfile.lock` 保持 untracked；仅提交投屏 Dart/Swift 源码、Info.plist（业务键）、文档。
- **断开后续播（Task 11）**：默认行为是断开保持暂停；续播为面板 opt-in（`LocalStore.castResumeOnDisconnect`，默认 false、持久化）。`CastService.disconnect()` 返回 `CastDisconnectOutcome?`（在 `_shutdownClient` 前快照 `_index/_position/_duration`；空闲/连接中 `_index<0` 返回 null），面板在 `Navigator.pop` 前经 `onDisconnected` 回调交给播放页；只有显式断开会触发，`CastService.dispose`（离开页面）不触发。`PlaybackSession.resumeAfterCasting` 同集只 seek+play（保住借用的 Go 会话），跨集才走 `play(index,position:)`。
- **widget 测试写 LocalStore 的时序坑（Task 11 实证）**：`setUp`（真实 async zone）里 `openStore()` 建的 store，其 `_writes` 链是真实 zone 的已完成 future；在 `testWidgets` 的 fake-async zone 里直接 `await store.setX()` 会永久挂起（fake 时钟无人推进），直接触发面板回调后 `tester.pump()` 也观察不到写入。正确姿势：在 `tester.runAsync(() async { callback(value); await Future.delayed(Duration.zero); })` 的真实事件循环里完成写链，再 `tester.pump()` 重建 `ListenableBuilder`；连接态 CastService 有 1s 轮询 Timer，全程禁用 `pumpAndSettle`，只用显式 pump。
