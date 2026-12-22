import 'package:fake_async/fake_async.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kinora/features/player/sleep_timer.dart';
import 'package:kinora/features/player/widgets/panels.dart';

void main() {
  test('pauses when time is up, once', () {
    fakeAsync((async) {
      var slept = 0;
      final t = SleepTimer(onSleep: () => slept++)
        ..after(const Duration(minutes: 30));
      async.elapse(const Duration(minutes: 29, seconds: 59));
      expect((slept, t.on), (0, true));
      async.elapse(const Duration(seconds: 1));
      expect((slept, t.on), (1, false));
      async.elapse(const Duration(hours: 2));
      expect(slept, 1);
    });
  });

  test('a new choice replaces the last, Off stops it', () {
    fakeAsync((async) {
      var slept = 0;
      final t = SleepTimer(onSleep: () => slept++)
        ..after(const Duration(minutes: 15))
        ..after(const Duration(minutes: 60));
      async.elapse(const Duration(minutes: 20));
      expect(slept, 0);
      t.off();
      async.elapse(const Duration(hours: 2));
      expect((slept, t.on), (0, false));
    });
  });

  test('at the end: only when chosen, and only for that video', () {
    var slept = 0;
    final t = SleepTimer(onSleep: () => slept++);
    expect(t.videoEnded(), isFalse);
    // A timer with time left lets the next episode start.
    t.after(const Duration(hours: 1));
    expect(t.videoEnded(), isFalse);
    t.atVideoEnd();
    expect(t.videoEnded(), isTrue);
    expect(t.videoEnded(), isFalse);
    expect(slept, 1);
  });

  test('time left rounds up, never "0 min"', () {
    fakeAsync((async) {
      final t = SleepTimer(onSleep: () {});
      final now = DateTime.now();
      expect(t.left(now), isNull);
      t.after(const Duration(minutes: 30));
      expect(t.left(now), '30 min');
      expect(
        t.left(now.add(const Duration(minutes: 29, seconds: 30))),
        '1 min',
      );
      expect(t.left(now.add(const Duration(minutes: 31))), '1 min');
      t.atVideoEnd();
      expect(t.left(now), 'End');
      t.off();
    });
  });

  testWidgets('the panel sets it and closes', (tester) async {
    final t = SleepTimer(onSleep: () {});
    addTearDown(t.off);
    var closed = 0;
    Future<void> pump() => tester.pumpWidget(
      MaterialApp(
        home: SleepPanel(
          timer: t,
          episode: true,
          onChange: (change) => change(t),
          onClose: () => closed++,
        ),
      ),
    );
    await pump();
    await tester.tap(find.text('30 minutes'));
    expect((t.at != null, closed), (true, 1));
    await pump();
    expect(find.text('Pauses in 30 min.'), findsOneWidget);
    await tester.tap(find.text('When this episode ends'));
    expect((t.at, t.atEnd, closed), (null, true, 2));
    await pump();
    await tester.tap(find.text('Off'));
    expect((t.on, closed), (false, 3));
  });
}
