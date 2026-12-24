# Progress — hongguo-cenc-ios-device-verify

## Round 1 (Spec Phase, 2026-11-06)

- Planning artifacts generated and ready for review (spec.md, tasks.md)
- 用户诉求：跑通 iOS 编译链并在已连接的真机上验证 CENC 代理解密；本轮为 Spec 阶段（只读），未执行任何构建/改动。
- 环境勘察结论：
  - 真机已连接：ChaoZhang的iPhone（iPhone14,7 / iOS 27.0.1 / UDID 00008110-001A40DA01D9401E，state=connected，flutter devices 可见）；另有一台 iPad Pro 离线不可用。
  - 工具链：Xcode 27.2、Go 1.27.0、CocoaPods（/opt/homebrew/bin/pod）、Flutter 3.47.9（~/flutter/bin，默认 PATH 需手动导出）；无 libimobiledevice / ios-deploy。
  - 签名：钥匙串 1 个有效身份 `Apple Development: Tengfei Zhao (NY3H32GXUU)`；Runner.xcodeproj 为 Automatic 签名但未写 DEVELOPMENT_TEAM。
  - `ios/DuanjuCore/DuanjuCore.xcframework` 当前不存在（未被 gitignore），构建必须先跑 build_ios.py --core-only，否则 pod install/编译必失败。
  - Info.plist 已含 NSAllowsArbitraryLoads + NSAllowsLocalNetworking，127.0.0.1 代理在 ATS 下合法。
  - 取证缺口：cenc_log_other.go（//go:build !android）中 cencPlatformLog 为空操作，iOS 上只有 JSONL 诊断事件（Application Support/logs/app.log，含 cenc_decrypt_ready/fallback/failed），缺每笔 decrypt 与 session_end，无法做 samples/bytes 平衡审计。方案：改为写 stderr（无 cgo），靠 flutter logs/Console.app 捕获；若 iOS 27 不可见则降级 JSONL 取证。
  - 截图工具：devicectl 帮助未发现 screenshot 子命令，实现阶段再探测；备选 brew install libimobiledevice 或手动截图。
- Key decisions:
  - 本轮唯一预期生产改动限定在 native/core/cenc_log_other.go 单函数（构建标签隔离，Android 零影响）；解密主链路（app_stream.go / mp4_cenc.go）冻结不改。
  - 安装方式优先 flutter run --profile（自动 provisioning + 保留 syslog），release IPA 构建证据仍由 build_ios.py 无签名流程产出。
  - 证据基线沿用 Android 轮次：ep100 ready tracks=2 samples=9440 header_out=142334 mdat_orig=218182 total=5988692；输出 totalOut=5912844；0 fallback / 0 cenc_decrypt_failed。
  - 真机分辨率不同于模拟器，不套用模拟器坐标与像素阈值，以人眼复核为主、pixel_metrics 可选。
- Critical files identified: native/core/cenc_log_other.go；scripts/build_ios.py；ios/Runner.xcodeproj/project.pbxproj（本地签名）；ios/Runner/Info.plist（复核不改）；native/core/app_stream.go（验证对象）；AGENTS.md。
- Open questions / risks:
  - 个人 Apple Development 证书能否自动为该设备注册 provisioning（阻塞时需用户在 Xcode 操作或提供 Team）。
  - iOS 27.0.1 上 fd2 是否仍进 syslog（stderr 可见性实测后定降级或升级 cgo NSLog）。
  - iOS 27 SDK 下 media_kit/libmpv pod 首次编译可能有废弃警告/耗时问题。
- Files created/changed: .trae/specs/hongguo-cenc-ios-device-verify/{spec.md,tasks.md,progress.md}（本轮唯一改动；无源代码修改）。
- Next steps: 用户审阅 spec/tasks；下一轮（Implementation）按 Task 1→7 执行：环境与 AGENTS.md → iOS 日志通道 → xcframework → release 构建 → 真机安装 → E2E 审计 → 截图收尾提交。

## Round 2 (Implementation, 2026-11-06)

