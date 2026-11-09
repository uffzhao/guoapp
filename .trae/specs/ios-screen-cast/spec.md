# iOS 投屏（DLNA）能力 + 本机虚拟电视接收器 - Product Requirement Document

## Overview
- **Summary**: 在 iPhone 真机「红果鉴」App 的播放页新增投屏入口，通过 DLNA/UPnP（MediaRenderer）协议搜索并连接投屏设备，把当前剧集投到电视端播放，并提供播放/暂停/Seek/下一集/音量控制面板。由于真机自验缺少第二台局域网电视，在 App 内嵌入一个用 Swift 重写的「虚拟电视接收器」（SSDP 发现 + DLNA SOAP 控制 + AVPlayer 渲染），通过「设置 → 诊断」调试入口打开，界面以内嵌 PlatformView 的方式出现在我们自己的 Flutter 页面中，用于端到端自测。
- **Purpose**: 打通「发送端（手机控制）→ 投屏协议 → 接收端（电视）拉流播放与控制」的完整闭环，验证红果 CENC 解密后的明文 MP4 可以被标准 DLNA 接收器正常播放与遥控，为后续真实智能电视（局域网）投屏铺路。
- **Target Users**: 内部开发/测试（调试入口），以及后续具备局域网 DLNA 电视的真实用户（本轮不交付真实局域网验收）。

## Goals
- G1：播放页提供明确的 TV 投屏按钮（iOS 竖屏与横屏控制层均可见）。
- G2：点击后调用投屏内核搜索设备，实时展示设备列表（扫描中/发现/可重扫）。
- G3：在 iPhone 本机可启动一个「虚拟电视」DLNA MediaRenderer，能被发送端发现并连接。
- G4：投屏成功后，虚拟电视端清晰播放当前剧集（视频有画面、音频正常、可拉到 Go 本地代理输出的明文 MP4）。
- G5：投屏控制面板支持 Seek、播放、暂停、下一集、音量，且电视端实际响应、状态回显一致。
- G6：调试入口可开关虚拟电视；接收器开关与生命周期受控，默认关闭。
- G7：不破坏既有本地播放与已冻结的 CENC 解密链路。

## Non-Goals (Out of Scope)
- 本轮**不**以真实局域网物理电视作为验收目标（仅本机虚拟电视 loopback 自测）；真实电视联调列为后续任务。
- **不**实现 BDLE（乐播 Lelink）/ AirPlay / Google Cast / DIAL 等除 DLNA 之外的协议族（虚拟接收器本身只要求 DLNA MediaRenderer 契约）。
- **不**改动 Go CENC 解密逻辑（`mp4_cenc.go`、`app_stream.go` 的会话/解密代码保持等价）。本轮数据面复用现有 loopback 代理 URL，不新增 `0.0.0.0` 局域网监听器。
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

## Non-Functional Requirements
- **NFR-1（零回归）**：不改动 CENC 解密与既有播放链路；`flutter analyze` 0 issue、`flutter test` 全绿（基线 137）、`cd native && go test -race ./...` 全绿；改动后 iPhone 真机本地播放（含 seek）仍正常。
- **NFR-2（隔离重写）**：投屏发送端与接收器代码为独立实现，不得 vendor 两个参考仓库源码；命名/风格与本仓一致；DLNA 报文按 UPnP 契约自行构造与解析。
- **NFR-3（安全）**：本机自验仅在 loopback 传递含随机 token 的代理 URL，不向局域网暴露明文；未来真实局域网出口（后续任务）必须绑 `0.0.0.0` + 随机 token + 本地网络授权，且不得在本轮提前打开。
- **NFR-4（健壮性）**：设备离线/SOAP 超时/描述 XML 解析失败有明确错误提示且不崩；重复点击连接、扫描中退出页面、快速切集等竞态受控；投屏会话不泄漏（断连/切集有 release）。
- **NFR-5（性能）**：轮询与发现不显著耗电（连接后 1s 轮询、断开即停）；接收器在关闭后端口立即释放，可再次开启。
- **NFR-6（可测性）**：Dart 的 SSDP 解析、描述 XML 解析、SOAP 动作构造、时间格式换算（秒 ↔ `HH:MM:SS`）需可单测，使用可注入的假 UDP/HTTP 端点，不依赖真机。

## Constraints
- **Technical**: Flutter 3.47.9 / Dart ≥3.12 / Go 1.27 c-archive；iOS 15.1+；接收器用 Swift + AVFoundation/Network(或 BSD socket)，经 PlatformView 嵌入；发送端用 `dart:io`（`RawDatagramSocket`/`HttpServer` 不涉及，仅 client）。真机 iPhone14,7 / iOS 27.0.1 / UDID `00008110-001A40DA01D9401E`，Team `3MF33VYS33`。
- **Business**: 本轮验收以同一台 iPhone 的虚拟电视闭环为准；参考代码只可参考协议、不可拷贝；零生产回归优先。
- **Dependencies**: 现有 Go 本地代理（明文 loopback URL + token）、AVFoundation、UPnP/DLNA 标准；无新增第三方 Flutter 依赖（优先纯 Dart/Swift 实现）。

