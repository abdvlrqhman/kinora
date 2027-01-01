import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kinora/app/providers.dart';
import 'package:kinora/core/paths.dart';
import 'package:kinora/core/settings.dart';
import 'package:kinora/services/resolver.dart';
import 'package:kinora/services/subtitles_service.dart';
import 'package:subtitles/subtitles.dart';

final class _Site implements SubtitleProvider {
  _Site(this.id, this.answer);
  @override
  final String id;
  final Future<List<SubtitleResult>> answer;
  @override
  String get displayName => id;
  @override
  bool get requiresKey => false;
  @override
  Set<ProviderCapability> get capabilities => const {};
  @override
  Future<List<SubtitleResult>> search(
    SubtitleQuery query, {
    CancelToken? cancel,
  }) => answer;
  @override
  Future<SubtitleDownload> download(
    SubtitleResult result, {
    CancelToken? cancel,
  }) => throw UnimplementedError();
}

void main() {
  test('a slow subtitle site neither holds a start up nor hides the '
      'others’ answers', () async {
    final dir = Directory('${Directory.systemTemp.path}/kinora-fit');
    const release = 'Fallout.S01E01.1080p.WEB-DL.DDP5.1.H.264-GRP';
    final c = ProviderContainer(
      overrides: [
        initialSettingsProvider.overrideWithValue(
          const AppSettings(subtitleLanguages: ['ar']),
        ),
        pathsProvider.overrideWithValue(
          AppPaths(support: dir, downloadsRoot: dir, cache: dir),
        ),
        subtitleFitOverride,
        subtitleProvidersProvider.overrideWith(
          (ref) async => [
            _Site(
              'quick',
              Future.value([
                SubtitleResult(
                  providerId: 'quick',
                  id: '1',
                  language: Language.of('ar'),
                  releaseNames: const [release],
                ),
              ]),
            ),
            _Site('stuck', Completer<List<SubtitleResult>>().future),
          ],
        ),
      ],
    );
    addTearDown(c.dispose);
    final time = Stopwatch()..start();
    final fit = await c.read(subtitleFitProvider)(
      const VideoRef(
        type: 'series',
        mediaId: 'tt200',
        videoId: 'tt200:1:1',
        season: 1,
        episode: 1,
      ),
      {'a': release},
    );
    expect(fit['a']?['ar'], greaterThan(0));
    expect(time.elapsed, lessThan(const Duration(seconds: 5)));
  });
}
