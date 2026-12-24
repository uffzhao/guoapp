
## Round 1

- Planning artifacts generated and ready for review (spec.md, tasks.md).
- Goal: iPhone 真机「红果鉴」投屏闭环——播放页 TV 按钮 → DLNA 发现设备 → 本机虚拟电视播放 → Seek/播放暂停/下一集/音量面板；接收器以 Swift 重写并以内嵌 PlatformView + 调试入口交付。
- 核心架构决策（含权衡）:
  - 协议选 DLNA/UPnP MediaRenderer：虚拟接收器参考实现即 DLNA，真实电视也广泛兼容；BDLE/AirPlay/DIAL 列后续。
  - 控制面放 Dart（dart:io SSDP+SOAP），不放 Go：现有 FFI 是一次性 JSON 请求/响应、无事件回调通道，设备发现/状态轮询是流式的，Dart 更顺且零新 Go 接口。
  - 数据面本轮零 Go 改动：nativeStreamServer 已在 127.0.0.1 提供 CENC 解密后明文 MP4 且每会话随机 token；接收器与发送端同机同进程，AVPlayer 可直接拉 PlaybackPlan.url。既不动冻结的 CENC 代码，也不把明文暴露到局域网。真实局域网 0.0.0.0+token 出口列 Task 10 后续。
  - 接收器用 Swift 重写（SSDP 19001 + DLNA HTTP 18080 + AVPlayer），不引入 KMP/Kotlin 工具链；经 UiKitView/PlatformView 内嵌进我们的 Flutter 诊断页。
  - loopback 单播 M-SEARCH 自验，避免依赖 iOS Multicast entitlement；多播仅尽力而为并静默降级。
- 关键代码现状（已核实）:
  - PlaybackPlan.url 为 http://127.0.0.1:<port>/<token>/... 明文 MP4（models.dart L277；app_stream.go nativeOpen 生成 24 字节 token，server 仅绑 loopback L89-99）。
  - PlaybackSession 控制 API 完备（play/next/togglePlayback/seekTo/setVolume），但当前 _plan 私有，需暴露只读 getter。
  - TV 按钮挂点：竖屏 portrait_player_page._header() L569-617（FollowIcon 后），横屏 landscape_player_page._fullControls L642-700。
  - 调试入口：settings_sections._diagnostics() L438-449；SwitchTile + LocalStore.getBool/setBool 范式现成。
  - 原生注册：AppDelegate.didInitializeImplicitEngine 已用 registrar 建 duanju/device channel，可照样注册接收器 PlatformView/channel。
  - Info.plist 已有 NSAllowsLocalNetworking，缺 NSLocalNetworkUsageDescription/NSBonjourServices；库内无任何既有 DLNA/投屏代码（core_bridge 里 action=="lan" 为无关历史残留，Go 侧无对应 DLNA 实现）。
