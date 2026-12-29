/// How [fixRtl] marks right-to-left lines.
enum RtlMarks {
  /// Wrap each line in RIGHT-TO-LEFT EMBEDDING (U+202B) ... POP DIRECTIONAL
  /// FORMATTING (U+202C). Works in most players and TVs.
  embedding,

  /// Put RIGHT-TO-LEFT MARK (U+200F) at both ends of each line. Lighter; good
  /// for renderers that ignore embeddings.
  rlm,
}

const _rle = '\u202B', _pdf = '\u202C', _rlm = '\u200F';
const _rtl =
    r'\u05D0-\u05EA\u0620-\u064A\u066E-\u06D3\u06FA-\u08FF'
    r'\uFB1D-\uFDFF\uFE70-\uFEFC';
final _rtlLetter = RegExp('[$_rtl]');
final _leadingTags = RegExp(r'^((?:\{\\[^}]*\}|<[^>]+>)*)');
final _trailingTags = RegExp(r'((?:</[^>]+>)*)$');

/// Marks lines with Arabic, Hebrew, Persian or Urdu text as right-to-left,
/// for players that otherwise put their punctuation on the wrong side (a
/// TV). Only those lines are touched; marked ones are left alone.
String fixRtl(String text, {RtlMarks marks = RtlMarks.embedding}) => text
    .split('\n')
    .map((line) {
      if (!_rtlLetter.hasMatch(line)) return line;
      final tags = _leadingTags.firstMatch(line)!.group(1)!;
      final body = line.substring(tags.length);
      if (body.startsWith(_rle) || body.startsWith(_rlm)) return line;
      return switch (marks) {
        RtlMarks.embedding => '$tags$_rle$body$_pdf',
        RtlMarks.rlm => '$tags$_rlm$body$_rlm',
      };
    })
    .join('\n');

final _word = RegExp(r"[\p{L}\p{M}\p{N}'’]+", unicode: true);
final _letter = RegExp(r'\p{L}', unicode: true);
final _rtlSign = RegExp('[؟،؛٠-٩۰-۹]');

/// Whether a subtitle line reads right to left. One with any Arabic (Hebrew,
/// Persian, Urdu) in it does, also when it starts with a Latin name
/// ("Okabe هنا"), unless it's clearly a Latin sentence quoting a word. A
/// line without letters ("...", "1975!") reads as [otherwise], the
/// subtitle's own direction.
bool readsRtl(String line, {bool otherwise = false}) {
  var rtl = 0, ltr = 0;
  bool? startsRtl;
  for (final m in _word.allMatches(line)) {
    final word = m[0]!;
    if (!_letter.hasMatch(word)) continue;
    final isRtl = _rtlLetter.hasMatch(word);
    startsRtl ??= isRtl;
    isRtl ? rtl++ : ltr++;
  }
  if (rtl + ltr == 0) return otherwise || _rtlSign.hasMatch(line);
  return rtl > 0 && (startsRtl! || ltr <= rtl * 2);
}

// Direction marks: the line's own direction does their work, and those left
// by old players' workarounds move the punctuation again.
final _marks = RegExp('[\u061C\u200E\u200F\u202A-\u202E\u2066-\u2069\uFEFF]');

// What isn't text: the signs at a line's two ends. At its end ؟ and ؛ count
// as text: they are right-to-left themselves, so no player moved them.
const _text = r'\p{L}\p{M}\p{N}%٪$€£°';
final _head = RegExp('^[^$_text]+', unicode: true);
final _tail = RegExp('[^$_text؟؛]+\$', unicode: true);
final _stop = RegExp('[.!?؟،,:؛;…]');
final _headStop = RegExp('^["“”«»()\\[\\]\\s]*[.!?؟،,:؛;…]');
final _headDots = RegExp(r'^["“”«»()\[\]\s]*(?:\.{2,}|…)');
final _headDash = RegExp(r'^\s*[-–—]');
final _tailDash = RegExp(r'\s[-–—]$');
final _spaceBeforeStop = RegExp(
  '(?<=[\\p{L}\\p{M}\\p{N})\\]»"”])[ \u00A0]+(?=[؟?!،؛,.:…]+(?:\\s|\$))',
  unicode: true,
);
final _latinSign = RegExp(
  '(?<=[$_rtl\u064B-\u0652)»"”] *)[?,;]|[?,;](?= *[$_rtl])',
);

