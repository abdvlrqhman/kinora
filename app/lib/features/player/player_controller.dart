import 'dart:async';
import 'dart:math' as math;
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:audio_session/audio_session.dart';
import 'package:drift/drift.dart' show BooleanExpressionOperators;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:stremio/stremio.dart';

import '../../app/providers.dart';
import '../../core/lang.dart';
import '../../core/log.dart';
import '../../core/settings.dart';
import '../../data/repositories.dart';
import '../../services/engine_service.dart';
import '../../services/library.dart';
import '../../services/play_request.dart';
import '../../services/pip.dart';
import '../../services/playback.dart';
import '../../services/cast_service.dart';
import '../../services/downloads.dart';
import '../../services/resolver.dart';
import '../../services/sources.dart';
import '../../ui/widgets/media.dart' show runtimeMinutes;
import '../../services/skip_times.dart';
import '../../services/subtitle_option.dart';
import '../../services/subtitles_service.dart';
import 'sleep_timer.dart';
import 'stall_watch.dart';

/// What the failure screen should offer.
enum FailureAction {
  /// Try another version (or again).
  versions,

  /// No stream source is installed: open Settings › Sources.
  addSource,

  /// A pasted link: only trying again makes sense.
  retry,
}

/// Where the external subtitle search stands, for the subtitles panel.
enum SubtitleSearch { searching, done }

/// Which setting fixes "no subtitles" (shown as a button with the note).
enum SubtitleFix { none, languages, sites }

enum PlayerPhase { preparing, playing, failed }

/// Drives one playback session (and the episodes after it).
class PlayerController extends ChangeNotifier {
  PlayerController(this._ref, PlayRequest request) : _request = request {
    debugLast = this;
    player = Player(
      configuration: const PlayerConfiguration(
        title: 'Kinora',
        bufferSize: 64 * 1024 * 1024,
        logLevel: MPVLogLevel.warn,
      ),
    );
    video = VideoController(
      player,
      configuration: VideoControllerConfiguration(vo: debugVideoOutput),
    );
    _subs = [
      player.stream.error.listen(_onPlayerError),
      player.stream.duration.listen((d) {
        if (d > Duration.zero) {
          _started = true;
          _loadSkipTimes(d);
        }
      }),
      player.stream.tracks.listen((_) => _onTracks()),
      player.stream.completed.listen((done) {
        if (done) unawaited(_onCompleted());
      }),
      player.stream.playing.listen((playing) {
        if (playing) asleep = false; // the viewer is back
        notifyListeners();
      }),
      player.stream.position.listen(_onPosition),
    ];
    _castSub = _ref.listen(castServiceProvider, (_, _) {});
    // Languages or subtitle sites changed (in the player's panel or
    // anywhere else): look again once the changes settle.
    _subtitleSettingsSub = _ref.listen(
      settingsProvider.select(
        (s) =>
            '${s.subtitleLanguages.join(',')}|'
            '${s.enabledSubtitleProviders.join(',')}',
      ),
      (_, _) {
        _subtitleSearchAgain?.cancel();
        _subtitleSearchAgain = Timer(
          const Duration(milliseconds: 900),
          () => unawaited(searchSubtitlesAgain()),
        );
      },
    );
    _ref.read(castServiceProvider).addListener(_onCast);
    _pipSub = Pip.instance.changes.listen(_onPip);
    _lifecycle = AppLifecycleListener(onHide: _onHide);
    unawaited(_configureAudioSession());
  }

  // ------------------------------------------------- platform & lifecycle --

  bool _started = false;
  bool _inPip = false;
  bool _wasCasting = false;
  Timer? _startWatchdog;

  /// An error while starting: the start fails if nothing plays soon.
  Timer? _errorGrace;
  StreamSubscription<bool>? _pipSub;
  StreamSubscription<AudioInterruptionEvent>? _interruptSub;
  StreamSubscription<void>? _noisySub;
  ProviderSubscription<CastService>? _castSub;
  late final AppLifecycleListener _lifecycle;
  bool _resumeAfterInterruption = false;

  /// Plays like a movie: takes audio focus, pauses for calls and when
  /// headphones are unplugged, resumes after a short interruption.
  Future<void> _configureAudioSession() async {
    try {
      final session = await AudioSession.instance;
      await session.configure(
        const AudioSessionConfiguration(
          avAudioSessionCategory: AVAudioSessionCategory.playback,
          avAudioSessionMode: AVAudioSessionMode.moviePlayback,
          androidAudioAttributes: AndroidAudioAttributes(
            contentType: AndroidAudioContentType.movie,
            usage: AndroidAudioUsage.media,
          ),
          androidAudioFocusGainType: AndroidAudioFocusGainType.gain,
        ),
      );
      await session.setActive(true);
      _interruptSub = session.interruptionEventStream.listen((e) {
        if (e.begin) {
          if (e.type != AudioInterruptionType.duck && player.state.playing) {
            _resumeAfterInterruption = true;
            unawaited(player.pause());
          }
        } else if (_resumeAfterInterruption &&
            e.type == AudioInterruptionType.pause) {
          _resumeAfterInterruption = false;
          if (!_ref.read(castServiceProvider).isCasting) {
            unawaited(player.play());
          }
        }
      });
      _noisySub = session.becomingNoisyEventStream.listen(
        (_) => unawaited(player.pause()),
      );
    } on Object catch (e) {
      Log.d('player', 'audio session: $e');
    }
  }

  bool get _visible =>
      _inPip ||
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;

  /// Backgrounded or locked: pause, unless floating (PiP) or on the TV.
  void _onHide() {
    if (_inPip || _ref.read(castServiceProvider).isCasting) return;
    if (player.state.playing) unawaited(player.pause());
    unawaited(_saveProgress());
  }

  void _onPip(bool inPip) {
    final wasInPip = _inPip;
    _inPip = inPip;
    // Closing the floating window stops the activity: stop the sound too.
    if (wasInPip &&
        !inPip &&
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      unawaited(player.pause());
    }
  }

  /// When a cast ends (stopped, standby, finished), the phone takes over at
  /// the TV's position so progress isn't overwritten with an older one.
  void _onCast() {
    final cast = _ref.read(castServiceProvider);
    final casting = cast.isCasting;
    // The TV plays it: the phone never plays along, whatever resumed it.
    if (casting && player.state.playing) unawaited(player.pause());
    if (_wasCasting && !casting && cast.position > Duration.zero) {
      unawaited(() async {
        await player.seek(cast.position);
        await _saveProgress(at: cast.position, length: cast.duration);
      }());
    }
    _wasCasting = casting;
  }

  /// An error before the first frame means this version won't start: try
  /// the next one (resolved releases) or say so.
  void _onPlayerError(String e) {
    Log.w('player', e);
    // A subtitle file the player couldn't read: the next best one instead
    // (never a reason to give up on the video).
    if (e.startsWith('Can not open external file')) {
      final id = _loaded.entries
          .where((l) => e.contains(l.value))
          .firstOrNull
          ?.key;
      final option = subtitles.where((s) => s.id == id).firstOrNull;
      if (option != null) {
        _loaded.remove(option.id);
        if (activeSubtitleId == option.id) {
          unawaited(_subtitleFailed(option, remember: false));
        }
      }
      return;
    }
    if (phase != PlayerPhase.playing || _started) return;
    // Some errors don't stop playback (no hardware decoder, no audio
    // device: a VM or Remote Desktop): give the file a moment to play.
    final gen = _generation;
    _errorGrace?.cancel();
    _errorGrace = Timer(errorGrace, () {
      if (gen == _generation && !_disposed) unawaited(_failStart());
    });
  }

  /// How long a start that reported an error has to show it plays.
  @visibleForTesting
  static Duration errorGrace = const Duration(seconds: 4);

  Future<void> _failStart() async {
    if (_started || phase != PlayerPhase.playing) return;
    _startWatchdog?.cancel();
    _errorGrace?.cancel();
    final src = source;
    final req = _request;
    final failedId = src?.release?.candidateId;
    final playback = _ref.read(playbackServiceProvider);
    if (failedId != null) playback.failedCandidates.add(failedId);
    // A torrent without a version is an unfinished download's own.
    final fromDownload =
        src?.kind == PlaybackKind.torrent &&
        src?.release == null &&
        !_isLink(req.videoId);
    if (fromDownload) playback.failedDownloadTorrents.add(req.videoId);
    await _releaseSource();
    if ((failedId != null || fromDownload) &&
        req.candidateId == null &&
        !_isLink(req.videoId)) {
      await _load(
        req.copyWith(clearCandidate: true),
        note:
            'That version was too slow to start, so Kinora is trying '
            'another one.',
      );
      return;
    }
    phase = PlayerPhase.failed;
    error = _isLink(req.videoId)
        ? 'This link didn’t open. Check it, then try again.'
        : 'This version didn’t start. Choose another version or try again.';
    failureAction = _isLink(req.videoId)
        ? FailureAction.retry
        : FailureAction.versions;
    notifyListeners();
  }

