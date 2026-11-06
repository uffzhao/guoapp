# 红果 CENC 代理解密 iOS 编译链与真机验证 - The Implementation Plan

## 环境基线（2026-11-06 勘察）
- 设备：ChaoZhang的iPhone（iPhone14,7，iOS 27.0.1，UDID 00008110-001A40DA01D9401E），state=connected
- 证书：`Apple Development: 滕fei Zhao (NY3H32GXUU)`（钥匙串 1 个有效身份）；pbxproj 当前无 DEVELOPMENT_TEAM
- 工具链：Xcode 27.2 / Go 1.27.0 / CocoaPods / Flutter 3.47.9（~/flutter/bin）；无 libimobiledevice
- 缺口：`ios/DuanjuCore/DuanjuCore.xcframework` 不存在；非 Android 平台 `cencPlatformLog` 为空操作；无 idevicescreenshot

## [x] Task 1: 项目环境核验与操作手册更新
- **Priority**: high
- **Depends On**: None
- **Description**:
  - 导出标准 PATH（ANDROID_HOME 与 ~/flutter/bin）；核对 Xcode 27.2、Go 1.27.0、pod、flutter、xcrun devicectl 可用性
  - 确认真机连接/解锁/信任状态、iOS 开发者模式（Developer Mode）已开启
  - 确认签名证书与 Team ID（NY3H32GXUU），验证 `security find-identity -p codesigning -v`
  - 更新 AGENTS.md：新增「iOS 构建与真机验证」章节（构建顺序：xcframework → pod install → flutter build ios；签名要点；取证通道：flutter logs/Console.app + 应用内诊断页 + Xcode Download Container；设备 UDID）
- **Acceptance Criteria Addressed**: AC-8
- **Test Requirements**:
  - `programmatic` TR-1.1: 工具链命令均有输出版本；devicectl list devices 中目标设备 state=connected
  - `programmatic` TR-1.2: 钥匙串至少 1 个 Apple Development 身份
  - `human-judgment` TR-1.3: AGENTS.md 新增章节命令可照做、无冗余、与现有 Android 章节口径一致
- **Notes**: 褐色领域（brownfield）工程，不做脚手架；AGENTS.md 是本任务唯一文件改动

---

## [x] Task 2: 非 Android 平台 CENC 日志通道（iOS 取证前置）
- **Priority**: high
- **Depends On**: Task 1
- **Description**:
  - 修改 `native/core/cenc_log_other.go`（//go:build !android）：cencPlatformLog 以 `fmt.Fprintf(os.Stderr, "CENCDecrypt: %s\n", message)` 输出，不引入 cgo
  - Android 的 cenc_log_android.go 保持不动（仍走 logcat tag=CENCDecrypt）
  - 保持日志内容格式不变（ready/decrypt/session_end/fallback 既有字符串），确保审计正则在 syslog 文本上可用；不打印 URL/key 以外的敏感信息（本来就没有 key）
  - 验证 iOS syslog 捕获假设：实现阶段通过 `flutter logs`/Console.app 实测 fd2 可见性；若 iOS 27 不可见，记录降级方案（JSONL 事件审计）并评估 cgo NSLog 备选（不在首轮强做）
- **Acceptance Criteria Addressed**: AC-3, AC-5, AC-6
- **Test Requirements**:
  - `programmatic` TR-2.1: `cd native && gofmt -l . && go vet ./... && go test -race -count=1 ./...` 全绿
  - `programmatic` TR-2.2: flutter analyze 无 issue；flutter test --dart-define=DISABLE_REMOTE_IMAGES=true 全量通过（基线 137）
  - `programmatic` TR-2.3: Android 构建标签文件零改动，grep 确认 logcat 分支不受影响
  - `human-judgment` TR-2.4: 改动不超过单文件单函数，无密钥/URL 泄露面扩大
- **Notes**: 这是本轮唯一预期生产代码改动；若 iOS 实测 stderr 不可见，在 progress 记录后再决定是否升级为 cgo os_log

---

