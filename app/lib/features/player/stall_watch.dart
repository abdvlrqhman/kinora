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

/// What to do about a video the player let go of.
enum Dropped { no, reopen, giveUp }

/// Notices when the player drops a video that was playing (Android can
/// refuse it a surface to draw on): it holds no file any more, says nothing,
/// and the picture just stays frozen.
final class DropWatch {
  /// Reopened this often without playing on, it won't work.
  static const tries = 2;

  int _empty = 0;
  int _reopened = 0;
  Duration? _from;

  /// Asked every second while a video should be open. [empty]: the player
  /// holds no file. (Twice in a row: it's also empty for a moment between
  /// two files.) [at]: where the video was.
  Dropped check({required bool empty, required Duration at}) {
    if (!empty) {
      _empty = 0;
      // Playing on again: a later drop gets its own tries.
      if (_from case final from? when at > from + const Duration(seconds: 3)) {
        _from = null;
        _reopened = 0;
      }
      return Dropped.no;
    }
    if (++_empty < 2) return Dropped.no;
    _empty = 0;
    if (_reopened >= tries) return Dropped.giveUp;
    _reopened++;
    _from = at;
    return Dropped.reopen;
  }

  /// Another video starts.
  void reset() {
    _empty = 0;
    _reopened = 0;
    _from = null;
  }
}
