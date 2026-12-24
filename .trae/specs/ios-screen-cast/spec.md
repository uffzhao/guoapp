# iOS 投屏（DLNA）能力 + 本机虚拟电视接收器 - Product Requirement Document

## Overview
- **Summary**: 在 iPhone 真机「红果鉴」App 的播放页新增投屏入口，通过 DLNA/UPnP（MediaRenderer）协议搜索并连接投屏设备，把当前剧集投到电视端播放，并提供播放/暂停/Seek/下一集/音量控制面板。由于真机自验缺少第二台局域网电视，在 App 内嵌入一个用 Swift 重写的「虚拟电视接收器」（SSDP 发现 + DLNA SOAP 控制 + AVPlayer 渲染），通过「设置 → 诊断」调试入口打开，界面以内嵌 PlatformView 的方式出现在我们自己的 Flutter 页面中，用于端到端自测。
- **Purpose**: 打通「发送端（手机控制）→ 投屏协议 → 接收端（电视）拉流播放与控制」的完整闭环，验证红果 CENC 解密后的明文 MP4 可以被标准 DLNA 接收器正常播放与遥控，为后续真实智能电视（局域网）投屏铺路。
- **Target Users**: 内部开发/测试（调试入口），以及具备同 WiFi 局域网 DLNA 电视的真实用户。
- **Round 21 增补（2026-11-10）**: 在前 20 轮 loopback 闭环（Task 1–13，381/381 测试全绿）之上处理两个真机问题：① 打开 iOS 物理局域网 SSDP 多播发现，使 App 能搜索/发现/投屏真实 DLNA 电视（含 Apple Multicast Networking entitlement 与本地网络隐私权限的工程化落地）；② 修复「投屏后只听到声音、再进入投屏虚拟电视页却显示已停止/看不到画面」的缺陷，并把调试页升级为可自证视频在播的验证面（健康自检 + 画面重绑 + 控制面板直达入口）。
- **Round 30 增补（2026-11-10，Ralph Loop #1）**: 处理用户新一轮真机反馈的两个问题：① 投屏到本机虚拟电视后，一旦退出播放页，虚拟电视播放即停止（`PlaybackPage.dispose` 同时 `CastService.dispose` 发 SOAP Stop 并释放 Go 会话、`PlaybackSession.dispose` 释放借用的代理会话导致 URL 失效），用户要求在虚拟电视调试页增加「当前 URL 播放」能力以独立验证画面；② 同 WiFi 下确有 DLNA 设备但搜索不到——静态排查确认发现链路存在标准合规缺陷（单播清扫的 M-SEARCH `HOST` 头不是 UPnP 规定的固定多播端点）与首扫权限时序缺陷（`await requestLocalNetwork()` 最长阻塞 10s，未决即确定性降级 loopback-only 且授权落地后不自动重扫），本轮按标准 DLNA 发现契约硬化。

## Goals
- G1：播放页提供明确的 TV 投屏按钮（iOS 竖屏与横屏控制层均可见）。
- G2：点击后调用投屏内核搜索设备，实时展示设备列表（扫描中/发现/可重扫）。
- G3：在 iPhone 本机可启动一个「虚拟电视」DLNA MediaRenderer，能被发送端发现并连接。
- G4：投屏成功后，虚拟电视端清晰播放当前剧集（视频有画面、音频正常、可拉到 Go 本地代理输出的明文 MP4）。
- G5：投屏控制面板支持 Seek、播放、暂停、下一集、音量，且电视端实际响应、状态回显一致。
- G6：调试入口可开关虚拟电视；接收器开关与生命周期受控，默认关闭。
- G7：不破坏既有本地播放与已冻结的 CENC 解密链路。
- G8（R21）：iOS 在具备 Multicast entitlement 与本地网络授权时，经 SSDP 多播自动发现同 WiFi 真实 DLNA 电视，并沿既有 token 局域网出口完成真实投屏；权限不具备时确定性降级到 loopback + 手动地址，不卡死、不误报。
- G9（R21）：投屏进行中（含接收器无头后台运行）随时进入「投屏虚拟电视」页，AVPlayerLayer 必然绑定当前播放引擎并显示实时画面，状态徽标与实际播放一致；页面提供可量化的播放健康自检与一键画面重绑。
- G10（R30）：虚拟电视调试页具备独立于播放页生命周期的 URL 播放能力——既可对任意合法 http(s) URL 直接发起本机播放，也能在退出播放页、旧代理会话已释放后，按最近一次投屏上下文重新解析新鲜明文地址一键重播当前剧集，使「退出播放器→进虚拟电视页验证画面」闭环不依赖投屏会话存活。
- G11（R30）：设备发现严格对齐 UPnP/DLNA 标准并修复权限时序——M-SEARCH 报文（含单播清扫）携带标准固定 `HOST: 239.255.255.250:1900`，物理模式补充 `ssdp:all` 兼容探测；首扫不被 10s 本地网络探针阻塞，授权一旦落地自动触发一次物理模式重扫，使同 WiFi 真实 DLNA 电视可被确定性发现，并沿既有标准连接/投屏路径（描述解析→SetAVTransportURI→Play→SOAP 遥控）完成投放。

## Non-Goals (Out of Scope)
- 初始轮次（R1–R20）**不**以真实局域网物理电视作为验收目标（仅本机虚拟电视 loopback 自测）；**R21 起真实电视的搜索/发现/投屏转为正式目标（G8）**，但真机电视端到端验收（Task 19）仍受外部硬件与 Apple 审批排期约束，未获条件前不推测性关闭。
- **不**实现 BDLE（乐播 Lelink）/ AirPlay / Google Cast / DIAL 等除 DLNA 之外的协议族（虚拟接收器本身只要求 DLNA MediaRenderer 契约；乐播商用集成仍维持 Task 10g 的三前置约束）。
- **不**改动 Go CENC 解密逻辑（`mp4_cenc.go`、`app_stream.go` 的会话/解密代码保持等价）。真实局域网数据面复用 Task 10a 已建成的 token 门禁 `0.0.0.0` 出口（`cast_lan_exit.go`），R21 只做消费侧接线与验证，不重写该组件。
- **不**做投屏端弹幕渲染、字幕渲染、倍速、清晰度切换面板（Seek/播放/暂停/下一集/音量为本轮控制全集）。
- **不**在 Android 端交付接收器（接收器为 iOS-only）；发送端 Dart 代码保持平台中立，但 Android UI 入口与联调不在本轮。
- **不**直接复制 `BDByteCast` 或 `screen_cast_virtual_receiver` 的源码；仅参考协议契约并独立重写。
- 不提交机器相关的 pbxproj 签名/工作区/Podfile.lock 改动（沿用 AGENTS.md 既有约束）。