## [x] Task 3: 构建 iOS Go 核心 xcframework（编译链验证第一步）
- **Priority**: high
- **Depends On**: Task 2
- **Description**:
  - 执行 `python3 scripts/build_ios.py --core-only`（默认仅 iphoneos arm64 slice，target arm64-apple-ios15.1）
  - 确认产物 `ios/DuanjuCore/DuanjuCore.xcframework` 生成，含 iphoneos arm64 静态库与 Headers/DuanjuCore.h
  - 如后续需要模拟器联调可加 --simulator（非本任务必需）
- **Acceptance Criteria Addressed**: AC-1
- **Test Requirements**:
  - `programmatic` TR-3.1: 构建退出码 0，无 Go/cgo 编译错误
  - `programmatic` TR-3.2: xcframework 目录存在且 Info.plist 列 iphoneos arm64 library；`xcrun lipo -info`/lipo -verify_arch arm64 通过
  - `programmatic` TR-3.3: DuanjuCore.h 含 DuanjuRequest/DuanjuFree 声明
- **Notes**: 若 Go 对 ios/c-archive 报平台不支持，检查 GOTOOLCHAIN=auto 与 Go 1.27.0；CGO_CFLAGS/LDFLAGS 已由脚本注入

---

## [x] Task 4: Flutter iOS release 全量构建（编译链验证第二步）
- **Priority**: high
- **Depends On**: Task 3
- **Description**:
  - 执行 `python3 scripts/build_ios.py`（--core-only 之后继续 flutter pub get、pod install、flutter build ios --release --no-codesign）
  - 通过脚本内置校验：Runner 可执行、arm64、无 mobileprovision、无签名、_DuanjuRequest/_DuanjuFree 符号、IPA zip 完整
  - 记录产物路径 dist/ios/<variant>-<version>-ios-unsigned.ipa 与 build/ios/iphoneos/Runner.app
- **Acceptance Criteria Addressed**: AC-2
- **Test Requirements**:
  - `programmatic` TR-4.1: 命令退出码 0，unsigned IPA 落盘
  - `programmatic` TR-4.2: 脚本 5 项校验（可执行/arm64/无 profile/无签名/FFI 符号/zip）全部通过
  - `programmatic` TR-4.3: pod install 无错误（media_kit 等 pod 在 iOS 27 SDK 下编译通过）
- **Notes**: 首次 pod 编译 media_kit/libmpv 耗时可能较长；--dart-define=ALL_SOURCES=false 由 BuildVariant 默认注入，需与 Go 链接参数一致

---

## [x] Task 5: 真机签名安装与冷启动
- **Priority**: high
- **Depends On**: Task 4
- **Description**:
  - 用 Team NY3H32GXUU 自动签名安装到 00008110-001A40DA01D9401E：
    - 优先 `flutter run --profile -d 00008110-001A40DA01D9401E`（自动注册 provisioning，且保留 syslog 通道便于取证）；如 xcconfig 缺 Team，则先在 Xcode 给 Runner 选 Signing & Capabilities → Team（本地改动不提交）或以 xcodebuild DEVELOPMENT_TEAM=NY3H32GXUU -allowProvisioningDeviceRegistration 构建
    - release 安装备选：`xcrun devicectl device install app --device 00008110-... build/ios/iphoneos/Runner.app`（需先签名 build）
  - 设备上信任开发者证书（设置→通用→VPN与设备管理），冷启动 App 到发现页
  - 建立取证捕获：`flutter logs` 或 Console.app 按设备+进程 Runner 过滤，落盘 build/verify/cenc-ios/r1/syslog.log
- **Acceptance Criteria Addressed**: AC-4
- **Test Requirements**:
  - `programmatic` TR-5.1: 安装成功（无 code-sign/provisioning 错误），devicectl 可列出 App
  - `programmatic` TR-5.2: App 启动无崩溃，发现页加载（截图/界面确认）
  - `human-judgment` TR-5.3: 设备保持解锁前台，syslog 可见 App 进程输出
