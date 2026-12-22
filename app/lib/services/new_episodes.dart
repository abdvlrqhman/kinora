import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart' show AppLifecycleListener;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../app/providers.dart';
import '../core/db/database.dart';
import '../core/log.dart';
import 'downloads.dart';
import 'followed.dart';
import 'notices_plan.dart';
import 'play_request.dart';
import 'resolver.dart';
import 'sources.dart';

/// "tt1:2:4": an episode, whichever list it comes from.
String episodeKey(String showId, int? season, int? episode) =>
    '$showId:$season:$episode';

extension on AirDate {
  String get key => episodeKey(showId, season, episode);
}

/// Which of [episodes] to download by themselves at [now]: aired in the last
/// week, by a viewer who keeps up with the show (one of the three episodes
/// before it was watched or downloaded, or it's the very first), at most
/// [perShow] unwatched ones of a show at a time. Never one they [seen]
/// (watched or started), have in [downloaded], or that was [started] before
/// (deleted since: they don't want it back).
List<AirDate> newEpisodes({
  required DateTime now,
  required List<AirDate> episodes,
  required Set<String> seen,
  required Set<String> downloaded,
  required Set<String> started,
  int perShow = 3,
}) {
  // Versions turn up about an hour after it airs (a day-only date: later).
  DateTime out(AirDate e) => e.airsAt.add(Duration(hours: e.precise ? 1 : 4));
  final shows = <String, List<AirDate>>{};
  for (final e in episodes) {
    if (e.season > 0 && !out(e).isAfter(now)) (shows[e.showId] ??= []).add(e);
  }
  final chosen = <AirDate>[];
  for (final list in shows.values) {
    list.sort(
      (a, b) => a.season != b.season
          ? a.season.compareTo(b.season)
          : a.episode.compareTo(b.episode),
    );
    final have = {
      for (final e in list)
        if (seen.contains(e.key) || downloaded.contains(e.key)) e.key,
    };
    var room =
        perShow -
        list
            .where((e) => downloaded.contains(e.key) && !seen.contains(e.key))
            .length;
    for (final (i, e) in list.indexed) {
      if (room <= 0) break;
      if (have.contains(e.key) || started.contains(e.key)) continue;
      if (now.difference(out(e)) > const Duration(days: 7)) continue;
      final before = list.sublist(i < 3 ? 0 : i - 3, i);
      if (i > 0 && !before.any((p) => have.contains(p.key))) continue;
      have.add(e.key);
      chosen.add(e);
      room--;
    }
  }
  return chosen;
}

/// Downloads new episodes of followed shows once they air (a setting, off at
/// first). Looks when Kinora opens or comes back, and every half hour while
/// it runs.
final class NewEpisodes {
  NewEpisodes(this._ref);
  final Ref _ref;

  static const _startedKey = 'episodes.started';
  static const _every = Duration(minutes: 30);

  AppLifecycleListener? _life;
  Timer? _timer;
  Timer? _first;
  DateTime? _checkedAt;
  bool _busy = false;

  AppDatabase get _db => _ref.read(databaseProvider);

  void start() {
    if (_timer != null) return;
    _timer = Timer.periodic(_every, (_) => unawaited(check()));
    // (After the launch's own work: Home, Trakt, unfinished downloads.)
    _first = Timer(const Duration(seconds: 20), () => unawaited(check()));
    _life = AppLifecycleListener(
      onResume: () {
        final last = _checkedAt;
        if (last == null || DateTime.now().difference(last) >= _every) {
          unawaited(check());
        }
      },
    );
    _ref.listen(settingsProvider.select((s) => s.autoDownloadAired), (_, on) {
      if (on) unawaited(check());
    });
  }

  void dispose() {
    _life?.dispose();
    _timer?.cancel();
    _first?.cancel();
  }

  Future<void> check() async {
    final settings = _ref.read(settingsProvider);
    if (!settings.autoDownloadAired || _busy) return;
    _busy = true;
    final now = _checkedAt = DateTime.now();
    try {
      final started = await _started();
      final chosen = newEpisodes(
        now: now,
        episodes: await followedEpisodes(
          _ref,
          lately: settings.notifyWatchedLately,
        ),
        seen: {
          for (final r in await _db.select(_db.watchProgress).get())
            episodeKey(r.mediaId, r.season, r.episode),
        },
        downloaded: {
          for (final r in await _db.select(_db.downloads).get())
            episodeKey(r.mediaId, r.season, r.episode),
        },
        started: started.keys.toSet(),
      );
      for (final e in chosen) {
        if (!_ref.mounted) return;
        try {
          if (!await _download(e)) continue; // looked for again next time
          started[e.key] = now;
          await _saveStarted(started, now);
          Log.i('episodes', 'downloading ${e.show} S${e.season} E${e.episode}');
        } on Object catch (err) {
          Log.w('episodes', '${e.show} S${e.season} E${e.episode}: $err');
        }
      }
    } on Object catch (e) {
      Log.w('episodes', 'check: $e');
    } finally {
      _busy = false;
    }
  }

  /// False when no version is out yet (no failed download is left behind).
  Future<bool> _download(AirDate e) async {
    final meta = await _ref.read(
      metaProvider((type: 'series', id: e.showId)).future,
    );
    final video = meta.videos
        .where((v) => v.season == e.season && v.episode == e.episode)
        .firstOrNull;
    if (video == null) return false;
    final found = await _ref.read(
      resolveProvider(
        VideoRef(
          type: 'series',
          mediaId: e.showId,
          videoId: video.id,
          season: e.season,
          episode: e.episode,
        ),
      ).future,
    );
    if (found.best == null) return false;
    await _ref
        .read(downloadActionsProvider)
        .download(
          PlayRequest(
            type: 'series',
            mediaId: e.showId,
            videoId: video.id,
            title: meta.name,
            episodeTitle: video.title,
            season: e.season,
            episode: e.episode,
            poster: meta.poster,
            background: meta.background,
            still: video.thumbnail,
          ),
        );
    return true;
  }

  Future<Map<String, DateTime>> _started() async {
    final kv = await (_db.select(
      _db.keyValues,
    )..where((t) => t.key.equals(_startedKey))).getSingleOrNull();
    try {
      return {
        for (final MapEntry(:key, :value)
            in (jsonDecode(kv?.value ?? '{}') as Map<String, Object?>).entries)
          key: DateTime.parse(value! as String),
      };
    } on Object {
      return {};
    }
  }

  // (Only a week back is ever looked at: older ones can go.)
  Future<void> _saveStarted(Map<String, DateTime> started, DateTime now) => _db
      .into(_db.keyValues)
      .insertOnConflictUpdate(
        KeyValue(
          key: _startedKey,
          value: jsonEncode({
            for (final MapEntry(:key, :value) in started.entries)
              if (now.difference(value) < const Duration(days: 30))
                key: value.toIso8601String(),
          }),
        ),
      );
}

final newEpisodesProvider = Provider<NewEpisodes>((ref) {
  final n = NewEpisodes(ref);
  ref.onDispose(n.dispose);
  return n;
});
