import 'package:flutter/material.dart';

import '../../../ui/glass.dart';
import '../../../ui/tokens.dart';

/// Over the video when its stream stopped arriving: another version, from
/// the same moment.
class StalledOffer extends StatelessWidget {
  const StalledOffer({super.key, required this.onTryAnother});

  final VoidCallback onTryAnother;

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.end,
    children: [
      Semantics(
        liveRegion: true,
        child: Glass(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          child: Text('This version stopped arriving', style: KType.label),
        ),
      ),
      const SizedBox(height: KSpace.x2),
      GlassButton(
        label: 'Try another version',
        icon: Icons.swap_horiz_rounded,
        semanticLabel: 'Try another version from here',
        prominent: true,
        onPressed: onTryAnother,
      ),
    ],
  );
}