- **Notes**: 若个人 Team 设备数超限或证书不受信，停下来在 progress 记录阻塞，不切换其他 Bundle ID

---

## [x] Task 6: iOS 真机 E2E 播放取证与审计
- **Priority**: high
- **Depends On**: Task 5
- **Description**:
  - 在真机上手动（或借助 Xcode/设备操作）进入《持械入宋：第一季》第 100 集并起播，观察 ≥30 秒
  - 执行至少一次前拖 seek、一次回拖 seek；等待 tail Range 或自动连播
  - 捕获 ready/decrypt/session_end（syslog）与 cenc_decrypt_ready/cenc_fallback/cenc_decrypt_failed（JSONL：应用内诊断页，或 Xcode Download Container → Library/Application Support/logs/app.log）
  - 复用 Android 审计口径编写 build/verify/cenc-ios/r1/audit.py（正则 `CENCDecrypt: ` 适配 syslog；匹配 threadtime/无时间戳两种行），核对：
    - ready: tracks=2 samples=9440 header_out=142334 mdat_orig=218182 total=5988692
    - 输出 totalOut=5912844；decrypt 序列 samples/bytes 累计与 session_end 平衡；session_end 不早于末笔 decrypt
    - 0 cenc_decrypt_failed、0 fallback（区分 App 与系统进程噪声）
    - seek 期间的 mid-mdat/tail Range（如 tail 229 samples）；若 seek 命中整文件缓冲，如实记录
- **Acceptance Criteria Addressed**: AC-5, AC-6
- **Test Requirements**:
  - `programmatic` TR-6.1: audit.py 输出会话数、每会话 balance=OK、失败/回退计数=0
  - `programmatic` TR-6.2: JSONL 中无 stream.cenc_decrypt_failed/stream.cenc_fallback 事件
  - `human-judgment` TR-6.3: 解密失败时的典型表现（花屏+持续音频错误）未出现
- **Notes**: 网络劣化窗口按 Android 同口径记为环境因素；截图工具在 Task 7 解决

---

## [x] Task 7: 像素/人眼复核、截图留证与收尾
- **Priority**: medium
- **Depends On**: Task 6
- **Description**:
  - 探测 `xcrun devicectl` 截图子命令；不可用则 `brew install libimobiledevice` 用 idevicescreenshot，或退化为设备手动截图（电源+音量上）后导入
  - 留证：起播帧、seek 后帧、连播/终幕帧，存入 build/verify/cenc-ios/r1/（gitignored）
  - 真机分辨率与模拟器不同，pixel_metrics.py 仅作可选辅助；以人眼复核为准（无花屏、音画同步、弹幕/进度正常）
  - 更新 tasks.md（勾选）、progress.md（完整记录命令、版本、日志摘录、审计结论、遗留项）与 AGENTS.md（补取证实测结论：stderr 是否可见）
  - 提交：日志通道改动 + 文档（如签名 Team 仅本地 xcodeproj 改动，不提交或确认不影响 CI）
- **Acceptance Criteria Addressed**: AC-7, AC-8
- **Test Requirements**:
  - `human-judgment` TR-7.1: 截图人眼复核无花屏/绿屏、字幕弹幕清晰、音画同步
  - `programmatic` TR-7.2: git status 仅包含 cenc_log_other.go 与 .trae/AGENTS.md 预期文件；提交成功
  - `human-judgment` TR-7.3: progress.md 记录可复现命令序列与降级决策（若有）
- **Notes**: 若发现 iOS 真实缺陷（解密/播放异常），不在本轮夹带修复，新建 Issue 并给出最小复现证据

---

## 任务依赖与并行性
- 串行主链：Task 1 → 2 → 3 → 4 → 5 → 6 → 7（每步是下一步的前置）
- Task 3 与 Task 4 可合并一次执行但证据分开记录；Task 2 必须先于 Task 3，否则装到真机的包不含 iOS 日志出口

---