  /// mpv's video output, when a test needs another: Android's emulator
  /// refuses every surface mpv asks for (EGL_BAD_ATTRIBUTE), and the video
  /// is then dropped.
  @visibleForTesting
  static String? debugVideoOutput;

  /// The most recent controller, for integration tests.
  @visibleForTesting
  static PlayerController? debugLast;

  /// The app's container (outlives the screen, so cleanup after the
  /// screen closes still works).
  final ProviderContainer _ref;
  late final Player player;
  late final VideoController video;
  late final List<StreamSubscription<Object?>> _subs;

  PlayRequest _request;
  PlayRequest get request => _request;

  PlayerPhase phase = PlayerPhase.preparing;
  String status = 'Finding the best version';
  String? error;
  FailureAction failureAction = FailureAction.versions;

  /// External subtitle search state and, when nothing came, why.
  SubtitleSearch subtitleSearch = SubtitleSearch.searching;
  String? subtitleNote;
  SubtitleFix subtitleFix = SubtitleFix.none;
  PlaybackSource? source;

  /// What the file really holds, once the player has opened it: what a TV
  /// must decode (a file name often doesn't say).
  MediaFacts? facts;

  /// The version being started (shown while preparing).
  ResolvedRelease? starting;
  MetaDetail? meta;

  /// Embedded + external subtitles, grouped by language in the UI.
  List<SubtitleOption> subtitles = const [];
  String? activeSubtitleId;
  Duration subtitleDelay = Duration.zero;
  bool nightMode = false;
  double rate = 1;

  /// Chapter markers (title, start) read from the file.
  List<({String title, Duration start})> chapters = const [];

  /// Whether Up Next may start the next episode by itself.
  bool get autoplayNext => _settings.autoplayNext && !sleep.atEnd;

  /// Pauses later, for falling asleep to; kept across episodes.
  late final sleep = SleepTimer(onSleep: _fallAsleep);

  /// The sleep timer paused it: the screen may turn off.
  bool asleep = false;

  void _fallAsleep() {
    Log.i('player', 'sleep timer: paused');
    asleep = true;
    notice = 'Sleep timer: paused';
    final cast = _ref.read(castServiceProvider);
    if (cast.phase == CastPhase.playing) unawaited(cast.togglePlay());
    unawaited(player.pause());
    unawaited(_saveProgress());
    notifyListeners();
  }

  void setSleep(void Function(SleepTimer) change) {
    change(sleep);
    notifyListeners();
  }

  /// Up Next is offered near the end of an episode.
  bool upNextDismissed = false;
  PlayRequest? nextEpisode;
  PlayRequest? previousEpisode;

  Timer? _saveTimer;
  Timer? _statusTimer;
  Timer? _stallTimer;
  final _stall = StallWatch();
  final _drop = DropWatch();
  String? _dropVideo;

  /// The stream died mid-way: another version is offered.
  bool stalled = false;
  bool _tracksApplied = false;
  bool _disposed = false;
  bool _prefetchedNext = false;
  bool _watchedHandled = false;

  /// A watched download to delete when the viewer leaves it (setting).
  String? _watchedLocalFile;
  double? _bandwidth;
  int _generation = 0;
  Completer<void>? _cancelPrepare;

  AppSettings get _settings => _ref.read(settingsProvider);

  // ------------------------------------------------------------ lifecycle --

  Future<void> start() => _load(_request);

  /// Why this start is happening, when Kinora chose it (a version that
  /// was too slow gave way). Shown while preparing.
  String? prepareNote;

  /// Last time new bytes arrived for the starting stream.
  DateTime _progressAt = DateTime.now();
  int _bytesSeen = -1;

  /// Where the last start is, for a test whose start hangs.
  @visibleForTesting
  String get debugStage =>
      '$_stage (load $_generation${_disposed ? ', disposed' : ''})';
  String _stage = 'new';

  Future<void> _load(PlayRequest req, {String? note}) async {
    prepareNote = note;
    final gen = ++_generation;
    _stage = 'finding a saved file';
    _cancelPrepare?.complete();
    _cancelPrepare = Completer<void>();
    if (req.localFile == null) {
      final local = await completedDownloadFile(
        _ref.read(databaseProvider),
        req.videoId,
      );
      if (local != null) req = req.copyWith(localFile: local);
    }
    if (gen != _generation || _disposed) return;
    _stage = 'configuring';
    _request = req;
    phase = PlayerPhase.preparing;
    status = req.localFile != null ? 'Opening' : 'Finding the best version';
    starting = null;
    subtitleSearch = SubtitleSearch.searching;
    subtitleNote = null;
    error = null;
    _tracksApplied = false;
    _started = false;
    _startWatchdog?.cancel();
    _errorGrace?.cancel();
    _pending = null;
    _broken.clear();
    _stallTimer?.cancel();
    _stall.reset();
    if (_dropVideo != req.videoId) _drop.reset();
    _dropVideo = req.videoId;
    stalled = false;
    chapters = const [];
    skipTimes = noSkipTimes;
    _skipped.clear();
    _hiddenSkips.clear();
    autoSkipped = null;
    upNextDismissed = false;
    _prefetchedNext = false;
    _watchedHandled = false;
    subtitles = const [];
    activeSubtitleId = null;
    notifyListeners();
    unawaited(_loadMeta());
    await _configureMpv();
    _stage = 'preparing';
    try {
      final runtime = _runtimeMinutes();
      final src = await _ref
          .read(playbackServiceProvider)
          .prepare(
            req,
            skip: _ref.read(playbackServiceProvider).failedCandidates,
            runtimeMinutes: runtime,
            cancel: _cancelPrepare!.future,
            onStatus: (s) {
              if (gen != _generation) return;
              status = switch (s) {
                Resolving() => 'Finding the best version',
                FindingPeers(:final peers, :final seeds) =>
                  peers == 0
                      ? 'Looking for people sharing it'
                      : 'Connecting to $peers people ($seeds with the full file)',
                TryingNext() => 'Trying another version',
                Starting(:final release) => () {
                  starting = release;
                  return status;
                }(),
              };
              notifyListeners();
            },
          );
      if (gen != _generation || _disposed) {
        await _dropSource(src, keepIfComplete: false);
        return;
      }
      source = src;
      _stage = 'reading where you stopped';
      final start = req.startAt ?? await _savedPosition(req.videoId);
      _stage = 'opening in the player';
      status = 'Buffering';
      notifyListeners();
      await player.open(
        Media(src.uri.toString(), httpHeaders: src.headers, start: start),
        play: !asleep, // (time was up while it was being prepared)
      );
      _stage = 'opened';
      if (gen != _generation || _disposed) return;
      _stage = 'playing';
      phase = PlayerPhase.playing;
      // A slow version that is still arriving gets its chance (a big first
      // piece can take a minute); one that stalls, or takes minutes, gives
      // way to the next.
      final began = DateTime.now();
      _progressAt = began;
      _bytesSeen = -1;
      // Only torrents report bytes arriving; links and files keep a plain
      // 75 s limit.
      final measured = src.kind == PlaybackKind.torrent;
      _startWatchdog = Timer.periodic(const Duration(seconds: 5), (t) {
        if (gen != _generation || _started) return t.cancel();
        final now = DateTime.now();
        final stalled = measured
            ? now.difference(_progressAt) > const Duration(seconds: 60)
            : now.difference(began) > const Duration(seconds: 75);
        if (stalled || now.difference(began) > const Duration(minutes: 4)) {
          t.cancel();
          unawaited(_failStart());
        }
      });
      _startTimers();
      notifyListeners();
      unawaited(_loadExternalSubtitles(gen));
      unawaited(_castToTargetIfChosen(gen));
    } on PlaybackException catch (e) {
      if (gen != _generation) return;
      phase = PlayerPhase.failed;
      error = e.message;
      failureAction = e.noStreamSource
          ? FailureAction.addSource
          : (_isLink(req.videoId)
                ? FailureAction.retry
                : FailureAction.versions);
      notifyListeners();
    } on Object catch (e, st) {
      Log.e('player', 'prepare failed', e, st);
      if (gen != _generation) return;
      phase = PlayerPhase.failed;
      error = 'Playback couldn’t start. Choose another version or try again.';
      notifyListeners();
    }
  }