- Task 完成：Task 1–7 全部完成并验证，AC-1…AC-8 全部达成。iOS 编译链打通，CENC 代理解密在连接的 iPhone 14 真机上端到端生效。
- 唯一生产改动：`native/core/cenc_log_other.go`（//go:build !android）的 `cencPlatformLog` 由空操作改为 `fmt.Fprintf(os.Stderr, "CENCDecrypt: %s\n", message)`，不引入 cgo；Android 分支 `cenc_log_android.go` 零改动。TDD：先写 `native/core/cenc_log_other_test.go`（管道捕获 os.Stderr，断言 CENCDecrypt 前缀），再转绿。
- 质量门禁（AC-3）：`gofmt -l .` 干净、`go vet ./...` 干净、`go test -race -count=1 ./...` 全过（core 40.3s）、`flutter analyze` No issues、`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 137/137。
- AC-1：`python3 scripts/build_ios.py --core-only` → `ios/DuanjuCore/DuanjuCore.xcframework`，`ios-arm64/libDuanjuCore.a`（18,784,912B），lipo 仅 arm64、SupportedPlatform=ios，Header 含 `_DuanjuRequest`/`_DuanjuFree` 导出。
- AC-2：`python3 scripts/build_ios.py` 退出码 0 → `dist/ios/hongguojian-1.0.2+102-ios-unsigned.ipa`（30,865,724B）与 `build/ios/iphoneos/Runner.app`；脚本 5 项校验（Runner arm64 15,518,320B、无 embedded.mobileprovision、not signed、FFI 符号、Mpv.framework、zip 完整）全过；构建日志 `build/verify/cenc-ios/r1/build_ios.log`。
- AC-4：签名 Team 关键纠正——证书 CN 为 `Apple Development: 滕fei Zhao (NY3H32GXUU)`，但真实 Team 是证书 subject 的 OU=**3MF33VYS33**（NY3H32GXUU 只是名字里的个人 id，用它报「No Account for Team」）；本机通配 profile `3MF33VYS33.*`（有效期至 2027-11-05，含目标 UDID）。本地给 Runner app target 三 config 加 Automatic+DEVELOPMENT_TEAM=3MF33VYS33 后，`flutter run --profile -d 00008110-001A40DA01D9401E --dart-define=ALL_SOURCES=false` 自动签名安装冷启动成功；日志 `[Diary] [App] 应用启动，版本: 1.0.2, 平台: ios`，Impeller/Metal，Bundle com.duanju.duanjuApp 1.0.2+102。
- AC-5/6/7（E2E，全程 WebDriverAgent 自动化，go-ios 转发 127.0.0.1:8100，零依赖客户端 `build/verify/cenc-ios/r1/wda.py`；点击端点是 `/session/<sid>/wda/tap`，旧 `/wda/tap/0` 返回 404）：搜索《持械入宋》→ 第一季 → 91-100 → ep100。
  - ep100 ready 基线精确一致：tracks=2 samples=9440 header_out=142334 mdat_orig=218182 total=5988692；decrypt range=0-5912844 samples=9440 cum_bytes=5770510（末偏移 == totalOut 5912844）。
  - 回拖(~30%)+恢复、前拖(~95%)：秒级清晰恢复，无新代理请求——整文件被单笔 req1 缓冲（FR-6 明确允许的「命中整文件缓冲」情形，平衡仍闭合）。
  - 自然播放到「第一季完」终幕卡（渲染清晰），退出后 session_end requests=1 samples=9440 bytes=5770510，晚于末笔 decrypt、无 inflight 快照。
  - 全量：3 ready / 3 decrypt / 3 session_end，0 fallback、0 failed、0 解码错误、0 EGL/FATAL。`audit.py syslog.log` → 末行 **RESULT: ALL OK**（输出 audit_out.txt）。
  - JSONL（devicectl appDataContainer 拷出 Library/Application Support/logs/app.log）：恰好 3 条 stream.cenc_decrypt_ready，无 fallback/failed 事件。
  - 截图 screen00–screen15.png：起播/双向 seek 后/终幕卡画面清晰无花屏，弹幕与进度正常（TR-7.1 达成）。
- Open question 收口：iOS 27.0.1 上 **stderr(fd2) 确实被 `flutter run` 完整捕获**，`CENCDecrypt:` 前缀行直接可见，无需升级 cgo NSLog/os_log；WDA 已可用，亦无需安装 libimobiledevice。
- Files changed（提交）：`native/core/cenc_log_other.go`、新增 `native/core/cenc_log_other_test.go`、`AGENTS.md`（新增「iOS 构建与真机验证」章节）、`.trae/specs/hongguo-cenc-ios-device-verify/{spec.md,tasks.md,progress.md}`。
- 不提交（机器相关/生成物）：`ios/Runner.xcodeproj/project.pbxproj`、`ios/Runner.xcworkspace/contents.xcworkspacedata` 已 `git restore`（含签名 6 行与 pod 集成行）；`ios/Podfile.lock` 保持 untracked；xcframework/IPA/证据目录均被 .gitignore 覆盖。注意 restore 后真机已装的 profile 包仍可用，但未来再 `flutter run` 需重新加 Team。
- Next：iOS 侧验证闭环，无遗留 Issue；后续如要消除切集 reconfig 音频噪声属播放器层优化（与 CENC 正交），另立 spec。

## Round 3 (Implementation Regression, 2026-11-06)

- 用户诉求：当场重跑 iOS 构建确认编译链可用，并在已连接真机复测。对 Round 2 已闭环能力做一次干净的端到端复验，**零生产代码改动**（工作树最终仅文档变更）。
- 环境/设备：ChaoZhang的iPhone（iPhone14,7 / iOS 27.0.1 / UDID 00008110-001A40DA01D9401E）connected、解锁；Xcode 27.2 / Go 1.27.0 / CocoaPods 1.17.0 / Flutter 3.47.9；Round 2 的 go-ios tunnel+forward(8100)+runwda 仍存活，/status=200，WDA size 390×844，UI 自动化零额外搭建。
- AC-1：`python3 scripts/build_ios.py --core-only` 退出 0 → `ios/DuanjuCore/DuanjuCore.xcframework`，ios-arm64 slice `libDuanjuCore.a` 18,784,912B，lipo 仅 arm64、SupportedPlatform=ios，Header 含 `_DuanjuRequest`/`_DuanjuFree`。
- AC-2：`python3 scripts/build_ios.py` 退出 0（pod install 12 pods、Xcode build 25.8s）→ `dist/ios/hongguojian-1.0.2+102-ios-unsigned.ipa` 30,865,715B、Runner.app 77.1MB；独立复核 Runner arm64、无 embedded.mobileprovision、not signed、`_DuanjuRequest`/`_DuanjuFree` 符号、Mpv.framework 齐全。日志 build/verify/cenc-ios/r3/build_{core,ios}.log。
- AC-3：gofmt 干净、go vet 干净、`go test -race -count=1 ./...` core ok 40.07s、`flutter analyze` No issues、`flutter test` 137/137。
- AC-4：pbxproj 三 Runner app config（Debug/Release/Profile）本地补 `CODE_SIGN_STYLE=Automatic` + `DEVELOPMENT_TEAM=3MF33VYS33`（真实 Team 取证书 OU，非名字里的 NY3H32GXUU）；`flutter run --profile --dart-define=ALL_SOURCES=false` 日志「Automatically signing ... 3MF33VYS33」，安装冷启动成功：Impeller/Metal，`[Diary] [App] 应用启动，版本: 1.0.2, 平台: ios`，VM Service 起来。
- AC-5/6/7（WDA 自动化，wda.py 复制到 r3）：发现页「继续第100集」胶囊→详情页→底部「继续播放·第100集」起播 ep100。
  - ready 基线两次都精确一致：tracks=2 samples=9440 header_out=142334 mdat_orig=218182 total=5988692。
  - 共 2 个会话：首个 b4f92b586b34（起播），进度条 seek 时播放器重建代理生成第二个 304d00c6c5c3。两者均单笔 req1 整文件 range=0-5912844 samples=9440 cum_bytes=5770510（末偏移==totalOut 5912844），`session_end requests=1 samples=9440 bytes=5770510` 均晚于本会话最后一笔 decrypt，严格平衡。
  - 整文件被单笔缓冲，后续 seek 不再产生新 Range（FR-6 明确允许，平衡仍闭合）。
  - `audit.py frun.log` → 两会话 order/balance 全 OK、baseline OK、range end==totalOut，末行 **RESULT: ALL OK**（audit_out.txt）。全量 capture：fallback=0、failed=0、Error decoding video/audio=0、EGL_BAD/FATAL=0。
  - JSONL（devicectl appDataContainer 拷出，与基线 diff）：ready 由 3→5（+2），两条新事件时间 11:02:15 / 11:08:47Z，session id 与 syslog 完全一致；fallback/failed=0。stderr(fd2) 在 iOS 27 仍被 `flutter run` 完整捕获。
  - 画面：自然播放推进（约 50%）、回拖到约 5%、前拖到后段/近尾、终幕卡「第一季完 · 第二季即将上线」均秒级清晰恢复，无花屏/绿屏，字幕、弹幕、进度条正常，音画同步。截图 r3/{play02,play03,seek02_back15,seek03_fwd80,seek04_tail95,overlay2,after_back01}.png。
- 操作经验（已并入 AGENTS.md）：iOS 播放器进度条在 y≈806 points，**横向 drag 会被底部手势识别为弹出「播放设置」面板而非拖动进度**；改用 `wda.py tap <x> 806` 点按进度线跳转（点按会同时暂停），再点画面中央播放钮恢复；tap-outside(195,300) 可关闭设置面板。tap 进度引发的播放器重建会生成新的代理会话，属正常（各自独立闭合）。
- Files changed（提交）：仅 `.trae/specs/.../progress.md` 与 `AGENTS.md`（补 seek 操作要点）。无生产代码改动。
- 不提交：`ios/Runner.xcodeproj/project.pbxproj`、`ios/Runner.xcworkspace/contents.xcworkspacedata` 已 `git restore`（含 6 行签名 + pod 集成）；`ios/Podfile.lock` 保持 untracked；xcframework/IPA/r3 证据均被 .gitignore。真机上已安装的 profile App 与本机 provision 仍可用，下次 `flutter run` 需重新给 Runner 三 config 加 Team。
- Next：iOS 编译链与真机 CENC 验证再次全绿，无新增 Issue；任务 1–7 维持完成。

## Round 4 (Implementation Regression, 2026-11-06)

- 用户诉求：再次当场重跑 iOS 构建确认编译链可用，并在已连接真机复测。对 Round 2/3 已闭环能力做第二次干净端到端复验，**零生产代码改动**（工作树最终仅文档变更）。
- 环境/设备：ChaoZhang的iPhone（iPhone14,7 / iOS 27.0.1 / UDID 00008110-001A40DA01D9401E）connected、解锁；Xcode 27.2 / Go 1.27.0 / CocoaPods 1.17.0 / Flutter 3.47.9；go-ios tunnel+forward(8100)+WDA 跨轮存活，/status=200，390×844 points。注意：`build_ios.py` 全量流程依赖 PATH 中有 flutter/pod，裸 shell 直接跑会报「请安装 Flutter 和 CocoaPods」（exit 1），须先 `export PATH="$HOME/flutter/bin:/opt/homebrew/bin:$PATH"`。
- AC-1：清理 native/build 与 xcframework 后 `python3 scripts/build_ios.py --core-only` 退出 0 → ios-arm64/libDuanjuCore.a 18,784,912B，lipo 仅 arm64、SupportedPlatform=ios，Header 声明且 nm 见导出 `_DuanjuRequest`/`_DuanjuFree`（T）。
- AC-2：`python3 scripts/build_ios.py` 退出 0（pub get --enforce-lockfile、pod install 12 pods、Xcode build 27.5s）→ dist/ios/hongguojian-1.0.2+102-ios-unsigned.ipa 30,865,714B、Runner.app 77.1MB；独立复核 Runner arm64 15,518,320B、无 embedded.mobileprovision、codesign「not signed at all」、`_DuanjuRequest`/`_DuanjuFree` 符号、Mpv.framework、unzip -t OK。日志 build/verify/cenc-ios/r4/build_{core,ios}.log。
- AC-3：gofmt 干净、go vet 干净、go test -race core ok 40.1s、flutter analyze No issues、flutter test 137/137。
- AC-4：pbxproj 三 Runner app config 本地补 Automatic + DEVELOPMENT_TEAM=3MF33VYS33（真实 Team 取证书 OU）；flutter run --profile --dart-define=ALL_SOURCES=false 日志「Automatically signing ... 3MF33VYS33」，安装冷启动 7.7s：Impeller/Metal、`[Diary] [App] 应用启动，版本: 1.0.2, 平台: ios`、VM Service 就绪。
- AC-5/6/7（WDA 自动化，wda.py/audit.py 复制到 r4）：发现页粉色「继续第100集」胶囊（PIL 实测中心 points 229,327）→ 详情页底部深色「继续播放·第100集」(227,768) 起播 ep100。
  - ready 基线精确一致：session=67ed8062ff7f tracks=2 samples=9440 header_out=142334 mdat_orig=218182 total=5988692。
  - 单会话 3 笔请求，覆盖比 Round 3 更充分：req1 range=0-5912844 samples=9440（整文件，末偏移==totalOut 5912844）；自然播到尾部时 req2 range=5843269-5912844 samples=229（tail Range）；回拖 ~10% 触发 req3 range=691819-5912844 samples=8494（mid-mdat Range，起点 691819/5912844≈11.7% 与 tap 位置吻合）；其后前拖 ~70%、近尾 ~95% 均命中 req1/req3 已缓冲区间，无新请求（FR-6 允许）。
  - 退出播放器后 `session_end requests=3 samples=18163 bytes=11061110`：9440+229+8494=18163、累计 bytes 严格相等，且晚于末笔 decrypt。audit.py frun.log → ready baseline OK、balance OK、order OK、range end==totalOut，末行 **RESULT: ALL OK**（audit_out.txt）。
  - 全量计数：ready=1 / decrypt=3 / session_end=1，fallback=0、failed=0、Error decoding video=0、**Error decoding audio=0**（本轮连 reconfig 噪声都没有）、EGL_BAD/FATAL=0。
  - JSONL（devicectl appDataContainer 拷出 r4/app.log）：cenc_decrypt_ready 总数 5→6，新事件 session=67ed8062ff7f（2026-11-06T11:25:48Z，host v26-reading-video）基线值与 syslog 一致；cenc_fallback=0、cenc_decrypt_failed=0。stderr(fd2) 仍被 flutter run 完整捕获。
  - 画面：起播（字幕/弹幕清晰）、自然播放至终幕卡「第一季完·第二季即将上线」、回拖到 ~12%（字幕「事情没成」）、前拖 ~71%（「这都是本公自己谋划的」）、近尾 ~95%（「你觉得宋帝」）均秒级清晰恢复，无花屏/绿屏，弹幕与进度正常，音画同步；退出后干净回发现页。截图 r4/{home,detail,play01,play02,seek01_back10,seek01b,seek02_fwd70,seek02b,seek03_tail95,seek03b,after_exit}.png。
- 操作经验（已并入 AGENTS.md）：进度条 y 不固定——本轮底部选集面板展开时实测 y≈734–739 points（Round 3 记录的 806 是另一面板状态），轨道约 x=18–375 points；每轮先截图用粉色像素实测再点。tap 进度不一定重建播放器：本轮三次 seek 全留在同一会话，tail+mid-mdat 请求以重叠 Range 形式落在同会话，audit 按逐笔累计口径仍判平衡。
- Files changed（提交）：仅 `.trae/specs/.../progress.md` 与 `AGENTS.md`（seek 坐标/同会话 range 要点）。无生产代码改动。
- 不提交：`ios/Runner.xcodeproj/project.pbxproj`、`ios/Runner.xcworkspace/contents.xcworkspacedata` 已 `git restore`（grep 确认 3MF33VYS33 零残留）；`ios/Podfile.lock` 保持 untracked；xcframework/IPA/r4 证据均被 .gitignore。真机已装 profile App 与本机 provision 仍可用，下次 flutter run 需重新给 Runner 三 config 加 Team。
- Next：iOS 编译链与真机 CENC 验证第三次全绿（本轮还额外实证了同会话 tail+mid-mdat Range 解密路径），无新增 Issue；任务 1–7 维持完成。

## Round 5 (Implementation Regression, 2026-11-06)

- 用户诉求：当场再跑 iOS 构建确认编译链可用，并在已连接真机复测。对 Round 2/3/4 已闭环能力做第三次干净端到端复验，**零生产代码改动**（工作树最终仅文档变更）。
- 环境/设备：ChaoZhang的iPhone（iPhone14,7 / iOS 27.0.1 / UDID 00008110-001A40DA01D9401E）connected、解锁；Xcode 27.2 / Go 1.27.0 / CocoaPods 1.17.0 / Flutter 3.47.9；go-ios tunnel+forward(8100)+WDA 跨轮存活，/status=200，390×844 points。PATH 须先 `export PATH="$HOME/flutter/bin:/opt/homebrew/bin:$PATH"`。
- AC-1：清 native/build 与 xcframework 后 `python3 scripts/build_ios.py --core-only` 退出 0 → ios-arm64/libDuanjuCore.a 18,784,912B，lipo 仅 arm64、SupportedPlatform=ios，Header 声明且 nm 见导出 `_DuanjuRequest`/`_DuanjuFree`（T）。日志 r5/build_core.log。
- AC-2：`python3 scripts/build_ios.py` 退出 0（pub get、pod install 12 pods、Xcode build 26.5s）→ dist/ios/hongguojian-1.0.2+102-ios-unsigned.ipa 30,865,714B、Runner.app 77.1MB；独立复核 Runner arm64 15,518,320B、无 embedded.mobileprovision、codesign「not signed at all」、`_DuanjuRequest`/`_DuanjuFree` 符号、Mpv.framework、unzip -t OK。日志 r5/build_ios.log。
- AC-3：gofmt 干净、go vet 干净、go test -race core ok 39.7s、flutter analyze No issues、flutter test 137/137。
- AC-4：pbxproj 三 Runner app config 本地补 Automatic + DEVELOPMENT_TEAM=3MF33VYS33（replace_all 锚定三 config 共有的 ASSETCATALOG/CLANG_ENABLE_MODULES/CURRENT_PROJECT_VERSION 块，RunnerTests 不受影响）；flutter run --profile --dart-define=ALL_SOURCES=false 日志「Automatically signing ... 3MF33VYS33」，安装冷启动 7.1s：Impeller/Metal、`[Diary] [App] 应用启动，版本: 1.0.2, 平台: ios`、VM Service 就绪。
- AC-5/6/7（WDA 自动化，wda.py/audit.py 复制到 r5）：粉色胶囊实测中心 points (228,326)→详情页；底部深色「继续播放·第100集」实测 (226,767) 起播 ep100。
  - ready 基线精确一致：session=194b19b0fe84 tracks=2 samples=9440 header_out=142334 mdat_orig=218182 total=5988692。
  - 单会话单笔请求：req1 range=0-5912844 samples=9440 cum_bytes=5770510（末偏移==totalOut 5912844）。自然播放 ~40s 由 ~10% 推进到 ~55%；前拖 ~70%（tap 266,734，本次自动恢复未暂停）、回拖 ~12%（tap 59,732，出现中央播放钮，点 (195,427) 恢复）、近尾 ~95%（tap 358,734）三次 seek 全部命中 req1 整文件缓冲，无新 Range 请求（FR-6 明确允许，平衡仍闭合）。
  - 退出播放器（终幕卡返回箭头实测点 (29,71)；首次按惯例点 (55,88) 未命中）后 `session_end requests=1 samples=9440 bytes=5770510`：samples/bytes 与 req1 累计严格相等，且晚于末笔 decrypt。audit.py frun.log → ready baseline OK、balance OK、order OK、range end==totalOut，末行 **RESULT: ALL OK**（audit_out.txt）。
  - 全量计数：ready=1 / decrypt=1 / session_end=1，fallback=0、failed=0、Error decoding video=0、Error decoding audio=0、EGL_BAD/FATAL=0。
  - JSONL（devicectl appDataContainer 拷出 r5/app.log）：cenc_decrypt_ready 总数 6→7，新事件 session=194b19b0fe84（2026-11-06T11:44:07Z）基线值与 syslog 一致；cenc_fallback=0、cenc_decrypt_failed=0。stderr(fd2) 仍被 flutter run 完整捕获。
  - 画面：起播（字幕「家主和少主一夜横亡」、弹幕清晰）、自然播放（「边境已经在调兵了」约 50%）、前拖 70%（「为何总说你这人不简单了」）、近尾夜景灯笼、回拖 12%（「你怎么收场」）、终幕卡「第一季完·第二季即将上线」均秒级清晰，无花屏/绿屏，弹幕与进度正常，音画同步；退出后干净回详情页。截图 r5/{home,detail,play01,play02,seek01_fwd70,seek01b,seek02_back12,seek03_tail95,after_exit,after_exit2}.png。
- 操作经验：终幕卡返回箭头热区实测在 points (29,71)（比播放器常规左上点更靠左上，截图白色像素实测后再点）；tap 进度恢复行为不固定——本轮前拖自动恢复、回拖暂停出现中央播放钮 (195,427)，既有「可能暂停、点画面中央恢复」口径已覆盖，AGENTS.md 无需改动。
- Files changed（提交）：仅 `.trae/specs/.../progress.md`。无生产代码改动、无 AGENTS.md 改动。
- 不提交：`ios/Runner.xcodeproj/project.pbxproj`、`ios/Runner.xcworkspace/contents.xcworkspacedata` 已 `git restore`（grep 确认 3MF33VYS33 零残留）；`ios/Podfile.lock` 保持 untracked；xcframework/IPA/r5 证据均被 .gitignore。真机已装 profile App 与本机 provision 仍可用，下次 flutter run 需重新给 Runner 三 config 加 Team。
- Next：iOS 编译链与真机 CENC 验证第四次全绿（本轮为单笔整文件缓冲会话，与 R4 的多笔 tail/mid-mdat Range 会话互补），无新增 Issue；任务 1–7 维持完成。

## Round 6 (Implementation Regression, 2026-11-06)

- 用户诉求：当场再跑 iOS 构建确认编译链可用，并在已连接真机复测。对 Round 2–5 已闭环能力做第四次干净端到端复验，**零生产代码改动**（工作树最终仅文档变更）。
- 环境/设备：ChaoZhang的iPhone（iPhone14,7 / iOS 27.0.1 / UDID 00008110-001A40DA01D9401E）connected、解锁；Xcode 27.2 / Go 1.27.0 / CocoaPods 1.17.0 / Flutter 3.47.9；go-ios tunnel+forward(8100)+WDA 跨轮存活，/status=200，390×844 points。PATH 须先 `export PATH="$HOME/flutter/bin:/opt/homebrew/bin:$PATH"`。
- AC-1：清 native/build 与 xcframework 后 `python3 scripts/build_ios.py --core-only` 退出 0 → ios-arm64/libDuanjuCore.a 18,784,912B，lipo 仅 arm64、SupportedPlatform=ios，Header 声明且 nm 见导出 `_DuanjuRequest`/`_DuanjuFree`（T）。日志 r6/build_core.log。
- AC-2：`python3 scripts/build_ios.py` 退出 0（pub get、pod install 12 pods、Xcode build 23.9s）→ dist/ios/hongguojian-1.0.2+102-ios-unsigned.ipa 30,865,722B、Runner.app 77.1MB；独立复核 Runner arm64 15,518,320B、无 embedded.mobileprovision、codesign「not signed at all」、`_DuanjuRequest`/`_DuanjuFree` 符号、Mpv.framework、unzip -t OK。日志 r6/build_ios.log。
- AC-3：gofmt 干净、go vet 干净、go test -race core ok 38.9s、flutter analyze No issues、flutter test 137/137。
- AC-4：pbxproj 三 Runner app config（锚定 AppIcon+CLANG_ENABLE_MODULES+FLUTTER_BUILD_NUMBER 共有块，RunnerTests 不受影响）本地补 CODE_SIGN_STYLE=Automatic + DEVELOPMENT_TEAM=3MF33VYS33；flutter run --profile --dart-define=ALL_SOURCES=false 日志「Automatically signing ... 3MF33VYS33」，安装冷启动 7.3s：Impeller/Metal、`[Diary] [App] 应用启动，版本: 1.0.2, 平台: ios`、VM Service 就绪（127.0.0.1:54709）。
- AC-5/6/7（WDA 自动化，wda.py/audit.py 复制到 r6）：粉色胶囊 PIL 实测中心 points (229,327)→详情页；底部深色「继续播放·第100集」实测 (222,769) 起播 ep100。
  - ready 基线精确一致：session=25f1bdb87f2e tracks=2 samples=9440 header_out=142334 mdat_orig=218182 total=5988692。
  - 单会话单笔请求：req1 range=0-5912844 samples=9440 cum_bytes=5770510（末偏移==totalOut 5912844）。起播约 25%→自然播放 ~78%（字幕「社头怎么样」）→终幕卡「第一季完·第二季即将上线」（约 90s 内全程，零新请求）。
  - 回拖 ~12%（tap 59,733，暂停出现中央播放钮，字幕「你怎么收场」与 R5 同位置；点 195,427 恢复）、前拖 ~70%（tap 266,733，自动恢复）、近尾 ~95%（tap 358,733，迅速回终幕卡）三次 seek 全部命中 req1 整文件缓冲，无新 Range（FR-6 明确允许，平衡仍闭合；进度线本轮实测 y=733 points）。
  - 终幕卡返回箭头 (29,71) 退出后干净回详情页，`session_end requests=1 samples=9440 bytes=5770510`：samples/bytes 与 req1 累计严格相等，且晚于末笔 decrypt。audit.py frun.log → ready baseline OK、balance OK、order OK、range end==totalOut，末行 **RESULT: ALL OK**（audit_out.txt）。
  - 全量计数：ready=1 / decrypt=1 / session_end=1，fallback=0、failed=0、Error decoding video=0、Error decoding audio=0、EGL_BAD/FATAL=0。
  - JSONL（devicectl appDataContainer 拷出 r6/app.log）：cenc_decrypt_ready 总数 7→8，新事件 session=25f1bdb87f2e（2026-11-06T12:00:56Z，host v5-se2-bjtc-reading-video）基线值与 syslog 一致；cenc_fallback=0、cenc_decrypt_failed=0。stderr(fd2) 仍被 flutter run 完整捕获。
  - 画面：起播（字幕「只要官府不往深处查」、弹幕密集清晰）、自然播放、终幕卡、回拖 12%、前拖 70%、近尾 95% 均秒级清晰，无花屏/绿屏，弹幕与进度正常，音画同步。截图 r6/{home,detail,play01,play02,play03,seek01_back12,seek02_fwd70,seek03_tail95,after_exit}.png。
- 操作经验：本轮所有坐标（胶囊 229,327 / 详情按钮 222,769 / 进度线 y=733 / 中央播放钮 195,427 / 终幕返回 29,71）均与 AGENTS.md 既记录口径吻合，无新增操作学习，AGENTS.md 不改。
- Files changed（提交）：仅 `.trae/specs/.../progress.md`。无生产代码改动、无 AGENTS.md 改动。
- 不提交：`ios/Runner.xcodeproj/project.pbxproj`、`ios/Runner.xcworkspace/contents.xcworkspacedata` 已 `git restore`（grep 确认 3MF33VYS33 零残留）；`ios/Podfile.lock` 保持 untracked；xcframework/IPA/r6 证据均被 .gitignore。真机已装 profile App 与本机 provision 仍可用，下次 flutter run 需重新给 Runner 三 config 加 Team。
- Next：iOS 编译链与真机 CENC 验证第五次全绿（本轮为单笔整文件缓冲会话 + 自然播放全程到终幕，零音频 reconfig 噪声），无新增 Issue；任务 1–7 维持完成。

## Round 7 (Implementation Regression, 2026-11-06)

- 用户诉求：当场再跑 iOS 构建确认编译链可用，并在已连接真机复测。对 Round 2–6 已闭环能力做第五次干净端到端复验，**零生产代码改动**（工作树最终仅文档变更）。
- 环境/设备：ChaoZhang的iPhone（iPhone14,7 / iOS 27.0.1 / UDID 00008110-001A40DA01D9401E）connected、解锁；Xcode 27.2 / Go 1.27.0 / CocoaPods 1.17.0 / Flutter 3.47.9；go-ios tunnel+forward(8100)+WDA 跨轮存活，/status=200，390×844 points。PATH 先 `export PATH="$HOME/flutter/bin:/opt/homebrew/bin:$PATH"`。
- AC-1：清 native/build 与 xcframework 后 `python3 scripts/build_ios.py --core-only` 退出 0 → ios-arm64/libDuanjuCore.a 18,784,912B，lipo 仅 arm64、SupportedPlatform=ios，Header 声明且 nm 见导出 `_DuanjuRequest`/`_DuanjuFree`（T）。日志 r7/build_core.log。
- AC-2：`python3 scripts/build_ios.py` 退出 0（pod install 12 pods、Xcode build 25.2s）→ dist/ios/hongguojian-1.0.2+102-ios-unsigned.ipa 30,865,723B、Runner.app 77.1MB；独立复核 Runner arm64 15,518,320B、无 embedded.mobileprovision、codesign「not signed at all」、`_DuanjuRequest`/`_DuanjuFree` 符号、Mpv.framework、unzip -t OK。日志 r7/build_ios.log。
- AC-3：gofmt 干净、go vet 干净、go test -race core ok 40.1s、flutter analyze No issues、flutter test 137/137。
- AC-4：pbxproj 三 Runner app config（锚定 ASSETCATALOG_COMPILER_APPICON_NAME+CLANG_ENABLE_MODULES+CURRENT_PROJECT_VERSION 共有块，RunnerTests 不受影响）本地补 CODE_SIGN_STYLE=Automatic + DEVELOPMENT_TEAM=3MF33VYS33（grep 确认恰好 3 处）；flutter run --profile --dart-define=ALL_SOURCES=false 安装冷启动 7.5s：Impeller/Metal、`[Diary] [App] 应用启动，版本: 1.0.2, 平台: ios`、VM Service 就绪（127.0.0.1:56532）。
- AC-5/6/7（WDA 自动化，wda.py/audit.py 复制到 r7）：粉色胶囊 PIL 实测中心 points (229,327)→详情页；底部深色「继续播放·第100集」实测 (225,768) 起播 ep100。
  - ready 基线精确一致：session=9eda0e696d3a tracks=2 samples=9440 header_out=142334 mdat_orig=218182 total=5988692。
  - 单会话单笔请求：req1 range=0-5912844 samples=9440 cum_bytes=5770510（末偏移==totalOut 5912844）。起播约 10%→自然播放 ~35s 推进至 ~65%（字幕「种兄放心」）；回拖 ~12%（tap 59,734）、前拖 ~70%（tap 266,734）、近尾 ~95%（tap 358,734）三次 seek 全部命中 req1 整文件缓冲，无新 Range（FR-6 明确允许，平衡仍闭合）；进度线本轮实测 y=734 points，三次 tap 均自动恢复播放（未出现暂停态）。
  - 近尾 seek 直达终幕卡「第一季完·第二季即将上线·敬请关注」（进度 100%）；终幕卡返回箭头 (29,71) 退出后干净回详情页，`session_end requests=1 samples=9440 bytes=5770510`：samples/bytes 与 req1 累计严格相等，且晚于末笔 decrypt。audit.py frun.log → ready baseline OK、balance OK、order OK、range end==totalOut，末行 **RESULT: ALL OK**（audit_out.txt）。
  - 全量计数：ready=1 / decrypt=1 / session_end=1，fallback=0、failed=0、Error decoding video=0、Error decoding audio=0、EGL_BAD/FATAL=0。
  - JSONL（devicectl appDataContainer 拷出 r7/app.log；注意本机 devicectl copy 的 --destination 必须给文件路径、给目录报 error 11001）：cenc_decrypt_ready 总数 8→9，新事件 session=9eda0e696d3a（2026-11-06T12:19:02Z，host v5-se2-jltc-reading-video）基线值与 syslog 一致；cenc_fallback=0、cenc_decrypt_failed=0。stderr(fd2) 仍被 flutter run 完整捕获。
  - 画面：起播（字幕「家主和少主一夜横亡」、弹幕密集清晰）、自然播放（「种兄放心」约 65%）、回拖 12%、前拖 70%（双人持矛场景）、近尾终幕卡均秒级清晰，无花屏/绿屏，弹幕与进度正常，音画同步；退出后干净回详情页。截图 r7/{home,detail,play01,play02,seek01_back12,seek02_fwd70,seek03_tail95,after_exit}.png。
- 操作经验：本轮所有坐标（胶囊 229,327 / 详情按钮 225,768 / 进度线 y=734 / 终幕返回 29,71）均与 AGENTS.md 既记录口径吻合；三次 tap 进度均自动恢复，未出现中央播放钮暂停态（既有口径已覆盖该不确定性）。仅新增一条 devicectl copy 目标必须是文件路径的操作细节（progress 记录，AGENTS.md 命令本身语义不变，不改）。
- Files changed（提交）：仅 `.trae/specs/.../progress.md`。无生产代码改动、无 AGENTS.md 改动。
- 不提交：`ios/Runner.xcodeproj/project.pbxproj`、`ios/Runner.xcworkspace/contents.xcworkspacedata` 已 `git restore`（grep 确认 3MF33VYS33 零残留）；`ios/Podfile.lock` 保持 untracked；xcframework/IPA/r7 证据均被 .gitignore。真机已装 profile App 与本机 provision 仍可用，下次 flutter run 需重新给 Runner 三 config 加 Team。
- Next：iOS 编译链与真机 CENC 验证第六次全绿（本轮为单笔整文件缓冲会话 + 自然播放到终幕，零音频 reconfig 噪声），无新增 Issue；任务 1–7 维持完成。

## Round 8 (Implementation Regression, 2026-11-06)

- 用户诉求：当场重跑 iOS 构建确认编译链可用，并在已连接真机复测。编译链/安装/起播全绿；但晚高峰网络窗口使真机 CENC 代理 prepare 持续 head 读超时回退，AC-5/6 本轮环境性受阻（详见 tasks.md Issue 1）。**零生产代码改动**。
- 环境/设备：ChaoZhang的iPhone（iPhone14,7 / iOS 27.0.1 / UDID 00008110-001A40DA01D9401E）connected、解锁；Xcode 27.2 / Go 1.27.0 / CocoaPods 1.17.0 / Flutter 3.47.9；go-ios tunnel+forward(8100)+WDA 跨轮存活，/status=200，390×844 points。PATH 先 `export PATH="$HOME/flutter/bin:/opt/homebrew/bin:$PATH"`。起播前设备弹「Apple账户验证」，点「以后」(约 113,478 points) 关闭。
- AC-1：清 native/build 与 xcframework 后 `python3 scripts/build_ios.py --core-only` 退出 0 → ios-arm64/libDuanjuCore.a 18,784,912B，lipo 仅 arm64、SupportedPlatform=ios，Header 声明且 nm 见导出 `_DuanjuRequest`/`_DuanjuFree`（T）。日志 r8/build_core.log。
- AC-2：`python3 scripts/build_ios.py` 退出 0（pod install 12 pods、Xcode build 25.1s）→ dist/ios/hongguojian-1.0.2+102-ios-unsigned.ipa 30,865,714B、Runner.app 77.1MB；独立复核 Runner arm64 15,518,320B、无 embedded.mobileprovision、codesign「not signed at all」、`_DuanjuRequest`/`_DuanjuFree` 符号、Mpv.framework、unzip -t OK。日志 r8/build_ios.log。
- AC-3：gofmt 干净、go vet 干净、go test -race core ok 40.0s、flutter analyze No issues、flutter test 137/137。
- AC-4：pbxproj 三 Runner app config（锚定 ASSETCATALOG_COMPILER_APPICON_NAME+CLANG_ENABLE_MODULES+CURRENT_PROJECT_VERSION 共有块，恰好 3 处，RunnerTests 不受影响）本地补 CODE_SIGN_STYLE=Automatic + DEVELOPMENT_TEAM=3MF33VYS33；flutter run --profile --dart-define=ALL_SOURCES=false 日志「Automatically signing ... 3MF33VYS33」，两次冷启动分别 7.2s/6.7s：Impeller/Metal、`[Diary] [App] 应用启动，版本: 1.0.2, 平台: ios`、VM Service 就绪（58089 / 58601）。
- AC-5/6（环境性受阻，非代码）：20:36–20:57 连续 6 个全新 ep100 会话（2 次冷启动 + 4 次退出重进，含 3.3 分钟等待）prepare 全部 `CENCDecrypt: fallback ... reason=head_read:deadline`，无一次 ready。会话/edge：d54c78e76e4c(v26,20:36)、36d56a88129f(v11,20:41)、ac092f67fb79(v95-aw,20:48)、4197dd898748(v95-aw,20:50)、2199e1fbce2c(v11,20:51, +27s)、25c8c0dba8f6(v9,20:56, +31s)，跨 4 个不同 edge。回退均耗尽约 27–31s（parent 30s + 3×10s attempt）。
  - 关键判据：`head_read`（非 `upstream_`）= TCP/TLS/响应头快速返回、仅响应体读超 10s；宿主 curl 两 edge TTFB≈54–61ms、403 快速返回；同一签名 URL 经 libmpv 回退路径（HTTP/1.1 渐进+预缓冲）在设备秒级起播、一路清晰播放至终幕卡「第一季完·第二季即将上线」（截图 r8/fallback_play01.png、fallback_play02.png），0 `Error decoding`、0 花屏。
  - JSONL（devicectl appDataContainer 拷出 r8/app.log；--destination 必须是文件路径）：cenc_decrypt_ready 保持 9（本轮 0 新增）、cenc_fallback 6、cenc_decrypt_failed 0。stderr(fd2) 仍被 flutter run 完整捕获（fallback 行直接可见）。
  - audit.py frun.log → 5 会话均无 ready/decrypt、OPEN、`RESULT: PROBLEM FOUND`（audit_out.txt）——如实记录受阻窗口，非平衡失败（根本未进入代理 serve）。
  - 分诊：与当日中午 6 次全绿（R2–R7，同机同 iOS 同代码）相比仅时间/网络不同；多 edge 同时段 body 投递降级 + ffmpeg 同 URL 正常，按 AGENTS.md「先网络后变体」定为晚高峰环境网络，疑似 Go 客户端 HTTP/2 + 32MB 整段头读受 10s 硬期限所限，而 ffmpeg 渐进可容忍。不是签名过期(403)、不是不支持变体、不是代码回归。
- AC-7：起播与自然播放到终幕卡画面清晰、字幕弹幕正常、进度推进正常（经 libmpv 回退路径）；本轮因代理未 ready，seek 的 CENC Range/平衡审计不适用。
- 操作经验（已并入 AGENTS.md）：`head_read:deadline` 在多 edge、跨多次冷启动持续出现且 ffmpeg 同 URL 播放正常时，判为环境网络窗口，不要改冻结的解密逻辑，改到非高峰窗口重跑 AC-5/6；如需干净取证日志，可 StopCommand 后重开 `flutter run`（新 frun.log），把受阻窗口另存 frun_initial_fallback.log。
- Files changed（提交）：`.trae/specs/.../{progress.md,tasks.md}`（新增 Issue 1）与 `AGENTS.md`（补晚高峰 head_read 环境窗口分诊）。无生产代码改动。
- 不提交：`ios/Runner.xcodeproj/project.pbxproj`、`ios/Runner.xcworkspace/contents.xcworkspacedata` 已 `git restore`（含 pod 集成与 6 行签名，grep 确认 3MF33VYS33 零残留）；`ios/Podfile.lock` 保持 untracked；xcframework/IPA/r8 证据均被 .gitignore。
- Next：编译链（AC-1/2）、质量门禁（AC-3）、真机签名安装冷启动（AC-4）本轮持续全绿，明确回答用户「编译链通」。AC-5/6 仅待网络窗口恢复后复演（无需代码变更）；任务 1–7 维持完成，Issue 1 跟踪环境项。

## Round 9 (Implementation Regression, 2026-11-06)

- 用户诉求：当场再跑 iOS 构建确认编译链可用，并在已连接真机复测；同时复演 Round 8 被晚高峰网络阻断的 AC-5/6（Issue 1）。结论：编译链/门禁/安装全绿；代理窗口先阻后通（约 25 分钟自愈），AC-5/6/7 复演通过，**Issue 1 关闭**。**零生产代码改动**。
- 环境/设备：ChaoZhang的iPhone（iPhone14,7 / iOS 27.0.1 / UDID 00008110-001A40DA01D9401E）connected、解锁；Xcode 27.2 / Go 1.27.0 / CocoaPods / Flutter 3.47.9；go-ios tunnel+forward(8100)+WDA 跨轮存活，/status=200，390×844 points。PATH 先 `export PATH="$HOME/flutter/bin:/opt/homebrew/bin:$PATH"`。
- AC-1：清 native/build 与 xcframework 后 `python3 scripts/build_ios.py --core-only` 退出 0 → ios-arm64/libDuanjuCore.a 18,784,912B，lipo 仅 arm64、SupportedPlatform=ios，Header 声明且 nm 见 `_DuanjuRequest`/`_DuanjuFree`（T）。日志 r9/build_core.log。
- AC-2：`python3 scripts/build_ios.py` 退出 0（pod install 12 pods、Xcode build 26.5s）→ dist/ios/hongguojian-1.0.2+102-ios-unsigned.ipa 30,865,723B、Runner.app 77.1MB；独立复核 Runner arm64、无 embedded.mobileprovision、codesign「not signed at all」、`_DuanjuRequest`/`_DuanjuFree` 符号、Mpv.framework、unzip -t OK。日志 r9/build_ios.log。
- AC-3：gofmt 干净、go vet 干净、go test -race core ok 40.4s、flutter analyze No issues、flutter test 137/137。
- AC-4：pbxproj 三 Runner app config（锚定 ASSETCATALOG+CLANG_ENABLE_MODULES+CURRENT_PROJECT_VERSION 共有块 replace_all，恰好 3 处；既有的 3 个 CODE_SIGN_STYLE 属于 RunnerTests 不动）本地补 Automatic + DEVELOPMENT_TEAM=3MF33VYS33；flutter run --profile --dart-define=ALL_SOURCES=false 日志「Automatically signing ... 3MF33VYS33」，安装冷启动 7.4s：Impeller/Metal、`[Diary] [App] 应用启动，版本: 1.0.2, 平台: ios`、VM Service 就绪（127.0.0.1:61338）。
- 网络窗口时间线（Issue 1 关键证据，均零代码差异）：
  - 21:13–21:21 窗口仍抖动：4 笔全新会话 prepare 全部 `head_read:deadline`（3e0c9d8d60f9@v9 21:13、86a9e11c6c37@v11 21:15、a7e1a4e0a762@v26 21:18 ep99、3c83e5b621e4@v26 21:21 ep99 连播后新建），libmpv 回退路径全部秒级清晰播放（ep100、ep99、ep99→ep100 自动连播到终幕卡均有截图）；宿主 curl edge TTFB 82ms/403 快返。
  - 21:18:26 ep100 **后台预取**会话 0cf173d26074 在 v95-zjjx2tc edge ready（基线精确一致），连播接管时未被取用，`session_end requests=0 samples=0 bytes=0` 干净关闭。
  - 21:22:50 正式播放会话 bae79c1cff1b 在 **v95-aw** edge ready——该集群正是 Round 8 20:48 连续失败的同一集群——证明降级是**时间性、非 edge 绑定**；距 R8 末笔回退约 25 分钟自愈。
- AC-5：ready session=bae79c1cff1b tracks=2 samples=9440 header_out=142334 mdat_orig=218182 total=5988692，与基线逐字段一致。
- AC-6：单笔 req1 range=0-5912844 samples=9440 cum_bytes=5770510（末偏移==totalOut 5912844）；回拖 ~12%（tap 59,734，字幕「事情没成」）、前拖 ~71%（tap 266,734，字幕「今日之事已劳烦种兄」）、近尾 ~95%（tap 358,734，直达终幕卡）三次 seek 全部命中整文件缓冲，无新 Range（FR-6 允许，平衡仍闭合；进度线本轮 y=734 points，三次 tap 均自动恢复）。终幕卡返回箭头 (29,71) 退出后 `session_end requests=1 samples=9440 bytes=5770510`，samples/bytes 与 req1 累计严格相等且晚于末笔 decrypt。干净窗口 `tail -n +107 frun.log > frun_proxied.log` → audit.py 末行 **RESULT: ALL OK**（audit_out.txt）；全日志 audit_full_out.txt 记录 6 会话（4 笔环境回退 OPEN + 预取会话 OK + 干净会话 OK），baseline OK、range end==totalOut。
  - 全量计数（干净播放窗口）：fallback=0、failed=0、Error decoding video/audio=0、EGL_BAD/FATAL=0。
  - JSONL（devicectl appDataContainer 拷出 r9/app.log；--destination 必须文件路径）：cenc_decrypt_ready 9→11（0cf173@21:18:26 v95-zjjx2tc、bae79c@21:22:50 v95-aw），stream.cenc_fallback 6→10（本轮 +4 环境回退），cenc_decrypt_failed=0。stderr(fd2) 在 iOS 27 仍被 flutter run 完整捕获。
- AC-7：代理路径起播（字幕「可家叔昨日去了西北」，约 45% 续播位）、自然播放、回拖/前拖/近尾、终幕卡「第一季完·第二季即将上线·敬请关注」均秒级清晰，无花屏/绿屏，弹幕/进度正常，音画同步；退出后干净回详情页。截图 r9/{home,detail,play_fallback1,play_fallback2,ep99_tap,play_ep99,autoadvance1,ep100_black_check,play01,play02,seek01_back12,seek02_fwd70,seek03_tail95,after_exit}.png。
- 操作经验（已并入 AGENTS.md）：①head_read 环境窗口约 25 分钟可自愈且非 edge 绑定，原地隔几分钟退出重进（新签名 URL/可能换 edge）即可，不要改冻结逻辑；审计混入 fallback-only 会话时用 tail 切干净窗口。②PlaybackPreloader 会后台 prepare 下一集，「ready + 0 请求 + requests=0 的 session_end」是预取未取用的正常形态，不是泄漏。③选集网格 99 按钮实测点 (282,678)（第二行第四列）。
- Files changed（提交）：`.trae/specs/.../{progress.md,tasks.md}`（Issue 1 标 [x] + Resolution）与 `AGENTS.md`（窗口自愈/非 edge 绑定、干净窗口审计、预取会话形态）。无生产代码改动。
- 不提交：`ios/Runner.xcodeproj/project.pbxproj`、`ios/Runner.xcworkspace/contents.xcworkspacedata` 已 `git restore`（grep 确认 3MF33VYS33 零残留）；`ios/Podfile.lock` 保持 untracked；xcframework/IPA/r9 证据均被 .gitignore。真机已装 profile App 与本机 provision 仍可用，下次 flutter run 需重新给 Runner 三 config 加 Team。
- Next：iOS 编译链与真机 CENC 验证第七次全绿，Round 8 环境性受阻在同一晚自愈复演通过，Issue 1 关闭；任务 1–7 维持完成，无遗留项。

## Round 10 (Implementation Regression, 2026-11-06)

- 用户诉求：当场跑 iOS 构建确认编译链可用，并在已连接真机验证。编译链/门禁/安装全绿；真机播放再次遭遇晚高峰 body 投递降级窗口（比 R8/R9 更长，约 40+ 分钟间歇抖动），libmpv 回退路径全程清晰；22:31 经 ep99→ep100 自动连播拿到干净代理会话，AC-5/6/7 复演通过。**零生产代码改动**；新登记 Issue 2（客户端取消的 mdat Range 被误记 cenc_decrypt_failed）。
- 环境/设备：ChaoZhang的iPhone（iPhone14,7 / iOS 27.0.1 / UDID 00008110-001A40DA01D9401E）connected、解锁；Xcode 27.2 / Go 1.27.0 / CocoaPods / Flutter 3.47.9；go-ios tunnel+forward(8100)+WDA 跨轮存活，/status=200，390×844 points。PATH 先 `export PATH="$HOME/flutter/bin:/opt/homebrew/bin:$PATH"`。
- AC-1：清 native/build 与 xcframework 后 `python3 scripts/build_ios.py --core-only` 退出 0 → ios-arm64/libDuanjuCore.a 18,784,912B，lipo 仅 arm64、SupportedPlatform=ios，Header 声明且 nm 见 `_DuanjuRequest`/`_DuanjuFree`（T）。日志 r10/build_core.log。
- AC-2：`python3 scripts/build_ios.py` 退出 0（pub get、pod install 12 pods、Xcode build 25.1s）→ dist/ios/hongguojian-1.0.2+102-ios-unsigned.ipa 30,865,721B、Runner.app 77.1MB；独立复核 Runner arm64 15,518,320B、无 embedded.mobileprovision、`_DuanjuRequest`/`_DuanjuFree` 符号、Mpv.framework、unzip -t OK。日志 r10/build_ios.log。
- AC-3：gofmt 干净、go vet 干净、go test -race core ok 40.48s、flutter analyze No issues、flutter test 137/137。
- AC-4：pbxproj 三 Runner app config（ASSETCATALOG+CLANG_ENABLE_MODULES+CURRENT_PROJECT_VERSION 共有块 replace_all，恰好 3 处；RunnerTests 既有 3 个 CODE_SIGN_STYLE 不动）本地补 Automatic + DEVELOPMENT_TEAM=3MF33VYS33（grep TEAM=3 STYLE=6）；flutter run --profile --dart-define=ALL_SOURCES=false 日志「Automatically signing ... 3MF33VYS33」，安装冷启动 7.4s：Impeller/Metal、`[Diary] [App] 应用启动，版本: 1.0.2, 平台: ios`、VM Service 127.0.0.1:63551。
- 网络窗口时间线（零代码差异，对照 Issue 1 分诊）：
  - 21:38/21:42 重进 ep100 两笔 prepare `head_read:deadline`（8b96c60a154f、acd66e1ea951），libmpv 回退秒级起播、清晰播放（play_fallback1.png 33%）。
  - 21:43:16 ep100 后台预取会话 f4db7f924c8c 在 v5-se2-bjtc-reading-video edge ready（基线精确一致），21:48 正式播放接管：req1 range=0-5912844 samples=9440/5770510、req2 range=5277481-5912844 samples=796（近尾续播的 tail 重叠 Range），画面到终幕卡（play01.png）。
  - 21:49 回拖 12%（tap 59,734）恰逢窗口再度抖动，mid-mdat Range body 读停滞；21:50 App 打印 `[Play] 自动恢复 原因=position_stalled_20s 处理=alternative 线路=1/10` 销毁播放器，在途 3 笔 mdat GET ctx 取消 → 21:50:00/20/36 三行 `failed ... mdat_read:canceled`（**新 Issue 2**，客户端取消被误记解密失败；f4db 自身 session_end requests=2 samples=10236 bytes=6405873 与 req1+req2 累计严格相等、order OK，被取消的 3 笔未产出 decrypt 不计账）。
  - 21:50–22:27 连续重进/看门狗换路共 9 笔全新 prepare `head_read:deadline`（cd04/191e/7c84/816d/390f/15b9/2a03/11f9/9502ab/a168，跨多 edge），回退路径全部秒级清晰（12%/57%/80%/终幕卡，play_fallback2-5.png、after_resume1.png、22:18 完整播到「第一季完」）。
  - 22:28 切 ep99（选集网格点 282,678）：会话 be1d66f595be ready+req1(9440/5770510)+session_end 单笔平衡（被换路关闭），ep99 正片清晰（ep99_state/autoadvance.png）；ep99 自然播完自动连播 ep100。
  - 22:30:53 连播会话 26ca4a200233 ready（基线逐字段一致），req1 range=0-5912844 samples=9440 cum_bytes=5770510；自然播放（ep100_auto 33% 字幕「正好借刀除了这个祸害」、play02）→ 前拖 70%（tap 266,734 自动恢复，seek_fwd70_state）→ 回拖 12%（tap 59,734，seek_back12_state 字幕「剩下的人恼羞成怒」）→ 近尾 95%（tap 358,734 直达终幕卡 seek_tail95）三次 seek 全部命中 req1 整文件缓冲，**0 新请求、0 canceled**；22:34 返回箭头 (29,71) 退出，`session_end requests=1 samples=9440 bytes=5770510` 严格平衡且晚于末笔 decrypt。
- AC-5/6 审计：`tail -n +163 frun.log > frun_proxied.log`（26ca ready 行起干净窗口）→ audit.py baseline OK、balance OK、order OK、range end=5912844==totalOut，末行 **RESULT: ALL OK**（audit_out.txt，sessions=1 fallback=0 failed=0）。全日志 audit_full_out.txt：15 会话 = 12 个 fallback-only OPEN（环境窗口）+ 3 个 ready 全部平衡 OK（f4db 双笔 / be1d 单笔 / 26ca 单笔），failed=3（即 Issue 2 的 canceled），RESULT: PROBLEM FOUND 作为窗口+Issue 2 证据保留。
- 全量计数（今晚窗口）：Error decoding video/audio=0、EGL_BAD/FATAL=0；position_stalled/自动恢复 各 1。
- JSONL（devicectl appDataContainer 拷出 r10/app.log 与 app_final.log；--destination 必须文件路径）：cenc_decrypt_ready 11→14（21:43 f4db、22:28 be1d、22:30:53 26ca，基线均一致）、stream.cenc_fallback 10→22（今晚 +12，与 syslog 一致）、stream.cenc_decrypt_failed 0→3（21:50 三笔 mdat_read:canceled，host v5-se2-bjtc-reading-video）。stderr(fd2) 在 iOS 27 仍被 flutter run 完整捕获。
- AC-7：代理路径起播/自然播放/前拖 70%/回拖 12%/近尾终幕卡均秒级清晰，无花屏/绿屏，弹幕与进度正常，音画同步；回退路径在整个降级窗口同样清晰（含 ep99→ep100 连播、ep100 完整播至终幕卡）。截图 r10/{home,detail,play_fallback1..5,play01,seek01_back12,seek01b,after_resume1,back_detail1,state_2207,state_after_back,detail_2227,ep99_state,autoadvance,ep100_auto,play02,seek_fwd70_state,seek_back12_state,seek_tail95,after_exit}.png。
- 新缺陷（不改冻结逻辑，已登记 tasks.md **Issue 2**）：CENC serve 的 failCENC（native/core/app_stream.go:598-602，mdat fetch/read 642-651）不判别 context.Canceled，客户端/看门狗销毁在途 Range 时误落 `stream.cenc_decrypt_failed`+502；同文件通用 nativeLogError（app_stream_diagnostics.go:85-87）本就吞 Canceled，口径不一致。用户侧零影响，修复建议（静默 return + 补 Go 单测）见 tasks.md。
- 操作经验（已并入 AGENTS.md）：①`position_stalled_20s` 看门狗换路期间的 `mdat_read:canceled` 是客户端取消，审计以干净窗口切片为准。②降级窗口可超 40 分钟且间歇恢复；切 ep99 等其自动连播 ep100 比原地重进更易命中 ready。③本轮进度线实测 y=734 points；前拖自动恢复、回拖也自动恢复（seek01 序列早期在终幕卡暂停态出现过中央播放钮 195,427，既有口径已覆盖）。
- Files changed（提交）：`.trae/specs/.../{progress.md,tasks.md}`（新增 Issue 2）与 `AGENTS.md`（看门狗 canceled 判读、切集等连播技巧）。无生产代码改动。
- 不提交：`ios/Runner.xcodeproj/project.pbxproj`、`ios/Runner.xcworkspace/contents.xcworkspacedata` 已 `git restore`（grep 确认 3MF33VYS33 零残留）；`ios/Podfile.lock` 保持 untracked；xcframework/IPA/r10 证据均被 .gitignore。真机已装 profile App 与本机 provision 仍可用，下次 flutter run 需重新给 Runner 三 config 加 Team。
- Next：iOS 编译链与真机 CENC 验证第八次全绿（干净会话 26ca ALL OK）；降级窗口再次按环境因素收口（无需代码变更）；后续会话处理 Issue 2（Canceled 静默 + Go 单测 + audit 口径同步）。任务 1–7 维持完成。

## Round 11 (Implementation Regression, 2026-11-06)

- 用户诉求：当场跑 iOS 构建确认编译链可用，并在已连接真机验证。编译链/门禁/安装/播放全绿，且为迄今最干净的一轮——首个播放会话一次 ready、零回退零失败零看门狗，AC-1–AC-8 全部复演通过。**零生产代码改动**。
- 环境/设备：ChaoZhang的iPhone（iPhone14,7 / iOS 27.0.1 / UDID 00008110-001A40DA01D9401E）connected、解锁；Xcode 27.2 / Go 1.27.0 / CocoaPods 1.17.0 / Flutter 3.47.9；go-ios tunnel+forward(8100)+WDA 跨轮存活，/status=200（WDA 13.1.3），390×844 points。PATH 先 `export PATH="$HOME/flutter/bin:/opt/homebrew/bin:$PATH"`。
- AC-1：清 native/build 与 xcframework 后 `python3 scripts/build_ios.py --core-only` 退出 0 → ios-arm64/libDuanjuCore.a 18,784,912B，lipo 仅 arm64、SupportedPlatform=ios，Header 声明且 nm 见 `_DuanjuRequest`/`_DuanjuFree`（T）。日志 r11/build_core.log。
- AC-2：`python3 scripts/build_ios.py` 退出 0（pub get、pod install 12 pods、Xcode build 25.7s）→ dist/ios/hongguojian-1.0.2+102-ios-unsigned.ipa 30,865,720B、Runner.app 77.1MB；独立复核 Runner arm64 15,518,320B、无 embedded.mobileprovision、codesign「not signed at all」、`_DuanjuRequest`/`_DuanjuFree` 符号、Mpv.framework、unzip -t OK。日志 r11/build_ios.log。
- AC-3：gofmt 干净、go vet 干净、go test -race core ok 40.4s、flutter analyze No issues、flutter test 137/137。
- AC-4：pbxproj 三 Runner app config（ASSETCATALOG+CLANG_ENABLE_MODULES+CURRENT_PROJECT_VERSION 共有块 replace_all，恰好 3 处；RunnerTests 既有 3 个 CODE_SIGN_STYLE 不动）本地补 Automatic + DEVELOPMENT_TEAM=3MF33VYS33（grep TEAM=3 STYLE=6）；flutter run --profile --dart-define=ALL_SOURCES=false 日志「Automatically signing ... 3MF33VYS33」，安装冷启动 7.4s：Impeller/Metal、`[Diary] [App] 应用启动，版本: 1.0.2, 平台: ios`、VM Service 127.0.0.1:52755。
- AC-5：发现页粉色胶囊 (228,326)→详情页→底部「继续播放·第100集」(226,767) 起播，**首个会话一次 ready**（22:47:22，本地时间），session=129632ba0130 host=v5-se2-alismart-reading-video.qznovelvod.com，tracks=2 samples=9440 header_out=142334 mdat_orig=218182 total=5988692，基线逐字段一致。
- AC-6：单笔 req1 range=0-5912844 samples=9440 cum_bytes=5770510（末偏移==totalOut 5912844）。自然播放 ~40s（play01 约 40%）后前拖 ~70%（tap 266,734，三人室内场景 seek_fwd70）、回拖 ~12%（tap 59,734，字幕「夜里上门索债」seek_back12）、近尾 ~95%（tap 358,734，直达终幕卡 seek_tail95）三次 seek 全部命中 req1 整文件缓冲，0 新请求（FR-6 允许，平衡仍闭合）。返回箭头 (29,71) 退出后 `session_end requests=1 samples=9440 bytes=5770510`，与 req1 累计严格相等且晚于末笔 decrypt。audit.py frun.log → baseline OK、balance OK、order OK、range end==totalOut，sessions=1 fallback=0 failed=0，末行 **RESULT: ALL OK**（audit_out.txt）。
  - 全量计数：fallback=0、failed=0、Error decoding video=0、Error decoding audio=0（连 reconfig 噪声都未出现）、EGL_BAD/FATAL=0、position_stalled=0。
  - JSONL（devicectl appDataContainer 拷出 r11/app.log；--destination 必须文件路径）：cenc_decrypt_ready 14→15（新事件即 129632ba0130@14:47:22Z v5-se2-alismart），stream.cenc_fallback 保持 22、stream.cenc_decrypt_failed 保持 3（均为 R10 Issue 2 历史 canceled，本轮 0 新增）。stderr(fd2) 在 iOS 27 仍被 flutter run 完整捕获。Stop flutter run 后日志以 `Application finished.` 收尾，无取消噪声（会话已先闭合）。
- AC-7：代理路径起播/自然播放/前拖 70%/回拖 12%/近尾终幕卡「第一季完·第二季即将上线·敬请关注」均秒级清晰，无花屏/绿屏，弹幕与进度条正常，音画同步；退出后干净回详情页。截图 r11/{home,detail,play01,seek_fwd70,seek_back12,seek_tail95,after_exit}.png。
- 与 R8–R10 对比：22:47–22:50 窗口完全干净，无 head_read 环境降级（Issue 1 形态）、无看门狗换路、无 Issue 2 canceled——同一台机同一构建零代码差异，再次佐证晚高峰 body 投递降级是时间性环境因素。Issue 2 本轮未复现，维持 [ ] 待独立会话修复（Canceled 静默 + Go 单测 + audit 口径同步）。
- Files changed（提交）：仅 `.trae/specs/.../progress.md`。AGENTS.md 无新增操作经验（坐标/流程/分诊口径本轮全部沿用既有条目）；tasks.md 无状态变更。
- 不提交：`ios/Runner.xcodeproj/project.pbxproj`、`ios/Runner.xcworkspace/contents.xcworkspacedata` 已 `git restore`（grep 确认 3MF33VYS33 零残留）；`ios/Podfile.lock` 保持 untracked；xcframework/IPA/r11 证据均被 .gitignore。真机已装 profile App 与本机 provision 仍可用，下次 flutter run 需重新给 Runner 三 config 加 Team。
- Next：iOS 编译链与真机 CENC 验证第九次全绿（单会话 ALL OK，全程零异常）；任务 1–7 维持完成；唯一遗留 Issue 2 留待专门会话按 TDD 修复，不在验证轮夹带生产改动（NFR-4）。

## Round 12 (Implementation Regression, 2026-11-06)

- 用户诉求：当场重跑 iOS 构建确认编译链可用，并在已连接真机验证。编译链/门禁/安装/播放再次全绿，连续第二个「单会话一次 ready、零回退零失败零看门狗」的干净轮次，AC-1–AC-8 全部复演通过。**零生产代码改动**。
- 环境/设备：ChaoZhang的iPhone（iPhone14,7 / iOS 27.0.1 / UDID 00008110-001A40DA01D9401E）connected、解锁；Xcode 27.2 / Go 1.27.0 / CocoaPods 1.17.0 / Flutter 3.47.9；go-ios tunnel+forward(8100)+WDA 跨轮存活，/status=200（WDA 13.1.3），390×844 points。PATH 先 `export PATH="$HOME/flutter/bin:/opt/homebrew/bin:$PATH"`。
- AC-1：清 native/build 与 xcframework 后 `python3 scripts/build_ios.py --core-only` 退出 0 → ios-arm64/libDuanjuCore.a 18,784,912B，lipo 仅 arm64、SupportedPlatform=ios，Header 声明且 nm 见 `_DuanjuRequest`/`_DuanjuFree`（T）。日志 r12/build_core.log。
- AC-2：`python3 scripts/build_ios.py` 退出 0（pub get、pod install 12 pods、Xcode build 24.6s）→ dist/ios/hongguojian-1.0.2+102-ios-unsigned.ipa 30,865,714B、Runner.app 77.1MB；独立复核 Runner arm64 15.5MB、无 embedded.mobileprovision、codesign「not signed at all」、`_DuanjuRequest`/`_DuanjuFree` 符号、Mpv.framework、unzip -t OK。日志 r12/build_ios.log。
- AC-3：gofmt 干净、go vet 干净、go test -race core ok 40.5s、flutter analyze No issues、flutter test 137/137。
- AC-4：pbxproj 三 Runner app config（ASSETCATALOG+CLANG_ENABLE_MODULES 共有块 replace_all，恰好 3 处；RunnerTests 既有 3 个 CODE_SIGN_STYLE 不动）本地补 Automatic + DEVELOPMENT_TEAM=3MF33VYS33（grep TEAM=3 STYLE=6）；flutter run --profile --dart-define=ALL_SOURCES=false 日志「Automatically signing ... 3MF33VYS33」，安装冷启动 7.6s：Impeller/Metal、`[Diary] [App] 应用启动，版本: 1.0.2, 平台: ios`、VM Service 127.0.0.1:53797。
- AC-5：发现页粉色胶囊 (228,326)→详情页→底部「继续播放·第100集」(226,767) 起播，**首个会话一次 ready**（22:59:49 本地，JSONL 14:59:49Z），session=e1fc46ea3141 host=v5-reading-video.qznovelvod.com，tracks=2 samples=9440 header_out=142334 mdat_orig=218182 total=5988692，基线逐字段一致。
- AC-6：单笔 req1 range=0-5912844 samples=9440 cum_bytes=5770510（末偏移==totalOut 5912844）。自然播放 ~30s（play01 约 33% 字幕「你今日来」）后前拖 ~70%（tap 266,734，束甲壮汉+红缨枪女子场景 seek_fwd70）、回拖 ~12%（tap 59,734，开场茶桌场景 seek_back12）、近尾 ~95%（tap 358,734，直达终幕卡「第一季完·第二季即将上线·敬请关注」seek_tail95）三次 seek 全部命中 req1 整文件缓冲，0 新请求（FR-6 允许，平衡仍闭合）。返回箭头 (29,71) 退出后 `session_end requests=1 samples=9440 bytes=5770510`，与 req1 累计严格相等且晚于末笔 decrypt。audit.py frun.log → baseline OK、balance OK、order OK、range end==totalOut，sessions=1 fallback=0 failed=0，末行 **RESULT: ALL OK**（audit_out.txt）。
  - 全量计数：fallback=0、failed=0、Error decoding video/audio=0（连 reconfig 噪声都未出现）、EGL_BAD/FATAL=0、position_stalled=0、canceled=0。
  - JSONL（devicectl appDataContainer 拷出 r12/app.log；--destination 必须文件路径）：cenc_decrypt_ready 15→16（新事件即 e1fc46ea3141@14:59:49Z v5-reading-video，基线一致），stream.cenc_fallback 保持 22、stream.cenc_decrypt_failed 保持 3（均为 R10 Issue 2 历史 canceled，本轮 0 新增）。stderr(fd2) 在 iOS 27 仍被 flutter run 完整捕获。Stop flutter run 后日志以 `Application finished.` 收尾，无取消噪声（会话已先闭合）。
- AC-7：代理路径起播/自然播放/前拖 70%/回拖 12%/近尾终幕卡均秒级清晰，无花屏/绿屏，弹幕与进度条正常，音画同步；退出后干净回详情页。截图 r12/{home,detail,play01,seek_fwd70,seek_back12,seek_tail95,after_exit}.png。
- 与 R11 对比：22:59–23:02 窗口完全干净，无 head_read 环境降级（Issue 1 形态）、无看门狗换路、无 Issue 2 canceled——连续两轮、跨两小时窗口（R11 22:47 / R12 22:59）同一台机同一构建零代码差异，进一步佐证晚高峰 body 投递降级是时间性环境因素。Issue 2 本轮未复现，维持 [ ] 待独立会话修复（Canceled 静默 + Go 单测 + audit 口径同步）。
- Files changed（提交）：仅 `.trae/specs/.../progress.md`。AGENTS.md 无新增操作经验（坐标/流程/分诊口径本轮全部沿用既有条目）；tasks.md 无状态变更。
- 不提交：`ios/Runner.xcodeproj/project.pbxproj`、`ios/Runner.xcworkspace/contents.xcworkspacedata` 已 `git restore`（grep 确认 3MF33VYS33 零残留）；`ios/Podfile.lock` 保持 untracked；xcframework/IPA/r12 证据均被 .gitignore。真机已装 profile App 与本机 provision 仍可用，下次 flutter run 需重新给 Runner 三 config 加 Team。
- Next：iOS 编译链与真机 CENC 验证第十次全绿（单会话 ALL OK，全程零异常，连续第二个最干净轮次）；任务 1–7 维持完成；唯一遗留 Issue 2 留待专门会话按 TDD 修复，不在验证轮夹带生产改动（NFR-4）。

## Round 13 (Implementation Regression, 2026-11-06)

- 用户诉求：当场跑 iOS 构建确认编译链可用，并在已连接真机验证。编译链/门禁/安装/播放第三次连续全绿（R11/R12/R13），首个播放会话一次 ready、零回退零失败零看门狗零 reconfig 噪声，AC-1–AC-8 全部复演通过。**零生产代码改动**。
- 环境/设备：ChaoZhang的iPhone（iPhone14,7 / iOS 27.0.1 / UDID 00008110-001A40DA01D9401E）connected、解锁；Xcode 27.2 / Go 1.27.0 / CocoaPods 1.17.0 / Flutter 3.47.9；go-ios tunnel+forward(8100)+WDA 跨轮存活，/status=200（WDA 13.1.3），390×844 points。PATH 先 `export PATH="$HOME/flutter/bin:/opt/homebrew/bin:$PATH"`。
- AC-1：清 native/build 与 xcframework 后 `python3 scripts/build_ios.py --core-only` 退出 0 → ios-arm64/libDuanjuCore.a 18,784,912B，lipo 仅 arm64、SupportedPlatform=ios，Header 声明且 nm 见导出 `_DuanjuRequest`/`_DuanjuFree`（T）。日志 r13/build_core.log。
- AC-2：`python3 scripts/build_ios.py` 退出 0（pub get、pod install 12 pods、Xcode build 23.5s）→ dist/ios/hongguojian-1.0.2+102-ios-unsigned.ipa 30,865,694B、Runner.app 77.1MB；独立复核 Runner arm64（Mach-O 64-bit）、无 embedded.mobileprovision、codesign「not signed at all」、`_DuanjuRequest`/`_DuanjuFree` T 符号、Mpv.framework、unzip -t OK。日志 r13/build_ios.log。
- AC-3：gofmt 干净、go vet 干净、go test -race core ok 40.2s、flutter analyze No issues、flutter test 137/137。
- AC-4：pbxproj 三 Runner app config（ASSETCATALOG+CLANG_ENABLE_MODULES+CURRENT_PROJECT_VERSION 共有块 replace_all，恰好 3 处；RunnerTests 既有 3 个 CODE_SIGN_STYLE 不动）本地补 Automatic + DEVELOPMENT_TEAM=3MF33VYS33（grep TEAM=3 STYLE=6）；flutter run --profile --dart-define=ALL_SOURCES=false 日志「Automatically signing ... 3MF33VYS33」，签名构建 Xcode 23.7s，安装冷启动 7.4s：Impeller/Metal、`[Diary] [App] 应用启动，版本: 1.0.2, 平台: ios`、VM Service 127.0.0.1:54564。
- AC-5：发现页粉色胶囊 (229,327)→详情页（ep100 已选中）→底部「继续播放·第100集」(225,768) 起播，**首个会话一次 ready**（23:12:46 本地，JSONL 15:12:46Z），session=640c327282bc host=v5-reading-video.qznovelvod.com，tracks=2 samples=9440 header_out=142334 mdat_orig=218182 total=5988692，基线逐字段一致。
- AC-6：单笔 req1 range=0-5912844 samples=9440 cum_bytes=5770510（末偏移==totalOut 5912844）。自然播放 ~30s（play01 约 40%，字幕「你是来求我」，弹幕密集）后前拖 ~70%（tap 266,734，束甲壮汉+持红缨枪绿衣女子室内场景 seek_fwd70，约 73%）、回拖 ~12%（tap 59,734，字幕「夜里上门索债」seek_back12，与 R11 同段）、近尾 ~95%（tap 358,734，直达终幕卡「第一季完·第二季即将上线·敬请关注」进度 100% seek_tail95）三次 seek 全部命中 req1 整文件缓冲，0 新请求（FR-6 允许，平衡仍闭合）；三次 tap 均自动恢复播放，无暂停态。返回箭头 (29,71) 退出后干净回详情页，`session_end requests=1 samples=9440 bytes=5770510`，与 req1 累计严格相等且晚于末笔 decrypt。audit.py frun.log → baseline OK、balance OK、order OK、range end=5912844==totalOut，sessions=1 fallback=0 failed=0，末行 **RESULT: ALL OK**（audit_out.txt）。
  - 全量计数：fallback=0、failed=0、Error decoding video=0、Error decoding audio=0（连续第三轮无 reconfig 噪声）、EGL_BAD/FATAL=0、position_stalled=0、canceled=0。
  - JSONL（devicectl appDataContainer 拷出 r13/app.log；--destination 必须文件路径）：cenc_decrypt_ready 16→17（新事件即 640c327282bc@15:12:46Z v5-reading-video，基线一致），stream.cenc_fallback 保持 22、stream.cenc_decrypt_failed 保持 3（均为 R10 Issue 2 历史 canceled，本轮 0 新增）。stderr(fd2) 在 iOS 27 仍被 flutter run 完整捕获。Stop flutter run 后日志以 `Application finished.` 收尾，无取消噪声（会话已先闭合）。
- AC-7：代理路径起播/自然播放/前拖 70%/回拖 12%/近尾终幕卡均秒级清晰，无花屏/绿屏，弹幕与进度条正常，音画同步；退出后干净回详情页。截图 r13/{home,detail,play01,seek_fwd70,seek_back12,seek_tail95,after_exit}.png。
- 与 R11/R12 对比：23:12–23:15 窗口完全干净，连续第三个「单会话一次 ready、全程零异常」轮次，跨约 25 分钟播放窗口同机同构建零代码差异；R8–R10 的晚高峰降级与 Issue 2 canceled 均未复现。Issue 2 维持 [ ] 待独立会话修复（Canceled 静默 + Go 单测 + audit 口径同步）。
- Files changed（提交）：仅 `.trae/specs/.../progress.md`。AGENTS.md 无新增操作经验（坐标/流程/分诊口径本轮全部沿用既有条目）；tasks.md 无状态变更。
- 不提交：`ios/Runner.xcodeproj/project.pbxproj`、`ios/Runner.xcworkspace/contents.xcworkspacedata` 已 `git restore`（grep 确认 3MF33VYS33 零残留）；`ios/Podfile.lock` 保持 untracked；xcframework/IPA/r13 证据均被 .gitignore。真机已装 profile App 与本机 provision 仍可用，下次 flutter run 需重新给 Runner 三 config 加 Team。
- Next：iOS 编译链与真机 CENC 验证第十一次全绿（单会话 ALL OK，连续第三个最干净轮次）；任务 1–7 维持完成；唯一遗留 Issue 2 留待专门会话按 TDD 修复，不在验证轮夹带生产改动（NFR-4）。

## Round 14 (Implementation Regression, 2026-11-06)

- 用户诉求：当场跑 iOS 构建确认编译链可用，并在已连接真机验证。编译链/门禁/安装/播放第四次连续全绿（R11/R12/R13/R14），首个播放会话一次 ready、零回退零失败零看门狗零 reconfig 噪声，AC-1–AC-8 全部复演通过。**零生产代码改动**。
- 环境/设备：ChaoZhang的iPhone（iPhone14,7 / iOS 27.0.1 / UDID 00008110-001A40DA01D9401E）connected、解锁；Xcode 27.2 / Go 1.27.0 / CocoaPods 1.17.0 / Flutter 3.47.9；go-ios tunnel+forward(8100)+WDA 跨轮存活，/status=200（WDA 13.1.3），390×844 points。PATH 先 `export PATH="$HOME/flutter/bin:/opt/homebrew/bin:$PATH"`。
- AC-1：清 native/build 与 xcframework 后 `python3 scripts/build_ios.py --core-only` 退出 0 → ios-arm64/libDuanjuCore.a 18,784,912B，Info.plist SupportedPlatform=ios / LibraryIdentifier=ios-arm64，lipo 仅 arm64、verify_arch 通过，Header 声明且 nm 见导出 `_DuanjuRequest`/`_DuanjuFree`（T）。日志 r14/build_core.log。
- AC-2：`python3 scripts/build_ios.py` 退出 0（pub get、pod install 12 pods、Xcode build 24.0s）→ dist/ios/hongguojian-1.0.2+102-ios-unsigned.ipa 30,865,713B、Runner.app 77.1MB；独立复核 Runner Mach-O 64-bit arm64 15,518,320B、无 embedded.mobileprovision、codesign「not signed at all」、`_DuanjuRequest`/`_DuanjuFree` T 符号、Mpv.framework、unzip -t OK。日志 r14/build_ios.log。
- AC-3：gofmt 干净、go vet 干净、go test -race core ok 40.003s、flutter analyze No issues（3.2s）、flutter test 137/137。
- AC-4：pbxproj 三 Runner app config（ASSETCATALOG+CLANG_ENABLE_MODULES+CURRENT_PROJECT_VERSION 共有块 replace_all，恰好 3 处；RunnerTests 既有 3 个 CODE_SIGN_STYLE 不动）本地补 Automatic + DEVELOPMENT_TEAM=3MF33VYS33（grep TEAM=3 STYLE=6）；flutter run --profile --dart-define=ALL_SOURCES=false 日志「Automatically signing ... 3MF33VYS33」，签名构建 Xcode 23.2s，安装冷启动 7.6s：Impeller/Metal、`[Diary] [App] 应用启动，版本: 1.0.2, 平台: ios`、VM Service 127.0.0.1:55278。
- AC-5：发现页粉色胶囊 (229,327)→详情页（ep100 已选中）→底部「继续播放·第100集」(225,768) 起播，**首个会话一次 ready**（23:25:32 本地，JSONL 15:25:32.811Z），session=1b87ce3a6f87 host=v95-aw-reading-video.qznovelvod.com，tracks=2 samples=9440 header_out=142334 mdat_orig=218182 total=5988692，基线逐字段一致。
- AC-6：单笔 req1 range=0-5912844 samples=9440 cum_bytes=5770510（末偏移==totalOut 5912844）。自然播放 ~20s（play01 约 43%，茶桌血迹场景，弹幕密集）后前拖 ~73%（tap 266,734，长髯壮汉+持红缨枪绿衣女子场景 seek_fwd70）、回拖 ~15%（tap 59,734，字幕「夜里上门索债」seek_back12，与 R11/R13 同段）、近尾 ~95%（tap 358,734，直达终幕卡「第一季完·第二季即将上线·敬请关注」进度 100% seek_tail95）三次 seek 全部命中 req1 整文件缓冲，0 新请求、均自动恢复播放（FR-6 允许，平衡仍闭合）。返回箭头 (29,71) 退出后干净回详情页，`session_end requests=1 samples=9440 bytes=5770510`，与 req1 累计严格相等且晚于末笔 decrypt。audit.py frun.log → baseline OK、balance OK、order OK、range end=5912844==totalOut，sessions=1 fallback=0 failed=0，末行 **RESULT: ALL OK**（audit_out.txt）。
  - 全量计数：fallback=0、failed=0、Error decoding video=0、Error decoding audio=0（连续第四轮无 reconfig 噪声）、EGL_BAD/FATAL=0、position_stalled=0、mdat_read:canceled=0。
  - JSONL（devicectl appDataContainer 拷出 r14/app.log；--destination 必须文件路径）：cenc_decrypt_ready 17→18（新事件即 1b87ce3a6f87@15:25:32Z v95-aw，基线一致），stream.cenc_fallback 保持 22、stream.cenc_decrypt_failed 保持 3（均为 R10 Issue 2 历史 canceled，本轮 0 新增）。stderr(fd2) 在 iOS 27 仍被 flutter run 完整捕获。Stop flutter run 后日志以 `Application finished.` 收尾（session_end 在先），无取消噪声。
- AC-7：代理路径起播/自然播放/前拖 73%/回拖 15%/近尾终幕卡均秒级清晰，无花屏/绿屏，弹幕与进度条正常，音画同步；退出后干净回详情页。截图 r14/{home,detail,play01,seek_fwd70,seek_back12,seek_tail95,after_exit}.png。
- 与 R11/R12/R13 对比：23:25–23:28 窗口完全干净，连续第四个「单会话一次 ready、全程零异常」轮次，同机同构建零代码差异；R8–R10 的晚高峰降级与 Issue 2 canceled 均未复现。Issue 2 维持 [ ] 待独立会话修复（Canceled 静默 + Go 单测 + audit 口径同步）。
- Files changed（提交）：仅 `.trae/specs/.../progress.md`。AGENTS.md 无新增操作经验（坐标/流程/分诊口径本轮全部沿用既有条目）；tasks.md 无状态变更。
- 不提交：`ios/Runner.xcodeproj/project.pbxproj`、`ios/Runner.xcworkspace/contents.xcworkspacedata` 已 `git restore`（grep 确认 3MF33VYS33 零残留）；`ios/Podfile.lock` 保持 untracked；xcframework/IPA/r14 证据均被 .gitignore。真机已装 profile App 与本机 provision 仍可用，下次 flutter run 需重新给 Runner 三 config 加 Team。
- Next：iOS 编译链与真机 CENC 验证第十二次全绿（单会话 ALL OK，连续第四个最干净轮次）；任务 1–7 维持完成；唯一遗留 Issue 2 留待专门会话按 TDD 修复，不在验证轮夹带生产改动（NFR-4）。

## Round 15 (Implementation Regression, 2026-11-06)

- 用户诉求：当场跑 iOS 构建确认编译链可用，并在已连接真机验证。编译链/门禁/安装/播放第五次连续全绿（R11–R15），首个播放会话一次 ready、零回退零失败零看门狗零 reconfig 噪声，AC-1–AC-8 全部复演通过。**零生产代码改动**。
- 环境/设备：ChaoZhang的iPhone（iPhone14,7 / iOS 27.0.1 / UDID 00008110-001A40DA01D9401E）connected、解锁；Xcode 27.2 / Go 1.27.0 / CocoaPods 1.17.0 / Flutter 3.47.9；go-ios tunnel+forward(8100)+WDA 跨轮存活，/status=200（WDA 13.1.3），390×844 points。PATH 先 `export PATH="$HOME/flutter/bin:/opt/homebrew/bin:$PATH"`。
- AC-1：清 native/build 与 xcframework 后 `python3 scripts/build_ios.py --core-only` 退出 0 → ios-arm64/libDuanjuCore.a 18,784,912B，Info.plist LibraryIdentifier=ios-arm64 / SupportedPlatform=ios，lipo 仅 arm64、verify_arch 通过，Header 声明且 nm 见导出 `_DuanjuRequest`/`_DuanjuFree`（T）。日志 r15/build_core.log。
- AC-2：`python3 scripts/build_ios.py` 退出 0（pub get、pod install 12 pods、Xcode build 23.7s）→ dist/ios/hongguojian-1.0.2+102-ios-unsigned.ipa 30,865,721B、Runner.app 77.1MB；独立复核 Runner Mach-O 64-bit arm64 15,518,320B、无 embedded.mobileprovision、codesign「not signed at all」、`_DuanjuRequest`/`_DuanjuFree` T 符号、ffmpeg/media_kit frameworks 在、unzip -t OK。日志 r15/build_ios.log。
- AC-3：gofmt 干净、go vet 干净、go test -race core ok 40.657s、flutter analyze No issues（2.9s）、flutter test 137/137。
- AC-4：pbxproj 三 Runner app config（ASSETCATALOG+CLANG_ENABLE_MODULES+CURRENT_PROJECT_VERSION 共有块 replace_all，恰好 3 处；RunnerTests 既有 3 个 CODE_SIGN_STYLE 不动）本地补 Automatic + DEVELOPMENT_TEAM=3MF33VYS33（grep TEAM=3 STYLE=6）；flutter run --profile --dart-define=ALL_SOURCES=false 日志「Automatically signing ... 3MF33VYS33」，安装冷启动 7.5s：`[Diary] [App] 应用启动，版本: 1.0.2, 平台: ios`、VM Service 127.0.0.1:56032。
- AC-5：发现页「继续观看」卡片粉色胶囊 (229,327)→详情页（ep100 已选中）→底部「继续播放·第100集」(225,768) 起播，**首个会话一次 ready**（23:39:53 本地，JSONL 15:39:53.473915Z），session=92bb480262ae host=v26-reading-video.qznovelvod.com，tracks=2 samples=9440 header_out=142334 mdat_orig=218182 total=5988692，基线逐字段一致。
- AC-6：单笔 req1 range=0-5912844 samples=9440 cum_bytes=5770510（末偏移==totalOut 5912844）。自然播放约 30s（play_start 字幕「家主和少主一夜横亡」弹幕密集，play01 约 10%）后前拖 ~70%（tap 266,734，长髯壮汉+持红缨枪绿衣女子场景 seek_fwd70）、回拖 ~15%（tap 59,734，蓝衣人俯身茶桌开场段 seek_back12）、近尾 ~95%（tap 358,734，直达终幕卡「第一季完·第二季即将上线·敬请关注」进度 100% seek_tail95）三次 seek 全部命中 req1 整文件缓冲，0 新请求、均自动恢复播放（FR-6 允许，平衡仍闭合）。返回箭头 (29,71) 退出后干净回详情页，`session_end requests=1 samples=9440 bytes=5770510`，与 req1 累计严格相等且晚于末笔 decrypt。audit.py frun.log → baseline OK、balance OK、order OK、range end=5912844==totalOut，sessions=1 fallback=0 failed=0，末行 **RESULT: ALL OK**（audit_out.txt）。
  - 全量计数：fallback=0、failed=0、Error decoding video=0、Error decoding audio=0（连续第五轮无 reconfig 噪声）、EGL_BAD/FATAL=0、position_stalled=0、mdat_read:canceled=0。
  - JSONL（devicectl appDataContainer 拷出 r15/app.log；--destination 必须文件路径）：cenc_decrypt_ready 18→19（新事件即 92bb480262ae@15:39:53Z v26-reading-video，基线一致），stream.cenc_fallback 保持 22、stream.cenc_decrypt_failed 保持 3（均为 R10 Issue 2 历史 canceled，本轮 0 新增）。stderr(fd2) 在 iOS 27 仍被 flutter run 完整捕获。Stop flutter run 后日志以 `Application finished.` 收尾（session_end 在先），无取消噪声。
- AC-7：代理路径起播/自然播放/前拖 70%/回拖 15%/近尾终幕卡均秒级清晰，无花屏/绿屏，弹幕与进度条正常，音画同步；退出后干净回详情页。截图 r15/{home,detail,play_start,play01,seek_fwd70,seek_back12,seek_tail95,after_exit}.png。
- 与 R11–R14 对比：23:39–23:42 窗口完全干净，连续第五个「单会话一次 ready、全程零异常」轮次，同机同构建零代码差异；R8–R10 的晚高峰降级与 Issue 2 canceled 均未复现。Issue 2 维持 [ ] 待独立会话修复（Canceled 静默 + Go 单测 + audit 口径同步）。
- Files changed（提交）：仅 `.trae/specs/.../progress.md`。AGENTS.md 无新增操作经验（坐标/流程/分诊口径本轮全部沿用既有条目）；tasks.md 无状态变更。
- 不提交：`ios/Runner.xcodeproj/project.pbxproj`、`ios/Runner.xcworkspace/contents.xcworkspacedata` 已 `git restore`（grep 确认 3MF33VYS33 零残留）；`ios/Podfile.lock` 保持 untracked；xcframework/IPA/r15 证据均被 .gitignore。真机已装 profile App 与本机 provision 仍可用，下次 flutter run 需重新给 Runner 三 config 加 Team。
- Next：iOS 编译链与真机 CENC 验证第十三次全绿（单会话 ALL OK，连续第五个最干净轮次）；任务 1–7 维持完成；唯一遗留 Issue 2 留待专门会话按 TDD 修复，不在验证轮夹带生产改动（NFR-4）。

## Round 16 (Implementation Regression, 2026-11-06)

- 用户诉求：当场跑 iOS 构建确认编译链可用，并在已连接真机验证。编译链/门禁/安装/播放第六次连续全绿（R11–R16），首个播放会话一次 ready、零回退零失败零看门狗零 reconfig 噪声，AC-1–AC-8 全部复演通过。**零生产代码改动**。
- 环境/设备：ChaoZhang的iPhone（iPhone14,7 / iOS 27.0.1 / UDID 00008110-001A40DA01D9401E）connected、解锁；Xcode 27.2 / Go 1.27.0 / CocoaPods / Flutter 3.47.9；go-ios tunnel+forward(8100)+WDA 跨轮存活，/status=200（WDA 13.1.3），390×844 points。PATH 先 `export PATH="$HOME/flutter/bin:/opt/homebrew/bin:$PATH"`。
- AC-1：清 native/build 与 xcframework 后 `python3 scripts/build_ios.py --core-only` 退出 0 → ios-arm64/libDuanjuCore.a 18,784,912B，Info.plist LibraryIdentifier=ios-arm64 / SupportedPlatform=ios，lipo 仅 arm64、verify_arch 通过，Header 声明且 nm 见导出 `_DuanjuRequest`/`_DuanjuFree`（T）。日志 r16/build_core.log。
- AC-2：`python3 scripts/build_ios.py` 退出 0（pub get、pod install 12 pods、Xcode build 25.0s）→ dist/ios/hongguojian-1.0.2+102-ios-unsigned.ipa 30,865,713B、Runner.app 77.1MB；独立复核 Runner Mach-O 64-bit arm64 15,518,320B、无 embedded.mobileprovision、codesign「not signed at all」、`_DuanjuRequest`/`_DuanjuFree` T 符号、Mpv/ffmpegkit/media_kit frameworks 在、unzip -t OK。日志 r16/build_ios.log。
- AC-3：gofmt 干净、go vet 干净、go test -race core ok 40.122s、flutter analyze No issues（4.2s）、flutter test 137/137。
- AC-4：pbxproj 三 Runner app config（ASSETCATALOG+CLANG_ENABLE_MODULES+CURRENT_PROJECT_VERSION 共有块 replace_all，恰好 3 处；RunnerTests 既有 3 个 CODE_SIGN_STYLE 不动）本地补 Automatic + DEVELOPMENT_TEAM=3MF33VYS33（grep TEAM=3 STYLE=6）；flutter run --profile --dart-define=ALL_SOURCES=false 日志「Automatically signing ... 3MF33VYS33」，签名构建 Xcode 24.1s，安装冷启动 7.4s：Impeller/Metal、`[Diary] [App] 应用启动，版本: 1.0.2, 平台: ios`、VM Service 127.0.0.1:56779。
- AC-5：发现页「继续观看」卡片粉色胶囊 (229,327)→详情页（ep100 已选中）→底部「继续播放·第100集」(225,768) 起播，**首个会话一次 ready**（23:53:04 本地，JSONL 15:53:04.40146Z），session=2af818fd86fc host=v5-se2-yz-reading-video.qznovelvod.com，tracks=2 samples=9440 header_out=142334 mdat_orig=218182 total=5988692，基线逐字段一致。续播位约 85%（R15 终末 seek 后记住的位置）。
- AC-6：单笔 req1 range=0-5912844 samples=9440 cum_bytes=5770510（末偏移==totalOut 5912844）。自然播放约 25s（play_start/play01 弹幕密集画面清晰）后近尾 ~95%（tap 358,734，夜戏骑马双人场景 seek_tail95，tap 暂停后点中央 195,427 恢复）→ 回拖 ~12%（tap 59,734，字幕「剩下的人恼羞成怒」seek_back12，与 R10/R11 同段）→ 前拖 ~70%（tap 266,734，种府偏厅长髯壮汉+持红缨枪绿衣女子 seek_fwd70）三次 seek 全部命中 req1 整文件缓冲，0 新请求（FR-6 允许，平衡仍闭合）。返回箭头 (29,71) 退出后干净回详情页，`session_end requests=1 samples=9440 bytes=5770510`，与 req1 累计严格相等且晚于末笔 decrypt。audit.py frun.log → baseline OK、balance OK、order OK、range end=5912844==totalOut，sessions=1 fallback=0 failed=0，末行 **RESULT: ALL OK**（audit_out.txt）。
  - 全量计数：fallback=0、failed=0、Error decoding video=0、Error decoding audio=0（连续第六轮无 reconfig 噪声）、EGL_BAD/FATAL=0、position_stalled=0、mdat_read:canceled=0。
  - JSONL（devicectl appDataContainer 拷出 r16/app.log；--destination 必须文件路径）：cenc_decrypt_ready 19→20（新事件即 2af818fd86fc@15:53:04Z v5-se2-yz，基线一致），stream.cenc_fallback 保持 22、stream.cenc_decrypt_failed 保持 3（均为 R10 Issue 2 历史 13:50Z canceled，本轮 0 新增）。stderr(fd2) 在 iOS 27 仍被 flutter run 完整捕获。Stop flutter run 后日志以 `Application finished.` 收尾（session_end 在先），无取消噪声。
- AC-7：代理路径起播/自然播放/近尾 95%/回拖 12%/前拖 70% 均秒级清晰，无花屏/绿屏，弹幕与进度条正常，音画同步；退出后干净回详情页。截图 r16/{home,detail,play_start,play01,seek_tail95,seek_back12,seek_fwd70,after_exit}.png。
- 与 R11–R15 对比：23:53–23:59 窗口完全干净，连续第六个「单会话一次 ready、全程零异常」轮次，同机同构建零代码差异；R8–R10 的晚高峰降级与 Issue 2 canceled 均未复现。Issue 2 维持 [ ] 待独立会话修复（Canceled 静默 + Go 单测 + audit 口径同步）。
- Files changed（提交）：仅 `.trae/specs/.../progress.md`。AGENTS.md 无新增操作经验（坐标/流程/分诊口径本轮全部沿用既有条目）；tasks.md 无状态变更。
- 不提交：`ios/Runner.xcodeproj/project.pbxproj`、`ios/Runner.xcworkspace/contents.xcworkspacedata` 已 `git restore`（grep 确认 3MF33VYS33 零残留）；`ios/Podfile.lock` 保持 untracked；xcframework/IPA/r16 证据均被 .gitignore。真机已装 profile App 与本机 provision 仍可用，下次 flutter run 需重新给 Runner 三 config 加 Team。
- Next：iOS 编译链与真机 CENC 验证第十四次全绿（单会话 ALL OK，连续第六个最干净轮次）；任务 1–7 维持完成；唯一遗留 Issue 2 留待专门会话按 TDD 修复，不在验证轮夹带生产改动（NFR-4）。

## Round 17 (Implementation Regression, 2026-11-07)

- 用户诉求：当场跑 iOS 构建确认编译链可用，并在已连接真机验证。编译链/门禁/安装/播放第七次连续全绿（R11–R17），首个播放会话一次 ready、零回退零失败零看门狗零 reconfig 噪声，AC-1–AC-8 全部复演通过。**零生产代码改动**。
- 环境/设备：ChaoZhang的iPhone（iPhone14,7 / iOS 27.0.1 / UDID 00008110-001A40DA01D9401E）connected、解锁；Xcode 27.2 / Go 1.27.0 / CocoaPods 1.17.0 / Flutter 3.47.9；go-ios tunnel+forward(8100)+WDA 跨轮存活，/status=200（WDA 13.1.3），390×844 points。PATH 先 `export PATH="$HOME/flutter/bin:/opt/homebrew/bin:$PATH"`。
- AC-1：清 native/build 与 xcframework 后 `python3 scripts/build_ios.py --core-only` 退出 0 → ios-arm64/libDuanjuCore.a 18,784,912B，Info.plist LibraryIdentifier=ios-arm64 / SupportedPlatform=ios，lipo 仅 arm64、verify_arch 通过，Header 声明且 nm 见导出 `_DuanjuRequest`/`_DuanjuFree`（T）。日志 r17/build_core.log。
- AC-2：`python3 scripts/build_ios.py` 退出 0（pub get、pod install 12 pods、Xcode build 25.2s）→ dist/ios/hongguojian-1.0.2+102-ios-unsigned.ipa 30,865,719B、Runner.app 77.1MB；独立复核 Runner Mach-O 64-bit arm64 15,518,320B、无 embedded.mobileprovision、codesign「not signed at all」、`_DuanjuRequest`/`_DuanjuFree` T 符号、Mpv/ffmpegkit/media_kit frameworks 在、unzip -t OK。日志 r17/build_ios.log。
- AC-3：gofmt 干净、go vet 干净、go test -race core ok 40.491s、flutter analyze No issues（3.3s）、flutter test 137/137。
- AC-4：pbxproj 三 Runner app config（ASSETCATALOG+CLANG_ENABLE_MODULES+CURRENT_PROJECT_VERSION 共有块 replace_all，恰好 3 处；RunnerTests 既有 3 个 CODE_SIGN_STYLE 不动）本地补 Automatic + DEVELOPMENT_TEAM=3MF33VYS33（grep TEAM=3 STYLE=6）；flutter run --profile --dart-define=ALL_SOURCES=false 日志「Automatically signing ... 3MF33VYS33」，签名构建 Xcode 25.0s，安装冷启动 7.7s：Impeller/Metal、`[Diary] [App] 应用启动，版本: 1.0.2, 平台: ios`、VM Service 127.0.0.1:57931。
- AC-5：发现页「继续观看」卡片粉色胶囊 (229,327)→详情页（ep100 已选中）→底部「继续播放·第100集」(225,768) 起播，**首个会话一次 ready**（00:21:56 本地，JSONL 16:21:56.212421Z），session=160ffb977656 host=v9-reading-video.qznovelvod.com，tracks=2 samples=9440 header_out=142334 mdat_orig=218182 total=5988692，基线逐字段一致。
- AC-6：单笔 req1 range=0-5912844 samples=9440 cum_bytes=5770510（末偏移==totalOut 5912844）。自然播放约 25s（play01 约 35%，茶桌血迹场景，字幕「不是求我帮你杀人」，弹幕密集）后前拖 ~71%（tap 266,734 + 中央 195,427 恢复，束甲壮汉近景「为何总说你这人不简单了」seek_fwd70）；随后系统弹 **Apple ID 验证对话框**（engapp1@163.com，环境干扰非 App 行为）吞掉后续两次 tap，视频自然播放至终幕卡（progress=100%，等于完整播完+tail 证据）；点「以后」(117,477) 关闭弹窗后从终幕卡回拖 ~14%（tap 59,734，字幕「你怎么收场」seek_back12_try，暂停态→中央恢复），再前拖近尾 ~95%（tap 358,734，直达终幕卡「第一季完·第二季即将上线·敬请关注」seek_tail95）。全部 seek/自然播放 0 新请求（命中 req1 整文件缓冲，FR-6 允许，平衡仍闭合）。返回箭头 (29,71) 退出后干净回详情页，`session_end requests=1 samples=9440 bytes=5770510`（frun.log 行 78），与 req1 累计严格相等且晚于末笔 decrypt（行 77）；Stop flutter run 后以 `Application finished.` 收尾，session_end 之后 0 failed/fallback（无取消噪声）。audit.py frun.log → baseline OK、balance OK、order OK、range end=5912844==totalOut，sessions=1 fallback=0 failed=0，末行 **RESULT: ALL OK**（audit_out.txt）。
  - 全量计数：fallback=0、failed=0、Error decoding video=0、Error decoding audio=0（连续第七轮无 reconfig 噪声）、EGL_BAD/FATAL=0、position_stalled=0、mdat_read:canceled=0。
  - JSONL（devicectl appDataContainer 拷出 r17/app.log；--destination 必须文件路径）：cenc_decrypt_ready 20→21（新事件即 160ffb977656@16:21:56Z v9-reading-video，基线一致），stream.cenc_fallback 保持 22（末笔 14:30Z）、stream.cenc_decrypt_failed 保持 3（逐条核对均为 R10 Issue 2 历史 13:50Z mdat_read:canceled，本轮 0 新增）。stderr(fd2) 在 iOS 27 仍被 flutter run 完整捕获。
- AC-7：代理路径起播/自然播放 25s/前拖 71%/自然播至终幕/回拖 14%/近尾终幕卡均秒级清晰，无花屏/绿屏，弹幕字幕与进度条正常，音画同步；退出后干净回详情页（ep100 选中态保持）。截图 r17/{home,detail,play_start,play01,seek_fwd70_paused,seek_fwd70,seek_back12（弹窗同框）,after_dialog,seek_back12_try,seek_tail95,after_exit}.png。
- 环境注记：播放中途 iOS 系统级 Apple ID 登录提示（测试机 engapp1@163.com 账户）弹出并短暂拦截 WDA tap，与 App/解密链路无关，已点「以后」关闭，关闭前后播放/解密账目均无异常。
- 与 R11–R16 对比：00:21–00:29 窗口完全干净，连续第七个「单会话一次 ready、全程零异常」轮次，同机同构建零代码差异；R8–R10 的晚高峰降级与 Issue 2 canceled 均未复现。Issue 2 维持 [ ] 待独立会话修复（Canceled 静默 + Go 单测 + audit 口径同步）。
- Files changed（提交）：仅 `.trae/specs/.../progress.md`。AGENTS.md 无新增操作经验（系统弹窗拦截属环境事件，处置即点「以后」，无需固化）；tasks.md 无状态变更。
- 不提交：`ios/Runner.xcodeproj/project.pbxproj`、`ios/Runner.xcworkspace/contents.xcworkspacedata` 已 `git restore`（grep 确认 3MF33VYS33 零残留）；`ios/Podfile.lock` 保持 untracked；xcframework/IPA/r17 证据均被 .gitignore。真机已装 profile App 与本机 provision 仍可用，下次 flutter run 需重新给 Runner 三 config 加 Team。
- Next：iOS 编译链与真机 CENC 验证第十五次全绿（单会话 ALL OK，连续第七个最干净轮次）；任务 1–7 维持完成；唯一遗留 Issue 2 留待专门会话按 TDD 修复，不在验证轮夹带生产改动（NFR-4）。

## Round 18 (Implementation Regression, 2026-11-07)

- 用户诉求：当场跑 iOS 构建确认编译链可用，并在已连接真机验证。编译链/门禁/安装/播放第八次连续全绿（R11–R18），首个播放会话一次 ready、零回退零失败零看门狗零 reconfig 噪声，AC-1–AC-8 全部复演通过。**零生产代码改动**。
- 环境/设备：ChaoZhang的iPhone（iPhone14,7 / iOS 27.0.1 / UDID 00008110-001A40DA01D9401E）connected、解锁；Xcode 27.2 / Go 1.27.0 / CocoaPods 1.17.0 / Flutter 3.47.9；go-ios tunnel+forward(8100)+WDA 跨轮存活，/status=200（WDA 13.1.3），390×844 points。PATH 先 `export PATH="$HOME/flutter/bin:/opt/homebrew/bin:$PATH"`。
- AC-1：清 native/build 与 xcframework 后 `python3 scripts/build_ios.py --core-only` 退出 0 → ios-arm64/libDuanjuCore.a 18,784,912B，Info.plist LibraryIdentifier=ios-arm64 / SupportedPlatform=ios，lipo 仅 arm64，Header 声明且 nm 见导出 `_DuanjuRequest`/`_DuanjuFree`（T）。日志 r18/build_core.log。
- AC-2：`python3 scripts/build_ios.py` 退出 0（pub get、pod install 12 pods、Xcode build 25.5s）→ dist/ios/hongguojian-1.0.2+102-ios-unsigned.ipa 30,865,712B、Runner.app 77.1MB；独立复核 Runner Mach-O 64-bit arm64 15,518,320B、无 embedded.mobileprovision、codesign「not signed at all」、`_DuanjuRequest`/`_DuanjuFree` T 符号、Mpv/ffmpegkit/media_kit frameworks 在、unzip -t OK。日志 r18/build_ios.log。
- AC-3：gofmt 干净、go vet 干净、go test -race core ok 39.651s、flutter analyze No issues（3.3s）、flutter test 137/137。
- AC-4：pbxproj 三 Runner app config（ASSETCATALOG+CLANG_ENABLE_MODULES+CURRENT_PROJECT_VERSION 共有块 replace_all，恰好 3 处；RunnerTests 既有 3 个 CODE_SIGN_STYLE 不动）本地补 Automatic + DEVELOPMENT_TEAM=3MF33VYS33（grep TEAM=3 STYLE=6）；flutter run --profile --dart-define=ALL_SOURCES=false 日志「Automatically signing ... 3MF33VYS33」，签名构建 Xcode 23.7s，安装冷启动 7.4s：Impeller/Metal、`[Diary] [App] 应用启动，版本: 1.0.2, 平台: ios`、VM Service 127.0.0.1:58904。
- AC-5：发现页「继续观看」卡片粉色胶囊 (229,327)→详情页（ep100 已选中）→底部「继续播放·第100集」(225,768) 起播，**首个会话一次 ready**（00:40:09 本地，JSONL 16:40:09.654085Z），session=82356ac7a521 host=v26-reading-video.qznovelvod.com，tracks=2 samples=9440 header_out=142334 mdat_orig=218182 total=5988692，基线逐字段一致。
- AC-6：单笔 req1 range=0-5912844 samples=9440 cum_bytes=5770510（末偏移==totalOut 5912844）。自然播放约 25s（play_start/play01 茶桌血迹场景约 35%，弹幕密集）后前拖 ~70%（tap 266,734，束甲壮汉近景字幕「为何总说你这人不简单了」seek_fwd70，与 R16/R17 同段）→ 回拖 ~12%（tap 59,734，字幕「秦家花钱雇蒙古人办事」seek_back12）→ 近尾 ~95%（tap 358,734，直达终幕卡「第一季完·第二季即将上线·敬请关注」进度 100% seek_tail95）三次 seek 全部命中 req1 整文件缓冲，0 新请求（FR-6 允许，平衡仍闭合）。返回箭头 (29,71) 退出后干净回详情页，`session_end requests=1 samples=9440 bytes=5770510`，与 req1 累计严格相等且晚于末笔 decrypt。audit.py frun.log → baseline OK、balance OK、order OK、range end=5912844==totalOut，sessions=1 fallback=0 failed=0，末行 **RESULT: ALL OK**（audit_out.txt）。
  - 全量计数：fallback=0、failed=0、Error decoding video=0、Error decoding audio=0（连续第八轮无 reconfig 噪声）、EGL_BAD/FATAL=0、position_stalled=0、mdat_read:canceled=0。Stop flutter run 后以 `Application finished.` 收尾（session_end 在先），无取消噪声。
  - JSONL（devicectl appDataContainer 拷出 r18/app.log；--destination 必须文件路径）：cenc_decrypt_ready 21→22（新事件即 82356ac7a521@16:40:09Z v26-reading-video，基线一致），stream.cenc_fallback 保持 22、stream.cenc_decrypt_failed 保持 3（均为 R10 Issue 2 历史 13:50Z canceled，本轮 0 新增）。stderr(fd2) 在 iOS 27 仍被 flutter run 完整捕获。
- AC-7：代理路径起播/自然播放/前拖 70%/回拖 12%/近尾终幕卡均秒级清晰，无花屏/绿屏，弹幕字幕与进度条正常，音画同步；退出后干净回详情页（ep100 选中态保持）。截图 r18/{home,detail,play_start,play01,seek_fwd70_paused,seek_fwd70,seek_back12,seek_back12_play,seek_tail95,after_exit}.png。
- 操作注记：本轮控制层时序与 R16/R17 略有差异——进度条点按 seek 后若控制层仍在，中央 (195,427) 点按的播放/暂停切换效果随时序变化（部分帧截到暂停态，中央播放钮可见），再点一次即恢复；seek 本身全部秒级生效、出画正确，非代码问题（同机构建，仅控制层显隐时序）。
- 与 R11–R17 对比：00:40–00:43 窗口完全干净，连续第八个「单会话一次 ready、全程零异常」轮次，同机同构建零代码差异；R8–R10 的晚高峰降级与 Issue 2 canceled 均未复现。Issue 2 维持 [ ] 待独立会话修复（Canceled 静默 + Go 单测 + audit 口径同步）。
- Files changed（提交）：仅 `.trae/specs/.../progress.md`。AGENTS.md 无新增操作经验（坐标/流程/分诊口径本轮全部沿用既有条目，暂停切换时序不改变既有指引）；tasks.md 无状态变更。
- 不提交：`ios/Runner.xcodeproj/project.pbxproj`、`ios/Runner.xcworkspace/contents.xcworkspacedata` 已 `git restore`（grep 确认 3MF33VYS33 零残留）；`ios/Podfile.lock` 保持 untracked；xcframework/IPA/r18 证据均被 .gitignore。真机已装 profile App 与本机 provision 仍可用，下次 flutter run 需重新给 Runner 三 config 加 Team。
- Next：iOS 编译链与真机 CENC 验证第十六次全绿（单会话 ALL OK，连续第八个最干净轮次）；任务 1–7 维持完成；唯一遗留 Issue 2 留待专门会话按 TDD 修复，不在验证轮夹带生产改动（NFR-4）。

## Round 19 (Implementation Regression, 2026-11-07)

- 用户诉求：当场跑 iOS 构建确认编译链可用，并在已连接真机验证。编译链/门禁/安装/播放第九次连续全绿（R11–R19），首个播放会话一次 ready、零回退零失败零看门狗零 reconfig 噪声，AC-1–AC-8 全部复演通过。**零生产代码改动**。
- 环境/设备：ChaoZhang的iPhone（iPhone14,7 / iOS 27.0.1 / UDID 00008110-001A40DA01D9401E）connected、解锁；Xcode 27.2 / Go 1.27.0 / CocoaPods 1.17.0 / Flutter 3.47.9；go-ios tunnel+forward(8100)+WDA 跨轮存活，/status=200（WDA 13.1.3），390×844 points。PATH 先 `export PATH="$HOME/flutter/bin:/opt/homebrew/bin:$PATH"`。
- AC-1：清 native/build 与 xcframework 后 `python3 scripts/build_ios.py --core-only` 退出 0（2.6s，Go 缓存）→ ios-arm64/libDuanjuCore.a 18,784,912B，Info.plist LibraryIdentifier=ios-arm64 / SupportedPlatform=ios，lipo 仅 arm64、verify_arch 通过，Header 声明且 nm 见导出 `_DuanjuRequest`/`_DuanjuFree`（T）。日志 r19/build_core.log。
- AC-2：`python3 scripts/build_ios.py` 退出 0（pub get、pod install 12 pods、Xcode build 24.9s）→ dist/ios/hongguojian-1.0.2+102-ios-unsigned.ipa 30,865,714B、Runner.app 77.1MB；独立复核 Runner Mach-O 64-bit arm64 15,518,320B、无 embedded.mobileprovision、codesign「code object is not signed at all」、`_DuanjuRequest`/`_DuanjuFree` T 符号、Mpv/ffmpegkit/media_kit frameworks 在、unzip -t OK。日志 r19/build_ios.log。
- AC-3：gofmt 干净、go vet 干净、go test -race core ok 40.194s、flutter analyze No issues（3.2s）、flutter test 137/137。
- AC-4：pbxproj 三 Runner app config（ASSETCATALOG+CLANG_ENABLE_MODULES+CURRENT_PROJECT_VERSION 共有块 replace_all，恰好 3 处；RunnerTests 既有 3 个 CODE_SIGN_STYLE 不动）本地补 Automatic + DEVELOPMENT_TEAM=3MF33VYS33（grep TEAM=3 STYLE=6）；flutter run --profile --dart-define=ALL_SOURCES=false 日志「Automatically signing ... 3MF33VYS33」，签名构建 Xcode 24.5s，安装冷启动 7.4s：Impeller/Metal、`[Diary] [App] 应用启动，版本: 1.0.2, 平台: ios`、VM Service 127.0.0.1:59742。
- AC-5：发现页「继续观看」卡片上直接点粉色「继续第 100 集」按钮 (233,356) **未命中**（前后截图字节级一致 3021464，页面无变化）；改用既定稳妥路径——点卡片胶囊 (229,327)→详情页（ep100 已选中）→底部「继续播放·第100集」(225,768) 起播，**首个会话一次 ready**（00:57:28 本地，JSONL 16:57:28.331279Z），session=f197dee23cf1 host=v9-reading-video.qznovelvod.com，tracks=2 samples=9440 header_out=142334 mdat_orig=218182 total=5988692，基线逐字段一致。
- AC-6：单笔 req1 range=0-5912844 samples=9440 cum_bytes=5770510（末偏移==totalOut 5912844）。起播后自然播放（play_start 约 28% 字幕「早就该有人收拾了」弹幕密集），在后续截图/分析的墙钟窗口内短剧**自行完整播至终幕卡**（play01 进度 100%「第一季完」，等于一次自然播通 tail 的额外证据）；进度线实测粉色像素 y=734（底部面板收起态），随后前拖 ~70%（tap 266,734，蓝衣近景字幕「我现在倒有些明白/为何总说你这人不简单了」seek_fwd70）、回拖 ~12%（tap 59,734，黑甲人物字幕「秦家花钱雇蒙古人办事」seek_back12）、近尾 ~95%（tap 358,734，直达终幕卡 seek_tail95）三次 seek 全部命中 req1 整文件缓冲，0 新请求（FR-6 允许，平衡仍闭合）。点按进度会同时暂停，中央 (195,427) 恢复的播放/暂停切换随时序变化（back12 后第一次恢复 tap 反成暂停，再点一次即播，R18 已记录此现象，非代码问题）。返回箭头 (29,71) 退出后干净回详情页，`session_end requests=1 samples=9440 bytes=5770510`，与 req1 累计严格相等且晚于末笔 decrypt；Stop flutter run 后以 `Application finished.` 收尾（session_end 在先）。audit.py frun.log → baseline OK、balance OK、order OK、range end=5912844==totalOut，sessions=1 fallback=0 failed=0，末行 **RESULT: ALL OK**（audit_out.txt）。
  - 全量计数：fallback=0、failed=0、Error decoding video=0、Error decoding audio=0（连续第九轮无 reconfig 噪声）、EGL_BAD/FATAL=0、position_stalled=0、mdat_read:canceled=0。
  - JSONL（devicectl appDataContainer 拷出 r19/app.log；--destination 必须文件路径）：cenc_decrypt_ready 22→23（新事件即 f197dee23cf1@16:57:28Z v9-reading-video，基线一致），stream.cenc_fallback 保持 22（末笔 14:30Z）、stream.cenc_decrypt_failed 保持 3（逐条均为 R10 Issue 2 历史 13:50Z mdat_read:canceled，本轮 0 新增）。stderr(fd2) 在 iOS 27 仍被 flutter run 完整捕获。
- AC-7：代理路径起播/自然播至终幕卡/前拖 70%/回拖 12%/近尾终幕卡均秒级清晰，无花屏/绿屏，弹幕字幕与进度条正常，音画同步；退出后干净回详情页（ep100 选中态保持）。截图 r19/{home,detail,play_start,play01,seek_fwd70,seek_fwd70_play,seek_back12,seek_tail95,after_exit}.png。
- 操作注记：发现页卡片上的独立粉色「继续第 100 集」按钮 (233,356) 单次 tap 未命中（原因未深查，可能热区/时序）；卡片主体 (229,327)→详情页→底部播放钮的三段式路径连续 9 轮稳定，继续作为推荐路径，暂不改 AGENTS.md。
- 与 R11–R18 对比：00:57–01:03 窗口完全干净，连续第九个「单会话一次 ready、全程零异常」轮次，同机构建零代码差异；R8–R10 的晚高峰降级与 Issue 2 canceled 均未复现。Issue 2 维持 [ ] 待独立会话修复（Canceled 静默 + Go 单测 + audit 口径同步）。
- Files changed（提交）：仅 `.trae/specs/.../progress.md`。AGENTS.md 无新增操作经验（坐标/流程/分诊口径本轮全部沿用既有条目）；tasks.md 无状态变更。
- 不提交：`ios/Runner.xcodeproj/project.pbxproj`、`ios/Runner.xcworkspace/contents.xcworkspacedata` 已 `git restore`（grep 确认 3MF33VYS33 零残留）；`ios/Podfile.lock` 保持 untracked；xcframework/IPA/r19 证据均被 .gitignore。真机已装 profile App 与本机 provision 仍可用，下次 flutter run 需重新给 Runner 三 config 加 Team。
- Next：iOS 编译链与真机 CENC 验证第十七次全绿（单会话 ALL OK，连续第九个最干净轮次）；任务 1–7 维持完成；唯一遗留 Issue 2 留待专门会话按 TDD 修复，不在验证轮夹带生产改动（NFR-4）。

## Round 20 (Implementation Regression, 2026-11-09)

- 用户诉求：当场跑 iOS 构建确认编译链可用，并在已连接真机验证。编译链/门禁/安装/播放第十次连续全绿（R11–R20），首个播放会话一次 ready、零回退零失败零看门狗零 reconfig 噪声，AC-1–AC-8 全部复演通过。**零生产代码改动**。
- 环境/设备：ChaoZhang的iPhone（iPhone14,7 / iOS 27.0.1 / UDID 00008110-001A40DA01D9401E）connected、解锁；Xcode 27.2 / Go 1.27.0 / CocoaPods 1.17.0 / Flutter 3.47.9；go-ios 1.3.2（npm 安装，binary `/opt/homebrew/Cellar/node/25.9.0_1/bin/ios`）跨轮用 `ENABLE_GO_IOS_AGENT=user ios tunnel start --udid=<UDID> --userspace --tunnel-info-port=28100` daemon 模式启动隧道，再用 Shell run_in_background=true 托管 `ios forward 8100 8100 --tunnel-info-port=28100` + `ios runwda --tunnel-info-port=28100` 确保 tunnel/forward/runwda 三进程持久存活；/status=200（WDA 13.1.3），390×844 points。PATH 须先 `export PATH="$HOME/flutter/bin:/opt/homebrew/bin:$PATH"`。
- AC-1：清 native/build 与 xcframework 后 `python3 scripts/build_ios.py --core-only` 退出 0（2.6s，Go 缓存）→ ios-arm64/libDuanjuCore.a 18,784,912B，Info.plist LibraryIdentifier=ios-arm64 / SupportedPlatform=ios，lipo 仅 arm64、verify_arch 通过，Header 声明且 nm 见导出 `_DuanjuRequest`/`_DuanjuFree`（T）。日志 r20/build_core.log。
- AC-2：`python3 scripts/build_ios.py` 退出 0（pub get、pod install 12 pods、Xcode build 23.8s）→ dist/ios/hongguojian-1.0.2+102-ios-unsigned.ipa 30,865,723B、Runner.app 77.1MB；独立复核 Runner Mach-O 64-bit arm64 15,518,320B、无 embedded.mobileprovision、codesign「not signed at all」、`_DuanjuRequest`/`_DuanjuFree` T 符号、Mpv/ffmpegkit/media_kit frameworks 在、unzip -t OK。日志 r20/build_ios.log。
- AC-3：gofmt 干净、go vet 干净、go test -race core ok 40.598s、flutter analyze No issues（3.2s）、flutter test 137/137。
- AC-4：pbxproj 三 Runner app config（ASSETCATALOG+CLANG_ENABLE_MODULES+CURRENT_PROJECT_VERSION 共有块 replace_all，恰好 3 处；RunnerTests 既有 3 个 CODE_SIGN_STYLE 不动）本地补 Automatic + DEVELOPMENT_TEAM=3MF33VYS33（grep TEAM=3 STYLE=6）；`ios runwda` 在 userspace tunnel + flutter debug session 同时活跃时才能通过 testmanagerd 获取 capabilities/authorized（单独启动时 XCTestManager_DaemonConnectionInterface 偶发超时，需先起 flutter run 冷启动让 testmanagerd 进入活跃态再 runwda）。`flutter run --profile --dart-define=ALL_SOURCES=false` 日志「Automatically signing ... 3MF33VYS33」，签名构建 Xcode 7.0s（增量）+ 冷启动 6.2s：Impeller/Metal、`[Diary] [App] 应用启动，版本: 1.0.2, 平台: ios`、VM Service 127.0.0.1:52541。
  - 中途经验：首次清 Xcode DerivedData（含 Pods-*）后 flutter run 触发 Xcode 27 Pods module validation 级联失败（wakelock_plus/package_info_plus/ffmpegkit 等 umbrella header 报 'Flutter/Flutter.h' file not found），`cd ios && pod install` 重新集成 Pods project 立即修复（Xcode build 从 7.0s 增到 15.8s 随后再回 7.0s 稳定）。今后如遇 DerivedData 清理需配套 pod install，勿单独清 Pods 目录。
- AC-5：发现页粉色胶囊 (229,327)→详情页（ep100 已选中）→底部「继续播放·第100集」(225,768) 起播，**首个会话一次 ready**（10:53:59 本地，JSONL 02:53:57.125041Z），session=e25dd58c8882 host=v95-se-zjwztc-reading-video.qznovelvod.com，tracks=2 samples=9440 header_out=142334 mdat_orig=218182 total=5988692，基线逐字段一致。
- AC-6：单笔 req1 range=0-5912844 samples=9440 cum_bytes=5770510（末偏移==totalOut 5912844）。自然播放约 25s（play_start 3912641B）后前拖 ~70%（tap 266,734 + 中央 195,427 恢复）→ 回拖 ~12%（tap 59,734 + 中央恢复）→ 近尾 ~95%（tap 358,734 + 中央恢复）三次 seek 全部命中 req1 整文件缓冲，0 新请求（FR-6 允许，平衡仍闭合）。返回箭头 (29,71) 退出后干净回详情页，`session_end requests=1 samples=9440 bytes=5770510`，与 req1 累计严格相等且晚于末笔 decrypt；Stop flutter run 后以 `session_end` 收尾，无取消噪声。audit.py frun.log → baseline OK、balance OK、order OK、range end=5912844==totalOut，sessions=1 fallback=0 failed=0，末行 **RESULT: ALL OK**（audit_out.txt）。
  - 全量计数：fallback=0、failed=0、Error decoding video=0、Error decoding audio=0（连续第十轮无 reconfig 噪声）、EGL_BAD/FATAL=0、position_stalled=0、mdat_read:canceled=0。
  - JSONL（devicectl appDataContainer 拷出 r20/app.log）：cenc_decrypt_ready 23→24（新事件即 e25dd58c8882@02:53:57Z v95-se-zjwztc-reading-video，基线一致），stream.cenc_fallback 保持 22（末笔 14:30Z）、stream.cenc_decrypt_failed 保持 3（逐条均为 R10 Issue 2 历史 13:50Z mdat_read:canceled，本轮 0 新增）。stderr(fd2) 在 iOS 27 仍被 flutter run 完整捕获。
- AC-7：代理路径起播/自然播放/前拖 70%/回拖 12%/近尾终幕卡均秒级清晰，无花屏/绿屏，弹幕字幕与进度条正常，音画同步；退出后干净回详情页（ep100 选中态保持）。截图 r20/{home,detail,play_start,seek_fwd70,seek_back12,seek_tail95,after_exit}.png。
- 操作注记：go-ios tunnel daemon 若 shell 退出会连带被杀，导致 forward/runwda 报 connection refused。用 Shell run_in_background=true 托管 tunnel + forward + runwda 三进程（统一 --tunnel-info-port=28100，daemon 模式）可跨 shell 会话持久存活；flutter debug session 活跃态下 testmanagerd 更易接受 runwda 连接，先起 flutter run 再 runwda 是稳定路径。
- 与 R11–R19 对比：10:53–10:55 窗口完全干净，连续第十个「单会话一次 ready、全程零异常」轮次，同机构建零代码差异；R8–R10 的晚高峰降级与 Issue 2 canceled 均未复现。Issue 2 维持 [ ] 待独立会话修复（Canceled 静默 + Go 单测 + audit 口径同步）。
- Files changed（提交）：仅 `.trae/specs/.../progress.md`。AGENTS.md 无新增操作经验；tasks.md 无状态变更。
- 不提交：`ios/Runner.xcodeproj/project.pbxproj`、`ios/Runner.xcworkspace/contents.xcworkspacedata`、`ios/Runner.xcodeproj/xcshareddata/xcschemes/Runner.xcscheme` 已 `git restore`（grep 确认 3MF33VYS33 零残留）；`ios/Podfile.lock` 保持 untracked；xcframework/IPA/r20 证据均被 .gitignore。真机已装 profile App 与本机 provision 仍可用，下次 flutter run 需重新给 Runner 三 config 加 Team。
- Next：iOS 编译链与真机 CENC 验证第十八次全绿（单会话 ALL OK，连续第十个最干净轮次）；任务 1–7 维持完成；唯一遗留 Issue 2 留待专门会话按 TDD 修复，不在验证轮夹带生产改动（NFR-4）。
