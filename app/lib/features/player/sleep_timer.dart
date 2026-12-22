import 'dart:async';

/// Stops playback after a while, or when the video ends.
final class SleepTimer {
  SleepTimer({required this.onSleep});

  /// Time is up: pause.
  final void Function() onSleep;

  /// When it pauses; null when off, or set to the video's end.
  DateTime? at;

  /// Pauses when this video ends (nothing plays next).
  bool atEnd = false;
  Timer? _timer;

  bool get on => at != null || atEnd;

  void after(Duration d) {
    off();
    at = DateTime.now().add(d);
    _timer = Timer(d, _sleep);
  }

  void atVideoEnd() {
    off();
    atEnd = true;
  }

  void off() {
    _timer?.cancel();
    at = null;
    atEnd = false;
  }

  /// The video ended: true when that's when to sleep.
  bool videoEnded() {
    if (!atEnd) return false;
    _sleep();
    return true;
  }

  void _sleep() {
    off();
    onSleep();
  }

  /// "24 min" left, "End" for the video's end; null when off.
  String? left(DateTime now) => switch (at) {
    final t? =>
      '${(t.difference(now).inSeconds / 60).ceil().clamp(1, 999)} min',
    null => atEnd ? 'End' : null,
  };
}