  Future<void> _configureMpv() async {
    final p = player.platform;
    if (p is! NativePlayer) return;
    final s = _settings;
    Future<void> set(String k, String v) async {
      try {
        await p.setProperty(k, v);
      } on Object catch (e) {
        Log.d('player', 'mpv $k: $e');
      }
    }

    await set('cache', 'yes');
    await set('cache-secs', '120');
    await set('demuxer-max-bytes', '${150 << 20}');
    await set('demuxer-max-back-bytes', '${48 << 20}');
    // Two minutes read ahead (within the 150 MB cap): the engine keeps the
    // next three minutes after that downloading in order.
    await set('demuxer-readahead-secs', '120');
    await set('network-timeout', '120');
    await set(
      'stream-lavf-o',
      'reconnect=1,reconnect_on_network_error=1,reconnect_delay_max=10',
    );
    await set('volume-max', '200');
    final audio = [
      for (final l in s.audioLanguages)
        if (l != 'original') ...mpvLangCodes(l),
    ];
    if (audio.isNotEmpty) await set('alang', audio.join(','));
    await set('sid', 'no'); // subtitles are chosen by Kinora, not mpv
  }

  int? _runtimeMinutes() => runtimeMinutes(meta?.runtime);

  Future<void> _loadMeta() async {
    if (_request.videoId.startsWith('magnet:') ||
        _request.videoId.startsWith('http'))
      return;
    try {
      meta = await _ref.read(
        metaProvider((type: _request.type, id: _request.mediaId)).future,
      );
      _computeNeighbours();
      notifyListeners();
    } on Object catch (e) {
      Log.d('player', 'meta unavailable: $e');
      await _neighboursFromDownloads();
    }
  }

  /// A TV was chosen before pressing Play: start there.
  Future<void> _castToTargetIfChosen(int gen) async {
    final cast = _ref.read(castServiceProvider);
    final src = source;
    if (cast.target == null || src == null || cast.isCasting) return;
    // Give external subtitles a moment so the TV gets them too.
    await Future<void>.delayed(const Duration(seconds: 2));
    // (Switched to this phone meanwhile: stay here.)
    final tv = cast.target;
    if (gen != _generation || _disposed || tv == null || cast.isCasting) {
      return;
    }
    final sub = await subtitleForTv();
    await player.pause();
    final ok = await cast.cast(
      d: tv,
      source: src,
      request: _request,
      startAt: player.state.position,
      length: player.state.duration,
      subtitlePath: sub?.path,
      subtitleLanguage: sub?.language,
      facts: facts,
    );
    // The TV can't be reached: carry on here (it says why).
    if (!ok && !cast.isCasting && gen == _generation && !_disposed) {
      await player.play();
    }
  }

  /// Saved subtitles of a download (offline) plus provider results.
  Future<void> _loadExternalSubtitles(int gen) async {
    final req = _request;
    final saved = await savedDownloadSubtitles(
      _ref.read(databaseProvider),
      req.videoId,
    );
    if (gen != _generation || _disposed) return;
    if (saved.isNotEmpty) {
      addExternalSubtitles([
        for (final s in saved)
          SubtitleOption(
            id: 'saved:${s['path']}',
            language: normalizeLang(s['lang']),
            label: s['label'] ?? langName(s['lang']),
            uri: s['path'],
            detail: 'Saved with the download',
            fit: 0.95,
          ),
      ]);
    }
    if (_isLink(req.videoId)) {
      _subtitlesDone(
        saved.isEmpty
            ? 'Links don’t come with subtitles from your sites.'
            : null,
      );
      return;
    }
    final s = _settings;
    if (s.subtitleLanguages.isEmpty) {
      _subtitlesDone(
        'Choose your subtitle languages in Settings to find subtitles.',
        SubtitleFix.languages,
      );
      return;
    }
    try {
      final options = await _ref
          .read(playerSubtitlesProvider)
          .optionsFor(
            VideoRef(
              type: req.type,
              mediaId: req.mediaId,
              videoId: req.videoId,
              season: req.season,
              episode: req.episode,
            ),
            releaseName: source?.release?.releaseName ?? source?.fileName,
          );
      if (gen != _generation || _disposed) return;
      addExternalSubtitles(options);
      final langs = s.subtitleLanguages.map(langName).join(', ');
      final none = options.isEmpty && saved.isEmpty && !_embeddedInLangs();
      _subtitlesDone(
        !none
            ? null
            : s.enabledSubtitleProviders.isEmpty
            ? 'No subtitles in $langs from your sources. Turn on subtitle sites in Settings.'
            : 'No subtitles found in $langs for this video.',
        s.enabledSubtitleProviders.isEmpty
            ? SubtitleFix.sites
            : SubtitleFix.none,
      );
    } on Object catch (e) {
      Log.w('player', 'subtitles unavailable: $e');
      if (gen == _generation && !_disposed) {
        _subtitlesDone(
          'Subtitles couldn’t be searched. Check your connection.',
        );
      }
    }
  }

  ProviderSubscription<String>? _subtitleSettingsSub;
  Timer? _subtitleSearchAgain;

  /// Looks for subtitles again (sites or languages changed).
  Future<void> searchSubtitlesAgain() async {
    if (_disposed || phase != PlayerPhase.playing) return;
    subtitleSearch = SubtitleSearch.searching;
    subtitleNote = null;
    notifyListeners();
    await _loadExternalSubtitles(_generation);
  }

  bool _embeddedInLangs() => subtitles.any(
    (o) => o.track != null && _settings.subtitleLanguages.contains(o.language),
  );

  void _subtitlesDone(String? note, [SubtitleFix fix = SubtitleFix.none]) {
    subtitleSearch = SubtitleSearch.done;
    subtitleNote = note;
    subtitleFix = note == null ? SubtitleFix.none : fix;
    notifyListeners();
  }

  static bool _isLink(String id) =>
      id.startsWith('magnet:') || id.startsWith('http');

  Future<void> _loadChapters() async {
    final p = player.platform;
    if (p is! NativePlayer) return;
    try {
      final count =
          int.tryParse(await p.getProperty('chapter-list/count')) ?? 0;
      final out = <({String title, Duration start})>[];
      for (var i = 0; i < count && i < 200; i++) {
        final title = await p.getProperty('chapter-list/$i/title');
        final time =
            double.tryParse(await p.getProperty('chapter-list/$i/time')) ?? 0;
        out.add((
          title: title,
          start: Duration(milliseconds: (time * 1000).round()),
        ));
      }
      chapters = out;
      notifyListeners();
    } on Object catch (e) {
      Log.d('player', 'chapters: $e');
    }
  }

  static final _skippable = RegExp(
    r'\b(intro|opening|op|recap|previously|cold open)\b',
    caseSensitive: false,
  );
  static final _credits = RegExp(
    r'\b(credits|ending|ed|outro|end titles)\b',
    caseSensitive: false,
  );

  /// Online intro and credits times for this video (TheIntroDB, AniSkip).
  SkipTimes skipTimes = noSkipTimes;
  String? _skipFor;

  /// Stretches skipped (or undone) once: never jumped again.
  final _skipped = <Segment>{};

  /// The jump just made on its own, offered back with Undo for a moment.
  ({SegmentKind kind, Duration back})? autoSkipped;
  Timer? _autoSkippedHide;

  void _loadSkipTimes(Duration d) {
    final req = _request;
    if (_skipFor == req.videoId ||
        !_settings.skipIntros ||
        !_settings.skipLookup) {
      return;
    }
    _skipFor = req.videoId;
    unawaited(() async {
      final t = await _ref
          .read(skipTimesProvider)
          .lookUp(
            imdb: req.mediaId,
            season: req.season,
            episode: req.episode,
            duration: d,
          );
      if (_disposed || _request.videoId != req.videoId) return;
      skipTimes = t;
      if (t.segments.isNotEmpty) {
        Log.i(
          'player',
          'skip times from ${t.source}: ${t.segments.length}'
              '${t.sure ? '' : ' (button only: not sure it fits)'}',
        );
      }
      notifyListeners();
    }());
  }

  /// What can be skipped, and whether without asking: online times when
  /// there are some, else the chapters the video marks.
  ({List<Segment> segments, bool sure}) get _segments {
    if (skipTimes.segments.isNotEmpty) {
      return (segments: skipTimes.segments, sure: skipTimes.sure);
    }
    return (
      segments: [
        for (final (i, ch) in chapters.indexed)
          if (_skippable.hasMatch(ch.title) || _credits.hasMatch(ch.title))
            (
              kind: _credits.hasMatch(ch.title)
                  ? SegmentKind.credits
                  : RegExp(
                      'recap|previously',
                      caseSensitive: false,
                    ).hasMatch(ch.title)
                  ? SegmentKind.recap
                  : SegmentKind.intro,
              start: ch.start,
              end: i + 1 < chapters.length ? chapters[i + 1].start : null,
            ),
      ],
      sure: true,
    );
  }

