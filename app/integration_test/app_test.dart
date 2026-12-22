// End-to-end: the real app, on a real device/emulator, plays an episode
// from a real torrent swarm (a seeder in this process, found through a
// tracker), with subtitles from a source, switches to the next episode, and
// keeps the fully downloaded stream in Downloads. It also casts to a fake
// Samsung TV that pulls the stream, and plays an explicit download offline.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:dlna/testing.dart';
import 'package:drift/native.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart' show Slider;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:home_widget/home_widget.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:kinora/app/app.dart';
import 'package:kinora/app/desktop.dart';
import 'package:kinora/app/providers.dart';
import 'package:kinora/app/router.dart';
import 'package:kinora/core/db/database.dart';
import 'package:kinora/core/paths.dart';
import 'package:kinora/services/notices.dart';
import 'package:kinora/core/settings.dart';
import 'package:kinora/features/player/player_controller.dart';
import 'package:kinora/features/player/player_screen.dart';
import 'package:kinora/main.dart';
import 'package:kinora/services/background.dart';
import 'package:kinora/services/cast_service.dart';
import 'package:kinora/services/downloads.dart';
import 'package:kinora/services/engine_service.dart';
import 'package:kinora/services/play_request.dart';
import 'package:kinora/services/playback.dart';
import 'package:kinora/services/resolver.dart';
import 'package:kinora/services/sources.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:volume_controller/volume_controller.dart';

import 'support/fake_world.dart';

/// The real screen (Windows), as the person sees it: how many colours its
/// middle shows (a window that didn't redraw is one flat grey), how bright
/// its bottom strip is (where the taskbar sits), and the window in front:
/// its process and its edges. Saved into KINORA_OS_SHOTS for the run's
/// artifacts.
Future<({int colors, int bottom, String size, int front, String rect})>
osScreen(String name) async {
  const dir = String.fromEnvironment('KINORA_OS_SHOTS');
  final path = '${dir.isEmpty ? Directory.systemTemp.path : dir}/os-$name.png';
  final script =
      r'''
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
Add-Type @"
using System; using System.Runtime.InteropServices;
public static class W {
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint p);
  [StructLayout(LayoutKind.Sequential)] public struct R { public int L, T, Rt, B; }
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out R r);
}
"@
$h = [W]::GetForegroundWindow()
$front = 0
[void][W]::GetWindowThreadProcessId($h, [ref]$front)
$r = New-Object W+R
[void][W]::GetWindowRect($h, [ref]$r)
$b = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
$bmp = New-Object System.Drawing.Bitmap $b.Width, $b.Height
[System.Drawing.Graphics]::FromImage($bmp).CopyFromScreen($b.Location, [System.Drawing.Point]::Empty, $b.Size)
New-Item -ItemType Directory -Force -Path (Split-Path 'PATH') | Out-Null
$bmp.Save('PATH')
$seen = @{}
for ($i = 0; $i -lt 48; $i++) { for ($j = 0; $j -lt 24; $j++) {
  $c = $bmp.GetPixel([int](($i + 0.5) * $b.Width / 48), [int]($b.Height * (0.1 + 0.8 * ($j + 0.5) / 24)))
  $seen[$c.ToArgb()] = 1 } }
$sum = 0
for ($i = 0; $i -lt 64; $i++) {
  $c = $bmp.GetPixel([int](($i + 0.5) * $b.Width / 64), $b.Height - 10)
  $sum += ($c.R + $c.G + $c.B) / 3 }
"$($seen.Count) $([int]($sum / 64)) $($b.Width)x$($b.Height) $front $($r.L),$($r.T),$($r.Rt),$($r.B)"
'''
          .replaceAll('PATH', path);
  final r = await Process.run('powershell', [
    '-NoProfile',
    '-NonInteractive',
    '-Command',
    script,
  ]);
  final out = (r.stdout as String).trim().split(RegExp(r'\s+'));
  if (r.exitCode != 0 || out.length < 5) {
    throw StateError('screenshot failed: ${r.stdout} ${r.stderr}');
  }
  return (
    colors: int.parse(out[0]),
    bottom: int.parse(out[1]),
    size: out[2],
    front: int.parse(out[3]),
    rect: out[4],
  );
}

Future<void> pumpUntil(
  WidgetTester tester,
  bool Function() done, {
  Duration timeout = const Duration(seconds: 90),
  String? reason,
  String Function()? state,
}) async {
  final end = DateTime.now().add(timeout);
  final started = DateTime.now();
  // ignore: avoid_print
  print('E2E waiting: ${reason ?? 'condition'}');
  while (!done()) {
    if (DateTime.now().isAfter(end)) {
      fail(
        'Timed out: ${reason ?? 'condition'}'
        '${state == null ? '' : '\n${state()}'}',
      );
    }
    await tester.pump(const Duration(milliseconds: 250));
  }
  // ignore: avoid_print
  print(
    'E2E ok: ${reason ?? 'condition'} (${DateTime.now().difference(started).inMilliseconds} ms)',
  );
}

