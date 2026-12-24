import 'dart:convert';

import 'package:duanju_app/cast/cast_playback_context.dart';
import 'package:duanju_app/models.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fakes.dart';

CastPlaybackContext _sampleContext() {
  final sampleDrama = drama('d1', title: '测试短剧');
  final episode = Episode(
    const {
      'id': 'ep-7',
      'title': '第7集',
      'currentEpisode': 7,
    },
    7,
  );
  return CastPlaybackContext(
    drama: sampleDrama,
    episode: episode,
    episodeIndex: 6,
  );
}

void main() {
  group('CastPlaybackContext serialization', () {
    test('round-trips drama, episode, index and titles through JSON', () {
      final context = _sampleContext();

      final decoded = CastPlaybackContext.fromJson(
        jsonDecode(jsonEncode(context.toJson())),
      );

      expect(decoded, isNotNull);
      expect(decoded!.drama.id, context.drama.id);
      expect(decoded.dramaTitle, '测试短剧');
      expect(decoded.episode.id, 'ep-7');
      expect(decoded.episodeTitle, '第7集');
      expect(decoded.episode.number, 7);
      expect(decoded.episodeIndex, 6);
    });

    test('toJson only carries catalog index data, no url or session fields',
        () {
      final json = _sampleContext().toJson();

      expect(json.containsKey('drama'), isTrue);
      expect(json.containsKey('episode'), isTrue);
      expect(json['episodeIndex'], 6);
      final encoded = jsonEncode(json);
      expect(encoded, isNot(contains('url')));
      expect(encoded, isNot(contains('session')));
      expect(encoded, isNot(contains('token')));
    });

    test('fromJson returns null for a non-map payload', () {
      expect(CastPlaybackContext.fromJson('not-json'), isNull);
      expect(CastPlaybackContext.fromJson(<Object?>[]), isNull);
      expect(CastPlaybackContext.fromJson(null), isNull);
    });

    test('fromJson returns null when drama is missing or malformed', () {
      final valid = _sampleContext().toJson();

      final missingDrama = Map<String, Object?>.from(valid)
        ..remove('drama');
      expect(CastPlaybackContext.fromJson(missingDrama), isNull);

      final badDrama = Map<String, Object?>.from(valid)
        ..['drama'] = 'drama';
      expect(CastPlaybackContext.fromJson(badDrama), isNull);
    });

    test('fromJson returns null when episode is missing or malformed', () {
      final valid = _sampleContext().toJson();

      final missingEpisode = Map<String, Object?>.from(valid)
        ..remove('episode');
      expect(CastPlaybackContext.fromJson(missingEpisode), isNull);

      final badEpisode = Map<String, Object?>.from(valid)
        ..['episode'] = 42;
      expect(CastPlaybackContext.fromJson(badEpisode), isNull);
    });

    test('fromJson returns null when episodeIndex is missing or not an int',
        () {
      final valid = _sampleContext().toJson();

      final missingIndex = Map<String, Object?>.from(valid)
        ..remove('episodeIndex');
      expect(CastPlaybackContext.fromJson(missingIndex), isNull);

      final badIndex = Map<String, Object?>.from(valid)
        ..['episodeIndex'] = '6';
      expect(CastPlaybackContext.fromJson(badIndex), isNull);
    });

    test('fromJson returns null when episodeNumber is missing or not an int',
        () {
      final valid = _sampleContext().toJson();

      final missingNumber = Map<String, Object?>.from(valid)
        ..remove('episodeNumber');
      expect(CastPlaybackContext.fromJson(missingNumber), isNull);

      final badNumber = Map<String, Object?>.from(valid)
        ..['episodeNumber'] = '7';
      expect(CastPlaybackContext.fromJson(badNumber), isNull);
    });

    test('fromJson falls back to the index when episode raw lacks title', () {
      final context = CastPlaybackContext(
        drama: drama('d2'),
        episode: Episode(const {'id': 'ep-x'}, 3),
        episodeIndex: 2,
      );

      final decoded = CastPlaybackContext.fromJson(
        jsonDecode(jsonEncode(context.toJson())),
      );

      expect(decoded, isNotNull);
      expect(decoded!.episode.title, '第3集');
      expect(decoded.episodeIndex, 2);
    });
  });

  group('LocalStoreCastContextStore', () {
    test('load returns null before any save', () async {
      final store = await openStore();
      final contextStore = LocalStoreCastContextStore(store);

      expect(contextStore.load(), isNull);
      expect(store.castLastContext, isEmpty);
    });

    test('save then load restores the full context', () async {
      final store = await openStore();
      final contextStore = LocalStoreCastContextStore(store);

      await contextStore.save(_sampleContext());

      final loaded = contextStore.load();
      expect(loaded, isNotNull);
      expect(loaded!.drama.id, _sampleContext().drama.id);
      expect(loaded.episode.id, 'ep-7');
      expect(loaded.episodeIndex, 6);
    });

    test('a saved context survives a store restart', () async {
      final store = await openStore();
      await LocalStoreCastContextStore(store).save(_sampleContext());

      final restarted = await restartStore(store);
      final loaded = LocalStoreCastContextStore(restarted).load();

      expect(loaded, isNotNull);
      expect(loaded!.dramaTitle, '测试短剧');
      expect(loaded.episodeIndex, 6);
    });

    test('clear removes the persisted context', () async {
      final store = await openStore();
      final contextStore = LocalStoreCastContextStore(store);
      await contextStore.save(_sampleContext());
      expect(contextStore.load(), isNotNull);

      await contextStore.clear();

      expect(contextStore.load(), isNull);
      expect(store.castLastContext, isEmpty);
    });

    test('a corrupted persisted string resolves to null without throwing',
        () async {
      final store = await openStore();
      await store.setCastLastContext('{broken-json');

      expect(LocalStoreCastContextStore(store).load(), isNull);
    });
  });
}
