import 'dart:convert';

/// When subtitles turn on by themselves.
enum SubtitleMode {
  /// On when the audio isn't in your first language.
  auto,

  /// Always on in your first available language.
  always,

  /// Only forced subtitles (signs, foreign dialogue).
  forcedOnly,

  /// Never by default.
  off,
}

/// How subtitles look.
final class SubtitleStyle {
  const SubtitleStyle({
    this.scale = 1.0,
    this.color = 0xFFF5EEE4,
    this.backgroundOpacity = 0.0,
    this.outline = true,
    this.bold = false,
    this.bottomMargin = 0.06,
  });

  factory SubtitleStyle.fromJson(Map<String, Object?> j) => SubtitleStyle(
    scale: (j['scale'] as num? ?? 1).toDouble(),
    color: (j['color'] as num? ?? 0xFFF5EEE4).toInt(),
    backgroundOpacity: (j['bg'] as num? ?? 0).toDouble(),
    outline: j['outline'] as bool? ?? true,
    bold: j['bold'] as bool? ?? false,
    bottomMargin: (j['bottom'] as num? ?? 0.06).toDouble(),
  );

  /// 0.6 – 2.0 relative to the default size.
  final double scale;
  final int color;

  /// 0 = no box, 1 = solid black box behind the text.
  final double backgroundOpacity;
  final bool outline;
  final bool bold;

  /// Distance from the bottom as a fraction of the video height.
  final double bottomMargin;

  Map<String, Object?> toJson() => {
    'scale': scale,
    'color': color,
    'bg': backgroundOpacity,
    'outline': outline,
    'bold': bold,
    'bottom': bottomMargin,
  };

  SubtitleStyle copyWith({
    double? scale,
    int? color,
    double? backgroundOpacity,
    bool? outline,
    bool? bold,
    double? bottomMargin,
  }) => SubtitleStyle(
    scale: scale ?? this.scale,
    color: color ?? this.color,
    backgroundOpacity: backgroundOpacity ?? this.backgroundOpacity,
    outline: outline ?? this.outline,
    bold: bold ?? this.bold,
    bottomMargin: bottomMargin ?? this.bottomMargin,
  );

  @override
  bool operator ==(Object other) =>
      other is SubtitleStyle &&
      jsonEncode(toJson()) == jsonEncode(other.toJson());

  @override
  int get hashCode => jsonEncode(toJson()).hashCode;
}

/// Everything the user can change. Stored as one JSON document.
/// The keyless OpenSubtitles source (on unless the user turns it off).
const freeOpenSubtitlesId = 'opensubtitles-free';

final class AppSettings {
  const AppSettings({
    this.onboarded = false,
    this.subtitleLanguages = const [],
    this.audioLanguages = const ['original'],
    this.subtitleMode = SubtitleMode.auto,
    this.preferHearingImpaired = false,
    this.subtitleStyle = const SubtitleStyle(),
    this.maxResolution = 1080,
    this.dataSaver = false,
    this.autoplayNext = true,
    this.skipIntros = true,
    this.autoSkip = true,
    this.skipLookup = true,
    this.notifyShows = true,
    this.notifyEveryEpisode = true,
    this.notifyWatchedLately = true,
    this.notifySeasons = true,
    this.notifyPicks = true,
    this.notifyDownloads = true,
    this.quietFrom = 22,
    this.quietTo = 9,
    this.homeOrder = const [],
    this.homeHidden = const [],
    this.homePinned = const [],
    this.wifiOnlyDownloads = true,
    this.autoDownloadNext = false,
    this.autoDownloadAired = false,
    this.downloadsAtOnce = 0,
    this.keepCompletedStreams = true,
    this.deleteWatchedDownloads = false,
    this.seedWhileWatching = true,
    this.seedAfterDownload = false,
    this.uploadLimitKBps = 0,
    this.downloadLimitKBps = 0,
    this.keepStreamsHours = 0,
    this.updateChecks = true,
    this.vpnInterface = '',
    this.enabledSubtitleProviders = const [freeOpenSubtitlesId],
    this.lastCastDevice,
    this.tvRefused = const {},
  });

