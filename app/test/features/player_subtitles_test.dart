import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kinora/core/settings.dart';
import 'package:kinora/features/player/widgets/subtitle_overlay.dart';

void main() {
  Future<Map<String, TextDirection>> directions(
    WidgetTester tester,
    List<String> lines, {
    bool rtl = false,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Center(
          child: SubtitleLines(
            lines: lines,
            style: const SubtitleStyle(),
            fontSize: 20,
            rtl: rtl,
          ),
        ),
      ),
    );
    return {
      for (final t in tester.widgetList<Text>(find.byType(Text)))
        t.data!: t.textDirection!,
    };
  }

  testWidgets('each subtitle line reads its own way', (tester) async {
    expect(await directions(tester, ['Okabe هنا!', 'Hello there.', '1975!']), {
      'Okabe هنا!': TextDirection.rtl,
      'Hello there.': TextDirection.ltr,
      '1975!': TextDirection.ltr,
    });
    // An Arabic subtitle: a line of numbers too.
    final arabic = await directions(tester, ['1975!'], rtl: true);
    expect(arabic['1975!'], TextDirection.rtl);
  });
}
