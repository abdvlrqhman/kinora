import 'package:drift/drift.dart' show Value;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kinora/app/providers.dart';
import 'package:kinora/core/db/database.dart';
import 'package:kinora/core/secure_keys.dart';
import 'package:kinora/data/repositories.dart';
import 'package:kinora/services/backup.dart';
import 'package:kinora/services/ratings.dart';

import '../features/harness.dart';
import '../features/settings/settings_harness.dart';

Future<(ProviderContainer, AppDatabase)> device() async {
  final db = testDb();
  final c = ProviderContainer(
    overrides: [
      databaseProvider.overrideWithValue(db),
      secureKeysProvider.overrideWithValue(SecureKeys(FakeSecureStorage())),
    ],
  );
  addTearDown(() async {
    c.dispose();
    await db.close();
  });
  return (c, db);
}

void main() {
  test('a sealed code opens with its passphrase, and only with it', () async {
    final code = await BackupCode.seal(
      {
        'keys': {'subdl': 'k'},
      },
      'correct horse',
      iterations: 1000,
    );
    expect(code, startsWith(BackupCode.prefix));
    expect(code, isNot(contains('subdl')));
    // Line breaks from a messaging app don't matter.
    final wrapped = '${code.substring(0, 20)}\n${code.substring(20)}';
    expect(await BackupCode.open(wrapped, 'correct horse'), {
      'keys': {'subdl': 'k'},
    });
    await expectLater(
      BackupCode.open(code, 'wrong horse'),
      throwsA(
        isA<BackupException>().having(
          (e) => e.message,
          'message',
          contains('Wrong passphrase'),
        ),
      ),
    );
    await expectLater(
      BackupCode.open('hello', 'x'),
      throwsA(isA<BackupException>()),
    );
    await expectLater(
      BackupCode.open(code.substring(0, 30), 'correct horse'),
      throwsA(isA<BackupException>()),
    );
  });

  test('a code cut short says so, not "wrong passphrase"', () async {
    final code = await BackupCode.seal(
      {'sources': List.filled(40, 'https://example.com/manifest.json')},
      'correct horse',
      iterations: 1000,
    );
    final cut = code.substring(0, code.length - 40);
    String said(Object? e) => (e! as BackupException).message;
    await expectLater(
      BackupCode.open(cut, 'correct horse'),
      throwsA(predicate((e) => said(e).contains('incomplete'))),
    );
    await expectLater(
      BackupCode.open(cut, 'wrong horse'),
      throwsA(predicate((e) => said(e).contains('Wrong passphrase'))),
    );
  });

  test('sources and keys move to another device', () async {
    final (phone, phoneDb) = await device();
    for (final (i, url) in [
      'https://torrentio.test/realdebrid=SECRET',
      'https://subs.test',
    ].indexed) {
      await phoneDb
          .into(phoneDb.addons)
          .insert(
            AddonsCompanion.insert(
              transportUrl: url,
              manifestJson: '{"id":"a$i","name":"A$i"}',
              position: Value(i),
              enabled: Value(i == 0),
            ),
          );
    }
    final keys = phone.read(secureKeysProvider);
    await keys.write('tmdb', const ProviderCredentials(apiKey: 'tmdb-key'));
    await keys.write('subdl', const ProviderCredentials(apiKey: 'subdl-key'));
    await phone
        .read(settingsProvider.notifier)
        .update((s) => s.copyWith(enabledSubtitleProviders: ['subdl']));

    final data = await phone.read(backupServiceProvider).gather();
    expect(BackupService.count(data), (
      sources: 2,
      keys: 2,
      titles: 0,
      watched: 0,
    ));
    final code = await BackupCode.seal(data, 'passphrase', iterations: 1000);

    // The new device already has one of the sources.
    final (pc, pcDb) = await device();
    await pcDb
        .into(pcDb.addons)
        .insert(
          AddonsCompanion.insert(
            transportUrl: 'https://subs.test',
            manifestJson: '{"id":"a1","name":"A1"}',
          ),
        );
    final restored = await pc
        .read(backupServiceProvider)
        .restore(await BackupCode.open(code, 'passphrase'));
    expect(restored, (sources: 1, keys: 2, titles: 0, watched: 0));
    final rows = await pcDb.select(pcDb.addons).get();
    expect(rows.map((r) => r.transportUrl), [
      'https://subs.test',
      'https://torrentio.test/realdebrid=SECRET',
    ]);
    expect(rows.last.enabled, isTrue);
    expect(rows.last.position, 1);
    expect(
      (await pc.read(secureKeysProvider).read('subdl')).apiKey,
      'subdl-key',
    );
    expect((await pc.read(secureKeysProvider).read('tmdb')).apiKey, 'tmdb-key');
    expect(
      pc.read(settingsProvider).enabledSubtitleProviders,
      contains('subdl'),
    );
  });

  group('everything on the device', () {
    final t = DateTime(2026, 12, 20, 21);
    Future<void> watch(
      AppDatabase db,
      String id, {
      required int minutes,
      required DateTime at,
      bool completed = false,
    }) => db
        .into(db.watchProgress)
        .insert(
          WatchProgressCompanion.insert(
            videoId: id,
            mediaId: 'tt1',
            type: 'series',
            name: 'مسلسل',
            season: const Value(1),
            episode: const Value(2),
            positionMs: minutes * 60000,
            durationMs: 50 * 60000,
            completed: Value(completed),
            updatedAt: Value(at),
          ),
        );
    Future<void> list(AppDatabase db, String id, String name) => db
        .into(db.libraryItems)
        .insert(
          LibraryItemsCompanion.insert(mediaId: id, type: 'series', name: name),
        );
    // As it really travels: sealed, opened, on another device.
    Future<Restored> move(ProviderContainer from, ProviderContainer to) async {
      final code = await BackupCode.seal(
        await from.read(backupServiceProvider).gather(),
        'passphrase',
        iterations: 1000,
      );
      return to
          .read(backupServiceProvider)
          .restore(await BackupCode.open(code, 'passphrase'));
    }

    test('arrives whole on a new one', () async {
      final (old, oldDb) = await device();
      await list(oldDb, 'tt1', 'Harbor Lights');
      await watch(oldDb, 'tt1:1:1', minutes: 50, at: t, completed: true);
      await watch(oldDb, 'tt1:1:2', minutes: 20, at: t);
      await old.read(ratingsProvider).rate('tt1', 'series', Taste.love);
      final memory = TrackMemoryRepository(oldDb);
      await memory.remember(
        mediaId: 'tt1',
        videoId: 'tt1:1:2',
        choice: const TrackChoice(
          audioLanguage: 'ja',
          subtitleLanguage: 'ar',
          subtitleId: 'only-this-file',
        ),
      );
      await old
          .read(settingsProvider.notifier)
          .update(
            (s) => s.copyWith(
              onboarded: true,
              maxResolution: 2160,
              subtitleLanguages: ['ar', 'en'],
              vpnInterface: 'tun0',
            ),
          );

      final (fresh, freshDb) = await device();
      expect(await move(old, fresh), (
        sources: 0,
        keys: 0,
        titles: 1,
        watched: 2,
      ));
      expect(
        await freshDb.select(freshDb.libraryItems).get(),
        await oldDb.select(oldDb.libraryItems).get(),
      );
      expect(
        await freshDb.select(freshDb.watchProgress).get(),
        unorderedEquals(await oldDb.select(oldDb.watchProgress).get()),
      );
      expect((await fresh.read(ratingsProvider).all())['tt1']!.rating, 10);
      // The show's languages, not one episode's subtitle file.
      final kept = await TrackMemoryRepository(freshDb)
          .resolve(mediaId: 'tt1', videoId: 'tt1:1:2');
      expect(kept!.audioLanguage, 'ja');
      expect(kept.subtitleLanguage, 'ar');
      expect(kept.subtitleId, isNull);
      final s = fresh.read(settingsProvider);
      expect(s.maxResolution, 2160);
      expect(s.subtitleLanguages, ['ar', 'en']);
      // The device's own: a VPN's name could cut a new one off.
      expect(s.vpnInterface, isEmpty);
      expect(s.onboarded, isFalse);
    });

    test('never replaces what’s newer here, and twice adds nothing', () async {
      final (old, oldDb) = await device();
      await watch(oldDb, 'tt1:1:1', minutes: 5, at: t);
      await watch(oldDb, 'tt1:1:2', minutes: 30, at: t);
      await old.read(ratingsProvider).rate('tt1', 'series', Taste.love);
      final (here, hereDb) = await device();
      await watch(
        hereDb,
        'tt1:1:1',
        minutes: 40,
        at: t.add(const Duration(days: 1)),
      );
      await watch(
        hereDb,
        'tt1:1:2',
        minutes: 2,
        at: t.subtract(const Duration(days: 1)),
      );
      await here.read(ratingsProvider).rate('tt1', 'series', Taste.notForMe);

      expect((await move(old, here)).watched, 1);
      final at = {
        for (final r in await hereDb.select(hereDb.watchProgress).get())
          r.videoId: r.positionMs ~/ 60000,
      };
      expect(at, {'tt1:1:1': 40, 'tt1:1:2': 30});
      expect(
        (await here.read(ratingsProvider).all())['tt1']!.rating,
        Taste.notForMe.trakt,
      );
      expect(await move(old, here), (
        sources: 0,
        keys: 0,
        titles: 0,
        watched: 0,
      ));
    });

    test('keeps the newest history when there’s too much', () async {
      final (old, oldDb) = await device();
      await oldDb.batch(
        (b) => b.insertAll(oldDb.watchProgress, [
          for (var i = 0; i < BackupService.maxWatched + 5; i++)
            WatchProgressCompanion.insert(
              videoId: 'tt1:1:$i',
              mediaId: 'tt1',
              type: 'series',
              name: 'Long',
              positionMs: 0,
              durationMs: 0,
              updatedAt: Value(t.add(Duration(minutes: i))),
            ),
        ]),
      );
      final data = await old.read(backupServiceProvider).gather();
      final ids = {
        for (final r in data['watched']! as List)
          (r as Map<String, Object?>)['videoId'],
      };
      expect(ids, hasLength(BackupService.maxWatched));
      expect(ids, contains('tt1:1:${BackupService.maxWatched + 4}'));
      expect(ids, isNot(contains('tt1:1:4')));
    });

    test('a backup from before 0.5 leaves the settings alone', () async {
      final (c, _) = await device();
      await c
          .read(settingsProvider.notifier)
          .update((s) => s.copyWith(maxResolution: 720));
      final r = await c.read(backupServiceProvider).restore({
        'sources': <Object?>[],
        'keys': <String, Object?>{},
        'subtitleSites': ['subdl'],
      });
      expect(r, (sources: 0, keys: 0, titles: 0, watched: 0));
      expect(c.read(settingsProvider).maxResolution, 720);
    });
  });
}
