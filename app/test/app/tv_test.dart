import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kinora/app/app.dart';
import 'package:kinora/app/desktop.dart';
import 'package:kinora/app/providers.dart';
import 'package:kinora/app/router.dart';
import 'package:kinora/core/settings.dart';
import 'package:kinora/features/cast/cast_picker.dart';
import 'package:kinora/features/home/home_feed.dart';
import 'package:kinora/services/sources.dart';

import '../features/harness.dart';

/// Kinora on an Android TV: a 1080p screen is 960 × 540, and there is only
/// a remote.
void main() {
  setUp(() => isTv = true);
  tearDown(() => isTv = false);

  Future<ProviderContainer> pumpTv(WidgetTester tester) async {
    tester.view
      ..physicalSize = const Size(1920, 1080)
      ..devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    final shows = [
      for (var i = 0; i < 8; i++)
        preview('tt20$i', 'Harbor $i', type: 'series'),
    ];
    await tester.pumpWidget(
      ProviderScope(
        retry: (_, _) => null,
        overrides: [
          initialSettingsProvider.overrideWithValue(
            const AppSettings(onboarded: true),
          ),
          databaseProvider.overrideWithValue(testDb()),
          ...withSource(),
          homeRowsProvider.overrideWith(
            (ref) => Stream.value(
              HomeRows([
                catalogRow('Popular shows', shows),
                catalogRow('New shows', shows),
              ]),
            ),
          ),
          onlineProvider.overrideWith((ref) => Stream.value(true)),
          castSearchProvider.overrideWithValue(() async {}),
          resolveWith(fakeReleases),
          metaProvider.overrideWith((ref, key) async => seriesMeta()),
        ],
        child: const KinoraApp(showIntro: false),
      ),
    );
    await tester.pumpAndSettle();
    return ProviderScope.containerOf(tester.element(find.byType(KinoraApp)));
  }

  Future<void> press(
    WidgetTester tester,
    LogicalKeyboardKey key, [
    int times = 1,
  ]) async {
    for (var i = 0; i < times; i++) {
      await tester.sendKeyEvent(key);
      await tester.pumpAndSettle();
    }
  }

  const up = LogicalKeyboardKey.arrowUp;
  const down = LogicalKeyboardKey.arrowDown;
  const left = LogicalKeyboardKey.arrowLeft;
  const right = LogicalKeyboardKey.arrowRight;
  const ok = LogicalKeyboardKey.select;

  /// Whether the remote is on something inside [area].
  bool on(Finder area) {
    final at = primaryFocus?.context;
    if (at == null || primaryFocus is FocusScopeNode) return false;
    final target = area.evaluate().single;
    var inside = at == target;
    at.visitAncestorElements((e) {
      inside = inside || e == target;
      return !inside;
    });
    return inside;
  }

  Finder tab(String name) => find.byKey(ValueKey('tab-$name'));
  String at(ProviderContainer c) => c.read(routerProvider).state.uri.toString();

  testScreen('the wide layout, with nothing about casting', (tester) async {
    await pumpTv(tester);
    expect(tab('home'), findsOneWidget);
    expect(tester.getSize(tab('home')).width, greaterThan(200));
    expect(find.bySemanticsLabel('Cast to a TV'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testScreen('Left reaches the sidebar, OK opens a tab, Right goes back in', (
    tester,
  ) async {
    final c = await pumpTv(tester);
    await press(tester, down);
    expect(primaryFocus, isNot(isA<FocusScopeNode>()));
    await press(tester, left, 4);
    expect(
      ['home', 'search', 'downloads', 'settings'].any((t) => on(tab(t))),
      isTrue,
      reason: 'on $primaryFocus',
    );
    await press(tester, up, 5);
    expect(on(tab('home')), isTrue, reason: 'on $primaryFocus');
    await press(tester, down, 2);
    expect(on(tab('downloads')), isTrue);
    await press(tester, ok);
    expect(at(c), '/downloads');
    await press(tester, right);
    expect(on(tab('downloads')), isFalse);
  });

  testScreen('down the page to a poster, and OK opens it', (tester) async {
    final c = await pumpTv(tester);
    for (var i = 0; i < 12 && !on(find.text('Popular shows').first); i++) {
      await press(tester, down);
      if (at(c) != '/') break;
      final poster = primaryFocus?.context;
      if (poster == null) continue;
      final box = poster.findRenderObject()! as RenderBox;
      // What the remote is on is always on the screen.
      final where = box.localToGlobal(Offset.zero) & box.size;
      expect(
        where.overlaps(const Rect.fromLTWH(0, 0, 960, 540)),
        isTrue,
        reason: '$where',
      );
      if (box.size.height > box.size.width) break; // a poster
    }
    await press(tester, ok);
    expect(at(c), startsWith('/title/series/tt20'));
    expect(tester.takeException(), isNull);
  });

  testScreen('the search field lets the remote go again', (tester) async {
    final c = await pumpTv(tester);
    c.read(routerProvider).go('/search');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('search-field')));
    await tester.pumpAndSettle();
    final field = find.byKey(const ValueKey('search-field'));
    expect(on(field), isTrue);
    await press(tester, down);
    expect(on(field), isFalse, reason: 'on $primaryFocus');
  });

  for (final page in ['/downloads', '/settings', '/settings/downloads']) {
    testScreen('$page fits a TV', (tester) async {
      final c = await pumpTv(tester);
      c.read(routerProvider).go(page);
      await tester.pumpAndSettle();
      await press(tester, down, 6);
      expect(tester.takeException(), isNull);
      expect(primaryFocus, isNot(isA<FocusScopeNode>()));
    });
  }

  testWidgets('on a phone or a computer the arrows are left alone', (
    tester,
  ) async {
    isTv = false;
    desktopOverride = true;
    addTearDown(() => desktopOverride = null);
    await pumpTv(tester);
    expect(find.bySemanticsLabel('Cast to a TV'), findsOneWidget);
    expect(
      find.byType(FocusScope).evaluate().where((e) {
        final n = (e.widget as FocusScope).focusNode;
        return n?.debugLabel == 'sidebar';
      }),
      isEmpty,
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 1));
  });
}
