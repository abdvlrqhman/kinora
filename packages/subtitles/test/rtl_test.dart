import 'package:subtitles/subtitles.dart';
import 'package:test/test.dart';

/// Lines as they are in real Arabic subtitles (OpenSubtitles), and as they
/// were meant.
const _brokenLines = {
  // Full stops, commas and the rest at the start.
  '.لقد سحقت ساقاي بالحطام': 'لقد سحقت ساقاي بالحطام.',
  '،آخر مرّة': 'آخر مرّة،',
  '! لقد فُتحت البوّابة الأمامية': 'لقد فُتحت البوّابة الأمامية!',
  '!ماذا ؟': 'ماذا؟!',
  '...إن اضطررنا؟ ومتى قد نضطر -': '- إن اضطررنا؟ ومتى قد نضطر...',
  // The dash of someone speaking, at the end.
  'سمعتك المرة الأولى -': '- سمعتك المرة الأولى',
  // Brackets: the one at an end changed places, and sides.
  '(انهيار شيغانشينا (الجزء الأول': 'انهيار شيغانشينا (الجزء الأول)',
  '.(إستمر فى التدريب يا (بران': 'إستمر فى التدريب يا (بران).',
  'إرين) يريد الانضمام)': '(إرين) يريد الانضمام',
  'إرين)، لماذا تبكي؟)': '(إرين)، لماذا تبكي؟',
  'ميكاسا)؟)': '(ميكاسا)؟',
  '!(إرين)': '(إرين)!',
  '(إرين) -': '- (إرين)',
  '.لاد) إذهب للخلف و أحضِر البقية)': '(لاد) إذهب للخلف و أحضِر البقية.',
  '(هُناك غراب جاء من مملكة (لاندرين -': '- هُناك غراب جاء من مملكة (لاندرين)',
  // Quotes.
  '".سأفكك إمبراطورية أبي"': '"سأفكك إمبراطورية أبي."',
  // Marks left for other players.
  '\u200e.أحب التفكير فى أننا أصدقاء': 'أحب التفكير فى أننا أصدقاء.',
};

/// Typed properly: nothing to do.
const _goodLines = [
  'لقد كنت بارعا في شيء.',
  '- ماذا فعلت يا (مورف)؟',
  '(كوبر)، لقد كنت بارعا في شيء',
  'انها (حمالة الصدر الضيقة)',
  '(إرين)',
  '(زوجة جون ارين) ماذا عن أختك',
  'ليس على الطاولة يا (مورف)!',
  'انتظر...',
  '...ثم رحل.',
  '♪ أغنية البداية ♪',
  'الراوي:',
  'كان ذلك عام 1975.',
  'نسبة 50%',
  'Okabe هنا!',
  'هذا مختبر Future Gadget.',
];

void main() {
  group('tidyRtl', () {
    for (final MapEntry(key: broken, value: meant) in _brokenLines.entries) {
      test('puts back "$meant"', () => expect(tidyRtl(broken), meant));
    }

    test('leaves lines typed properly alone', () {
      for (final line in _goodLines) {
        expect(tidyRtl(line), line);
      }
    });

    test('changes nothing the second time', () {
      for (final line in [..._goodLines, ..._brokenLines.values]) {
        expect(tidyRtl(tidyRtl(line)), tidyRtl(line));
      }
    });

    test('leaves other languages alone, but for direction marks', () {
      const english = '...and then (he) left -\n- "Really?", she said.';
      expect(tidyRtl(english), english);
      expect(tidyRtl('\u202AHello.\u202C'), 'Hello.');
    });

    test('tells by the whole cue when a line says nothing itself', () {
      // A bracket over two lines, in a cue written the old way.
      expect(tidyRtl('كان يقول)\n.(إنه سيعود'), '(كان يقول\nإنه سيعود).');
      // The same cue typed properly.
      expect(tidyRtl('(كان يقول\nإنه سيعود).'), '(كان يقول\nإنه سيعود).');
    });

    test('keeps tags at the ends', () {
      expect(tidyRtl('<i>.مرحبا بك</i>'), '<i>مرحبا بك.</i>');
      expect(tidyRtl('{\\an8}!(إرين)'), '{\\an8}(إرين)!');
    });

    test('Latin signs beside Arabic become Arabic ones', () {
      expect(tidyRtl('من أنت?'), 'من أنت؟');
      expect(tidyRtl('نعم, أعرف; شكرا'), 'نعم، أعرف؛ شكرا');
      expect(tidyRtl('معه 3,000 دولار'), 'معه 3,000 دولار');
    });
  });

  group('readsRtl', () {
    test('an Arabic line that starts with a Latin name does', () {
      expect(readsRtl('Okabe هنا الآن'), isTrue);
      expect(readsRtl('(Okabe Rintarou) وصل'), isTrue);
      expect(readsRtl('مرحبا'), isTrue);
    });
    test('Latin lines don’t, nor one quoting an Arabic word', () {
      expect(readsRtl('Hello.'), isFalse);
      expect(readsRtl('He said سلام to all of them'), isFalse);
      expect(readsRtl('Hello.', otherwise: true), isFalse);
    });
    test('without letters, as the subtitle does', () {
      expect(readsRtl('1975!'), isFalse);
      expect(readsRtl('1975!', otherwise: true), isTrue);
      expect(readsRtl('؟!'), isTrue);
    });
  });
}
