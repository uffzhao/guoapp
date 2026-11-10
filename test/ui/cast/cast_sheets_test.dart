import 'dart:async';

import 'package:duanju_app/cast/cast_device.dart';
import 'package:duanju_app/cast/cast_discovery.dart';
import 'package:duanju_app/cast/cast_dlna_client.dart';
import 'package:duanju_app/cast/cast_service.dart';
import 'package:duanju_app/cast/virtual_receiver_host.dart';
import 'package:duanju_app/local_store.dart';
import 'package:duanju_app/models.dart';
import 'package:duanju_app/ui/cast/cast_sheets.dart';
import 'package:duanju_app/ui/app_scope.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/fakes.dart';

class _FakeSsdp implements CastSsdpTransport {
  final StreamController<SsdpReply> controller =
      StreamController<SsdpReply>.broadcast();
  int searches = 0;

  void emit(String data) => controller.add(SsdpReply(data));

  @override
  Stream<SsdpReply> get replies => controller.stream;

  @override
  CastDiscoveryMode get mode => CastDiscoveryMode.physicalLan;

  @override
  void search({String st = mediaRendererDeviceType, int mx = 2}) =>
      searches++;

  @override
  Future<void> dispose() async {}
}

class _NoopTransport implements SoapTransport {
  @override
  void close() {}

  @override
  Future<String> post(
    Uri url, {
    required String soapAction,
    required String body,
    Duration timeout = const Duration(seconds: 5),
  }) async {
    return '';
  }
}

class _SheetClient extends DlnaClient {
  _SheetClient(super.device) : super(transport: _NoopTransport());

  final List<String> calls = <String>[];
  Object? failure;

  @override
  Future<void> setUri(String uri, {String title = ''}) async {
    calls.add('setUri:$uri#$title');
    if (failure != null) throw DlnaControlException('$failure');
  }

  @override
  Future<void> play() async {
    calls.add('play');
    if (failure != null) throw DlnaControlException('$failure');
  }

  @override
  Future<void> pause() async {}

  @override
  Future<void> stop() async {}

  @override
  Future<void> seek(Duration position) async {}

  @override
  Future<PositionInfo> getPositionInfo() async => const PositionInfo(
        position: Duration(seconds: 12),
        duration: Duration(minutes: 3),
      );

  @override
  Future<DlnaTransportState> getTransportInfo() async =>
      DlnaTransportState.playing;

  @override
  Future<void> setVolume(int volume) async {}

  @override
  Future<int> getVolume() async => 42;

  @override
  void close() {}
}

class _SheetRepository extends FakeRepository {
  @override
  Future<PlaybackPlan> resolve(
    Drama drama,
    Episode episode, {
    int quality = 0,
  }) async => const PlaybackPlan(
    url: 'http://127.0.0.1:9/cast.mp4',
    session: 'cast-session',
  );

  @override
  Future<void> release(String session) async {}
}

final _tvDevice = CastDevice(
  usn: 'uuid:tv-1::urn:schemas-upnp-org:device:MediaRenderer:1',
  udn: 'uuid:tv-1',
  friendlyName: '红果鉴虚拟电视',
  location: Uri.parse('http://127.0.0.1:18080/description.xml'),
  baseUrl: Uri.parse('http://127.0.0.1:18080'),
  avTransportControlUrl:
      Uri.parse('http://127.0.0.1:18080/control/avtransport'),
  renderingControlUrl:
      Uri.parse('http://127.0.0.1:18080/control/rendering'),
);

String _reply(String location) => [
      'HTTP/1.1 200 OK',
      'ST: $mediaRendererDeviceType',
      'USN: uuid:tv-1::$mediaRendererDeviceType',
      'LOCATION: $location',
      '',
      '',
    ].join('\r\n');

String _descriptionFor(String friendly, String udn) => '''
<root xmlns="urn:schemas-upnp-org:device-1-0"><device>
<deviceType>$mediaRendererDeviceType</deviceType>
<friendlyName>$friendly</friendlyName><UDN>$udn</UDN>
<serviceList>
<service><serviceType>$avTransportServiceType</serviceType>
<controlURL>/control/avtransport</controlURL></service>
<service><serviceType>$renderingControlServiceType</serviceType>
<controlURL>/control/rendering</controlURL></service>
</serviceList></device></root>''';

final _description = _descriptionFor('红果鉴虚拟电视', 'uuid:tv-1');
final _description2 = _descriptionFor('客厅 DLNA 电视', 'uuid:tv-2');

