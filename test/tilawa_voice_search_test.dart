import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:quran_memorization_helper/models/ayat.dart';
import 'package:quran_memorization_helper/models/routing.dart';
import 'package:quran_memorization_helper/models/settings.dart';
import 'package:quran_memorization_helper/pages/page_constants.dart';
import 'package:quran_memorization_helper/pages/voice_search_page.dart';
import 'package:quran_memorization_helper/quran_data/quran_text.dart';
import 'package:quran_memorization_helper/quran_data/surahs.dart';
import 'package:quran_memorization_helper/tilawa/follower.dart';
import 'package:quran_memorization_helper/tilawa/recitation.dart';
import 'package:quran_memorization_helper/tilawa/voice_search.dart';
import 'package:quran_memorization_helper/widgets/search_dialog.dart';

import 'temp_path_provider.dart';

void main() {
  late TempPathProvider tempPath;
  late List<String> tokens;
  late List<int> surahStarts;
  late Reference ref;

  List<int> ayahPhonemes(int ayahIdx) {
    final lo = ref.ayahStart[ayahIdx];
    final hi = ref.ayahStart[ayahIdx + 1];
    return [
      for (int i = lo; i < hi; i++)
        if (ref.isBasmala[i] == 0) ref.ph[i],
    ];
  }

  setUpAll(() {
    tempPath = TempPathProvider.install('tilawa_voice_search_test_');
    QuranText.instance.loadData(Mushaf.Indopak16Line);
    final manifest =
        jsonDecode(File('assets/tilawa/lite-manifest.json').readAsStringSync())
            as Map<String, dynamic>;
    tokens =
        (manifest['tokens'] as String).runes.map(String.fromCharCode).toList();
    surahStarts = [for (int s = 0; s < 114; s++) toAbsoluteAyahOffset(s, 0)];
    final phonemesText = File(
      'assets/tilawa/phonemes-v3.txt',
    ).readAsStringSync();
    ref = Reference.buildFromText(phonemesText, tokens, surahStarts);
  });

  tearDownAll(() {
    tempPath.dispose();
  });

  group('VoiceSearcher', () {
    test('finds unique ayahs with exact matched word indices', () {
      final searcher = VoiceSearcher(ref, tokens);

      // Surah Al-Ikhlas 112:1 (قُلْ هُوَ اللَّهُ أَحَدٌ)
      final ikhlas1 = toAbsoluteAyahOffset(111, 0);
      final results = searcher.search(ayahPhonemes(ikhlas1));
      expect(results, isNotEmpty);
      expect(results.first.ayahIdx, ikhlas1);
      expect(results.first.cost, lessThan(0.05));
      expect(results.first.confidence, greaterThan(0.95));
      expect(results.first.matchedWords, [0, 1, 2, 3]);

      // Surah Al-Mulk 67:1
      final mulk1 = toAbsoluteAyahOffset(66, 0);
      final mulkResults = searcher.search(ayahPhonemes(mulk1));
      expect(mulkResults, isNotEmpty);
      expect(mulkResults.first.ayahIdx, mulk1);
      expect(mulkResults.first.cost, lessThan(0.05));
    });

    test('returns all occurrences of a repeated ayah in Surah:Ayah order', () {
      final searcher = VoiceSearcher(ref, tokens);

      // Surah Ar-Rahman 55:13 (فَبِأَيِّ آلَاءِ رَبِّكُمَا تُكَذِّبَانِ) — repeated 31 times in Surah 55.
      final rahman13 = toAbsoluteAyahOffset(54, 12);
      final results = searcher.search(ayahPhonemes(rahman13));

      final rahmanMatches =
          results.where((m) => surahForAyah(m.ayahIdx) == 54).toList();
      expect(rahmanMatches.length, 31);
      // Ties are sorted strictly ascending by ayahIdx.
      for (int i = 1; i < rahmanMatches.length; i++) {
        expect(
          rahmanMatches[i].ayahIdx,
          greaterThan(rahmanMatches[i - 1].ayahIdx),
        );
      }
    });

    test('skips inserted surah-header basmalas when searching Bismillah', () {
      final searcher = VoiceSearcher(ref, tokens);
      final fatiha1 = toAbsoluteAyahOffset(0, 0);
      final naml30 = toAbsoluteAyahOffset(26, 29);

      final results = searcher.search(ayahPhonemes(fatiha1));
      final matchedAyahs = results.map((m) => m.ayahIdx).toList();

      expect(matchedAyahs, contains(fatiha1));
      expect(matchedAyahs, contains(naml30));
      // Must NOT return the 112 surah-header basmalas.
      expect(results.length, lessThan(10));
    });

    test('handles phrases spanning consecutive ayahs', () {
      final searcher = VoiceSearcher(ref, tokens);
      final ikhlas1 = toAbsoluteAyahOffset(111, 0);
      final ikhlas2 = toAbsoluteAyahOffset(111, 1);

      final combined = [...ayahPhonemes(ikhlas1), ...ayahPhonemes(ikhlas2)];
      final results = searcher.search(combined);

      expect(results, isNotEmpty);
      expect(results.first.ayahIdx, ikhlas1);
      expect(results.first.spannedAyahs, containsAll([ikhlas1, ikhlas2]));
    });

    test('maps Tilawa word indices cleanly on 37:130 (Il-Yaseen split)', () {
      final searcher = VoiceSearcher(ref, tokens);
      final saffat130 = toAbsoluteAyahOffset(36, 129);

      final results = searcher.search(ayahPhonemes(saffat130));
      expect(results, isNotEmpty);
      expect(results.first.ayahIdx, saffat130);
      for (final w in results.first.matchedWords) {
        expect(
          QuranText.instance.ayahContainsWordIndex(saffat130, w),
          isTrue,
          reason: 'Word index $w must be valid in app Mushaf text for 37:130',
        );
      }
    });

    test('matches single small words including isolated waqf forms', () {
      final idOf = {for (int i = 0; i < tokens.length; i++) tokens[i]: i + 1};
      List<int> phOf(String s) => [
        for (final ch in s.runes.map(String.fromCharCode)) idOf[ch]!,
      ];
      final searcher = VoiceSearcher(ref, tokens);

      // Tiny 3-phoneme word: قُلْ (`قuل`)
      final qulResults = searcher.search(phOf('قuل'));
      expect(qulResults, isNotEmpty);
      expect(qulResults.first.cost, lessThan(0.05));
      expect(qulResults.first.matchedWords.length, 1);

      // 4-phoneme single word: مُوسَىٰ (`مUسA`)
      final musaResults = searcher.search(phOf('مUسA'));
      expect(musaResults, isNotEmpty);
      expect(musaResults.first.cost, lessThan(0.05));

      // Isolated waqf definite noun with leading hamzatul-wasl:
      // spoken `ءaلخaلق` matching mid-ayah `لخaلقa` (e.g. 30:11 / 30:27).
      final khalqResults = searcher.search(phOf('ءaلخaلق'));
      expect(khalqResults, isNotEmpty);
      expect(
        khalqResults.any((m) => m.ayahIdx == toAbsoluteAyahOffset(29, 10)),
        isTrue,
        reason: 'Isolated waqf ءaلخaلق should match 30:11 (الْخَلْقَ)',
      );

      // Isolated ta-marbuta waqf: spoken `ءaسAعaه` matching `سAعaتu` (e.g. 30:55).
      final saahResults = searcher.search(phOf('ءaسAعaه'));
      expect(saahResults, isNotEmpty);
      expect(
        saahResults.any((m) => m.ayahIdx == toAbsoluteAyahOffset(29, 54)),
        isTrue,
        reason: 'Isolated waqf ءaسAعaه should match 30:55 (السَّاعَةُ)',
      );

      // Short 2-word phrase (6 phonemes): قُلْ هُوَ (`قuلهuوa`) -> 112:1.
      final qulHuwa = searcher.search(phOf('قuلهuوa'));
      expect(qulHuwa, isNotEmpty);
      expect(
        qulHuwa.any((m) => m.ayahIdx == toAbsoluteAyahOffset(111, 0)),
        isTrue,
      );
    });

    test('rejects too-short queries and unrelated random phoneme noise', () {
      final searcher = VoiceSearcher(ref, tokens);
      final ikhlas1 = toAbsoluteAyahOffset(111, 0);

      // Too short (< minQueryPhonemes, i.e. 1 phoneme).
      expect(searcher.search(ayahPhonemes(ikhlas1).sublist(0, 1)), isEmpty);

      // Random noise sequence.
      final noise = [
        for (int i = 0; i < 36; i++) ((i * 7 + 3) % tokens.length) + 1,
      ];
      expect(searcher.search(noise), isEmpty);
    });

    test('incremental push() matches golden Fatiha and Al-Mulk recordings', () {
      final idOf = {for (int i = 0; i < tokens.length; i++) tokens[i]: i + 1};

      void checkGolden(String path, int expectedSurahIdx) {
        final f = File(path);
        if (!f.existsSync()) return;
        final g = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
        final phList = g['phonemes'] as List;

        final ids = <int>[];
        for (final entry in phList) {
          final p = (entry as List)[0] as String;
          if (p == '|' || p == '~') continue;
          final id = idOf[p];
          if (id != null) ids.add(id);
        }

        // Feed the first ~45 phonemes (first ~2 ayahs) in small batches.
        final searcher = VoiceSearcher(ref, tokens);
        final limit = ids.length < 45 ? ids.length : 45;
        for (int i = 0; i < limit; i += 5) {
          final end = (i + 5).clamp(0, limit);
          searcher.push(ids.sublist(i, end));
        }

        expect(searcher.matches, isNotEmpty);
        expect(surahForAyah(searcher.matches.first.ayahIdx), expectedSurahIdx);
      }

      checkGolden('tilawa_spike/golden/golden_fatiha.json', 0);
      checkGolden('tilawa_spike/golden/golden_mulk.json', 66);
    });
  });

  group('VoiceSearch UI', () {
    testWidgets('SearchDialog offers voice search button on supported platforms', (
      tester,
    ) async {
      SearchDialogResult? result;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) {
                return ElevatedButton(
                  onPressed: () async {
                    result = await showDialog<SearchDialogResult>(
                      context: context,
                      builder: (_) => const SearchDialog(),
                    );
                  },
                  child: const Text('Open'),
                );
              },
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();

      if (Recitation.isSupported) {
        expect(find.byIcon(Icons.mic), findsOneWidget);
        await tester.tap(find.byIcon(Icons.mic));
        await tester.pumpAndSettle();
        expect(result, isNotNull);
        expect(result!.voiceSearch, isTrue);
      }
    });

    testWidgets(
      'VoiceSearchPage waits for silence to submit query (including single short word), clears, previews, and jumps to page',
      (tester) async {
        final model = ParaAyatModel();
        final controller = VoiceSearchController();
        final searcher = VoiceSearcher(ref, tokens);
        controller.debugAttachSearcher(searcher);

        final ikhlas1 = toAbsoluteAyahOffset(111, 0);
        final expectedPage = pageForWord(ikhlas1, 0);
        int? poppedPage;
        ReadOnlyQuranPageArgs? previewArgs;

        await tester.pumpWidget(
          MaterialApp(
            onGenerateRoute: (settings) {
              if (settings.name == goToPageModal) {
                previewArgs = settings.arguments as ReadOnlyQuranPageArgs;
                return MaterialPageRoute(
                  builder: (_) => const Scaffold(body: Text('PreviewMock')),
                );
              }
              return null;
            },
            home: Builder(
              builder: (context) {
                return ElevatedButton(
                  onPressed: () async {
                    poppedPage = await Navigator.of(context).push<int>(
                      MaterialPageRoute(
                        builder:
                            (_) => VoiceSearchPage(
                              VoiceSearchPageArgs(model: model),
                              controller: controller,
                              autoStart: false,
                            ),
                      ),
                    );
                  },
                  child: const Text('Launch'),
                );
              },
            ),
          ),
        );

        await tester.tap(find.text('Launch'));
        await tester.pumpAndSettle();

        expect(find.text('Voice Search'), findsOneWidget);
        expect(find.text('Recite a word or phrase'), findsOneWidget);

        // Push phonemes of Surah Al-Ikhlas 112:1 -> buffered while speaking
        // (no premature results until silence).
        controller.debugPushPhonemes(ayahPhonemes(ikhlas1));
        await tester.pump();
        expect(find.textContaining('Al-Ikhlas:1'), findsNothing);
        expect(
          find.text('Listening… pause when finished to search'),
          findsOneWidget,
        );

        // Once silence elapses, search commits and stops listening.
        await tester.pump(VoiceSearchController.silenceSubmitDuration);
        await tester.pump();

        expect(controller.isListening, isFalse);
        expect(find.textContaining('Al-Ikhlas:1'), findsOneWidget);
        expect(find.text('100%'), findsOneWidget);
        expect(find.byIcon(Icons.shortcut), findsOneWidget);

        // Tapping the card previews in goToPageModal with highlighted ayah.
        await tester.tap(find.textContaining('Al-Ikhlas:1'));
        await tester.pumpAndSettle();
        expect(find.text('PreviewMock'), findsOneWidget);
        expect(previewArgs, isNotNull);
        expect(previewArgs!.page, expectedPage);
        expect(previewArgs!.ayahsToHighlight, contains(ikhlas1));

        // Return from preview; results are still preserved.
        Navigator.of(tester.element(find.text('PreviewMock'))).pop();
        await tester.pumpAndSettle();
        expect(find.textContaining('Al-Ikhlas:1'), findsOneWidget);

        // Tapping Clear resets matches.
        await tester.tap(find.text('Clear'));
        await tester.pump();
        expect(find.textContaining('Al-Ikhlas:1'), findsNothing);

        // Re-attach listening state and speak ONE small 3-phoneme word (`قُلْ`),
        // then pause -> silence submits and finds matches.
        final idOf = {for (int i = 0; i < tokens.length; i++) tokens[i]: i + 1};
        controller.debugAttachSearcher(VoiceSearcher(ref, tokens));
        controller.debugPushPhonemes([idOf['ق']!, idOf['u']!, idOf['ل']!]);
        await tester.pump();
        expect(controller.matches, isEmpty);
        await tester.pump(VoiceSearchController.silenceSubmitDuration);
        await tester.pump();
        expect(controller.matches, isNotEmpty);
        expect(controller.isListening, isFalse);

        // Re-attach, push Al-Ikhlas 112:1, tap Stop manually -> commits immediately,
        // then tap shortcut button -> pops with exact Mushaf page.
        controller.debugAttachSearcher(VoiceSearcher(ref, tokens));
        controller.debugPushPhonemes(ayahPhonemes(ikhlas1));
        await tester.pump();
        await tester.tap(find.text('Stop'));
        await tester.pump();
        expect(find.textContaining('Al-Ikhlas:1'), findsOneWidget);

        await tester.tap(find.byIcon(Icons.shortcut));
        await tester.pumpAndSettle();

        expect(poppedPage, expectedPage);

        controller.dispose();
        model.timer?.cancel();
      },
    );
  });
}
