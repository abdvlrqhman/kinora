import 'package:drift/drift.dart' show Value;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kinora/app/providers.dart';
import 'package:kinora/core/db/database.dart';
import 'package:kinora/core/secure_keys.dart';
import 'package:kinora/core/settings.dart';
import 'package:kinora/services/downloads.dart';
import 'package:kinora/services/new_episodes.dart';
import 'package:kinora/services/notices_plan.dart';
import 'package:kinora/services/play_request.dart';
import 'package:kinora/services/resolver.dart';
import 'package:kinora/services/sources.dart';
import 'package:stremio/stremio.dart';

import '../features/harness.dart';
import '../features/settings/settings_harness.dart';

final class _Downloads implements DownloadActions {
  _Downloads(this.db);
  final AppDatabase db;
  final asked = <PlayRequest>[];

  @override
  Future<void> download(PlayRequest r) async {
    asked.add(r);
    await db
        .into(db.downloads)
        .insert(
          DownloadsCompanion.insert(
            id: r.videoId,
            mediaId: r.mediaId,
            videoId: r.videoId,
            type: r.type,
            title: r.title,
            season: Value(r.season),
            episode: Value(r.episode),
            releaseName: '',
            kind: 'torrent',
            directory: '',
            state: 'queued',
          ),
        );
  }

  @override
  Future<void> pause(String id) async {}
  @override
  Future<void> resume(String id) async {}
  @override
  Future<void> remove(String id) async {}
}