  /// The stretch playing now that can be skipped, and where it ends.
  ({String label, Duration end})? get skippable {
    if (!_settings.skipIntros) return null;
    final d = player.state.duration;
    if (d == Duration.zero) return null;
    final s = skippableAt(_segments.segments, player.state.position, d);
    if (s == null || _hiddenSkips.contains(s.segment)) return null;
    return (label: skipLabel(s.segment.kind), end: s.to);
  }

  /// Stretches whose Skip button was swiped away: not offered again.
  final _hiddenSkips = <Segment>{};

  /// Swiped away: hides the Skip button for the stretch playing now (and
  /// the Undo after an automatic skip).
  void hideSkip() {
    final d = player.state.duration;
    final s = skippableAt(_segments.segments, player.state.position, d);
    if (s != null) _hiddenSkips.add(s.segment);
    autoSkipped = null;
    _autoSkippedHide?.cancel();
    notifyListeners();
  }

  Future<void> skip() async {
    final s = skippable;
    if (s != null) await player.seek(s.end);
  }

  /// Back to where the automatic skip jumped from.
  Future<void> undoSkip() async {
    final a = autoSkipped;
    if (a == null) return;
    autoSkipped = null;
    _autoSkippedHide?.cancel();
    notifyListeners();
    await player.seek(a.back);
  }

  void _autoSkip(Duration pos, Duration d) {
    if (!_settings.skipIntros || !_settings.autoSkip) return;
    final segs = _segments;
    if (!segs.sure) return;
    final s = skippableAt(segs.segments, pos, d);
    if (s == null || !_skipped.add(s.segment)) return;
    autoSkipped = (kind: s.segment.kind, back: pos);
    notice = switch (s.segment.kind) {
      SegmentKind.intro => 'Skipped the intro',
      SegmentKind.recap => 'Skipped the recap',
      SegmentKind.credits => 'Skipped the credits',
      SegmentKind.preview => 'Skipped the preview',
    };
    _autoSkippedHide?.cancel();
    _autoSkippedHide = Timer(const Duration(seconds: 6), () {
      autoSkipped = null;
      if (!_disposed) notifyListeners();
    });
    notifyListeners();
    unawaited(player.seek(s.to));
  }

  // ------------------------------------------------------------- episodes --

  /// Episodes in watching order (specials last).
  List<Episode> get episodes {
    final list = [
      ...?meta?.videos.where((v) => v.season != null && v.episode != null),
    ];
    list.sort((a, b) {
      final sa = a.season == 0 ? 1 << 20 : a.season!,
          sb = b.season == 0 ? 1 << 20 : b.season!;
      return sa != sb ? sa.compareTo(sb) : a.episode!.compareTo(b.episode!);
    });
    return list;
  }

  PlayRequest requestFor(Episode e) => _request
      .copyWith(
        videoId: e.id,
        season: e.season,
        episode: e.episode,
        episodeTitle: e.title,
        still: e.thumbnail,
        clearCandidate: true,
        clearLocal: true,
      )
      .withStart(null);

  void _computeNeighbours() {
    if (!_request.isEpisode) return;
    final list = episodes;
    final i = list.indexWhere((e) => e.id == _request.videoId);
    final now = DateTime.now();
    bool playable(Episode e) =>
        (e.season ?? 0) > 0 &&
        (e.released == null || !e.released!.isAfter(now));
    final after = i < 0
        ? const <Episode>[]
        : list.sublist(i + 1).where(playable);
    nextEpisode = after.isEmpty ? null : requestFor(after.first);
    final before = i <= 0
        ? const <Episode>[]
        : list.sublist(0, i).where(playable);
    previousEpisode = before.isEmpty ? null : requestFor(before.last);
  }

  /// Offline: neighbours from finished downloads of the same show.
  Future<void> _neighboursFromDownloads() async {
    if (!_request.isEpisode) return;
    final db = _ref.read(databaseProvider);
    final rows =
        await (db.select(db.downloads)..where(
              (t) =>
                  t.mediaId.equals(_request.mediaId) &
                  t.state.equals('completed'),
            ))
            .get();
    final eps =
        [
          for (final r in rows)
            if (r.season != null &&
                r.episode != null &&
                r.filePath != null &&
                File(r.filePath!).existsSync())
              r,
        ]..sort(
          (a, b) => a.season != b.season
              ? a.season!.compareTo(b.season!)
              : a.episode!.compareTo(b.episode!),
        );
    final i = eps.indexWhere((r) => r.videoId == _request.videoId);
    PlayRequest at(int j) => _request
        .copyWith(
          videoId: eps[j].videoId,
          season: eps[j].season,
          episode: eps[j].episode,
          episodeTitle: eps[j].episodeTitle,
          still: eps[j].still,
          localFile: eps[j].filePath,
          clearCandidate: true,
        )
        .withStart(null);
    nextEpisode = i >= 0 && i + 1 < eps.length ? at(i + 1) : null;
    previousEpisode = i > 0 ? at(i - 1) : null;
    notifyListeners();
  }

  /// Switches to another episode or version without leaving the player.
  Future<void> switchTo(PlayRequest next) async {
    // Moving on during the credits counts as having watched it (another
    // version of the same video isn't moving on).
    if (inCredits && next.videoId != _request.videoId) {
      await _saveProgress(
        at: player.state.duration,
        length: player.state.duration,
      );
    } else {
      await _saveProgress();
    }
    _releasePrefetch();
    await _releaseSource();
    await player.stop();
    await _load(next);
    _computeNeighbours();
  }

  /// The version playing died: the next best one, from the same moment.
  Future<void> tryAnotherVersion() async {
    final at = player.state.position;
    final playback = _ref.read(playbackServiceProvider);
    if (source?.release?.candidateId case final id?) {
      playback.failedCandidates.add(id);
    } else if (source?.kind == PlaybackKind.torrent) {
      // An unfinished download's own torrent.
      playback.failedDownloadTorrents.add(_request.videoId);
    }
    await switchTo(_request.copyWith(clearCandidate: true, startAt: at));
  }

  /// The viewer would rather wait: offered again if nothing comes.
  void keepWaiting() {
    _stall.reset();
    stalled = false;
    notifyListeners();
  }

  void _checkStall() {
    if (!_started || phase != PlayerPhase.playing) return;
    final dead = _stall.check(
      DateTime.now(),
      waiting:
          player.state.playing &&
          player.state.buffering &&
          !_ref.read(castServiceProvider).isCasting,
      lastBytes: source?.kind == PlaybackKind.torrent ? _progressAt : null,
    );
    if (dead == stalled) return;
    stalled = dead;
    if (dead) Log.w('player', 'the stream stopped arriving');
    notifyListeners();
  }

  /// Opens the video again, from the same moment, when the player dropped it.
  Future<void> _checkDropped() async {
    final p = player.platform;
    if (p is! NativePlayer || !_started || phase != PlayerPhase.playing) return;
    final gen = _generation;
    final bool empty;
    try {
      empty = await p.getProperty('idle-active') == 'yes';
    } on Object {
      return; // closing
    }
    if (_disposed || gen != _generation || source == null) return;
    // (Dropped before it showed anything: where it was to start.)
    final now = player.state.position;
    final at = now > Duration.zero ? now : _request.startAt ?? Duration.zero;
    switch (_drop.check(empty: empty, at: at)) {
      case Dropped.no:
        break;
      case Dropped.reopen:
        Log.w('player', 'the player dropped the video: opening it again');
        await switchTo(_request.copyWith(startAt: at));
      case Dropped.giveUp:
        Log.w('player', 'the player keeps dropping the video');
        _stallTimer?.cancel();
        phase = PlayerPhase.failed;
        error =
            'The video couldn’t be shown. Try again, or choose another '
            'version.';
        failureAction = FailureAction.versions;
        notifyListeners();
    }
  }

  Future<void> playNext() async {
    final n = nextEpisode;
    if (n != null) await switchTo(n);
  }

  Future<void> playPrevious() async {
    final p = previousEpisode;
    if (p != null) await switchTo(p);
  }

