import 'package:flutter/material.dart' hide Page;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:quran_memorization_helper/models/settings.dart';
import 'package:quran_memorization_helper/quran_data/fifteen_line_indopak_layout.dart';
import 'package:quran_memorization_helper/quran_data/fifteen_line_uthmani_layout.dart';
import 'package:quran_memorization_helper/quran_data/page_layout_types.dart'
    as layout;
import 'package:quran_memorization_helper/quran_data/quran_text.dart';
import 'package:quran_memorization_helper/quran_data/sixteen_line_indopak_layout.dart';
import 'package:quran_memorization_helper/quran_data/surahs.dart';
import 'package:quran_memorization_helper/quran_data/thirteen_line_indopak_layout.dart';
import 'package:quran_memorization_helper/widgets/quran_line.dart';

List<QuranLineWord> _wordsForLayoutLine(
  List<layout.Page> pages,
  int pageIndex,
  int lineIdx,
) {
  final page = pages[pageIndex];
  final l = page.lines[lineIdx];
  final ayah = l.ayahIdx;
  final start = l.wordStartInAyahIdx;
  if (ayah < 0) return const [];

  int? nextAyah;
  int? nextAyahStart;
  if (lineIdx + 1 < page.lines.length) {
    if (page.lines[lineIdx + 1].ayahIdx >= 0) {
      nextAyah = page.lines[lineIdx + 1].ayahIdx;
      nextAyahStart = page.lines[lineIdx + 1].wordStartInAyahIdx;
    } else {
      for (int j = lineIdx + 1; j < page.lines.length; ++j) {
        if (page.lines[j].ayahIdx >= 0) {
          nextAyah = page.lines[j].ayahIdx;
          nextAyahStart = 0;
          break;
        } else if (page.lines[j].ayahIdx < 0) {
          final surah = surahForAyah(ayah);
          final surahAyah = toSurahAyahOffset(surah, ayah);
          final surahData = surahDataForIdx(surah);
          if (surahAyah + 1 < surahData.ayahCount) {
            nextAyah = toAbsoluteAyahOffset(surah, surahData.ayahCount);
            nextAyahStart = 0;
          }
        }
      }
    }
  } else if (pageIndex + 1 < pages.length) {
    final nextPage = pages[pageIndex + 1];
    if (nextPage.lines.first.ayahIdx >= 0) {
      nextAyah = nextPage.lines.first.ayahIdx;
      nextAyahStart = nextPage.lines.first.wordStartInAyahIdx;
    } else {
      for (int j = 0; j < nextPage.lines.length; ++j) {
        if (nextPage.lines[j].ayahIdx >= 0) {
          nextAyah = nextPage.lines[j].ayahIdx;
          nextAyahStart = 0;
          break;
        }
      }
    }
  } else if (pageIndex + 1 == pages.length &&
      ayah == 6234 &&
      lineIdx + 1 >= page.lines.length) {
    nextAyah = 6236;
    nextAyahStart = 0;
  }

  final ranges = QuranText.instance.ayahsForRanges(
    ayah,
    start,
    nextAyah,
    nextAyahStart,
  );
  final out = <QuranLineWord>[];
  for (int r = 0; r < ranges.length; r++) {
    final (ayahIdx, text) = ranges[r];
    final raw = text.split('\u200c');
    int lastNonEmpty = raw.length - 1;
    while (lastNonEmpty >= 0 && raw[lastNonEmpty].isEmpty) {
      lastNonEmpty--;
    }
    int wordIdx = r == 0 ? start : 0;
    for (int idx = 0; idx <= lastNonEmpty; idx++) {
      final w = raw[idx];
      if (w.isEmpty) continue;
      final isMarker = w.contains('\u06dd');
      out.add(
        QuranLineWord(
          text: w,
          ayahIndex: ayahIdx,
          wordIndex: wordIdx,
          kind: isMarker ? QuranWordKind.ayahMarker : QuranWordKind.word,
          spaceAfter: !isMarker && idx != lastNonEmpty,
        ),
      );
      wordIdx++;
    }
  }
  return out;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    for (final (fam, file) in const [
      ('Al Mushaf', 'fonts/DigitalKhattIndoPak.otf'),
      ('Uthmanic', 'fonts/Digital Khatt V2 Font.otf'),
    ]) {
      await (FontLoader(fam)..addFont(rootBundle.load(file))).load();
    }
  });

  tearDown(() {
    QuranWordPainterCache.clearUnused();
  });

  test('wordStartInAyahIdx matches exact QuranText word across all 4 Mushafs', () {
    for (final (mushaf, pages) in [
      (Mushaf.Indopak16Line, pages16Indopak),
      (Mushaf.Indopak15Line, pages15Indopak),
      (Mushaf.Indopak13Line, pages13Indopak),
      (Mushaf.Uthmani15Line, pages15Uthmani),
    ]) {
      QuranText.instance.loadData(mushaf);
      final cachedSplit = <int, List<String>>{};
      int verifiedWords = 0;

      for (int p = 0; p < pages.length; p++) {
        for (int l = 0; l < pages[p].lines.length; l++) {
          final words = _wordsForLayoutLine(pages, p, l);
          for (final w in words) {
            final fullWords = cachedSplit.putIfAbsent(
              w.ayahIndex,
              () => QuranText.instance.ayahText(w.ayahIndex).split('\u200c'),
            );
            expect(
              fullWords[w.wordIndex],
              equals(w.text),
              reason:
                  '$mushaf p=$p l=$l ayah=${w.ayahIndex} word=${w.wordIndex}',
            );
            verifiedWords++;
          }
        }
      }
      expect(verifiedWords, greaterThan(80000));
    }
  });

  test(
    'full-Mushaf regression: 0 dropped/clipped words across all 4 Mushafs',
    () {
      const double maxWidth = 368.0;
      const double rowHeight = 44.0;
      const constraints = BoxConstraints(
        minWidth: maxWidth,
        maxWidth: maxWidth,
        minHeight: rowHeight,
        maxHeight: rowHeight,
      );

      void checkAllLines(
        Mushaf mushaf,
        List<layout.Page> pages,
        String fontFamily,
        double fontSize,
      ) {
        QuranText.instance.loadData(mushaf);
        final style = TextStyle(
          fontFamily: fontFamily,
          fontSize: fontSize,
          letterSpacing: 0,
          color: Colors.black,
        );
        final ro = RenderQuranLine(
          words: const [],
          baseStyle: style,
          lineHeight: rowHeight,
          centered: false,
          allowScaleUp: false,
        );
        try {
          for (int p = 0; p < pages.length; p++) {
            final pageLines = pages[p].lines;
            for (int l = 0; l < pageLines.length; l++) {
              final words = _wordsForLayoutLine(pages, p, l);
              if (words.isEmpty) continue;
              ro.updateProperties(
                words: words,
                baseStyle: style,
                lineHeight: rowHeight,
                centered: false,
                allowScaleUp: false,
              );
              ro.layout(constraints, parentUsesSize: true);

              double prevLeft = maxWidth + 1.0;
              for (int i = 0; i < words.length; i++) {
                final r = ro.wordRectAt(i);
                if (r.width <= 0) {
                  fail('$mushaf fs=$fontSize p=$p l=$l word=$i zero width');
                }
                if (r.height <= 0) {
                  fail('$mushaf fs=$fontSize p=$p l=$l word=$i zero height');
                }
                if (r.left < -0.05) {
                  fail(
                    '$mushaf fs=$fontSize p=$p l=$l word=$i clipped left: $r',
                  );
                }
                if (r.right > maxWidth + 0.05) {
                  fail(
                    '$mushaf fs=$fontSize p=$p l=$l word=$i clipped right: $r',
                  );
                }
                // Strict RTL order: word i sits to the right of word i+1.
                if (r.right > prevLeft + 0.05) {
                  fail('$mushaf fs=$fontSize p=$p l=$l word=$i RTL overlap');
                }
                prevLeft = r.left;
              }
            }
          }
        } finally {
          ro.dispose();
        }
      }

      final prevMaxEntries = QuranWordPainterCache.debugMaxEntries;
      try {
        // Keep all ~22.5k IndoPak words cached across 16 -> 15 -> 13 so
        // 15-line and 13-line hit the cache with zero redundant HarfBuzz work.
        QuranWordPainterCache.debugMaxEntries = 30000;
        checkAllLines(Mushaf.Indopak16Line, pages16Indopak, 'Al Mushaf', 26.2);
        checkAllLines(Mushaf.Indopak15Line, pages15Indopak, 'Al Mushaf', 26.2);
        checkAllLines(Mushaf.Indopak13Line, pages13Indopak, 'Al Mushaf', 26.2);
        QuranWordPainterCache.clearUnused();

        checkAllLines(Mushaf.Uthmani15Line, pages15Uthmani, 'Uthmanic', 27.6);
      } finally {
        QuranWordPainterCache.debugMaxEntries = prevMaxEntries;
        QuranWordPainterCache.clearUnused();
      }
    },
  );

  test(
    'full-Mushaf regression: remaining fractional font sizes across all unique words',
    () {
      Set<String> collectUniqueWords(Mushaf mushaf) {
        QuranText.instance.loadData(mushaf);
        final unique = <String>{};
        for (int a = 0; a < 6236; a++) {
          for (final w in QuranText.instance.ayahText(a).split('\u200c')) {
            if (w.isNotEmpty) unique.add(w);
          }
        }
        return unique;
      }

      void checkUniqueWordsAtFontSizes(
        Set<String> uniqueWords,
        String fontFamily,
        List<double> fontSizes,
      ) {
        for (final fs in fontSizes) {
          final style = TextStyle(
            fontFamily: fontFamily,
            fontSize: fs,
            letterSpacing: 0,
            color: Colors.black,
          );
          for (final w in uniqueWords) {
            final s = QuranWordPainterCache.debugMeasureWord(w, style);
            if (s.width <= 0 || s.height <= 0) {
              fail('$fontFamily fs=$fs word="$w" zero size: $s');
            }
          }
          QuranWordPainterCache.clearUnused();
        }
      }

      final prevMaxEntries = QuranWordPainterCache.debugMaxEntries;
      try {
        // Every unique word is shaped independently by RenderQuranLine, so
        // checking each unique word once has identical shaping coverage across
        // all fractional font sizes that broke SkParagraph in painter_test.dart.
        QuranWordPainterCache.debugMaxEntries = 0;
        checkUniqueWordsAtFontSizes(
          collectUniqueWords(Mushaf.Indopak16Line),
          'Al Mushaf',
          const [24.2, 25.0, 25.4, 30.0],
        );
        checkUniqueWordsAtFontSizes(
          collectUniqueWords(Mushaf.Uthmani15Line),
          'Uthmanic',
          const [28.0, 28.4],
        );
      } finally {
        QuranWordPainterCache.debugMaxEntries = prevMaxEntries;
        QuranWordPainterCache.clearUnused();
      }
    },
    timeout: const Timeout(Duration(minutes: 2)),
    tags: 'slow',
  );

  testWidgets(
    'QuranLine RTL tap, long-press, ruku marker, centered, and scaled-down hit-testing',
    (tester) async {
      final tapped = <(int, int, bool)>[];
      final rukus = <int>[];

      final words = const [
        QuranLineWord(text: 'بِسْمِ', ayahIndex: 0, wordIndex: 0, spaceAfter: true),
        QuranLineWord(text: 'اللَّهِ', ayahIndex: 0, wordIndex: 1, spaceAfter: true),
        QuranLineWord(
          text: 'الرَّحْمَٰنِ',
          ayahIndex: 0,
          wordIndex: 2,
          spaceAfter: true,
        ),
        QuranLineWord(
          text: 'الرَّحِيمِ',
          ayahIndex: 0,
          wordIndex: 3,
          spaceAfter: true,
        ),
        QuranLineWord(
          text: '۝١',
          ayahIndex: 0,
          wordIndex: 4,
          kind: QuranWordKind.rukuMarker,
          spaceBefore: true,
        ),
      ];

      Future<RenderQuranLine> pumpLine({
        required double width,
        required bool centered,
        double height = 64,
      }) async {
        tapped.clear();
        rukus.clear();
        await tester.pumpWidget(
          Directionality(
            textDirection: TextDirection.rtl,
            child: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: width,
                height: height,
                child: QuranLine(
                  words: words,
                  baseStyle: const TextStyle(
                    fontFamily: 'Al Mushaf',
                    fontSize: 25,
                    letterSpacing: 0,
                    color: Colors.black,
                  ),
                  lineHeight: height,
                  centered: centered,
                  allowScaleUp: false,
                  onWordTapped: (a, w, lp) => tapped.add((a, w, lp)),
                  onRukuTapped: (a) => rukus.add(a),
                ),
              ),
            ),
          ),
        );
        return tester.renderObject<RenderQuranLine>(find.byType(QuranLine));
      }

      // 1. Justified RTL line (tall enough for scale == 1.0)
      var ro = await pumpLine(width: 368, centered: false, height: 64);
      expect(ro.debugScale, equals(1.0));
      // Justified line must span edge-to-edge [0, 368].
      expect(ro.wordRectAt(0).right, closeTo(368.0, 0.5));
      expect(ro.wordRectAt(4).left, closeTo(0.0, 0.5));
      for (int i = 0; i < 4; i++) {
        final center = ro.wordRectAt(i).center;
        await tester.tapAt(center);
        await tester.pump();
      }
      expect(tapped, [
        (0, 0, false),
        (0, 1, false),
        (0, 2, false),
        (0, 3, false),
      ]);

      // Tap ruku marker (word 4) -> fires onRukuTapped, not onWordTapped
      await tester.tapAt(ro.wordRectAt(4).center);
      await tester.pump();
      expect(rukus, [0]);
      expect(tapped.length, 4);

      // Long-press word 2 -> fires onWordTapped with longPress: true
      await tester.longPressAt(ro.wordRectAt(2).center);
      await tester.pumpAndSettle();
      expect(tapped.last, (0, 2, true));

      // 2. Justified RTL line constrained vertically (rowHeight 36 < visual height 43.75):
      // must STILL fill edge-to-edge after vertical scaling!
      ro = await pumpLine(width: 368, centered: false, height: 36);
      expect(ro.debugScale, lessThan(1.0));
      expect(ro.wordRectAt(0).right, closeTo(368.0, 0.5));
      expect(ro.wordRectAt(4).left, closeTo(0.0, 0.5));
      await tester.tapAt(ro.wordRectAt(2).center);
      await tester.pump();
      expect(tapped, [(0, 2, false)]);

      // 3. Centered line
      ro = await pumpLine(width: 368, centered: true, height: 64);
      expect(ro.debugOffsetX, greaterThan(10));
      await tester.tapAt(ro.wordRectAt(1).center);
      await tester.pump();
      expect(tapped, [(0, 1, false)]);

      // 4. Narrow width forcing horizontal scaleDown (scale < 1.0)
      ro = await pumpLine(width: 120, centered: false, height: 64);
      expect(ro.debugScale, lessThan(1.0));
      for (int i = 0; i < 4; i++) {
        final r = ro.wordRectAt(i);
        expect(r.left, greaterThanOrEqualTo(-0.05));
        expect(r.right, lessThanOrEqualTo(120.05));
        await tester.tapAt(r.center);
        await tester.pump();
      }
      expect(tapped, [
        (0, 0, false),
        (0, 1, false),
        (0, 2, false),
        (0, 3, false),
      ]);
    },
  );

  testWidgets(
    'QuranLine wide viewport cap (<=700), landscape gap cap, multi-touch, PageView drag cancel, non-interactive tokens, and cache key isolation',
    (tester) async {
      final tapped = <(int, int, bool)>[];
      final rukus = <int>[];

      const sampleWords = [
        QuranLineWord(text: 'بِسْمِ', ayahIndex: 0, wordIndex: 0, spaceAfter: true),
        QuranLineWord(text: 'اللَّهِ', ayahIndex: 0, wordIndex: 1, spaceAfter: true),
        QuranLineWord(
          text: 'الرَّحْمَٰنِ',
          ayahIndex: 0,
          wordIndex: 2,
          spaceAfter: true,
        ),
        QuranLineWord(
          text: '½',
          ayahIndex: 0,
          wordIndex: -1,
          kind: QuranWordKind.portionGlyph,
        ),
        QuranLineWord(
          text: '۝١',
          ayahIndex: 0,
          wordIndex: 3,
          kind: QuranWordKind.ayahMarker,
          spaceAfter: true,
        ),
      ];

      // 1. Wide tablet viewport (900px): both justified and dense lines cap within 700px centered column.
      final denseWords = List<QuranLineWord>.generate(
        18,
        (i) => QuranLineWord(
          text: 'الرَّحْمَٰنِ',
          ayahIndex: 0,
          wordIndex: i,
          spaceAfter: i < 17,
        ),
      );
      const baseStyle = TextStyle(
        fontFamily: 'Al Mushaf',
        fontSize: 25,
        letterSpacing: 0,
        color: Colors.black,
      );
      for (final allowScaleUp in [false, true]) {
        for (final lineWords in [sampleWords, denseWords]) {
          final ro = RenderQuranLine(
            words: lineWords,
            baseStyle: baseStyle,
            lineHeight: 60,
            centered: false,
            allowScaleUp: allowScaleUp,
          );
          ro.layout(
            const BoxConstraints.tightFor(width: 900, height: 60),
            parentUsesSize: true,
          );
          final leftmost = ro.wordRectAt(lineWords.length - 1).left;
          final rightmost = ro.wordRectAt(0).right;
          expect(rightmost - leftmost, lessThanOrEqualTo(700.5));
          expect(leftmost, greaterThanOrEqualTo(99.5));
          expect(rightmost, lessThanOrEqualTo(800.5));
          ro.dispose();
        }
      }

      // 2. Vertically compressed landscape phone (700 x 18): justified gap is capped, not stretched to 2000px.
      {
        final ro = RenderQuranLine(
          words: sampleWords,
          baseStyle: baseStyle,
          lineHeight: 18,
          centered: false,
          allowScaleUp: false,
        );
        ro.layout(
          const BoxConstraints.tightFor(width: 700, height: 18),
          parentUsesSize: true,
        );
        expect(ro.debugGap, lessThanOrEqualTo(95));
        expect(ro.wordRectAt(sampleWords.length - 1).left, greaterThanOrEqualTo(-0.05));
        expect(ro.wordRectAt(0).right, lessThanOrEqualTo(700.05));
        ro.dispose();
      }

      // Multi-touch directly on QuranLine: finger 1 down on word 0, finger 2 down on word 2,
      // finger 1 up must fire word 0 (NOT word 2).
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.rtl,
          child: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 368,
              height: 64,
              child: QuranLine(
                words: sampleWords,
                baseStyle: baseStyle,
                lineHeight: 64,
                centered: false,
                allowScaleUp: false,
                onWordTapped: (a, w, lp) => tapped.add((a, w, lp)),
                onRukuTapped: (a) => rukus.add(a),
              ),
            ),
          ),
        ),
      );
      final roDirect = tester.renderObject<RenderQuranLine>(
        find.byType(QuranLine),
      );
      final g1 = await tester.startGesture(
        roDirect.wordRectAt(0).center,
        pointer: 10,
      );
      final g2 = await tester.startGesture(
        roDirect.wordRectAt(2).center,
        pointer: 11,
      );
      await g1.up();
      await g2.up();
      await tester.pump();
      expect(tapped, [(0, 0, false)]);
      tapped.clear();

      // 4. Inside PageView: non-interactive taps, horizontal drag cancel, and subsequent tap reuse.
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: PageView(
              reverse: true,
              children: [
                Align(
                  alignment: Alignment.topLeft,
                  child: SizedBox(
                    width: 368,
                    height: 64,
                    child: QuranLine(
                      words: sampleWords,
                      baseStyle: baseStyle,
                      lineHeight: 64,
                      centered: false,
                      allowScaleUp: false,
                      onWordTapped: (a, w, lp) => tapped.add((a, w, lp)),
                      onRukuTapped: (a) => rukus.add(a),
                    ),
                  ),
                ),
                const SizedBox.expand(),
              ],
            ),
          ),
        ),
      );

      final ro = tester.renderObject<RenderQuranLine>(find.byType(QuranLine));

      // Tapping non-interactive portionGlyph (3) and ayahMarker (4) must do nothing.
      await tester.tapAt(ro.wordRectAt(3).center);
      await tester.tapAt(ro.wordRectAt(4).center);
      await tester.pump();
      expect(tapped, isEmpty);
      expect(rukus, isEmpty);

      // Horizontal drag inside PageView cancels tap, and subsequent tap still works cleanly.
      await tester.dragFrom(ro.wordRectAt(1).center, const Offset(-80, 0));
      await tester.pumpAndSettle();
      expect(tapped, isEmpty);
      await tester.tapAt(ro.wordRectAt(1).center);
      await tester.pump();
      expect(tapped, [(0, 1, false)]);

      // 4. Cache key isolation: null color vs Colors.transparent must produce distinct entries.
      QuranWordPainterCache.clearUnused();
      final roNullColor = RenderQuranLine(
        words: const [
          QuranLineWord(text: 'بِسْمِ', ayahIndex: 0, wordIndex: 0),
        ],
        baseStyle: const TextStyle(fontFamily: 'Al Mushaf', fontSize: 25),
        lineHeight: 64,
        centered: true,
        allowScaleUp: false,
      );
      final roTransparent = RenderQuranLine(
        words: const [
          QuranLineWord(
            text: 'بِسْمِ',
            ayahIndex: 0,
            wordIndex: 0,
            textColor: Colors.transparent,
          ),
        ],
        baseStyle: const TextStyle(fontFamily: 'Al Mushaf', fontSize: 25),
        lineHeight: 64,
        centered: true,
        allowScaleUp: false,
      );
      // Should have 2 distinct cached entries for the same text (null vs 0x00000000)
      expect(QuranWordPainterCache.debugCachedCount, greaterThanOrEqualTo(2));
      roNullColor.dispose();
      roTransparent.dispose();

      // 5. Visual vertical metrics & maxScale page-uniform sizing.
      // At fontSize 25, Al Mushaf raw height is 60 dp (2.4x) while visual height
      // is 43.75 dp (1.75x). In a 46 dp row, raw metrics would shrink scale to
      // 46/60 = 0.767, whereas visual metrics allow scale >= 1.0.
      const mushafStyle = TextStyle(fontFamily: 'Al Mushaf', fontSize: 25);
      final sparseWords = const [
        QuranLineWord(text: 'قَالُوا', ayahIndex: 0, wordIndex: 0, spaceAfter: true),
        QuranLineWord(text: 'أَمَنَّا', ayahIndex: 0, wordIndex: 1, spaceAfter: true),
        QuranLineWord(text: 'بِاللَّهِ', ayahIndex: 0, wordIndex: 2),
      ];
      final roVisual = RenderQuranLine(
        words: sparseWords,
        baseStyle: mushafStyle,
        lineHeight: 46,
        centered: false,
        allowScaleUp: true,
      );
      roVisual.layout(const BoxConstraints.tightFor(width: 380, height: 46));
      expect(roVisual.debugScale, greaterThan(1.0));
      for (int i = 0; i < sparseWords.length; i++) {
        final r = roVisual.wordRectAt(i);
        expect(r.top, greaterThanOrEqualTo(-0.5));
        expect(r.bottom, lessThanOrEqualTo(46.5));
      }
      roVisual.dispose();

      // With maxScale set (e.g. page-uniform scale = 0.88), a normal justified line
      // renders at exactly 0.88 and still spans edge-to-edge.
      const normalLineWords = [
        QuranLineWord(text: 'قَالُوا', ayahIndex: 0, wordIndex: 0, spaceAfter: true),
        QuranLineWord(text: 'أَمَنَّا', ayahIndex: 0, wordIndex: 1, spaceAfter: true),
        QuranLineWord(text: 'وَإِذَا', ayahIndex: 0, wordIndex: 2, spaceAfter: true),
        QuranLineWord(text: 'خَلَا', ayahIndex: 0, wordIndex: 3, spaceAfter: true),
        QuranLineWord(text: 'بَعْضُهُمْ', ayahIndex: 0, wordIndex: 4, spaceAfter: true),
        QuranLineWord(text: 'إِلَى', ayahIndex: 0, wordIndex: 5, spaceAfter: true),
        QuranLineWord(text: 'بَعْضٍ', ayahIndex: 0, wordIndex: 6),
      ];
      final roUniform = RenderQuranLine(
        words: normalLineWords,
        baseStyle: mushafStyle,
        lineHeight: 46,
        centered: false,
        allowScaleUp: true,
        maxScale: 0.88,
      );
      roUniform.layout(const BoxConstraints.tightFor(width: 380, height: 46));
      expect(roUniform.debugScale, closeTo(0.88, 1e-6));
      expect(roUniform.wordRectAt(0).right, closeTo(380, 1.0));
      expect(
        roUniform.wordRectAt(normalLineWords.length - 1).left,
        closeTo(0, 1.0),
      );
      roUniform.dispose();

      // measureNaturalWidth matches unscaled centered RenderQuranLine content width.
      final measured = QuranWordPainterCache.measureNaturalWidth(
        sparseWords,
        mushafStyle,
      );
      final roCentered = RenderQuranLine(
        words: sparseWords,
        baseStyle: mushafStyle,
        lineHeight: 60,
        centered: true,
        allowScaleUp: false,
      );
      roCentered.layout(const BoxConstraints.tightFor(width: 380, height: 60));
      expect(measured, closeTo(roCentered.debugContentWidth, 1e-6));
      roCentered.dispose();
    },
  );

  testWidgets(
    'Toggling QuranLineWord.hidden schedules repaint without relayout or reshaping',
    (tester) async {
      const style = TextStyle(fontFamily: 'Al Mushaf', fontSize: 25);
      const visibleWords = [
        QuranLineWord(text: 'بِسْمِ', ayahIndex: 0, wordIndex: 0, spaceAfter: true),
        QuranLineWord(text: 'اللَّهِ', ayahIndex: 0, wordIndex: 1),
      ];
      const hiddenWords = [
        QuranLineWord(
          text: 'بِسْمِ',
          ayahIndex: 0,
          wordIndex: 0,
          spaceAfter: true,
          hidden: true,
        ),
        QuranLineWord(
          text: 'اللَّهِ',
          ayahIndex: 0,
          wordIndex: 1,
          hidden: true,
        ),
      ];

      await tester.pumpWidget(
        const Directionality(
          textDirection: TextDirection.rtl,
          child: SizedBox(
            width: 360,
            height: 60,
            child: QuranLine(
              words: visibleWords,
              baseStyle: style,
              lineHeight: 60,
              centered: true,
              allowScaleUp: false,
            ),
          ),
        ),
      );
      final ro = tester.renderObject<RenderQuranLine>(find.byType(QuranLine));
      expect(ro.debugNeedsPaint, isFalse);
      final cachedBefore = QuranWordPainterCache.debugCachedCount;

      // Toggle visible -> hidden: must markNeedsPaint without relayout or reshaping.
      ro.updateProperties(
        words: hiddenWords,
        baseStyle: style,
        lineHeight: 60,
        centered: true,
        allowScaleUp: false,
      );
      expect(ro.debugNeedsPaint, isTrue);
      expect(ro.debugNeedsLayout, isFalse);
      expect(QuranWordPainterCache.debugCachedCount, cachedBefore);

      await tester.pump();
      expect(ro.debugNeedsPaint, isFalse);

      // Toggle hidden -> visible: must also markNeedsPaint without relayout.
      ro.updateProperties(
        words: visibleWords,
        baseStyle: style,
        lineHeight: 60,
        centered: true,
        allowScaleUp: false,
      );
      expect(ro.debugNeedsPaint, isTrue);
      expect(ro.debugNeedsLayout, isFalse);
      expect(QuranWordPainterCache.debugCachedCount, cachedBefore);
    },
  );
}
