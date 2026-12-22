/// Notices a stream that died after it started: the player waits for data
/// and nothing arrives any more (the people sharing it left, a debrid link
/// expired).
final class StallWatch {
  /// Nothing arrived for this long while waiting.
  static const quiet = Duration(seconds: 25);

  /// Waiting this long is dead too, even while a trickle still arrives.
  static const longest = Duration(seconds: 90);

  DateTime? _since;

  /// Whether the stream looks dead at [now]. [waiting]: the player wants to
  /// play and has no data. [lastBytes]: when data last arrived, for sources
  /// that say so (torrents).
  bool check(DateTime now, {required bool waiting, DateTime? lastBytes}) {
    if (!waiting) {
      _since = null;
      return false;
    }
    final since = _since ??= now;
    final heard = lastBytes != null && lastBytes.isAfter(since)
        ? lastBytes
        : since;
    return now.difference(heard) >= quiet || now.difference(since) >= longest;
  }

  /// Starts counting again (the viewer chose to keep waiting, or another
  /// version is starting).
  void reset() => _since = null;

  /// Whether a file that ended at [position] of [length] was cut short: a
  /// link that dies ends the file early, which isn't having watched it.
  static bool cutShort(Duration position, Duration length) =>
      position < length * 0.9 && length - position > const Duration(minutes: 1);
}