const _mirror = {
  '(': ')', ')': '(', '[': ']', ']': '[', '{': '}', '}': '{', //
  '«': '»', '»': '«', '“': '”', '”': '“',
};

String _turned(String signs) =>
    signs.split('').reversed.map((c) => _mirror[c] ?? c).join();

/// Brackets opened and closed in order; -1 when one closes that isn't open.
int _open(String text) {
  var open = 0;
  for (final c in text.split('')) {
    if (c == '(' || c == '[' || c == '«') open++;
    if ((c == ')' || c == ']' || c == '»') && --open < 0) return -1;
  }
  return open;
}

/// The line as it was meant, if it was written for a left-to-right player:
/// the signs of its two ends changed places, mirrored.
/// `.(تدرب يا (بران` was `تدرب يا (بران).`
String _restored(String line) {
  final head = _head.stringMatch(line) ?? '';
  final rest = line.substring(head.length);
  final tail = _tail.stringMatch(rest) ?? '';
  return _turned(tail) +
      rest.substring(0, rest.length - tail.length) +
      _turned(head);
}

/// Above 0: [line] was written for a left-to-right player; below: it's as it
/// should be; 0: nothing says.
int _signsOf(String line) {
  final head = _head.stringMatch(line) ?? '';
  final tail = _tail.stringMatch(line.substring(head.length)) ?? '';
  var score = 0;
  if (_headDash.hasMatch(head)) {
    score--;
  } else if (_headDots.hasMatch(head)) {
    score++;
  } else if (_headStop.hasMatch(head)) {
    score += 2; // no sentence starts with a full stop or a comma
  }
  if (_tailDash.hasMatch(tail)) score++;
  if (_stop.hasMatch(tail)) score--;
  final now = _open(line) == 0, then = _open(_restored(line)) == 0;
  if (now != then) score += then ? 2 : -2;
  return score;
}

/// One cue's text (or line) as it should read, for right-to-left lines.
///
/// Many Arabic subtitles were typed to look right in players that lay every
/// line out from the left: their full stops, dialogue dashes and brackets
/// sit at the wrong end, brackets mirrored. In a player that knows Arabic
/// they come out wrong, so those lines are put back; lines typed properly
/// are left as they are. Direction marks go (see [readsRtl]), and Latin
/// `?` `,` `;` beside Arabic become `؟` `،` `؛`.
String tidyRtl(String text) {
  final lines = text.replaceAll(_marks, '').split('\n');
  if (!lines.any(_rtlLetter.hasMatch)) return lines.join('\n');
  final parts = [
    for (final l in lines)
      () {
        final line = l.trim();
        final before = _leadingTags.firstMatch(line)!.group(1)!;
        final rest = line.substring(before.length);
        final after = _trailingTags.firstMatch(rest)!.group(1)!;
        final body = rest.substring(0, rest.length - after.length).trim();
        return (before: before, body: body, after: after, rtl: readsRtl(body));
      }(),
  ];
  final scores = [for (final p in parts) p.rtl ? _signsOf(p.body) : 0];
  // A line that says nothing goes with the others of its cue: their score,
  // else their brackets together (one can open on a line and close on the
  // next).
  var cue = scores.fold(0, (a, b) => a + b.sign);
  if (cue == 0 && parts.length > 1) {
    final now = _open(parts.map((p) => p.body).join('\n')) == 0;
    final then =
        _open(
          parts.map((p) => p.rtl ? _restored(p.body) : p.body).join('\n'),
        ) ==
        0;
    if (then && !now) cue = 1;
  }
  return [
    for (final (i, p) in parts.indexed)
      if (!p.rtl)
        '${p.before}${p.body}${p.after}'
      else
        p.before +
            (scores[i] > 0 || (scores[i] == 0 && cue > 0)
                    ? _restored(p.body)
                    : p.body)
                .trim()
                .replaceAllMapped(
                  _latinSign,
                  (m) => const {'?': '؟', ',': '،', ';': '؛'}[m[0]]!,
                )
                .replaceAll(_spaceBeforeStop, '') +
            p.after,
  ].join('\n');
}