  factory AppSettings.fromJson(Map<String, Object?> j) => AppSettings(
    onboarded: j['onboarded'] as bool? ?? false,
    subtitleLanguages: _strings(j['subtitleLanguages']),
    audioLanguages: _strings(j['audioLanguages'], fallback: const ['original']),
    subtitleMode:
        SubtitleMode.values.asNameMap()[j['subtitleMode']] ?? SubtitleMode.auto,
    preferHearingImpaired: j['preferHearingImpaired'] as bool? ?? false,
    subtitleStyle: j['subtitleStyle'] is Map<String, Object?>
        ? SubtitleStyle.fromJson(j['subtitleStyle']! as Map<String, Object?>)
        : const SubtitleStyle(),
    maxResolution: (j['maxResolution'] as num? ?? 1080).toInt(),
    dataSaver: j['dataSaver'] as bool? ?? false,
    autoplayNext: j['autoplayNext'] as bool? ?? true,
    skipIntros: j['skipIntros'] as bool? ?? true,
    autoSkip: j['autoSkip'] as bool? ?? true,
    skipLookup: j['skipLookup'] as bool? ?? true,
    notifyShows: j['notifyShows'] as bool? ?? true,
    notifyEveryEpisode: j['notifyEveryEpisode'] as bool? ?? true,
    notifyWatchedLately: j['notifyWatchedLately'] as bool? ?? true,
    notifySeasons: j['notifySeasons'] as bool? ?? true,
    notifyPicks: j['notifyPicks'] as bool? ?? true,
    notifyDownloads: j['notifyDownloads'] as bool? ?? true,
    quietFrom: (j['quietFrom'] as num? ?? 22).toInt(),
    quietTo: (j['quietTo'] as num? ?? 9).toInt(),
    homeOrder: _strings(j['homeOrder']),
    homeHidden: _strings(j['homeHidden']),
    homePinned: _strings(j['homePinned']),
    wifiOnlyDownloads: j['wifiOnlyDownloads'] as bool? ?? true,
    autoDownloadNext: j['autoDownloadNext'] as bool? ?? false,
    autoDownloadAired: j['autoDownloadAired'] as bool? ?? false,
    downloadsAtOnce: (j['downloadsAtOnce'] as num? ?? 0).toInt(),
    keepCompletedStreams: j['keepCompletedStreams'] as bool? ?? true,
    deleteWatchedDownloads: j['deleteWatchedDownloads'] as bool? ?? false,
    seedWhileWatching: j['seedWhileWatching'] as bool? ?? true,
    seedAfterDownload: j['seedAfterDownload'] as bool? ?? false,
    uploadLimitKBps: (j['uploadLimitKBps'] as num? ?? 0).toInt(),
    downloadLimitKBps: (j['downloadLimitKBps'] as num? ?? 0).toInt(),
    keepStreamsHours: (j['keepStreamsHours'] as num? ?? 0).toInt(),
    updateChecks: j['updateChecks'] as bool? ?? true,
    vpnInterface: j['vpnInterface'] as String? ?? '',
    // Settings saved before the keyless OpenSubtitles existed get it on once.
    enabledSubtitleProviders: [
      ..._strings(j['enabledSubtitleProviders']),
      if (j['freeOpenSubtitlesOffered'] != true) freeOpenSubtitlesId,
    ],
    lastCastDevice: j['lastCastDevice'] as Map<String, Object?>?,
    tvRefused: {
      for (final MapEntry(:key, :value)
          in (j['tvRefused'] as Map<String, Object?>? ?? const {}).entries)
        key: _strings(value),
    },
  );

  static List<String> _strings(Object? v, {List<String> fallback = const []}) =>
      v is List ? List.unmodifiable(v.whereType<String>()) : fallback;

  final bool onboarded;

  /// Subtitle languages in order of preference (e.g. `ar`, `en`).
  final List<String> subtitleLanguages;

  /// Audio languages in order; `original` means the film's own language.
  final List<String> audioLanguages;
  final SubtitleMode subtitleMode;
  final bool preferHearingImpaired;
  final SubtitleStyle subtitleStyle;

  /// Highest resolution to pick automatically (p).
  final int maxResolution;

  /// Prefer smaller files.
  final bool dataSaver;
  final bool autoplayNext;
  final bool skipIntros;

  /// Intros, recaps and credits followed by more are skipped without a
  /// tap (with Undo); off: a Skip button.
  final bool autoSkip;

  /// Asks TheIntroDB and AniSkip where they are, for videos that don't
  /// mark them.
  final bool skipLookup;

  /// Notices when followed shows air: episodes, seasons, finales.
  final bool notifyShows;