  /// True in the last stretch of an episode, when Up Next shows.
  bool get inCredits {
    final d = player.state.duration;
    if (d == Duration.zero || nextEpisode == null) return false;
    final pos = player.state.position;
    // Credits that run to the end (credits followed by more get skipped).
    final credits = _segments.segments
        .where((s) => s.kind == SegmentKind.credits)
        .lastOrNull;
    if (credits != null &&
        credits.start > d * 0.6 &&
        pos >= credits.start &&
        d - (credits.end ?? d) < const Duration(seconds: 15)) {
      return true;
    }
    final window = Duration(
      seconds: (d.inSeconds * 0.04).clamp(25, 90).toInt(),
    );
    return d - pos <= window;
  }

  void _onPosition(Duration pos) {
    final d = player.state.duration;
    if (d == Duration.zero) return;
    if (_started) _autoSkip(pos, d);
    if (!_prefetchedNext &&
        pos.inSeconds > d.inSeconds * 0.8 &&
        nextEpisode != null) {
      _prefetchedNext = true;
      unawaited(_prefetch(nextEpisode!));
      if (_settings.autoDownloadNext) {
        unawaited(_ref.read(downloadActionsProvider).download(nextEpisode!));
      }
    }
    if (!_watchedHandled &&
        pos.inMilliseconds >
            d.inMilliseconds * ProgressRepository.watchedFraction) {
      _watchedHandled = true;
      _watchedLocalFile = _request.localFile;
    }
  }

  /// Resolves the next episode and fetches its torrent metadata so Next
  /// starts in seconds.
  Future<void> _prefetch(PlayRequest next) async {
    try {
      final result = await _ref.read(
        resolveProvider(
          VideoRef(
            type: next.type,
            mediaId: next.mediaId,
            videoId: next.videoId,
            season: next.season,
            episode: next.episode,
            runtimeMinutes: _runtimeMinutes(),
          ),
        ).future,
      );
      final best = result.best?.stream;
      if (best?.infoHash == null || _disposed) return;
      final service = _ref.read(engineServiceProvider);
      final ih = service.add(
        infoHash: best!.infoHash!,
        name: best.filename,
        trackers: best.trackers.map((t) => t.toString()).toList(),
      );
      // Metadata and peers only: nothing downloads until Next is pressed.
      _releasePrefetch();
      _prefetched = (ih: ih, owner: 'prefetch:${next.videoId}');
      service.claim(ih, _prefetched!.owner, -1);
    } on Object catch (e) {
      Log.d('player', 'prefetch next failed: $e');
    }
  }

  ({String ih, String owner})? _prefetched;

  void _releasePrefetch() {
    final p = _prefetched;
    _prefetched = null;
    if (p == null) return;
    final service = _ref.read(engineServiceProvider);
    if (!service.release(p.ih, p.owner)) {
      Timer(
        const Duration(seconds: 30),
        () => service.removeIfUnclaimed(p.ih, deleteFiles: true),
      );
    }
  }

  Future<void> _onCompleted() async {
    await _saveProgress();
    if (source?.kind != PlaybackKind.local &&
        !_isLink(_request.videoId) &&
        StallWatch.cutShort(player.state.position, player.state.duration)) {
      Log.w('player', 'the stream ended early');
      _stallTimer?.cancel();
      stalled = true;
      notifyListeners();
      return;
    }
    if (sleep.videoEnded()) return;
    // Never move on to episodes nobody is looking at.
    if (nextEpisode != null && autoplayNext && !upNextDismissed && _visible) {
      await playNext();
    }
  }

  // --------------------------------------------------------------- tracks --

  /// A 10- or 12-bit picture format ("yuv420p10le", "p010"; not "nv12").
  @visibleForTesting
  static final tenBitPixels = RegExp(r'p01[026]|p1[026](le|be)?$');

  /// Reads the video and audio formats from mpv (its own codec names).
  Future<void> _readFacts() async {
    final p = player.platform;
    if (p is! NativePlayer) return;
    Future<String?> read(String name) async {
      try {
        final v = (await p.getProperty(name)).trim();
        return v.isEmpty ? null : v.toLowerCase();
      } on Object {
        return null;
      }
    }

    final video = await read('current-tracks/video/codec');
    // "Main 10", "High 10" (in the file), else the decoded picture's format
    // ("yuv420p10", "p010").
    final profile = await read('current-tracks/video/codec-profile');
    final pixels =
        await read('video-params/hw-pixelformat') ??
        await read('video-params/pixelformat');
    facts = (
      video: video,
      tenBit:
          (profile?.contains('10') ?? false) ||
          tenBitPixels.hasMatch(pixels ?? ''),
      audio: await read('current-tracks/audio/codec'),
    );
  }

  Future<void> _onTracks() async {
    unawaited(_readFacts());
    final tracks = player.state.tracks;
    final added = await _addedSubtitleTracks();
    final embedded = [
      for (final t in tracks.subtitle)
        if (t.id != 'auto' &&
            t.id != 'no' &&
            !t.uri &&
            !t.data &&
            !added.contains(t.id))
          SubtitleOption(
            id: 'emb:${t.id}',
            language: normalizeLang(t.language),
            label: _trackTitle(t.title, t.language),
            track: t,
            forced: (t.title ?? '').toLowerCase().contains('forced'),
            hearingImpaired: RegExp(
              r'\b(sdh|hi|cc)\b',
              caseSensitive: false,
            ).hasMatch(t.title ?? ''),
            detail: 'In the video file',
          ),
    ];
    final external = subtitles.where((s) => s.track == null);
    subtitles = [...embedded, ...external];
    await _readAudioNow();
    // Built-in tracks in your languages arrived after "none found".
    if (subtitleNote != null &&
        subtitleNote!.startsWith('No subtitles') &&
        _embeddedInLangs()) {
      subtitleNote = null;
      subtitleFix = SubtitleFix.none;
    }
    notifyListeners();
    bool real(String id) => id != 'auto' && id != 'no';
    final hasTracks =
        tracks.audio.any((a) => real(a.id)) ||
        tracks.video.any((v) => real(v.id));
    if (_tracksApplied || !hasTracks) return;
    _tracksApplied = true;
    unawaited(_loadChapters());
    await _applyRemembered();
  }

  /// mpv's ids of the subtitle tracks Kinora added from files (each pick
  /// or line-up adds one). media_kit lists them like the video's own, so
  /// without this every pick showed up again as "In the video file".
  Future<Set<String>> _addedSubtitleTracks() async {
    final p = player.platform;
    if (p is! NativePlayer) return const {};
    try {
      final count = int.tryParse(await p.getProperty('track-list/count')) ?? 0;
      return {
        for (var i = 0; i < count; i++)
          if (await p.getProperty('track-list/$i/type') == 'sub' &&
              await p.getProperty('track-list/$i/external') == 'yes')
            await p.getProperty('track-list/$i/id'),
      };
    } on Object {
      return const {};
    }
  }

  String _trackTitle(String? title, String? lang) {
    final name = langName(lang);
    final t = title?.trim();
    if (t == null || t.isEmpty || t.toLowerCase() == name.toLowerCase())
      return name;
    return '$name, $t';
  }

  /// Applies the episode's (or show's) remembered choice, else preferences.
  Future<void> _applyRemembered() async {
    final memory = _ref.read(trackMemoryProvider);
    final choice = await memory.resolve(
      mediaId: _request.mediaId,
      videoId: _request.videoId,
    );
    final s = _settings;
    final audios = player.state.tracks.audio
        .where((a) => a.id != 'auto' && a.id != 'no')
        .toList();

    AudioTrack? audio;
    if (choice?.audioTrackId != null) {
      audio = audios
          .where(
            (a) =>
                a.id == choice!.audioTrackId &&
                sameLang(a.language, choice.audioLanguage),
          )
          .firstOrNull;
    }
    audio ??= choice?.audioLanguage == null
        ? null
        : audios
              .where((a) => sameLang(a.language, choice!.audioLanguage))
              .firstOrNull;
    if (audio == null) {
      for (final l in s.audioLanguages) {
        if (l == 'original') break;
        audio = audios.where((a) => sameLang(a.language, l)).firstOrNull;
        if (audio != null) break;
      }
    }
    if (audio != null) await player.setAudioTrack(audio);

    final audioLang = normalizeLang(
      (audio ?? player.state.track.audio).language,
    );
    SubtitleOption? sub;
    if (choice != null && choice.subtitlesOff) {
      sub = null;
    } else if (choice?.subtitleLanguage != null) {
      sub = _bestSubtitle(
        choice!.subtitleLanguage!,
        variant: choice.subtitleVariant,
        id: choice.subtitleId,
      );
      // The exact remembered file may still be on its way (external
      // subtitles arrive after playback starts): wait for it even when a
      // fallback in the same language shows meanwhile.
      if (sub == null ||
          (choice.subtitleId != null && sub.id != choice.subtitleId)) {
        _pending = (
          lang: choice.subtitleLanguage!,
          variant: choice.subtitleVariant,
          id: choice.subtitleId,
        );
      }
    } else {
      sub = _subtitleFromPreferences(s, audioLang);
      final want = s.primaryLanguage;
      if (sub == null &&
          want != null &&
          s.subtitleMode != SubtitleMode.off &&
          !(s.subtitleMode == SubtitleMode.auto && sameLang(audioLang, want))) {
        _pending = (
          lang: want,
          variant: s.preferHearingImpaired ? 'sdh' : 'normal',
          id: null,
        );
      }
    }
    await _activate(sub, remember: false);
    // A delay fixes one file: only this episode's own memory restores it.
    final own = await memory.read(
      TrackMemoryRepository.videoKey(_request.videoId),
    );
    await setSubtitleDelay(
      Duration(milliseconds: own?.subtitleOffsetMs ?? 0),
      remember: false,
    );
  }

