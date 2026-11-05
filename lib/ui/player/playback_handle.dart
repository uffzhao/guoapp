import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../../core_bridge.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../../playback_session.dart';

Player _player() => Player(
  configuration: const PlayerConfiguration(
    bufferSize: 32 * 1024 * 1024,
    logLevel: MPVLogLevel.error,
  ),
);

class PlaybackHandle {
  PlaybackHandle({
    required AppRepository repository,
    required LocalStore store,
    required DramaDetail detail,
    required int index,
    double position = 0,
    bool autoplay = true,
    bool preopen = true,
    bool emulator = false,
  }) {
    final main = _player();
    final standby = preopen ? _player() : null;
    // 模拟器 gfxstream 下 libmpv `vo=gpu` 无法创建 EGL context（全黑屏），
    // 改用 `vo=mediacodec_embed` 经 MediaCodec surface 直出 Flutter 纹理。
    // vo 必须在 VideoController 构造期注入；wid=0 时 setProperty('vo') 会断言崩溃。
    final configuration = emulator
        ? const VideoControllerConfiguration(vo: 'mediacodec_embed')
        : const VideoControllerConfiguration();
    _videos[main] = VideoController(main, configuration: configuration);
    if (standby != null) {
      _videos[standby] = VideoController(standby, configuration: configuration);
    }
    session = PlaybackSession(
      repository: repository,
      store: store,
      detail: detail,
      player: main,
      standby: standby,
      emulator: emulator,
      index: index,
      position: position,
      autoplay: autoplay,
    );
  }

  late final PlaybackSession session;
  final _videos = <Player, VideoController>{};

  VideoController video(Player player) => _videos[player]!;

  void dispose() => session.dispose();
}
