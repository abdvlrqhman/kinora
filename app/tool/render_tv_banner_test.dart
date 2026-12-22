// Renders the Android TV launcher banner (320 × 180 at xhdpi).
// Run: flutter test tool/render_tv_banner_test.dart
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kinora/ui/widgets/brand.dart';

import '../test/goldens/golden_helper.dart';

void main() {
  setUpAll(loadAppFonts);
  testWidgets('render the TV banner', (tester) async {
    tester.view
      ..physicalSize = const Size(320, 180)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final key = GlobalKey();
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: RepaintBoundary(
          key: key,
          child: const ColoredBox(
            color: Color(0xFF0A0A09),
            child: Center(child: KinoraWordmark(capHeight: 34)),
          ),
        ),
      ),
    );
    await tester.runAsync(() async {
      final image =
          await (key.currentContext!.findRenderObject()!
                  as RenderRepaintBoundary)
              .toImage();
      final png = await image.toByteData(format: ui.ImageByteFormat.png);
      await File('android/app/src/main/res/drawable-xhdpi/tv_banner.png')
          .writeAsBytes(png!.buffer.asUint8List());
    });
  });
}
