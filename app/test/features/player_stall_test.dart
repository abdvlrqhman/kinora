import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kinora/features/player/stall_watch.dart';
import 'package:kinora/features/player/widgets/stalled_offer.dart';

void main() {
  final t0 = DateTime(2026, 12, 22, 21);
  DateTime at(int s) => t0.add(Duration(seconds: s));

  test('waiting with nothing arriving is a dead stream after 25 s', () {
    final w = StallWatch();
    expect(w.check(at(0), waiting: true), isFalse);
    expect(w.check(at(24), waiting: true), isFalse);
    expect(w.check(at(25), waiting: true), isTrue);
  });

  test('playing on starts the count again', () {
    final w = StallWatch()..check(at(0), waiting: true);
    expect(w.check(at(20), waiting: false), isFalse);
    expect(w.check(at(26), waiting: true), isFalse);
    expect(w.check(at(51), waiting: true), isTrue);
  });

  test('a paused video never counts, however long', () {
    final w = StallWatch();
    expect(w.check(at(0), waiting: false), isFalse);
    expect(w.check(at(3600), waiting: false), isFalse);
  });

  test('data still arriving gives it time, up to 90 s', () {
    final w = StallWatch()..check(at(0), waiting: true, lastBytes: at(-5));
    expect(w.check(at(40), waiting: true, lastBytes: at(39)), isFalse);
    expect(w.check(at(89), waiting: true, lastBytes: at(88)), isFalse);
    expect(w.check(at(90), waiting: true, lastBytes: at(89)), isTrue);
  });

  test('bytes from before the wait don’t end it early', () {
    final w = StallWatch()..check(at(0), waiting: true, lastBytes: at(-300));
    expect(w.check(at(10), waiting: true, lastBytes: at(-300)), isFalse);
  });

  test('keep waiting: a full wait before it’s offered again', () {
    final w = StallWatch()..check(at(0), waiting: true);
    expect(w.check(at(30), waiting: true), isTrue);
    w.reset();
    expect(w.check(at(31), waiting: true), isFalse);
    expect(w.check(at(55), waiting: true), isFalse);
    expect(w.check(at(56), waiting: true), isTrue);
  });

  test('a file that ends in the middle was cut short, not watched', () {
    const length = Duration(minutes: 45);
    bool cut(int min) => StallWatch.cutShort(Duration(minutes: min), length);
    expect(cut(12), isTrue);
    expect(cut(40), isTrue);
    expect(cut(41), isFalse); // the credits
    expect(cut(45), isFalse);
    // A clip has no room to be cut short in.
    expect(
      StallWatch.cutShort(Duration.zero, const Duration(seconds: 50)),
      isFalse,
    );
  });

  testWidgets('the offer says what happened and tries another', (tester) async {
    var tried = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Center(child: StalledOffer(onTryAnother: () => tried++)),
      ),
    );
    expect(find.text('This version stopped arriving'), findsOneWidget);
    await tester.tap(find.text('Try another version'));
    expect(tried, 1);
  });

  group('a video the player dropped', () {
    const here = Duration(minutes: 12);
    Dropped check(DropWatch w, {bool empty = true, Duration at = here}) =>
        w.check(empty: empty, at: at);

    test('is opened again, not at the first empty second', () {
      final w = DropWatch();
      expect(check(w), Dropped.no);
      expect(check(w), Dropped.reopen);
    });

    test('empty between two files is nothing', () {
      final w = DropWatch();
      for (var i = 0; i < 5; i++) {
        expect(check(w), Dropped.no);
        expect(check(w, empty: false), Dropped.no);
      }
    });

    test('that never plays on is given up after two tries', () {
      final w = DropWatch();
      final said = [for (var i = 0; i < 6; i++) check(w)];
      expect(said.where((d) => d == Dropped.reopen), hasLength(2));
      expect(said.last, Dropped.giveUp);
    });

    test('that played on has all its tries again', () {
      final w = DropWatch();
      for (var i = 0; i < 4; i++) {
        check(w);
      }
      // Open, but not past where it was: still the same trouble.
      check(w, empty: false);
      check(w, empty: false, at: here + const Duration(seconds: 4));
      check(w);
      expect(check(w), Dropped.reopen);
    });

    test('another video starts afresh', () {
      final w = DropWatch();
      for (var i = 0; i < 4; i++) {
        check(w);
      }
      w.reset();
      check(w);
      expect(check(w), Dropped.reopen);
    });
  });
}