  /// Every new episode; false: only premieres and finales.
  final bool notifyEveryEpisode;

  /// Shows watched in the last two months count as followed (not only
  /// My list).
  final bool notifyWatchedLately;

  /// A new season announced months ahead.
  final bool notifySeasons;

  /// One "Picked for you" a week (Trakt, signed in).
  final bool notifyPicks;

  /// "Downloaded. Ready to watch" when a download finishes.
  final bool notifyDownloads;

  /// No notices from [quietFrom] to [quietTo] o'clock (none when equal).
  final int quietFrom;
  final int quietTo;

  /// Home's rows as the viewer ordered them (ids, see home_layout.dart);
  /// rows not in it keep their default place.
  final List<String> homeOrder;

  /// Rows the viewer hid from Home.
  final List<String> homeHidden;

  /// Rows pinned from Discovery (a catalog with a genre).
  final List<String> homePinned;
  final bool wifiOnlyDownloads;
  final bool autoDownloadNext;

  /// New episodes of followed shows download by themselves once they air.
  final bool autoDownloadAired;

  /// How many downloads run at the same time; the others wait for their
  /// turn. 0: all at once.
  final int downloadsAtOnce;

  /// Streams that reach 100% move into Downloads instead of being deleted.
  final bool keepCompletedStreams;
  final bool deleteWatchedDownloads;

  /// Keep sharing while a stream plays (helps the swarm, costs upload).
  final bool seedWhileWatching;
  final bool seedAfterDownload;

  /// 0 = no limit.
  final int uploadLimitKBps;
  final int downloadLimitKBps;

  /// How long streamed data stays on the device after you stop watching.
  final int keepStreamsHours;

  /// Tell about new Kinora versions (from GitHub releases) at launch.
  final bool updateChecks;

  /// Only connect through this network interface (VPN), '' = any.
  final String vpnInterface;

  /// Subtitle provider ids the user turned on (none by default).
  final List<String> enabledSubtitleProviders;
  final Map<String, Object?>? lastCastDevice;

  /// What each TV (by its UDN) wouldn't play, learnt when a cast didn't
  /// start: "hevc10", "hevc", "av1", "vp9", "h264-10", or an audio codec.
  final Map<String, List<String>> tvRefused;

  /// The user's first subtitle language, if any.
  String? get primaryLanguage =>
      subtitleLanguages.isEmpty ? null : subtitleLanguages.first;

  Map<String, Object?> toJson() => {
    'onboarded': onboarded,
    'subtitleLanguages': subtitleLanguages,
    'audioLanguages': audioLanguages,
    'subtitleMode': subtitleMode.name,
    'preferHearingImpaired': preferHearingImpaired,
    'subtitleStyle': subtitleStyle.toJson(),
    'maxResolution': maxResolution,
    'dataSaver': dataSaver,
    'autoplayNext': autoplayNext,
    'skipIntros': skipIntros,
    'autoSkip': autoSkip,
    'skipLookup': skipLookup,
    'notifyShows': notifyShows,
    'notifyEveryEpisode': notifyEveryEpisode,
    'notifyWatchedLately': notifyWatchedLately,
    'notifySeasons': notifySeasons,
    'notifyPicks': notifyPicks,
    'notifyDownloads': notifyDownloads,
    'quietFrom': quietFrom,
    'quietTo': quietTo,
    'homeOrder': homeOrder,
    'homeHidden': homeHidden,
    'homePinned': homePinned,
    'wifiOnlyDownloads': wifiOnlyDownloads,
    'autoDownloadNext': autoDownloadNext,
    'autoDownloadAired': autoDownloadAired,
    'downloadsAtOnce': downloadsAtOnce,
    'keepCompletedStreams': keepCompletedStreams,
    'deleteWatchedDownloads': deleteWatchedDownloads,
    'seedWhileWatching': seedWhileWatching,
    'seedAfterDownload': seedAfterDownload,
    'uploadLimitKBps': uploadLimitKBps,
    'downloadLimitKBps': downloadLimitKBps,
    'keepStreamsHours': keepStreamsHours,
    'updateChecks': updateChecks,
    'vpnInterface': vpnInterface,
    'enabledSubtitleProviders': enabledSubtitleProviders,
    'freeOpenSubtitlesOffered': true,
    'lastCastDevice': lastCastDevice,
    'tvRefused': tvRefused,
  };