- Critical files: lib/cast/cast_service.dart、cast_discovery.dart、cast_dlna_client.dart；lib/ui/cast/cast_sheets.dart；lib/ui/player/portrait_player_page.dart、landscape_player_page.dart；lib/playback_session.dart；ios/Runner/CastReceiver/*.swift + AppDelegate.swift；ios/Runner/Info.plist。
- 开放问题/风险:
  - loopback 自验即本轮验收，真实局域网电视/多协议为后续（见 spec Open Questions / Task 10）。
  - 投屏后本机播放暂停与断开后续播策略、下一集媒体来源（投屏专用 resolve vs 镜像本机）待实施期拍板（spec 默认：暂停不自动续播；next 用独立 resolve）。
  - 同进程 Swift 接收器经 loopback 拉 Go 代理的 Range/206 兼容性需在 Task 3/9 实测确认。
- Files created: .trae/specs/ios-screen-cast/{spec.md,tasks.md,progress.md}（只读规划，无源码改动）。
- Next steps: 待评审通过进入实施阶段；建议用 subagent 三线并行——① Dart DLNA 发送端(Task2/5) ② iOS Swift 接收器(Task3/4) ③ Flutter 入口与面板(Task6/7/8)，Task9 真机统一联调取证。

## Round 2

- 完成 Task 1（环境核验 + 投屏基线配置），进入实施阶段；本轮只做 setup/配置，未写投屏业务代码。
- 工具链核验（TR-1.1 环境部分）：Flutter 3.47.9 / Dart 3.13.7、Go 1.27.0 darwin/arm64、Xcode 27.2 (27B52)；真机 iPhone 14 (iPhone14,7) iOS 27.0.1 UDID 00008110-001A40DA01D9401E connected。
- 基线质量门（TR-1.1）全绿：`flutter analyze` = No issues found (3.6s)；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` = 137/137 通过；`cd native && go test -race ./...` = ok duanjuapp/native/core 40.859s。
- iOS 构建链（TR-1.2）：`build_ios.py --core-only` 产出 ios-arm64/libDuanjuCore.a（18,784,912B，仅 arm64，导出 _DuanjuRequest/_DuanjuFree）；`build_ios.py` Xcode build 25.1s 成功，Runner.app 77.1MB，unsigned IPA dist/ios/hongguojian-1.0.2+102-ios-unsigned.ipa（30,865,911B）。
- Info.plist（TR-1.3）：在 NSAppTransportSecurity 后新增 NSLocalNetworkUsageDescription（中文投屏用途文案）与 NSBonjourServices=[_ssdp._udp]（真实局域网占位）；保留 NSAllowsLocalNetworking=true 与 NSAllowsArbitraryLoads；plutil -lint OK；未加 Multicast entitlement。
- AGENTS.md（TR-1.3）：新增「投屏（DLNA）与本机虚拟电视（spec: ios-screen-cast）」章节，写明 loopback 端口（UDP 19001 / HTTP 18080）、数据面复用 PlaybackPlan.url 且零 Go 改动、隔离重写（禁 vendor BDByteCast / screen_cast_virtual_receiver）、新增目录、接收器生命周期、质量门、iOS 权限与 pbxproj/Podfile.lock 提交约束。
- 目录规划（TR-1.4）：确认现有约定 lib/ui/<feature>/ 与 ios/Runner/*.swift；新增布局 lib/cast（发送端内核）、lib/ui/cast（弹窗/面板/调试页）、ios/Runner/CastReceiver（Swift 接收器+PlatformView），已记入 AGENTS.md；未建空目录（后续任务随文件落地）。
- Files changed: ios/Runner/Info.plist、AGENTS.md（提交）；.trae/specs/ios-screen-cast/{spec,tasks,progress}.md。
- 收尾：`git restore` pod install 产生的 project.pbxproj（+113 行 Pods 集成）与 contents.xcworkspacedata；ios/Podfile.lock 保持 untracked；无 CENC/播放链路改动。
- Next steps: Task 2（Dart DLNA 发送端内核 SSDP+SOAP，纯 dart:io + 可注入假端点单测）与 Task 3（iOS Swift 虚拟接收器，无 UI）可并行起步，二者均仅依赖已完成的 Task 1。

## Round 3

- 完成 Task 2（Dart DLNA 发送端内核：SSDP 发现 + SOAP 客户端），纯 dart:io、零第三方依赖、未 vendor 任何参考源码，全部按 UPnP 契约独立实现；无 Go/CENC 改动。
- 交付文件（lib/cast/，package duanju_app）：
  - cast_device.dart：CastDevice 不可变模型（usn/udn/friendlyName/manufacturer/modelName/deviceType/location/baseUrl/avTransportControlUrl/renderingControlUrl?，== /hashCode 按 udn+AVT URL，hasRenderingControl/isMediaRenderer）。
  - cast_protocol.dart：formatRelTime/parseRelTime（HH:MM:SS 四舍五入、空/NOT_IMPLEMENTED 归 null）；手写小型 XML 解析器 XmlElement（local-name 匹配、递归 text）；SOAP envelope/DIDL-Lite 构建与 fault 解析；SSDP M-SEARCH 构建、头解析；parseDeviceDescription（拒绝非 MediaRenderer/缺 UDN/缺 AVTransport，相对 controlURL 经 URLBase/location 补全）。
  - cast_dlna_client.dart：SoapTransport 抽象 + HttpSoapTransport（text/xml、SOAPAction、错误归一化、超时）；DlnaClient 提供 setUri/play/pause/stop/seek(REL_TIME)/getPositionInfo/getTransportInfo/setVolume(0-100,Master)/getVolume/setMute/getMute/close。
  - cast_discovery.dart：CastDiscovery(ChangeNotifier) 经 RawDatagramSocket 发 M-SEARCH（loopback 127.0.0.1:19001 必做 + 多播 239.255.255.250:1900 尽力而为、失败静默），generation 丢弃迟到应答，UDN/location 双去重，start/stop/rescan，ssdp 与 description fetcher 均可注入；真实 IO 实现随 dispose 释放 socket/HttpClient。
- 测试（test/cast/，4 文件 68 例）：协议报文断言（SOAPACTION、CurrentURI、REL_TIME、Master 音量、DIDL）、时间换算边界、GetPositionInfo/GetTransportInfo/GetVolume XML 解析、假 SSDP+假描述去重/迟到丢弃/扫描生命周期，以及真实 loopback HTTP/UDP 集成（往返 SOAP、404/404-500/fault、connect refused、ftp scheme、只收不答超时、UDP 单播应答、socket error 透传、真实 discovery 空扫与 dispose）。
- 覆盖率：lib/cast 四文件 430/430 行 = 100.0%（lcov 逐行核对零未覆盖）。
- 本轮修复的潜在缺陷：XML 顶层声明分支原匹配 `<![` 无法命中真实 `<!DOCTYPE ...>`（DOCTYPE 被误解析为名为 `!DOCTYPE` 的包裹根元素，既有测试因递归 find 假绿）；改为匹配 `<!` 并强化测试断言真实根元素名为 root。
- 质量门全绿：`flutter analyze` = No issues found；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` = 205/205（基线 137 + 投屏 68）；`cd native && go test -race -count=1 ./...` = ok core 40.9s。
- Files changed: lib/cast/{cast_device,cast_protocol,cast_dlna_client,cast_discovery}.dart；test/cast/{cast_protocol,cast_dlna_client,cast_discovery,cast_io_transport}_test.dart；.trae/specs/ios-screen-cast/{tasks,progress}.md。
- 收尾：未改 pbxproj/workspace；ios/Podfile.lock 保持 untracked。
- Next steps: Task 3（iOS Swift 虚拟电视接收器 SSDP 19001 + HTTP 18080 + AVPlayer，无 UI，可独立并行）与 Task 5（CastService 编排：连接态/轮询/媒体解析/release）均可接续；UI（Task 6-8）依赖 Task 5。

## Round 4

- 完成 Task 3（iOS Swift 本机虚拟电视接收器：loopback SSDP + DLNA SOAP + AVPlayer，无 UI）。纯 Foundation/Network/AVFoundation（iOS 分支 UIKit/AVAudioSession），零第三方依赖、未 vendor 参考源码；无 Go/CENC 改动。
- 交付文件（ios/Runner/CastReceiver/，6 个 Swift 源，均加入 Runner target）：
  - CastDLNAProtocol.swift：纯 Foundation 协议层。CastURN（设备/服务 URN + 端口 UDP 19001 / HTTP 18080 + location）；CastRelTime 秒↔HH:MM:SS；手写 XML 节点/解析器（local-name、CDATA、实体/数字字符引用）；SOAP parseCall/response/fault（action 取 SOAPACTION# 后段、回退 body 元素）；SSDP M-SEARCH 判定/应答/头解析；设备 description.xml 与 AVTransport/RenderingControl SCPD。
  - CastMediaEngine.swift：CastMediaEngine 协议（load/play/pause/stop/seek/setVolume/setMute/teardown/snapshot/onStatusChange）+ CastTransportState(PLAYING/PAUSED_PLAYBACK/STOPPED/TRANSITIONING/NO_MEDIA_PRESENT) + CastMediaSnapshot（播放内核接缝，便于宿主假引擎测试）。
  - CastAVPlayerEngine.swift：AVFoundation 后端；public let player 供 Task 4 AVPlayerLayer；主线程变更、NSLock 快照、KVO(timeControlStatus/rate/item.status/duration)+ 周期时间观察者；iOS 下 AVAudioSession(.playback/moviePlayback)；teardown 移除观察者并释放 item。
  - CastSsdpResponder.swift：Network.framework UDP 仅绑 127.0.0.1:19001，拒绝非 loopback；应答 MediaRenderer M-SEARCH（含 ssdp:all/rootdevice/uuid 前缀）。
  - CastDLNAHttpServer.swift：Network.framework TCP 仅绑 127.0.0.1:18080；最小 HTTP/1.1（一请求一连接、Connection: close）；GET description/SCPD、POST /control/avtransport 与 /control/rendering。
  - CastVirtualReceiver.swift：进程单例；UDN 持久化（UserDefaults duanju.cast.virtualtv.udn，uuid: 前缀）；friendlyName=红果鉴虚拟电视；串行队列 duanju.cast.receiver；start(engine:completion:)（引擎可注入，双 ready 信号 _StartGate）/stop(completion:)，幂等 start、stop 后可重启；SOAP 分发（402 Invalid Args / 401 Invalid Action / 701 无引擎）。
- 本轮关键缺陷修复（HTTP 500）：真实 Dart 发送端经 dart:io 发送 SOAP 时未设 contentLength，请求体使用 `Transfer-Encoding: chunked`（实测 `3C6 … 0` 分帧，无 Content-Length）；接收器原先只按 Content-Length 取 body，读到空体 → CurrentURI 缺失 → 402 → 500。手工 Python（带 Content-Length）全 200 造成假阴性。修复在接收器侧补齐 HTTP/1.1 chunked 解码（HTTPClient.dechunk：逐块读 16 进制 size、容忍 `;ext` 与 trailer、不完整返回 nil 继续缓冲、校验块尾 CRLF），Content-Length 路径保留。Task 2 发送端（已 100% 覆盖、已冻结）零改动。
- 验证（gitignored build/verify/cast-receiver-macos/，不提交）：SwiftPM harness（生产 Swift 拷入 Sources/CastReceiverCore + FakeMediaEngine 墙钟推进位置，--duration 600，stdin start/stop/status/quit）+ probe_test.dart 驱动真实生产 Dart 发送端打真实 Swift 协议栈。结果 4/4 通过：TR-3.1/3.2 SSDP 发现+description（唯一 MediaRenderer、controlURL 正确、重复扫描去重）；TR-3.2/3.3 SetAVTransportURI→Play 状态 PLAYING、位置推进、duration≈600、Pause/Play 往返、Seek 120s(±2) 与 30s 回拖、SetVolume42/GetVolume(±3)；TR-3.1 stop 后 18080 拒连且 SSDP 不应答；TR-3.4 重启可绑、运行中重复 start 幂等不重复监听。
- iOS 编译校验：`swiftc -typecheck -sdk iphonesimulator27.2 -target arm64-apple-ios15.1-simulator` 六文件零错误（覆盖 macOS harness 走不到的 #if os(iOS) UIKit/AVAudioSession 分支）；`xcodebuild -list` 工程正常加载 Runner/RunnerTests。
- 工程接入：project.pbxproj 以显式 PBXBuildFile/PBXFileReference + 新增 CastReceiver PBXGroup（path=CastReceiver）将 6 文件挂入 Runner group 与 Runner Sources 阶段（objectVersion 54，非同步文件夹），共 +32 行；无新增 pod，AVFoundation/Network 为系统库。
- 质量门全绿：`flutter analyze` = No issues found；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` = 205/205；`cd native && go test -race ./...` = ok core 41.3s。
- Files changed: ios/Runner/CastReceiver/{CastDLNAProtocol,CastMediaEngine,CastAVPlayerEngine,CastSsdpResponder,CastDLNAHttpServer,CastVirtualReceiver}.swift；ios/Runner.xcodeproj/project.pbxproj（仅结构性文件引用，无签名/Team 改动）；.trae/specs/ios-screen-cast/{tasks,progress}.md。
- 收尾：pbxproj 起始即无签名残留，本次 diff 仅 32 行文件引用并保留；ios/Podfile.lock 保持 untracked；验证脚本/产物在 gitignored build/。
- Next steps: Task 4（PlatformView 内嵌 AVPlayerLayer 电视框 + MethodChannel/EventChannel + AppDelegate 注册，依赖 Task 3）可接续；Task 5（CastService 编排）依赖已完成的 Task 2；UI（Task 6-8）随后。

## Round 5

- 完成 Task 4（接收器 PlatformView 内嵌 + MethodChannel/EventChannel + AppDelegate 注册）。零第三方依赖，无 Go/CENC 改动；PlatformView 的真机 UiKitView 创建/画面人眼复核按计划留待 Task 8/9。
- 交付文件：
  - ios/Runner/CastReceiver/CastTVPlatformView.swift（新增）：CastTVViewFactory（FlutterPlatformViewFactory，viewType `duanju/cast-virtual-tv`）；CastTVPlatformView（FlutterPlatformView，dispose 时从 bridge 弱引用表摘除并解绑 player，无孤立 player/端口）；CastTVScreen 纯代码 AutoLayout「电视框」——圆角黑边机身、AVPlayerLayer（resizeAspect）、顶/底渐变、名称「红果鉴虚拟电视」+ 状态徽标（播放中/已暂停/已停止/加载中/待机/已关闭配色）、待机占位（tv 图标+「等待投屏连接…」，有媒体时隐藏）、进度轨+填充、位置/时长（CastRelTime HH:MM:SS）、音量 SF Symbol+数值（静音/0/低/高分档图标）。
  - ios/Runner/CastReceiver/CastReceiverBridge.swift（新增）：进程级桥接；MethodChannel `duanju/cast-receiver`（start/stop/isRunning，start 失败回 CAST_START_FAILED）；EventChannel `duanju/cast-receiver/events`（onListen 立即推当前快照）；弱引用 NSHashTable 管理 PlatformView，start 成功把 activeEngine(AVPlayer) 的 AVPlayer 绑到各视图，stop/dispose 解绑；引擎 onStatusChange → 主线程 flush（event sink + 叠加层刷新）。
  - ios/Runner/CastReceiver/CastVirtualReceiver.swift：新增 public `activeEngine` 只读访问器（队列同步），供 PlatformView 取 AVPlayerLayer 后端。
  - ios/Runner/AppDelegate.swift：didInitializeImplicitFlutterEngine 末尾按现有 registrar(forPlugin:) 模式注册 CastReceiverBridge（factory + 双通道）。
  - lib/cast/virtual_receiver_host.dart（新增）：VirtualReceiverStatus（running/state/position/duration/volume/muted/mediaUrl + isPlaying/hasMedia，fromJson 缺省归一）与 VirtualReceiverHost（start/stop/isRunning/status；通道名与 viewType 常量 castReceiverViewType 供 Task 8 UiKitView 使用；复用 EventChannel 原生 broadcast stream，不二次 asBroadcastStream——实测二次包装会吞掉 cancel 导致 onCancel 不触发）。
  - test/cast/virtual_receiver_host_test.dart（新增 11 例）：方法调用断言、null→false、PlatformException/MissingPluginException 透传、快照全字段解码（含 PLAYING/全缺省/null mediaUrl）、错误事件、双监听复用与 cancel 下发、toString。
- 工程接入：project.pbxproj 显式 PBXBuildFile/PBXFileReference + CastReceiver group + Sources 阶段挂入 2 个新 Swift（仅 +8 行结构引用，无签名/Team 改动）；pbxproj lint 通过、xcodebuild 正常。
- 验证：① 八文件 `swiftc -typecheck`（iphonesimulator27.2 / arm64-apple-ios15.1-simulator，带 Flutter.xcframework simulator slice -F）零错误；② `python3 scripts/build_ios.py` 整包成功（Xcode 14.9s，Runner.app 77.6MB，IPA 产出），二进制 strings 确认 `duanju/cast-virtual-tv`、`duanju/cast-receiver`、`duanju/cast-receiver/events` 均已链入，即 AppDelegate 注册与文件 target 成员关系正确；③ macOS harness 排除 Flutter/UIKit 两文件后重新 swift build 通过（CastVirtualReceiver 改动无回归）；④ 质量门全绿：flutter analyze 0 issue、flutter test 216/216（205+11）、go test -race ok core 40.7s；⑤ 新 Dart 文件 lcov 27/27 行 = 100%。
- TR 对照：TR-4.1 Dart 侧（start 成功/运行态/事件流）单测覆盖；UiKitView 原生创建需真机，留 Task 9。TR-4.2 dispose 摘除弱引用+解绑 player、stop 释放引擎/端口由代码保证（device 复核留 Task 9）。TR-4.3 布局美观留 Task 8/9 人眼。
- AGENTS.md：harness 章节改为只拷协议层 6 文件（新增两文件依赖 Flutter+UIKit 不可进 macOS harness），并补充 iOS -F Flutter.xcframework simulator slice 的 typecheck 命令。
- Files changed: ios/Runner/CastReceiver/{CastTVPlatformView,CastReceiverBridge}.swift（新）、CastVirtualReceiver.swift；ios/Runner/AppDelegate.swift；ios/Runner.xcodeproj/project.pbxproj（+8 行）；lib/cast/virtual_receiver_host.dart（新）；test/cast/virtual_receiver_host_test.dart（新）；AGENTS.md；.trae/specs/ios-screen-cast/{tasks,progress}.md。
- 收尾：构建后把 pbxproj 还原为本任务的仅结构引用版本（剔除 pod install 集成段）、restore workspace data；ios/Podfile.lock 保持 untracked；验证产物在 gitignored build/。
- Next steps: Task 5（CastService 编排：连接态/1s 轮询/媒体 resolve/release/play-pause-seek-next-volume，依赖已完成的 Task 2）与 Task 8（调试页+UiKitView+LocalStore 开关，依赖 Task 4）均可接续；Task 6/7 UI 依赖 Task 5。

## Round 6

- 完成 Task 5（CastService 投屏编排），纯 Dart 层，零 Go/CENC 改动、零新依赖。
- 交付 lib/cast/cast_service.dart（ChangeNotifier，219 行）：
  - 状态机 CastStatus{idle/scanning/connecting/connected/error}；发现委托 CastDiscovery（可注入），渲染器连接经可注入 CastDlnaClientFactory，便于单测打桩。
  - connect(device, plan, drama/episode/index)：SetAVTransportURI(plan.url, title=episode.title) → Play → await 首次轮询成功才返回 true；随后默认每 1s 轮询 GetPositionInfo/GetTransportInfo/GetVolume。
  - 控制：play/pause/toggle（toggle 先取新鲜 TransportInfo 再决策，不信缓存态）、seek(Duration)、setVolume(0–100)，均经 _enqueue 串行化 SOAP；seek/volume 乐观更新 UI，由周期轮询回读，不额外触发即时轮询（避免覆盖乐观态）。
  - next()：经 AppRepository.resolve 解析下一集投屏专用 plan（不在本机播放器打开），SetAVTransportURI+Play 成功后 release 上一个 cast-owned 会话；无下一集返回 false。
  - 会话所有权：首集复用借入的本机 PlaybackPlan（不 release，归 PlaybackSession）；仅 CastService 自行 resolve 的 plan 入 _ownedSessions，在切集成功后、断连、dispose、或陈旧/失败切换遗留时 release（Go 会话池上限 8）。
  - 竞态：_generation 使陈旧 connect/next/poll 回调失效；连续 3 次（maxPollFailures 可配）轮询失败置 error；disconnect 尽力 Stop → 关 client → release owned → 停轮询 → idle；dispose 幂等（_disposed 守卫）。
- 测试 test/cast/cast_service_test.dart：30 例全绿，覆盖发现生命周期、连接/换设备重连、轮询刷新与失败阈值、play/pause/toggle、seek、音量、下一集、陈旧 resolve 竞态、断开、dispose、生产默认真实 loopback 构造。关键桩：_IdleSsdp/_NoopTransport/_FakeClient(extends DlnaClient)/_CastRepository(extends FakeRepository)，产出 127.0.0.1 cast-$n.mp4 与 cast-session-$n。
- 质量门全绿：flutter analyze = No issues found；flutter test --coverage = 246/246（216+30）；新文件 lcov LF=219 LH=219 = 100%；cd native && go test -race ./... = ok core 41.3s。
- 关键修复（TDD 过程）：connect 首次 _poll 未 await 导致位置恒零（改为 await）；toggle 用陈旧 _transport 发错指令（改为即时 getTransportInfo）；控制后即时轮询覆盖乐观 UI（移除，仅保留周期轮询）；dispose 后使用告警（加 _disposed 幂等守卫）。
- Files changed: lib/cast/cast_service.dart（新）、test/cast/cast_service_test.dart（新）、.trae/specs/ios-screen-cast/{tasks,progress}.md。
- 收尾：ios/Podfile.lock 保持 untracked；无 pbxproj/workspace 改动。
- Next steps: Task 6（TV 按钮 + 设备列表弹窗：PlaybackSession 暴露只读 currentPlan、投屏时暂停本机、竖/横屏播放页加入口、lib/ui/cast/cast_sheets.dart，依赖 Task 5 已满足）；其后 Task 7 控制面板、Task 8 诊断页虚拟电视开关 + UiKitView、Task 9 真机端到端。

## Round 7

- 完成 Task 6（TV 按钮 + 设备列表弹窗），纯 Dart/UI 层，零 Go/CENC 改动、零新依赖。
- 交付 lib/ui/cast/cast_sheets.dart（新，300 行）：
  - `castEntrySupported`：用 foundation `defaultTargetPlatform == TargetPlatform.iOS` 做平台门控（不用 dart:io，便于 widget 测试覆盖平台判断）；Android 入口本轮关闭。
  - CastButton：ListenableBuilder 监听 CastService，连接中/已连接时高亮（IconButton.color，默认 primaryFixedDim，可注入 activeColor），idle 白色；tooltip「投屏到电视/正在投屏」。
  - showCastDeviceSheet：复用 playerTheme/SheetHeader/sheetTitle 的底部弹窗风格（高 .55、drag handle），关闭 whenComplete 必 stopScan；连接成功 pop(true)，取消/下滑返回 null。
  - _CastDeviceSheet：initState 自动 startScan（已连接/连接中不重复扫）；扫描中、设备列表（名称+型号/DLNA 媒体渲染器、连接中尾标 spinner）、空态（tv_off + 重新扫描 OutlinedButton）、头部重扫/关闭、连接失败错误条（不关闭弹窗，可直接重试）。
- PlaybackSession：新增只读 `currentPlan` getter（投屏首集借入其明文代理 URL，CastService 不 release）；新增 `pauseForCasting()`——守卫 `_closed || !ready` 后只走暂停语义（endBoost + `_playIntent=false` + `_health.reset()` + player.pause + saveProgress + 同步弹幕），不 stop/release Go 会话；看门狗因 `playing && _playIntent` 为 false 不会误判卡顿换路。
- 播放页接线：PlaybackPage 在 didChangeDependencies 经 AppScope 懒建唯一一个 CastService（路由级所有权，dispose 随页面释放——投屏占用的 cast-owned Go 会话随之 release），传给全部 5 处 Portrait/LandscapePlayerPage 构造；竖屏头部 FollowIcon 后、横屏 _fullControls 头部对称位置加 CastButton（plan 未就绪时禁用）；横屏 _openCast 期间取消自动隐藏定时器、结束后恢复。连接成功（result==true）才调 pauseForCasting。
- 测试：test/ui/cast/cast_sheets_test.dart（新，10 例）覆盖平台门控、按钮 idle/高亮、扫描态、发现列表+connect 调用与首集标题、失败错误条+重试、多设备分隔线、头部重扫、空态+空态重扫按钮、取消关闭停扫；test/playback_session_test.dart 新增 casting handoff 组 3 例（currentPlan 暴露 url/session；pauseForCasting 暂停且保留 session-1、1.2s 无位置推进不触发看门狗 fallback；关闭后调用为 no-op）。
- 质量门全绿：flutter analyze = No issues found；flutter test --dart-define=DISABLE_REMOTE_IMAGES=true --coverage = 259/259（246+13）；cast_sheets.dart lcov LF=LH=123 = 100%，playback_session.dart 新增行（236、803-810）全部命中；cd native && go test -race ./... = ok（本轮无 Go 改动，core cached）。
- 测试工程经验：widget 测试结束前必须显式 stopScan/disconnect，否则扫描 Timer 悬挂断言失败；debugDefaultTargetPlatformOverride 必须在每个 testWidgets 体内就近重置（tearDown 重置晚于 foundation 不变式校验）；颜色断言取 IconButton.color（Icon.color 为 null，由 IconButton 经 IconTheme 下发）。
- TR 对照：TR-6.1/6.2 由 widget 单测满足（按钮 iOS 条件、点击弹窗、已连接高亮、列表随发现流更新、点击触发 connect）；TR-6.3（竖/横屏按钮位置视觉一致、不遮挡标题）为人工项，整播放页因 media_kit VideoController/原生插件无法在 widget 测试挂载，留 Task 9 真机能见度与视觉复核。
- Files changed: lib/ui/cast/cast_sheets.dart（新）、lib/playback_session.dart、lib/ui/player/{playback_page,portrait_player_page,landscape_player_page}.dart；test/ui/cast/cast_sheets_test.dart（新）、test/playback_session_test.dart；.trae/specs/ios-screen-cast/{tasks,progress}.md。
- 收尾：无 pbxproj/workspace 改动；ios/Podfile.lock 保持 untracked。
- Next steps: Task 7（投屏控制面板：设备名/断开、播放暂停、Seek 滑杆、下一集、音量、轮询回显；TR-7.1/7.2 widget 测试），依赖 Task 5/6 均已满足；其后 Task 8 诊断页虚拟电视开关，Task 9 真机端到端（含 TR-6.3 人工复核）。

## Round 8

- 完成 Task 7（投屏控制面板：播放/暂停、Seek、下一集、音量、状态回显与断开），纯 Dart/UI 层，零 Go/CENC 改动、零新依赖。
- 交付 lib/ui/cast/cast_sheets.dart 新增（+163 行，lcov 286/286 = 100%）：
  - `showCastControlSheet`：复用 playerTheme/底部弹窗风格（高 .48、drag handle），下滑只收起面板（投屏继续），断开按钮才结束会话。
  - 头部：设备名 + 「投屏中」徽标 + 当前集标题 + 断开按钮（Stop 进行中转 CircularProgressIndicator 并防重复点按）。
  - Seek 行：拖动本地态不连发，松手发一次 seek(Duration)；位置/时长 `formatRelTime` HH:MM:SS（tabularFigures），无时长时禁用并显示 --:--。
  - 播放/暂停：IconButton.filled，图标/tooltip 随轮询 isPlaying 切换，按当前态发 play/pause；「下一集」IconButton 按 hasNext 禁用。
  - 音量行：0–100 滑杆，拖动中 120ms 节流 trailing 下发、松手立即对齐 CastService.setVolume（乐观更新 + 1s 回读）；静音/低/高分档图标与数值。
  - 错误态：复用抽出的共享 `_CastErrorStrip`（设备列表同时改用该组件），展示 errorMessage + 「断开投屏」动作，控制控件随 connected 置灰。
  - 控制区包 Expanded+SingleChildScrollView，错误条出现/小屏高度下不溢出。
- 接线：竖/横屏播放页 `_openCast` 在 cast.isConnected/connecting 时直接开控制面板，否则走设备列表；横屏保持取消/恢复自动隐藏定时器；连接成功仍 pauseForCasting（断开后本机默认保持暂停，沿 spec Open Question 既定策略）。
- 测试 test/ui/cast/cast_control_sheet_test.dart（新，10 例）：头部设备名/徽标/集标题/初始 00:00:12/00:03:00/音量 42；暂停→轮询转 paused→播放按钮→play；Seek 点击松手下发且乐观位置与 SOAP 目标一致；下一集 setUri cast-2.mp4#第2集 + play + 集标题更新；末集下一集禁用；音量拖动 120ms 节流命中 + 松手终值立即提交；0 音量静音图标；轮询刷新位置 30s/音量 18/按钮态翻转；断开 Stop in-flight 显示进度、完成后 idle 且弹窗关闭；连续轮询失败（maxPollFailures=1）错误条 + 控件禁用 + 错误态断开动作。
- 测试工程经验：底部弹窗单次 pump() 后仍处于进场动画位（控件被变换到屏外，hit test 失败且无报错语义），交互前必须 pump(400ms) 完成进场；find.byTooltip 命中的是 RawTooltip 而非 IconButton，取 onPressed 需 find.widgetWithIcon(IconButton, …)；tap 后立刻 pump 的守卫冲突需直接 await tester.tap，不能 unawaited。
- TR 对照：TR-7.1/7.2 由 widget 单测满足（控件绑定、play/pause/seek/next/setVolume、轮询刷新、禁用态）；TR-7.3（信息层级、单手可控、风格统一）为人工项，留 Task 9 真机复核。
- 质量门全绿：flutter analyze = No issues found；flutter test --dart-define=DISABLE_REMOTE_IMAGES=true --coverage = 269/269（259+10）；cast_sheets.dart 286/286 = 100%；cd native && go test -race -count=1 ./... = ok core 40.7s（本轮无 Go 改动）。
- Files changed: lib/ui/cast/cast_sheets.dart、lib/ui/player/{portrait_player_page,landscape_player_page}.dart；test/ui/cast/cast_control_sheet_test.dart（新）；.trae/specs/ios-screen-cast/{tasks,progress}.md。
- 收尾：无 pbxproj/workspace 改动；ios/Podfile.lock 保持 untracked。
- Next steps: Task 8（设置→诊断「投屏虚拟电视（调试）」入口 + LocalStore castVirtualReceiver 开关持久化 + virtual_tv_debug_page.dart 内嵌 UiKitView 平台视图，离开页面释放，依赖 Task 4 已满足）；其后 Task 9 真机端到端联调取证（含 TR-6.3/TR-7.3 人工视觉复核）。

## Round 9

- 完成 Task 8（设置→诊断「投屏虚拟电视（调试）」入口 + 内嵌虚拟电视页 + 开关持久化），纯 Dart/UI 层，零 Go/CENC 改动、零新依赖。
- LocalStore：新增 `castVirtualReceiver` bool getter（默认 false）/`setCastVirtualReceiver`（走 `_queue` 持久化并 `_notify`）；test/local_store_test.dart 新增 2 例（默认关闭；置位持久化+通知+重启存活）。
- 新增 lib/ui/cast/virtual_tv_debug_page.dart（lcov 132/132 = 100%）：
  - 顶部 SwitchTile 启停接收器（展示 loopback SSDP 127.0.0.1:19001 / HTTP 127.0.0.1:18080）；开关即保活意图——开启后离开页面接收器仍后台运行供 TV 入口投屏，关闭即 stop 并释放端口；dispose 只取消状态订阅、不重复 stop。
  - 16:9 黑色画面：运行中挂载 `UiKitView(viewType: duanju/cast-virtual-tv)`（经 VirtualTvViewBuilder seam 可在 widget 测试替换），关闭态显示「虚拟电视未开启」引导。
  - 状态卡：运行状态（切换中/运行中/已停止）、播放状态（播放中/已暂停/已停止/加载中/待机）、进度 position/duration 的 HH:MM:SS、音量（静音/数值）、当前媒体 URL。
  - 冷启动对齐 `_reconcile`：持久化开关为 on 但原生未运行则幂等拉起；已运行则等首个状态快照再挂视图，不重复 start。
  - 错误处理：start 返回 false（接收器未就绪）、PlatformException、非平台异常、状态流 onError（平台/非平台两分支）均落顶部错误条；进行中 `_busy` 屏蔽连点；启动失败回写 flag=false。
- 设置入口：settings_sections.dart `_diagnostics()` 在「播放调试日记」卡内新增 iOS-only「投屏虚拟电视（调试）」SettingsTile（经 castEntrySupported 门控，复用 defaultTargetPlatform），open(...) 进 VirtualTvDebugPage。
- 测试：test/ui/cast/virtual_tv_debug_page_test.dart（新，16 例，用 implements VirtualReceiverHost 的 _FakeHost 广播态/错误，host 包 AppScope）；test/ui/settings/settings_diagnostics_cast_test.dart（新，2 例：iOS 显示并点击 open 出 VirtualTvDebugPage；Android 隐藏且日记项仍在）。断言打开的子页类型时只构造不挂载，避免触碰 iOS 通道。
- 排障：错误条原置于高 16:9 画面+状态卡之后，启动失败时在屏外懒加载导致测试找不到「启动失败」；移到 ListView 顶部后始终构建。另消除 4 条 lint（seam 字段改 public final + ?? 操作符）。
- 质量门全绿：flutter analyze = No issues found；flutter test --dart-define=DISABLE_REMOTE_IMAGES=true --coverage = 289/289（269+20：16 debug 页 +2 LocalStore +2 设置入口）；virtual_tv_debug_page.dart 132/132 = 100%，新增 LocalStore/getter-setter 与设置 tile 行均覆盖（local_store/settings_sections 其余未覆行为历史既有，非本轮新增）；cd native && go test -race -count=1 ./... = ok core 40.4s（本轮无 Go 改动）。
- Files changed: lib/local_store.dart、lib/ui/settings/settings_sections.dart、lib/ui/cast/virtual_tv_debug_page.dart（新）；test/local_store_test.dart、test/ui/cast/virtual_tv_debug_page_test.dart（新）、test/ui/settings/settings_diagnostics_cast_test.dart（新）；.trae/specs/ios-screen-cast/{tasks,progress}.md。
- 收尾：无 pbxproj/workspace 改动；ios/Podfile.lock 保持 untracked。
- Next steps: Task 9（iPhone 真机端到端联调与取证：诊断页开虚拟电视 → 播放集 → TV 入口发现/连接 → 出画有声、播放/暂停/前后拖 seek、下一集、音量、断开；跑 AC-1~AC-8/AC-10 与三条质量门 + 未投屏本地播放冒烟）。Task 10（真实局域网/多协议）明确非本轮。

## Round 10

- Task 9 真机验证推进中发现三处缺陷，按 TDD 修复（红→绿逐行为），零 Go/CENC 改动、零新依赖；本轮结束时代码未提交，随 Round 11 一并落账。
- Fix 1（lib/cast/cast_discovery.dart）：iOS 无 Multicast entitlement 时多播发送的异步 `EADDRNOTAVAIL` 会在同一 socket 上饿死后续 read 事件，连带 loopback 应答收不到。改为 `enableLinkLocalMulticast ?? !Platform.isIOS`（iOS 默认关多播），非 iOS 多播走 `_sendMulticastIsolated()` 一次性 anyIPv4 socket（100ms 延时、失败全吞、finally 必关），主 socket 只发/收 loopback 单播。
- Fix 2（lib/cast/cast_service.dart）：借入的本机 `PlaybackPlan` 若 `decryptionKey` 非空（Go 代理回退加密透传，仅 libmpv 可播），AVPlayer 无法解码。`connect()` 改为经新抽出的 `_resolveCastable(...)` 重解一个 cast-owned 明文 plan（失败给中文错误条「当前集暂不支持投屏…」）；`_next()` 加同构守卫（「下一集暂不支持投屏…」）；cast-owned 会话入 `_ownedSessions`，stale/异常/断连均 release，防 Go 会话池（上限 8）泄漏。
- Fix 3（ios/Runner/CastReceiver/CastAVPlayerEngine.swift）：新增 `wantsToPlay` 意图位；item 瞬态 `.failed`（play intent 在途）保持 TRANSITIONING 而非楔死 STOPPED，后续 `.readyToPlay` 重新 `player.play()`；pause/stop/teardown/切 item 复位意图位。
- 测试：test/cast/cast_io_transport_test.dart +58（loopback 不收多播影响、iOS 默认关多播、单播照常接收）；test/cast/cast_service_test.dart +119（「encrypted session cast guard」5 例 + 下一集加密守卫 1 例，含断连迟到 plan 的 release 断言），均为行为测试。
- 过程中加过的 TEMP 真机诊断（castdiag 日志、调试镜像按钮）在收尾时全部从提交路径剔除，保留的 castdiag 为接收器既有 Notice 级日志；三条质量门与 Swift typecheck、macOS harness 全绿。
- 新增 Issue 3（tasks.md）：降级窗口中 `_resolveCastable` catch 直接透传 `AppFailure.message`，错误条偶显英文 `context canceled`，未做中文归一；不阻断 AC，留专项 TDD 会话。
- Next steps：Round 11 完成 Task 9 全 AC 真机取证（重点 AC-6 下一集 happy path）并提交本批修复。

## Round 11

- Task 9（iPhone 真机端到端联调与验收取证）完成，AC-1～AC-10 全部有证据收口；本会话零生产代码改动，仅取证 + 文档 + 提交 Round 10 的三处修复。
- 网络窗口时序（UTC，本地 +8）：00:46 起上游 body 投递降级，ready 窗口间歇出现（17:34:55 / 17:45:40 / 17:46:06 / 17:46:59 / 18:04:40 / 18:06:25）；用 app.log JSONL 侧信道轮询 `cenc_decrypt_ready` 捕捉窗口，18:16:10 ready 后 30 秒内完成 ep99 投屏连接。降级期本地 libmpv 回退路径始终清晰可播（带弹幕），证明环境问题非代码缺陷。
- AC-6 happy path（此前唯一未竟项）实证：02:16:45 ep99 `av load`（573f1e78…/5a662373….mp4）→ ready dur=135.60s tracks=[vide,soun]；面板确认第99集后点「下一集」→ 02:18:07 新 URL `av load`（7d2f8c10…/bfaada30….mp4，Go 侧 18:18:07 session=dd9cdcd164a0 ready 对应）→ ready dur=129.17s、`av tick pos=0.00` 重新推进、面板标题翻第100集、末集下一集按钮禁用；旧 cast-owned 会话 release 由单测精确断言，整夜多轮投屏循环池未耗尽。
- AC-5 双向 seek 补齐：前拖 `av seek -> 95.00`（tick 57→96.5→105，rate=1.0）、回拖 `av seek -> 22.00`；片尾自然停后用面板播放键恢复（AC-4 再验证）。
- AC-3 新会话出画：镜像页 r11/94-95 两帧 pixel_metrics mean≈170、std≈103、chg 5.14%（出画+连续运动），播放中 badge、URL 与新 cast 会话一致。
- AC-10 第二次干净断开：02:22:15 `av stop`（Stop SOAP 200），其后 65s+ 零 castdiag（轮询停止），TV 图标恢复常态，本机播放器确定暂停不自动续播。
- 全程量化：SOAP 1005 笔全 200（0 非 200）、HTTP accept 1006 笔全 loopback=true（0 非 loopback）、SSDP 应答 1 次；负向审计 0 EGL_BAD / 0 Error decoding / 0 cenc_decrypt_failed（app.log 中 4 笔 failed 均为 11-06 与 11-09 13:39 历史事件）、4 笔 session_cancel 全为 idle_expired。
- 质量门（本上下文新鲜复跑）：flutter analyze 0 issue；flutter test 297/297；go test -race ok core 40.5s；Swift typecheck（含 -F Flutter.xcframework）OK；macOS harness swift build + probe 4/4。
- 收尾：`git restore` pbxproj/workspace（纯 CocoaPods 集成产物，118 增 1 空行删 + Pods.xcodeproj 引用），ios/Podfile.lock 保持 untracked；证据全在 gitignored build/verify/cast-ios/r11/（79-97 截图、applog_*.jsonl、watch5 脚本、syslog 切片基线）。
- Files changed: lib/cast/cast_discovery.dart、lib/cast/cast_service.dart、ios/Runner/CastReceiver/CastAVPlayerEngine.swift、test/cast/{cast_io_transport_test,cast_service_test}.dart、.trae/specs/ios-screen-cast/{tasks,progress}.md、AGENTS.md。
- Next steps：Issue 3 专项 TDD（取消/超时类 AppFailure 边界归一中文文案，可与 CENC spec Issue 2 取消语义族合并设计）；Task 10（真实局域网 0.0.0.0+token 出口、Multicast entitlement、真机电视）为后续非本轮范围。

## Round 12

- 收口 Issue 3（投屏错误条透出英文原始错误），纯 Dart TDD（红→绿逐行为），零 Go/CENC/Swift 改动、零新依赖。Task 1–9 此前已全部完成并真机验收，Task 10（真实局域网/多协议）明确为后续硬件相关工作，本轮不动。
- 新增 lib/cast/cast_error_mapper.dart（纯函数，lcov 10/10 = 100%）：
  - 常量 castNetworkInterruptedMessage='网络不佳，投屏连接中断，请重试'；castResolveErrorMessage(error, fallback:) 做边界归一。
  - 分类规则：error 为 TimeoutException 或小写消息含 cancel/deadline/timeout/timed out（覆盖 Go context canceled、context deadline exceeded、代理 head_read:deadline、upstream_deadline、mdat_read:canceled）→ 网络中断文案；含 CJK 统一表意文字（codeUnits 0x4E00–0x9FFF 判定，源码保持纯 ASCII）的精选 AppFailure 原样透传（保留权限类业务提示）；其余英文/未知错误 → 调用点中文 fallback。
  - 原始 error 经 DiaryService.add 只进诊断日志（'[投屏] 播放地址获取失败：<raw> → <mapped>'），UI 永不接触英文串。
- cast_service.dart 两处泄漏点统一改走 mapper：_resolveCastable（connect 加密回退重解路径，fallback「无法获取投屏播放地址」）与 _next（下一集路径，fallback「无法获取下一集播放地址」）；其余 _enterError 调用点本就是中文常量，无需改动。
- 测试：新增 test/cast/cast_error_mapper_test.dart 8 例（取消/大小写/死线/超时/中文透传/英文 fallback/非 AppFailure/日志落点不含原始串）；test/cast/cast_service_test.dart 新增 cast resolve error normalisation 组 6 例（connect 与 next 两路径 × canceled/TimeoutException/英文未知/中文精选/deadline），_CastRepository 加 resolveError 直接抛任意对象的 seam（保留旧 resolveFailure 行为）。先见 5 例 RED（实际泄漏 'context canceled' 等），接 mapper 后全绿。
- 质量门全绿：flutter analyze = No issues found；flutter test --dart-define=DISABLE_REMOTE_IMAGES=true --coverage = 311/311（297 基线 +8 mapper +6 service）；新文件 100% 覆盖，本次改动行全覆盖；cast_service.dart 仅余 3 行未覆盖（L171/176/180，Round 10 既有的 cast-owned plan 陈旧 release 防御分支，非本轮 diff）；cd native && go test -race -count=1 ./... = ok core 41.0s。
- AGENTS.md 投屏章节新增「投屏错误文案边界」约定：新增 resolve 调用点必须走 mapper，禁止再直接透传 AppFailure.message。
- Files changed: lib/cast/cast_error_mapper.dart（新）、lib/cast/cast_service.dart、test/cast/cast_error_mapper_test.dart（新）、test/cast/cast_service_test.dart、AGENTS.md、.trae/specs/ios-screen-cast/{tasks,progress}.md。
- 收尾：无 pbxproj/workspace 改动；ios/Podfile.lock 保持 untracked。
- Next steps：spec 内 Task 1–9 + Issue 3 全部关闭；仅剩 Task 10（0.0.0.0+token 局域网出口、Multicast entitlement、真机 DLNA 电视联调、BDLE/AirPlay 评估、Android 入口），依赖真实电视硬件与 entitlement 审批，需在具备条件的后续会话启动；另有 CENC spec Issue 2（mdat_read:canceled 误记 decrypt_failed）与本 Issue 同属取消语义分类族，可在后续专项会话合并处理。

## Round 13

- 启动 Task 10（真实局域网硬化）唯一可自主交付的程序化子项 Task 10a：Go 令牌门禁局域网媒体出口（TR-10.1），纯 TDD（先 13 例 RED，含编译期 undefined 与两次竞态/环境修复后 GREEN），零 Dart/Swift/CENC 改动、零新依赖。
- 新增 native/core/cast_lan_exit.go（函数覆盖 100%）：
  - castLanExit 默认关闭，仅 castLanStart 显式启动才绑 0.0.0.0:0（与 loopback nativeStreamServer 完全隔离，不动 mp4_cenc.go/app_stream.go）；start/stop 幂等，stop 关监听并撤销全部授权、可重启。
  - openGrant：校验 http/https 目标、拒绝 .m3u8（分片 URL 被改写为 loopback，电视不可回源），发放独立 24 字节随机 hex cast token；授权与精确目标 URL 一一绑定，持令牌也无法越权其他会话；lookup 用 crypto/subtle 恒定时间比较。
  - serve：仅 GET/HEAD（其他 405），路径 /cast/<token>/...，无 token/无效令牌/结构不符一律 403；httputil.ReverseProxy 反代到登记目标，Range/If-Range 透传（实测 206 与上游 Range 一致），上游不可达 → 502。
  - engine 包装 + FFI（app_runtime.go 仅增量）：nativeInput 加 targetUrl/castToken，nativeEngine 加 castLan 字段，4 个 action castLanStart/castLanStop/castLanOpen/castLanRelease；无现存调用方，运行时零局域网端口暴露；castLanAdvertiseHost 选首个非 loopback IPv4、无则回退 127.0.0.1。
- 测试 cast_lan_exit_test.go 13 例：403 门禁（无/伪/结构错误令牌）、授权 GET 200 + Range 206 + HEAD、授权隔离与释放失效、POST 405、启停/重启生命周期、目标校验与令牌唯一性、502、8 路并发 -race、网卡选择接缝、FFI JSON 信封全链路（含未启动 open 报错、空闲 release/stop no-op、重复 start 同端口、stop 后端口拒绝连接）、监听失败/RNG 失败/启动失败不留残出口。
- 过程修复：① Serve goroutine 改捕获局部 server 变量，杜绝 stop 置空字段后的 nil 解引用；② openGrant 收敛为单临界区，消除 stop 与 listener.Addr 的竞态窗口；③ 宿主沙箱禁止自连局域网 IP（192.168.x.x 实测 EOF），FFI 测试经 castLanInterfaceAddrs 接缝固定 loopback 通告地址，0.0.0.0 绑定仍真实生效，真实电视回连留 TR-10.2 真机验证。
- 质量门全绿：gofmt 无输出、go vet 干净、go test -race -count=1 ./... ok core 40.1s（与基线 40.4s 同档，零回归）、新文件 15 个函数全部 100% 覆盖；flutter analyze 0 issue；flutter test 311/311（与 Round 12 基线一致，无 Dart 改动）。
- 文档：tasks.md 把 Task 10 拆为 10a[x]/10b[! entitlement 审批]/10c[ ] Dart-Swift 接线/10d[! 真机电视]/10e[ ] BDLE-AirPlay 评估/10f[ ] Android 入口，主任务标 [/]；AGENTS.md 投屏章新增「局域网投屏出口」安全契约与测试接缝说明，并把旧的 0.0.0.0 全面禁令改写为「仅允许该默认关闭组件」。
- Files changed: native/core/cast_lan_exit.go（新）、native/core/cast_lan_exit_test.go（新）、native/core/app_runtime.go（仅增量字段/分支）、AGENTS.md、.trae/specs/ios-screen-cast/{tasks,progress}.md。
- 收尾：无 pbxproj/workspace 改动；ios/Podfile.lock 保持 untracked。
- Next steps：10b 阻塞于 Apple Multicast entitlement 审批、10d 阻塞于真实电视硬件，均非自主可解；具备条件后先做 10c（CastService 局域网模式调 4 个 FFI action，会话有效期开放/断连 release/退出 stop），再做 10d 真机 TR-10.2；10e/10f 按需排期。

## Round 14

- 完成 Task 10c：局域网出口的 Dart 接线（纯 Dart，无 Go/Swift 改动），TDD 逐行为 RED→GREEN，把 Round 13 的 4 个 FFI action 接入投屏会话生命周期；loopback 自测路径行为完全不变。
- 接线要点：
  - lib/cast/cast_device.dart 新增 isLoopback（127.0.0.1/localhost/::1）区分虚拟电视与真实电视。
  - lib/cast/cast_lan_exit.dart（新）：CastLanEndpoint（port/addresses/url）/CastLanGrant（url/token）FFI 载荷 + fromJson。
  - lib/core_bridge.dart：AppRepository 增 4 个带默认实现的方法（start/open 默认抛「当前环境不支持局域网投屏」，stop/release 默认 no-op，FakeRepository 零改动即可编译）；NativeRepository 经 _call 发 castLanStart/castLanStop/castLanOpen(targetUrl)/castLanRelease(castToken)。
  - lib/cast/cast_service.dart：LAN 设备 connect 先 castLanStart——成功即注册 _lanMode/_lanEndpoint（关键：不能等连接成功，否则 pending 连接被中断时出口泄漏，测试 disconnect during a pending connect revokes the grant once 锁定）；cast-owned 明文 plan 经 castLanOpen 取 grant，以 grant.url 作 SetAVTransportURI；_next 对新集 open 新 grant，setUri/play 成功后才 release 旧 grant，失败释放新 grant + plan 并保留当前投屏；_shutdownClient 先 release owned grant 再 castLanStop；dispose best-effort 回收；所有新错误经 castResolveErrorMessage 给中文 fallback。
  - 调试页新增「局域网投屏出口（自检）」卡：运行状态/电视回连地址/错误文本/启动-停止互斥按钮；自检启动仅页面保活，离开即 stop。
- 过程修复：dispose 初版用 unawaited(Future(() => stop))（零延时 timer），widget 替换后单次 tester.pump() 不触发，离开页面自动 stop 用例失败；改 Future.sync 同步发起后通过。
- 测试：cast_lan_exit_test.dart 3 例（新）、cast_device_test.dart 2 例（新）、cast_service_test.dart 增 lan exit casting 11 例（共 53）、virtual_tv_debug_page_test.dart 增 4 例（useTallSurface 1170x2200 解决 ListView 懒加载，共 20）。
- 质量门全绿：flutter analyze 0 issue；flutter test --dart-define=DISABLE_REMOTE_IMAGES=true --coverage 331/331（311 基线 +20 新）；lcov 中 cast_lan_exit.dart/cast_device.dart/cast_service.dart/virtual_tv_debug_page.dart/core_bridge.dart 零未覆盖行；cd native && go test -race -count=1 ./... ok core 41.1s（无 Go 改动）。
- 文档：tasks.md Task 10c 标 [x] 并写完成证据；AGENTS.md 把「新增 Dart 接线必须遵守…」改写为已落地的生命周期约定（start 成功即注册、每集独立 grant、切集成功后才 release 旧 grant、dispose Future.sync 教训）。
- Files changed: lib/cast/cast_lan_exit.dart（新）、lib/cast/cast_device.dart、lib/core_bridge.dart、lib/cast/cast_service.dart、lib/ui/cast/virtual_tv_debug_page.dart、test/cast/cast_lan_exit_test.dart（新）、test/cast/cast_device_test.dart（新）、test/cast/cast_service_test.dart、test/ui/cast/virtual_tv_debug_page_test.dart、AGENTS.md、.trae/specs/ios-screen-cast/{tasks,progress}.md。
- 收尾：无 pbxproj/workspace 改动；ios/Podfile.lock 保持 untracked。
- Next steps：10b 仍阻塞于 Apple Multicast entitlement 审批、10d 仍阻塞于真实电视硬件（10c 接线已就绪，具备条件即可做真机 TR-10.2：同 WiFi 发现/出画/Range 206/控制全链路）；10e（BDLE/AirPlay 评估）/10f（Android 发送端入口）按需排期。

## Round 15

- 完成 Task 10e（BDLE 乐播 / AirPlay 协议评估），纯案头调研 + 决策落账，**零生产代码改动**；用两个并行 general_purpose 子代理分别调研「乐播 Lelink SDK」与「AirPlay/DLNA/其他协议大陆格局」，主线程综合决策。Task 1–9、Issue 3、10a/10c 已闭环，10b/10d 外部阻塞，本轮选优先级最高且可自主交付的 10e（spike，优先于 10f 标准功能，且其结论影响 10f 与未来协议栈范围）。
- 决策：DLNA 保留为零授权费基线；大陆真机路线 = 乐播 `LBLelinkKit` 发送端**推送**为主 + DLNA 兜底，未来收敛到 `CastTransport` 抽象（有条件 GO，前置商务报价 + Multicast entitlement(10b) + 真机 POC(10d)）；否决自研 AirPlay 接收端（MFi 认证芯片/FairPlay/国行零覆盖）、Google Cast（无行货无 GMS）、Miracast（iPhone 无发送 API、仅镜像）、DIAL（不能推 URL）；AirPlay 发送端（AVRoutePickerView，无需 MFi）列 P2 延后——本 App 用 media_kit/libmpv 不接 AirPlay 路由，须另起无头 AVQueuePlayer（2–4 人周），音量只能走系统、cookie/自定义 header 不转发（token-in-path 的现状正确）。
- 关键事实：国产六大派电视 + 华为智慧屏 + 4.08 亿 IPTV 盒子基本不原生支持 AirPlay 2/Cast，DLNA DMR 碎片化且大量实为乐播 OEM；Apple TV/Chromecast 无国行；乐播 `LBLelinkKit`（pod 32689/2025-03，GitHub 32717 XCFramework/2026-10，真机切片 4.8MB，含隐私清单），需 ATS+本地网络文案+`_leboremote._tcp`+Multicast entitlement，推送无需 ReplayKit，无官方 Flutter 插件（自建 MethodChannel 1–2 人周），2025 起转收费、无公开价目（须企业认证商务询价，错误码 -7012 配额），无活跃开源 Lelink、不逆向。
- 新增后续任务 Task 10g（乐播发送端集成 + CastTransport 抽象，Blocked By 10b/10d/商务报价）；spec Open Question「DLNA 之外是否需要 BDLE/AirPlay」标记 [x] 并写决策；AGENTS.md 投屏章新增「协议路线决策」操作约定（禁自研 AirPlay 收端/禁逆向/数据面 token-in-path）。
- 验证：本轮无 Dart/Swift/Go 改动，三条质量门对象未变（Round 14 基线 flutter analyze 0 issue、flutter test 331/331、go test -race ok 41.1s），无需重跑；调研子代理关键工程事实经官方文档/CocoaPods trunk/GitHub 实测切片/Apple 官方文档与论坛多源交叉。
- Files changed: .trae/specs/ios-screen-cast/{tasks,spec,progress}.md、AGENTS.md（仅文档）。
- 收尾：无 pbxproj/workspace 改动；ios/Podfile.lock 保持 untracked。
- Next steps：10b（Multicast entitlement 审批）、10d（真机机房）仍为外部阻塞，且是 10g 与 AirPlay-POC 的共同前置；具备硬件后按 10e 回归矩阵（海信/TCL 雷鸟/小米/创维酷开/华为 + 仅 DLNA 老盒 + 可选 Apple TV/索尼）与 10d 合并做 TR-10.2；10f（Android 发送端）与 10g 可在抽象层设计时统筹，避免协议分叉返工。

## Round 16

- 完成 Task 10f（Android 发送端入口），纯 Dart TDD（先 5 例新/改测试 RED：编译期 undefined + 门控断言失败，再 GREEN），零 Go/Swift/Manifest 改动、零新依赖。Task 1–9、Issue 3、10a/10c/10e 已闭环；10b（Apple Multicast entitlement 审批）、10d（真实电视硬件）、10g（乐播报价+前两项）外部阻塞，10f 是唯一可自主交付任务。
- 门控拆分（lib/ui/cast/cast_sheets.dart）：`castEntrySupported` 由 iOS-only 扩为 iOS+Android（发送端 Dart 内核平台中立；Go `libduanju_core.so` 经 scripts/build_native.py c-shared 整包编译，Task 10a 的 castLanStart/Stop/Open/Release 自动随 Android 包）；新增 `castVirtualReceiverSupported`（仅 iOS），设置→诊断「投屏虚拟电视（调试）」改用它——Android 无 Swift 接收器/UiKitView，调试入口继续隐藏（既有 settings_diagnostics_cast_test 两例断言原样成立）。
- 关键发现并修复（真机 Android 发现此前事实上不可用）：旧实现非 iOS 多播 M-SEARCH 走 `_sendMulticastIsolated()`——独立 anyIPv4 socket、发完等 100ms 即关；而 SSDP 应答是电视按 MX（≤2s）**单播回发送 socket** 的，探针已关、主 socket 又绑在 127.0.0.1（收不到局域网单播），真实电视永远发不现。重构 IoCastSsdpTransport 为两种自洽模式：多播开（非 iOS 默认）→ 主 socket 绑 0.0.0.0、M-SEARCH 从主 socket 直发，应答在整个 4s 扫描窗口可达；多播关（iOS 默认）→ 绑 127.0.0.1，行为与 Round 10 完全一致。`defaultSsdpTargets` 常量→`defaultSsdpTargetsForPlatform()`（iOS 仅 loopback:19001；Android 仅 239.255.255.250:1900，不做无意义 loopback 探测）；删除 `_sendMulticastIsolated`；新增 `bindsAnyInterface`。
- Android 权限核实无需新增：SSDP/UPnP 应答为单播 UDP（INTERNET 已有，不需 MulticastLock——后者只挡入站多播 NOTIFY），DLNA 明文 HTTP 已有 usesCleartextTraffic=true；多播 NOTIFY 接收（CHANGE_WIFI_MULTICAST_STATE + 平台通道 MulticastLock）明确留 10d 按需补。
- 测试：cast_io_transport_test.dart +4（any/loopback 绑定策略、平台默认目标、记录型假 RawDatagramSocket 断言多播探针走主 socket 且 loopback 模式零多播），cast_sheets_test.dart 门控 1 例改 2 例（入口 iOS+Android 真/macOS 假；接收器旗标仅 iOS）；顺带把两处过时测试名/注释改为平台中立表述。
- 质量门全绿：flutter analyze 0 issue；flutter test --dart-define=DISABLE_REMOTE_IMAGES=true --coverage 336/336（Round 14 基线 331 +5）；cast_discovery.dart 与 cast_sheets.dart lcov 零未覆盖行（settings_sections.dart 仅改 1 行且被覆盖；cast_service.dart/core_bridge.dart 既有未覆盖防御分支非本轮 diff）；cd native && go test -race -count=1 ./... ok core 40.8s。
- 文档：tasks.md Task 10f 标 [x] 并写证据；spec.md Open Question「TV 按钮是否 Android 同步显示」标 [x] 并记决策；AGENTS.md 端口条改写为按平台默认目标，新增「Android 发送端入口」条，SSDP 条重写为「Round 16 定稿」并删除与新方案矛盾的 Round 10「一次性探针 socket」旧规则。
- Files changed: lib/cast/cast_discovery.dart、lib/ui/cast/cast_sheets.dart、lib/ui/settings/settings_sections.dart、test/cast/cast_io_transport_test.dart、test/ui/cast/cast_sheets_test.dart、AGENTS.md、.trae/specs/ios-screen-cast/{tasks,spec,progress}.md。
- 收尾：无 pbxproj/workspace/Manifest 改动；ios/Podfile.lock 保持 untracked。
- Next steps：10b/10d/10g 仍全部外部阻塞（entitlement 审批、真机机房、乐播商务报价）；具备 Android 真机+同 WiFi 电视时执行 APK 构建装机并按 10e 回归矩阵做 TR-10.2（含验证多播发现、Range/206、是否需要 MulticastLock 接收 NOTIFY）；iOS entitlement 下发后 Task 10b 直接复用本轮模式②（any-bound socket 同样可达 loopback 虚拟电视）。

## Round 17

- 任务选择：spec 内 Task 1–9、Issue 3、10a/10c/10e/10f 全部关闭，10b（Multicast entitlement 审批）、10d（真机电视硬件）、10g（乐播报价+前两项）仍外部阻塞。本轮选 Round 16 唯一明确遗留且可自主交付的验证项——Android 构建链与运行时冒烟，落为 Task 10h（零生产代码改动）。
- 构建链实证（host 侧）：① `scripts/build_native.py --platform android --abi arm64-v8a` 成功产出 15.8MB `libduanju_core.so`；strings 含四个 castLan* action 与 castLanExit/castLanGrant 类型（castLanStart 因 Go 字符串合并存储无独立空终止，grep -x 不命中属正常），DuanjuRequest/DuanjuFree 导出符号在。② `flutter build apk --release --target-platform android-arm64 --dart-define=ALL_SOURCES=false --split-per-abi` 成功，app-arm64-v8a-release.apk 32.5MB；aapt 校验五个必需 .so（duanju_core/flutter/app/mpv/ffmpegkit）齐全。
- 模拟器运行时冒烟（Medium_Phone_API_36.1/Android 16 arm64，证据 gitignored build/verify/cast-android/r17/ 共 15 张截图）：装机冷启零崩溃；Go 核心正常供数（首页/详情/播放，DuanjuDevice tag: emulator=true hardware=ranchu brand=google）；swiftshader 软解下播放器真实出画且 ep14→ep15 自动连播（host GPU 黑屏旧结论不适用软解）；播放页 header 运行时可见 TV 图标（10f 门控实证），点击弹出「投屏到电视」，扫描空态「未发现投屏设备」+「重新扫描」均正常，主会话约 18 分钟零 FATAL；两次框架级崩溃后冷启动复验 app 零 FATAL、feed 与观看进度（第15集）恢复。
- 环境排障（非代码缺陷，已写入 AGENTS.md）：① AVD 默认快照损坏（goldfish_address_space section footer 缺失 / Error -22），host GPU 启动 SIGSEGV 或卡 Enabling Vulkan → 固定冷启参数 `-no-snapshot -gpu swiftshader_indirect -memory 4096`；② 2GB RAM 下软解视频+Google 系统应用 ANR 风暴两次拖死 system_server（system_server_pre_watchdog，DeadSystemException 全进程蔓延，非本 app FATAL），加内存并 `pm disable-user` 禁 wellbeing/messaging/as/quicksearchbox/feedback 后稳定；③ 模拟器 slirp NAT 不转发 SSDP 多播，扫描必为空属预期，真机发现仍留 10d；④ release 应用 /proc/<pid>/maps shell 无权读，库加载以业务供数正常为证。
- 质量门全绿（本轮无 Dart/Go/Swift 生产代码改动，仍新鲜复跑）：flutter analyze = No issues found；flutter test --dart-define=DISABLE_REMOTE_IMAGES=true = 336/336；cd native && go test -race -count=1 ./... = ok core 41.3s。
- 文档：tasks.md 新增 Task 10h[x] 并把 10f 遗留条改指 10h；AGENTS.md 新增「Android 16 模拟器投屏冒烟」操作小节（冷启命令/快照与内存坑/slirp 多播限制/取证手段），投屏章 Android 入口条补 10h 实证。
- Files changed: AGENTS.md、.trae/specs/ios-screen-cast/{tasks,progress}.md（仅文档；APK/.so/截图均 gitignored）。
- 收尾：模拟器已关闭；ios/Podfile.lock 保持 untracked；git 工作树仅文档改动。
- Next steps：10b/10d/10g 仍全部外部阻塞（Apple 审批、同 WiFi 真机电视、乐播商务）。具备 Android 真机+同 WiFi 电视时按 AGENTS.md 冷启/装机流程执行 TR-10.2（多播发现、Range/206、Seek/音量/切集全链路，按需评估 MulticastLock 接收 NOTIFY）；iOS entitlement 下发后按 Round 16 模式②开启多播并合并同一机房窗口回归。

## Round 18

- 任务选择：Task 1–9、Issue 3、10a/10c/10e/10f/10h 已关闭；10b（Multicast entitlement 审批）、10d（真实电视硬件）、10g（乐播商务）仍外部阻塞。本轮新增并完成 Task 11「断开投屏后从电视进度续播本机」，落定 spec Open Question 3。纯 Dart TDD，零 Go/Swift 改动。
- 产品决策：默认行为不变（断开投屏后本机保持暂停，不误放）；续播为投屏控制面板内的显式 opt-in 开关「断开后本机续播」，偏好持久化。仅用户显式点「断开投屏」触发；离开播放页的 `CastService.dispose` 不触发，避免离场幽灵续播。
- 实现（TDD 四循环）：① `lib/local_store.dart` 新增 `castResumeOnDisconnect`（key `castResumeOnDisconnect`，默认 false）+ `setCastResumeOnDisconnect`，走既有 `_queue` 串行写并 `_notify`；TR-11.1 两例（默认关+重启保持）。② `lib/cast/cast_service.dart` 新增 `CastDisconnectOutcome{episodeIndex,position,duration?}`，`disconnect()` 由 `Future<void>` 改 `Future<CastDisconnectOutcome?>`：在 `_shutdownClient` **之前**快照 `_index/_position/_duration`，空闲（idle 且无 client）与连接未完成（`_index<0`）返回 null；TR-11.2 四例。③ `lib/playback_session.dart` 新增 `resumeAfterCasting({episodeIndex,position})`：closed/未 ready/非法 index 静默 no-op；同集 `endBoost`+`_health.reset` 后 seek+play+重断言 `_playIntent`+`_syncDanmaku`（不重建借用的 Go 会话）；跨集复用 `play(index,position:)` 换集链路；TR-11.3 四例。④ 面板（`lib/ui/cast/cast_sheets.dart`）加 `ListenableBuilder`+`SwitchListTile.adaptive` 开关（sheet 高 .48→.52），`showCastControlSheet` 增 `store`/`onDisconnected` 参数，`_disconnect()` 在 `Navigator.pop` 前回调快照（Stop 在途导致面板被关也不丢回调）；竖屏 `portrait_player_page.dart`、横屏 `landscape_player_page.dart` 两播放页接线，经顶层 helper `resumeLocalPlaybackAfterCast` 做偏好门控；TR-11.4 四例。
- 测试时序坑（已写入 AGENTS.md）：store 在 widget 测试 `setUp` 的真实 async zone 经 `openStore()` 构建，`_writes` 链是真实 zone 已完成 future；在 `testWidgets` fake-async zone 内直接 `await store.setX()` 会永久挂起（fake 时钟无人推进），直接调面板 onChanged 后 `pump()` 也观察不到写入。解法：`await tester.runAsync(() async { onChanged(true); await Future<void>.delayed(Duration.zero); })` 在真实事件循环完成写链，再 `tester.pump()` 重建开关；连接态 CastService 有 1s 轮询 Timer，全程禁用 pumpAndSettle。清理了上一会话遗留的 DIAG print/直接 setter 调试行与多余 import。
- 质量门全绿：flutter analyze = No issues found；flutter test --dart-define=DISABLE_REMOTE_IMAGES=true --coverage = 350/350（Round 17 基线 336 +14：local_store 2、cast_service 4、playback_session 4、cast_control_sheet 4）；lcov 核验本轮新增行零未覆盖（cast_sheets.dart 整文件 305/305 全覆盖；其余文件既有未覆盖防御分支非本轮 diff）；cd native && go test -race -count=1 ./... = ok core 40.6s。
- 文档：tasks.md Task 11 标 [x] 并写完成证据；spec.md Open Question 3 标 [x] 记决策、FR-12 改为引用 opt-in 策略；AGENTS.md 投屏章新增「断开后续播（Task 11）」与「widget 测试写 LocalStore 的时序坑」两条。
- Files changed: lib/local_store.dart、lib/cast/cast_service.dart、lib/playback_session.dart、lib/ui/cast/cast_sheets.dart、lib/ui/player/{portrait,landscape}_player_page.dart、test/{local_store,cast/cast_service,playback_session,ui/cast/cast_control_sheet}_test.dart、AGENTS.md、.trae/specs/ios-screen-cast/{tasks,spec,progress}.md。
- 收尾：无 pbxproj/workspace 改动；ios/Podfile.lock 保持 untracked。
- Next steps：10b/10d/10g 仍全部外部阻塞（Apple Multicast entitlement、同 WiFi 真机电视、乐播商务）。Task 11 的真机 loopback 冒烟（虚拟电视断开→本机从电视进度续播）可选，TR-11.1~11.4 已全部由单测/widget 测试覆盖；具备硬件窗口时可并入 10d 一并回归。

## Round 19

- 任务选择：Task 1–9、Issue 3、Task 11、10a/10c/10e/10f/10h 已关闭；剩余 `[ ]` 项 10b（Apple Multicast entitlement 审批）、10d（同 WiFi 真机电视硬件）、10g（乐播商务报价）全部外部阻塞。本轮新增并完成 Task 12「手动输入投屏设备地址（绕开 SSDP 多播发现）」，落定 spec 最后一个 Open Question，且把 10b 与 10d 解耦——直连 renderer 描述 URL 零多播，真机电视可借既有 token 局域网出口在无 entitlement 条件下验证。纯 Dart TDD，零 Go/Swift/entitlement 改动，不改变 loopback 与既有 SSDP 行为。
- 实现（TDD 四循环，RED→GREEN）：① `lib/cast/cast_protocol.dart` 新增常量 `defaultManualRendererPort=18080` 与纯函数 `parseManualDescriptionUrl(input,{defaultPort})`：归一裸 host / host:port / host:port/path / http(s):// 形态为绝对描述 URL，裸 host 补 18080 + `/description.xml`；空白、内嵌空白、非数值/越界端口、非 http(s) scheme、含 @/?/# 或空 authority 返 null；9 例单测。② `lib/cast/cast_discovery.dart` 把 `_ensureFetcher()` 从 `_ensureTransport()` 拆出（后者改为调用前者），新增 `resolveManualRenderer(Uri)`：只建 HTTP fetcher、**绝不绑定 SSDP socket**，取描述→`parseDeviceDescription`→按 UDN 去重并入 `_devices` 并 `_safeNotify`；非 MediaRenderer 返 null、disposed 返 null、fetch 失败向上抛；4 例单测。③ `lib/cast/cast_service.dart` 新增 `addManualRenderer(Uri)`：try/catch 吞一切异常返 null，**不改任何连接状态**（弹窗局部动作），设备随后走唯一既有 `connect()` 路径，LAN/loopback 处理与发现设备完全一致；3 例单测。④ `lib/ui/cast/cast_sheets.dart` 设备列表弹窗 Column 底部（Expanded 之外，扫描/列表/空态均可达）加 `_manualFooter`（分隔线+「手动输入地址」TextButton）与 `_ManualAddressDialog`：TextField（autofocus、url 键盘、done 动作同提交）、解析中 spinner + 按钮禁用、格式错误/不可达两条中文内联提示、成功 `Navigator.pop(device)` 后复用 `_connect`；4 例 widget 测试。
- 关键调试结论（widget 测试时序，已写入 AGENTS.md）：失败用例「不可达地址→取消」一度卡在对话框不消失。安全插桩（无 throw 的 DIAG）实证：取消点击始终命中且 onPressed 已触发，真正原因是 `showDialog` 路由 pop 后仍播放 **150ms 反向过渡动画**（Flutter `DialogRoute` 默认 transitionDuration=150ms，reverse 同值），动画结束前路由不离开 widget 树、`find` 继续命中；而弹窗下层扫描态 `CircularProgressIndicator` 无限刷帧，**不能用 `pumpAndSettle`**。解法：pop 后 `pump()` 起帧再 `pump(Duration(milliseconds:200))` 推进整段过渡。对照组「打开后只零时长 pump() 就取消」一帧即消失，是因为入场动画停在 value 0、reverse 立即完成——两种时序均为框架正确行为。另补 `tester.testTextInput.receiveAction(TextInputAction.done)` 覆盖键盘提交回调，消除本轮新增行最后一个未覆盖点。
- 质量门全绿：flutter analyze = No issues found；flutter test --coverage --dart-define=DISABLE_REMOTE_IMAGES=true = 370/370（Round 18 基线 350 +20：protocol 9、discovery 4、service 3、widget 4）；lcov 核验本轮新增/改动行零未覆盖（cast_service.dart 残留未覆盖行全在既有 connect/_next 的 LAN 错误分支，非本轮 diff）；cd native && go test -race ./... = ok core 40.5s（无 Go 改动仍新鲜复跑）。
- 文档：tasks.md Task 12 标 [x]（Round 19 完成）并按 TR-12.1~12.5 写完成证据；spec.md Open Question 手动地址条标 [x] 记决策与解耦价值；AGENTS.md 投屏章新增「手动输入设备地址」条（架构边界 + 对话框过渡动画测试坑）。
- Files changed: lib/cast/{cast_protocol,cast_discovery,cast_service}.dart、lib/ui/cast/cast_sheets.dart、test/cast/{cast_protocol,cast_discovery,cast_service}_test.dart、test/ui/cast/cast_sheets_test.dart、AGENTS.md、.trae/specs/ios-screen-cast/{tasks,spec,progress}.md。
- 收尾：无 pbxproj/workspace 改动；ios/Podfile.lock 保持 untracked；工作树干净。
- Next steps：10b/10d/10g 仍全部外部阻塞，但 Task 12 已把 10d 对 10b 的依赖解除——一旦有同 WiFi 真实 DLNA 电视，可在无 Multicast entitlement 情况下手动输入其描述地址，经 token 局域网出口验证 Range/206 数据面与 Seek/播放/暂停/切集/音量控制面（TR-10.2 手动路径版）；entitlement 下发后再补 SSDP 自动发现（10b），乐播商用集成（10g）维持三前置约束。

## Round 20

- 任务选择：Task 1–12、Issue 3、10a/10c/10e/10f/10h 已关闭；10b（Apple Multicast entitlement 审批）、10d（同 WiFi 真机电视硬件）、10g（乐播商务报价）仍全部外部阻塞，真机在手但无第二台电视，10d 端到端不可自主完成。本轮选可自主交付的质量债：Round 19 lcov 残留的 16 行未覆盖——全部是 LAN 投屏（真实电视路径 10d 将要走的路径）的失败/竞态资源清理守卫，新增并完成 Task 13「LAN 投屏失败/竞态清理路径测试补盲」。纯测试改动，零生产代码/Go/Swift 变更。
- 覆盖缺口盘点（`flutter test --coverage` + lcov awk 审计）：`cast_service.dart` 12 行（connect 侧 L238/253/264-265/279/284/288，_next 侧 L588-589/600/608/614）+ `virtual_tv_debug_page.dart` 4 行（`_stopLanExit` catch L242-245），均为 grant 撤销/cast-owned 会话 release/0.0.0.0 出口关停分支。
- 实现（测试先行，11 例新测试）：① `test/cast/cast_service_test.dart` 的 `_CastRepository` 增 `lanOpenGate`（Completer）接缝（记录 target 后挂起，模拟 grant in-flight），新增顶层 `waitUntil`（真实事件循环轮询调用记录的 helper）；`lan exit casting` 组补 10 例——connect 6 例：不可投屏加密 plan（resolveFallback）关停出口且不发 grant、cast-owned plan 下 castLanOpen 失败释放会话并关停、grant/setUri/play pending 中 disconnect 的令牌撤销与会话释放、渲染器 setUri 失败释放 cast-owned 会话；_next 4 例：grant/setUri/play pending 中断开撤销新 grant（token2）并释放新会话、渲染器失败时撤销新 grant 且保留当前投屏（token1 不撤销、lanStop=0、lanMode 仍 true、index 不变）。② `test/ui/cast/virtual_tv_debug_page_test.dart` 的 `_LanRepository` 增 `stopError` 接缝，补 1 例：停止出口失败 → 错误内联展示、endpoint 保留、停止按钮可重试、故障清除后再次停止回到未运行。
- 调试结论（已写入 AGENTS.md）：gate 接缝必须在 `connect()` 成功后再安装——初版把 lanOpenGate 装在 connect 前，connect 自身的 castLanOpen 永久挂起导致 30s 超时；pending 中断开后 `_shutdownClient` 已把 `_index` 复位为 -1，断开口的断言应聚焦令牌/会话释放，不能再断言 episodeIndex。
- 质量门全绿：flutter analyze = No issues found；flutter test --coverage = 381/381（Round 19 基线 370 +11）；lcov 核验 `lib/cast/` 与 `lib/ui/cast/` 全部 10 个文件零未覆盖行（16 行缺口闭合）；cd native && go test -race -count=1 ./... = ok core 40.8s（无 Go 改动仍新鲜复跑）。
- 文档：tasks.md 新增 Task 13[x] 并按 TR-13.1~13.3 写完成证据；AGENTS.md 投屏章质量门条目补 Task 13 全覆盖状态与 gate 接缝测试模式。
- Files changed: test/cast/cast_service_test.dart、test/ui/cast/virtual_tv_debug_page_test.dart、AGENTS.md、.trae/specs/ios-screen-cast/{tasks,progress}.md（仅测试与文档；零生产代码改动）。
- 收尾：无 pbxproj/workspace 改动；ios/Podfile.lock 保持 untracked。
- Next steps：10b/10d/10g 仍外部阻塞。真机 iPhone（00008110-001A40DA01D9401E）在手，后续会话可选做 Task 11（断开续播）与 Task 12（手动地址，可对 127.0.0.1:18080 虚拟电视走完全部手动路径）的真机 loopback 冒烟补证；具备同 WiFi 真电视时按 Task 12 手动地址路径在无 Multicast entitlement 条件下执行 TR-10.2，本轮补齐的清理守卫测试为该路径的资源不泄漏提供单测背书。

## Round 21（Spec Phase，规划轮，零生产代码改动）

- 输入：用户两个真机问题——① iOS 无法发现真实 DLNA 电视，要求实现真正的搜索/发现/投屏并落实局域网组播权限；② 投屏后只听到声音，播放页仍是本机播放器画面，再进「投屏虚拟电视」显示已停止/看不到画面，要求能在该页验证视频在播。
- 现状核查（只读）：
  - 问题1：`cast_discovery.dart` 双重硬默认锁死 loopback——`defaultSsdpTargetsForPlatform()` iOS 仅返回 `127.0.0.1:19001`，`IoCastSsdpTransport.create` 默认 `enableLinkLocalMulticast ?? !Platform.isIOS`（iOS=false），生产 `CastDiscovery()` 用无参工厂无任何多播接线；全仓无 `joinMulticast` 调用（发现模型靠 M-SEARCH 单播应答，Android R16 已验证）；`ios/` 下不存在任何 .entitlements，pbxproj 无 `CODE_SIGN_ENTITLEMENTS`（自动签名、Team 3MF33VYS33）；Info.plist 已有 NSLocalNetworkUsageDescription、NSBonjourServices(_ssdp._udp)、NSAllowsLocalNetworking。数据面已就绪：Go `cast_lan_exit.go` 用 net.InterfaceAddrs 枚举真实 LAN IP，CastService LAN 分支（castLanStart/Open/grant/SetAVTransportURI）R14/R20 已建成且单测全覆盖；Task 12 手动地址路径可不依赖 entitlement 直连真电视。
  - 问题2：bridge 晚绑定代码路径（addView 绑 currentPlayer + 最新 snapshot）静态看正确但无原生测试覆盖；确认一个真实缺陷候选——`CastAVPlayerEngine` 的 item.status KVO 闭包在 AVFoundation 内部队列触发，`handleItemStatus` 跨线程读写 `wantsToPlay` 且非主线程调 `player.play()`，与 main 队列 load/play 块竞争；readyToPlay 早于 Play 到达时状态机显式把 transitioning 改写为 STOPPED，可解释「有声但徽标已停止」。Dart 侧 `_running` 靠 EventChannel onListen 即时事件翻转，另有页面初帧 idle 窗口；无控制面板直达调试页入口（需 我的→设置→诊断 三级导航）；冷启动不自举接收器（flag 开但接收器未起的无头歧义）。
  - 工程注入方案：`ios/Flutter/Debug.xcconfig`/`Release.xcconfig` 已存在且被 pbxproj baseConfigurationReference 引用，可用 xcconfig 设 CODE_SIGN_ENTITLEMENTS，遵守「不提交 pbxproj」约定。
- 规划产出：spec.md 增 G8/G9、FR-14~18、NFR-7/8、AC-11~18（8 条新验收标准，标注 programmatic/human-judgment 与外部阻塞）、3 条新 Open Question（门户申请人/合入策略、冷启动挂载点、自检卡可见范围）、Critical Files 增补 5 项；tasks.md 追加 Task 14~19（14 entitlement+权限通道、15 物理多播发现模式与降级 UX、16 引擎主线程硬化+晚绑定回归[建议首个实施、无外部阻塞]、17 健康自检+重绑+面板直达、18 冷启动自举、19 真机验收 19a 无阻塞/19b 外部阻塞），并给 10b/10d 加 R21 衔接注记（保留历史不关闭）。
- 关键决策：物理多播启用三条件全真门控（iOS 平台判定 + entitlement 生效 + 本地网络 granted），缺一律回退 loopback-only（R10 socket 饥饿教训）；entitlement 审批是唯一外部阻塞，代码与测试先行交付；问题 2 修复以运行时取证确认为准，Task 17 的健康自检同时作为取证工具；19b 未满足条件前保持 [ ] 不推测关闭。
- Files changed: 仅 `.trae/specs/ios-screen-cast/{spec,tasks,progress}.md`；零源码/Go/Swift/工程文件改动；工作树仍只有 untracked ios/Podfile.lock。
- Next steps：实施轮建议先做 Task 16（无外部阻塞、直接修问题 2），并行可启 Task 14；用户侧需确认 Apple Developer 门户 Multicast capability 申请人与审批排期；真机 19a 验收随时可在在手 iPhone 上执行。

## Round 22（Implementation，Task 16：问题 2 核心修复，纯 Swift + 宿主 XCTest）

- 任务选择：R21 规划轮已落 Task 14~19。按 tasks.md「建议首个实施、无外部阻塞」选 **Task 16（CastAVPlayerEngine 主线程状态机硬化与晚绑定回归）**，直接修用户问题 2（投屏后有声、再进虚拟电视显示已停止/无画面）。问题 1 的 Task 14/15 留后续轮次；真机取证 19a 依赖本轮代码。
- 根因（静态确认+测试固化）：`CastAVPlayerEngine` 的 item.status/duration/timeControlStatus/rate 四类 KVO 闭包由 AVFoundation 私有队列回调，旧代码在闭包内直接读写 `wantsToPlay` 并跨线程调 `player.play()`，与主线程 load/play 块存在数据竞争；readyToPlay 早于 Play 意图可见时，transitioning 被改写为 STOPPED 且后续无新 KVO 可恢复，形成「声音在播、徽标已停止」楔死。
- 实现（RED→GREEN，先写 23 例失败的宿主测试再补生产代码）：
  - 新增 `ios/Runner/CastReceiver/CastPlaybackStateMachine.swift`：无 AVFoundation/无线程的纯值类型决策核，引擎边缘把 AVPlayer 枚举映射为 `CastItemStatus`/`CastTimeControlStatus`；`wantsToPlay` 主线程独占；ready 早于 Play→STOPPED 静息且后续 intentPlay 立即恢复 PLAYING；Play 早于 ready→ready 时返回 reassert action 引擎补 `player.play()`；failed 闪烁在有 Play 意图时保持 TRANSITIONING；显式 Pause/Stop 对迟到 KVO 粘性不被复活。
  - 重构 `CastAVPlayerEngine.swift`：KVO 闭包只映射载荷并 `DispatchQueue.main.async` 回主线程；`publish(_:)` 加 `dispatchPrecondition(.onQueue(.main))`，快照经 NSLock 发布；移除引擎内 `wantsToPlay`，全部决策走状态机；公共协议 `CastMediaEngine` 与方法签名零变化。
  - 新增 `CastReceiverViewRegistry.swift`（Flutter/UIKit 无关，仅 Foundation+AVFoundation）：类约束泛型 `CastReceiverViewRegistry<Surface: AnyObject & CastPlayerSurface>`（Swift 6 下 NSHashTable.weakObjects 不接受协议存在体，编译实证），弱表持有 surface，add 即绑当前活 player 并首帧推送当前 snapshot（晚绑定），rebindAll/detachAll/flush/surfaceCount。
  - `CastReceiverBridge.swift` 删除自有弱表与 attach/detach 逻辑，全部委托 registry；`CastTVPlatformView` 实现 `CastPlayerSurface`；`CastTVScreen.setPlayer` 在 videoContainer bounds 非零时立即同步 playerLayer.frame（晚挂载黑帧硬化），零 bounds 仍由 layoutSubviews 兜底。
- 测试基建（随 git 提交，区别于既有 gitignored harness）：新增 `ios/CastReceiverHostTests/` SwiftPM 包（Package.swift + 2 个 XCTest 文件 23 例；Sources/.build/.swiftpm 本地 gitignore）+ `scripts/run_cast_receiver_host_tests.sh`（每次从 `ios/Runner/CastReceiver` 拷 8 个 Flutter-free 生产文件后 `swift test`）。状态机 17 例覆盖全部竞态时序与字段边界，注册表 6 例覆盖晚绑定首帧、remove 解绑、弱表 dispose 无残留、rebind/flush 广播、detachAll。
- 质量门全绿：`scripts/run_cast_receiver_host_tests.sh` = 23/23；旧 gitignored harness 拷新 8 文件 `swift build` 成功且 `flutter test build/verify/cast-receiver-macos/probe_test.dart` 4/4；iOS 模拟器 `swiftc -typecheck`（全 10 个 CastReceiver 文件含 Flutter 依赖两文件）OK；`flutter analyze` 0 issue；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 381/381（零 Dart 生产改动）；`cd native && go test -race -count=1 ./...` ok 40.7s。
- 工程：pbxproj 仅 8 行纯增量（DCAA/DCAB …09/10 两文件四处登记），无签名/工作区改动；`ios/Podfile.lock` 保持 untracked；CastReceiverHostTests/Sources 与 .build 经包内 .gitignore 排除。
- Files changed: ios/Runner/CastReceiver/{CastPlaybackStateMachine,CastReceiverViewRegistry}.swift（新）、{CastAVPlayerEngine,CastReceiverBridge,CastTVPlatformView}.swift（改）、ios/CastReceiverHostTests/（新测试包）、scripts/run_cast_receiver_host_tests.sh（新）、ios/Runner.xcodeproj/project.pbxproj、AGENTS.md、.trae/specs/ios-screen-cast/{tasks,progress}.md。
- Next steps：TR-16.4 真机人眼复核并入 Task 19a（先投屏出声→离开→再进调试页，预期画面实时+徽标「播放中」+位置推进）；下一轮可启 Task 14（Multicast entitlement 工程化+权限通道，问题 1 的无阻塞代码部分）或 Task 17（健康自检卡/一键重绑/面板直达，依赖本轮 registry 的 rebindAll）。

## Round 23

- 完成 Task 14（iOS Multicast entitlement 工程化与原生局域网权限通道），问题 1 的无外部阻塞代码部分收口；TR-14.1/14.2/14.3 满足，TR-14.4 真机弹窗留 Task 19。问题 2 已在 Round 22（Task 16）修复，本轮不重复。
- 工程开关默认关：新增 `ios/Runner/Runner.entitlements`（仅 multicast 单键），`Debug/Release.xcconfig` 经 `#include? "CastMulticast.local.xcconfig"` 可选注入 `CODE_SIGN_ENTITLEMENTS`；本地开关 gitignored，`.example` 模板随仓；开关缺失/存在双向实证（无文件两配置均无 CODE_SIGN_ENTITLEMENTS，有文件均指向 Runner.entitlements），审批落地前主干零 entitlement 可自动签名。
- 原生实现：`CastLanPermissionProbe.swift`（Flutter-free，入宿主 SwiftPM）——dlsym 动态解析 SecTask 私有 SPI 读 entitlement（符号缺失安全降级），NWConnection UDP link-local 探针推断本地网络授权（classify 静态可测、cancel 后不回调、10s 超时 undetermined），controller NSLock 缓存+新请求取消在途探针；`CastLanPermissionChannel.swift`（唯一 import Flutter）注册 `duanju/cast-lan-permission`，主线程回派，未知方法 FlutterMethodNotImplemented；AppDelegate 同 duanju/device 范式注册。
- Dart 实现：`lib/cast/cast_lan_permission.dart` 权限枚举/值相等 capabilities（physicalMulticastAllowed 双门禁）/可注入通道，非 iOS 短路 unrestricted 且不触通道。
- 测试：Dart +11 例（lcov 31/31 行零未覆盖）；Swift 宿主 XCTest +10 例，全套 33/33；host 脚本 PRODUCTION_FILES 增至 9 文件。
- 质量门：修复新测试的 equal_elements_in_set 警告（空集 `..add` 替代重复元素集合字面量）后 `flutter analyze` 0 issue；`flutter test --coverage` 392/392；`go test -race -count=1 ./...` ok 41s；CastReceiver `swiftc -typecheck` + AppDelegate `-parse` 通过；pbxproj/entitlements plutil OK。上轮已过整包真机构建（build_ios.py，Runner.app + unsigned IPA）。
- 提交卫生：pod install 注入的 ~115 行 Pods_* 噪声与 workspace Pods.xcodeproj 引用先 `git restore` 再只重登 8 行 Cast 引用（DCAA/DCAB …0011/…0012 四处），最终 pbxproj diff 精确为 8 行纯增量；`ios/Podfile.lock` 保持 untracked，本地 xcconfig 被 gitignore。
- Files changed: 新 `lib/cast/cast_lan_permission.dart`、`test/cast/cast_lan_permission_test.dart`、`ios/Runner/CastReceiver/{CastLanPermissionProbe,CastLanPermissionChannel}.swift`、`ios/CastReceiverHostTests/Tests/CastReceiverCoreTests/CastLanPermissionProbeTests.swift`、`ios/Runner/Runner.entitlements`、`ios/Flutter/CastMulticast.local.xcconfig.example`；改 `ios/Flutter/{Debug,Release}.xcconfig`、`.gitignore`、`ios/Runner/AppDelegate.swift`、`ios/Runner.xcodeproj/project.pbxproj`、`scripts/run_cast_receiver_host_tests.sh`、`AGENTS.md`、spec.md、tasks.md。
- 外部阻塞：Apple 门户 Multicast Networking capability 人工审批（申请人/排期待业务侧确认），代码全部先于审批交付。
- Next steps：Task 15（selectDiscoveryMode 纯函数真值表 + IoCastSsdpTransport physicalLan 模式 joinMulticast + 权限降级中文空态），随后 Task 17/18，真机端到端收口于 Task 19。

## Round 25（Implementation，Task 17：播放健康自检卡 + 一键画面重绑，Swift + Dart）

- 任务选择：接续 Round 24（Task 15 物理多播发现已交付），本轮做 Task 17——直接对应用户问题 2（投屏出声后进调试页显示「已停止/无画面」）的可观测与自愈能力。TR-17.1/17.2 为本轮目标；TR-17.3（控制面板直达入口）拆为 Issue 4，TR-17.4 真机复核留 Task 19a。
- 实现（Swift→Dart→测试，RED→GREEN）：
  - Swift：`CastPlayerSurface` 协议增 `castLayerHealth() -> (ready, width, height)`；`CastReceiverViewRegistry.layerHealthSummary()` 聚合 viewCount/readyCount/首个 surface 的 layer 尺寸；`CastTVScreen.layerHealth()` 读 `playerLayer.isReadyForDisplay` 与 bounds；`CastReceiverBridge` 增 `playbackHealth` handler（receiver running + activeEngine 的 currentItem/item.status/timeControlStatus/rate + registry 层健康汇总，engine 缺失时 engineMounted=false 提前返回）与 `rebindViews` handler（`registry.rebindAll()` + `flushStatus()`）。
  - Dart：`CastPlaybackHealth` 模型 11 字段全 safe default + `layerReady`/`hasLayerSize` getter + `fromJson` 缺省兜底；`VirtualReceiverHost.playbackHealth()`/`rebindViews()`；`virtual_tv_debug_page.dart` 增「播放自检」卡（接收器/引擎挂载/媒体项/项状态/播放控制/画面层就绪/画面层尺寸七行 + 刷新按钮 + 「重新绑定画面」FilledButton，运行中才可用，七项信号全中文）。
  - 关键修 bug：初版 `_onRebindViews` 调 `_refreshHealth()`，而 `_refreshHealth` 有 `_healthBusy` 守卫——`_onRebindViews` 已置 `_healthBusy=true`，导致刷新被守卫吃掉。重构为 `_fetchHealth()`（无守卫的工作方法）+ `_refreshHealth()`（守卫后调 `_fetchHealth`），`_onRebindViews` 重绑后直接 `_fetchHealth()`。
- 测试：`virtual_receiver_host_test.dart` +4 例（playbackHealth 全字段解码、空 payload 兜底、错误透出、rebindViews 通道调用）；`virtual_tv_debug_page_test.dart` +9 例（空态提示、七信号渲染、重绑调用+刷新、接收器关闭时按钮禁用、Platform 异常/非 Platform 异常透出、重绑 Platform/通用异常不刷新、failed/unknown 项状态标签、waiting 播放控制标签）；`_FakeHost` 增 `playbackHealthResult`/`playbackHealthError`/`rebindError` 接缝，`rebindCalls`/`playbackCalls` 计数；`CastReceiverViewRegistryTests.swift` 的 `FakeSurface` 实现 `castLayerHealth`。
- 质量门全绿：`flutter analyze` 0 issue；全量 `flutter test --coverage` 431/431（Round 24 基线 417 +14）；`virtual_receiver_host.dart` 与 `virtual_tv_debug_page.dart` lcov 零未覆盖行；`go test -race -count=1 ./...` ok 40.5s；Swift 宿主 XCTest 33/33；`swiftc -typecheck` CastReceiver 全文件通过；pbxproj/workspace 零改动（三个 Swift 文件均已在 Task 16 入工程），`ios/Podfile.lock` 保持 untracked。
- 提交：`d727859 feat(cast): add playback health self-check and view rebind to virtual TV`。
- Files changed: ios/Runner/CastReceiver/{CastReceiverBridge,CastReceiverViewRegistry,CastTVPlatformView}.swift、ios/CastReceiverHostTests/Tests/CastReceiverCoreTests/CastReceiverViewRegistryTests.swift、lib/cast/virtual_receiver_host.dart、lib/ui/cast/virtual_tv_debug_page.dart、test/cast/virtual_receiver_host_test.dart、test/ui/cast/virtual_tv_debug_page_test.dart、.trae/specs/ios-screen-cast/tasks.md。
- Next steps：Task 18（冷启动幂等自举）或直接 Task 19a（真机复核：开启虚拟电视→离开→投屏出声→再进调试页，健康自检七项 + 徽标「播放中」+ 位置推进，验证重绑恢复出画）；Issue 4（控制面板「查看虚拟电视」直达入口）为体验增量可随时插做。

## Round 26（Implementation，Task 20：无多播授权的局域网单播清扫发现，用户问题 1）

- 任务选择：接续 Round 25（Task 17 健康自检），本轮完成 Task 20——直接对应用户问题 1（无法发现真实 DLNA 设备）。核心洞察：**单播 UDP M-SEARCH 只需本地网络隐私授权，不需要 Apple Multicast entitlement**。在 entitlement 审批（外部阻塞）落地前，对手机 /24 子网 1900 端口做单播清扫即可发现真实电视。Task 16/17 已修复用户问题 2（投屏有声但调试页显示已停止），代码层验证完毕，真机复核留 Task 19a。
- 实现（Dart + Go，RED→GREEN）：
  - `cast_discovery.dart`：新增 `CastDiscoveryMode.physicalLanUnicast`；`selectDiscoveryMode` 三态真值表——iOS granted 无 entitlement→unicast sweep，denied/undetermined→loopbackOnly，双门禁→physicalLan（多播+清扫双保险）；`IoCastSsdpTransport` physical 两模式均绑 `0.0.0.0`，unicast 模式不 joinMulticast、对 /24 主机逐发单播 M-SEARCH（失败逐台吞掉）+ 1.2s 第二轮 Timer（dispose 可靠取消）；新增 `selectPreferredLanIPv4`（物理 Wi-Fi/有线优先、RFC1918 优先、排除虚拟/隧道/蜂窝接口）与 `castSweepPrefixLength`（10.0.0.0/8 自适应 /22，其余 /24，上限 /20）。
  - `cast_lan_exit.go`：源地址选择与 Dart 同策略——`defaultCastLanListIfaces`（枚举 UP 非 loopback 接口）、`defaultCastLanRouteIPv4`（UDP 拨号查系统路由源，不发包）、`pickCastLanIPv4`（四档排名）、`castLanAdvertiseHost`（路由源→接口排名→127.0.0.1 兜底）。**修复真机缺陷**：虚拟隧道地址（utun）可能排在 Wi-Fi（en0）前，导致电视回连 URL 指向不可达子网。
  - 空态文案：`multicastEntitlementMissing` 改为「未获多播授权，已自动单播搜索同网段设备，也可手动输入地址」。
- 调试结论：Go 侧 `defaultCastLanListIfaces`/`defaultCastLanRouteIPv4` 的 OS 级错误路径（`net.Interfaces()`/`net.Dial()` 失败）无法单测，属基础设施接缝，经 `TestCastLanDefaultSeamsSmoke` 冒烟验证；纯逻辑函数（`pickCastLanIPv4`/`castLanPrivateIPv4`/`castLanUsableIPv4`/`castLanDeniedIface`/`castLanAdvertiseHost`）100% 覆盖。
- 质量门全绿：`flutter analyze` 0 issue；全量 `flutter test` 462/462；`cast_discovery.dart`/`cast_lan_permission.dart`/`cast_protocol.dart` lcov 零未覆盖行；`go test -race -count=1 ./...` ok 40.3s；Swift 宿主 XCTest 33/33（含晚绑定首帧 PLAYING 测试）；`python3 scripts/build_ios.py` 整包真机构建成功（Runner.app 78.2MB + unsigned IPA）。
- 用户问题 2 状态：Task 16（CastAVPlayerEngine 主线程状态机硬化+晚绑定）与 Task 17（健康自检卡+一键重绑）已交付并通过宿主 XCTest（`testLateBoundSurfaceReceivesLivePlayerAndPlayingSnapshotImmediately`）与 Dart widget 测试覆盖。真机复核（先投屏出声→离开→再进调试页，验证画面实时+徽标「播放中」+健康自检七项）留 Task 19a，需真机在手执行。
- Files changed: lib/cast/cast_discovery.dart、lib/ui/cast/cast_sheets.dart、native/core/cast_lan_exit.go、native/core/cast_lan_exit_test.go、test/cast/{cast_discovery_mode,cast_discovery,cast_io_transport,cast_service}_test.dart、.trae/specs/ios-screen-cast/tasks.md。
- 收尾：pbxproj/workspace 改动 `git restore`（无新 Swift 文件）；ios/Podfile.lock 保持 untracked。
- Next steps：Task 19a 真机复核（投屏后再进调试页验证出画+播放中徽标+健康自检）；Task 19b 真实 DLNA 电视端到端（单播清扫发现→连接→投屏→Range 206→控制→断连清理）。

## Round 27（Implementation，Task 18：虚拟电视接收器冷启动幂等自举）

- 任务选择：Round 26 完成 Task 20（单播清扫发现）后，剩余可自主交付的高优先级任务为 Task 18（冷启动自举）。Task 19 需真机在手，Issue 4 为体验增量。Task 18 让用户开启虚拟电视后杀进程重启即可直接发现设备，无需每次先进入调试页。
- 实现（Dart，RED→GREEN，零 Go/Swift 改动）：
  - `lib/cast/virtual_receiver_host.dart`：新增顶层函数 `bootVirtualReceiverIfEnabled({required LocalStore store, required VirtualReceiverHost host, void Function(String)? log})`。三档早退：非 iOS 平台 → 零通道调用；`store.castVirtualReceiver == false` → 零通道调用；`host.isRunning() == true` → 跳过 start（幂等守卫）。仅在 flag 开且未运行时调用 `host.start()`；`start` 返回 false 或抛异常一律吞掉，经 `DiaryService.add` 记录「冷启动失败/异常」，绝不向上抛。`log` 参数可注入（默认 `DiaryService.add`），测试可直接断言诊断记录。
  - `lib/main.dart`：`_AppBootstrapState` 新增 `_castReceiverBootstrapped` 布尔守卫；`_initialize()` 在 `LocalStore.open` 成功后、`setState(store=local)` 前调用一次 `bootVirtualReceiverIfEnabled(store: local, host: VirtualReceiverHost())`。重试路径（`onRetry` 再次调用 `_initialize`）因守卫不会重复触发。函数内部已吞错，不影响 bootstrap 主流程。
- 调试结论：idempotency 用 `isRunning()` 守卫而非模块级 flag——前者还能覆盖「外部已启动（如调试页先开）后冷启动钩子再跑」的场景，避免重复 start；`_castReceiverBootstrapped` 守卫只管 Dart 侧 bootstrap 重试的重复调用。
- 质量门全绿：`flutter analyze` 0 issue；全量 `flutter test --coverage` 470/470（Round 26 基线 462 +8）；`virtual_receiver_host.dart` lcov 零未覆盖行；本轮无 Go/Swift 改动。
- Files changed: lib/cast/virtual_receiver_host.dart、lib/main.dart、test/cast/virtual_receiver_host_test.dart、.trae/specs/ios-screen-cast/tasks.md。
- 提交：`9247835 feat(cast): boot virtual tv receiver at startup when enabled`。
- Next steps：Task 19a（真机复核：开启虚拟电视→杀进程重启→播放页 TV 直接发现并投屏出声→再进调试页验证画面实时+播放中徽标+健康自检七项）；Task 19b（真实 DLNA 电视单播清扫发现→连接→投屏→Range 206→控制→断连清理）需真机+真电视。

## Round 28（Verification + Multicast Entitlement Activation，真机不可用）

- 任务选择：用户重提两个真机问题（① 无法发现真实 DLNA 设备；② 投屏有声但进虚拟电视显示已停止/无画面）。代码层修复已在 R22–R27 全部交付（Task 14/15/16/17/18/20），本轮做全量质量门复核 + 激活多播授权开关 + 整包构建验证，为真机安装做准备。
- 现状核查：
  - 物理 iPhone `00008110-001A40DA01D9401E` 状态 `unavailable`（未连接），无法执行 Task 19 真机端到端验收。
  - `ios/Runner/Runner.entitlements` 已提交（含 `com.apple.developer.networking.multicast=true`），但本地开关 `ios/Flutter/CastMulticast.local.xcconfig` 不存在（仅 `.example` 模板），导致 `CODE_SIGN_ENTITLEMENTS` 未注入、构建不携带多播授权。
  - `lib/cast/cast_discovery.dart` 遗留 R26 临时诊断 `debugPrint('[cast-iface] ...')`（注释标注「remove before commit」），未清理。
- 本轮动作：
  - 激活多播授权本地开关：`cp ios/Flutter/CastMulticast.local.xcconfig.example ios/Flutter/CastMulticast.local.xcconfig`（gitignored，仅本机生效）。`xcodebuild -showBuildSettings` 验证 `CODE_SIGN_ENTITLEMENTS = Runner/Runner.entitlements`（Debug 配置）。
  - 清理临时诊断：删除 `defaultLanIPv4()` 中两条 `debugPrint('[cast-iface] ...')`，`package:flutter/foundation.dart` 仍需（`ChangeNotifier`/`unawaited`），import 保留。
  - 整包构建：`python3 scripts/build_ios.py --core-only` → `DuanjuCore.xcframework` 成功；`python3 scripts/build_ios.py` → `Runner.app` 78.2MB + unsigned IPA 成功。
- 质量门全绿：
  - `flutter analyze` 0 issue
  - `flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 470/470
  - `cd native && go test -race -count=1 ./...` ok 40.6s
  - `scripts/run_cast_receiver_host_tests.sh` 33/33（含 `testLateBoundSurfaceReceivesLivePlayerAndPlayingSnapshotImmediately` 验证问题 2 修复）
  - `swiftc -typecheck` CastReceiver 全文件（含 Flutter 依赖）通过
- 用户问题 1 状态（真实 DLNA 发现）：代码层三路发现均已就绪——① `physicalLanUnicast`（iOS 有本地网络授权但无多播 entitlement 时自动启用，对 /24 子网 1900 端口单播清扫，无需 Apple 审批）；② `physicalLan`（双门禁通过时多播 + 清扫双保险，本轮已激活 entitlement 开关）；③ 手动输入地址（Task 12，完全不走 SSDP）。真机发现需设备在手后执行 Task 19b。
- 用户问题 2 状态（有声无画）：`CastAVPlayerEngine` 主线程状态机硬化（Task 16）+ 晚绑定注册表（Task 16）+ 健康自检/一键重绑（Task 17）已交付并通过宿主 XCTest。真机复核（先投屏出声→离开→再进调试页，验证画面实时+徽标「播放中」+健康自检七项）留 Task 19a。
- Files changed: `lib/cast/cast_discovery.dart`（删临时 debugPrint）、`ios/Flutter/CastMulticast.local.xcconfig`（新建，gitignored）、`.trae/specs/ios-screen-cast/{tasks,progress}.md`。
- Next steps：物理 iPhone 连接后执行 Task 19a（虚拟电视出画复核）+ Task 19b（真实 DLNA 电视单播清扫/多播发现→连接→投屏→Range 206→控制→断连清理）。Apple Developer 门户 Multicast Networking capability 审批仍为外部阻塞；审批落地前单播清扫路径可独立完成真实电视发现。

## Round 28

- 任务选择：用户反馈两个真机问题——① 投屏不能发现真实 DLNA 设备；② 投屏后有声无画、再进虚拟电视页显示已停止。代码层修复已在 R21–R27 全部交付（Task 14/15/20 多播+单播清扫发现、Task 16/17/18 引擎主线程状态机+晚绑定+健康自检+冷启动自举），但真机 iPhone（00008110-001A40DA01D9401E）仍 `unavailable`，Task 19 真机验收暂缓。本轮实施 Issue 4（投屏控制面板「查看虚拟电视」直达入口），直接服务问题 2 的验证路径——用户投屏后可从控制面板一键跳到虚拟电视调试页验证画面，不必绕 设置→诊断。
- 实现（纯 Dart，零 Go/Swift 改动）：`cast_sheets.dart` 的 `_CastControlSheet` 新增 `_virtualTvTile`（ListTile：TV 图标 + 标题「查看虚拟电视」+ 副标题「在本机虚拟电视页面验证投屏画面与播放状态」+ chevron）与 `_openVirtualTv`（`Navigator.push` 推 `MaterialPageRoute` → `VirtualTvDebugPage(store:)`），位于「断开后本机续播」开关下方，`castVirtualReceiverSupported` 门控（iOS-only）。导航不触碰 CastService，投屏会话、SOAP 轮询与电视端播放全程不受影响。
- 测试：`cast_sheets_test.dart` 新增 `CastControlSheet virtual TV entry` 组 2 例——iOS：入口出现、`ensureVisible` 滚入视口后点击、推入调试页（断言 `find.text('启用虚拟电视')`）、`cast.isConnected` 仍 true、`client.calls` 与导航前完全一致（无 stop/disconnect）；Android：入口不出现。mock 了 `duanju/cast-receiver` 方法通道（isRunning/start/stop/playbackHealth/rebindViews）与事件通道（初始 status），`AppScope(repository: FakeRepository())` 包在 `MaterialApp` 之上使推入路由可取 repository。
- 质量门：`flutter analyze` 0 issue；全量 `flutter test` 472/472（R27 基线 470 +2）；`go test -race -count=1 ./...` ok 40.5s；Swift 宿主 XCTest 33/33（状态机+晚绑定+注册表）。
- 关于用户两个问题的代码状态说明：
  - 问题 1（真实 DLNA 发现）：Task 14（entitlement 工程化+权限通道）、Task 15（physicalLan 多播模式）、Task 20（physicalLanUnicast 单播 /24 清扫，无需 multicast entitlement、仅需本地网络授权）已全部交付并被单测覆盖。三种发现模式（loopbackOnly / physicalLan / physicalLanUnicast）由 `selectDiscoveryMode` 按 iOS entitlement×本地网络授权双门禁纯函数选择，任一条件不满足确定性降级。真实设备验证（Task 19b）待真机 iPhone 连接后执行——当前设备列表仍 `unavailable`。
  - 问题 2（有声无画/后进页显示已停止）：Task 16（CastAVPlayerEngine 全部 KVO 闭包切主线程、`CastPlaybackStateMachine` 纯值状态机消除 `wantsToPlay` 数据竞争与 readyToPlay 早于 Play 的 STOPPED 楔死、`CastReceiverViewRegistry` 晚绑定首帧即活 player）、Task 17（playbackHealth 七项自检卡 + rebindViews 一键重绑）、Task 18（冷启动幂等自举）已交付，Swift 宿主 XCTest 33/33 覆盖状态机竞态与晚绑定。本轮 Issue 4 让用户可从控制面板直达调试页验证。真机复核（Task 19a）待设备连接。
- Next steps：真机 iPhone 连接后执行 Task 19a（无头投屏晚绑定复核：先投屏出声→再进调试页看画面/徽标/健康自检）与 19b（真实 DLNA 电视端到端：单播清扫发现/手动地址连接/Range 206/seek/暂停播放/下一集/音量/断开令牌撤销）；Apple Multicast entitlement 审批落地后 physicalLan 多播路径自动接管。


## Round 29（Implementation，问题 2 根因修复：移除 CastAVPlayerEngine 冗余 rate KVO）

- 任务选择：承接用户问题 2（投屏后有声但进虚拟电视页显示已停止/无画面）。R22 Task 16 已把所有 KVO 闭包切回主线程并引入纯值状态机，但真机症状仍存在。静态复盘 `CastAVPlayerEngine` 发现除 `statusObserver`（观察 `\.timeControlStatus`）外，还有一个 `rateObserver`（观察 `\.rate`），其闭包内读取 `player.timeControlStatus` 并派发 `handleTimeControl`——这是「声音正常但 UI 显示 stopped」的真正根因。
- 根因分析：`play()` 在主线程调用 `intentPlay()` 把 snapshot 置为 PLAYING，紧接着 `player.play()` 触发 AVFoundation 内部状态过渡。`rateObserver` 的 KVO 回调在 AVFoundation 私有队列到达时，`timeControlStatus` 可能仍短暂报告 `.paused`（rate 从 0→1 的过渡窗口期），随后 `DispatchQueue.main.async` 回主线程调用 `handleTimeControl(.paused)`，把刚设好的 PLAYING 覆盖回 PAUSED——声音继续（AVPlayer 实际在播），但 UI/健康自检读到 PAUSED/STOPPED。`statusObserver` 观察 `\.timeControlStatus` 本身已覆盖全部 play/pause/waiting 转换（rate 跨 0/1 时 timeControlStatus 必变），`rateObserver` 完全冗余且引入 stale-read 竞态。
- 修复（纯 Swift，单文件）：删除 `CastAVPlayerEngine` 的 `rateObserver` 属性、`init()` 中的 `player.observe(\.rate, ...)` 注册、`teardown()` 中的 `self.rateObserver?.invalidate()`；保留 `statusObserver`（`\.timeControlStatus`）作为 transport 状态唯一信源。加注释说明删除理由。
- 质量门全绿：
  - `scripts/run_cast_receiver_host_tests.sh` 33/33（CastAVPlayerEngine 在 PRODUCTION_FILES 内，随包编译）
  - `swiftc -typecheck` CastReceiver 全 10 文件（含 Flutter 依赖的 Bridge/PlatformView）通过
  - `flutter analyze` 0 issue
  - `flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 472/472
  - `cd native && go test -race -count=1 ./...` ok 40.0s
- 提交：`3b9bbcc fix(cast): remove redundant rate observer that clobbered PLAYING state`（仅 `ios/Runner/CastReceiver/CastAVPlayerEngine.swift`，+6/-6）。pbxproj/workspace 的 pod 集成噪声已 `git restore`，Podfile.lock 保持 untracked。
- 两个用户问题的当前状态：
  - 问题 1（真实 DLNA 发现）：Task 14/15/20 代码全部交付——`selectDiscoveryMode` 按 entitlement×本地网络授权双门禁选择 `loopbackOnly`/`physicalLanUnicast`（单播 /24 清扫，仅需本地网络授权、不需 multicast entitlement）/`physicalLan`（双门禁通过，多播+清扫）；手动输入地址（Task 12）完全绕开 SSDP。真机发现待 iPhone 连接后执行 Task 19b。
  - 问题 2（有声无画/后进页 stopped）：Task 16（主线程状态机+晚绑定）+ Task 17（健康自检+一键重绑）+ Task 18（冷启动自举）+ 本轮 rateObserver 移除。真机复核（先投屏出声→离开→再进调试页，验证画面实时+徽标「播放中」+健康自检七项）待设备连接后执行 Task 19a。
- Next steps：物理 iPhone `00008110-001A40DA01D9401E` 连接后执行 Task 19a（虚拟电视出画复核，含本轮 rateObserver 修复效果）与 19b（真实 DLNA 电视端到端：单播清扫发现/手动地址连接/Range 206/seek/暂停播放/下一集/音量/断开令牌撤销）。Apple Multicast entitlement 审批落地后 physicalLan 多播路径自动接管，单播清扫继续作为多播被隔离网络的兜底。

## Round 30（Spec Phase，Ralph Loop #1：规划轮，零生产代码改动）

- 输入：用户重提两个问题（同文两遍）——① 投屏到本机虚拟电视后，退出播放页则虚拟电视播放停止，要求在虚拟电视调试页增加「当前 URL 播放」能力以独立验证画面；② 同 WiFi 下确有 DLNA 设备但搜索不到，要求按标准 DLNA 完成发现/连接/投屏。
- 现状核查（只读，两个根因链均在代码中复核确认）：
  - 问题 A 根因：`PlaybackPage.dispose`（playback_page.dart L68-82）对每路由独立的 `CastService` 调 `dispose` → SOAP Stop + cast-owned Go 会话释放 + LAN 令牌撤销；同时 `PlaybackSession.dispose` 释放借用的代理会话，loopback 明文 URL 随即失效。虚拟电视接收器本身仍 running（engine 未拆），但已无可达地址可播，调试页也没有任何主动播放入口。
  - 问题 B 根因一（报文不合规）：`buildMSearch`（cast_protocol.dart L363-376）把 `HOST` 头拼成数据报实际目的地址（单播清扫时为 `主机IP:1900`），而 UPnP Device Architecture 1.1 §1.3.2 要求 M-SEARCH 的 HOST 固定为多播端点 `239.255.255.250:1900`，与目的地址解耦；严格合规的电视对 HOST 不匹配的清扫报文可不应答。
  - 问题 B 根因二（权限时序）：`CastDiscovery._resolveMode()`（L643-665）首扫 `await requestLocalNetwork()`，其 NWConnection 探针最长 10s；fresh install 缓存为 undetermined 时模式确定性降级 loopbackOnly，4s 扫描窗口被探针吃掉，且用户在系统弹窗授权后没有任何自动重扫——必须手动再扫一次才有机会进物理模式。
- 本轮新核实的关键事实（决定方案可行性）：
  - `CastPlaybackStateMachine.intentStop()` 不清 `snapshot.mediaURL`，仅 `teardown()` 清空——SOAP Stop 后 `VirtualReceiverStatus.mediaUrl` 仍携带最近投屏 URL，调试页输入框可直接预填，接收器 stop 后才为空。
  - loopback 应答器 `CastSsdpResponder.isMSearch` 只判报文首行、`CastSsdp.shouldRespond`（CastDLNAProtocol.swift L406-413）已支持 `ssdp:all`/`upnp:rootdevice`/MediaRenderer URN——固定 HOST 对虚拟电视发现完全透明，loopback 不变量可保。
  - `CastLanPermissionController.currentPayload()` 是锁内缓存读（非阻塞），Dart 侧 `capabilities()` 不触发探针——非阻塞首扫只需把 `requestLocalNetwork()` 作为在途 future 发出、立即用缓存快照选模式。
  - `CastAVPlayerEngine` 的 load/play 等方法内部全部自行 `DispatchQueue.main.async`——接收器串行队列新增直链播放调用与既有 SOAP 路径线程契约一致，无需新 KVO（R29 移除 rateObserver 的教训不得回潮）。
  - `Drama.toJson/fromJson` 完整、`Episode` 以 `raw` JSON map 承载——投屏上下文（剧/集/index/标题）可经 LocalStore 新键 round-trip，无需持久化任何易失 URL/token/会话 id。
- 规划产出：
  - spec.md：新增 G10（调试页独立 URL 播放/重播，闭环不依赖投屏会话存活）、G11（标准合规发现 + 权限时序修复）；FR-19（Swift `CastVirtualReceiver.play(url:metadata:completion:)` + Bridge `playUrl`，错误码 `CAST_RECEIVER_NOT_RUNNING`/`CAST_INVALID_URL`）、FR-20（Dart `VirtualReceiverHost.playUrl` 薄封装）、FR-21（新文件 `cast_playback_context.dart` + LocalStore 键 `castLastContext` + CastService 可选 `CastContextStore` + 调试页「URL 播放」卡：mediaUrl 预填/任意 URL 直播/重播当前剧集新鲜 resolve/cast-owned 会话回收）、FR-22（`buildMSearch` 收敛签名并固定 `HOST: 239.255.255.250:1900`，物理模式首轮追加 `ssdp:all` 兼容探测、永不发 loopback、重复轮仅 typed ST）、FR-23（首扫不 await 探针，授权升级后恰好一次自动 rescan，dispose 空转安全）；NFR-9（loopback 不变量、472/33 基线只增、lcov 零未覆盖、Go 零改动）；AC-19..23 逐条映射并标注 programmatic/human-judgment；Open Questions 新增 4 条（2 条已决策、2 条留真机观测）；Critical Files 增补 6 组 R30 条目。
  - tasks.md：追加 Task 21（Swift playUrl + 新宿主 XCTest `CastVirtualReceiverDirectPlayTests`，不新增 Flutter-free 生产文件故脚本/pbxproj 不变）、Task 22（Dart 通道封装）、Task 23（上下文持久化 + 调试页 URL 播放卡，TR-23.1..23.6 含 widget 测试与 dispose 回收）、Task 24（固定 HOST + ssdp:all，给出精确数据报计数：unicast 首轮 7 封=loopback typed 1 + sweep typed 3 + sweep ssdp:all 3，重复轮 3 封 typed）、Task 25（非阻塞权限 + 一次性授权重扫，Completer 门控测试）、Task 26（真机验收并入 Task 19a/19b，证据落 gitignored `build/verify/cast-ios/r30/`，外部阻塞保持 `[ ]`）。Task 21-23 与 Task 24-25 两条链无相互依赖，可并行。
- 关键决策：① 不做投屏保活——`PlaybackPage.dispose` 的 teardown 是 Task 11/13 覆盖的显式契约，保活会引入后台会话泄漏与音频抢占，用户诉求由独立 playUrl/重播能力满足；② 重播上下文走 LocalStore `castLastContext`，只存剧/集索引与标题，新鲜明文地址一律点击时重新 `repository.resolve`，不持久化 URL/token；③ 连接/投屏的标准路径（描述解析→SetAVTransportURI→Play→SOAP 遥控）保持不变，本轮只硬化发现报文与权限时序。
- 质量门约定（实施轮执行，本轮不跑）：`flutter analyze` 0 issue；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 基线 472 只增不减；`cd native && go test -race -count=1 ./...` 绿且 Go 零改动；`bash scripts/run_cast_receiver_host_tests.sh` 基线 33 只增不减；新增/改动 Dart 代码 lcov 零未覆盖行。
- Files changed: 仅 `.trae/specs/ios-screen-cast/{spec,tasks,progress}.md`；零源码/Go/Swift/工程文件改动；`git status` 仅两份 spec 文档 modified（progress 本轮追加后为第三份）+ untracked `ios/Podfile.lock`。
- Next steps：实施轮可并行启动 Task 21（Swift 直链播放，无外部阻塞）与 Task 24（SSDP 报文合规），随后 Task 22/23 与 Task 25 串行收口；Task 26 真机验收待物理 iPhone `00008110-001A40DA01D9401E` 在线与同 WiFi DLNA 电视，条件未满足前保持 `[ ]` 不推测关闭。

## Round 31（Implementation，Ralph Loop #2：Task 21 Swift 接收器直链播放 playUrl）

- 任务选择：R30 规划轮（Ralph Loop #1）把用户两个问题拆为 Task 21–26。本轮按优先级与无外部阻塞原则选 **Task 21（Swift 接收器直链播放通道 playUrl，FR-19）**——用户问题 A（退出播放页后虚拟电视停止、要求调试页可独立 URL 播放）链路的原生侧起点，可完全由 macOS 宿主 XCTest 验收，不依赖真机。
- TDD 过程：先写 `CastVirtualReceiverDirectPlayTests.swift`（4 例，含 NSLock 保护的线程安全 `FakeMediaEngine`），首轮 `swift test` 如预期 RED（`CastVirtualReceiver` 无 `play` 成员、`Lifecycle` 缺 `notRunning/invalidURL` 且未遵 `Equatable`）；再补最小生产代码转 GREEN。
- 实现（纯 Swift，零 Dart/Go 改动）：
  - `CastVirtualReceiver.swift`：`Lifecycle` 增 `notRunning`/`invalidURL` 并合成 `Equatable`；新增 `play(url:metadata:completion:)`（入参 String，串行 queue 执行）——非 running/engine 缺失 → `.notRunning`；空串/非 http(s) scheme（与 SetAVTransportURI 同规则）→ `.invalidURL`，失败路径零 engine 交互；合法则按序 `engine.load` + `engine.play`，与既有 SOAP 分发同线程契约（engine 内部自行 main-async，不引入新 KVO）。
  - `CastReceiverBridge.swift`：MethodChannel 增 wire method `playUrl`（私有 `handlePlayUrl`），参数缺失 → `CAST_INVALID_URL`；Lifecycle 失败映射 `CAST_INVALID_URL`/`CAST_RECEIVER_NOT_RUNNING`（其余错误兜底后者），成功 `result(true)`，回派主线程；default 分支保持 `FlutterMethodNotImplemented`。
- 测试：宿主 XCTest 37/37（基线 33 +4），覆盖 TR-21.1（idle 拒绝且 fake 零交互）、TR-21.2（空串/ftp/file/无 scheme 四类非法输入零 engine 交互）、TR-21.3（https 按序 load→play 各一次、mediaURL 回读、metadata nil/非 nil 两例）；用例 setUp/tearDown 经 expectation 确定性启停单例，真实绑定 loopback 19001/18080。
- 质量门全绿：`scripts/run_cast_receiver_host_tests.sh` 37/37；模拟器 SDK `swiftc -typecheck` 全量 CastReceiver（含 Flutter 依赖文件）0 错误；`flutter analyze` 0 issue；`flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 472/472（零 Dart 改动）；`cd native && go test -race -count=1 ./...` ok 41.4s（零 Go 改动）。
- 工程卫生：未新增 Flutter-free 生产文件，`run_cast_receiver_host_tests.sh` 的 PRODUCTION_FILES（9 文件）与 pbxproj 均无需变更；新测试文件由 SwiftPM 目录型 testTarget 自动纳入；`project.pbxproj`/workspace 零 diff，`ios/Podfile.lock` 保持 untracked，SwiftPM `Sources/`/`.build/` gitignored。
- Next steps：Task 22（Dart `VirtualReceiverHost.playUrl` 薄封装 + 通道测试，依赖本轮 wire method）→ Task 23（投屏上下文持久化 + 调试页「URL 播放」卡，用户问题 A 主交付）；并行链 Task 24（SSDP 固定标准 HOST + ssdp:all）/ Task 25（首扫权限非阻塞 + 授权自动重扫）服务用户问题 B；Task 26 真机验收仍外部阻塞。

## Round 32（Implementation，Ralph Loop #3：Task 22 Dart playUrl 通道封装）

- 任务选择：R30 规划的两条链中，问题 A 链 Task 21（Swift 原生 playUrl，Round 31）已交付，本轮按依赖顺序选 **Task 22（Dart 侧 VirtualReceiverHost.playUrl 封装，FR-20/AC-20）**——纯 Dart 薄封装、无外部阻塞，是 Task 23 调试页「URL 播放」卡的直接前置。
- TDD 过程（RED→GREEN）：先在 `test/cast/virtual_receiver_host_test.dart` method channel 组写 3 例，首轮编译即 RED（`The method 'playUrl' isn't defined for the type 'VirtualReceiverHost'`）；在 `VirtualReceiverHost` 加表达式体方法后转 GREEN。
- 实现（纯 Dart，零 Go/Swift 改动）：
  - `lib/cast/virtual_receiver_host.dart`：新增 `Future<void> playUrl(String url) => _methodChannel.invokeMethod<void>('playUrl', {'url': url})`，复用 `duanju/cast-receiver` 通道，与 `stop`/`rebindViews` 同风格；不吞异常，原生 `PlatformException`（CAST_INVALID_URL/CAST_RECEIVER_NOT_RUNNING）与 `MissingPluginException` 原样上抛，URL 合法性校验留给 UI（Task 23）与原生（Task 21 已做）两侧。
  - `test/ui/cast/virtual_tv_debug_page_test.dart`：`_FakeHost implements VirtualReceiverHost` 随接口补 `playUrl`（playUrlCalls/playUrlArguments 记录 + playUrlError 接缝，对齐 rebindViews 范式），修复 analyze 报的 non_abstract_class_inherits_abstract_member；接缝留给 Task 23 widget 测试。
- 测试：TR-22.1（单次 playUrl、参数精确 `{'url': ...}`、completes）、TR-22.2（PlatformException/MissingPluginException 各一例 throwsA）全部落地；该文件 23→26 例。
- 质量门全绿：`flutter analyze` 0 issue；`flutter test --coverage --dart-define=DISABLE_REMOTE_IMAGES=true` 475/475（基线 472 +3）；`lib/cast/virtual_receiver_host.dart` lcov LF:64/LH:64 零未覆盖行（TR-22.3）；`cd native && go test -race -count=1 ./...` ok 39.5s（零 Go 改动）；零 Swift 改动，宿主 XCTest 37 例基线不变故未重跑。
- 工程卫生：未新增文件、未改 pbxproj/entitlements/xcconfig；`ios/Podfile.lock` 保持 untracked。
- Next steps：Task 23（投屏上下文持久化 cast_playback_context.dart + LocalStore castLastContext 键 + CastService 可选 CastContextStore + 调试页「URL 播放」卡，用户问题 A 主交付，TR-23.1..23.6）；并行链 Task 24（SSDP 固定 HOST + ssdp:all）/Task 25（首扫权限非阻塞 + 授权自动重扫）服务用户问题 B；Task 26 真机验收仍外部阻塞。

## Round 33（Implementation，Ralph Loop #6：Task 23 投屏上下文持久化 + 调试页「URL 播放」卡，用户问题 A 主交付）

- 任务选择：R30 规划的用户问题 A 链 Task 21（Swift playUrl，R31）/Task 22（Dart 通道封装，R32）已交付，本轮承接最后的主交付 **Task 23（FR-21/AC-21/AC-22）**——让用户在退出播放页（每路由 CastService.dispose 发 SOAP Stop、释放 cast-owned Go 会话）后，仍能在虚拟电视调试页独立验证画面。纯 Dart TDD，零 Go/Swift/工程文件改动，无外部阻塞。
- 数据层（承接上轮在途改动并核验）：
  - 新增 `lib/cast/cast_playback_context.dart`：不可变 `CastPlaybackContext`（drama/episode/episodeIndex + 标题 getter），`toJson` 只写目录索引数据、`fromJson` 对非 map/缺字段/类型异常/重建失败统一安全返 null；抽象 `CastContextStore` + 生产实现 `LocalStoreCastContextStore`（LocalStore 新键 `castLastContext`，坏 JSON 解析为 null 不抛）。
  - `local_store.dart`：`castLastContext` getter + `setCastLastContext`（走既有 `_queue` 写链）。
  - `cast_service.dart`：构造函数新增可选 `CastContextStore? contextStore`（字段声明为 `late final` 并在构造体赋值——nullable 可选参不能用 initializing-formal），`connect()` connected 成功后与 `next()` 切集成功后各调一次 `_persistContext()`；store 为 null 时零行为变化，断连/dispose 不清上下文（重播依赖它）。
  - `playback_page.dart`：构造 CastService 时注入 `LocalStoreCastContextStore(widget.store)`。
- UI 层（本轮新增）：`virtual_tv_debug_page.dart` 在状态卡与健康卡之间插入「URL 播放」`SettingsCard`——TextField 跟随 status 流的 mediaUrl 预填（未获焦/未手动编辑时同步，null 保留现值）；「播放 URL」FilledButton（Dart 侧 Uri.tryParse + http/https scheme 校验，非法报「请输入合法的 http(s) 播放地址」且不触通道，`_urlBusy` 忙态守卫，PlatformException 展示原生 message、其余异常「播放失败：…」）；「重播当前剧集」FilledButton.tonal（无上下文时禁用并显示「暂无投屏记录」：`_contextStore.load()` 取上下文 → 新鲜 `repository.resolve` → 空 url/非空 decryptionKey 立即 release 并报「当前集暂不支持投屏…」→ 合法则先 release 上一 replay session 再 `playUrl(plan.url)`，playUrl 失败/在途 unmount 都释放新 plan）；dispose 用 `Future.sync` 同步发起持有的 replay session release 并销毁 controller/focus node，与 LAN 出口回收同范式。
- TDD 证据：新增 `cast_playback_context_test.dart` 13 例（TR-23.1/23.2）；`cast_service_test.dart` 加 `cast context persistence` 组 5 例（TR-23.3，含默认无 store 零调用、失败路径不保存）；`virtual_tv_debug_page_test.dart` 加 `standalone url playback card` 组 17 例（TR-23.4/23.5/23.6，文件总计 48 例；`_FakeHost` 增 `playUrlGate` Completer 接缝覆盖在途 dispose，新增 `_ReplayRepository` 假仓记录 resolve/release 时序与加密/空 url/resolve 失败/release 异常接缝）。
- 质量门全绿（本轮新鲜复跑）：`flutter analyze` 0 issue；`flutter test --coverage --dart-define=DISABLE_REMOTE_IMAGES=true` **510/510**（R32 基线 475 +35）；lcov 零未覆盖——cast_playback_context 31/31、cast_service 329/329、virtual_tv_debug_page 372/372、virtual_receiver_host 64/64，local_store 新增行全命中（545-547 零命中为既有 setPlayerVolume 历史行、非本轮 diff）；`cd native && go test -race -count=1 ./...` ok 43.1s；`scripts/run_cast_receiver_host_tests.sh` 37/37。
- 工程卫生：8 个文件（6 改 + 2 新）全部 Dart，零 Go/Swift/pbxproj/xcconfig/entitlements diff；`cast_service.dart`/`virtual_tv_debug_page.dart` 含少量 `dart format` 重排噪声行（无逻辑变化）；`ios/Podfile.lock` 保持 untracked。提交 `05e6a62 feat(cast): add standalone url playback card to virtual tv debug page`。
- Next steps：用户问题 A 代码链（Task 21/22/23）全部交付，真机独立出画/重播复核留 Task 26（19a，外部阻塞）。用户问题 B 链为 Task 24（`buildMSearch` 固定 `HOST: 239.255.255.250:1900` + 物理模式首轮 `ssdp:all` 兼容探测，loopback 不变量守卫）与 Task 25（首扫不 await 权限探针 + 授权后恰好一次自动 rescan），两者同改 cast_discovery.dart 需串行；Task 26 真机验收待物理 iPhone `00008110-001A40DA01D9401E` 与同 WiFi DLNA 电视，条件未满足前保持 `[ ]`。

## Round 34（Implementation，Ralph Loop：Task 27 调试页播控 + 可复制当前媒体 + 内置媒体分析）

- 任务选择：用户在真机验证投屏画面时提出三个增强——页内播控、当前媒体 URL 可复制、内置媒体参数分析（替代手工 ffprobe）。承接 Task 23 的 URL 播放卡，本轮交付 **Task 27（FR-24/25/26，AC-24/25/26）**，Swift + Dart 全链路 TDD，Go 零改动。
- Swift 侧（TR-27.1/27.2，宿主 XCTest）：
  - 新增 `ios/Runner/CastReceiver/CastMediaProbe.swift`（Flutter-free，274 行，入宿主 SwiftPM 包与 Runner target）：纯静态解析器 `fourCCString`/`videoCodecName`/`audioCodecName`/`avcProfileLevel(avcC:)`/`hevcProfileLevel(hvcC:)`（hvc1/hev1→H.265/HEVC、avc1→H.264/AVC、mp4a→AAC；截断/过短 Data 安全返 nil），`CastMediaProbeInfo.wire` 字典；`analyze(url:completion:)` 经 AVURLAsset legacy `loadValuesAsynchronously(forKeys:completionHandler:)`（iOS 15.1 兼容，不用 iOS16 async API）取视频轨 formatDescription/尺寸/nominalFrameRate/estimatedDataRate 与音频轨 ASBD，completion 回主线程；formatDescriptions 按数组级桥接 `(track.formatDescriptions as? [CMFormatDescription])?.first` 规避 CoreFoundation 条件下cast告警。
  - `CastVirtualReceiver.swift`：`Lifecycle` 增 `invalidArgument`；串行队列新增 `pausePlayback/resumePlayback/stopPlayback/seekPlayback(seconds:)/setPlaybackVolume(_:)` 五个方法，非 running 回 `.notRunning`、负/非有限 seek 与 0...100 外 volume 回 `.invalidArgument`（触引擎前拒绝）。
  - `CastReceiverBridge.swift`：通道 `transportPause/Resume/Stop`（无参）、`transportSeek`（{'seconds'}）、`transportSetVolume`（{'volume'}）、`analyzeMedia`（{'url'}）；错误码 `CAST_INVALID_ARGUMENT`/`CAST_INVALID_URL`/`CAST_MEDIA_ANALYZE_FAILED`/`CAST_RECEIVER_NOT_RUNNING`，文案全中文；handlePlayUrl switch 补尽一分支。
  - 新增两个测试文件 18 例（CastMediaProbeTests 12 + CastVirtualReceiverTransportTests 6，各自 FakeMediaEngine）；宿主套件 37→**55 全绿**。pbxproj 仅 DCAA/DCAB…13 四处文件引用；`run_cast_receiver_host_tests.sh` PRODUCTION_FILES 9→10（CastMediaProbe 按字母序插入）。
- Dart 侧（TR-27.3）：`virtual_receiver_host.dart` +108——5 个播控薄封装 + `CastMediaProbeInfo`（13 字段安全默认值、fromJson 的 num  casts、hasVideo/hasAudio、toString）+ `analyzeMedia(url)`；通道测试 +11（transport controls 7 + media analysis 4），文件 26→37 例。
- UI 侧（TR-27.4/27.5）：`virtual_tv_debug_page.dart` +438——① 状态卡「当前媒体」改 SelectableText + 复制 IconButton（Clipboard + SnackBar「已复制媒体地址」，无 URL 禁用）；② 新增「播控」卡（暂停/继续/停止 IconButton + Seek/音量 Slider，拖拽本地态、onChangeEnd 提交，`_running && hasMedia && !busy` 共同门控，错误卡内中文「播控失败：…」）；③ 新增「媒体分析」卡（AVFoundation 探测，结果行 视频编码/编码档位/分辨率/帧率/码率/时长/音频编码/采样率/声道，「复制分析信息」复制整份中文报告，无媒体提示「暂无当前媒体，投屏或播放后可分析」）。widget 测试 +25（文件 37→62）。
- GREEN 阶段排查并修复的三个测试问题（均为测试夹具/断言与框架行为，非生产逻辑缺陷）：
  1. **广播流微任务时序**：`StreamController.broadcast.add` 的事件经微任务投递，晚于首次 `tester.pump()` 的帧；`turnOn` 单次 pump 返回时带 mediaUrl 的帧尚未渲染，新测试立即断言看到旧态（按钮禁用、SelectableText 显示「暂无投屏内容」）。修复：turnOn 末尾补第二次 pump（首 pump 投递事件并标脏、次 pump 渲染快照），27 个调用点统一受益，零时钟推进不影响 1s 轮询类测试。
  2. **find.byTooltip 命中 RawTooltip**：本 Flutter 版本该 finder 返回内部 RawTooltip 而非 IconButton，`tester.widget<IconButton>(find.byTooltip(...))` 类型转换失败；tap 不受影响（中心命中 InkWell）。新增 `iconButtonByTooltip` ancestor finder 专用于回调断言，tap 保持既有 byTooltip 写法。
  3. **partial payload 行门控**：测试契约要求帧率/码率按各自字段独立渲染，原实现嵌在 `if (hasVideo)` 内导致无编码载荷时两行丢失；将两行提升出 hasVideo 块、保留 `>0` 自门控，卡片与 `_buildProbeReport` 同步调整。
- 质量门全绿（新鲜复跑）：`flutter analyze` 0 issue；`flutter test --coverage --dart-define=DISABLE_REMOTE_IMAGES=true` **535/535**（R33 基线 510 +25）；lcov 零未覆盖——`lib/cast/virtual_receiver_host.dart`、`lib/ui/cast/virtual_tv_debug_page.dart` 均 CLEAN；`scripts/run_cast_receiver_host_tests.sh` **55/55**（37 基线 +12 probe +6 transport）；`cd native && go test -race -count=1 ./...` ok 40.9s（Go 零改动）。
- 工程卫生：pbxproj diff 仅 4 行 ID-13 文件引用，无签名/工作区噪声；`ios/Podfile.lock` 保持 untracked；SwiftPM `Sources/`/`.build/` gitignored；临时诊断测试与 print 全部移除。
- Next steps：Task 27 代码侧全部闭环；真机出画/播控/分析端到端复核并入 Task 26（需物理 iPhone 与同 WiFi 电视，外部阻塞）。用户问题 B 链 Task 24/25（DLNA 真实设备发现）仍待排期。