/// A picture of the player for review: printed as base64 chunks (the app
/// is uninstalled after the run, so files on the device are lost). CI puts
/// them back together as the e2e-player-screenshots artifact. Never fails
/// the test.
Future<void> shot(WidgetTester tester, String name) async {
  try {
    await tester.pump(const Duration(milliseconds: 300));
    RenderObject? r = tester.renderObject(find.byType(PlayerScreen));
    while (r != null && r is! RenderRepaintBoundary) {
      r = r.parent;
    }
    final image = await (r! as RenderRepaintBoundary).toImage();
    final png = await image.toByteData(format: ui.ImageByteFormat.png);
    final data = base64Encode(png!.buffer.asUint8List());
    const size = 2000;
    final n = (data.length / size).ceil();
    for (var i = 0; i < n; i++) {
      final end = (i + 1) * size < data.length ? (i + 1) * size : data.length;
      // ignore: avoid_print
      print('E2E-SHOT $name ${i + 1}/$n ${data.substring(i * size, end)}');
    }
  } on Object catch (e) {
    // ignore: avoid_print
    print('E2E shot $name skipped: $e');
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  MediaKit.ensureInitialized();

  testWidgets('stream an episode end to end, subtitles, next episode, keep it', (
    tester,
  ) async {
    final world = await FakeWorld.start();
    addTearDown(world.dispose);

    final paths = AppPaths(
      support: await Directory('${world.root.path}/support').create(),
      downloadsRoot: await Directory('${world.root.path}/docs').create(),
      cache: await Directory('${world.root.path}/cache').create(),
    );
    await paths.ensure();
    final db = AppDatabase.forExecutor(NativeDatabase.memory());
    addTearDown(db.close);
    final container = ProviderContainer(
      overrides: [
        ...appOverrides(
          paths: paths,
          db: db,
          settings: const AppSettings(
            onboarded: true,
            subtitleLanguages: ['en'],
            wifiOnlyDownloads: false,
            // The test plays this build, whatever GitHub's latest release.
            updateChecks: false,
            // Intro times from the internet: the test stays offline.
            skipLookup: false,
          ),
        ),
        // Live tracker scraping would reach the internet; the swarm is local.
        onCellularProvider.overrideWith((ref) => Stream.value(false)),
        swarmLookupProvider.overrideWithValue(
          (hashes, extra) async => const {},
        ),
      ],
    );
    addTearDown(container.dispose);

    // A source is added the way a user adds one: by its manifest URL.
    await container.read(addonsProvider.notifier).install(world.manifestUrl);

    await tester.pumpWidget(
      UncontrolledProviderScope(container: container, child: const KinoraApp()),
    );
    await pumpUntil(
      tester,
      () => find.textContaining('Kinora E2E').evaluate().isNotEmpty,
      reason: 'home row from the source',
    );

    // The best version is found and explained.
    final result = await container.read(
      resolveProvider(
        const VideoRef(
          type: 'series',
          mediaId: FakeWorld.imdb,
          videoId: '${FakeWorld.imdb}:1:1',
          season: 1,
          episode: 1,
        ),
      ).future,
    );
    expect(result.best, isNotNull, reason: result.message);
    expect(result.best!.headline, startsWith('1080p WEB-DL'));

    // (Android: nothing is drawn, only decoded. See debugVideoOutput.)
    if (Platform.isAndroid) PlayerController.debugVideoOutput = 'null';

    // Play S1 E1.
    unawaited(
      container
          .read(routerProvider)
          .push(
            '/player',
            extra: const PlayRequest(
              type: 'series',
              mediaId: FakeWorld.imdb,
              videoId: '${FakeWorld.imdb}:1:1',
              title: FakeWorld.show,
              season: 1,
              episode: 1,
              episodeTitle: 'Pilot',
            ),
          ),
    );
    await pumpUntil(
      tester,
      () => PlayerController.debugLast?.phase == PlayerPhase.playing,
      reason: 'player ready',
    );
    final c = PlayerController.debugLast!;
    expect(c.source!.kind, PlaybackKind.torrent);
    await pumpUntil(
      tester,
      () => c.player.state.position > const Duration(seconds: 2),
      reason: 'video plays from the torrent stream',
    );

    // Subtitles from the source show up under English and render.
    await pumpUntil(
      tester,
      () => c.subtitles.any((s) => s.language == 'en' && s.track == null),
      reason: 'external subtitles',
    );
    await c.selectSubtitle(
      c.subtitles.firstWhere(
        (s) => s.language == 'en' && s.track == null && !s.id.contains('late'),
      ),
    );
    await c.player.seek(const Duration(milliseconds: 1200));
    await pumpUntil(
      tester,
      () =>
          c.player.state.subtitle.join(' ').contains('Kinora end-to-end test'),
      reason: 'subtitle line rendered',
    );

    // Cast to the Samsung TV, added by its address the way a user adds
    // one discovery can't see. The TV pulls the video and the subtitles
    // from this phone's stream server over the Wi-Fi address.
    final tv = await FakeSamsungDmr.start(port: 9197, pullOnPlay: true);
    addTearDown(tv.close);
    final cast = container.read(castServiceProvider);
    await cast.addByAddress('127.0.0.1');
    expect(cast.devices, hasLength(1), reason: cast.message);
    final samsung = cast.devices.single;
    expect(samsung.isSamsung, isTrue);
    final tvSub = await c.subtitleForTv();
    expect(tvSub, isNotNull);
    final casting = await cast.cast(
      d: samsung,
      source: c.source!,
      request: c.request,
      startAt: c.player.state.position,
      length: c.player.state.duration,
      subtitlePath: tvSub!.path,
      subtitleLanguage: tvSub.language,
    );
    expect(casting, isTrue, reason: cast.message);
    await pumpUntil(
      tester,
      () => cast.phase == CastPhase.playing,
      timeout: const Duration(seconds: 30),
      reason: 'the TV reports playing',
      state: () => '${cast.phase} ${cast.message}',
    );
    await tv.pulling.timeout(const Duration(seconds: 60));
    expect(tv.pullError, isNull);
    expect(tv.pulled.toBytes(), world.videoBytes);
    expect(tv.pulledHeaders!.value('contentFeatures.dlna.org'), isNotNull);
    expect(tv.pulledCaption, contains('Kinora end-to-end test'));
    // ignore: avoid_print
    print('E2E ok: cast to the TV, which pulled the video and subtitles');
    await cast.stop();
    expect(tv.state, 'STOPPED');
    await c.player.play();

    // Gestures through the real touch pipeline, with the controls hidden and
    // shown (their shade must not swallow touches): a right-half swipe sets
    // the volume, a left-half swipe the brightness, two fingers zoom.
    final semantics = tester.ensureSemantics();
    final screen = tester.getRect(find.byType(PlayerScreen));
    // The 14 s test video always counts as "in the credits", so Up Next
    // would sit on the right half: close it, as Keep watching does.
    // (The screen redraws on the controller's next status tick, each 1 s.)
    c.upNextDismissed = true;
    await tester.pump(const Duration(milliseconds: 1200));
    Future<void> swipe(double x) => tester.timedDragFrom(
      // Between the play row and the scrubber, away from the buttons.
      Offset(screen.left + screen.width * x, screen.top + screen.height * 0.6),
      Offset(0, -screen.height * 0.35),
      const Duration(milliseconds: 700),
    );
    if (isDesktop) {
      // A computer: the keys and the mouse instead of touch.
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: screen.center);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await pumpUntil(
        tester,
        () => find
            .bySemanticsLabel(RegExp(r'^Volume \d+%$'))
            .evaluate()
            .isNotEmpty,
        timeout: const Duration(seconds: 5),
        reason: 'the Down key lowers the volume',
      );
      for (final playing in [false, true]) {
        await tester.sendKeyEvent(LogicalKeyboardKey.space);
        await pumpUntil(
          tester,
          () => c.player.state.playing == playing,
          timeout: const Duration(seconds: 5),
          reason: 'Space ${playing ? 'plays' : 'pauses'}',
        );
      }
      // The pointer brings the controls back.
      await mouse.moveTo(screen.center + const Offset(12, 12));
      await tester.pump(const Duration(milliseconds: 600));
      // A computer has no volume buttons: the player's own mute button and
      // slider, and the wheel over the picture.
      await tester.tap(find.bySemanticsLabel('Mute (M)'));
      await pumpUntil(
        tester,
        () => c.player.state.volume == 0,
        timeout: const Duration(seconds: 5),
        reason: 'the speaker button mutes',
      );
      await tester.tap(find.bySemanticsLabel('Unmute (M)'));
      await pumpUntil(
        tester,
        () => c.player.state.volume > 0,
        timeout: const Duration(seconds: 5),
        reason: 'and unmutes',
      );
      final loud = c.player.state.volume;
      final wheel = TestPointer(9, PointerDeviceKind.mouse);
      await tester.sendEventToBinding(wheel.hover(screen.center));
      await tester.sendEventToBinding(wheel.scroll(const Offset(0, 120)));
      await pumpUntil(
        tester,
        () => c.player.state.volume < loud,
        timeout: const Duration(seconds: 5),
        reason: 'the wheel turns it down',
      );
      expect(
        find.byWidgetPredicate((w) => w is Slider && w.max == 100),
        findsOneWidget,
        reason: 'the volume slider is there',
      );
      // Full screen from its button fills the display with the picture, as
      // seen on the real screen; Esc brings the window back. (The test
      // starts the app without main(), which sets up and shows the window:
      // the same here.)
      await initDesktopWindow();
      await tester.pump(const Duration(seconds: 1));
      await tester.tap(find.bySemanticsLabel('Full screen (F)'));
      await tester.pump(const Duration(seconds: 2));
      expect(windowFullScreen.value, isTrue);
      final full = await osScreen('player-full-screen');
      // ignore: avoid_print
      print('E2E full screen on the real screen: $full');
      final [w, h] = full.size.split('x');
      expect(full.front, pid, reason: 'Kinora is the window in front');
      expect(full.rect, '0,0,$w,$h', reason: 'it covers the whole screen');
      expect(full.colors, greaterThan(10), reason: 'it draws the player');
      expect(full.bottom, lessThan(150), reason: 'the taskbar steps aside');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump(const Duration(seconds: 2));
      expect(windowFullScreen.value, isFalse);
      final back = await osScreen('player-windowed');
      // ignore: avoid_print
      print('E2E back in the window on the real screen: $back');
      expect(back.front, pid, reason: 'Kinora stays in front');
      expect(back.rect, isNot('0,0,$w,$h'), reason: 'back in its window');
      await mouse.removePointer();
    }
    // What a volume swipe changes: the phone's volume, or the player's
    // where iPhone won't let an app set it (the simulator).
    Future<(double, double)> levels() async =>
        (await VolumeController.instance.getVolume(), c.player.state.volume);
    for (final round in [
      if (!isDesktop) ...['first', 'after toggling the controls'],
    ]) {
      if (round == 'first') {
        try {
          await VolumeController.instance.setVolume(0.3); // room to go up
        } on Object {
          // The simulator has no volume to set.
        }
        await tester.pump(const Duration(milliseconds: 300));
      }
      final before = await levels();
      await swipe(0.8);
      await pumpUntil(
        tester,
        () => find
            .bySemanticsLabel(RegExp(r'^Volume \d+%$'))
            .evaluate()
            .isNotEmpty,
        timeout: const Duration(seconds: 5),
        reason: 'volume swipe ($round)',
        // What a finger at the swipe's start lands on, top first.
        state: () => tester
            .hitTestOnBinding(
              Offset(
                screen.left + screen.width * 0.8,
                screen.top + screen.height * 0.6,
              ),
            )
            .path
            .take(12)
            .map((e) => e.target.runtimeType)
            .join(' < '),
      );
      if (round == 'first') {
        var after = await levels();
        for (var i = 0; i < 30 && after == before; i++) {
          await tester.pump(const Duration(milliseconds: 100));
          after = await levels();
        }
        expect(
          after,
          isNot(before),
          reason: 'the volume swipe changes the volume (phone, player)',
        );
        // ignore: avoid_print
        print('E2E ok: the volume swipe moved the volume: $before → $after');
        await shot(tester, 'player-volume');
      }
      await swipe(0.2);
      await pumpUntil(
        tester,
        () => find
            .bySemanticsLabel(RegExp(r'^Brightness \d+%$'))
            .evaluate()
            .isNotEmpty,
        timeout: const Duration(seconds: 5),
        reason: 'brightness swipe ($round)',
      );
      await tester.tapAt(screen.center);
      await tester.pump(const Duration(milliseconds: 400));
    }
    double zoom() => tester
        .widget<Transform>(
          find
              .ancestor(
                of: find.byType(Video),
                matching: find.byType(Transform),
              )
              .first,
        )
        .transform
        .getMaxScaleOnAxis();
    expect(zoom(), 1);
    // Above the play row, clear of every control.
    final pinch = Offset(screen.center.dx, screen.top + screen.height * 0.3);
    if (!isDesktop) {
      final f1 = await tester.startGesture(pinch - const Offset(40, 0));
      // (Pointer ids are assigned by the tester: one picked by hand can
      // clash.)
      final f2 = await tester.startGesture(pinch + const Offset(40, 0));
      for (var i = 0; i < 12; i++) {
        await f1.moveBy(const Offset(-8, 0));
        await f2.moveBy(const Offset(8, 0));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await f1.up();
      await f2.up();
      await tester.pump(const Duration(milliseconds: 100));
      expect(zoom(), greaterThan(1.5), reason: 'pinch zooms the picture');
    }
    // The player as it looks, for review: controls up, the Audio and
    // subtitles panel, and Subtitle style inside it.
    try {
      bool controlsUp() =>
          tester
              .widget<AnimatedOpacity>(
                find
                    .ancestor(
                      // (A computer has Full screen in Lock's place.)
                      of: find.bySemanticsLabel(
                        isDesktop ? RegExp('Full screen') : 'Lock controls',
                      ),
                      matching: find.byType(AnimatedOpacity),
                    )
                    .first,
              )
              .opacity ==
          1;
      if (!controlsUp() && !isDesktop) {
        await tester.tapAt(pinch);
        await tester.pump(const Duration(milliseconds: 600));
      }
      await shot(tester, 'player-controls');
      await tester.tap(find.bySemanticsLabel('Audio and subtitles'));
      await tester.pump(const Duration(milliseconds: 600));
      await shot(tester, 'player-tracks');
      // Further down the panel's list: scroll to it first.
      final style = find.text('Subtitle style');
      await tester.scrollUntilVisible(
        style,
        120,
        scrollable: find.byType(Scrollable).last,
      );
      await tester.tap(style);
      await tester.pump(const Duration(milliseconds: 600));
      await shot(tester, 'player-subtitle-style');
      // Close the panel: tap the dimmed video beside it.
      await tester.tapAt(Offset(screen.left + 40, screen.center.dy));
      await tester.pump(const Duration(milliseconds: 600));
    } on Object catch (e) {
      // ignore: avoid_print
      print('E2E shots skipped: $e');
    }
    semantics.dispose();
    // ignore: avoid_print
    print(
      isDesktop
          ? 'E2E ok: volume and pause by keys, controls by the mouse'
          : 'E2E ok: volume, brightness and pinch zoom by touch',
    );

    // A copy of the subtitle 4 s late, lined up with the other one, and
    // still lined up when the episode is opened again. (Every subtitle
    // picked is a file: none may come back as one "in the video".)
    expect(
      c.subtitles.where((s) => s.track != null).map((s) => s.label),
      isEmpty,
      reason: 'picked subtitles listed again as in the video',
    );
    final late = c.subtitles.firstWhere((s) => s.id.contains('e2e-en-late'));
    await c.selectSubtitle(late);
    await c.lineUpSubtitles();
    expect(c.subtitleSync, isNotNull, reason: 'lined up: ${c.notice}');
    expect(c.subtitleSync!.offset.inMilliseconds, closeTo(-4000, 300));
    // Paused at 1.2 s: only the lined-up file has its first line there.
    await c.player.pause();
    await c.player.seek(const Duration(milliseconds: 1200));
    await pumpUntil(
      tester,
      () =>
          c.player.state.subtitle.join(' ').contains('Kinora end-to-end test'),
      reason: 'lined-up line on time',
    );
    await c.player.play();
    await c.switchTo(c.request);
    await pumpUntil(
      tester,
      () =>
          c.phase == PlayerPhase.playing &&
          c.activeSubtitleId == late.id &&
          c.subtitleSync != null,
      reason: 'line-up remembered when the episode opens again',
    );
    expect(
      c.subtitles.where((s) => s.track != null).map((s) => s.label),
      isEmpty,
      reason: 'phantom tracks after opening again',
    );
    // ignore: avoid_print
    print('E2E ok: a late subtitle lined up, and still after reopening');

    // The sleep timer pauses, and playing on wakes it.
    c.upNextDismissed = true; // (its countdown would move on meanwhile)
    c.setSleep((t) => t.after(const Duration(seconds: 1)));
    await pumpUntil(
      tester,
      () => c.asleep && !c.player.state.playing,
      timeout: const Duration(seconds: 10),
      reason: 'the sleep timer pauses',
    );
    expect(c.sleep.on, isFalse);
    await c.player.seek(const Duration(seconds: 1));
    await c.player.play();
    await pumpUntil(
      tester,
      () => !c.asleep,
      timeout: const Duration(seconds: 10),
      reason: 'playing again',
    );

    // Next episode inside the player.
    await pumpUntil(
      tester,
      () => c.nextEpisode != null,
      reason: 'episode list',
    );
    await c.playNext();
    await pumpUntil(
      tester,
      () => c.request.episode == 2 && c.phase == PlayerPhase.playing,
      reason: 'next episode playing',
    );
    await pumpUntil(
      tester,
      () => c.player.state.position > const Duration(milliseconds: 500),
      timeout: const Duration(seconds: 30),
      reason: 'and moving on',
    );
    // The remembered subtitle language follows to the next episode.
    await pumpUntil(
      tester,
      () => c.activeSubtitleId != null,
      reason: 'subtitle choice remembered',
    );

    // Leaving the player: the fully downloaded stream becomes a download.
    // Keep the downloads stream listened (Riverpod 3 pauses unlistened ones).
    final downloads = container.listen(
      downloadsProvider,
      (_, _) {},
      fireImmediately: true,
    );
    addTearDown(downloads.close);
    container.read(routerProvider).pop();
    if (!isDesktop) {
      // Out of the player, a phone turns back upright.
      await pumpUntil(
        tester,
        () {
          final size = tester.view.physicalSize;
          return size.height > size.width;
        },
        timeout: const Duration(seconds: 20),
        reason: 'upright again after the player',
        state: () => '${tester.view.physicalSize}',
      );
    }
    await pumpUntil(
      tester,
      () =>
          container
              .read(downloadsProvider)
              .value
              ?.any((d) => d.state == 'completed') ??
          false,
      reason: 'finished stream kept in Downloads',
    );
    // Both episodes were streamed to the end: both are kept.
    await pumpUntil(
      tester,
      () =>
          (container
                  .read(downloadsProvider)
                  .value
                  ?.where((d) => d.state == 'completed')
                  .length ??
              0) >=
          2,
      reason: 'both episodes kept',
    );
    final kept = container
        .read(downloadsProvider)
        .value!
        .firstWhere((d) => d.state == 'completed');
    expect(File(kept.filePath!).existsSync(), isTrue);
    expect(File(kept.filePath!).lengthSync(), world.videoBytes.length);

    // An explicit download (a torrent of its own) lands in Downloads and
    // plays from the file.
    const third = PlayRequest(
      type: 'series',
      mediaId: FakeWorld.imdb,
      videoId: '${FakeWorld.imdb}:1:3',
      title: FakeWorld.show,
      season: 1,
      episode: 3,
      episodeTitle: 'Third',
    );
    await container.read(downloadActionsProvider).download(third);
    await pumpUntil(
      tester,
      () =>
          container
              .read(downloadsProvider)
              .value
              ?.any(
                (d) => d.videoId == third.videoId && d.state == 'completed',
              ) ??
          false,
      reason: 'explicit download finished',
      state: () {
        final row = container
            .read(downloadsProvider)
            .value
            ?.where((d) => d.videoId == third.videoId)
            .firstOrNull;
        final ih = row?.infoHash;
        final engine = container.read(engineServiceProvider).engine;
        return 'row: ${row?.state} ${row?.error} '
            '${row?.doneBytes}/${row?.totalBytes} file ${row?.fileIndex}\n'
            'torrent: ${ih == null ? '-' : engine.status(ih)}\n'
            'files: ${ih == null ? '-' : engine.files(ih)?.length}\n'
            'claims: ${ih == null ? '-' : container.read(engineServiceProvider).claimsOf(ih)}';
      },
    );
    final saved = container
        .read(downloadsProvider)
        .value!
        .firstWhere((d) => d.videoId == third.videoId);
    expect(saved.filePath, startsWith(paths.downloads.path));
    expect(File(saved.filePath!).readAsBytesSync(), world.videoBytes);
    // iPhone: a download keeps Kinora alive with silent audio while a video
    // plays; closing the player must leave that audio playing.
    if (Platform.isIOS) {
      await BackgroundKeeper.instance.hold(
        'e2e',
        title: 'Downloading',
        text: 'test',
      );
    }
    unawaited(container.read(routerProvider).push('/player', extra: third));
    await pumpUntil(
      tester,
      () =>
          PlayerController.debugLast != c &&
          PlayerController.debugLast?.phase == PlayerPhase.playing,
      reason: 'downloaded episode opens',
      state: () {
        final p = PlayerController.debugLast;
        return 'new: ${p != c} ${p?.phase} "${p?.status}" ${p?.error} '
            'stage: ${p?.debugStage} '
            'player screens: ${find.byType(PlayerScreen).evaluate().length} '
            'at ${container.read(routerProvider).state.uri} '
            'source: ${p?.source?.kind} ${p?.source?.uri} '
            'mpv: playing ${p?.player.state.playing} '
            '${p?.player.state.position}/${p?.player.state.duration} '
            'buffering ${p?.player.state.buffering}';
      },
    );
    final offline = PlayerController.debugLast!;
    expect(offline.source!.kind, PlaybackKind.local);
    await pumpUntil(
      tester,
      () => offline.player.state.position > const Duration(seconds: 1),
      reason: 'plays from the downloaded file',
    );
    container.read(routerProvider).pop();
    if (Platform.isIOS) {
      await tester.pump(const Duration(seconds: 2));
      final audio = await const MethodChannel('kinora/background')
          .invokeMapMethod<String, Object?>('audioCheck');
      // ignore: avoid_print
      print('E2E background audio after the player closed: $audio');
      expect(
        audio?['playing'],
        isTrue,
        reason: 'the silent audio plays again after the player',
      );
      await BackgroundKeeper.instance.drop('e2e');
    }

    // A season pack: three episodes of one torrent, downloaded at the same
    // moment, as when Download is tapped on each in quick succession.
    final pack = [
      for (final e in FakeWorld.packEpisodes)
        PlayRequest(
          type: 'series',
          mediaId: FakeWorld.imdb,
          videoId: '${FakeWorld.imdb}:1:$e',
          title: FakeWorld.show,
          season: 1,
          episode: e,
          episodeTitle: 'Pack $e',
        ),
    ];
    final actions = container.read(downloadActionsProvider);
    List<DownloadRow> packRows() => [
      for (final d
          in container.read(downloadsProvider).value ?? const <DownloadRow>[])
        if (pack.any((r) => r.videoId == d.videoId)) d,
    ];
    // Two at once (Settings › Downloads at once): the third waits its turn.
    await container
        .read(settingsProvider.notifier)
        .update((s) => s.copyWith(downloadsAtOnce: 2));
    var mostAtOnce = 0;
    // The first finds the pack's details; the other two, tapped together
    // right after, start from a torrent Kinora already has.
    await actions.download(pack.first);
    await pumpUntil(
      tester,
      () => packRows().any((d) => d.totalBytes > 0),
      reason: 'season pack: the first episode found its file',
    );
    await Future.wait([for (final r in pack.skip(1)) actions.download(r)]);
    await pumpUntil(
      tester,
      () {
        final now = packRows().where((d) => d.state == 'downloading').length;
        if (now > mostAtOnce) mostAtOnce = now;
        return packRows().length == pack.length &&
            packRows().every((d) => d.state == 'completed');
      },
      reason: 'season pack: three downloads, two at once',
      state: () => [
        for (final d in packRows())
          '${d.videoId}: ${d.state} ${d.error} ${d.doneBytes}/${d.totalBytes} '
              'file ${d.fileIndex} at ${d.filePath}',
      ].join('\n'),
    );
    for (final d in packRows()) {
      expect(d.filePath, startsWith(paths.downloads.path), reason: d.videoId);
      expect(File(d.filePath!).readAsBytesSync(), world.videoBytes);
    }
    expect(mostAtOnce, lessThanOrEqualTo(2), reason: 'Downloads at once: 2');
    // ignore: avoid_print
    print('E2E ok: season pack episodes saved in Downloads, two at once');

    // A link that dies part-way: another version is offered, and plays on
    // from the same moment.
    unawaited(
      container
          .read(routerProvider)
          .push(
            '/player',
            extra: const PlayRequest(
              type: 'series',
              mediaId: FakeWorld.imdb,
              videoId: '${FakeWorld.imdb}:1:${FakeWorld.dyingEpisode}',
              title: FakeWorld.show,
              season: 1,
              episode: FakeWorld.dyingEpisode,
              episodeTitle: 'Dying',
            ),
          ),
    );
    await pumpUntil(
      tester,
      () =>
          PlayerController.debugLast != offline &&
          PlayerController.debugLast!.player.state.position >
              const Duration(seconds: 2),
      reason: 'the link plays',
      state: () =>
          '${PlayerController.debugLast?.phase} '
          '${PlayerController.debugLast?.source?.uri} '
          '${PlayerController.debugLast?.player.state.position}',
    );
    final dying = PlayerController.debugLast!;
    expect(dying.source!.kind, PlaybackKind.direct);
    await pumpUntil(
      tester,
      () => find.text('Try another version').evaluate().isNotEmpty,
      reason: 'the dead link is noticed',
      state: () =>
          'at ${dying.player.state.position} buffering '
          '${dying.player.state.buffering} playing '
          '${dying.player.state.playing} stalled ${dying.stalled}',
    );
    await shot(tester, 'player-stalled');
    final diedAt = dying.player.state.position;
    await tester.tap(find.text('Try another version'));
    await pumpUntil(
      tester,
      () =>
          dying.source?.kind == PlaybackKind.torrent &&
          dying.phase == PlayerPhase.playing &&
          dying.player.state.position > diedAt,
      reason: 'another version plays on from the same moment',
      state: () =>
          '${dying.phase} ${dying.error} ${dying.source?.kind} '
          '${dying.player.state.position} after $diedAt',
    );
    expect(dying.request.startAt, diedAt);
    expect(dying.stalled, isFalse);
    // ignore: avoid_print
    print('E2E ok: a dead link gave way to another version at $diedAt');
    // The player drops the video without a word: it opens again by itself.
    await (dying.player.platform! as NativePlayer).command(['stop']);
    final droppedAt = dying.player.state.position;
    await pumpUntil(
      tester,
      () =>
          dying.phase == PlayerPhase.playing &&
          dying.player.state.position >
              droppedAt + const Duration(milliseconds: 300),
      timeout: const Duration(seconds: 20),
      reason: 'a dropped video opens again where it was',
      state: () =>
          '${dying.phase} ${dying.error} ${dying.player.state.position} '
          'after $droppedAt',
    );
    expect(droppedAt, greaterThanOrEqualTo(diedAt));
    container.read(routerProvider).pop();
    await tester.pump(const Duration(seconds: 1));

    // A show in My list airing tomorrow: its notice waits on the phone,
    // and a tap opens the show.
    if (Platform.isAndroid || Platform.isIOS) {
      await db
          .into(db.libraryItems)
          .insert(
            LibraryItemsCompanion.insert(
              mediaId: FakeWorld.comingImdb,
              type: 'series',
              name: 'Kinora E2E Tomorrow',
            ),
          );
      // (The simulator has no one to say yes: quiet delivery needs none.)
      await FlutterLocalNotificationsPlugin()
          .resolvePlatformSpecificImplementation<
            IOSFlutterLocalNotificationsPlugin
          >()
          ?.requestPermissions(alert: true, provisional: true);
      await container.read(noticesProvider).plan();
      final pending = await FlutterLocalNotificationsPlugin()
          .pendingNotificationRequests();
      final notice = pending
          .where((p) => p.payload == '/title/series/${FakeWorld.comingImdb}')
          .firstOrNull;
      expect(
        notice,
        isNotNull,
        reason: 'pending: ${pending.map((p) => p.payload)}',
      );
      expect(notice!.title, 'Kinora E2E Tomorrow');
      expect(notice.body, 'Premiered: S1 E1 “Pilot” aired.');
      // ignore: avoid_print
      print('E2E ok: a followed show airing tomorrow has its notice waiting');
    }

    // The home screen widget (Android) shows what to keep watching.
    if (Platform.isAndroid) {
      String? items;
      for (
        var i = 0;
        i < 40 && !(items?.contains(FakeWorld.show) ?? false);
        i++
      ) {
        await tester.pump(const Duration(milliseconds: 500));
        items = await HomeWidget.getWidgetData<String>('items');
      }
      expect(items, contains(FakeWorld.show), reason: 'widget data: $items');
      // ignore: avoid_print
      print('E2E ok: the home screen widget shows Keep watching');
    }

    // The player by an Android TV's remote. (Turned on only once the player
    // covers the phone's own pages, which aren't laid out for a TV.)
    if (Platform.isAndroid) {
      final before = PlayerController.debugLast;
      unawaited(container.read(routerProvider).push('/player', extra: third));
      await pumpUntil(
        tester,
        () =>
            PlayerController.debugLast != before &&
            PlayerController.debugLast!.player.state.position >
                const Duration(milliseconds: 500),
        reason: 'the player opens for the remote',
      );
      final tvPlayer = PlayerController.debugLast!..upNextDismissed = true;
      isTv = true;
      tvPlayer.keepWaiting(); // (redraws the player as a TV's)
      await tester.pump(const Duration(milliseconds: 300));
      Future<void> key(LogicalKeyboardKey k) async {
        await tester.sendKeyEvent(k);
        await tester.pump(const Duration(milliseconds: 300));
      }

      Future<void> playing(bool on, String why) => pumpUntil(
        tester,
        () => tvPlayer.player.state.playing == on,
        timeout: const Duration(seconds: 5),
        reason: why,
        state: () => 'focus: $primaryFocus',
      );
      await key(LogicalKeyboardKey.arrowDown);
      await key(LogicalKeyboardKey.select);
      await playing(false, 'remote: Down finds Pause, OK presses it');
      await tvPlayer.player.seek(const Duration(seconds: 1));
      await key(LogicalKeyboardKey.select);
      await playing(true, 'remote: OK plays again');
      // Back hides the controls and stays; OK then pauses the video itself.
      await tester.binding.handlePopRoute();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.byType(PlayerScreen), findsOneWidget);
      final from = tvPlayer.player.state.position;
      await key(LogicalKeyboardKey.arrowRight);
      await pumpUntil(
        tester,
        () =>
            tvPlayer.player.state.position > from + const Duration(seconds: 5),
        timeout: const Duration(seconds: 5),
        reason: 'remote: Right skips ahead while watching',
        state: () => '$from → ${tvPlayer.player.state.position}',
      );
      isTv = false;
      tvPlayer.keepWaiting();
      await tester.pump(const Duration(milliseconds: 300));
      container.read(routerProvider).pop();
      await tester.pump(const Duration(seconds: 2));
      // ignore: avoid_print
      print('E2E ok: the player by a TV remote');
    }
  }, timeout: const Timeout(Duration(minutes: 8)));
}