  SubtitleOption? _subtitleFromPreferences(AppSettings s, String? audioLang) {
    final primary = s.primaryLanguage;
    switch (s.subtitleMode) {
      case SubtitleMode.off:
        return null;
      case SubtitleMode.forcedOnly:
        return primary == null
            ? null
            : _bestSubtitle(primary, variant: 'forced', strictVariant: true);
      case SubtitleMode.auto:
        if (primary == null) return null;
        if (sameLang(audioLang, primary)) {
          return _bestSubtitle(primary, variant: 'forced', strictVariant: true);
        }
      case SubtitleMode.always:
    }
    for (final l in s.subtitleLanguages) {
      final pick = _bestSubtitle(
        l,
        variant: s.preferHearingImpaired ? 'sdh' : 'normal',
      );
      if (pick != null) return pick;
    }
    return null;
  }

  /// Best option in [lang]: exact id, then variant, embedded before
  /// external at equal fit, then highest fit.
  SubtitleOption? _bestSubtitle(
    String lang, {
    String? variant,
    String? id,
    bool strictVariant = false,
  }) {
    final inLang = subtitles
        .where((o) => sameLang(o.language, lang) && !_broken.contains(o.id))
        .toList();
    if (inLang.isEmpty) return null;
    if (id != null) {
      final exact = inLang.where((o) => o.id == id).firstOrNull;
      if (exact != null) return exact;
    }
    final wanted = variant ?? 'normal';
    final sameVariant = inLang.where((o) => o.variant == wanted).toList();
    if (strictVariant && sameVariant.isEmpty) return null;
    final pool = sameVariant.isNotEmpty
        ? sameVariant
        : inLang.where((o) => !o.forced).toList();
    if (pool.isEmpty) return null;
    pool.sort((a, b) {
      final fa = a.track != null ? 0.9 : (a.fit ?? 0.5),
          fb = b.track != null ? 0.9 : (b.fit ?? 0.5);
      return fb.compareTo(fa);
    });
    return pool.first;
  }

  /// A wanted subtitle language that wasn't available yet (external
  /// subtitles arrive after the video starts).
  ({String lang, String? variant, String? id})? _pending;

  /// Adds external subtitles (from providers) to the list, and turns on the
  /// remembered/preferred language if it just became available.
  void addExternalSubtitles(List<SubtitleOption> options) {
    final ids = {for (final s in subtitles) s.id};
    subtitles = [...subtitles, ...options.where((o) => ids.add(o.id))];
    notifyListeners();
    final want = _pending;
    if (want == null) return;
    final exact = want.id == null
        ? null
        : subtitles
              .where((o) => o.id == want.id && !_broken.contains(o.id))
              .firstOrNull;
    if (exact != null) {
      _pending = null;
      unawaited(_activate(exact, remember: false));
    } else if (activeSubtitleId == null) {
      final pick = _bestSubtitle(want.lang, variant: want.variant, id: want.id);
      if (pick != null && want.id == null) _pending = null;
      if (pick != null) unawaited(_activate(pick, remember: false));
    }
  }

  final _loaded = <String, String>{};

  /// A subtitle file loaded earlier, unless it's gone since (a cleared
  /// cache).
  String? _cached(String id) {
    final path = _loaded[id];
    return path != null && File(path).existsSync() ? path : null;
  }

  /// [option] couldn't be loaded: the next best one in its language.
  Future<void> _subtitleFailed(
    SubtitleOption option, {
    required bool remember,
  }) async {
    _broken.add(option.id);
    final lang = option.language;
    final next = lang == null
        ? null
        : _bestSubtitle(
            lang,
            variant: option.variant,
            strictVariant: option.forced,
          );
    if (next != null) {
      if (remember) {
        notice = 'That subtitle couldn’t be loaded. Showing the next best one.';
      }
      return _activate(next, remember: remember);
    }
    activeSubtitleId = null;
    notice = 'That subtitle couldn’t be loaded. Pick another one.';
    notifyListeners();
  }

  /// External subtitles that failed to load for this video: never picked
  /// automatically again (the viewer can still retry one from the list).
  final _broken = <String>{};

  /// A text subtitle file for the TV: the active external one, or the best
  /// external one in the active embedded track's language (TVs can't read
  /// subtitles inside the video stream we serve).
  Future<({String path, String? language})?> subtitleForTv() async {
    final active = subtitles.where((s) => s.id == activeSubtitleId).firstOrNull;
    if (active == null) return null;
    final option = active.track == null
        ? active
        : subtitles
              .where(
                (s) => s.track == null && sameLang(s.language, active.language),
              )
              .fold<SubtitleOption?>(
                null,
                (best, s) =>
                    best == null || (s.fit ?? 0) > (best.fit ?? 0) ? s : best,
              );
    if (option == null) return null;
    final fixed = option.id == activeSubtitleId ? _syncedFile : null;
    if (fixed != null && File(fixed).existsSync()) {
      return (path: fixed, language: option.language);
    }
    final path = option.uri ?? _cached(option.id) ?? await option.load?.call();
    if (path == null) return null;
    _loaded[option.id] = path;
    return (path: path, language: option.language);
  }

  /// A short message for the viewer (shown briefly by the screen).
  String? notice;

  Future<void> selectSubtitle(SubtitleOption? option) {
    _pending = null;
    return _activate(option, remember: true);
  }

  Future<void> _activate(
    SubtitleOption? option, {
    required bool remember,
  }) async {
    activeSubtitleId = option?.id;
    subtitleSync = null;
    _syncedFile = null;
    _delayBeforeLineUp = null;
    notifyListeners();
    if (option == null) {
      await player.setSubtitleTrack(SubtitleTrack.no());
    } else if (option.track != null) {
      await player.setSubtitleTrack(option.track!);
    } else {
      String? path;
      try {
        path = option.uri ?? _cached(option.id) ?? await option.load?.call();
      } on Object catch (e) {
        Log.w('subtitles', 'load failed: $e');
      }
      // Another subtitle was chosen while this one downloaded.
      if (activeSubtitleId != option.id) return;
      if (path == null) return _subtitleFailed(option, remember: remember);
      _loaded[option.id] = path;
      _broken.remove(option.id);
      final videoId = _request.videoId;
      final decided = await _subtitleFiles.storedSync(videoId, option.id);
      if (activeSubtitleId != option.id) return;
      if (decided?.sync case final sync?) {
        await _showSynced(option, path, sync);
      } else {
        await _showFile(option, path);
      }
      if (decided == null) unawaited(_autoLineUp(option, path, videoId));
    }
    if (remember) await _remember();
  }

  PlayerSubtitles get _subtitleFiles => _ref.read(playerSubtitlesProvider);

  Future<void> _showFile(SubtitleOption option, String path) =>
      player.setSubtitleTrack(
        SubtitleTrack.uri(path, title: option.label, language: option.language),
      );

  /// Shows [option] with its timing corrected by [sync] (the file as it
  /// is if the copy can't be written).
  Future<void> _showSynced(
    SubtitleOption option,
    String path,
    SubtitleSync sync,
  ) async {
    try {
      final fixed = await _subtitleFiles.corrected(path, sync);
      if (activeSubtitleId != option.id) return;
      subtitleSync = sync;
      _syncedFile = fixed;
      notifyListeners();
      await _showFile(option, fixed);
    } on Object catch (e) {
      Log.w('subtitles', 'line up failed: $e');
      await _showFile(option, path);
    }
  }

  /// The active subtitle lined up with another subtitle of this video
  /// (null: as it came).
  SubtitleSync? subtitleSync;
  String? _syncedFile;

  /// Looking for a subtitle to line the active one up with.
  bool liningUp = false;