## [x] Issue 1: 晚高峰设备侧 CENC 代理 head 读持续超时（环境网络，非代码缺陷，Round 9 已收口）
- **Discovered During**: Round 8 回归（AC-5/6 真机复演）
- **Blocks Current Task**: 仅阻断本轮 AC-5/6 的代理 ready/平衡复演；不阻断编译链与安装播放
- **Description**:
  - 期望：ep100 prepare 后出现 `CENCDecrypt: ready`（tracks=2 samples=9440 total=5988692），随后 ready/decrypt/session_end 平衡闭合（同 R2–R7）。
  - 实际：2026-11-06 20:36–20:57（晚高峰）连续 6 个全新会话（跨 2 次冷启动 + 4 次退出重进，含 3.3 分钟等待）在 prepare 阶段全部回退 `reason=head_read:deadline`，无一次 ready。
- **Evidence / Signals**:
  - 会话：d54c78e76e4c(v26) / 36d56a88129f(v11) / ac092f67fb79(v95-aw) / 4197dd898748(v95-aw) / 2199e1fbce2c(v11) / 25c8c0dba8f6(v9)，均 `head_read:deadline`，落在 4 个不同 CDN edge（*.qznovelvod.com），JSONL `stream.cenc_fallback` 6 条、`cenc_decrypt_ready` 不增（保持 9）、`cenc_decrypt_failed=0`。
  - 末笔回退耗时约 27–31s（耗尽 parent 30s + 3×10s attempt 读预算），`head_read`（非 `upstream_`）表明 TCP/TLS/响应头快速返回（宿主测 edge TTFB≈54–61ms、http=403 快速返回），仅响应体读取超 10s。
  - 同一签名 URL 经 libmpv（回退路径，HTTP/1.1 渐进拉取）在设备上秒级起播并一路清晰播放至终幕卡「第一季完」，截图 fallback_play01/02.png；0 `Error decoding`、0 花屏。
  - 代码零改动（gofmt/vet/go test -race、flutter analyze/test 137 全绿），与当日中午 6 次全绿的 R2–R7 产物字节级一致；差异仅时间/网络窗口。
- **Steps to Reproduce**:
  1. 晚高峰在真机冷启动/重进 ep100，观察 `flutter run` 中 CENCDecrypt 事件。
  2. prepare 30s 内仅见 `fallback ... head_read:deadline`，无 ready；播放器经 libmpv key 路径正常出画。
- **Notes**:
  - 按 AGENTS.md「先网络后变体」分诊为环境因素：疑似晚高峰设备侧到大范围 body 投递降级（Go 客户端 HTTP/2 + `Range: bytes=0-32MB` 整段头读受 10s 硬期限约束，而 ffmpeg HTTP/1.1 渐进+预缓冲可容忍）。非单机/单 edge、非 403 签名过期、非解析变体。
  - 处置：**不改动冻结的解密生产逻辑**（NFR-4）。待网络窗口恢复（如非高峰）后重跑 AC-5/6 即可，无需代码变更；若日后非高峰期仍稳定复现，再单独立项排查 Go http.Transport（HTTP/2 强制 HTTP/1.1、增大 head 读超时/分块读取）。
- **Resolution (Round 9, 2026-11-06 21:13–21:26)**：同一台真机、同一构建（零生产改动）重跑。21:13–21:21 窗口仍抖动（ep100 两次 + ep99 一次 + 连播后 ep100 一次共 4 笔 `head_read:deadline`，跨 v9/v11/v26 edge，libmpv 回退路径全部清晰播放，含 ep99→ep100 自动连播）；21:18:26 ep100 后台预取会话在 v95-zjjx2tc edge ready（预取未被取用，requests=0 干净关闭），21:22:50 正式播放会话 bae79c1cff1b 在 **v95-aw** edge ready（正是 R8 20:48 失败的同一集群），ready 基线精确一致、单笔 req1 range=0-5912844 samples=9440/5770510、session_end 严格平衡，三次 seek 出画正常，0 failed/0 fallback（干净窗口）/0 解码错误。时间性窗口（约 25 分钟内自愈）、非 edge 绑定实锤，AC-5/6/7 复演通过，Issue 关闭。