## Background & Context
- App 为 Flutter 3.47.9 + Go（c-archive）核心。Dart 经 FFI `_nativeRequest`（[core_bridge.dart](file:///Users/bytedance/Documents/Trae-CN/temp_20261104_01/guoapp/lib/core_bridge.dart)）以一次性 JSON `{action,…}` → `{ok,data|error}` 调用 Go；该桥**没有事件回调通道**，因此可流式的设备发现/状态轮询更适合放在 Dart（`dart:io` 的 `RawDatagramSocket`/`HttpClient`），而非经 FFI 做长连事件。
- 红果剧为 CENC 加密，解密在 Go 本地代理完成。`nativeStreamServer`（[app_stream.go](file:///Users/bytedance/Documents/Trae-CN/temp_20261104_01/guoapp/native/core/app_stream.go#L89-L99)）监听 `127.0.0.1:0`，`nativeOpen` 为每会话生成 24 字节随机 hex token；`PlaybackPlan.url`（[models.dart](file:///Users/bytedance/Documents/Trae-CN/temp_20261104_01/guoapp/lib/models.dart#L277-L324)）即 `http://127.0.0.1:<port>/<token>/…` 的**明文 MP4**。
- 虚拟接收器与发送端在**同一台 iPhone、同一 App 进程**内：接收器（Swift AVPlayer / HTTP 客户端）经 loopback 可直接访问该代理 URL，因此本机自验**不需要**把代理绑到 `0.0.0.0`，也不需要把明文暴露到局域网，安全面最小、对冻结代码零改动。
- 播放控制与状态在 [playback_session.dart](file:///Users/bytedance/Documents/Trae-CN/temp_20261104_01/guoapp/lib/playback_session.dart)（`PlaybackSession extends ChangeNotifier`）：`play(index,position)`、`next()`、`togglePlayback()`、`seekTo(Duration)`、`setVolume(double 0–100)`、`player.state`、`currentPosition`、`detail`、`index`、`hasNext`。当前下发给播放器的 `_plan`（含 `url`）为私有，投屏需暴露只读访问。
- 播放页：手机竖屏走 [portrait_player_page.dart](file:///Users/bytedance/Documents/Trae-CN/temp_20261104_01/guoapp/lib/ui/player/portrait_player_page.dart#L569-L617) 的 `_header()`（返回 → 标题 → `FollowIcon`，TV 按钮加在末尾即右上角）；横屏走 [landscape_player_page.dart](file:///Users/bytedance/Documents/Trae-CN/temp_20261104_01/guoapp/lib/ui/player/landscape_player_page.dart#L642-L700) 的 `_fullControls` 头部。注意 `television_player_page.dart` 是电视盒子焦点遥控页，与投屏无关。
- 调试入口范式：设置「诊断」分组 `_diagnostics()`（[settings_sections.dart](file:///Users/bytedance/Documents/Trae-CN/temp_20261104_01/guoapp/lib/ui/settings/settings_sections.dart#L438-L449)），开关用 `SwitchTile`，布尔持久化用 `LocalStore.preferences.getBool/setBool`（[local_store.dart](file:///Users/bytedance/Documents/Trae-CN/temp_20261104_01/guoapp/lib/local_store.dart#L389-L391)）。
- iOS 原生：[AppDelegate.swift](file:///Users/bytedance/Documents/Trae-CN/temp_20261104_01/guoapp/ios/Runner/AppDelegate.swift) 已在 `didInitializeImplicitEngine` 用 `registrar(forPlugin:)` 建立 `duanju/device` MethodChannel，照此注册接收器 PlatformView/Channel；[Info.plist](file:///Users/bytedance/Documents/Trae-CN/temp_20261104_01/guoapp/ios/Runner/Info.plist) 已含 `NSAllowsLocalNetworking=true`，但缺 `NSLocalNetworkUsageDescription`、`NSBonjourServices`。
- 参考仓库协议要点（只参考、重写）：
  - 发送端 BDByteCast 的 DLNA 控制器：浏览器 `searchServices/stopSearching/checkDeviceAlive`，回调发现/下线；播放器 `play(SetAVTransportURI)/pause/resume/stop/seekTo(秒)/setVolume(0–100)`，回调 `playStatus/progressInfo/mediaInfo`。
  - 接收器契约（来自 screen_cast_virtual_receiver，KMP 实现，本轮改用 Swift 重写）：仅 loopback；UDP `127.0.0.1:19001` SSDP、HTTP `127.0.0.1:18080` 设备描述 + SOAP；设备类型 `urn:schemas-upnp-org:device:MediaRenderer:1`；服务 `AVTransport:1`（controlURL `/control/avtransport`，SCPD `/service/avtransport.xml`）与 `RenderingControl:1`；Action：`SetAVTransportURI`(CurrentURI/CurrentURIMetaData)、`Play`、`Pause`、`Stop`、`Seek`(仅 `REL_TIME`，`HH:MM:SS`)、`GetPositionInfo`、`GetTransportInfo`、`SetVolume`(DesiredVolume 0–100, Master)、`GetVolume`、`SetMute`、`GetMute`。

## Functional Requirements
- **FR-1（TV 按钮）**：iOS 播放页竖屏 `_header()` 与横屏 `_fullControls` 头部各提供一个 TV 图标按钮；未连接为常规态，已连接为高亮态；点击进入设备列表。
- **FR-2（设备发现）**：点击 TV 后启动投屏内核发现：发送 SSDP `M-SEARCH`（loopback 单播 `127.0.0.1:19001` 必做；多播 `239.255.255.250:1900` 尽力而为、失败不阻断），解析应答 `LOCATION`，GET 设备描述 XML，识别 `MediaRenderer:1` 与 AVTransport/RenderingControl 控制 URL，产出设备（名称/UDN/基址/控制 URL）。支持停止扫描与手动重扫；设备去重（按 UDN/USN）。
- **FR-3（设备列表页）**：以底部弹窗/页面展示扫描态、发现的设备列表（含本机虚拟电视「红果鉴虚拟电视」）、空态提示与重扫；点击设备发起连接。
- **FR-4（本机虚拟电视接收器）**：iOS 原生（Swift）实现可独立开关的 DLNA MediaRenderer：SSDP 应答器（仅 loopback，只接受 loopback 来源）、HTTP 描述/SOAP 服务（`127.0.0.1:18080`）、AVTransport/RenderingControl Action 处理、用 AVPlayer 播放 `SetAVTransportURI` 下发的 URL。
- **FR-5（接收器内嵌界面 + 调试入口）**：设置 → 诊断新增「投屏虚拟电视（调试）」入口与开关；开启后在我们自己的 Flutter 页面内通过 `UiKitView`(PlatformView) 显示虚拟电视画面（AVPlayerLayer）与状态/进度/音量叠加层；关闭或页面销毁时彻底停止 SSDP/HTTP/播放并释放端口；默认关闭，全局至多一个接收器实例。
- **FR-6（发起投屏）**：连接设备后，把当前剧集可播放 URL 投出。本机自验直接复用当前会话 `PlaybackPlan.url`（loopback 明文代理）；连接同时暂停本机播放（手机转为遥控器），但保留会话不释放。
- **FR-7（播放/暂停）**：面板播放/暂停按钮向电视发 `Play`/`Pause`，并以 `GetTransportInfo` 回读状态（PLAYING/PAUSED），按钮态与电视实际态一致。
- **FR-8（Seek）**：拖动进度条发 `Seek(REL_TIME HH:MM:SS)`；以 `GetPositionInfo` 回读，目标与回读误差在 ±2s 内；电视画面跳到对应位置继续播放。
- **FR-9（下一集）**：面板「下一集」解析下一集可播放 URL（投屏专用会话，不占用本机播放器打开），向电视发新的 `SetAVTransportURI` 后 `Play`；释放上一集投屏会话；无下一集时按钮禁用。
- **FR-10（音量）**：音量滑杆发 `SetVolume`(0–100)，`GetVolume` 回读与设定值误差 ±3；电视端实际响度变化（人耳复核）。
- **FR-11（状态回显）**：投屏连接后按约 1s 周期轮询电视位置/时长/传输态/音量，驱动控制面板 UI（位置、时长、播放态、音量）。
- **FR-12（断开投屏）**：断开时向电视发 `Stop`，释放投屏期间创建的播放会话，停止轮询；本机播放恢复策略至少不崩溃、不误放（默认停在暂停态；Task 11 起可在面板 opt-in「断开后本机续播」，见开放问题）。
- **FR-13（权限与生命周期）**：Info.plist 声明本地网络用途与 Bonjour 服务；loopback 自验路径不得强依赖 Multicast  entitlement；接收器随开关/页面销毁可靠启停，App 退到后台后再回前台不残留重复监听。
- **FR-14（R21，多播 entitlement 与权限通道）**：iOS 工程以 `.entitlements` + xcconfig 注入方式声明 `com.apple.developer.networking.multicast`（不改写 pbxproj 签名段）；新增原生权限通道向 Dart 暴露两项事实——多播 entitlement 是否随包生效、本地网络隐私授权状态（undetermined/granted/denied）——并提供一次显式授权触发（首个物理扫描前）。Android 侧该通道恒报 granted（现有行为已验证）。
- **FR-15（R21，物理局域网发现模式）**：`CastDiscovery` 新增可单测的模式选择：仅当「iOS 且 entitlement 生效且本地网络已授权」（Android 恒真）时进入 physical-lan 模式——主 socket 绑 `0.0.0.0`，同一 socket 同时向多播组 `239.255.255.250:1900` 与 loopback `127.0.0.1:19001` 发 M-SEARCH，并 `joinMulticast` 接收电视主动 NOTIFY；其余情形维持现有 loopback-only 模式（含 R10 实证的 socket 饥饿防护：无 entitlement 绝不发多播）。真实电视与虚拟电视可在同一扫描窗口共存、按 UDN 去重。
- **FR-16（R21，权限降级与空态引导）**：授权拒绝/未决/entitlement 未生效时，扫描不报错、不挂起，设备列表空态给出中文原因与「去设置开启本地网络」指引，「手动输入地址」（Task 12）始终可达作为无多播兜底；扫描窗口时序与现网 4s 窗口一致。
- **FR-17（R21，引擎状态机线程硬化与晚绑定保证）**：`CastAVPlayerEngine` 的全部 AVPlayer/KVO 状态变更收敛到主线程（消除 `wantsToPlay` 数据竞争与 readyToPlay 早于 Play 时把状态楔死在 STOPPED 的竞态）；PlatformView 在接收器无头运行期间后挂载时，bridge 必须把当前活跃 engine 的 player 与最新 snapshot 绑定到新视图，保证「先投屏、后进调试页」必然出画且徽标与实际播放态一致。
- **FR-18（R21，虚拟电视验证面）**：调试页新增播放健康自检卡（engine 挂载、currentItem、item.status、timeControlStatus、playerLayer.isReadyForDisplay、layer 非零尺寸、2s 内位置是否推进）与「重新绑定画面」恢复动作（bridge 对所有存活视图重绑当前 player）；投屏控制面板（iOS）新增「查看虚拟电视」入口，跳转调试页且不中断投屏会话；持久化开关为开时 App 冷启动幂等自举接收器，消除「开关开着但接收器没起」的无头歧义。
- **FR-19（R30，Swift 接收器直链播放通道）**：`CastVirtualReceiver` 在既有 SOAP 分发之外新增公共入口 `play(url:metadata:completion:)`——仅在接收器 running（engine 非空）时可用；复用 `SetAVTransportURI` 的同一套 http/https scheme 校验（非法 scheme、空 URL、未运行均以明确 Error 失败且不得触碰 engine）；合法时在接收器串行队列依次调用 `engine.load(url:metadata:)` 与 `engine.play()`（engine 内部自行 hop 主线程，与既有 SOAP 路径的线程契约完全一致），等价于一次进程内 `SetAVTransportURI`+`Play`，不经过 SSDP/HTTP/SOAP。`CastReceiverBridge.handle(_:result:)` 新增 `case "playUrl"`，入参为 `{"url": "<http(s)>"}`，成功 `result(true)`，失败映射为稳定 code 的 `FlutterError`（未运行 `CAST_RECEIVER_NOT_RUNNING`、URL 非法 `CAST_INVALID_URL`），未知方法仍走 `FlutterMethodNotImplemented`。
- **FR-20（R30，Dart 侧 playUrl 通道封装）**：`VirtualReceiverHost` 新增 `Future<void> playUrl(String url)`，薄封装 `_methodChannel.invokeMethod<void>('playUrl', {'url': url})`；不做吞错，`PlatformException`/`MissingPluginException` 原样上抛由 UI 层映射中文反馈；与既有 start/stop/playbackHealth/rebindViews 同一 MethodChannel（`duanju/cast-receiver`），可注入假 channel 单测。
- **FR-21（R30，投屏上下文持久化 + 调试页 URL 播放卡）**：
  - 新增 `lib/cast/cast_playback_context.dart`：不可变值类型 `CastPlaybackContext`（`Drama`、当前 `Episode`、`episodeIndex`、剧/集标题便利字段），提供 `toJson`/`fromJson`（`Drama.toJson` + `Episode.raw`  round-trip；坏 JSON/缺字段安全返 null）；抽象接缝 `CastContextStore`（`save`/`load`/`clear`）与生产实现 `LocalStoreCastContextStore`，经 `LocalStore` 新字符串键 `castLastContext` 持久化，**只存剧/集索引与标题，不存任何代理 URL、token 或会话 id**。
  - `CastService` 构造函数新增**可选** `CastContextStore? contextStore`（默认 null，既有测试与行为零变化）；在 `connect()` 成功进入 connected 后、以及 `next()` 切集成功后各保存一次当前上下文（`_drama`/`_episodes[_index]`/`_index`）。播放页接线（`playback_page.dart`）传入由 `widget.store` 构造的真实 store。
  - 虚拟电视调试页新增「URL 播放」卡：① 可编辑 URL 输入框，初始预填最近一次 `VirtualReceiverStatus.mediaUrl`（状态机实证：SOAP Stop 不清 `mediaURL`，仅 receiver stop/teardown 清空），预填值仅作可编辑默认、不保证仍可播；② 「播放 URL」按钮——接收器运行中且输入非空才可点，Dart 侧先做 http/https 校验再调 `host.playUrl`，忙态守卫与成功/失败中文内联反馈；③ 「重播当前剧集」按钮——存在持久化上下文且接收器运行中才可点，重建 `Drama`/`Episode` 后经 `AppRepository.resolve` 取**新鲜** `PlaybackPlan`，空 url 或非空 `decryptionKey` 立即 `release` 该会话并按 `castResolveErrorMessage` 给中文错误（与 `_resolveCastable` 同契约），合法则 `host.playUrl(plan.url)`；页面登记该 cast-owned 会话，在下一次重播、页面 dispose、接收器停止时释放（dispose 沿用 LAN 出口卡的 `Future.sync` 同步发起模式，禁止零延时 timer）。
- **FR-22（R30，SSDP 报文标准合规与 ssdp:all 兼容探测）**：
  - `buildMSearch` 按 UPnP Device Architecture 1.1 §1.3.2 重构：`HOST` 头**固定**为 `239.255.255.250:1900`，与数据报实际目的地址（多播组/单播清扫主机/loopback）解耦；函数签名收敛为 `buildMSearch({String st = mediaRendererDeviceType, int mx = 2})`，传输目的地址继续由 `IoCastSsdpTransport` 负责。loopback 应答器 `isMSearch` 只判首行、`shouldRespond` 已支持 `ssdp:all`，固定 HOST 不影响虚拟电视发现。
  - 物理模式（`physicalLan`/`physicalLanUnicast`）在**首轮** `search()` 追加 `ST: ssdp:all` 兼容探测：`physicalLan` 向多播组发 typed + ssdp:all 两封；两种物理模式均对每台清扫主机追加一封 ssdp:all（1.2s 的重复清扫轮只发 typed ST，控制探测量）；ssdp:all 永不发往 loopback，`loopbackOnly` 模式探测序列与现状完全一致。`parseDeviceDescription` 的 MediaRenderer:1 + AVTransport controlURL 严格过滤保持不变，ssdp:all 带回的非渲染器应答在描述解析阶段被丢弃。
- **FR-23（R30，权限时序非阻塞与授权落地自动重扫）**：`CastDiscovery._resolveMode()` 不再 `await requestLocalNetwork()`（其 NWConnection 探针最长 10s）：首扫时把授权请求作为**不阻塞的在途 future** 发出（`_localNetworkPrompted` 一次性守卫保留，系统弹窗仍只弹一次），随即用非阻塞的 `capabilities()` 缓存快照（原生 `currentPayload()` 仅读锁内缓存）选择模式并立即开扫——fresh install 快照为 undetermined 时首扫确定性走 loopbackOnly，4s 窗口不被探针吃掉。探针 future 完成后重读 capabilities：若相对本次扫描所用模式升级为任一物理模式（undetermined→granted）且 discovery 未 dispose、历史上至少发起过一次扫描，则自动触发**恰好一次** `rescan()`（独立布尔守卫防重复；denied/未升级不重扫；dispose 后回调空转不崩）。通道异常仍确定性降级 loopbackOnly；手动地址入口、空态引导、手动重扫按钮行为不变。

## Non-Functional Requirements
- **NFR-1（零回归）**：不改动 CENC 解密与既有播放链路；`flutter analyze` 0 issue、`flutter test` 全绿（基线 137）、`cd native && go test -race ./...` 全绿；改动后 iPhone 真机本地播放（含 seek）仍正常。
- **NFR-2（隔离重写）**：投屏发送端与接收器代码为独立实现，不得 vendor 两个参考仓库源码；命名/风格与本仓一致；DLNA 报文按 UPnP 契约自行构造与解析。
- **NFR-3（安全）**：本机自验仅在 loopback 传递含随机 token 的代理 URL，不向局域网暴露明文；未来真实局域网出口（后续任务）必须绑 `0.0.0.0` + 随机 token + 本地网络授权，且不得在本轮提前打开。
- **NFR-4（健壮性）**：设备离线/SOAP 超时/描述 XML 解析失败有明确错误提示且不崩；重复点击连接、扫描中退出页面、快速切集等竞态受控；投屏会话不泄漏（断连/切集有 release）。
- **NFR-5（性能）**：轮询与发现不显著耗电（连接后 1s 轮询、断开即停）；接收器在关闭后端口立即释放，可再次开启。
- **NFR-6（可测性）**：Dart 的 SSDP 解析、描述 XML 解析、SOAP 动作构造、时间格式换算（秒 ↔ `HH:MM:SS`）需可单测，使用可注入的假 UDP/HTTP 端点，不依赖真机。
- **NFR-7（R21，权限门禁确定性）**：物理多播只能在 entitlement 生效且本地网络授权 granted 时启用；任一条件不满足必须回落到 loopback-only，扫描仍在既有 4s 窗口内正常结束（不挂起、无未捕获异常）；模式选择为纯函数，可用假权限状态穷举单测。
- **NFR-8（R21，AVFoundation 线程契约）**：`CastAVPlayerEngine` 对 `AVPlayer`/`AVPlayerItem` 的全部调用与 KVO 副作用只在主线程发生；新增/改动 Dart 代码 lcov 零未覆盖行，Swift 侧以既有 macOS harness/原生测试方式覆盖晚绑定与状态机竞态；质量门维持 `flutter analyze` 0 issue、全量 `flutter test` 绿、`go test -race` 绿（R20 基线 381 测试）。
- **NFR-9（R30，标准合规与向后兼容）**：M-SEARCH 固定 HOST 与 ssdp:all 增量不得改变 loopback 虚拟电视的发现行为（`CastSsdpResponder` 只判首行+ST，宿主 XCTest 与 Dart 协议测试需显式背书该不变量）；既有 472 例 Flutter 测试与 33 例 Swift 宿主测试只允许按新契约**更新断言**、不允许放松或删除，总数只增不减；新增/改动 Dart 代码 lcov 零未覆盖行；描述解析的 MediaRenderer:1 严格过滤、手动地址兜底、4s 扫描窗口、权限确定性降级（NFR-7）全部保持；质量门维持 `flutter analyze` 0 issue、全量 `flutter test --dart-define=DISABLE_REMOTE_IMAGES=true` 绿、`cd native && go test -race -count=1 ./...` 绿、`bash scripts/run_cast_receiver_host_tests.sh` 绿；Go 侧本轮零改动（不触碰 CENC 与 `cast_lan_exit.go`）。

## Constraints
- **Technical**: Flutter 3.47.9 / Dart ≥3.12 / Go 1.27 c-archive；iOS 15.1+；接收器用 Swift + AVFoundation/Network(或 BSD socket)，经 PlatformView 嵌入；发送端用 `dart:io`（`RawDatagramSocket`/`HttpServer` 不涉及，仅 client）。真机 iPhone14,7 / iOS 27.0.1 / UDID `00008110-001A40DA01D9401E`，Team `3MF33VYS33`。
- **Business**: 初始轮次验收以同一台 iPhone 的虚拟电视闭环为准；R21 起真实电视为正式目标，但验收受两个外部条件约束——Apple Developer 门户对 App ID `com.duanju.duanjuApp` 的 Multicast Networking capability 审批（账户持有人/Admin 操作，审批以工作日计），以及同 WiFi 真实 DLNA 电视的机房窗口；参考代码只可参考协议、不可拷贝；零生产回归优先。
- **Dependencies**: 现有 Go 本地代理（明文 loopback URL + token）、Task 10a 的 token 门禁局域网出口（`cast_lan_exit.go`，已含 `net.InterfaceAddrs` 枚举真实 LAN 地址）、AVFoundation、UPnP/DLNA 标准；无新增第三方 Flutter 依赖（优先纯 Dart/Swift 实现）。entitlement 注入优先走 `ios/Flutter/Debug.xcconfig`/`Release.xcconfig` 的 `CODE_SIGN_ENTITLEMENTS`，避免提交 pbxproj 工程文件 diff。

## Assumptions
- 同一 App 进程内，Swift 接收器经 loopback 访问 Go 代理 `127.0.0.1:<port>` 与 Dart media_kit 访问等价，AVPlayer 可正常拉取该明文 MP4（含 Range/206）。
- iOS 对 loopback 的 UDP/TCP 不收本地网络隐私弹窗限制；多播在缺少 entitlement 时会失败但被捕获，不影响 loopback 发现。
- 当前会话 `PlaybackPlan.url` 在投屏期间保持有效（Go 会话空闲 10 分钟才过期，正常观看窗口内可用）。
- DLNA 接收器无需解密能力，因为收到的已是明文 MP4。
- 虚拟电视与发送端同进程，故不需要 `UIBackgroundModes=audio` 保活（接收器以前台内嵌页运行）。
- R21 假设：Apple 审批通过后，带 multicast entitlement 的开发签名包在首次物理扫描时可正常触发本地网络隐私弹窗；审批未落地期间，手动地址（Task 12）路径与 loopback 自测不受影响，可独立交付与验证。
- R21 假设：真实 DLNA 电视接受 `http://<手机 LAN IP>:<随机端口>/cast/<token>/media.mp4` 形式的非标准端口明文 HTTP 源（部分老设备仅认 80/8080 的兼容性风险留 Task 19 真机矩阵确认）。

## Acceptance Criteria

### AC-1: 播放页出现 TV 入口
- **Given**: 用户在 iPhone 真机打开任意剧集进入播放页
- **When**: 控制层可见时
- **Then**: 竖屏右上角头部与横屏全屏控制头部均显示 TV 图标按钮；未连接为常规色，连接后为高亮态
- **Verification**: `human-judgment`
- **Notes**: 入口本轮仅 iOS 展示；点击打开设备列表（进入 AC-2）

### AC-2: 点击 TV 触发发现并展示设备列表
- **Given**: 播放页已打开且虚拟电视已在调试入口开启
- **When**: 用户点击 TV 按钮
- **Then**: 列表进入扫描态，约数秒内出现名为「红果鉴虚拟电视」的 MediaRenderer 设备（含名称/类型）；停止扫描/重扫可用；设备不重复出现
- **Verification**: `programmatic`
- **Notes**: 可程序化判定发现回调至少产出 1 台 USN 唯一、controlURL 非空的设备；UI 呈现辅以人眼

### AC-3: 连接后电视端清晰播放当前剧集
- **Given**: 设备列表中有虚拟电视且当前剧集已可播放
- **When**: 用户点击该设备连接
- **Then**: 本机播放暂停；虚拟电视内嵌画面出现连续视频、有声音、音画同步；代理对该 URL 返回 200/206；电视端位置随时间推进、时长有效
- **Verification**: `human-judgment`
- **Notes**: 程序化信号：AVPlayer `rate=1`、`GetPositionInfo` TrackDuration>0 且 RelTime 单调推进、代理有 200/206；画面清晰/音画同步为人眼复核

### AC-4: 播放 / 暂停
- **Given**: 已投屏并在播放
- **When**: 用户在面板点暂停，再点播放
- **Then**: `GetTransportInfo` 状态在 PAUSED 与 PLAYING 间切换；电视画面随之暂停/继续；面板按钮态与之一致
- **Verification**: `programmatic`
- **Notes**: 状态回读为准；画面停/动辅以人眼

### AC-5: Seek 跳转
- **Given**: 已投屏播放中，时长已知
- **When**: 用户把进度条拖到某时刻 t
- **Then**: 发出 `Seek REL_TIME`，2 秒内 `GetPositionInfo` 回读位置与 t 误差 ≤2s，画面从该位置继续
- **Verification**: `programmatic`
- **Notes**: 画面跳转正确性辅以人眼；至少验证前拖与回拖各一次

### AC-6: 下一集
- **Given**: 已投屏播放第 N 集且存在第 N+1 集
- **When**: 用户点「下一集」
- **Then**: 电视收到新 URL 的 `SetAVTransportURI` 并 Play；回读时长/位置复位、标题更新为第 N+1 集；上一集投屏会话被释放
- **Verification**: `programmatic`
- **Notes**: 程序化对比新旧 media URL 不同、位置从接近 0 重新推进、release 被调用；无下一集时按钮禁用

### AC-7: 音量控制
- **Given**: 已投屏
- **When**: 用户拖动音量滑杆到 v（0–100）
- **Then**: 发出 `SetVolume`，`GetVolume` 回读与 v 误差 ≤3；电视端响度随之变化
- **Verification**: `programmatic`
- **Notes**: 响度变化为人耳复核；回读数值为程序化判定

### AC-8: 虚拟电视调试入口与生命周期
- **Given**: 用户进入 设置 → 诊断
- **When**: 打开「投屏虚拟电视（调试）」并进入其页面
- **Then**: 我们的 Flutter 页面内嵌入显示虚拟电视画面/状态叠加层，SSDP/DLNA 端口开始监听；关闭开关或离开页面后端口与播放立即停止、可再次开启；默认安装状态为关闭；关闭态下列表扫描不到该设备
- **Verification**: `programmatic`
- **Notes**: 端口监听/设备可被发现与否可程序化；嵌入 UI 呈现质量为人眼复核

### AC-9: 既有播放与质量门零回归
- **Given**: 完成投屏改动
- **When**: 运行质量门并在真机做一次本地播放冒烟
- **Then**: `flutter analyze` 0 issue、`flutter test` 全绿、`cd native && go test -race ./...` 全绿；未投屏的原有本地播放（含一次 seek）仍清晰正常
- **Verification**: `programmatic`
- **Notes**: 本地播放冒烟以人眼确认画面/声音；命令结果为程序化

### AC-10: 断开投屏与资源释放
- **Given**: 已投屏
- **When**: 用户点断开
- **Then**: 向电视发 Stop、停止轮询、投屏期创建的播放会话全部 release；App 不崩溃、不残留重复投屏连接；本机播放器处于确定状态（默认暂停，不误自动播放）
- **Verification**: `programmatic`
- **Notes**: 以会话 release 计数/无新建孤儿会话、轮询停止为准

### AC-11: iOS 物理局域网 SSDP 多播自动发现（R21）
- **Given**: iPhone 与至少一台 DLNA MediaRenderer 电视处于同一 WiFi，App 携带已生效的 Multicast entitlement 且本地网络授权已 granted
- **When**: 用户在播放页点 TV 触发扫描
- **Then**: 4s 扫描窗口内设备列表出现真实电视（friendlyName/UDN/controlURL 齐全），同时 loopback 虚拟电视（若开启）仍可被发现；真实电视与虚拟电视按 UDN 去重、不重复
- **Verification**: `programmatic`（模式选择与报文构造用假 socket 单测）+ `human-judgment`（真机+真电视机房窗口复核）
- **Notes**: 真机复核证据落 gitignored `build/verify/cast-ios/`；对应 Task 19，外部条件未满足前不得标记完成

### AC-12: 权限不具备时确定性降级（R21）
- **Given**: entitlement 未生效，或本地网络授权为 denied/undetermined
- **When**: 用户触发扫描
- **Then**: 发现链路进入 loopback-only 模式，扫描在既有 4s 窗口内正常结束（不挂起、无未捕获异常、无 R10 实证的 socket 读饥饿）；虚拟电视发现行为与 R20 完全一致；「手动输入地址」全程可达
- **Verification**: `programmatic`
- **Notes**: 用假权限状态穷举模式选择纯函数；物理模式启用条件必须三者全真（iOS 平台判定 + entitlement + granted）

### AC-13: 本地网络隐私授权流程与状态可见（R21）
- **Given**: 首次进入物理扫描且授权状态为 undetermined
- **When**: 扫描开始
- **Then**: 系统弹出本地网络隐私弹窗（文案取 Info.plist `NSLocalNetworkUsageDescription`）；弹窗结果经原生通道回传 Dart；拒绝后设备列表空态展示中文原因与「去设置开启」指引，重扫不重复弹窗
- **Verification**: `human-judgment`（真机弹窗交互）+ `programmatic`（状态映射与空态文案单测）
- **Notes**: `NSBonjourServices=(_ssdp._udp)` 已在 Info.plist；entitlement 与隐私授权是两个独立机制，缺一不可

### AC-14: 无头投屏后进入调试页必然出画且状态一致（R21，缺陷修复）
- **Given**: 虚拟电视开关已开、接收器在调试页关闭状态下无头运行，用户从播放页完成投屏且电视端正在发声播放
- **When**: 用户重新进入 设置 → 诊断 → 投屏虚拟电视
- **Then**: 16:9 画面在首帧布局后显示当前剧集实时视频（非黑帧/非待机占位），徽标显示「播放中」，进度随时间推进；引擎状态机不存在 readyToPlay 早于 Play 导致的 STOPPED 楔死
- **Verification**: `programmatic`（Swift 晚绑定/状态机竞态原生测试 + Dart 调试页 widget 测试）+ `human-judgment`（真机截图/录屏复核）
- **Notes**: 对应反馈问题 2；根因候选含 `wantsToPlay` 跨线程数据竞争与晚挂载视图绑定，修复以运行时取证确认，不静态臆断

### AC-15: 播放健康自检与一键画面重绑（R21）
- **Given**: 调试页处于投屏中
- **When**: 用户查看健康自检卡或点击「重新绑定画面」
- **Then**: 自检卡展示 engine 挂载、currentItem、item.status、timeControlStatus、playerLayer.isReadyForDisplay、layer 尺寸、2s 位置推进七项信号；画面异常时点击重绑后所有存活 PlatformView 重新绑定当前 player 并恢复出画；自检结果可被测试 fake 驱动
- **Verification**: `programmatic`（通道 payload 映射、widget 渲染、重绑调用记录单测）+ `human-judgment`（真机黑帧恢复复核）

### AC-16: 控制面板直达虚拟电视（R21）
- **Given**: iOS 上已投屏（含 loopback 与真实电视两种会话）
- **When**: 用户在投屏控制面板点「查看虚拟电视」
- **Then**: 跳转虚拟电视调试页，投屏会话不中断（SOAP 轮询继续、电视端播放不停）；Android 不显示该入口（接收器 iOS-only）
- **Verification**: `programmatic`（widget 测试断言导航与 cast 会话无 dispose/stop 调用）

### AC-17: 真实 DLNA 电视端到端投屏（R21，TR-10.2 收口）
- **Given**: 同 WiFi 真实 DLNA 电视（手动地址路径或多播发现路径任一可达）
- **When**: 连接并播放一集，依次执行 seek/暂停/播放/下一集/音量
- **Then**: 电视真实出画发声；媒体请求经 token 出口带 Range 返回 206；GetPositionInfo 回读误差 ≤2s、音量回读误差 ≤3；断开后 token 撤销、0.0.0.0 监听关闭、cast-owned 会话 release（Task 13 守卫背书）
- **Verification**: `human-judgment`（电视端实拍）+ `programmatic`（出口日志/请求计数/令牌状态取证）
- **Notes**: 外部阻塞项；手动地址路径不依赖 entitlement 可先行，多播路径依赖 Task 14 审批

### AC-18: 接收器冷启动幂等自举（R21）
- **Given**: 用户上一次退出前虚拟电视开关为开
- **When**: App 冷启动完成
- **Then**: 接收器幂等拉起（SSDP/HTTP 端口监听恢复、无重复实例），播放页 TV 扫描可直接发现虚拟电视；开关为关时冷启动不产生任何监听端口
- **Verification**: `programmatic`（启动钩子单测：flag 开调用一次 start、flag 关零调用、重复 start 幂等）
- **Notes**: 端口暴露面不超过用户显式开关的既有承诺；默认安装仍为关闭态

### AC-19: 接收器直链播放通道 playUrl（R30）
- **Given**: 虚拟电视接收器处于 running（engine 已挂载）
- **When**: Bridge 收到 `playUrl` 方法调用且入参 URL 为合法 http/https 地址
- **Then**: 接收器对当前 engine 依次执行一次 `load(url:metadata:)` 与 `play()`，状态快照的 mediaURL 更新为该 URL 且状态走向 PLAYING；全程不经过 SSDP/SOAP 监听
- **Verification**: `programmatic`（Swift 宿主 XCTest：FakeMediaEngine 记录调用顺序与 URL；未运行/非法 scheme/空 URL 返回失败且 engine 零调用；Bridge 错误码 `CAST_RECEIVER_NOT_RUNNING`/`CAST_INVALID_URL` 经 `swiftc -typecheck` 与通道契约背书）
- **Notes**: 不新增 Flutter-free 生产文件时 `run_cast_receiver_host_tests.sh` 的 PRODUCTION_FILES 无需变更；Bridge 属 Flutter 依赖文件，仅入 pbxproj 并由 typecheck 覆盖

### AC-20: Dart 侧 playUrl 通道封装（R30）
- **Given**: 注入假 MethodChannel 的 `VirtualReceiverHost`
- **When**: 调用 `host.playUrl('https://example.com/a.mp4')`
- **Then**: 通道发出单次 `playUrl` 方法调用且参数为 `{'url': 'https://example.com/a.mp4'}`；原生返回 `PlatformException` 时异常原样上抛，不被吞掉
- **Verification**: `programmatic`（`virtual_receiver_host_test.dart` 新增方法名/参数/异常透传用例）

### AC-21: 调试页 URL 播放卡独立验证画面（R30，用户问题 A）
- **Given**: 用户已退出播放页（`PlaybackPage.dispose` 已触发 SOAP Stop 与 Go 会话释放），虚拟电视开关仍为开、接收器 running
- **When**: 用户进入 设置→诊断→投屏虚拟电视，在「URL 播放」卡输入任意合法 http(s) URL 并点「播放 URL」
- **Then**: 输入框预填最近一次 `mediaUrl`（Stop 后仍可见、teardown 后为空）；点击后接收器直接加载并播放该 URL，16:9 画面与状态徽标实时更新，全程不依赖任何播放页投屏会话；非法 URL/未运行/通道错误给出中文内联反馈且不崩溃
- **Verification**: `programmatic`（widget 测试：预填、按钮启用门控、Dart scheme 校验、playUrl 调用与错误文案）+ `human-judgment`（真机退出播放页后独立播放的画面复核，随 Task 19a）
- **Notes**: 对应 G10 的任意 URL 路径

### AC-22: 一键重播最近投屏剧集（R30，用户问题 A 的新鲜地址路径）
- **Given**: 本机曾成功投屏过某剧某集（`CastService` 已写入 `castLastContext`），随后播放页退出、旧 Go 代理会话已释放
- **When**: 用户在调试页「URL 播放」卡点「重播当前剧集」
- **Then**: 页面按持久化上下文重新 `repository.resolve` 出新鲜明文 plan（拒绝空 url/非空 decryptionKey 并立即 release + 中文错误），成功则经 `playUrl` 在虚拟电视播放；页面持有的 cast-owned 会话在再次重播/离开页面/接收器停止时被释放，无会话泄漏
- **Verification**: `programmatic`（`cast_playback_context_test.dart` 序列化 round-trip/坏 JSON；CastService 保存时机单测；调试页 widget 测试覆盖 resolve 成功/加密 plan 拒绝/release 时机/dispose 回收）
- **Notes**: 持久化内容仅剧/集索引与标题，不含 URL/token/会话 id；新增 Dart 代码 lcov 零未覆盖行

### AC-23: SSDP 标准合规与权限时序修复（R30，用户问题 B）
- **Given**: iPhone 与真实 DLNA MediaRenderer 处于同一 WiFi，App 携带 entitlement 且本地网络授权可被授予
- **When**: 用户首次打开设备列表（授权状态 initially undetermined）并在系统弹窗允许本地网络
- **Then**: 首扫不等待 10s 探针即按当前缓存快照开扫（undetermined 时 loopbackOnly，4s 窗口正常结束）；授权落地后自动触发恰好一次物理模式重扫；所有 M-SEARCH（多播组、单播清扫、loopback）报文均携带固定 `HOST: 239.255.255.250:1900`，物理模式首轮额外发出 `ST: ssdp:all` 兼容探测且非渲染器应答在描述解析阶段被过滤；真实电视在扫描窗口内被确定性发现并可沿既有标准路径（描述→SetAVTransportURI→Play→SOAP 遥控）完成投屏
- **Verification**: `programmatic`（协议测试断言任意 ST/目的地址下 HOST 固定；记录型假 socket 断言 ssdp:all 仅物理模式首轮、不发 loopback；假权限 Completer 门控断言首扫非阻塞、授权升级恰好一次自动 rescan、denied 不重扫、dispose 空转安全）+ `human-judgment`（真机+真实电视发现/投屏矩阵，随 Task 19b）
- **Notes**: 既有 `cast_protocol_test.dart` L189-196 与 `cast_io_transport_test.dart` 清扫断言按新契约更新（目的地址不变、HOST 与 ST 断言更新），断言强度不得放松

## Open Questions
- [x] 真实局域网电视的交付时点：**R21（2026-11-10）已决策启动**——Go token 出口（Task 10a/10c）与手动地址路径（Task 12）已就绪，本轮补齐 entitlement 工程化、权限通道、物理多播发现模式（Task 14/15）与真机端到端（Task 19）；Apple 审批与真机电视窗口为外部约束，代码交付不被其阻塞。
- [ ] Multicast capability 的 Apple Developer 门户申请人与排期：需 Account Holder/Admin 在 App ID `com.duanju.duanjuApp` 提交 Multicast Networking 申请并等待 Apple 人工审批。**合入策略已决策（Task 14/Round 23 落地）**：`ios/Runner/Runner.entitlements` 随仓提交但默认不生效，`Debug.xcconfig`/`Release.xcconfig` 以 `#include? "CastMulticast.local.xcconfig"` 可选注入 `CODE_SIGN_ENTITLEMENTS`，本地开关文件 gitignore（模板 `CastMulticast.local.xcconfig.example` 随仓）；审批落地前主干零 entitlement、自动签名不受影响，审批通过后打开本地开关即可，代码零改动。门户申请人/审批排期仍待业务侧确认。
- [ ] 冷启动自举的挂载点：在 `AppScope`/应用启动钩子的哪一层调用接收器幂等 start（需与现有 `duanju/device` 通道初始化时序对齐），以及自举失败时的静默重试/日记记录策略。
- [ ] 健康自检卡的可见范围：当前规划仅在 设置→诊断 调试页展示（不上播放页/控制面板），确认不增加正式用户可见面。
- [x] DLNA 之外是否需要 BDLE（乐播）/AirPlay 以覆盖真实智能电视：**Task 10e（Round 15）已决策**——保留自研 DLNA 为零授权费基线；大陆真机以乐播 LBLelinkKit 发送端-推送为主、DLNA 兜底（有条件 GO，前置商务报价 + Multicast entitlement + 真机 POC，落地 Task 10g）；否决自研 AirPlay 接收端 / Google Cast / Miracast / DIAL；AirPlay 发送端（AVRoutePickerView）因 libmpv 不接 AirPlay 路由、音量只能走系统且仅覆盖水货 Apple TV 与索尼/三星/LG，列 P2 延后。
- [x] 投屏连接成功后本机播放的最终策略：**Task 11（Round 18）已决策并落地**——默认保持暂停（现行为不变），在投屏控制面板提供显式 opt-in 开关「断开后本机续播」（`castResumeOnDisconnect`，默认 false、持久化）。开启后断开时按 `CastService.disconnect()` 回传的电视端集/位置快照续播：同集 seek+play（不重建 Go 会话），跨集走 `play(index,position:)`；`CastService.dispose`（离开页面）不触发续播。
- [ ] 「下一集」的媒体来源：投屏专用 `repository.resolve`（当前设计，与本机播放器解耦）还是镜像本机 `PlaybackSession`（实现更省但耦合本机播放态）。
- [x] TV 按钮是否在 Android 同步显示：**Task 10f（Round 16）已决策并落地**——同步显示。发送端入口 iOS+Android（`castEntrySupported`），Dart DLNA 内核与 Go token 局域网出口平台中立；Android 多播发现改为主 socket 绑 `0.0.0.0` 直发 M-SEARCH（旧的 100ms 一次性探针 socket 收不到电视单播应答）。本机虚拟电视接收器 iOS-only（`castVirtualReceiverSupported`），Android 无调试入口；真机端到端留 Task 10d。
- [x] 多播发现受限时的手动地址兜底：**Task 12（Round 19）已决策并落地**——在设备列表弹窗（非调试页）底部常驻「手动输入地址」入口，输入 renderer 的设备描述 URL（如 `192.168.1.10:52235/description.xml`，裸 host 默认补 18080 端口与 `/description.xml`），经 `parseManualDescriptionUrl` 归一后由 `CastDiscovery.resolveManualRenderer` 仅走 HTTP 解析、**不绑定任何 SSDP socket、不触发多播**，成功后复用唯一 `connect()` 路径（LAN/loopback 处理与发现设备完全一致）。该路径同时解耦 10b（Multicast entitlement）与 10d（真机电视）：真实电视可经既有 token 局域网出口完成无多播授权的端到端验证。
- [x] 退出播放页是否应保活投屏会话（R30）：**已决策——保持现有 teardown 生命周期，不做投屏保活**。`PlaybackPage.dispose` → `CastService.dispose`（SOAP Stop + cast-owned 会话释放 + 令牌撤销）是显式且被 Task 11/13 测试覆盖的契约，改为保活会引入后台会话泄漏与音频抢占面；用户「退出播放器后验证画面」的诉求由 FR-19..FR-21 的独立 URL 播放/重播能力满足，而非延长投屏会话寿命。
- [x] 重播上下文的持久化介质（R30）：**已决策——走 `LocalStore` 新键 `castLastContext`**，与 `castVirtualReceiver`/`castResumeOnDisconnect` 的偏好持久化范式一致；只存 `Drama.toJson`、`Episode.raw`、index 与标题（重新 resolve 的索引数据），不存代理 URL/token/会话 id，无敏感面；内存 app-scope 方案因冷启动丢失被否。重播所需的新鲜明文地址一律在点击时重新 `repository.resolve`，不持久化任何易失地址。
- [ ] ssdp:all 兼容探测的流量上限（R30）：现行缓解为首轮双 ST、1.2s 重复轮仅 typed ST，且子网枚举有 /20 硬上限（最坏 4094 主机×2 封）；真机（尤其办公网 /22）观测到电量/网络压力或电视应答风暴后，再决定是否把 ssdp:all 限制为仅多播组、不对清扫主机发送。
- [ ] 调试页重播会话的 Go 会话池占用（R30）：调试页重播持有一个 cast-owned 明文会话直到下次重播/离开页面/接收器停止；若用户长时间停留在调试页连续重播多集，需确认 8 会话池上限下与预加载会话的竞争关系，必要时在重播前先释放上一会话（当前设计已如此）并在 Task 19a 真机观察 `session_end` 闭合。

## Critical Files for Implementation
- `lib/cast/cast_service.dart`（新增）— 投屏编排核心：发现开关、连接、状态轮询、媒体解析/复用、play/pause/seek/next/volume、断开与 release。
- `lib/cast/cast_dlna_client.dart` + `lib/cast/cast_discovery.dart`（新增）— DLNA SOAP 客户端与 SSDP 发现/描述解析（纯 Dart，可单测）。
- `lib/ui/player/portrait_player_page.dart` — 竖屏 `_header()`（约 L569–617）挂载 TV 按钮并接入投屏状态。
- `lib/ui/cast/cast_sheets.dart`（新增）— 设备列表弹窗与投屏控制面板（Seek/播放暂停/下一集/音量/状态回显）。
- `lib/playback_session.dart` — 暴露当前 `PlaybackPlan.url` 只读访问并支持投屏时暂停/断开后确定性恢复（约 L189、L495 起的 play 逻辑）。
- `ios/Runner/CastReceiver/*.swift`（新增）与 `ios/Runner/AppDelegate.swift` — Swift 虚拟接收器（SSDP+DLNA+AVPlayer）、PlatformView 工厂与 MethodChannel 注册。
- `ios/Runner/Info.plist` — 增加 `NSLocalNetworkUsageDescription`、`NSBonjourServices`（保留现有 `NSAllowsLocalNetworking`）。
- `ios/Runner/Runner.entitlements`（R21 新增）+ `ios/Flutter/Debug.xcconfig`/`Release.xcconfig`（R21 改）— 声明 `com.apple.developer.networking.multicast` 并经 `CODE_SIGN_ENTITLEMENTS` 注入，规避 pbxproj 工程文件 diff。
- `ios/Runner/CastReceiver/CastAVPlayerEngine.swift` + `CastReceiverBridge.swift`（R21 改）— 引擎主线程状态机硬化、晚绑定保证、健康自检与画面重绑通道。
- `lib/cast/cast_discovery.dart` + 新增 `lib/cast/cast_lan_permission.dart`（R21）— 物理/loopback 发现模式选择纯函数、多播+loopback 同 socket 探测、NOTIFY 接收、权限状态模型与原生通道封装。
- `lib/ui/cast/virtual_tv_debug_page.dart` + `lib/ui/cast/cast_sheets.dart`（R21 改）— 健康自检卡、重绑按钮、控制面板「查看虚拟电视」入口与权限空态引导。
- `ios/Runner/CastReceiver/CastVirtualReceiver.swift` + `CastReceiverBridge.swift`（R30 改）— 新增公共 `play(url:metadata:completion:)` 直链播放入口与 `playUrl` 方法通道分发（scheme 校验、未运行/非法 URL 错误码），复用既有 engine 主线程 hop 契约，不新增 Flutter-free 生产文件。
- `lib/cast/virtual_receiver_host.dart`（R30 改）— 新增 `playUrl` 薄封装；配套 `test/cast/virtual_receiver_host_test.dart`。
- `lib/cast/cast_playback_context.dart`（R30 新增）+ `lib/local_store.dart`（R30 改，新键 `castLastContext`）— 投屏上下文值类型、JSON round-trip 与 `CastContextStore` 接缝/本地实现。
- `lib/cast/cast_service.dart`（R30 改）+ `lib/ui/player/playback_page.dart`（R30 改）— 可选注入 `CastContextStore`，connect/next 成功后保存上下文，默认 null 零回归。
- `lib/ui/cast/virtual_tv_debug_page.dart`（R30 再改）— 「URL 播放」卡（任意 URL 直播 + 最近剧集新鲜 resolve 重播 + mediaUrl 预填 + cast-owned 会话回收）。
- `lib/cast/cast_protocol.dart` + `lib/cast/cast_discovery.dart`（R30 改）— `buildMSearch` 固定标准 HOST、物理模式首轮 ssdp:all 兼容探测、`_resolveMode` 非阻塞首扫与授权落地自动重扫；配套更新 `test/cast/cast_protocol_test.dart`、`cast_io_transport_test.dart`、`cast_discovery_test.dart`、`cast_discovery_mode_test.dart`。
