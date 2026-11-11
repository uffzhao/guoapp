import 'dart:convert';

import '../local_store.dart';
import '../models.dart';

/// Immutable snapshot of the last successful cast.
///
/// Persisted by [CastService] after `connect()` and every successful episode
/// switch (`next()`), then consumed by the virtual TV debug page to re-resolve
/// a fresh plaintext [PlaybackPlan] after the player page — and its cast-owned
/// Go proxy sessions — have been torn down.
///
/// Deliberately carries catalog index data only (drama / episode / index /
/// titles): never a proxy URL, cast token or session id, all of which are
/// volatile and must be re-minted on replay.
class CastPlaybackContext {
  const CastPlaybackContext({
    required this.drama,
    required this.episode,
    required this.episodeIndex,
  });

  final Drama drama;
  final Episode episode;

  /// Zero-based position of [episode] inside the cast episode list.
  final int episodeIndex;

  String get dramaTitle => drama.title;
  String get episodeTitle => episode.title;

  Map<String, Object?> toJson() => {
    'drama': drama.toJson(),
    'episode': episode.raw,
    'episodeIndex': episodeIndex,
    'episodeNumber': episode.number,
  };

  /// Rebuilds a context from decoded JSON. Returns null for malformed payloads
  /// (non-map, missing/mistyped drama, episode, index or number) instead of
  /// throwing, so a corrupted preferences entry can never crash the debug page.
  static CastPlaybackContext? fromJson(Object? json) {
    if (json is! Map) return null;
    final dramaJson = json['drama'];
    final episodeJson = json['episode'];
    final index = json['episodeIndex'];
    final number = json['episodeNumber'];
    if (dramaJson is! Map ||
        episodeJson is! Map ||
        index is! int ||
        number is! int) {
      return null;
    }
    try {
      final drama = Drama.fromJson(Map<String, dynamic>.from(dramaJson));
      final episode = Episode(
        Map<String, dynamic>.from(episodeJson),
        number,
      );
      return CastPlaybackContext(
        drama: drama,
        episode: episode,
        episodeIndex: index,
      );
    } on Object {
      return null;
    }
  }
}

/// Persistence seam for the last cast context. Abstract so unit and widget
/// tests can inject an in-memory fake without touching SharedPreferences.
abstract class CastContextStore {
  Future<void> save(CastPlaybackContext context);
  CastPlaybackContext? load();
  Future<void> clear();
}

/// Production [CastContextStore]: a single JSON string held in [LocalStore]
/// under `castLastContext`. Corrupted JSON decodes to null rather than
/// throwing.
class LocalStoreCastContextStore implements CastContextStore {
  LocalStoreCastContextStore(this._store);

  final LocalStore _store;

  @override
  Future<void> save(CastPlaybackContext context) =>
      _store.setCastLastContext(jsonEncode(context.toJson()));

  @override
  CastPlaybackContext? load() {
    final raw = _store.castLastContext;
    if (raw.isEmpty) return null;
    try {
      return CastPlaybackContext.fromJson(jsonDecode(raw));
    } on Object {
      return null;
    }
  }

  @override
  Future<void> clear() => _store.setCastLastContext('');
}