---

## [ ] Issue 2: CENC mdat Range 请求被客户端取消时误记为 cenc_decrypt_failed（分类缺陷，无用户可见影响）
- **Discovered During**: Round 10 真机回归（AC-6，2026-11-06 21:50）
- **Blocks Current Task**: No。不阻断编译链/安装/播放；干净窗口 AC-5/6/7 已复演通过（session 26ca `RESULT: ALL OK`）。仅使混入看门狗销毁时段的全量审计 failed=3。
- **Description**:
  - 期望：播放器/看门狗主动中断在途 mdat Range GET（TCP 断开 → request ctx canceled）时，服务端静默结束该请求，不计解密失败（同文件通用 helper `nativeLogError` 对 `context.Canceled` 的既有口径：app_stream_diagnostics.go:85-87 直接 return 不落事件）。
  - 实际：CENC serve 闭包 `failCENC`（native/core/app_stream.go:598-602）不判别取消原因；mdat 上游 body 读在 ctx 取消时返回 `context.Canceled`（app_stream.go:647-651），被记为 `CENCDecrypt: failed ... error=mdat_read:canceled` + JSONL `stream.cenc_decrypt_failed`（level=warning）+ 向已断开客户端写 502。
- **Evidence / Signals**:
  - syslog（r10/frun.log:97/98/100，间隔 20s/16s）：`failed session=f4db7f924c8c error=mdat_read:canceled` ×3，紧前一行 `[Diary] [Play] 自动恢复 原因=position_stalled_20s 处理=alternative 线路=1/10`（App 看门狗在网络窗口 body 投递停滞 20s 后销毁播放器换备用线路）。
  - JSONL（r10/app_final.log）：3 条 `stream.cenc_decrypt_failed`，time=2026-11-06T13:50:00.85Z / 13:50:20.95Z / 13:50:36.21Z（本地 21:50），host=v5-se2-bjtc-reading-video.qznovelvod.com，reason=mdat_read:canceled；此前 iOS R2–R9 与 Android 20 轮 failed 恒为 0（整文件 req1 缓冲命中、无播放器销毁时不发新 Range）。
  - 同会话 f4db 自身账目仍平衡：ready 基线精确一致，req1(0-5912844,9440)+req2(5277481-5912844,796) 累计 samples=10236/bytes=6405873 == session_end，order OK（被取消的 3 笔未产出 decrypt、本就不计入）。
  - 用户侧零影响：取消方不再读响应；看门狗换路后 libmpv 直链秒级清晰播放；随后干净会话 26ca（ep99→ep100 自动连播）ready/req1/三次缓冲内 seek/session_end 全部 ALL OK，0 Error decoding、0 EGL/FATAL。
- **Steps to Reproduce**:
  1. 晚高峰 body 投递降级窗口（Issue 1 形态）在真机以代理路径播放 ep100（ready 已出现）。
  2. 起播约 20s 位置不推进触发 App `position_stalled_20s` 看门狗（或手动快速退播/切集销毁播放器）。
  3. 被销毁播放器在途的 mdat Range GET ctx 取消 → syslog/JSONL 记 `mdat_read:canceled` failed。
- **Notes（修复建议，留待后续会话，本轮按 NFR-4 零生产改动）**:
  - 在 app_stream.go mdat fetch/read（及必要时整个 CENC serve 失败路径）对 `errors.Is(err, context.Canceled)`（或 `ctx.Err()==context.Canceled`）静默 return：不调 failCENC、不写响应状态（客户端已走）；是否同时吞掉 `context.DeadlineExceeded` 需区分 prepare 预算与 per-request 预算，保守起见首修只吞 Canceled。
  - 补 Go 单测：客户端在 mdat body 读取途中断开 → 无 `cenc_decrypt_failed` 事件、会话其余请求仍平衡；保持 Android 构建标签行为不变。
  - 修复后审计口径可将 canceled 从 failed 计数中剔除（届时 audit.py 同步）。