const _location = 'http://127.0.0.1:18080/description.xml';

void main() {
  late _FakeSsdp ssdp;
  late _SheetRepository repository;
  late DramaDetail detail;
  late _SheetClient client;
  late CastMedia media;

  CastService buildService({
    Duration scanDuration = const Duration(seconds: 30),
    DescriptionFetcher? fetchDescription,
  }) {
    final discovery = CastDiscovery(
      ssdp: ssdp,
      fetchDescription: fetchDescription ?? (_) async => _description,
      scanDuration: scanDuration,
    );
    final service = CastService(
      repository: repository,
      discovery: discovery,
      clientFactory: (_) => client,
    );
    addTearDown(discovery.dispose);
    addTearDown(service.dispose);
    return service;
  }

  setUp(() {
    ssdp = _FakeSsdp();
    repository = _SheetRepository();
    client = _SheetClient(_tvDevice);
    detail = dramaDetail(drama('d1', title: '测试短剧'), count: 3);
    media = CastMedia(
      plan: const PlaybackPlan(
        url: 'http://127.0.0.1:9/local.mp4',
        session: 'local-session',
      ),
      drama: detail.drama,
      episodes: detail.episodes,
      index: 0,
    );
  });

  group('cast platform gates', () {
    tearDown(() => debugDefaultTargetPlatformOverride = null);

    test('sender entry is supported on iOS and Android only', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      expect(castEntrySupported, isTrue);
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      expect(castEntrySupported, isTrue);
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      expect(castEntrySupported, isFalse);
    });

    test('virtual receiver debug entry stays iOS only', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      expect(castVirtualReceiverSupported, isTrue);
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      expect(castVirtualReceiverSupported, isFalse);
    });
  });

  group('CastButton', () {
    Widget host(Widget child) => MaterialApp(
          theme: ThemeData(colorSchemeSeed: const Color(0xFF6750A4)),
          home: Scaffold(body: Center(child: child)),
        );

    testWidgets('uses the regular color while idle', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final cast = buildService();
      await tester.pumpWidget(host(CastButton(cast: cast, onPressed: () {})));
      final button = tester.widget<IconButton>(find.byType(IconButton));
      expect(button.color, Colors.white);
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('highlights after the cast connection is established',
        (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final cast = buildService();
      await cast.connect(
        device: _tvDevice,
        plan: media.plan,
        drama: media.drama,
        episodes: media.episodes,
        index: 0,
      );
      const active = Color(0xFFAAD4FF);
      await tester.pumpWidget(
        host(CastButton(cast: cast, onPressed: () {}, activeColor: active)),
      );
      final button = tester.widget<IconButton>(find.byType(IconButton));
      expect(button.color, active);
      debugDefaultTargetPlatformOverride = null;
      await cast.disconnect();
    });
  });

  group('CastDeviceSheet', () {
    Future<Completer<bool?>> show(WidgetTester tester, CastService cast) async {
      final result = Completer<bool?>();
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                final popped =
                    await showCastDeviceSheet(context, cast: cast, media: media);
                if (!result.isCompleted) result.complete(popped);
              },
              child: const Text('open'),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('open'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      return result;
    }

    testWidgets('starts in the scanning state', (tester) async {
      final cast = buildService();
      await show(tester, cast);
      expect(cast.scanning, isTrue);
      expect(find.text('正在搜索附近的投屏设备…'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      await cast.stopScan();
    });

    testWidgets('lists discovered devices and connects through CastService',
        (tester) async {
      final cast = buildService();
      final result = await show(tester, cast);

      ssdp.emit(_reply(_location));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('红果鉴虚拟电视'), findsOneWidget);
      expect(ssdp.searches, 1);

      await tester.tap(find.text('红果鉴虚拟电视'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(cast.status, CastStatus.connected);
      expect(cast.device!.friendlyName, '红果鉴虚拟电视');
      expect(
        client.calls.first,
        'setUri:http://127.0.0.1:9/local.mp4#第1集',
      );
      expect(client.calls, contains('play'));
      expect(await result.future, isTrue);
      await cast.disconnect();
    });

    testWidgets('shows an error strip and retries after a failed connect',
        (tester) async {
      client.failure = 'boom';
      final cast = buildService();
      final result = await show(tester, cast);

      ssdp.emit(_reply(_location));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      await tester.tap(find.text('红果鉴虚拟电视'));
      await tester.pump();
      expect(cast.status, CastStatus.error);
      expect(find.text('无法连接投屏设备'), findsOneWidget);
      expect(find.byIcon(Icons.error_outline_rounded), findsOneWidget);
      // Sheet stays open so the user can retry.
      expect(find.text('投屏到电视'), findsOneWidget);

      client.failure = null;
      await tester.tap(find.text('红果鉴虚拟电视'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(cast.status, CastStatus.connected);
      expect(await result.future, isTrue);
      await cast.disconnect();
    });

    testWidgets('renders every discovered device with separators',
        (tester) async {
      const secondLocation = 'http://127.0.0.1:18081/description.xml';
      final cast = buildService(
        fetchDescription: (location) async => location.toString() == _location
            ? _description
            : _description2,
      );
      await show(tester, cast);

      ssdp.emit(_reply(_location));
      ssdp.emit(_reply(secondLocation));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('红果鉴虚拟电视'), findsOneWidget);
      expect(find.text('客厅 DLNA 电视'), findsOneWidget);
      expect(
        find.byWidgetPredicate(
          (widget) => widget is SizedBox && widget.height == 2,
        ),
        findsOneWidget,
      );
      await cast.stopScan();
    });

    testWidgets('refreshes the scan when the rescan action is tapped',
        (tester) async {
      final cast = buildService();
      await show(tester, cast);
      expect(ssdp.searches, 1);

      await tester.tap(find.byTooltip('重新扫描'));
      await tester.pump();
      expect(ssdp.searches, 2);
      await cast.stopScan();
    });

    testWidgets('shows an empty state once the scan window ends and rescans',
        (tester) async {
      final cast = buildService(
        scanDuration: const Duration(milliseconds: 80),
      );
      await show(tester, cast);
      await tester.pump(const Duration(milliseconds: 120));

      expect(cast.scanning, isFalse);
      expect(find.text('未发现投屏设备'), findsOneWidget);

      await tester.tap(find.widgetWithText(OutlinedButton, '重新扫描'));
      await tester.pump();
      expect(ssdp.searches, 2);
      expect(cast.scanning, isTrue);
      await cast.stopScan();
    });

    testWidgets('closes via cancel without connecting and stops scanning',
        (tester) async {
      final cast = buildService();
      final result = await show(tester, cast);

      await tester.tap(find.byTooltip('关闭'));
      await tester.pump(const Duration(milliseconds: 400));

      expect(await result.future, isNull);
      expect(cast.scanning, isFalse);
      expect(cast.status, CastStatus.idle);
    });

    testWidgets('manual entry is reachable while scanning', (tester) async {
      final cast = buildService();
      await show(tester, cast);

      expect(find.text('手动输入地址'), findsOneWidget);
      await tester.tap(find.text('手动输入地址'));
      await tester.pump();

      expect(find.text('手动输入投屏设备'), findsOneWidget);
      expect(find.byType(TextField), findsOneWidget);

      await tester.tap(find.text('取消'));
      await tester.pump();
      expect(find.text('手动输入投屏设备'), findsNothing);
      await cast.stopScan();
    });

    testWidgets('manual address with bad format shows an inline error',
        (tester) async {
      final cast = buildService();
      await show(tester, cast);

      await tester.tap(find.text('手动输入地址'));
      await tester.pump();
      await tester.enterText(find.byType(TextField), 'bad address');
      await tester.pump();
      // The keyboard done action submits exactly like the 连接 button.
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      expect(find.textContaining('地址格式不正确'), findsOneWidget);
      await tester.tap(find.text('连接'));
      await tester.pump();

      expect(find.textContaining('地址格式不正确'), findsOneWidget);
      // No connection attempt and the dialog stays open for correction.
      expect(cast.device, isNull);
      expect(cast.isConnected, isFalse);
      expect(find.text('手动输入投屏设备'), findsOneWidget);
      await cast.stopScan();
    });

    testWidgets('unreachable manual address keeps the dialog open',
        (tester) async {
      final cast = buildService(
        fetchDescription: (_) async => throw StateError('conn refused'),
      );
      await show(tester, cast);

      await tester.tap(find.text('手动输入地址'));
      await tester.pump();
      await tester.enterText(
        find.byType(TextField),
        '192.168.1.20:9197/description.xml',
      );
      await tester.pump();
      await tester.tap(find.text('连接'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));

      expect(find.textContaining('未找到可用的投屏设备'), findsOneWidget);
      expect(cast.device, isNull);
      expect(cast.isConnected, isFalse);
      expect(find.text('手动输入投屏设备'), findsOneWidget);

      await tester.tap(find.text('取消'));
      await tester.pump();
      // The popped dialog still plays its 150ms reverse transition before its
      // route leaves the tree. pumpAndSettle cannot be used: the sheet below
      // keeps an endlessly animating scanning spinner.
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text('手动输入投屏设备'), findsNothing);
      await cast.stopScan();
    });

    testWidgets('a valid manual address resolves and connects',
        (tester) async {
      final cast = buildService();
      final result = await show(tester, cast);

      await tester.tap(find.text('手动输入地址'));
      await tester.pump();
      await tester.enterText(
        find.byType(TextField),
        '127.0.0.1:18080/description.xml',
      );
      await tester.pump();
      await tester.tap(find.text('连接'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(cast.status, CastStatus.connected);
      expect(cast.device!.friendlyName, '红果鉴虚拟电视');
      expect(
        client.calls.first,
        'setUri:http://127.0.0.1:9/local.mp4#第1集',
      );
      expect(client.calls, contains('play'));
      expect(await result.future, isTrue);
      await cast.disconnect();
    });
  });

  group('CastControlSheet virtual TV entry', () {
    tearDown(() => debugDefaultTargetPlatformOverride = null);

    /// Installs mock method/event channels so the pushed [VirtualTvDebugPage]
    /// can talk to the (absent) native receiver without crashing the test.
    void installReceiverChannels(WidgetTester tester) {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel(castReceiverMethodChannel),
        (call) async {
          switch (call.method) {
            case 'isRunning':
              return false;
            case 'start':
              return true;
            case 'stop':
              return null;
            case 'playbackHealth':
              return <String, Object?>{
                'running': true,
                'engineMounted': true,
                'hasCurrentItem': true,
                'itemStatus': 'readyToPlay',
                'timeControlStatus': 'playing',
                'viewCount': 1,
                'readyForDisplayCount': 1,
                'layerWidth': 1920,
                'layerHeight': 1080,
                'position': 12.5,
                'duration': 130.0,
              };
            case 'rebindViews':
              return true;
            default:
              return null;
          }
        },
      );
      tester.binding.defaultBinaryMessenger.setMockStreamHandler(
        const EventChannel(castReceiverEventChannel),
        _MockReceiverStreamHandler(),
      );
    }

    Future<void> openControlSheet(
      WidgetTester tester,
      CastService cast,
      LocalStore store,
    ) async {
      await tester.pumpWidget(AppScope(
        repository: FakeRepository(),
        child: MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => unawaited(
                  showCastControlSheet(
                    context,
                    cast: cast,
                    store: store,
                  ),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('open'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
    }

    testWidgets('shows the virtual TV entry on iOS and navigates without '
        'interrupting the cast session', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      installReceiverChannels(tester);
      final store = await openStore();
      final cast = buildService();
      await cast.connect(
        device: _tvDevice,
        plan: media.plan,
        drama: media.drama,
        episodes: media.episodes,
        index: 0,
      );
      await openControlSheet(tester, cast, store);

      expect(find.text('查看虚拟电视'), findsOneWidget);

      // The entry sits at the bottom of the scrollable control sheet; scroll
      // it into view before tapping.
      await tester.ensureVisible(find.text('查看虚拟电视'));
      await tester.pump();

      // Capture the call list before navigation so we can assert no
      // disconnect/stop is issued while pushing the debug page.
      final callsBefore = List<String>.from(client.calls);
      await tester.tap(find.text('查看虚拟电视'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      // The debug page is now on top; the cast session is untouched.
      expect(find.text('启用虚拟电视'), findsOneWidget);
      expect(cast.isConnected, isTrue);
      expect(client.calls, callsBefore);

      await cast.disconnect();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('hides the virtual TV entry on Android', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final store = await openStore();
      final cast = buildService();
      await cast.connect(
        device: _tvDevice,
        plan: media.plan,
        drama: media.drama,
        episodes: media.episodes,
        index: 0,
      );
      await openControlSheet(tester, cast, store);

      expect(find.text('查看虚拟电视'), findsNothing);
      expect(cast.isConnected, isTrue);

      await cast.disconnect();
      debugDefaultTargetPlatformOverride = null;
    });
  });
}

class _MockReceiverStreamHandler
    implements MockStreamHandler {
  @override
  void onCancel(Object? arguments) {}

  @override
  void onListen(Object? arguments, MockStreamHandlerEventSink events) {
    events.success(<String, Object?>{
      'running': true,
      'state': castStatePlaying,
      'position': 0.0,
      'duration': 0.0,
      'volume': 50,
      'muted': false,
      'mediaUrl': null,
    });
  }
}