  AppSettings copyWith({
    bool? onboarded,
    List<String>? subtitleLanguages,
    List<String>? audioLanguages,
    SubtitleMode? subtitleMode,
    bool? preferHearingImpaired,
    SubtitleStyle? subtitleStyle,
    int? maxResolution,
    bool? dataSaver,
    bool? autoplayNext,
    bool? skipIntros,
    bool? autoSkip,
    bool? skipLookup,
    bool? notifyShows,
    bool? notifyEveryEpisode,
    bool? notifyWatchedLately,
    bool? notifySeasons,
    bool? notifyPicks,
    bool? notifyDownloads,
    int? quietFrom,
    int? quietTo,
    List<String>? homeOrder,
    List<String>? homeHidden,
    List<String>? homePinned,
    bool? wifiOnlyDownloads,
    bool? autoDownloadNext,
    bool? autoDownloadAired,
    int? downloadsAtOnce,
    bool? keepCompletedStreams,
    bool? deleteWatchedDownloads,
    bool? seedWhileWatching,
    bool? seedAfterDownload,
    int? uploadLimitKBps,
    int? downloadLimitKBps,
    int? keepStreamsHours,
    bool? updateChecks,
    String? vpnInterface,
    List<String>? enabledSubtitleProviders,
    Map<String, Object?>? lastCastDevice,
    Map<String, List<String>>? tvRefused,
  }) => AppSettings(
    onboarded: onboarded ?? this.onboarded,
    subtitleLanguages: subtitleLanguages ?? this.subtitleLanguages,
    audioLanguages: audioLanguages ?? this.audioLanguages,
    subtitleMode: subtitleMode ?? this.subtitleMode,
    preferHearingImpaired: preferHearingImpaired ?? this.preferHearingImpaired,
    subtitleStyle: subtitleStyle ?? this.subtitleStyle,
    maxResolution: maxResolution ?? this.maxResolution,
    dataSaver: dataSaver ?? this.dataSaver,
    autoplayNext: autoplayNext ?? this.autoplayNext,
    skipIntros: skipIntros ?? this.skipIntros,
    autoSkip: autoSkip ?? this.autoSkip,
    skipLookup: skipLookup ?? this.skipLookup,
    notifyShows: notifyShows ?? this.notifyShows,
    notifyEveryEpisode: notifyEveryEpisode ?? this.notifyEveryEpisode,
    notifyWatchedLately: notifyWatchedLately ?? this.notifyWatchedLately,
    notifySeasons: notifySeasons ?? this.notifySeasons,
    notifyPicks: notifyPicks ?? this.notifyPicks,
    notifyDownloads: notifyDownloads ?? this.notifyDownloads,
    quietFrom: quietFrom ?? this.quietFrom,
    quietTo: quietTo ?? this.quietTo,
    homeOrder: homeOrder ?? this.homeOrder,
    homeHidden: homeHidden ?? this.homeHidden,
    homePinned: homePinned ?? this.homePinned,
    wifiOnlyDownloads: wifiOnlyDownloads ?? this.wifiOnlyDownloads,
    autoDownloadNext: autoDownloadNext ?? this.autoDownloadNext,
    autoDownloadAired: autoDownloadAired ?? this.autoDownloadAired,
    downloadsAtOnce: downloadsAtOnce ?? this.downloadsAtOnce,
    keepCompletedStreams: keepCompletedStreams ?? this.keepCompletedStreams,
    deleteWatchedDownloads:
        deleteWatchedDownloads ?? this.deleteWatchedDownloads,
    seedWhileWatching: seedWhileWatching ?? this.seedWhileWatching,
    seedAfterDownload: seedAfterDownload ?? this.seedAfterDownload,
    uploadLimitKBps: uploadLimitKBps ?? this.uploadLimitKBps,
    downloadLimitKBps: downloadLimitKBps ?? this.downloadLimitKBps,
    keepStreamsHours: keepStreamsHours ?? this.keepStreamsHours,
    updateChecks: updateChecks ?? this.updateChecks,
    vpnInterface: vpnInterface ?? this.vpnInterface,
    enabledSubtitleProviders:
        enabledSubtitleProviders ?? this.enabledSubtitleProviders,
    lastCastDevice: lastCastDevice ?? this.lastCastDevice,
    tvRefused: tvRefused ?? this.tvRefused,
  );
}