## Assumptions
- 同一 App 进程内，Swift 接收器经 loopback 访问 Go 代理 `127.0.0.1:<port>` 与 Dart media_kit 访问等价，AVPlayer 可正常拉取该明文 MP4（含 Range/206）。
- iOS 对 loopback 的 UDP/TCP 不收本地网络隐私弹窗限制；多播在缺少 entitlement 时会失败但被捕获，不影响 loopback 发现。
- 当前会话 `PlaybackPlan.url` 在投屏期间保持有效（Go 会话空闲 10 分钟才过期，正常观看窗口内可用）。
- DLNA 接收器无需解密能力，因为收到的已是明文 MP4。
- 虚拟电视与发送端同进程，故不需要 `UIBackgroundModes=audio` 保活（接收器以前台内嵌页运行）。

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

## Open Questions
- [ ] 真实局域网电视的交付时点：是否在本轮之后追加「Go 新增 `0.0.0.0` + token 媒体出口 + Multicast entitlement + 真机电视联调」任务（当前列为 Non-Goal/低优先后续）。
- [x] DLNA 之外是否需要 BDLE（乐播）/AirPlay 以覆盖真实智能电视：**Task 10e（Round 15）已决策**——保留自研 DLNA 为零授权费基线；大陆真机以乐播 LBLelinkKit 发送端-推送为主、DLNA 兜底（有条件 GO，前置商务报价 + Multicast entitlement + 真机 POC，落地 Task 10g）；否决自研 AirPlay 接收端 / Google Cast / Miracast / DIAL；AirPlay 发送端（AVRoutePickerView）因 libmpv 不接 AirPlay 路由、音量只能走系统且仅覆盖水货 Apple TV 与索尼/三星/LG，列 P2 延后。
- [x] 投屏连接成功后本机播放的最终策略：**Task 11（Round 18）已决策并落地**——默认保持暂停（现行为不变），在投屏控制面板提供显式 opt-in 开关「断开后本机续播」（`castResumeOnDisconnect`，默认 false、持久化）。开启后断开时按 `CastService.disconnect()` 回传的电视端集/位置快照续播：同集 seek+play（不重建 Go 会话），跨集走 `play(index,position:)`；`CastService.dispose`（离开页面）不触发续播。
- [ ] 「下一集」的媒体来源：投屏专用 `repository.resolve`（当前设计，与本机播放器解耦）还是镜像本机 `PlaybackSession`（实现更省但耦合本机播放态）。
- [x] TV 按钮是否在 Android 同步显示：**Task 10f（Round 16）已决策并落地**——同步显示。发送端入口 iOS+Android（`castEntrySupported`），Dart DLNA 内核与 Go token 局域网出口平台中立；Android 多播发现改为主 socket 绑 `0.0.0.0` 直发 M-SEARCH（旧的 100ms 一次性探针 socket 收不到电视单播应答）。本机虚拟电视接收器 iOS-only（`castVirtualReceiverSupported`），Android 无调试入口；真机端到端留 Task 10d。
- [x] 多播发现受限时的手动地址兜底：**Task 12（Round 19）已决策并落地**——在设备列表弹窗（非调试页）底部常驻「手动输入地址」入口，输入 renderer 的设备描述 URL（如 `192.168.1.10:52235/description.xml`，裸 host 默认补 18080 端口与 `/description.xml`），经 `parseManualDescriptionUrl` 归一后由 `CastDiscovery.resolveManualRenderer` 仅走 HTTP 解析、**不绑定任何 SSDP socket、不触发多播**，成功后复用唯一 `connect()` 路径（LAN/loopback 处理与发现设备完全一致）。该路径同时解耦 10b（Multicast entitlement）与 10d（真机电视）：真实电视可经既有 token 局域网出口完成无多播授权的端到端验证。

## Critical Files for Implementation
- `lib/cast/cast_service.dart`（新增）— 投屏编排核心：发现开关、连接、状态轮询、媒体解析/复用、play/pause/seek/next/volume、断开与 release。
- `lib/cast/cast_dlna_client.dart` + `lib/cast/cast_discovery.dart`（新增）— DLNA SOAP 客户端与 SSDP 发现/描述解析（纯 Dart，可单测）。
- `lib/ui/player/portrait_player_page.dart` — 竖屏 `_header()`（约 L569–617）挂载 TV 按钮并接入投屏状态。
- `lib/ui/cast/cast_sheets.dart`（新增）— 设备列表弹窗与投屏控制面板（Seek/播放暂停/下一集/音量/状态回显）。
- `lib/playback_session.dart` — 暴露当前 `PlaybackPlan.url` 只读访问并支持投屏时暂停/断开后确定性恢复（约 L189、L495 起的 play 逻辑）。
- `ios/Runner/CastReceiver/*.swift`（新增）与 `ios/Runner/AppDelegate.swift` — Swift 虚拟接收器（SSDP+DLNA+AVPlayer）、PlatformView 工厂与 MethodChannel 注册。
- `ios/Runner/Info.plist` — 增加 `NSLocalNetworkUsageDescription`、`NSBonjourServices`（保留现有 `NSAllowsLocalNetworking`）。
