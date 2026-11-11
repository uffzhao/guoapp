# iOS 投屏（DLNA）能力 + 本机虚拟电视接收器 - The Implementation Plan (Decomposed and Prioritized Task List)

> 说明：本轮以同一台 iPhone 上「发送端 ↔ 本机虚拟电视（loopback）」闭环为验收目标。数据面复用现有 Go loopback 明文代理 URL，**不改冻结的 CENC 代码**；新增代码集中在 Dart 投屏控制面、Flutter UI、iOS Swift 接收器与 PlatformView。实施期可用 subagent 分三线并行：① Dart DLNA 发送端内核（Task 2/5）② iOS Swift 接收器（Task 3/4）③ Flutter 入口与面板 UI（Task 6/7/8）。

---

## [x] Task 1: Project Setup and Environment Configuration
- **Priority**: high
- **Depends On**: None
- **Description**:
  - Brownfield 环境核验：`export PATH="$HOME/flutter/bin:/opt/homebrew/bin:$PATH"`；确认 Flutter 3.47.9、Go 1.27、Xcode 27、真机 `00008110-001A40DA01D9401E` 可达；记录基线 `flutter analyze`（0 issue）、`flutter test`（137 通过）、`cd native && go test -race ./...` 全绿。
  - 核验 iOS 构建链：`python3 scripts/build_ios.py --core-only` 产出 `DuanjuCore.xcframework`，`python3 scripts/build_ios.py` 产出 unsigned IPA（沿用 AGENTS.md iOS 章节）。
  - 规划新增目录：`lib/cast/`（发送端内核）、`lib/ui/cast/`（设备列表/控制面板）、`ios/Runner/CastReceiver/`（Swift 接收器，加入 Runner target）。
  - 更新 [AGENTS.md](file:///Users/bytedance/Documents/Trae-CN/temp_20261104_01/guoapp/AGENTS.md)：新增「投屏（DLNA）与本机虚拟电视」章节，写明 loopback 端口约定（UDP 19001 / HTTP 18080）、数据面复用 `PlaybackPlan.url`、禁止改 CENC、接收器重写隔离、签名/pbxproj 改动不提交。
  - Info.plist 基线改动：新增 `NSLocalNetworkUsageDescription`（说明文案）与 `NSBonjourServices`（占位，供后续真实局域网）；保留现有 ATS `NSAllowsLocalNetworking=true`；**不**加 Multicast entitlement（loopback 不需要）。
- **Acceptance Criteria Addressed**: AC-9（基线门），并为 AC-8/AC-13 做权限准备
- **Test Requirements**:
  - `programmatic` TR-1.1: 三条质量门命令在改动前即全绿（记录基线输出）
  - `programmatic` TR-1.2: `build_ios.py` 两步成功，IPA/xcframework 校验通过
  - `programmatic` TR-1.3: AGENTS.md 含投屏章节；Info.plist 含两个本地网络键且 `NSAllowsLocalNetworking` 仍为 true
  - `human-judgment` TR-1.4: 目录划分与现有 `lib/ui`、`ios/Runner` 约定一致
- **Notes**: pbxproj 仅因加入 Swift 文件而变更（文件引用），签名相关改动提交前依旧 `git restore`；不要 `pod install` 新第三方依赖。

---

## [x] Task 2: Dart DLNA 发送端内核（SSDP 发现 + SOAP 客户端）
- **Priority**: high
- **Depends On**: Task 1
- **Description**:
  - `lib/cast/cast_device.dart`：`CastDevice` 模型（usn/udn、friendlyName、manufacturer、baseUrl、avTransportControlUrl、renderingControlUrl、location）。
  - `lib/cast/cast_discovery.dart`：用 `RawDatagramSocket` 发送 SSDP `M-SEARCH`（`ST=urn:schemas-upnp-org:device:MediaRenderer:1`，`MAN="ssdp:discover"`，`MX`）；loopback 单播 `127.0.0.1:19001` 必做，多播 `239.255.255.250:1900` 尽力而为并捕获无权限异常；监听应答、解析 `LOCATION`；用 `HttpClient` GET 描述 XML，解析 `device.friendlyName/UDN` 与 `service`（AVTransport/RenderingControl 的 `controlURL`/`SCPDURL`，相对 URL 按 baseUrl 补全）；按 UDN 去重；提供 `start()/stop()/rescan()` 与设备流。
  - `lib/cast/cast_dlna_client.dart`：构造 SOAP envelope（`SOAPACTION` 头 + 正确 serviceType），实现 `setUri(url,metadata)`、`play()`、`pause()`、`stop()`、`seek(REL_TIME)`、`setVolume(0–100)`、`getPositionInfo()`（TrackDuration/RelTime）、`getTransportInfo()`（State）、`getVolume()`；含秒↔`HH:MM:SS` 与 DIDL-Lite metadata 工具。
  - 全部网络原语可注入（便于假端点测试），不依赖真机。
  - **重写隔离**：不拷贝 BDByteCast 代码，仅按 UPnP 契约自行实现。
- **Acceptance Criteria Addressed**: AC-2、AC-4、AC-5、AC-7（协议层）
- **Test Requirements**:
  - `programmatic` TR-2.1: 给定假 SSDP 应答 + 假描述 XML，能解析出 1 台 USN 唯一、controlURL 正确的 MediaRenderer；重复广播不产生重复设备
  - `programmatic` TR-2.2: SOAP 动作的 action 名/`SOAPACTION`/入参（CurrentURI、Target=REL_TIME、DesiredVolume、Channel=Master）符合契约，单测断言报文
  - `programmatic` TR-2.3: `秒 ↔ HH:MM:SS` 边界正确（0、不足 1 小时、带小数位置四舍五入）
  - `programmatic` TR-2.4: GetPositionInfo/GetTransportInfo/GetVolume 的 XML 响应能解析为结构化结果
  - `human-judgment` TR-2.5: 代码与既有 Dart 风格一致、无第三方依赖
- **Notes**: 多播在 iOS 无 entitlement 时失败必须静默降级到 loopback 单播，不得阻断发现。

---

## [x] Task 3: iOS Swift 虚拟电视接收器（SSDP + DLNA SOAP + AVPlayer，无 UI）
- **Priority**: high
- **Depends On**: Task 1
- **Description**:
  - 在 `ios/Runner/CastReceiver/` 新增 Swift（可与 Task 2 并行）：
    - `CastVirtualReceiver.swift`（生命周期单例：`start()/stop()`，幂等，全局至多一个实例）。
    - SSDP 应答器：UDP 仅绑 `127.0.0.1:19001`，只接受 loopback 来源；响应匹配 MediaRenderer 的 `M-SEARCH`，回带 `LOCATION: http://127.0.0.1:18080/description.xml`。
    - HTTP 服务 `127.0.0.1:18080`（用 Swift NWBListener 或轻量 HTTP 实现，不引第三方）：提供 `/description.xml`（`urn:schemas-upnp-org:device:MediaRenderer:1`，含 AVTransport:1 与 RenderingControl:1）、`/service/avtransport.xml`、rendering SCPD；control 路径 `/control/avtransport` 与 `/control/rendering`。
    - SOAP 处理：`SetAVTransportURI`（保存 CurrentURI，准备 AVPlayer）、`Play`、`Pause`、`Stop`、`Seek`（仅 REL_TIME）、`GetPositionInfo`（回 TrackDuration/RelTime）、`GetTransportInfo`（PLAYING/PAUSED/STOPPED）、`SetVolume/GetVolume`（0–100，Master）、`SetMute/GetMute`。
    - 播放：AVPlayer 加载 CurrentURI（即 Go loopback 明文 MP4），支持服务端 Range；将播放状态/位置/音量变化通过回调对外暴露（供 Task 4 叠加层）。
    - `stop()` 关闭 SSDP/HTTP、释放 AVPlayer、释放端口；可再次 `start()`。
  - **重写隔离**：参考 screen_cast_virtual_receiver 的协议契约，用 Swift 独立实现，不搬 KMP 源码，不引入 Kotlin/Gradle 工具链。
- **Acceptance Criteria Addressed**: AC-3（播放内核）、AC-8（启停/端口）、AC-13
- **Test Requirements**:
  - `programmatic` TR-3.1: start 后 `127.0.0.1:19001/18080` 可连通，stop 后端口关闭（可经 Dart 集成探针或日志断言）
  - `programmatic` TR-3.2: 对 `/description.xml` 与 control 端点发标准 DLNA 请求，返回的设备类型/serviceType/controlURL 正确；SetAVTransportURI→Play 后 AVPlayer `rate=1` 且位置推进
  - `programmatic` TR-3.3: Seek/SetVolume 后 GetPositionInfo/GetVolume 回读符合（位置 ±2s、音量 ±3）
  - `programmatic` TR-3.4: 重复 start 不产生重复监听；stop 后可重启
  - `human-judgment` TR-3.5: Swift 代码组织清晰、与 AppDelegate 既有风格一致、无新增第三方依赖
- **Notes**: 该任务可用独立 subagent 实现；先用 Dart/命令行对 loopback 端点做协议自检，再接入 PlatformView。

---

## [x] Task 4: 接收器 PlatformView 内嵌 + MethodChannel + AppDelegate 注册
- **Priority**: high
- **Depends On**: Task 3
- **Description**:
  - 提供 `FlutterPlatformViewFactory`（viewType 如 `duanju/cast-virtual-tv`）：原生视图内含 AVPlayerLayer 的「电视框」+ 状态/位置/音量/剧集叠加层。
  - 经 MethodChannel（如 `duanju/cast-receiver`）暴露 `start`/`stop`/`isRunning` 与状态流（position/duration/state/volume/mediaURL，可用 event channel 或定时回调）。
  - 在 [AppDelegate.swift](file:///Users/bytedance/Documents/Trae-CN/temp_20261104_01/guoapp/ios/Runner/AppDelegate.swift) 的 `didInitializeImplicitEngine` 用现有 `registrar(forPlugin:)` 模式注册工厂与 channel；新 Swift 文件加入 Runner target（`import Flutter`；如需 bridging 头按现有工程配置处理）。
- **Acceptance Criteria Addressed**: AC-8（嵌入 UI）、AC-3（画面承载）
- **Test Requirements**:
  - `programmatic` TR-4.1: Dart 侧 `UiKitView` 能创建原生视图并收到 start 成功/运行态
  - `programmatic` TR-4.2: 离开承载页面/调用 stop 后平台视图与接收器被释放（无孤立 player/端口）
  - `human-judgment` TR-4.3: 内嵌「电视」画面与叠加层布局美观、可读，无明显拉伸/裁切
- **Notes**: 与 Dart 调试页（Task 8）联调；本任务只做原生承载与通道，Dart 页面在 Task 8。

---

## [x] Task 5: CastService 投屏编排（连接/状态/媒体解析/控制/断开）
- **Priority**: high
- **Depends On**: Task 2
- **Description**:
  - `lib/cast/cast_service.dart`（`ChangeNotifier`，经 `AppScope` 或等价 DI 获取 `AppRepository`）：
    - 持有发现器、当前设备、连接态（idle/scanning/connecting/connected/error）、传输态/位置/时长/音量（连接后约 1s 轮询 `GetPositionInfo/GetTransportInfo/GetVolume`，断开即停）。
    - `startScan/stopScan/rescan`、`connect(device, currentPlan, drama/episode/index)`、`disconnect()`。
    - 连接首集复用当前 `PlaybackSession` 的 `PlaybackPlan.url`（见 Task 6 暴露 getter）；「下一集」用 `repository.resolve(...)` 取投屏专用 plan（不在本机播放器打开），切集/断连时 `repository.release` 旧投屏会话。
    - 高层控制：`play/pause/toggle`、`seek(秒)`、`next()`、`setVolume(0–100)`，内部调 `cast_dlna_client`。
    - 竞态与错误：SOAP 超时/设备离线置 error；连接序号防陈旧回调；断连一律 Stop + release + 停轮询。
  - 扩展 [core_bridge.dart](file:///Users/bytedance/Documents/Trae-CN/temp_20261104_01/guoapp/lib/core_bridge.dart)：**不新增 Go action**（loopback 复用现有 url/session/release）。
- **Acceptance Criteria Addressed**: AC-3、AC-4、AC-5、AC-6、AC-7、AC-10、NFR-4
- **Test Requirements**:
  - `programmatic` TR-5.1: 用假 DLNA client + 假 repository 单测：connect 发 SetAVTransportURI+Play；轮询刷新位置/状态/音量
  - `programmatic` TR-5.2: next() 解析下一集、发新 URI、并对旧投屏会话调用 release；无下一集时禁用
  - `programmatic` TR-5.3: disconnect 发 Stop、停轮询、释放全部投屏会话、状态回 idle
  - `programmatic` TR-5.4: 设备超时/离线产生 error 且不抛未捕获异常；扫描中退出无悬挂回调
  - `human-judgment` TR-5.5: 状态机与命名清晰，便于 UI 层消费
- **Notes**: 投屏专用会话与本机播放会话分离，避免抢占本机播放器；Go 会话上限 8，注意及时 release。

---

## [x] Task 6: TV 按钮 + 设备列表弹窗
- **Priority**: high
- **Depends On**: Task 5
- **Description**:
  - [playback_session.dart](file:///Users/bytedance/Documents/Trae-CN/temp_20261104_01/guoapp/lib/playback_session.dart)：新增只读 `PlaybackPlan? get currentPlan => _plan;`（不改播放逻辑）；连接投屏时暂停本机（复用 `player.pause()`/`_playIntent` 既有路径，不破坏看门狗）。
  - [portrait_player_page.dart](file:///Users/bytedance/Documents/Trae-CN/temp_20261104_01/guoapp/lib/ui/player/portrait_player_page.dart#L569-L617) `_header()` 末尾（`FollowIcon` 后）加 `IconButton(Icons.tv_rounded)`；[landscape_player_page.dart](file:///Users/bytedance/Documents/Trae-CN/temp_20261104_01/guoapp/lib/ui/player/landscape_player_page.dart#L642-L700) `_fullControls` 头部对称加入；仅 iOS 显示；据 CastService 连接态切换高亮。
  - `lib/ui/cast/cast_sheets.dart`（设备列表部分）：复用既有底部弹窗风格，展示扫描中/设备列表（名称+类型）/空态/重扫/取消；点击设备调 `connect`。
- **Acceptance Criteria Addressed**: AC-1、AC-2、AC-3（入口与连接动作）
- **Test Requirements**:
  - `programmatic` TR-6.1: widget 测试：TV 按钮存在（iOS 条件）、点击弹出设备列表；已连接态按钮高亮
  - `programmatic` TR-6.2: 列表随发现流更新，点击设备触发 connect（注入假 CastService 断言调用）
  - `human-judgment` TR-6.3: 竖/横屏按钮位置与控制层视觉一致、不遮挡标题
- **Notes**: 弹窗样式参考 `playback_sheets.dart`；Android 入口本轮用 `Platform.isIOS` 关闭。

---

## [x] Task 7: 投屏控制面板（播放/暂停/Seek/下一集/音量 + 状态回显）
- **Priority**: high
- **Depends On**: Task 5, Task 6
- **Description**:
  - 在 `lib/ui/cast/cast_sheets.dart` 增加连接后控制面板（连接成功后由设备列表切换或替换）：
    - 顶部设备名 + 投屏中标识 + 断开按钮；
    - 播放/暂停按钮（态来自轮询）；
    - Seek 滑杆（位置/时长 `HH:MM:SS`，拖动松手发 seek）；
    - 「下一集」按钮（`hasNext` 禁用态）；
    - 音量滑杆（0–100，回读回填）；
    - 错误/重连提示。
  - 投屏期间本机播放保持暂停；断开后本机播放器处于确定暂停态（本轮默认不自动续播，开放问题跟踪）。
- **Acceptance Criteria Addressed**: AC-4、AC-5、AC-6、AC-7、AC-10、AC-11(FR-11)
- **Test Requirements**:
  - `programmatic` TR-7.1: widget 测试：按钮/滑杆绑定 CastService；点播放→play()、拖动→seek(秒)、下一集→next()、音量→setVolume()
  - `programmatic` TR-7.2: 位置/时长/音量随轮询刷新；下一集禁用态正确
  - `human-judgment` TR-7.3: 面板信息层级清晰、单手可控、与播放页风格统一
- **Notes**: 时间换算与节流（seek 拖动不连发）在 CastService/客户端统一处理。

---

## [x] Task 8: 设置→诊断 调试入口 + 虚拟电视内嵌页 + 开关持久化
- **Priority**: medium
- **Depends On**: Task 4
- **Description**:
  - [local_store.dart](file:///Users/bytedance/Documents/Trae-CN/temp_20261104_01/guoapp/lib/local_store.dart#L389-L391) 增加 `castVirtualReceiver` bool（get/set，默认 false）。
  - 新建 `lib/ui/cast/virtual_tv_debug_page.dart`：顶部 `SwitchTile` 启停接收器，下方用 `UiKitView(viewType: 'duanju/cast-virtual-tv')` 内嵌电视画面与叠加层；页面 `dispose` 按开关状态决定是否保活（调试页关闭时默认 stop，避免后台残留——具体以后台保活开关为后续可选项）。
  - [settings_sections.dart](file:///Users/bytedance/Documents/Trae-CN/temp_20261104_01/guoapp/lib/ui/settings/settings_sections.dart#L438-L449) `_diagnostics()` 增加 `SettingsTile`「投屏虚拟电视（调试）」进入该页（沿用 `open(...)`）。
- **Acceptance Criteria Addressed**: AC-8、AC-13
- **Test Requirements**:
  - `programmatic` TR-8.1: 设置项默认关闭；开关写入 LocalStore 并调用 channel start/stop
  - `programmatic` TR-8.2: 进入页面创建 UiKitView、离开页面释放；关闭态下发送端扫描不到该设备
  - `human-judgment` TR-8.3: 调试页信息（端口、运行态、画面、状态叠加）便于排障
- **Notes**: 接收器仅在调试入口可见，不进入常规用户路径。

---

## [x] Task 9: iPhone 真机端到端联调与验收取证
- **Priority**: high
- **Depends On**: Task 6, Task 7, Task 8
- **完成证据（Round 10/11，真机 iPhone14,7 iOS 27.0.1，证据均在 gitignored `build/verify/cast-ios/`）**：
  - AC-1/AC-2：TV 图标按连接态切换常规/高亮；picker 稳定列出「红果鉴虚拟电视」（r11/84），SSDP loopback 应答 1 次、全程 1006 笔 accept 均 `loopback=true`、0 笔非 loopback。
  - AC-3：两次投屏会话（ep99 dur=135.60s / ep100 dur=129.17s）均 `av ready pres=(1080,1920) tracks=[vide,soun]`、tick 单调推进 rate=1.0；调试镜像页真实出画，pixel_metrics 5.14% 帧变化（r11/94-95），SOAP 1005 笔全 200、0 非 200，0 EGL_BAD/0 解码错误。
  - AC-4：面板播放/暂停切换生效；ep100 播完停在片尾后，面板播放键可恢复（02:21 `av play`）。
  - AC-5：前拖 `av seek -> 95.00`（tick 57→96.5→105）、回拖 `av seek -> 22.00` 均在轮询回读 2s 内吻合。
  - AC-6（Round 11 收口）：ep99 投屏中点「下一集」→ 新 URL `av load`/`av play`/`av ready`（129.17s）、位置复位 `pos=0.00` 重新推进、面板标题翻为第100集、末集下一集按钮禁用；旧 cast-owned 会话 release 由单测精确断言且整夜多轮循环池未耗尽。
  - AC-7：音量 41 回读一致，跨集切换保持；AC-8：接收器调试开关/端口生命周期由 TR-8 单测与 macOS harness（4/4）覆盖。
  - AC-9：`flutter analyze` 0 issue、`flutter test` 297/297、`go test -race` ok 40.5s、Swift typecheck OK、macOS harness 4/4；未投屏本地播放冒烟正常（libmpv 回退路径清晰出画带弹幕）。
  - AC-10：两次干净断开，末次 02:22:15 `av stop` 后 65s+ 零 castdiag（轮询停止），本机播放器确定暂停、TV 图标恢复常态；窗口内 0 cenc_decrypt_failed（4 笔历史 failed 均早于本轮）。
- **Description**:
  - `python3 scripts/build_ios.py --core-only` 再 `python3 scripts/build_ios.py`，按 AGENTS.md 用 Team `3MF33VYS33` `flutter run --profile -d 00008110-001A40DA01D9401E --dart-define=ALL_SOURCES=false` 装机。
  - 执行 AC-1～AC-8、AC-10 全链路：诊断页开虚拟电视 → 播放当前集 → TV 按钮 → 发现并连接 → 清晰出画有声 → 播放/暂停、前拖+回拖 seek、下一集、音量、断开。
  - 取证（gitignored 的 `build/verify/cast-ios/`）：接收器/代理日志（含 200/206、GetPositionInfo 推进）、WDA 截图（内嵌电视画面与控制面板）、会话 release 记录。
  - 跑 AC-9 质量门：`flutter analyze`、`flutter test`、`cd native && go test -race ./...`，并做一次未投屏本地播放冒烟。
  - 收尾：`git restore` pbxproj 签名/工作区改动，`ios/Podfile.lock` 保持 untracked；仅提交投屏源码与文档。
- **Acceptance Criteria Addressed**: AC-1～AC-10
- **Test Requirements**:
  - `programmatic` TR-9.1: 发现/连接/状态回读/seek±2s/音量±3/release 等程序化指标全部满足对应 AC
  - `programmatic` TR-9.2: 三条质量门全绿；无新增 go/dart 分析告警
  - `human-judgment` TR-9.3: 虚拟电视画面清晰、音画同步、控制响应跟手（逐项人眼复核并截图）
  - `human-judgment` TR-9.4: 未投屏本地播放冒烟正常
- **Notes**: 若多播被系统拒绝属预期（loopback 单播应成功）；如遇签名/模块问题按 AGENTS.md「清理 DerivedData 后 pod install」处理。

---

## [/] Task 10: （后续）真实局域网与多协议硬化
- **Priority**: low
- **Depends On**: Task 9
- **Description**:
  - Go 新增绑 `0.0.0.0`、随机 token 的投屏媒体出口（反代/复用现有会话），与 loopback 隔离；申请/配置 Multicast Networking entitlement；真机 DLNA 电视联调；评估 BDLE（乐播）/AirPlay 以覆盖智能电视；Android 发送端入口。
- **Acceptance Criteria Addressed**: 无（对应 Open Questions，不在 AC-1～AC-10）
- **Test Requirements**:
  - `programmatic` TR-10.1: 局域网出口仅在投屏会话有效期内可经 token 访问，无 token/越权返回 403
  - `human-judgment` TR-10.2: 真实电视可发现、播放与受控（在具备硬件的后续会话评估）
- **Notes**: 明确为后续工作，按依赖拆为下列子任务逐项推进。

### [x] Task 10a: Go 令牌门禁局域网媒体出口（TR-10.1，Round 13 完成）
- 新增 `native/core/cast_lan_exit.go`（纯增量，不动 `mp4_cenc.go`/`app_stream.go`）：`castLanExit` 默认关闭，显式 `castLanStart` 才绑 `0.0.0.0:0`；每个授权发放独立 24 字节随机 hex cast token，反代到登记的精确 loopback 明文媒体 URL；无 token/令牌无效/路径不符一律 403，非 GET/HEAD 405，上游故障 502；恒定时间令牌比较；HLS（.m3u8）拒绝；stop 幂等关监听并撤销全部授权、可重启。
- FFI（`app_runtime.go` 仅增量）：`nativeInput` 加 `targetUrl`/`castToken`；engine 加 `castLan` 字段与 4 个 action：`castLanStart`/`castLanStop`/`castLanOpen`/`castLanRelease`；无任何现存调用方时运行时零局域网端口暴露。
- 测试 `cast_lan_exit_test.go` 13 例（含 FFI JSON 信封全链路、并发 -race、监听/RNG 故障接缝），新文件函数覆盖 100%；宿主沙箱不能自连局域网 IP（实测 EOF），测试经 `castLanInterfaceAddrs` 接缝固定 loopback 通告地址，真实电视回连留 TR-10.2。

### [ ] Task 10b: Multicast Networking entitlement 申请与配置
- **Blocked By**: Apple Developer 账号审批（非自主可完成）；Info.plist 已占位 `NSBonjourServices=(_ssdp._udp)` 与 `NSLocalNetworkUsageDescription`。
- **内容**: entitlement 下发后开启 Dart 多播发现（`enableLinkLocalMulticast`，Round 10 已留开关），真机验证本地网络隐私弹窗与 SSDP 多播收发。
- **R21 衔接（2026-11-10）**: 本任务在 R21 被拆解落地——工程配置与原生权限通道见 **Task 14**，Dart 物理多播发现模式见 **Task 15**，审批与真机验证仍为外部阻塞，收口于 **Task 19**；本条保留作为历史索引，不单独关闭。

### [x] Task 10c: 局域网出口的 Dart 接线（Round 14 完成，真机端到端留 Task 10d）
- **Depends On**: Task 10a（FFI 已就绪）、Task 10b（仅真机端到端验证依赖；接线与单测可先交付）
- `core_bridge.dart`：`AppRepository` 增 4 个带默认实现的方法（`castLanStart`/`castLanOpen` 默认抛「当前环境不支持局域网投屏」，`castLanStop`/`castLanRelease` 默认 no-op）；`NativeRepository` 经 `_call` 接 FFI action `castLanStart`/`castLanStop`/`castLanOpen(targetUrl)`/`castLanRelease(castToken)`；新载荷类型在 `cast_lan_exit.dart`（`CastLanEndpoint`/`CastLanGrant`，含 fromJson）。
- `cast_service.dart`：`CastDevice.isLoopback` 区分 loopback/真实电视；LAN 设备连接时先 `castLanStart`（成功即注册 `_lanMode/_lanEndpoint`，保证 pending 连接被中断也能回收出口），对 cast-owned 明文 plan `castLanOpen` 取 grant，以 `grant.url` 作 SetAVTransportURI；切集对新集 open 新 grant、setUri/play 成功后才 release 旧 grant，失败释放新 grant 并保留当前投屏；断连/dispose release owned grant 后 `castLanStop`；各失败路径经 `castResolveErrorMessage` 给中文提示。loopback 路径行为不变（直连 plan.url，不起出口）。
- 调试页新增「局域网投屏出口（自检）」卡：显示运行状态/电视回连地址/错误，启动/停止按钮互斥；自检启动仅页面保活，离开页面立即 best-effort stop（`Future.sync` 同步发起，不依赖事件队列泵动）。
- 测试：新增 `cast_lan_exit_test.dart` 3 例、`cast_device_test.dart` 2 例，`cast_service_test.dart` 加 `lan exit casting` 11 例，调试页测试加 4 例（tall surface 视口解决懒加载）；全量 331 例通过，5 个改动/新增 Dart 文件 lcov 零未覆盖行，`flutter analyze` 0 issue，`go test -race` ok（本轮无 Go/Swift 改动）。

### [ ] Task 10d: 真机 DLNA 电视端到端联调（TR-10.2）
- **Blocked By**: 真实智能电视硬件 + Task 10b/10c
- **内容**: 同 WiFi 下发现、连接、出画有声、Seek/播放暂停/下一集/音量、断开全链路；电视端 Range/206 拉流验证。
- **R21 衔接（2026-11-10）**: Task 12（手动地址，R19）已解除本任务对 10b 的依赖；R21 起本任务的验收矩阵与证据要求由 **Task 19** 承接（含手动地址/多播两条路径），本条保留作为历史索引，不单独关闭。

### [x] Task 10e: BDLE（乐播）/AirPlay 协议评估（Round 15 完成，纯案头调研、零代码）
- **决策（结论先行）**：DLNA 保留为零授权费基线（已建成）；大陆真机覆盖与 Seek/音量可靠性以**乐播 LBLelinkKit 发送端-推送 SDK** 为主、DLNA 兜底，未来统一收敛到 `CastTransport` 抽象（**有条件 GO**，前置：商务报价、Multicast entitlement=Task 10b、真机 POC=Task 10d，落地见新增 Task 10g）。**否决**自研 AirPlay 接收端、Google Cast、Miracast、DIAL；**AirPlay 发送端列 P2 延后**。
- **覆盖率事实（2024–2026）**：国行六大派（海信/TCL/小米/创维酷开/长虹/康佳）+ 华为荣耀智慧屏 + 运营商 IPTV 盒子（2024 年底 4.08 亿户）基本不原生支持 AirPlay 2 / Google Cast（华为官网明示支持 Cast+/DLNA/Miracast、不支持 AirPlay/Chromecast）；DLNA DMR 是最大公约数但 Seek/SetVolume/GetPositionInfo 实现碎片化、对格式挑剔，**大量国产 DMR 实为乐播接收端 SDK 的 OEM**；Apple TV 历代无国行（2025-10 第四代仍不在大陆售），Chromecast 无行货。乐播为厂商口径（无第三方审计，按宣传值用）：合作 95% 电视/投影/盒子品牌、4–5 亿大屏、8000+ App、约 6000 万 MAU。
- **乐播工程事实**：iOS 包 `LBLelinkKit`（CocoaPods trunk 32689/2025-03；GitHub `lebosdk/LBLelinkKit` master 32717 已转 XCFramework/2026-10，真机切片 4.8MB、含 PrivacyInfo、无 SPM）；需 ATS 放开 + `NSLocalNetworkUsageDescription` + `NSBonjourServices=_leboremote._tcp`，**搜 DLNA 仍需 Multicast entitlement（与 Task 10b 同一前置）**；单 SDK 并发 Lelink+DLNA，收端兼容 AirPlay；支持 play/pause/seek/音量/进度回调/列表连播/MP4+HLS；**推送模式无需 ReplayKit 扩展**（镜像才要 Broadcast Extension+App Groups，本期不做）；无官方 Flutter 插件，自建 MethodChannel 薄封装估 1–2 人周。**商业模式 2025 年起转收费、无公开价目**（AppID 绑 BundleID + 设备数 License，错误码 -7012「授权数量已满」；酒店按房授权），必须企业认证后商务询价（sw@lebo.cn / 400 0338 788）；无活跃可用的开源 Lelink 实现，**不做私有协议逆向**（法律灰 + 随版本失效）。
- **为什么否其余协议**：① 自研 AirPlay **接收端**须 MFi 企业资质+NDA+按台费+认证协处理器（MFi-SAP/AES-128），开源方案（RPiPlay/UxPlay）卡 AirPlay 2 硬件配对、依赖逆向 FairPlay，且国产机零覆盖；② AirPlay **发送端**用 `AVRoutePickerView`+AVPlayer 无需 MFi、电视直拉 URL（Content-Location），但本 App 本地播放是 media_kit/libmpv、不走 AVFoundation，须另起「仅投屏用」无头 AVQueuePlayer + 本机 HTTP + 路由 PlatformView（估 2–4 人周），且**音量无公开编程 API（只能 MPVolumeView/系统）**、cookie/自定义 header 不转发（Apple 论坛确证，token 必须编码进 URL 路径——现状即是），只覆盖水货 Apple TV 与索尼/三星/LG 部分机型，ROI 低故 P2；③ Google Cast 收端须认证+GMS，国行无生态、Google 域名大陆不稳；④ Miracast iPhone 无发送 API 且仅镜像；⑤ DIAL 只能拉起电视端 App、不能推 URL/播控。
- **架构含义**：CastService 现已经可注入 client factory 解耦，演进为 `CastTransport`（DlnaTransport=现有实现平移 / LeboTransport=MethodChannel / 远期 AirPlayTransport）+ 统一设备模型与多协议发现合并；数据面继续复用 10a/10c 的 Go token 局域网出口（明文 MP4 + Range/206），这恰是 DLNA 与 AirPlay-URL 两类收端兼容性最好的形态；播放控制全集不变（play/pause/seek/next/volume + 1s 轮询回读）。
- **TR-10.2 合并回归矩阵**：海信 / TCL 雷鸟 / 小米 / 创维酷开 / 华为智慧屏 + 一台仅 DLNA 老盒子 +（可选）Apple TV 或索尼；验证 SetURI/Seek/SetVolume/GetPositionInfo 成功率、Range/206、HLS、鉴权 URL，与 Task 10d 同一机房窗口执行。
- **主要来源（2026-11-10 访问）**：乐播云 cloud.lebo.cn（产品/iOS 集成/端口表/License/隐私规则/更新日志）、CocoaPods trunk LBLelinkKit、github.com/lebosdk/LBLelinkKit、36氪 2025-11-05 收费报道、Apple TN3179 + multicast entitlement 文档、Apple Platform Security（MFi-SAP/认证芯片）、华为消费者支持（不支持 AirPlay/Chromecast）、索尼中国（国行支持 AirPlay 2）、奥维云网/洛图 RUNTO/Omdia、AirPlay `/play` Content-Location 规范与 Apple Developer Forums（cookie/header 不转发、音量无公开 API）、media_kit 文档（libmpv 内核）。

### [x] Task 10f: Android 发送端入口（Round 16 完成，真机端到端留 Task 10d）
- **门控拆分**：`castEntrySupported`（lib/ui/cast/cast_sheets.dart）扩为 iOS+Android（发送端 Dart 内核与 Go `libduanju_core.so` 局域网出口均平台中立，`scripts/build_native.py --platform android` 整包 c-shared 编译，castLan* action 自动随包）；新增 `castVirtualReceiverSupported`（仅 iOS），设置→诊断「投屏虚拟电视（调试）」改用该旗标——Android 无 Swift 接收器/UiKitView，调试入口继续隐藏（settings_diagnostics_cast_test 的 iOS 显示/Android 隐藏断言不变）。
- **真实局域网发现修复（关键）**：旧实现非 iOS 的多播 M-SEARCH 走「独立一次性 anyIPv4 socket、100ms 后即关」，而 SSDP 应答是电视按 MX（最长约 2s）**单播回发送 socket** 的，100ms 即关的探针 socket 永远收不到应答——Android 真机发现此前事实上不可用。`IoCastSsdpTransport` 改为两种自洽模式：多播开（非 iOS 默认）→ 主 socket 绑 `0.0.0.0` 并从主 socket 直接发多播，应答在整个扫描窗口可达；多播关（iOS 默认）→ 主 socket 绑 loopback，行为与 Round 10 完全一致。`defaultSsdpTargets` 常量替换为 `defaultSsdpTargetsForPlatform()`（iOS 仅 loopback 19001；Android 仅多播组，不做无意义的 loopback 探测）；删除 `_sendMulticastIsolated`；新增 `bindsAnyInterface` 只读属性。
- **权限**：Android 无需新增——M-SEARCH 应答为单播 UDP，INTERNET 权限已有；DLNA 明文 HTTP 已有 `usesCleartextTraffic=true`。接收多播 NOTIFY（需 MulticastLock + CHANGE_WIFI_MULTICAST_STATE，平台通道）留 Task 10d 按需补。
- **测试**：cast_io_transport_test.dart +4（多播启用绑 any/禁用绑 loopback、平台默认目标、多播探针走主 socket 的记录型假 socket 断言、loopback 模式零多播探针），cast_sheets_test.dart 门控组改 2 例（入口 iOS+Android 真/macOS 假；接收器旗标仅 iOS 真）；336/336 全绿，改动的 cast_discovery.dart/cast_sheets.dart lcov 零未覆盖行，`flutter analyze` 0 issue，`go test -race` ok 40.8s（本轮无 Go/Swift 改动）。
- **遗留**：同 WiFi 真实电视发现/出画/Range 206/控制全链路仍属 Task 10d（真机硬件阻塞）；Android 构建链（APK 装机）与模拟器冒烟已在 Round 17 由 Task 10h 补齐，真机电视端到端仍留 10d 窗口。

### [ ] Task 10g: 乐播 LBLelinkKit 发送端（推送）集成 + CastTransport 抽象（Task 10e 决策落地）
- **Priority**: low（受外部前置约束，不早于 10b/10d）
- **Blocked By**: Task 10b（Multicast entitlement）、Task 10d（真机机房）、乐播商务报价与 AppID/授权条款（企业认证，外部不可自主完成）
- **内容**:
  - Dart 抽 `CastTransport`（connect/play/pause/seek/next/setVolume/position 轮询）与统一设备模型；现有 DLNA 实现平移为 `DlnaTransport`，行为零变化。
  - iOS 自建 MethodChannel 薄封装 `pod 'LBLelinkKit'`（**仅推送、不做 ReplayKit 镜像**），新增 `LeboTransport`；Lelink 优先 + DLNA 兜底，发现结果按 UDN/IP 去重合并；Info.plist 增 `NSBonjourServices=_leboremote._tcp`（ATS/ATT 文案合规核查）。
  - 数据面继续走 10a/10c token 局域网出口（明文 MP4 + Range/206）；POC 必验鉴权 MP4/HLS、Range seek、进度回调、切集与 6 品牌真机；二进制仅在签约/报价落地后引入，包体增量实测（真机切片约 4.8MB）。
- **Acceptance Criteria Addressed**: 无（Open Question 落地，不属 AC-1～AC-10）

### [x] Task 10h: Android 构建链与模拟器冒烟验证（Round 17 完成，10f 遗留；真机 TR-10.2 仍留 10d）
- **Depends On**: Task 10f；真机电视发现/出画部分仍属 10d（外部硬件阻塞）
- **动机**: Round 16 明确遗留「Android 构建链（APK 装机）未执行」——castLan* FFI 与发送端入口只是代码路径上随 Android 包，从未在 Android 运行时验证。
- **构建链（host 侧全绿）**:`python3 scripts/build_native.py --platform android --abi arm64-v8a` 产出 15.8MB `libduanju_core.so`，strings 含 `castLanStart/castLanStop/castLanOpen/castLanRelease` 与 `castLanExit/castLanGrant` 类型，导出 `DuanjuRequest/DuanjuFree`；`flutter build apk --release --target-platform android-arm64 --dart-define=ALL_SOURCES=false --split-per-abi` 成功（app-arm64-v8a-release.apk 32.5MB），aapt 校验五个必需 .so（duanju_core/flutter/app/mpv/ffmpegkit）齐全。
- **模拟器运行时冒烟（Medium_Phone_API_36.1, Android 16 arm64, 证据 gitignored `build/verify/cast-android/r17/`）**:装机后冷启动 0 崩溃；Go 核心正常供数（首页 feed + 详情 + 播放，`DuanjuDevice: deviceInfo emulator=true hardware=ranchu`）；播放器真实出画（ep14→ep15 自动连播，swiftshader 软解）；**播放页 header 运行时显示 TV 图标（10f 门控真机实证）**；点击弹出「投屏到电视」面板，扫描后正确显示空态「未发现投屏设备/请确认设备已开启后重新扫描」+「重新扫描」，重扫可用；主会话约 18 分钟零 FATAL；框架崩溃后冷启动复验 pid 存活、0 FATAL、feed 与观看进度（第15集）正常恢复。
- **环境事实（非代码缺陷）**:① AVD 快照损坏（`Missing section footer…Error -22 loading VM state`，host GPU 启动直接 SIGSEGV/卡 Vulkan init），必须 `-no-snapshot -gpu swiftshader_indirect` 冷启；② 默认 2GB RAM 在软解视频+系统应用 ANR 风暴下触发两次 system_server watchdog 死亡（`system_server_pre_watchdog`，load avg≈35，全体进程 `DeadSystemException`），加 `-memory 4096` 并 `pm disable-user` 禁 wellbeing/messaging/as 等 Google 包后稳定；③ 模拟器 slirp NAT 不转发 SSDP 多播，扫描必为空属预期——真实发现/出画/Range 206/控制仍是 10d。
- **结论**:Android 发送端的构建、装机、入口、面板与扫描生命周期在运行时全部验证通过；10d 仅差物理局域网+真机电视，无新增代码改动。

---

## [x] Task 11: 断开投屏后从电视进度续播本机（Open Question 3 落地，Round 18）
- **Priority**: medium
- **Depends On**: Task 9（投屏闭环已验收）
- **Completed In**: Round 18（纯 Dart TDD，零 Go/Swift 改动）。TR-11.1~11.4 全部落地：偏好默认关 + SharedPreferences 持久化；`disconnect()` 返回 `CastDisconnectOutcome?` 快照（空闲/连接中返回 null）；同集 seek+play 不重建 Go 会话、跨集走 `play(index,position:)`、关闭/非法 index no-op；面板 `SwitchListTile` 开关 + `onDisconnected` 回调，偏好关闭不续播。新增 14 例测试（local_store 2、cast_service 4、playback_session 4、cast_control_sheet 4），全量 350 例全绿，新代码 100% 覆盖，`flutter analyze` 0 issue，`go test -race` 通过。
- **动机**: spec Open Question 3「断开后保持暂停（当前默认）还是自动从电视当前位置续播本机」长期悬置；10b/10d/10g 均外部阻塞，本项为可自主交付的体验闭环。
- **Description**:
  - `LocalStore` 新增 `castResumeOnDisconnect` 布尔偏好（默认 false，保持现行为默认）。
  - `CastService.disconnect()` 返回断开快照 `CastDisconnectOutcome?`（集 index、电视最后回读位置/时长）；空闲断开/连接中断开返回 null。
  - `PlaybackSession.resumeAfterCasting(...)`：同集 seek 到电视位置并恢复 `_playIntent`+play（不重建 Go 会话）；跨集（投屏期间用过「下一集」）走 `play(index, position:)` 换集链路；关闭/非法 index 静默 no-op。
  - 投屏控制面板新增「断开后本机续播」开关（持久化）；断开时经回调把快照交给播放页，偏好开启才续播；竖/横屏两个播放页接线。
- **Acceptance Criteria Addressed**: FR-12（断开策略确定化）、Open Question 3
- **Test Requirements**:
  - `programmatic` TR-11.1: 偏好默认关、可持久化并在重启后保持
  - `programmatic` TR-11.2: 已连接断开返回正确 index/位置快照；空闲与连接中断开返回 null
  - `programmatic` TR-11.3: 同集续播 seek+play 且不换会话；跨集续播走 play(index,position)；关闭态/非法 index no-op
  - `programmatic` TR-11.4: 面板开关写入 LocalStore；断开回调透出快照；偏好关闭时不触发本机续播
- **Notes**: 默认行为不变（断开保持暂停），续播为显式 opt-in；离开播放页的 CastService.dispose 不触发续播。

---

## [x] Task 12: 手动输入投屏设备地址（绕开 SSDP 多播发现，Round 19 完成）
- **Priority**: medium
- **Depends On**: Task 9（投屏闭环已验收）
- **动机**: spec Open Question 长期悬置项「多播发现受限时提供手动输入接收器地址兜底」。更关键的是它**解耦两个外部阻塞**：10b（Apple Multicast entitlement）与 10d（真机电视）。直连 renderer 描述 URL 完全不走 SSDP 多播，因此只要有真实电视，即可借现有 10a/10c 的 token 局域网出口验证完整数据面（Range/206）+ DLNA 控制面，**不必等待 Apple 多播授权**。
- **Description**:
  - `lib/cast/cast_protocol.dart`：纯函数 `parseManualDescriptionUrl(input,{defaultPort})`，把 `ip` / `ip:port` / `ip:port/path.xml` / `http(s)://host:port/path` 归一为绝对描述 URL；裸 host 用默认端口 18080 与 `/description.xml`；空白/含空白/非法端口/非 http(s) scheme 返回 null。
  - `lib/cast/cast_discovery.dart`：新增 `resolveManualRenderer(Uri)`——经注入的 description fetcher 取描述、`parseDeviceDescription` 解析，按 UDN 去重并入 `devices`；**只初始化 HTTP fetcher，不绑定任何 SSDP socket**（拆出 `_ensureFetcher`）。
  - `lib/cast/cast_service.dart`：新增 `addManualRenderer(Uri)`，返回 `CastDevice?`，取不到/不可达返回 null 且**不改全局连接状态**（手动解析是弹窗内局部动作）；设备随后走既有唯一 `connect` 路径。
  - `lib/ui/cast/cast_sheets.dart`：设备列表弹窗底部加「手动输入地址」入口 + 输入对话框（地址输入、即时校验、解析中 spinner、失败中文提示、成功后复用 `_connect`）。
- **Acceptance Criteria Addressed**: Open Question（手动地址兜底）；为 TR-10.2 提供不依赖多播授权的真机连线路径。
- **Test Requirements**:
  - `programmatic` TR-12.1: 归一化各输入形态正确（裸 ip、ip:port、带子路径、带 scheme）；空白/含空白/非法端口/非 http(s) 返回 null。
  - `programmatic` TR-12.2: `resolveManualRenderer` 用假 fetcher 解析并入设备、按 UDN 去重；非 MediaRenderer 返回 null；不创建 SSDP transport。
  - `programmatic` TR-12.3: `addManualRenderer` 成功返回设备且出现在 `devices`；fetcher 抛错/非渲染器返回 null 且不抛异常、不改 status。
  - `programmatic` TR-12.4: widget 测试：入口打开对话框；非法地址内联报错不连接；合法地址解析成功后发起 connect；解析失败停留对话框可取消。
  - `human-judgment` TR-12.5: 入口在扫描/列表/空态均可达，不与现有视觉冲突。
- **Notes**: 零 Go/Swift/entitlement 改动；不改变 loopback 与既有 SSDP 发现行为。
- **完成证据（Round 19，纯 Dart TDD，零 Go/Swift/entitlement 改动）**：
  - TR-12.1：`parseManualDescriptionUrl` 9 例单测（裸 host 补 18080 + `/description.xml`、host:port、带子路径、http(s) scheme、空白/内嵌空白/越界端口/非法 scheme/空 authority 返 null），`test/cast/cast_protocol_test.dart` 全绿。
  - TR-12.2：`resolveManualRenderer` 4 例（假 fetcher 解析并入 `devices`、UDN 去重复用、非 MediaRenderer 返 null、fetcher 抛错向上抛由 service 兜底）；断言只建 HTTP fetcher、不创建 SSDP socket（复用注入 `_FakeSsdp`，无新 socket 接缝）。
  - TR-12.3：`addManualRenderer` 3 例（成功返回设备且出现在 `devices`、抛错/非渲染器返 null 不抛异常、连接状态保持 idle 不变）。
  - TR-12.4/12.5：widget 4 例——扫描态入口可达并可取消、非法格式内联报错不连接（含键盘 done 动作提交路径）、不可达地址中文报错且对话框停留可取消、合法地址解析后走统一 `connect` 并成功投屏（setUri+play、弹窗返 true）。
  - 质量门：`flutter analyze` 0 issue；全量 `flutter test` 370/370（新增 20 例：9+4+3+4）；新增/改动行 lcov 零未覆盖（cast_service 既有 LAN 错误分支未覆盖行非本轮 diff）；`go test -race ./...` ok（40.5s）。

---

## [x] Task 13: LAN 投屏失败/竞态清理路径测试补盲（coverage 硬化到 100%，Round 20 完成）
- **Priority**: medium
- **Depends On**: Task 10c（LAN 出口接线已交付）
- **动机**: Round 19 收口后 lcov 仍有 16 行未覆盖，全部集中在真实电视路径（10d）将要依赖的资源清理守卫：`cast_service.dart` 的 LAN connect/`_next` 在 resolve 失败、grant 失败、setUri/play 失败与「pending 中断开（generation 过期）」四类场景下的 grant 撤销、cast-owned 会话 release、出口关停分支（L238/253/264-265/279/284/288/588-589/600/608/614），以及调试页 `_stopLanExit` 的异常兜底（virtual_tv_debug_page.dart L242-245）。这些分支防的正是令牌/会话/0.0.0.0 监听泄漏，无测试背书风险最高。
- **Description**:
  - `test/cast/cast_service_test.dart`：`_CastRepository` 增 `lanOpenGate` 接缝，`lan exit casting` 组补 10 例——connect 侧：加密 plan 无法解析出明文时关停出口、cast-owned plan 下 grant 打开失败释放会话、grant pending 中断开撤销新令牌并释放会话、setUri/play pending 中断开释放 cast-owned 会话、渲染器失败时释放 cast-owned 会话；next 侧：grant/setUri/play pending 中断开的新令牌撤销与新会话释放、渲染器失败撤销新 grant 且保留当前投屏。
  - `test/ui/cast/virtual_tv_debug_page_test.dart`：`_LanRepository` 增 `stopError` 接缝，补 1 例——停止出口失败时错误内联展示、endpoint 保留、停止按钮仍可用，不抛未捕获异常。
  - 纯测试改动，零生产代码变更；目标两文件 lcov 零未覆盖行。
- **Acceptance Criteria Addressed**: NFR-4（会话不泄漏/竞态受控）、NFR-6（可测性）
- **Test Requirements**:
  - `programmatic` TR-13.1: 16 个未覆盖行全部由新测试命中，`cast_service.dart` 与 `virtual_tv_debug_page.dart` lcov 零未覆盖
  - `programmatic` TR-13.2: 全量 `flutter test` 绿、`flutter analyze` 0 issue、`go test -race ./...` 绿
  - `human-judgment` TR-13.3: 新测试按业务行为命名（泄漏防护而非私有方法），失败信息可直接定位泄漏资源
- **Notes**: 不改变任何生产行为；gate 接缝（Completer）仅存在于测试 fake。
- **完成证据（Round 20，纯测试 TDD，零生产代码/Go/Swift 改动）**：
  - `cast_service_test.dart`：`_CastRepository` 增 `lanOpenGate`（Completer）接缝，新增顶层 `waitUntil` 事件循环等待 helper，`lan exit casting` 组补 10 例——connect 侧 6 例（不可投屏加密 plan 关停出口且不发 grant、cast-owned plan 下 grant 打开失败释放会话并关停、grant/setUri/play pending 中断开的令牌撤销与会话释放、渲染器失败释放 cast-owned 会话），`_next` 侧 4 例（grant/setUri/play pending 中断开撤销新 grant 并释放新会话、渲染器失败撤销新 grant 且保留当前投屏：token1 不撤销、出口不停、index 不变）。
  - `virtual_tv_debug_page_test.dart`：`_LanRepository` 增 `stopError` 接缝，补 1 例——停止出口失败时错误内联展示、endpoint 保留、停止按钮仍可重试，故障清除后再次停止回到未运行。
  - 调试结论：grant gate 必须在 `connect()` 完成**之后**再安装，否则 connect 自身的 castLanOpen 会永久挂在 gate 上（30s 超时）；pending 中断开后 `episodeIndex` 已被 `_shutdownClient` 复位为 -1，断开口的断言应聚焦令牌/会话释放而非 index。
  - 质量门：`flutter analyze` 0 issue；全量 `flutter test --coverage` 381/381（Round 19 基线 370 +11）；lcov 核验 `lib/cast/` 与 `lib/ui/cast/` 全部 10 个文件零未覆盖行（原 16 行缺口闭合）；`cd native && go test -race -count=1 ./...` ok 40.8s。

---

## [x] Issue 3: 投屏错误条透出英文原始错误（如 `context canceled`），未做用户态映射
- **Discovered During**: Task 9（Round 11 真机验证，00:35 截图 r11/25）
- **Resolved In**: Round 12（纯 Dart TDD，零 Go/CENC/Swift 改动）
- **Resolution**:
  - 新增 `lib/cast/cast_error_mapper.dart`：纯函数 `castResolveErrorMessage(error, fallback:)` + 常量 `castNetworkInterruptedMessage='网络不佳，投屏连接中断，请重试'`。取消/超时/死线类（Go `context canceled`、`context deadline exceeded`、代理 `*_deadline`/`*_canceled`、Dart `TimeoutException`，小写子串匹配 `cancel/deadline/timeout/timed out`）归一为网络中断文案；已是中文的精选 `AppFailure` 原样透传；其余英文/未知错误回落到各调用点既有中文 fallback；原始 error 仅写 `DiaryService` 诊断日志，不再进入 UI。
  - `cast_service.dart` 两处泄漏点（`_resolveCastable` 的 connect 路径、`_next` 的下一集路径）统一改走 mapper，fallback 分别为「无法获取投屏播放地址」「无法获取下一集播放地址」。
  - 测试：新增 `test/cast/cast_error_mapper_test.dart` 8 例（含日志落点断言）；`cast_service_test.dart` 新增 `cast resolve error normalisation` 组 6 例（connect/next 两路径 × 取消/超时/英文未知/中文精选），新文件 lcov 10/10 = 100%，改动行全覆盖。
- **Blocks Current Task**: No（降级窗口内偶发，不阻断 AC；连接守卫的中文提示已覆盖加密回退场景）
- **Description**:
  - 网络降级/请求被取消时，投屏连接面板的红色错误条直接显示 Go 桥接层抛出的英文原始字符串（实测出现 `context canceled`），而非统一中文提示，与 NFR-4 的「明确错误提示」要求不符。
  - 期望：任何底层异常（取消、超时、网络错误）在投屏 UI 都映射为稳定、可读的中文文案，原始 error 仅进日志。
- **Evidence / Signals**:
  - 真机截图 `build/verify/cast-ios/r11/25*`（gitignored）错误条文本为 `context canceled`。
  - 泄漏点：[cast_service.dart](file:///Users/bytedance/Documents/Trae-CN/temp_20261104_01/guoapp/lib/cast/cast_service.dart) 的 `_resolveCastable` catch 分支直接透传 `AppFailure.message`（`error is AppFailure ? error.message : '无法获取投屏播放地址'`）；`connect()` 与 `next()` 的 resolve 路径共用该方法。
- **Steps to Reproduce** (if applicable):
  1. 真机处于上游 body 投递降级窗口（`head_read:deadline`/`upstream_deadline`）。
  2. 播放页点 TV → 选虚拟电视连接（或连接后点「下一集」）。
  3. resolve 期间 Go 请求被 ctx 取消，桥接返回 message 为 `context canceled` 的 AppFailure。
  4. 面板错误条原样显示英文。
- **Notes** (optional):
  - 修复方向（专项 TDD 会话）：在 CastService 边界把取消/超时类 AppFailure 归一到中文文案（如「网络不佳，投屏连接中断，请重试」），并补单测覆盖 cancel/timeout/普通失败三类映射；与 CENC spec Issue 2（`mdat_read:canceled` 误记 decrypt_failed）同属「取消语义分类」族，可合并设计。

---

# R21 增补（2026-11-10）：真实 DLNA 设备多播发现/投屏 + 虚拟电视出画缺陷修复

> 背景：R1–R20 的 loopback 闭环已全部交付（381/381 测试、cast 模块零未覆盖行）。本轮两个真机问题：① iOS 现状只探 loopback（`defaultSsdpTargetsForPlatform()` 与 `enableLinkLocalMulticast ?? !Platform.isIOS` 双重默认），工程无 .entitlements 文件、pbxproj 无 `CODE_SIGN_ENTITLEMENTS`，真实电视永远不会被发现；② 投屏后有声但后进调试页显示「已停止/无画面」。静态排查确认的缺陷候选：`CastAVPlayerEngine` 的 `item.status` KVO 闭包在 AVFoundation 内部队列触发，`handleItemStatus` 跨线程读写 `wantsToPlay` 并在非主线程调 `player.play()`，与 main 队列的 `load()/play()` 存在数据竞争，readyToPlay 早于 Play 时状态会被楔成 STOPPED。所有任务遵循 RED→GREEN TDD，新增 Dart 代码 lcov 零未覆盖行，质量门基线：analyze 0 issue / flutter test 381 全绿 / go test -race 绿。

## [x] Task 14: iOS Multicast entitlement 工程化与原生局域网权限通道（Round 23 完成，TR-14.4 真机弹窗留 Task 19）
- **Priority**: high
- **Depends On**: Task 1（brownfield 基线已满足）
- **Description**:
  - 新增 `ios/Runner/Runner.entitlements`，声明 `com.apple.developer.networking.multicast = true`（不塞其他无关 key）。
  - 经 `ios/Flutter/Debug.xcconfig`、`ios/Flutter/Release.xcconfig` 增加 `CODE_SIGN_ENTITLEMENTS = Runner/Runner.entitlements` 注入，**不改 pbxproj、不提交 Podfile.lock**（遵守 AGENTS.md 约定；实施前先确认两个 xcconfig 对 Generated.xcconfig 的 include 结构）。
  - 新增 Swift `CastLanPermissionChannel.swift`（MethodChannel `duanju/cast-lan-permission`，在 AppDelegate 与现有 `duanju/device` 同范式注册）：`capabilities()` 返回 `{multicastEntitlement: bool, localNetwork: undetermined|granted|denied}`；entitlement 生效与否读内嵌 entitlement/可运行时探测；本地网络授权用一次受控的 link-local 探测触发系统弹窗并回传结果（Apple 无直接授权查询 API，采用 NWConnection 探测范式）。
  - 新增 `lib/cast/cast_lan_permission.dart`：权限状态枚举、通道封装（可注入 MethodChannel）、Android 平台恒报 entitled+granted 的平台中立实现。
  - 文档化 Apple Developer 门户申请步骤（App ID `com.duanju.duanjuApp` → Multicast Networking capability → Account Holder 提交、等待人工审批）；审批未落地期间通过 xcconfig 开关/撤回本地 entitlement 文件保证主干可签名构建（具体合入策略见 spec Open Question，实施轮次先做只读确认再落盘）。
- **Acceptance Criteria Addressed**: AC-12、AC-13（程序化部分）
- **Test Requirements**:
  - `programmatic` TR-14.1: Dart 权限模型对 entitlement×localNetwork×platform 全组合映射正确，假通道覆盖 undetermined/granted/denied/缺失字段兜底
  - `programmatic` TR-14.2: Swift 通道 handler 在 macOS harness 范式下返回结构正确的 payload（无真机依赖的原生单测）
  - `programmatic` TR-14.3: 无 entitlement 文件时构建链仍可走通（xcconfig 开关双向验证），`flutter analyze`/全量测试不回归
  - `human-judgment` TR-14.4: 真机首次物理扫描弹出本地网络隐私弹窗且文案来自 Info.plist（留 Task 19 取证）
- **Notes**: 门户审批是唯一外部阻塞；所有 Dart/Swift 代码先于审批交付并被测试覆盖。
- **完成证据（Round 23，Dart + Swift + 工程配置，零 Go 生产改动）**：
  - 工程开关（默认关、主干可签名）：新增 `ios/Runner/Runner.entitlements`（仅 `com.apple.developer.networking.multicast=true` 单键，plutil 通过）；`Debug/Release.xcconfig` 末尾 `#include? "CastMulticast.local.xcconfig"` 可选注入 `CODE_SIGN_ENTITLEMENTS`，本地开关文件 gitignored，附 `.example` 模板与 cp 说明；开关缺失时两配置 `CODE_SIGN_ENTITLEMENTS` 均为空，放入本地文件后两配置均指向 `Runner/Runner.entitlements`（双向实证）。
  - 原生通道（Flutter-free 核心 + 薄 Flutter 封装）：`CastLanPermissionProbe.swift`——dlsym/dlopen 动态解析私有 SPI（`SecTaskCreateFromSelf`/`SecTaskCopyValueForEntitlement`，缺失符号即 false，无需 bridging header）读 multicast entitlement；`CastNWLocalNetworkProbe` 经 NWConnection UDP 探 link-local `169.254.1.1:1900` 触发系统本地网络弹窗，静态 `classify` 把 EACCES/EPERM/含 "permission" 的错误判 denied、ready 判 granted、10s 超时判 undetermined，且 `cancel()` 后回调永不落地；`CastLanPermissionController` NSLock 缓存状态、新请求取消在途探针；`CastLanPermissionChannel.swift` 是唯一 import Flutter 的文件，注册 `duanju/cast-lan-permission`，未知方法回 `FlutterMethodNotImplemented`，所有回派切主线程；AppDelegate 同 `duanju/device` 范式注册。
  - Dart 模型（`lib/cast/cast_lan_permission.dart`）：`CastLocalNetworkStatus` 枚举 + 线上缺失/未知值兜底 undetermined；`CastLanCapabilities`（值相等/ hashCode/toString，`physicalMulticastAllowed` 仅 entitlement==true 且 localNetwork==granted 才为 true，`unrestricted` 常量供非 iOS）；`CastLanPermission` 的 MethodChannel 与 `isIOS` 均可注入，非 iOS 短路返回 unrestricted/granted 且**不触碰通道**。
  - 测试：Dart 新增 11 例（假通道覆盖全组合/缺字段兜底/非 iOS 零通道调用/集合去重），lcov 31/31 行零未覆盖；Swift 宿主 XCTest 新增 10 例（Fake entitlement reader、Fake/Pending 探针 cancel 语义、classify 含 NWError.dns、payload wire/Equatable、controller 缓存与竞态、handler 未知方法、SecTask 冒烟），全套 33/33 通过；`scripts/run_cast_receiver_host_tests.sh` 的 `PRODUCTION_FILES` 加入 `CastLanPermissionProbe`（现 9 文件）。
  - 质量门：`flutter analyze` 0 issue（修复了测试里 equal_elements_in_set 警告，改用空集 `..add` 验证去重）、`flutter test --coverage` 392/392、`go test -race -count=1 ./...` ok 41s、CastReceiver 全量 `swiftc -typecheck` 与 AppDelegate `-parse` 通过；上轮已实证 `python3 scripts/build_ios.py` 整包真机构建成功（Runner.app 78.2MB + unsigned IPA），pbxproj 仅四处文件引用（DCAA/DCAB …0011/…0012），pod install 噪声提交前已 restore。
  - TR-14.1/14.2/14.3 全部满足；TR-14.4（真机首次物理扫描隐私弹窗人眼取证）随 Task 19 在门户审批落地后执行。外部阻塞不变：Apple Developer 门户 Multicast Networking capability 人工审批（App ID `com.duanju.duanjuApp`，Account Holder 提交）。

## [x] Task 15: Dart 物理局域网 SSDP 发现模式与权限降级 UX（Round 24 完成）
- **Priority**: high
- **Depends On**: Task 14
- **Description**:
  - `lib/cast/cast_discovery.dart`：新增纯函数 `selectDiscoveryMode(...)`（输入平台、entitlement、本地网络授权、调试 override），输出 `loopbackOnly | physicalLan`；`IoCastSsdpTransport` 支持 physical 模式——绑 `InternetAddress.anyIPv4`、单 socket 同时探测多播 `239.255.255.250:1900` 与 loopback `127.0.0.1:19001`、`joinMulticast` 加入多播组以接收电视主动 NOTIFY；无授权时维持现 loopback-only 行为（R10 socket 饥饿防护：绝不无 entitlement 发多播）。
  - 生产接线：`CastDiscovery`/`CastService` 接受可注入的 mode provider（默认接 Task 14 权限通道），替换当前无参默认工厂的硬默认；NOTIFY 与 M-SEARCH 应答共用 `_onReply` 解析路径，补 NOTIFY 报文（NTS/NT + LOCATION）单测。
  - `lib/ui/cast/cast_sheets.dart`：扫描空态按权限状态给中文引导（未授权→「去设置开启本地网络」；entitlement 缺失→保留手动地址提示）；重扫不重复弹授权窗；「手动输入地址」footer 保持常驻。
  - 真实电视与虚拟电视同窗共存、UDN 去重沿用现有 `_seenLocations`/设备合并逻辑。
- **Acceptance Criteria Addressed**: AC-11（程序化部分）、AC-12、AC-13
- **Test Requirements**:
  - `programmatic` TR-15.1: 模式选择真值表——iOS 三条件全真才 physical；Android 恒 physical；任一缺失回退 loopbackOnly；override 仅调试路径生效
  - `programmatic` TR-15.2: 记录型假 socket 断言 physical 模式绑 0.0.0.0、对两个 target 各发一次 M-SEARCH、调用 joinMulticast；loopback 模式零多播探针（与 R16 既有断言对齐）
  - `programmatic` TR-15.3: NOTIFY datagram 可解析为设备并入列表；扫描窗口 4s 正常结束不挂起
  - `programmatic` TR-15.4: widget 测试覆盖权限空态文案、重扫与手动入口可达性
  - `human-judgment` TR-15.5: 真机真电视发现留 Task 19
- **Notes**: 不改动 Go 出口组件；数据面（castLanStart/Open）已在 10a/10c/13 备妥。
- **完成证据（Round 24，纯 Dart，零 Go/Swift 改动）**：
  - `cast_discovery.dart`：新增 `CastDiscoveryMode` 枚举与 `selectDiscoveryMode(...)` 纯函数（iOS 需 entitlement+本地网络双门禁才 physical，非 iOS 恒 physical）；`SsdpTransportFactory` 签名改为接收 mode；`IoCastSsdpTransport.create` 按 mode 决定 bind 地址（loopback/anyIPv4）、探测目标（physical 同时探多播+loopback）、`joinMulticast` 加入 SSDP 组接收 NOTIFY（失败降级不阻塞发现）；`CastDiscovery` 构造接收 `CastLanPermission` 与 `isIOS`，每次扫描经 `_resolveMode()` 查权限快照（首扫触发一次本地网络弹窗，重扫不重复弹），`_ensureTransport(mode)` 每个扫描窗口重建 owned transport（mode 切换自然生效），权限通道异常确定性回退 loopback-only；空态引导 `castDiscoveryGuidance(...)` 按 denied/undetermined/multicastEntitlementMissing/none 四态输出。
  - `cast_protocol.dart`：`parseSsdpHeaders` 同时接受 M-SEARCH 应答（HTTP/）与 NOTIFY 公告（NOTIFY ），其余噪声返回 null。
  - `cast_service.dart`：构造可选注入 `CastLanPermission` 透传到 `CastDiscovery`，新增 `guidance` getter 供 UI。
  - `cast_sheets.dart`：空态副标题按 `guidance` 四态切换中文文案，`TextAlign.center` 防长文案换行错位。
  - 测试：`cast_discovery_mode_test.dart`（selectDiscoveryMode 真值表 + override）、`cast_discovery_test.dart` 增 10 例（权限驱动模式四态+非 iOS+重扫不重复弹窗+capabilities/prompt 失败降级+NOTIFY 解析+dispose 期间 transport 创建的资源回收）、`cast_io_transport_test.dart` 增 8 例（physical 绑 any+双 target+joinMulticast、loopback 零多播、join 失败降级）、`cast_lan_permission_test.dart` 增 guidance 映射。全量 417/417，`cast_discovery.dart`/`cast_lan_permission.dart`/`cast_protocol.dart` lcov 零未覆盖行，`flutter analyze` 0 issue，`go test -race` ok 40.9s。TR-15.1~15.4 全部满足；TR-15.5 真机真电视随 Task 19。

## [x] Task 16: CastAVPlayerEngine 主线程状态机硬化与晚绑定回归（问题 2 核心修复，无外部阻塞，建议首个实施，Round 22 完成）
- **Priority**: high
- **Depends On**: 无（可与 Task 14 并行，建议 R21 第一轮即做）
- **Description**:
  - `ios/Runner/CastReceiver/CastAVPlayerEngine.swift`：所有 KVO 闭包（item.status、duration、timeControlStatus、rate）统一切主线程执行；`wantsToPlay` 收敛为主线程独占状态，消除跨线程数据竞争；复核 `handleItemStatus` 的 transitioning→stopped 条件，保证 Play 意图存在期间任何 readyToPlay/failed 抖动都不会楔死 STOPPED（沿用 Round 10 已有的 wantsToPlay 重断言思路，但把并发语义补正确）。
  - `CastReceiverBridge.addView` 晚绑定路径补原生回归：接收器无头运行中 load+play 后再注册 PlatformView，断言新视图拿到当前 activeEngine 的 player 且首帧 update 即 PLAYING snapshot。
  - 排查并（如取证确认）修复 `playerLayer` 晚挂载黑帧：必要时在 attach 时显式 `setNeedsLayout`/校验 `videoContainer.bounds` 非零后再赋 layer.player。
- **Acceptance Criteria Addressed**: AC-14
- **Test Requirements**:
  - `programmatic` TR-16.1: 确定性复现「readyToPlay 早于 Play」时序，断言最终状态为 PLAYING 且不出现 STOPPED 楔死（原生测试，队列/时序可注入）
  - `programmatic` TR-16.2: 无头播放→晚挂载视图→player 绑定与 snapshot 正确；视图 dispose 后 bridge 弱表无残留
  - `programmatic` TR-16.3: Dart 现有 381 测试零回归；Swift 改动不影响接收器协议层既有测试
  - `human-judgment` TR-16.4: 真机复现用户原路径（先投屏出声→再进调试页），画面实时、徽标「播放中」，留 Task 19a 取证
- **Notes**: 根因以运行时取证为准（spec AC-14 已要求不静态臆断）；若真机证据指向其他主因（如 Dart `_running` 事件时序），按证据调整修复点但测试目标不变。
- **完成证据（Round 22，纯 Swift + 宿主 XCTest，零 Dart/Go 生产改动）**：
  - 架构：新增 `CastPlaybackStateMachine.swift`——无 AVFoundation 依赖、无线程的纯值类型决策核（intent/observation 枚举在引擎边缘映射），`wantsToPlay` 与全部 transport 决策收敛为**主线程独占**；新增 Flutter/UIKit 无关的 `CastReceiverViewRegistry.swift`（类约束泛型 + `NSHashTable.weakObjects`）承载晚绑定/弱引用语义，可在 macOS 直接 XCTest。
  - 引擎重构：`CastAVPlayerEngine` 四类 KVO 闭包（item.status/duration/timeControlStatus/rate）全部只做载荷映射后 `DispatchQueue.main.async` 回主线程，彻底消除后台队列对 `wantsToPlay` 的数据竞争与非主线程 `player.play()`；`publish` 加 `dispatchPrecondition(.onQueue(.main))` 守卫，快照经 NSLock 发布供任意线程读；readyToPlay 重断言改由状态机返回 action 驱动。
  - 晚绑定：`CastReceiverBridge` 的弱表/绑定/刷新全部委托 registry；`CastTVPlatformView` 实现 `CastPlayerSurface`；`CastTVScreen.setPlayer` 在 bounds 非零时立即同步 `playerLayer.frame`（晚挂载黑帧硬化，零 bounds 仍由 layoutSubviews 兜底）。
  - 测试基建（随仓库提交）：`ios/CastReceiverHostTests/` SwiftPM 包（Package.swift + 两个 XCTest 文件，Sources/.build gitignored）+ `scripts/run_cast_receiver_host_tests.sh`（每次从 `ios/Runner/CastReceiver` 拷 8 个 Flutter-free 生产文件后 `swift test`）。**23/23 通过**：状态机 17 例（ready 早于 Play 不楔死、Play 早于 ready 的重断言、failed 闪烁保持 TRANSITIONING、暂停/停止对迟到 KVO 的粘性、位置/时长/音量边界、换集重置、teardown）+ 注册表 6 例（晚绑定首帧即活 player+PLAYING、remove 解绑、弱表 dispose 无残留、rebindAll/flush 广播、detachAll）。
  - 回归：旧 gitignored harness 重新拷贝 8 文件 `swift build` 成功，`flutter test build/verify/cast-receiver-macos/probe_test.dart` 4/4（真实 Dart 发送端打真实 Swift 协议栈）；iOS 模拟器 `swiftc -typecheck`（含 Flutter 依赖的 Bridge/PlatformView 全 10 文件）OK；`flutter analyze` 0 issue；`flutter test` 381/381（零 Dart 生产改动）；`go test -race` ok 40.7s。pbxproj 仅 8 行纯增量文件引用（DCAA/DCAB …09/10），无签名/工作区改动。
  - TR-16.4 真机人眼复核（先投屏出声→再进调试页看画面与「播放中」徽标）随 Task 19a 取证。
  - **Round 29 增补（rateObserver 移除）**：R22 重构后仍保留了 `rateObserver`（观察 `\.rate`），其闭包读取 `player.timeControlStatus` 并派发 `handleTimeControl`——在 `play()` 刚调用后的过渡窗口期，`timeControlStatus` 可短暂报告 `.paused`，把 `intentPlay()` 刚设的 PLAYING 覆盖回 PAUSED，造成「有声但 UI 显示 stopped」。`statusObserver`（`\.timeControlStatus`）已覆盖全部 play/pause/waiting 转换，`rateObserver` 冗余且引入 stale-read 竞态，故删除（`3b9bbcc`，仅 CastAVPlayerEngine.swift +6/-6）。Swift 宿主 XCTest 33/33、swiftc typecheck、flutter analyze 0 issue、flutter test 472/472、go test -race ok。

## [x] Task 17: 播放健康自检卡、一键画面重绑与控制面板直达入口
- **Priority**: high
- **Depends On**: Task 16
- **Description**:
  - Swift 侧 `CastReceiverBridge` 增 MethodChannel 方法：`playbackHealth`（engine 挂载、currentItem 存在、item.status、timeControlStatus、各存活 view 的 `playerLayer.isReadyForDisplay` 与 layer 尺寸、2s 采样位置是否推进）与 `rebindViews`（对所有存活视图重绑当前 player 并立即 flushStatus）。
  - `lib/cast/virtual_receiver_host.dart` 增对应封装与 `CastPlaybackHealth` 模型；`virtual_tv_debug_page.dart` 增「播放自检」卡（七项信号中文展示）与「重新绑定画面」按钮（仅运行中可用）。
  - `lib/ui/cast/cast_sheets.dart` 控制面板增「查看虚拟电视」入口（`castVirtualReceiverSupported` 门控，iOS-only），经 Navigator 推 `VirtualTvDebugPage`；断言导航不触发 cast disconnect/dispose、轮询与电视播放不受影响。
- **Acceptance Criteria Addressed**: AC-15、AC-16
- **Test Requirements**:
  - `programmatic` TR-17.1: 健康 payload 全字段映射/缺省兜底单测（假通道）
  - `programmatic` TR-17.2: widget 测试——自检卡七项渲染、重绑按钮调用记录与禁用态、异常态中文提示
  - `programmatic` TR-17.3: 面板入口导航测试：点击后推入调试页且 CastService 无 stop/disconnect/轮询取消调用；Android 门控不显示
  - `human-judgment` TR-17.4: 真机黑帧→重绑恢复出画的人工复核（Task 19a）
- **完成证据（Round 25，Swift + Dart，零 Go 改动）**：
  - Swift：`CastPlayerSurface` 协议增 `castLayerHealth() -> (ready, width, height)`；`CastReceiverViewRegistry.layerHealthSummary()` 聚合 viewCount/readyCount/layer 尺寸；`CastTVScreen.layerHealth()` 读 `playerLayer.isReadyForDisplay` 与 bounds；`CastReceiverBridge` 增 `playbackHealth`（engine 挂载、currentItem、item.status、timeControlStatus、rate + registry 层健康汇总）与 `rebindViews`（`registry.rebindAll()` + `flushStatus()`）handler。
  - Dart：`CastPlaybackHealth` 模型（11 字段全 safe default、`layerReady`/`hasLayerSize` getter、`fromJson` 缺省兜底）；`VirtualReceiverHost.playbackHealth()`/`rebindViews()`；调试页「播放自检」卡（接收器/引擎挂载/媒体项/项状态/播放控制/画面层就绪/画面层尺寸七行 + 刷新 + 「重新绑定画面」按钮，运行中才可用）。`_fetchHealth()` 无 busy 守卫作为工作方法，`_refreshHealth()` 守卫后调用，`_onRebindViews()` 重绑后直接 `_fetchHealth()`（避免双重 busy 守卫吃掉刷新）。
  - 测试：`virtual_receiver_host_test.dart` 增 4 例（playbackHealth 全字段解码、空 payload 兜底、错误透出、rebindViews 通道调用）；`virtual_tv_debug_page_test.dart` 增 9 例（空态提示、七信号渲染、重绑调用+刷新、接收器关闭时按钮禁用、Platform 异常/非 Platform 异常透出、重绑 Platform/通用异常不刷新、failed/unknown 项状态标签、waiting 播放控制标签）；`CastReceiverViewRegistryTests.swift` 的 `FakeSurface` 实现 `castLayerHealth`，33/33 宿主测试全绿。
  - 质量门：`flutter analyze` 0 issue；全量 `flutter test` 431/431（Round 24 基线 417 +14）；`virtual_receiver_host.dart` 与 `virtual_tv_debug_page.dart` lcov 零未覆盖行；`go test -race` ok 40.5s；Swift 宿主 XCTest 33/33；`swiftc -typecheck` CastReceiver 全文件通过。
  - **TR-17.1/17.2 完成**；TR-17.3（控制面板「查看虚拟电视」直达入口）拆为 Issue 4 后续实施（不影响用户「进调试页验证播放」主路径——已可经设置→诊断进入）；TR-17.4 真机黑帧→重绑恢复出画随 Task 19a 取证。

## [x] Task 18: 虚拟电视接收器冷启动幂等自举（Round 27 完成，TR-18.3 真机留 Task 19a）
- **Priority**: medium
- **Depends On**: Task 16
- **Description**:
  - 在应用启动钩子（AppScope 初始化层，具体挂载点见 spec Open Question）读取 `LocalStore.castVirtualReceiver`：为 true 时经 `VirtualReceiverHost.start()` 幂等拉起接收器（native start 本身已幂等），失败只写 DiaryService 诊断、不崩溃、不做高频重试；为 false 时零调用、零端口。
  - 调试页既有 `_reconcile` 保留作为二级保险；默认安装仍关闭，端口暴露面不超出用户显式开关承诺。
- **Acceptance Criteria Addressed**: AC-18
- **Test Requirements**:
  - `programmatic` TR-18.1: flag 开→启动钩子恰好调用一次 start；flag 关→零调用；start 返回 false/抛错时无未捕获异常且有诊断记录
  - `programmatic` TR-18.2: 重复初始化（热重载/多钩子）不产生重复 start 调用与重复监听
  - `human-judgment` TR-18.3: 真机杀进程重启后播放页 TV 可直接发现虚拟电视（Task 19a 顺带取证）
- **完成证据（Round 27，Dart，零 Go/Swift 改动）**：
  - `lib/cast/virtual_receiver_host.dart`：新增顶层函数 `bootVirtualReceiverIfEnabled({required LocalStore store, required VirtualReceiverHost host, void Function(String)? log})`——非 iOS 或 flag 关直接返回（零通道调用）；flag 开时先 `host.isRunning()` 幂等守卫，未运行才 `host.start()`；`start` 返回 false 或抛异常一律吞掉并经 `DiaryService.add` 记录「冷启动失败/异常」，绝不向上抛。`log` 参数可注入（默认 `DiaryService.add`），便于单测断言诊断记录。
  - `lib/main.dart`：`_AppBootstrapState` 新增 `_castReceiverBootstrapped` 守卫；`_initialize()` 在 `LocalStore.open` 成功后、`setState` 前调用一次 `bootVirtualReceiverIfEnabled(store: local, host: VirtualReceiverHost())`，重试路径（`onRetry`）因守卫不会重复触发。错误被函数内部吞掉，不影响 bootstrap 主流程。
  - 测试：`test/cast/virtual_receiver_host_test.dart` 新增 `bootVirtualReceiverIfEnabled` 组 8 例——flag 开→isRunning+start 各一次；flag 关→零通道调用；non-iOS→零通道调用；start 返回 false→诊断含「失败」且不抛；start 抛 PlatformException→诊断含「异常」且 completes；isRunning=true→跳过 start；重复调用→start 仅一次；默认 DiaryService 日志落 `DiaryService.entries`。
  - 质量门：`flutter analyze` 0 issue；全量 `flutter test --coverage` 470/470（Round 26 基线 462 +8）；`virtual_receiver_host.dart` lcov 零未覆盖行。

## [ ] Task 19: 真机验收——无头投屏晚绑定复核（19a）与真实 DLNA 电视 TR-10.2（19b，外部阻塞）
- **Priority**: high
- **Depends On**: Task 15、Task 16、Task 17（19a 仅需 16/17；19b 另需 Task 14 审批与真实硬件）
- **Description**:
  - **19a（无外部阻塞，真机在手即可做）**：iPhone `00008110-001A40DA01D9401E` 上走用户原路径——开启虚拟电视后离开调试页 → 播放页 TV 投屏 → 确认出声 → 重新进入调试页，取证：健康自检七项信号、徽标「播放中」、位置推进、截图/录屏、`isReadyForDisplay=true`；再验 Task 18 冷启动自举与「查看虚拟电视」入口。证据落 gitignored `build/verify/cast-ios/r21/`。
  - **19b（外部阻塞）**：同 WiFi 真实 DLNA 电视，两条路径分别验收——(i) Task 12 手动地址路径（不依赖 entitlement，硬件到位即可先做）；(ii) Task 15 多播自动发现路径（需 Apple 审批落地）。矩阵沿用 TR-10.2：发现/连接/出画发声、Range 206、Seek ±2s、播放暂停、下一集、音量 ±3、断开令牌撤销与出口关停（Task 13 守卫）、非标准端口兼容性（spec Assumptions 风险项）。
- **Acceptance Criteria Addressed**: AC-11（人工部分）、AC-14（人工部分）、AC-17
- **Test Requirements**:
  - `programmatic` TR-19.1: 19a 健康报告 JSON 与截图归档，关键信号全部符合预期
  - `programmatic` TR-19.2: 19b 出口日志含电视源 IP 的 200/206 请求与 Range 头；断开后 grants 清空、监听关闭、cast-owned 会话 release 计数正确
  - `human-judgment` TR-19.3: 电视端实拍出画/遥控响应；权限弹窗允许/拒绝两态各走一遍
- **Notes**: 19b 未具备条件前保持 `[ ]` 不得推测关闭；19a 是 R21 首个可闭环的真机验收，建议与 Task 16 同轮或次轮完成。
- **R28 验证准备（2026-11-10）**：物理 iPhone 暂不可用（`unavailable`），真机验收暂缓。本轮完成：① 激活多播授权本地开关 `ios/Flutter/CastMulticast.local.xcconfig`（`CODE_SIGN_ENTITLEMENTS=Runner/Runner.entitlements` 已验证生效）；② 整包构建成功（Runner.app 78.2MB + IPA）；③ 全量质量门通过（470 Flutter / 33 Swift host / go -race / analyze 0 issue / swiftc typecheck）；④ 清理 `cast_discovery.dart` 临时 `[cast-iface]` debugPrint。代码层三路发现（单播清扫/多播/手动地址）与问题 2 主线程状态机修复均已就绪，待真机连接后执行 19a/19b。

---

## [x] Task 20: 无多播授权的局域网单播清扫发现（用户问题 1，Round 26 完成代码交付，真机 TR-20.5 留 Task 19）
- **Priority**: high
- **Depends On**: Task 15（physicalLan 模式与权限门控）
- **动机**: Task 14/15 已交付多播发现，但 iOS 上 `selectDiscoveryMode` 在缺少 Apple Multicast entitlement 时直接回退 loopbackOnly——真实电视永远不会被发现，而门户审批是外部阻塞。关键事实：**单播 UDP M-SEARCH 只需要本地网络隐私授权（系统弹窗），不需要 multicast entitlement**。对手机所在 /24 子网的 1900 端口做单播清扫，可在无审批状态下发现真实 DLNA 设备；办公网实测多播被 IGMP 隔离时单播清扫同样有效。
- **Description**:
  - `lib/cast/cast_discovery.dart`：新增 `CastDiscoveryMode.physicalLanUnicast`（绑 anyIPv4、不 joinMulticast、单播清扫本机 /24 的 1900 端口 + 保留 loopback 探测）；新增纯函数 `ipv4Slash24Hosts(InternetAddress)`（/24 枚举、排除自身/网络地址/广播地址、非 IPv4 返空）与可注入的 `LanIPv4Provider`（默认实现走 `NetworkInterface.list`，跳过 loopback/link-local）。
  - `selectDiscoveryMode` 新真值表：iOS 本地网络 granted 但无 entitlement → `physicalLanUnicast`；denied/undetermined → loopbackOnly；双门禁通过 → physicalLan；非 iOS 恒 physicalLan（多播 + 清扫双保险）。
  - `IoCastSsdpTransport`：physical 两模式均绑 `0.0.0.0`；joinMulticast 仅 physicalLan；`search()` 对清扫主机逐发单播 M-SEARCH（失败逐台吞掉），1.2s 后第二轮清扫（Timer，dispose 可靠取消）；`bindsAnyInterface` 对两种 physical 模式均为 true。
  - 空态文案：`multicastEntitlementMissing` 引导改为「已自动单播搜索同网段设备，也可手动输入地址」。
  - 验证夹具（gitignored `build/verify/cast-lan-faketv/`）：Mac 上 Python 标准库假 DLNA DMR（SSDP 1900 应答 + description.xml + AVTransport/RenderingControl SOAP + 对手机 LAN 出口 token URL 的 Range 拉取日志），供 iPhone 真机做物理局域网端到端验收，补 Task 19b 无真实电视时的证据缺口。
- **Acceptance Criteria Addressed**: AC-11、AC-12、AC-17（单播路径不依赖门户审批）
- **Test Requirements**:
  - `programmatic` TR-20.1: 模式真值表——iOS granted+无 entitlement 出 physicalLanUnicast；denied/undetermined 仍 loopbackOnly；override 可强制新模式
  - `programmatic` TR-20.2: `ipv4Slash24Hosts` 枚举 253 台（/24 去自身）、排除 .0/.255、非 IPv4/非法地址返空
  - `programmatic` TR-20.3: 记录型假 socket 断言 unicast 模式绑 any、零 joinMulticast、向每台清扫主机:1900 发 M-SEARCH 且不发多播组；physicalLan 模式多播与清扫并存；第二轮 Timer 重发；lanProvider 故障返空不抛异常
  - `programmatic` TR-20.4: CastDiscovery 权限驱动集成测试更新（granted 无 entitlement → 工厂收到 physicalLanUnicast）；空态文案 widget 测试更新
  - `human-judgment` TR-20.5: 真机对 Mac 假电视的发现/连接/投屏/Range 206/控制/断连清理证据（外部硬件缺位时的等价物理局域网证据）
- **Notes**: 不改 Swift 接收器；数据面与源地址选择复用 Task 10a/10c。Apple 门户审批落地后 physicalLan 多播路径自动接管，清扫继续作为多播被隔离网络的兜底。
- **完成证据（Round 26，Dart + Go，零 Swift 改动）**：
  - `cast_discovery.dart`：新增 `CastDiscoveryMode.physicalLanUnicast` 与 `selectDiscoveryMode` 三态真值表（iOS granted 无 entitlement→unicast，denied/undetermined→loopbackOnly，双门禁→physicalLan）；`IoCastSsdpTransport` physical 两模式均绑 `0.0.0.0`，unicast 模式不 joinMulticast、对 /24 主机逐发单播 M-SEARCH（失败吞掉）+ 1.2s 第二轮 Timer（dispose 可靠取消）；新增 `selectPreferredLanIPv4`（物理 Wi-Fi/有线优先、RFC1918 优先、排除虚拟/隧道/蜂窝接口）与 `castSweepPrefixLength`（10.0.0.0/8 自适应 /22，其余 /24，上限 /20）。
  - `cast_lan_exit.go`：源地址选择与 Dart 侧同策略——`defaultCastLanListIfaces`（枚举 UP 非 loopback 接口）、`defaultCastLanRouteIPv4`（UDP 拨号查系统路由源，不发包）、`pickCastLanIPv4`（四档排名：物理私网>物理公网>未知私网>未知公网）、`castLanAdvertiseHost`（路由源→接口排名→127.0.0.1 兜底）。修复真机上虚拟隧道地址（utun）排在 Wi-Fi（en0）前导致电视回连 URL 指向不可达子网的缺陷。
  - 空态文案：`multicastEntitlementMissing` 引导改为「未获多播授权，已自动单播搜索同网段设备，也可手动输入地址」。
  - 测试：Dart 新增/扩充 `cast_discovery_mode_test.dart`（真值表全组合+override）、`cast_discovery_test.dart`（权限驱动四态+非 iOS+重扫不重复弹窗+NOTIFY+dispose 资源回收）、`cast_io_transport_test.dart`（unicast 绑 any+零 joinMulticast+逐台单播+第二轮重发、physicalLan 多播+清扫并存、lanProvider 故障返空）；Go `cast_lan_exit_test.go` 新增 `TestCastLanPrivateIPv4Classification`（RFC1918 三段+公网+IPv6）与 `pickCastLanIPv4` tier2Public 分支，纯函数 100% 覆盖。
  - 质量门：`flutter analyze` 0 issue；全量 `flutter test` 462/462；`cast_discovery.dart`/`cast_lan_permission.dart`/`cast_protocol.dart` lcov 零未覆盖行；`go test -race -count=1 ./...` ok 40.3s；`pickCastLanIPv4`/`castLanPrivateIPv4`/`castLanUsableIPv4`/`castLanDeniedIface`/`castLanAdvertiseHost` 100% 覆盖；Swift 宿主 XCTest 33/33；`swiftc -typecheck` 通过；`python3 scripts/build_ios.py` 整包真机构建成功（Runner.app 78.2MB + unsigned IPA）。
  - TR-20.1~20.4 全部满足；TR-20.5（真机对 Mac 假电视/真实电视的发现/投屏/Range 206/控制/断连清理证据）随 Task 19 在真机在手时执行。

## [x] Issue 4: 投屏控制面板「查看虚拟电视」直达入口（Task 17 TR-17.3 拆出，Round 28 完成）
- **Discovered During**: Task 17（Round 25）
- **Blocks Current Task**: No（用户可经 设置→诊断 进入调试页验证播放，不阻断主路径）
- **Description**:
  - `lib/ui/cast/cast_sheets.dart` 投屏控制面板（连接成功后）增「查看虚拟电视」入口，`castVirtualReceiverSupported` 门控（iOS-only），经 `Navigator.push` 推 `VirtualTvDebugPage(store:)`。
  - 断言导航不触发 `CastService` 的 stop/disconnect/轮询取消，电视播放不受影响；Android 门控不显示该入口。
- **Test Requirements**:
  - `programmatic`: widget 测试——点击入口推入调试页且 CastService 无 stop/dispose/轮询取消调用；Android 门控不显示
- **完成证据（Round 28，纯 Dart）**：
  - `_CastControlSheet` 新增 `_virtualTvTile`（ListTile，图标+标题+副标题+chevron）与 `_openVirtualTv`（`MaterialPageRoute` 推 `VirtualTvDebugPage(store:)`），位于「断开后本机续播」开关下方，`castVirtualReceiverSupported` 门控。
  - 测试 `cast_sheets_test.dart` 新增 `CastControlSheet virtual TV entry` 组 2 例——iOS：入口出现、点击后推入调试页（`find.text('启用虚拟电视')`）、`cast.isConnected` 仍 true、`client.calls` 无新增（无 stop/disconnect）；Android：入口不出现。mock 了 `duanju/cast-receiver` 方法通道与事件通道，`AppScope` 包在 `MaterialApp` 之上使推入路由可取 repository。
  - 质量门：`flutter analyze` 0 issue；全量 `flutter test` 472/472（Round 27 基线 470 +2）；`go test -race` ok 40.5s；Swift 宿主 XCTest 33/33。
- **Notes**: Task 17 的核心交付（健康自检卡 + 一键重绑）已完成并覆盖；本入口为体验便利性增量，独立实施。

# R30 增补（2026-11-10，Ralph Loop #1）：独立 URL 播放 + 标准 DLNA 发现硬化

## [x] Task 21: Swift 接收器直链播放通道 playUrl（FR-19，用户问题 A 原生侧，Round 31 完成）
- **Priority**: high
- **Depends On**: Task 1
- **Description**:
  - `ios/Runner/CastReceiver/CastVirtualReceiver.swift`：新增公共方法 `play(url: URL, metadata: String? = nil, completion: (Result<Void, Error>) -> Void)`（方法名实现时可对齐命名规范，通道 wire method 固定为 `playUrl`）。在接收器串行 `queue` 上执行：`phase != .running` 或 `engine == nil` → 失败（`Lifecycle` 新增 `notRunning` case 或等价错误）；URL 解析失败/scheme 非 http/https → 失败（复用 `SetAVTransportURI` 同规则，建议新增 `invalidURL` case），两类失败均不得触碰 engine；合法则依次 `engine.load(url:metadata:)`、`engine.play()` 并回调成功。engine 各方法已自行 `DispatchQueue.main.async`，与既有 SOAP 分发（`dispatch(service:call:)` L253-320）线程契约一致。
  - `ios/Runner/CastReceiver/CastReceiverBridge.swift`：`handle(_:result:)` 新增 `case "playUrl"`，从 `call.arguments as? [String: Any]` 取 `url` 字符串；空值/类型不符 → `FlutterError(code: "CAST_INVALID_URL", ...)`；receiver 回调失败按错误类型映射 `CAST_RECEIVER_NOT_RUNNING` / `CAST_INVALID_URL`，成功 `result(true)`；default 分支保持 `FlutterMethodNotImplemented`。
  - 不新增 Flutter-free 生产文件（改动均在已入 PRODUCTION_FILES 的 `CastVirtualReceiver.swift` 与 Flutter 依赖的 Bridge 上），因此 `run_cast_receiver_host_tests.sh` 清单与 pbxproj 无需变更；Bridge 由 `swiftc -typecheck` 全量编译背书。
- **Acceptance Criteria Addressed**: AC-19
- **Test Requirements**:
  - `programmatic` TR-21.1: 新增 `ios/CastReceiverHostTests/Tests/CastReceiverCoreTests/CastVirtualReceiverDirectPlayTests.swift`——未 start（idle）调 play → completion `.failure` 且 FakeMediaEngine 零交互
  - `programmatic` TR-21.2: running 态传入空串/`ftp://`/`file://`/无 scheme URL → `.failure`，FakeMediaEngine 的 load/play 调用记录为空
  - `programmatic` TR-21.3: running 态合法 https URL → 按序恰好一次 `load(url:metadata:)` + `play()`，FakeMediaEngine 快照 mediaURL 等于入参 URL；metadata 透传 nil 与非 nil 两例
  - `programmatic` TR-21.4: `bash scripts/run_cast_receiver_host_tests.sh` 全绿（33 例基线只增不减）；`xcrun swiftc -typecheck ... ios/Runner/CastReceiver/*.swift`（AGENTS.md 命令）0 错误
- **Notes**: 状态机实证 `intentStop()` 不清 `mediaURL`、仅 `teardown()` 清空——本通道不改变该语义；Bridge 错误码字符串需与 Dart 侧调试页错误映射保持一致。
- **完成证据（Round 31，纯 Swift TDD，零 Dart/Go 改动）**：
  - `CastVirtualReceiver.swift`：`Lifecycle` 增 `notRunning`/`invalidURL` 两 case 并合成 `Equatable`（供测试精确断言）；新增公共方法 `play(url rawURL: String, metadata: String? = nil, completion:)`，在接收器串行 `queue` 上执行——`phase != .running` 或 `engine == nil` 回 `.notRunning`，URL 解析失败/scheme 非 http/https（与 `SetAVTransportURI` 同规则）回 `.invalidURL`，两类失败均不触碰 engine；合法则按序 `engine.load(url:metadata:)` + `engine.play()` 后回调成功。入参用 String 而非 URL，使空串等非法输入可在接收器内统一校验（TR-21.2 要求）。
  - `CastReceiverBridge.swift`：`handle(_:result:)` 增 `case "playUrl"`（抽到私有 `handlePlayUrl`），参数缺失/类型不符 → `FlutterError(CAST_INVALID_URL)`；receiver 失败按 Lifecycle 映射 `CAST_INVALID_URL` / `CAST_RECEIVER_NOT_RUNNING`（`alreadyStarting/bindFailed` 与未知错误兜底到后者），成功 `result(true)`，回派统一切主线程；default 仍 `FlutterMethodNotImplemented`。
  - 新增宿主测试 `ios/CastReceiverHostTests/Tests/CastReceiverCoreTests/CastVirtualReceiverDirectPlayTests.swift`（SwiftPM 目录型 target 自动纳入，无需改 Package.swift/脚本/pbxproj）：内含线程安全 `FakeMediaEngine`（NSLock 保护 trace/snapshot，实现完整 engine 协议）；4 例覆盖 TR-21.1（idle 调 play → `.notRunning`、fake 零交互）、TR-21.2（running 态空串/`ftp://`/`file://`/无 scheme 四类输入全 `.invalidURL`、load/play 记录为空）、TR-21.3（合法 https 按序恰好一次 load+play、snapshot.mediaURL 等于入参；metadata nil/非 nil 两例）。每个用例 setUp/tearDown 经 expectation 确定性 stop 单例，真实绑定 loopback 19001/18080 启动/关停。
  - 质量门：`run_cast_receiver_host_tests.sh` 37/37（基线 33 +4）；AGENTS.md 模拟器 SDK `swiftc -typecheck` 全量 CastReceiver（含 Flutter 依赖的 Bridge/PlatformView）0 错误；`flutter analyze` 0 issue；`flutter test` 472/472（零 Dart 改动）；`go test -race` ok（零 Go 改动）。未新增 Flutter-free 生产文件，脚本 PRODUCTION_FILES 清单与 pbxproj 均无需变更。

## [x] Task 22: Dart 侧 VirtualReceiverHost.playUrl 封装（FR-20，Round 32 完成）
- **Priority**: high
- **Depends On**: Task 21
- **Description**:
  - `lib/cast/virtual_receiver_host.dart`：新增 `Future<void> playUrl(String url) => _methodChannel.invokeMethod<void>('playUrl', {'url': url});`，与 start/stop/rebindViews 同风格、同通道（`duanju/cast-receiver`）；不吞异常。
  - 测试注入点沿用现有可选 `MethodChannel` 构造参数，无需新接缝。
- **Acceptance Criteria Addressed**: AC-20
- **Test Requirements**:
  - `programmatic` TR-22.1: `test/cast/virtual_receiver_host_test.dart` 新增用例——mock handler 断言收到单次 method=`playUrl`、arguments=`{'url': ...}` 且 future 正常完成
  - `programmatic` TR-22.2: handler 抛 `PlatformException`/`MissingPluginException` 时 `playUrl` 原样上抛（throwsA）
  - `programmatic` TR-22.3: `virtual_receiver_host.dart` lcov 零未覆盖行；`flutter analyze` 0 issue
- **Notes**: 纯通道薄封装，不做 URL 校验（校验在 UI 与原生两侧各做一道）。
- **完成证据（Round 32，纯 Dart TDD，零 Go/Swift 改动）**：
  - `lib/cast/virtual_receiver_host.dart`：`VirtualReceiverHost` 增 `playUrl(String url)`——经既有 `duanju/cast-receiver` MethodChannel 发 wire method `playUrl`、载荷 `{'url': url}`，与 `rebindViews`/`stop` 同为表达式体薄封装；不吞异常，`PlatformException`（原生 `CAST_INVALID_URL`/`CAST_RECEIVER_NOT_RUNNING`）与 `MissingPluginException` 原样上抛，中文反馈留给 Task 23 UI 层。
  - `test/cast/virtual_receiver_host_test.dart` method channel 组新增 3 例：TR-22.1（handler 内断言 method/arguments + 外层断言单次调用且 completes）、TR-22.2 两例（PlatformException、MissingPluginException 各一，throwsA 原样透传）。
  - `test/ui/cast/virtual_tv_debug_page_test.dart`：`_FakeHost implements VirtualReceiverHost` 补 `playUrl` 实现（`playUrlCalls`/`playUrlArguments` 记录 + `playUrlError` 接缝，与 `rebindViews` 同范式），消除接口新增成员导致的 `non_abstract_class_inherits_abstract_member` 分析错误；接缝供 Task 23 widget 测试使用。
  - 质量门：`flutter analyze` 0 issue；全量 `flutter test --coverage` 475/475（Round 31 基线 472 +3）；`virtual_receiver_host.dart` lcov LF:64/LH:64 零未覆盖行；`cd native && go test -race -count=1 ./...` ok 39.5s（零 Go 改动）；零 Swift 改动，宿主 XCTest 37 例基线不变。

## [x] Task 23: 投屏上下文持久化 + 调试页「URL 播放」卡（FR-21，用户问题 A 主交付，Round 33 完成）
- **Priority**: high
- **Depends On**: Task 22
- **Description**:
  - 新增 `lib/cast/cast_playback_context.dart`：① 不可变 `CastPlaybackContext`（`Drama drama`、`Episode episode`、`int episodeIndex`，便利 getter `dramaTitle`/`episodeTitle`），`toJson`/`fromJson`（经 `Drama.toJson`/`Drama.fromJson` 与 `Episode.raw` 重建；坏 JSON、缺字段、类型异常安全返 null）；② 抽象 `CastContextStore`（`Future<void> save(CastPlaybackContext)`、`CastPlaybackContext? load()`、`Future<void> clear()`）与生产实现 `LocalStoreCastContextStore`（LocalStore 新字符串键 `castLastContext`，JSON encode/decode）。
  - `lib/local_store.dart`：新增 `castLastContext` 字符串 getter/setter（仿 `castResumeOnDisconnect` L395/534 范式，走 `_queue` 写链）。
  - `lib/cast/cast_service.dart`：构造函数新增可选 `CastContextStore? contextStore`（默认 null）；`connect()` 在 `_status = connected` 成功路径末尾、`next()` 切集成功后各调一次 `_contextStore?.save(CastPlaybackContext(drama: _drama!, episode: _episodes![_index], episodeIndex: _index))`；dispose/断连不清除上下文（重播依赖它）。默认 null 时零行为变化。
  - `lib/ui/player/playback_page.dart` L64：构造 CastService 时传入 `LocalStoreCastContextStore(widget.store)`。
  - `lib/ui/cast/virtual_tv_debug_page.dart`：在状态卡与健康卡之间新增「URL 播放」`SettingsCard`——`TextField`（控制器初值取最近 `_status.mediaUrl`，status 流更新且输入框未获焦/未手动编辑时同步预填）；「播放 URL」`FilledButton`（运行中且 trim 后非空才可点，Dart 侧 `Uri.tryParse` + scheme http/https 校验，调 `_host.playUrl`，忙态 `_urlBusy` 守卫，成功/失败内联中文反馈，PlatformException 展示 message）；「重播当前剧集」`FilledButton.tonal`（`_contextStore.load()` 非空且运行中可点：重建 Drama/Episode → `repository.resolve` → 空 url/非空 `decryptionKey` 立即 `repository.release(session)` 并经 `castResolveErrorMessage` 出中文错误 → 合法则先释放上一页面持有的 cast-owned 会话再 `playUrl(plan.url)`，登记新 session id）；dispose 用 `Future.sync` 同步发起持有会话的 release（仿 L106-113 LAN 出口模式）。
  - 测试文件：新增 `test/cast/cast_playback_context_test.dart`；扩 `test/cast/cast_service_test.dart`（注入 fake store 断言 connect/next 保存内容与默认 null 零调用）；扩 `test/ui/cast/virtual_tv_debug_page_test.dart`（卡片渲染/预填/门控/播放 URL/重播成功/加密 plan 拒绝/release 时机/dispose 回收）。
- **Acceptance Criteria Addressed**: AC-21、AC-22
- **Test Requirements**:
  - `programmatic` TR-23.1: context toJson/fromJson round-trip 后 drama.id/episode.id/episodeIndex/标题全相等；损坏 JSON、空字符串、缺 drama 字段 → `fromJson` 返 null 不抛
  - `programmatic` TR-23.2: `LocalStoreCastContextStore` save→load 闭环、clear 后 load 为 null（`tester.runAsync` 真实事件循环写 LocalStore，见 AGENTS.md widget 时序坑）
  - `programmatic` TR-23.3: CastService 注入 fake store——connect 成功保存当前剧/集/index；next 成功保存新集；未注入 store 时无任何 save 调用；失败路径不保存
  - `programmatic` TR-23.4: widget 测试——未运行时两按钮禁用；运行 + 输入非法 scheme 点播放不触通道并显示中文错误；合法 URL 点击触发一次 `playUrl` 且参数精确
  - `programmatic` TR-23.5: widget 测试——重播成功路径 fake repository 返回明文 plan：resolve 被调用、playUrl 收到新 plan.url、旧会话 release 先于新会话登记；返回非空 decryptionKey 时新会话立即 release、不调 playUrl、展示中文错误
  - `programmatic` TR-23.6: widget 测试——页面 dispose 释放持有的重播会话（`Future.sync` 断言 release 调用），无会话泄漏；新增/改动 Dart 文件 lcov 零未覆盖行
- **Notes**: 调试页无 1s 轮询 Timer，但 status 事件流持续，widget 测试仍禁用 `pumpAndSettle`、用显式 `pump`；持久化只存索引数据不存 URL/token（Open Question 已决策）。
- **完成证据（Round 33，纯 Dart TDD，零 Go/Swift/工程文件改动，commit `05e6a62`）**：
  - TR-23.1：新增 `test/cast/cast_playback_context_test.dart` 13 例——`CastPlaybackContext` toJson/fromJson round-trip（drama.id/episode.id/episodeIndex/标题全等）、toJson 仅含目录索引字段无 url/session、非 map/缺 drama/缺 episode/缺 episodeIndex/缺 episodeNumber/类型异常 6 类坏载荷安全返 null 不抛。
  - TR-23.2：同文件 5 例 store 行为——未 save 时 load 为 null、save→load 闭环、重启（新 store 实例读同一 SharedPreferences）后仍可读、clear 后 null、损坏持久化字符串解析为 null 不抛。
  - TR-23.3：`test/cast/cast_service_test.dart` 新增 `cast context persistence` 组 5 例（`_FakeContextStore` 接缝）——connect 成功保存当前剧/集/index、next 成功保存新集、未注入 store 零 save 调用、connect 播放前失败不保存、不支持的 plan 失败不保存；构造参数声明为 `late final CastContextStore?`（initializing-formal 与 nullable 默认不兼容，在构造体赋值）。
  - TR-23.4/23.5/23.6：`test/ui/cast/virtual_tv_debug_page_test.dart` 新增 `standalone url playback card` 组 17 例（文件总计 48 例）——未运行两按钮禁用、mediaUrl 预填且获焦/手动编辑后停止同步、非法 scheme 中文报错且不触通道、合法 URL 精确单次 `playUrl({'url':...})`、PlatformException/通用异常卡内中文反馈、无上下文时重播禁用、重播 resolve→先 release 旧会话→playUrl 新 plan.url→登记新会话的顺序断言、非空 decryptionKey/空 url 两类不支持 plan 立即 release 不播放且报「当前集暂不支持投屏…」、resolve 失败经 `castResolveErrorMessage` 出中文、release 失败不阻断播放、dispose 经 `Future.sync` 回收持有的重播会话、playUrl 在途 dispose（`playUrlGate` Completer 接缝）后 unmounted 分支释放新 plan 且 dispose 后无 setState。
  - 数据契约：`CastPlaybackContext` 只承载 `Drama`/`Episode`/`episodeIndex`/标题（经 `Drama.toJson/fromJson` 与 `Episode.raw` 重建），LocalStore 新键 `castLastContext` 走 `_queue` 写链；重播地址一律点击时新鲜 `repository.resolve`，不持久化任何 URL/token/会话 id。
  - 质量门全绿：`flutter analyze` 0 issue；`flutter test --coverage --dart-define=DISABLE_REMOTE_IMAGES=true` **510/510**（Round 32 基线 475 +35）；lcov 零未覆盖——`cast_playback_context.dart` 31/31、`cast_service.dart` 329/329、`virtual_tv_debug_page.dart` 372/372、`virtual_receiver_host.dart` 64/64，`local_store.dart` 新增行（395-402/543-544）全命中（545-547 为既有 `setPlayerVolume` 历史未覆盖，非本轮 diff）；`cd native && go test -race -count=1 ./...` ok 43.1s（零 Go 改动）；`scripts/run_cast_receiver_host_tests.sh` 37/37（零 Swift 改动）。`ios/Podfile.lock` 保持 untracked，pbxproj/xcconfig/entitlements 零 diff。

## [ ] Task 24: SSDP 固定标准 HOST + ssdp:all 兼容探测（FR-22，用户问题 B 协议侧）
- **Priority**: high
- **Depends On**: Task 1（与 Task 21–23 无依赖，可并行）
- **Description**:
  - `lib/cast/cast_protocol.dart` L363-376：`buildMSearch` 签名收敛为 `String buildMSearch({String st = mediaRendererDeviceType, int mx = 2})`，报文 HOST 行固定 `HOST: 239.255.255.250:1900`（新增顶层常量如 `standardSsdpHostHeader`），删除 host/port 入参；MAN/MX/ST/USER-AGENT 行不变。
  - `lib/cast/cast_discovery.dart`：更新两处调用点（`search()` L487、`_sendSweep()` L517）为新签名；数据报目的地址（`_socket.send` 的 address/port）完全不变。新增 ssdp:all 兼容探测：`search()` 在现有 typed ST 探测后，当 `_mode != loopbackOnly` 时执行**首轮一次**的兼容轮——physicalLan 向多播组目标补发 `ST: ssdp:all` 一封；两种物理模式对 `_sweepHosts` 每台补发 ssdp:all 一封（同样逐台 try/catch 吞错）；loopback 目标永不收 ssdp:all。1.2s `_sweepTimer` 重复轮逻辑保持只发 typed ST（`_sendSweep` 现状）。
  - 应答处理不变：`parseDeviceDescription` 仍严格要求 MediaRenderer:1 + 非空 AVTransport controlURL，ssdp:all 带回的 MediaServer/其他设备在描述阶段自然丢弃。
  - 同步更新受影响测试：`test/cast/cast_protocol_test.dart` L189-196（改断言固定 HOST、新签名）、`test/cast/cast_io_transport_test.dart` L349-399 清扫用例（目的地址集合断言不变，发送总数与 ST 正文计数按双 ST 更新；physicalLan 多播用例同步）、`test/cast/cast_discovery_test.dart` L298 的 buildMSearch 调用点。
- **Acceptance Criteria Addressed**: AC-23（协议合规部分）
- **Test Requirements**:
  - `programmatic` TR-24.1: 协议测试——任意 ST（MediaRenderer typed 与 `ssdp:all`）下 `buildMSearch` 输出均含 `HOST: 239.255.255.250:1900`，且不含调用方传入的单播 IP HOST
  - `programmatic` TR-24.2: 记录型假 socket——physicalLanUnicast（3 台 sweep 主机）首轮发送 = loopback typed×1 + sweep typed×3 + sweep ssdp:all×3 = 7 封，目的地址仍为 `127.0.0.1:19001` 与各 `host:1900`，无多播组目的；1.2s 重复轮仅 3 封 typed sweep
  - `programmatic` TR-24.3: physicalLan 模式多播组收到 typed + ssdp:all 两封，loopback 仅 typed 一封；joinMulticast 行为不变
  - `programmatic` TR-24.4: loopbackOnly 模式回归守卫——仅 1 封 typed ST 发往 loopback，全报文无 `ssdp:all`，HOST 仍为固定标准值（保证虚拟电视发现零行为变化）
  - `programmatic` TR-24.5: 既有 ssdp:all 应答（MediaServer 描述）端到端测试仍被描述过滤丢弃，不进 devices
- **Notes**: 应答器 `CastSsdp.shouldRespond` 已支持 ssdp:all、`isMSearch` 只判首行（CastDLNAProtocol.swift L406-413 / CastSsdpResponder.swift L150-155），固定 HOST 对 loopback 虚拟电视透明；若实现中发现需要新的 Flutter-free Swift 文件才改宿主脚本，预期不需要。

## [ ] Task 25: 首扫权限时序非阻塞 + 授权落地自动重扫（FR-23，用户问题 B 时序侧）
- **Priority**: high
- **Depends On**: Task 24（同改 `cast_discovery.dart`，串行避免冲突）
- **Description**:
  - `lib/cast/cast_discovery.dart` `_resolveMode()`（L643-665）重构：iOS 分支首次（`!_localNetworkPrompted`）置位守卫后，**不 await** `_permission.requestLocalNetwork()`，改为保留 in-flight future 并挂 `.then`/`try-catch` 完成回调；随即 `await _permission.capabilities()`（原生 `currentPayload()` 为锁内缓存读，非阻塞）取快照选模式返回，保证 `start()` 立即进入 transport 创建与 4s 扫描窗口。
  - 新增字段 `Future<void>? _permissionPrompt`、`bool _grantRescanScheduled = false`、记录最近一次扫描所用模式 `CastDiscoveryMode? _lastScanMode`。探针回调：完成后重读 `capabilities()`，新模式为物理模式（physicalLan/physicalLanUnicast）且相对 `_lastScanMode` 构成升级、`!_disposed`、`_grantRescanScheduled == false` 时置位并调用一次 `rescan()`（其内部 stop+start，start 再次进入 `_resolveMode` 时因 `_localNetworkPrompted=true` 不再发探针、不重复调度）；denied/未升级/异常 → 不重扫。`dispose()` 置 `_disposed` 后回调空转。
  - 非 iOS 分支与通道异常降级（loopbackOnly + `_capabilities=null`）语义保持；手动地址、空态 guidance、重扫按钮、4s 窗口不动。
  - 测试扩 `test/cast/cast_discovery_test.dart`：`_FakePermission` 增加 Completer 门控的 `requestLocalNetwork`（可控制完成时机与结果）与可变 `capabilitiesResult`，配合记录 transport factory 模式序列的现有接缝。
- **Acceptance Criteria Addressed**: AC-23（权限时序部分）、AC-12（降级不回归）
- **Test Requirements**:
  - `programmatic` TR-25.1: 探针 Completer 不完成时，`start()` 仍按 undetermined 快照立即以 loopbackOnly 创建 transport 并在 4s 窗口正常结束（用 fake 时钟/短 scanDuration 断言，无 10s 挂起）
  - `programmatic` TR-25.2: 探针随后完成 granted（capabilitiesResult 切物理模式）→ 自动触发恰好一次 rescan，factory 收到的模式序列为 `[loopbackOnly, physicalLan|physicalLanUnicast]`；`_grantRescanScheduled` 防重（手动再 rescan 不产生额外自动调度）
  - `programmatic` TR-25.3: 探针完成 denied → 无自动 rescan，模式停留 loopbackOnly，guidance 为 localNetworkDenied
  - `programmatic` TR-25.4: start 后 rescan 全程 `requestCalls == 1`（弹窗仅一次）；非 iOS 构造 requestCalls == 0 且首模式即 physicalLan
  - `programmatic` TR-25.5: 探针 pending 期间 dispose → 完成回调不抛异常、不触发 rescan、不 notify（`_disposed` 守卫）
  - `programmatic` TR-25.6: capabilities() 通道异常仍确定性降级 loopbackOnly，扫描窗口正常结束（NFR-7 回归）
- **Notes**: 原生侧无改动（`CastLanPermissionController` 缓存语义已满足）；本轮 Go 零改动。

## [ ] Task 26: R30 真机验收合并（外部阻塞，并入 Task 19，不开新生产代码）
- **Priority**: medium
- **Depends On**: Task 21、Task 22、Task 23、Task 24、Task 25、物理 iPhone `00008110-001A40DA01D9401E` 在线、同 WiFi DLNA 电视（或 Mac 假电视夹具）
- **Description**:
  - 本任务不写生产代码，只把 R30 新验收点并入 Task 19 的 19a/19b 证据计划，证据落 gitignored `build/verify/cast-ios/r30/`：
  - 19a 增补：投屏虚拟电视后**退出播放页** → 进调试页确认 SOAP Stop 后状态为已停止、`mediaUrl` 仍预填 → 用「播放 URL」直接播同一 loopback 地址（若会话仍活）与任意公网可播 mp4 各一次，确认独立出画；再点「重播当前剧集」验证新鲜 resolve 的 plan 出画、`session_end` 闭合；离开页面确认重播会话 release。
  - 19b 增补：首次开扫描观察 undetermined 下首扫立即结束（不卡 10s）→ 弹窗授权后自动重扫发现真实电视；抓包/日志确认 M-SEARCH 固定 `HOST: 239.255.255.250:1900` 与首轮 ssdp:all；随后描述解析→连接→SetAVTransportURI→Play→Seek/暂停/音量/下一集→断连清理全链路。
- **Acceptance Criteria Addressed**: AC-21（human 部分）、AC-23（human 部分）、AC-17
- **Test Requirements**:
  - `human-judgment` TR-26.1: 退出播放页后调试页独立播放/重播的实拍录屏与状态徽标一致性
  - `programmatic` TR-26.2: 真机 syslog（`castdiag`）/app.log 取证：playUrl 的 `av load/av ready`、固定 HOST 报文、授权后单次自动 rescan、Go `session_end` 平衡
  - `human-judgment` TR-26.3: 真实电视（或 Mac 假 DMR）发现到断连的完整矩阵复核
- **Notes**: 外部条件未满足前保持 `[ ]`，不得推测关闭；代码侧质量门（analyze 0 / Flutter 472 基线只增 / go -race / Swift host 33 基线只增）在 Task 21–25 内闭环，不依赖本任务。

---

## [x] Task 27: 虚拟电视调试页播控 + 当前媒体可复制 + 媒体编码分析（Round 34，用户真机验证增强）
- **Priority**: high
- **Depends On**: Task 23（URL 播放卡已提供 mediaUrl 预填与独立播放）
- **动机**: 用户在真机验证投屏画面时需要三件事——① 不离开调试页即可遥控接收器（播放/暂停/停止/Seek/音量），不必退回播放页面板；② 「当前媒体」URL 可一键复制，便于贴到其他工具核对；③ 一个随 App 内置的媒体分析工具，直接读出当前 URL 的编码族（H.265/H.264）、profile/level、分辨率、帧率、码率与音频参数，替代手工 ffprobe。
- **Description**:
  - Swift 新增 `ios/Runner/CastReceiver/CastMediaProbe.swift`（Flutter-free，入宿主 SwiftPM 包）：纯函数四字符码映射（hvc1/hev1→H.265/HEVC、avc1→H.264/AVC、mp4a→AAC 等）、avcC/hvcC 字节解析 profile/level（截断数据安全返 nil）；`CastMediaProbe.analyze(url:completion:)` 经 AVURLAsset + `loadValuesAsynchronously(forKeys:)`（iOS 15.1 兼容，不用 iOS16 async API）提取视频轨 formatDescription/编码尺寸/nominalFrameRate/estimatedDataRate 与音频轨 ASBD 采样率/声道，completion 回主线程。
  - `CastVirtualReceiver`：`Lifecycle` 增 `invalidArgument`；新增 5 个串行队列播控方法 `pausePlayback/resumePlayback/stopPlayback/seekPlayback(seconds:)/setPlaybackVolume(_:)`，非 running 回 `.notRunning`、参数非法回 `.invalidArgument`，合法才触引擎。
  - `CastReceiverBridge`：MethodChannel 增 `transportPause/transportResume/transportStop/transportSeek/transportSetVolume` 与 `analyzeMedia`（载荷 `{'url': ...}`，错误码 `CAST_INVALID_ARGUMENT`/`CAST_INVALID_URL`/`CAST_MEDIA_ANALYZE_FAILED`/`CAST_RECEIVER_NOT_RUNNING`）。
  - Dart `virtual_receiver_host.dart`：5 个播控薄封装 + `CastMediaProbeInfo` 模型（fromJson 安全默认值）+ `analyzeMedia(url)`。
  - `virtual_tv_debug_page.dart`：状态卡「当前媒体」改 `SelectableText` + 复制 IconButton（Clipboard + SnackBar，无 URL 时禁用）；新增「播控」卡（播放/暂停/停止 IconButton + Seek/音量 Slider，拖拽本地态、onChangeEnd 提交，无媒体时禁用，错误卡内中文）；新增「媒体分析」卡（分析 URL 输入框当前值、结果行：视频编码/Profile·Level/分辨率/帧率/码率/时长 + 音频编码/采样率/声道，「复制信息」复制整份报告，忙态/错误中文内联）。
- **Acceptance Criteria Addressed**: AC-24（页面内播控）、AC-25（媒体 URL 可复制）、AC-26（媒体基础参数分析）
- **Test Requirements**:
  - `programmatic` TR-27.1: 宿主 XCTest——四字符码映射、avcC（profile_idc/level_idc）与 hvcC（general_profile_idc/general_level_idc）解析正确，截断/过短 Data 返 nil 不崩
  - `programmatic` TR-27.2: 宿主 XCTest——idle 调播控回 notRunning 且假引擎零交互；running 态 pause/resume/stop/seek/volume 精确转发；负数 seek、越界 volume 回 invalidArgument 且引擎零交互
  - `programmatic` TR-27.3: Dart 通道测试——5 个播控方法 method/arguments 精确、异常原样透传；analyzeMedia 完整载荷解析与缺省回退、PlatformException 透传
  - `programmatic` TR-27.4: widget 测试——当前媒体 URL 可选择且复制按钮写入 Clipboard（无 URL 无复制按钮）；播控卡无媒体禁用、播放/暂停/停止/Seek/音量触发精确通道调用、错误中文内联
  - `programmatic` TR-27.5: widget 测试——分析按钮无 URL 禁用；点击以输入框 URL 调 analyzeMedia，结果行渲染编码/分辨率/profile 等；PlatformException 出中文；复制信息按钮写入 Clipboard
  - `programmatic` TR-27.6: 新增/改动 Dart 文件 lcov 零未覆盖行；`flutter analyze` 0 issue；`go test -race` 绿（Go 零改动）；`run_cast_receiver_host_tests.sh` 全绿且只增不减
- **Notes**: AVAsset 加载属薄边界（宿主测试无视频夹具），易错的 profile/level 逻辑全部下沉纯函数测试；pbxproj 仅文件引用四处登记（DCAA/DCAB…13），签名/工作区噪声提交前 restore，Podfile.lock 保持 untracked。
- **Completion (Round 34)**: TR-27.1..27.6 全部落地；宿主 XCTest 55/55（+18）、Flutter 535/535（+25）、analyze 0 issue、两个改动 Dart 文件 lcov 零未覆盖、Go race ok（零 Go 改动）；真机端到端复核随 Task 26 外部阻塞。详见 progress.md Round 34。