  /// Lines [option] up on its own when it isn't made for this version and
  /// one that is can show where its lines go. Never over a delay the
  /// viewer set for this video, nor after an Undo.
  Future<void> _autoLineUp(
    SubtitleOption option,
    String path,
    String videoId,
  ) async {
    try {
      final refs = syncReferences(subtitles, option, auto: true, skip: _broken);
      if (refs.isEmpty || subtitleDelay != Duration.zero) return;
      final own = await _ref
          .read(trackMemoryProvider)
          .read(TrackMemoryRepository.videoKey(videoId));
      if ((own?.subtitleOffsetMs ?? 0) != 0) return;
      final found = await _lineUpWith(path, refs.first);
      if (found == null ||
          nearlyInSync(found) ||
          activeSubtitleId != option.id ||
          _request.videoId != videoId ||
          subtitleDelay != Duration.zero) {
        return;
      }
      await _subtitleFiles.saveSync(videoId, option.id, found);
      await _showSynced(option, path, found);
      if (subtitleSync == null) return;
      notice = 'Subtitles lined up with this video (undo in Subtitles)';
      notifyListeners();
    } on Object catch (e) {
      Log.d('subtitles', 'auto line up: $e');
    }
  }

  /// How the subtitle at [path] lines up with [reference], if it does.
  Future<SubtitleSync?> _lineUpWith(
    String path,
    SubtitleOption reference,
  ) async {
    final refPath =
        reference.uri ?? _cached(reference.id) ?? await reference.load?.call();
    if (refPath == null) return null;
    _loaded[reference.id] = refPath;
    return _subtitleFiles.lineUp(
      path,
      refPath,
      duration: player.state.duration,
      referenceName: reference.label,
    );
  }

  /// "Line up automatically": tries the best few other subtitles of this
  /// video until one shows where the active one's lines go.
  Future<void> lineUpSubtitles() async {
    final active = subtitles
        .where((s) => s.id == activeSubtitleId && s.track == null)
        .firstOrNull;
    final path = active == null ? null : active.uri ?? _cached(active.id);
    if (active == null || path == null || liningUp) return;
    liningUp = true;
    notifyListeners();
    var copies = false;
    try {
      for (final ref in syncReferences(
        subtitles,
        active,
        auto: false,
        skip: _broken,
      ).take(3)) {
        final SubtitleSync? found;
        try {
          found = await _lineUpWith(path, ref);
        } on Object catch (e) {
          Log.d('subtitles', 'line up with ${ref.id}: $e');
          continue;
        }
        if (found == null) continue;
        if (sameFile(found)) {
          copies = true;
          continue;
        }
        if (activeSubtitleId != active.id) return;
        // The viewer's own delay was a guess at the same thing (Undo
        // brings it back).
        _delayBeforeLineUp = subtitleDelay;
        await setSubtitleDelay(Duration.zero);
        final inSync = nearlyInSync(found);
        await _subtitleFiles.saveSync(
          _request.videoId,
          active.id,
          inSync ? null : found,
        );
        if (inSync) {
          subtitleSync = null;
          _syncedFile = null;
          await _showFile(active, path);
          notice = 'Already in sync with another subtitle for this video';
        } else {
          await _showSynced(active, path, found);
          notice = syncSummary(found);
        }
        return;
      }
      notice = copies
          ? 'It already matches the other subtitles for this video. '
                'Try “Line is spoken now”.'
          : 'No other subtitle for this video lines up with this one. '
                'Try “Line is spoken now”.';
    } finally {
      liningUp = false;
      notifyListeners();
    }
  }

  /// Back to the active subtitle's own timing, and kept that way.
  Future<void> undoLineUp() async {
    final active = subtitles
        .where((s) => s.id == activeSubtitleId && s.track == null)
        .firstOrNull;
    final path = active == null ? null : active.uri ?? _cached(active.id);
    if (active == null || path == null || subtitleSync == null) return;
    subtitleSync = null;
    _syncedFile = null;
    notice = 'Subtitles back to their own timing';
    notifyListeners();
    await _subtitleFiles.saveSync(_request.videoId, active.id, null);
    await _showFile(active, path);
    if (_delayBeforeLineUp case final before?) {
      _delayBeforeLineUp = null;
      await setSubtitleDelay(before);
    }
  }

  /// The delay set by hand before "Line up automatically" cleared it.
  Duration? _delayBeforeLineUp;

  Future<void> selectAudio(AudioTrack track) async {
    await player.setAudioTrack(track);
    await _readAudioNow();
    notifyListeners();
    await _remember();
  }

  /// The audio track actually playing (mpv's `aid`): the player reports
  /// "auto" until one is picked, so the panel could check nothing.
  String? audioNow;

  Future<void> _readAudioNow() async {
    final p = player.platform;
    if (p is! NativePlayer) return;
    try {
      final id = await p.getProperty('aid');
      audioNow = id == 'no' || id == 'auto' || id.isEmpty ? null : id;
    } on Object {
      audioNow = null;
    }
  }

  Future<void> setSubtitleDelay(Duration delay, {bool remember = true}) async {
    subtitleDelay = delay;
    notifyListeners();
    final p = player.platform;
    if (p is NativePlayer) {
      await p.setProperty(
        'sub-delay',
        (delay.inMilliseconds / 1000).toStringAsFixed(3),
      );
    }
    if (remember) await _remember();
  }

  /// "The line on screen is spoken now": shifts subtitles so the visible
  /// line starts at this moment. Returns false when no line is showing.
  Future<bool> syncToCurrentLine() async {
    final p = player.platform;
    if (p is! NativePlayer ||
        player.state.subtitle.every((l) => l.trim().isEmpty)) {
      notice = 'Wait until a subtitle line is on screen.';
      notifyListeners();
      return false;
    }
    final start = double.tryParse(await p.getProperty('sub-start'));
    if (start == null) return false;
    final now = player.state.position.inMilliseconds / 1000;
    // mpv reports sub-start with the current delay applied.
    final shift = Duration(milliseconds: ((now - start) * 1000).round());
    await setSubtitleDelay(subtitleDelay + shift);
    notice = shift.isNegative
        ? 'Subtitles moved ${(shift.inMilliseconds.abs() / 1000).toStringAsFixed(1)} s earlier'
        : 'Subtitles moved ${(shift.inMilliseconds / 1000).toStringAsFixed(1)} s later';
    notifyListeners();
    return true;
  }

  Future<void> _remember() async {
    final active = subtitles.where((s) => s.id == activeSubtitleId).firstOrNull;
    final pending = active == null ? _pending : null;
    final audio = player.state.track.audio;
    await _ref
        .read(trackMemoryProvider)
        .remember(
          mediaId: _request.mediaId,
          videoId: _request.videoId,
          choice: TrackChoice(
            audioLanguage: normalizeLang(audio.language),
            audioTrackId: audio.id == 'auto' ? null : audio.id,
            subtitleLanguage: active?.language ?? pending?.lang,
            subtitleVariant: active?.variant ?? pending?.variant ?? 'off',
            subtitleId: active?.id ?? pending?.id,
            subtitleOffsetMs: subtitleDelay.inMilliseconds,
          ),
        );
  }

  // ------------------------------------------------------------ controls --

  Future<void> setRate(double value) async {
    rate = value;
    await player.setRate(value);
    notifyListeners();
  }

  Future<void> toggleNightMode() async {
    nightMode = !nightMode;
    final p = player.platform;
    if (p is NativePlayer) {
      await p.setProperty(
        'af',
        nightMode ? 'lavfi=[dynaudnorm=f=250:g=15:p=0.9]' : '',
      );
    }
    notifyListeners();
  }

  Future<void> seekRelative(Duration delta) async {
    final d = player.state.duration;
    var target = player.state.position + delta;
    if (target < Duration.zero) target = Duration.zero;
    if (d > Duration.zero && target > d)
      target = d - const Duration(seconds: 1);
    await player.seek(target);
  }

  Future<void> retry() => _load(_request.copyWith(clearCandidate: true));

  // -------------------------------------------------------------- engine --

  /// Buffer numbers for torrent streams (null otherwise). [ready] is the
  /// percentage toward enough data to play on: 8 MB ahead, or the whole
  /// next piece when pieces are bigger (nothing reads before it's whole).
  /// [finishing]: see [startupReady].
  ({
    int bufferedAhead,
    int have,
    int size,
    int peers,
    int rate,
    int ready,
    bool finishing,
  })?
  engineStats;

