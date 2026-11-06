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
