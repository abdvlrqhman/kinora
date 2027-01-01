// Downloads and the network: Wi-Fi only really means no mobile data. The
// tests with the real engine run when KINORA_ENGINE_LIB points to a host
// build of it (the `engine` CI workflow does this).
import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:drift/drift.dart' show Value;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kinora/app/providers.dart';
import 'package:kinora/core/db/database.dart';
import 'package:kinora/core/paths.dart';
import 'package:kinora/core/settings.dart';
import 'package:kinora/services/downloads.dart';
import 'package:kinora/services/downloads_service.dart';
import 'package:kinora/services/engine_service.dart';

import '../features/harness.dart';

const wifi = [ConnectivityResult.wifi];
const mobile = [ConnectivityResult.mobile];
const nothing = [ConnectivityResult.none];
const waiting = ('paused', 'Waiting for Wi-Fi');

final _noEngine = Platform.environment['KINORA_ENGINE_LIB'] == null
    ? 'KINORA_ENGINE_LIB not set'
    : null;

/// Nobody shares it, and no public tracker hears of it.
final torrent = [
  for (var i = 0; i < 20; i++)
    Random().nextInt(256).toRadixString(16).padLeft(2, '0'),
].join();

void main() {
  late AppDatabase db;
  late AppPaths paths;
  late ProviderContainer c;
  late DownloadsService service;

  setUp(() async {
    final root = await Directory.systemTemp.createTemp('kinora-net-');
    paths = AppPaths(
      support: Directory('${root.path}/support'),
      downloadsRoot: Directory('${root.path}/docs'),
      cache: Directory('${root.path}/cache'),
    );
    await paths.ensure();
    paths.trackers.writeAsStringSync('http://127.0.0.1:1/announce\n');
    db = testDb();
    addTearDown(() => root.delete(recursive: true));
  });

  void open({bool wifiOnly = true}) {
    c = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        pathsProvider.overrideWithValue(paths),
        initialSettingsProvider.overrideWithValue(
          AppSettings(wifiOnlyDownloads: wifiOnly, downloadsAtOnce: 1),
        ),
        // The fresh tracker list never arrives.
        httpClientProvider.overrideWithValue(
          MockClient((_) => Completer<http.Response>().future),
        ),
      ],
    );
    addTearDown(c.dispose);
    service = c.read(downloadsServiceProvider);
  }

  Future<void> row(int n, String state, {String? error}) => db
      .into(db.downloads)
      .insert(
        DownloadsCompanion.insert(
          id: '$n',
          mediaId: 'tt200',
          videoId: 'tt200:1:$n',
          type: 'series',
          title: 'Fallout',
          season: const Value(1),
          episode: Value(n),
          releaseName: 'Fallout.S01.1080p',
          kind: 'torrent',
          infoHash: Value(torrent),
          fileIndex: Value(n - 1),
          directory: paths.downloads.path,
          state: state,
          error: Value(error),
        ),
      );

  Future<List<(String, String?)>> states() async => [
    for (final r in await db.select(db.downloads).get()) (r.state, r.error),
  ];

  Future<void> until(List<(String, String?)> want) async {
    for (var i = 0; i < 50; i++) {
      if ('${await states()}' == '$want') break;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(await states(), want);
    // ...and it stays that way.
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(await states(), want);
  }

  test('Wi-Fi off: the download waits at once, and so does the next', () async {
    open();
    await row(1, 'downloading');
    await row(2, 'queued', error: waitingForTurn);
    service.onNetwork(mobile);
    await until([waiting, waiting]);
  });

  test('no network for a moment pauses nothing', () async {
    open();
    await row(1, 'downloading');
    service.onNetwork(nothing);
    await until([('downloading', null)]);
    service.onNetwork(mobile);
    await until([waiting]);
  });

  test('"Try again" off Wi-Fi waits for it', () async {
    open();
    await row(1, 'failed', error: 'x');
    service.onNetwork(mobile);
    await service.resume('1');
    await until([waiting]);
  });

  test('mobile data allowed: goes on, until the setting changes', () async {
    open(wifiOnly: false);
    await row(1, 'downloading');
    service.onNetwork(mobile);
    await until([('downloading', null)]);
    await c
        .read(settingsProvider.notifier)
        .update((s) => s.copyWith(wifiOnlyDownloads: true));
    await until([waiting]);
  });

  test('back on Wi-Fi they go on by themselves, one at a time', () async {
    open();
    await row(1, 'paused');
    await row(2, 'paused');
    unawaited(service.resume('1'));
    await until([('downloading', null), ('paused', null)]);
    unawaited(service.resume('2'));
    await until([('downloading', null), ('queued', waitingForTurn)]);
    final engines = c.read(engineServiceProvider);
    // (The engine's status is refreshed twice a second.)
    Future<void> paused(bool want) async {
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      expect(engines.engine.status(torrent)?.paused, want);
    }

    // Back before the engine's status says the torrent is paused.
    service.onNetwork(mobile);
    while ('${await states()}' != '${[waiting, waiting]}') {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    service.onNetwork(wifi);
    await until([('downloading', null), ('queued', waitingForTurn)]);
    await paused(false);

    for (var i = 0; i < 2; i++) {
      service.onNetwork(mobile);
      await until([waiting, waiting]);
      expect(engines.isClaimed(torrent), isFalse);
      await paused(true);
      service.onNetwork(wifi);
      await until([('downloading', null), ('queued', waitingForTurn)]);
      expect(engines.claimsOf(torrent), {'dl:1': 0});
      await paused(false);
    }
    // Off and on again in a hurry ends up where the network did.
    service
      ..onNetwork(mobile)
      ..onNetwork(wifi)
      ..onNetwork(mobile);
    await until([waiting, waiting]);
    service
      ..onNetwork(wifi)
      ..onNetwork(mobile)
      ..onNetwork(wifi);
    await until([('downloading', null), ('queued', waitingForTurn)]);
  }, skip: _noEngine);

  test('the download that starts the engine asks trackers for peers', () async {
    final asked = Completer<void>();
    final tracker = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => tracker.close(force: true));
    tracker.listen((r) {
      if (!asked.isCompleted) asked.complete();
      r.response.write('d8:intervali60e5:peers0:e');
      unawaited(r.response.close());
    });
    // An old saved list; the new one is still loading.
    paths.trackers
      ..writeAsStringSync('http://127.0.0.1:${tracker.port}/announce\n')
      ..setLastModifiedSync(DateTime.now().subtract(const Duration(days: 9)));
    open();
    c.read(engineServiceProvider).add(infoHash: torrent, forDownload: true);
    await asked.future.timeout(const Duration(seconds: 15));
  }, skip: _noEngine);
}