  /// The start-up progress shown, which never goes back. Opening a file,
  /// the player reads its start, then often its end (where MKV and MP4
  /// keep their index), then the resume point: [raw] restarts at each.
  /// Once it got near done, a restart reads as "finishing" (Almost ready)
  /// instead of 0%. Returns the new peak and whether it's finishing.
  @visibleForTesting
  static ({int shown, bool finishing}) startupReady(
    int raw,
    int peak, {
    required bool finishing,
  }) {
    final restarted = peak >= 90 && raw < peak - 30;
    return (
      shown: raw > peak ? raw : peak,
      finishing: (finishing || restarted) && raw < 90,
    );
  }

  int _startPeak = 0;
  bool _startFinishing = false;

  /// Playback has run since this source opened: buffering after that is a
  /// seek or a stall, shown as it is.
  bool _playedOnce = false;

  void _startTimers() {
    _saveTimer?.cancel();
    _saveTimer = Timer.periodic(
      const Duration(seconds: 10),
      (_) => unawaited(_saveProgress()),
    );
    _statusTimer?.cancel();
    _startPeak = 0;
    _startFinishing = false;
    _playedOnce = false;
    final src = source;
    _stallTimer?.cancel();
    // (A pasted link has no other version to offer.)
    final others =
        src?.kind != PlaybackKind.local && !_isLink(_request.videoId);
    _stallTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (others) _checkStall();
      unawaited(_checkDropped());
    });
    if (src?.kind != PlaybackKind.torrent) {
      engineStats = null;
      return;
    }
    _statusTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      final engine = _ref.read(engineServiceProvider).engine;
      final stats = engine.streamStats(src!.streamToken!);
      final st = engine.status(src.infoHash!);
      if (stats == null) return;
      final rate = st?.downloadRate ?? 0;
      if (rate > 0 && stats.haveBytes < stats.size) {
        _bandwidth = _bandwidth == null
            ? rate.toDouble()
            : _bandwidth! * 0.85 + rate * 0.15;
        _ref.read(bandwidthEstimateProvider.notifier).set(_bandwidth);
      }
      final got = stats.haveBytes + stats.nextPieceBytes;
      if (got > _bytesSeen) {
        _bytesSeen = got;
        _progressAt = DateTime.now();
      }
      final target = math.max(8 << 20, stats.pieceLength);
      var ready = ((stats.bufferedAhead + stats.nextPieceBytes) / target * 100)
          .clamp(0, 99)
          .round();
      var finishing = false;
      if (!_playedOnce && player.state.playing && !player.state.buffering) {
        _playedOnce = true;
      }
      if (!_playedOnce) {
        final s = startupReady(ready, _startPeak, finishing: _startFinishing);
        _startPeak = s.shown;
        _startFinishing = finishing = s.finishing;
        ready = s.shown;
      }
      engineStats = (
        bufferedAhead: stats.bufferedAhead,
        have: stats.haveBytes,
        size: stats.size,
        peers: st?.numPeers ?? 0,
        rate: st?.downloadRate ?? 0,
        ready: ready,
        finishing: finishing,
      );
      notifyListeners();
    });
  }

  Future<Duration?> _savedPosition(String videoId) async {
    final row = await _ref.read(progressRepositoryProvider).get(videoId);
    if (row == null || row.completed) return null;
    final pos = Duration(milliseconds: row.positionMs);
    return pos > const Duration(seconds: 20)
        ? pos - const Duration(seconds: 3)
        : null;
  }

  Future<void> _saveProgress({Duration? at, Duration? length}) async {
    final cast = _ref.read(castServiceProvider);
    final casting = cast.isCasting && cast.duration > Duration.zero;
    final d = length ?? (casting ? cast.duration : player.state.duration);
    final pos = at ?? (casting ? cast.position : player.state.position);
    if (d == Duration.zero || pos < const Duration(seconds: 5)) return;
    if (_request.videoId.startsWith('magnet:') ||
        _request.videoId.startsWith('http'))
      return;
    await _ref
        .read(progressRepositoryProvider)
        .save(
          videoId: _request.videoId,
          mediaId: _request.mediaId,
          type: _request.type,
          name: _request.title,
          episodeTitle: _request.episodeTitle,
          season: _request.season,
          episode: _request.episode,
          position: pos,
          duration: d,
          poster: _request.poster,
          still: _request.still ?? _request.background,
        );
  }

  /// Ends a torrent stream: complete files are kept for Downloads (when the
  /// setting allows), unfinished data is deleted or kept per settings.
  Future<void> _releaseSource() async {
    final watched = _watchedLocalFile;
    _watchedLocalFile = null;
    if (watched != null && _settings.deleteWatchedDownloads) {
      final db = _ref.read(databaseProvider);
      final rows = await (db.select(
        db.downloads,
      )..where((t) => t.filePath.equals(watched))).get();
      for (final row in rows) {
        await _ref.read(downloadActionsProvider).remove(row.id);
      }
    }
    final src = source;
    source = null;
    _statusTimer?.cancel();
    _stallTimer?.cancel();
    if (src != null) await _dropSource(src, keepIfComplete: true);
  }

  /// Ends a source: closes its stream and releases its claim. A complete
  /// file is kept as a download (setting); otherwise the torrent goes after
  /// 30 s unless someone else claims it (the next episode of a pack).
  Future<void> _dropSource(
    PlaybackSource src, {
    required bool keepIfComplete,
  }) async {
    if (src.kind != PlaybackKind.torrent) return;
    final service = _ref.read(engineServiceProvider);
    final ih = src.infoHash!;
    try {
      service.engine.closeStream(src.streamToken!);
    } on Object {
      // Already gone.
    }
    final complete = () {
      final fp = service.engine.fileProgress(ih);
      final i = src.fileIndex;
      return fp != null &&
          i != null &&
          i < fp.length &&
          src.sizeBytes != null &&
          fp[i] >= src.sizeBytes!;
    }();
    if (keepIfComplete && complete && _settings.keepCompletedStreams) {
      // Runs in the background: moving a big file must not hold up Next.
      unawaited(
        _ref.read(completedStreamHandlerProvider)(src, _request).whenComplete(
          () {
            if (src.owner != null) service.release(ih, src.owner!);
          },
        ),
      );
      return;
    }
    if (src.owner != null) service.release(ih, src.owner!);
    final keep = _settings.keepStreamsHours > 0;
    Timer(const Duration(seconds: 30), () async {
      if (service.isClaimed(ih)) return;
      // A download of the same torrent may have started meanwhile.
      final db = _ref.read(databaseProvider);
      final owned = await (db.select(
        db.downloads,
      )..where((t) => t.infoHash.equals(ih))).get();
      if (service.isClaimed(ih)) return;
      if (owned.isNotEmpty) {
        // A paused (or Wi-Fi-only) download, resumed for this stream: it
        // stops again, not seeding on for the rest of the session.
        if (!owned.any((r) => r.state == 'downloading')) {
          try {
            service.engine.pause(ih);
          } on Object {
            // Gone already.
          }
        }
        return;
      }
      if (keep) {
        try {
          service.engine.pause(ih);
        } on Object {
          // Gone already.
        }
      } else {
        service.removeIfUnclaimed(ih, deleteFiles: true);
      }
    });
  }

  @override
  void dispose() {
    _disposed = true;
    _startWatchdog?.cancel();
    _errorGrace?.cancel();
    _autoSkippedHide?.cancel();
    _lifecycle.dispose();
    unawaited(_pipSub?.cancel());
    unawaited(_interruptSub?.cancel());
    unawaited(_noisySub?.cancel());
    _ref.read(castServiceProvider).removeListener(_onCast);
    _castSub?.close();
    _subtitleSettingsSub?.close();
    _subtitleSearchAgain?.cancel();
    _cancelPrepare?.complete();
    _saveTimer?.cancel();
    _statusTimer?.cancel();
    _stallTimer?.cancel();
    sleep.off();
    for (final s in _subs) {
      unawaited(s.cancel());
    }
    unawaited(() async {
      await _saveProgress();
      _releasePrefetch();
      await _releaseSource();
      await player.dispose();
    }());
    super.dispose();
  }
}

extension on PlayRequest {
  PlayRequest withStart(Duration? start) => PlayRequest(
    type: type,
    mediaId: mediaId,
    videoId: videoId,
    title: title,
    episodeTitle: episodeTitle,
    season: season,
    episode: episode,
    poster: poster,
    background: background,
    logo: logo,
    still: still,
    startAt: start,
    candidateId: candidateId,
    localFile: localFile,
  );
}

/// Called when a stream finished downloading completely. The downloads
/// service overrides this to move it into Downloads.
final completedStreamHandlerProvider =
    Provider<Future<void> Function(PlaybackSource, PlayRequest)>(
      (ref) => (source, request) async {},
    );
