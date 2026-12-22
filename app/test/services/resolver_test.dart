import 'dart:async';
import 'dart:convert';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kinora/app/providers.dart';
import 'package:kinora/core/settings.dart';
import 'package:kinora/services/resolver.dart';
import 'package:kinora/services/sources.dart';
import 'package:release_parser/release_parser.dart';
import 'package:stremio/stremio.dart';
import 'package:swarm/swarm.dart';

String hash(int i) => i.toRadixString(16).padLeft(40, '0');

Map<String, Object?> torrent(int i, String title, {int? fileIdx}) => {
  'name': 'Test\n${title.contains('2160p') ? '4k' : '1080p'}',
  'title': '$title\n👤 ${10 * i} 💾 ${i + 1}.2 GB ⚙️ Test',
  'infoHash': hash(i),
  'fileIdx': ?fileIdx,
};

void main() {
  final addon = Addon(
    transportUrl: Uri.parse('https://addon.test/manifest.json'),
    manifest: AddonManifest.fromJson({
      'id': 'test.addon',
      'version': '1.0.0',
      'name': 'Test source',
      'resources': ['stream'],
      'types': ['series'],
      'idPrefixes': ['tt'],
    }),
  );

  ProviderContainer container({
    required List<Map<String, Object?>> streams,
    Map<String, SwarmStats> live = const {},
    AppSettings settings = const AppSettings(subtitleLanguages: ['ar', 'en']),
  }) {
    final c = ProviderContainer(
      overrides: [
        initialSettingsProvider.overrideWithValue(settings),
        enabledAddonsProvider.overrideWith((ref) async => [addon]),
        httpClientProvider.overrideWithValue(
          MockClient((req) async {
            expect(req.url.path, '/stream/series/tt0903747%3A1%3A2.json');
            // UTF-8 bytes: addon titles carry emoji.
            return http.Response.bytes(
              utf8.encode(jsonEncode({'streams': streams})),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }),
        ),
        onCellularProvider.overrideWith((ref) => Stream.value(false)),
        swarmLookupProvider.overrideWithValue((hashes, extra) async => live),
      ],
    );
    addTearDown(c.dispose);
    return c;
  }

  const ep = VideoRef(
    type: 'series',
    mediaId: 'tt0903747',
    videoId: 'tt0903747:1:2',
    season: 1,
    episode: 2,
    runtimeMinutes: 47,
  );

  test('ranks, rejects wrong episodes and explains the pick', () async {
    final c = container(
      streams: [
        torrent(1, 'Show.S01E02.1080p.WEB-DL.DDP5.1.H.264-GRP'),
        torrent(2, 'Show.S01E03.1080p.WEB-DL.DDP5.1.H.264-GRP'),
        torrent(3, 'Show.S01E02.720p.HDTV.x264-OLD'),
        torrent(4, 'Show.S01E02.CAM.x264'),
      ],
      live: {
        hash(1): const SwarmStats(
          seeders: 214,
          leechers: 30,
          completed: 900,
          sources: 3,
        ),
        hash(3): const SwarmStats(
          seeders: 2,
          leechers: 1,
          completed: 10,
          sources: 2,
        ),
      },
    );
    final result = await c.read(resolveProvider(ep).future);
    expect(
      result.best!.releaseName,
      'Show.S01E02.1080p.WEB-DL.DDP5.1.H.264-GRP',
    );
    expect(result.best!.headline, '1080p WEB-DL, 214 seeds');
    expect(result.best!.headline, isNot(contains('·')));
    expect(
      result.releases.any((r) => r.releaseName.contains('S01E03')),
      isFalse,
    );
    expect(result.rejectedCount, greaterThanOrEqualTo(1));
    expect(result.best!.stream!.infoHash, hash(1));
  });

  test('says what to do when nothing is found', () async {
    final c = container(streams: const []);
    final result = await c.read(resolveProvider(ep).future);
    expect(result.releases, isEmpty);
    expect(result.message, isNotNull);
  });

  test('no sources installed', () async {
    final c = ProviderContainer(
      overrides: [
        enabledAddonsProvider.overrideWith((ref) async => <Addon>[]),
        onCellularProvider.overrideWith((ref) => Stream.value(false)),
      ],
    );
    addTearDown(c.dispose);
    final result = await c.read(resolveProvider(ep).future);
    expect(result.message, contains('Add a source'));
  });

  group('a slow source', () {
    StreamItem stream(String title, {int seeds = 50}) => StreamItem(
      name: 'Test',
      title: '$title\n👤 $seeds 💾 1.2 GB',
      infoHash: hash(title.hashCode & 0xffff),
    );
    AddonResult<StreamItem> from(List<StreamItem> items) =>
        AddonResult(addon: addon, items: items, elapsed: Duration.zero);
    final sharp = from([stream('Show.S01E02.1080p.WEB-DL.H.264-GRP')]);
    final poor = from([stream('Show.S01E02.480p.HDTV.x264-OLD')]);
    bool good(StreamItem s) => goodVersion(s, Resolution.p1080);

    test('doesn’t hold up a good version, and comes in later', () {
      fakeAsync((async) {
        final results = StreamController<AddonResult<StreamItem>>();
        List<AddonResult<StreamItem>>? early, late;
        firstAnswers(
          results.stream,
          total: 3,
          good: good,
          onLate: (l) => late = l,
        ).then((r) => early = [...r]);
        results.add(sharp);
        async.elapse(const Duration(seconds: 1));
        results.add(poor);
        expect(early, isNull);
        async.elapse(lateSourceGrace);
        expect(early, [sharp, poor]);
        expect(late, isNull);
        results.add(poor);
        unawaited(results.close());
        async.flushMicrotasks();
        expect(late, [poor]);
        expect(early, hasLength(2));
      });
    });

    test('is waited for while nothing good is in', () {
      fakeAsync((async) {
        final results = StreamController<AddonResult<StreamItem>>();
        List<AddonResult<StreamItem>>? early;
        firstAnswers(
          results.stream,
          total: 2,
          good: good,
          onLate: (_) => fail('nothing is late'),
        ).then((r) => early = r);
        results.add(poor);
        async.elapse(const Duration(seconds: 10));
        expect(early, isNull);
        results.add(sharp);
        unawaited(results.close());
        async.flushMicrotasks();
        expect(early, [poor, sharp]);
      });
    });

    test('good is sharp enough and really available', () {
      bool ok(String title, Resolution max, {int seeds = 50}) =>
          goodVersion(stream(title, seeds: seeds), max);
      const hd = 'Show.S01E02.1080p.WEB-DL-GRP';
      expect(ok(hd, Resolution.p1080), isTrue);
      expect(ok(hd, Resolution.p2160), isTrue);
      expect(ok(hd, Resolution.p1080, seeds: 1), isFalse);
      // Above the viewer's limit: never played by itself.
      expect(ok(hd, Resolution.p720), isFalse);
      expect(ok('Show.S01E02.720p.WEB-DL-GRP', Resolution.p720), isTrue);
      expect(ok('Show.S01E02.720p.WEB-DL-GRP', Resolution.p1080), isFalse);
    });

    test('its better version replaces the first pick, asked once', () async {
      final slow = Completer<void>();
      final asked = <String, int>{};
      Addon source(String host) => Addon(
        transportUrl: Uri.parse('https://$host/manifest.json'),
        manifest: AddonManifest.fromJson({
          'id': host,
          'version': '1.0.0',
          'name': host,
          'resources': ['stream'],
          'types': ['series'],
          'idPrefixes': ['tt'],
        }),
      );
      final c = ProviderContainer(
        overrides: [
          initialSettingsProvider.overrideWithValue(const AppSettings()),
          enabledAddonsProvider.overrideWith(
            (ref) async => [source('fast.test'), source('slow.test')],
          ),
          httpClientProvider.overrideWithValue(
            MockClient((req) async {
              final host = req.url.host;
              asked[host] = (asked[host] ?? 0) + 1;
              if (host == 'slow.test') await slow.future;
              return http.Response.bytes(
                utf8.encode(
                  jsonEncode({
                    'streams': [
                      host == 'slow.test'
                          ? torrent(90, 'Show.S01E02.1080p.WEB-DL.H.264-SLOW')
                          : torrent(2, 'Show.S01E02.1080p.WEB-DL.H.264-FAST'),
                    ],
                  }),
                ),
                200,
                headers: {'content-type': 'application/json; charset=utf-8'},
              );
            }),
          ),
          onCellularProvider.overrideWith((ref) => Stream.value(false)),
          swarmLookupProvider.overrideWithValue((_, _) async => const {}),
        ],
      );
      addTearDown(c.dispose);
      final seen = <ResolveResult>[];
      c.listen(resolveProvider(ep), (_, next) {
        if (next case AsyncData(:final value, isLoading: false)) {
          seen.add(value);
        }
      });
      final first = await c.read(resolveProvider(ep).future);
      expect(first.best!.releaseName, endsWith('FAST'));
      expect(first.releases, hasLength(1));
      slow.complete();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(seen, hasLength(2));
      expect(seen.last.releases, hasLength(2));
      expect(seen.last.best!.releaseName, endsWith('SLOW'));
      expect(asked, {'fast.test': 1, 'slow.test': 1});
    });
  });
}