void main() {
  final now = DateTime(2026, 12, 22, 21);
  AirDate ep(int season, int episode, int daysAgo, {String id = 'tt1'}) => (
    showId: id,
    show: 'Harbor Lights',
    season: season,
    episode: episode,
    title: null,
    airsAt: now.subtract(Duration(days: daysAgo, hours: 5)),
    precise: true,
    type: null,
  );
  List<String> pick(
    List<AirDate> episodes, {
    Set<String> seen = const {},
    Set<String> downloaded = const {},
    Set<String> started = const {},
  }) => [
    for (final e in newEpisodes(
      now: now,
      episodes: episodes,
      seen: seen,
      downloaded: downloaded,
      started: started,
    ))
      episodeKey(e.showId, e.season, e.episode),
  ];

  // A weekly show: E8 aired today, E9 airs next week.
  final weekly = [for (var i = 1; i <= 9; i++) ep(1, i, (8 - i) * 7)];

  group('which episodes', () {
    test('the new one, for someone who keeps up', () {
      expect(pick(weekly, seen: {'tt1:1:7'}), ['tt1:1:8']);
    });

    test('a few weeks behind still counts, a season behind doesn’t', () {
      expect(pick(weekly, seen: {'tt1:1:5'}), ['tt1:1:8']);
      expect(pick(weekly, seen: {'tt1:1:4'}), isEmpty);
      expect(pick(weekly), isEmpty);
    });

    test('not before versions are out', () {
      AirDate just(Duration ago, {bool precise = true}) => (
        showId: 'tt1',
        show: 'Harbor Lights',
        season: 1,
        episode: 1,
        title: null,
        airsAt: now.subtract(ago),
        precise: precise,
        type: null,
      );
      expect(pick([just(const Duration(minutes: 59))]), isEmpty);
      expect(pick([just(const Duration(minutes: 60))]), hasLength(1));
      expect(pick([just(const Duration(hours: 3), precise: false)]), isEmpty);
      expect(
        pick([just(const Duration(hours: 4), precise: false)]),
        hasLength(1),
      );
    });

    test('a show’s very first episode, and a new season after the last', () {
      expect(pick([ep(1, 1, 0)]), ['tt1:1:1']);
      expect(
        pick([ep(1, 9, 300), ep(1, 10, 293), ep(2, 1, 0)], seen: {'tt1:1:10'}),
        ['tt1:2:1'],
      );
    });

    test('a whole season at once: three, then more as they’re watched', () {
      final drop = [for (var i = 1; i <= 8; i++) ep(1, i, 0)];
      expect(pick(drop), ['tt1:1:1', 'tt1:1:2', 'tt1:1:3']);
      const got = {'tt1:1:1', 'tt1:1:2', 'tt1:1:3'};
      expect(pick(drop, downloaded: got), isEmpty);
      expect(pick(drop, downloaded: got, seen: {'tt1:1:1'}), ['tt1:1:4']);
    });

    test('never again once deleted, started, watched or old', () {
      const seen = {'tt1:1:7'};
      expect(pick(weekly, seen: seen, started: {'tt1:1:8'}), isEmpty);
      expect(pick(weekly, seen: {...seen, 'tt1:1:8'}), isEmpty);
      expect(pick([ep(1, 7, 20), ep(1, 8, 9)], seen: seen), isEmpty);
    });

    test('specials never, and each show on its own', () {
      expect(pick([ep(0, 1, 0)]), isEmpty);
      expect(pick([ep(1, 1, 0), ep(1, 1, 0, id: 'tt2')]), hasLength(2));
    });
  });

  group('the check', () {
    late AppDatabase db;
    late _Downloads downloads;
    late bool versionOut;
    setUp(() {
      db = testDb();
      downloads = _Downloads(db);
      versionOut = true;
    });
    tearDown(() => db.close());

    Future<ProviderContainer> container({bool on = true}) async {
      await db
          .into(db.libraryItems)
          .insert(
            LibraryItemsCompanion.insert(
              mediaId: 'tt1',
              type: 'series',
              name: 'Harbor Lights',
            ),
          );
      final c = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          initialSettingsProvider.overrideWithValue(
            AppSettings(autoDownloadAired: on),
          ),
          secureKeysProvider.overrideWithValue(SecureKeys(FakeSecureStorage())),
          downloadActionsProvider.overrideWithValue(downloads),
          metaProvider.overrideWith(
            (ref, key) async => MetaDetail(
              id: 'tt1',
              type: 'series',
              name: 'Harbor Lights',
              poster: 'https://art.test/p.jpg',
              videos: [
                Episode(
                  id: 'tt1:1:1',
                  season: 1,
                  episode: 1,
                  title: 'Low Tide',
                  released: DateTime.now().subtract(const Duration(days: 1)),
                ),
                Episode(
                  id: 'tt1:1:2',
                  season: 1,
                  episode: 2,
                  released: DateTime.now().add(const Duration(days: 6)),
                ),
              ],
            ),
          ),
          resolveProvider.overrideWith(
            (ref, video) async => ResolveResult(
              releases: [
                if (versionOut)
                  const ResolvedRelease(
                    candidateId: 'a',
                    releaseName: 'Harbor.Lights.S01E01.1080p',
                    headline: '1080p',
                    reasons: [],
                    warnings: [],
                    score: 1,
                  ),
              ],
            ),
          ),
        ],
      );
      addTearDown(c.dispose);
      return c;
    }

    test('downloads what aired, with its details, once', () async {
      final c = await container();
      await c.read(newEpisodesProvider).check();
      final r = downloads.asked.single;
      expect(r.videoId, 'tt1:1:1');
      expect(r.title, 'Harbor Lights');
      expect(r.episodeTitle, 'Low Tide');
      expect(r.poster, 'https://art.test/p.jpg');
      // Deleted by the viewer: it stays deleted.
      await db.delete(db.downloads).go();
      await c.read(newEpisodesProvider).check();
      expect(downloads.asked, hasLength(1));
    });

    test(
      'no version yet: nothing failed is left, and it looks again',
      () async {
        versionOut = false;
        final c = await container();
        await c.read(newEpisodesProvider).check();
        expect(downloads.asked, isEmpty);
        expect(await db.select(db.downloads).get(), isEmpty);
        versionOut = true;
        c.invalidate(resolveProvider);
        await c.read(newEpisodesProvider).check();
        expect(downloads.asked, hasLength(1));
      },
    );

    test('off (as it is at first): nothing', () async {
      expect(const AppSettings().autoDownloadAired, isFalse);
      final c = await container(on: false);
      await c.read(newEpisodesProvider).check();
      expect(downloads.asked, isEmpty);
    });
  });
}
