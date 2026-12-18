import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:quran_memorization_helper/models/ayat.dart';
import 'package:quran_memorization_helper/models/settings.dart';
import 'package:quran_memorization_helper/quran_data/quran_text.dart';
import 'package:quran_memorization_helper/quran_data/surahs.dart';
import 'package:quran_memorization_helper/tilawa/follower.dart';
import 'package:quran_memorization_helper/tilawa/native_engine.dart';
import 'package:quran_memorization_helper/tilawa/recitation.dart';
import 'package:quran_memorization_helper/widgets/recitation_review_sheet.dart';

import 'temp_path_provider.dart';

void main() {
  late TempPathProvider tempPath;
  late Reference ref;
  late List<String> tokens;

  setUpAll(() {
    tempPath = TempPathProvider.install('word_verifier_test_');
    QuranText.instance.loadData(Mushaf.Indopak16Line);
    final manifest =
        jsonDecode(File('assets/tilawa/lite-manifest.json').readAsStringSync())
            as Map<String, dynamic>;
    tokens =
        (manifest['tokens'] as String).runes.map(String.fromCharCode).toList();
    final surahStarts = [
      for (int s = 0; s < 114; s++) toAbsoluteAyahOffset(s, 0),
    ];
    ref = Reference.buildFromText(
      File('assets/tilawa/phonemes-v3.txt').readAsStringSync(),
      tokens,
      surahStarts,
    );
  });

  tearDownAll(() {
    tempPath.dispose();
  });

  test('WordFollower queues CompletedWordSite with frame bounds for clean words', () {
    final f = WordFollower(
      ref,
      tokens,
      hintAyah: 0,
      hintEndAyah: 6,
      enableMistakeDetection: true,
    );

    // Stream clean Al-Fatiha ayahs 1..3 phoneme-by-phoneme with synthetic 40 ms frames.
    final start = ref.ayahStart[0];
    final end = ref.ayahStart[3];
    int frame = 10;
    for (int i = start; i < end; i += 4) {
      final chunkEnd = (i + 4 < end) ? i + 4 : end;
      final ids = <int>[];
      final frames = <int>[];
      for (int k = i; k < chunkEnd; k++) {
        ids.add(ref.ph[k]);
        frames.add(frame);
        frame += 2;
      }
      f.push(ids, frames: frames);
    }
    f.verifyAtPause();

    expect(f.locked, isTrue);
    expect(f.mistakes, isEmpty);
    expect(f.pendingVerifierSites, isNotEmpty);

    // Every queued site has valid frame bounds, non-empty targetIds, and unique wordKeys.
    final seenKeys = <int>{};
    for (final site in f.pendingVerifierSites) {
      expect(seenKeys.add(site.wordKey), isTrue);
      expect(site.cropEndFrame40, greaterThan(site.cropStartFrame40));
      expect(site.curLen, greaterThan(0));
      expect(site.curStart + site.curLen, lessThanOrEqualTo(site.targetIds.length));
    }
  });

  test('WordFollower clamps cropEndFrame40 when nextWord is not bracketed in targetIds', () {
    // Surah 30:55 (`وَيَوْمَ تَقُومُ السَّاعَةُ يُقْسِمُ...`): word 2 is
    // `السَّاعَةُ` (`سAعaتu`) followed immediately by 7-phoneme `يُقْسِمُ`
    // (`يuقسiمu`). When verification triggers at 5 phonemes of lookahead,
    // `يُقْسِمُ` is not full yet (`useNext == false`), so cropEndFrame40 must
    // be clamped near nextWord's onset instead of blindly adding +6 frames.
    final rum55 = toAbsoluteAyahOffset(29, 54); // 30:55 == 3463
    final f = WordFollower(
      ref,
      tokens,
      hintAyah: rum55 - 1,
      hintEndAyah: rum55 + 2,
      enableMistakeDetection: true,
    );

    final start = ref.ayahStart[rum55 - 1];
    final end = ref.ayahStart[rum55 + 1];
    int frame = 10;
    int? w2MaxFrame;
    int? w3MinFrame;
    for (int i = start; i < end; i += 4) {
      final chunkEnd = (i + 4 < end) ? i + 4 : end;
      final ids = <int>[];
      final frames = <int>[];
      for (int k = i; k < chunkEnd; k++) {
        ids.add(ref.ph[k]);
        frames.add(frame);
        if (ref.isBasmala[k] == 0 && ref.ayahOf[k] == rum55) {
          if (ref.wordOf[k] == 2) w2MaxFrame = frame;
          if (ref.wordOf[k] == 3) w3MinFrame ??= frame;
        }
        frame += 2;
      }
      f.push(ids, frames: frames);
    }

    final w2Key = WordFollower.wordKey(rum55, 2);
    final site = f.pendingVerifierSites.firstWhere((s) => s.wordKey == w2Key);
    expect(w2MaxFrame, isNotNull);
    expect(w3MinFrame, isNotNull);
    expect(
      site.curStart + site.curLen,
      equals(site.targetIds.length),
      reason: 'nextWord (يُقْسِمُ) should not be included in targetIds yet',
    );
    expect(
      site.cropEndFrame40,
      lessThanOrEqualTo(w3MinFrame!),
      reason: 'Unbracketed crop tail must not bleed +6 frames into nextWord',
    );
    expect(site.cropEndFrame40, greaterThan(w2MaxFrame!));
  });

  testWidgets('Verifier slip label surfaces in session summary and RecitationReviewSheet', (
    tester,
  ) async {
    final f = WordFollower(
      ref,
      tokens,
      hintAyah: 0,
      hintEndAyah: 6,
      enableMistakeDetection: true,
    );
    final key = WordFollower.wordKey(1, 0);
    final iId = tokens.indexOf('i') + 1;
    final aId = tokens.indexOf('a') + 1;
    final bigAId = tokens.indexOf('A') + 1;
    final haId = tokens.indexOf('ح') + 1;
    final hId = tokens.indexOf('ه') + 1;

    final svLabel =
        WordVerifyResult(
          status: 1,
          slipClass: TilawaSlipClass.shortVowel,
          phonemeIndex: 1,
          expectedId: iId,
          observedId: aId,
          llr: 8.5,
          inferUs: 3000,
        ).formatLabel(tokens);
    expect(svLabel, 'Tashkeel (Kasra → Fatha)');

    expect(
      WordVerifyResult(
        status: 1,
        slipClass: TilawaSlipClass.vowelLength,
        phonemeIndex: 2,
        expectedId: bigAId,
        observedId: aId,
        llr: 7.5,
        inferUs: 3000,
      ).formatLabel(tokens),
      'Shortened madd',
    );
    expect(
      WordVerifyResult(
        status: 1,
        slipClass: TilawaSlipClass.vowelLength,
        phonemeIndex: 2,
        expectedId: aId,
        observedId: bigAId,
        llr: 7.5,
        inferUs: 3000,
      ).formatLabel(tokens),
      'Extra madd',
    );
    expect(
      WordVerifyResult(
        status: 1,
        slipClass: TilawaSlipClass.consonant,
        phonemeIndex: 2,
        expectedId: haId,
        observedId: hId,
        llr: 8.0,
        inferUs: 3000,
      ).formatLabel(tokens),
      'Letter (\u2066ح\u2069 → \u2066ه\u2069)',
    );

    expect(
      f.recordVerifierSlip(
        key,
        'verifier:${TilawaSlipClass.shortVowel.triggerSuffix}',
        label: svLabel,
      ),
      isTrue,
    );
    // Duplicate slip on same word is ignored.
    expect(
      f.recordVerifierSlip(key, 'verifier:short_vowel', label: svLabel),
      isFalse,
    );

    final summary = Recitation.buildSessionSummary(f);
    expect(summary.items.length, 1);
    expect(summary.items.first.isMistake, isTrue);
    expect(summary.items.first.slipLabel, 'Tashkeel (Kasra → Fatha)');

    final model = ParaAyatModel();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: RecitationReviewSheet(summary: summary, paraModel: model),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('Tashkeel (Kasra → Fatha)'), findsOneWidget);
    model.timer?.cancel();
  });

  test('Settings persists enableWordVerifier and enableSimilarLetterCheck flags', () {
    final prevV = Settings.instance.enableWordVerifier;
    final prevC = Settings.instance.enableSimilarLetterCheck;
    addTearDown(() {
      Settings.instance.enableWordVerifier = prevV;
      Settings.instance.enableSimilarLetterCheck = prevC;
      Settings.instance.timer?.cancel();
    });

    Settings.instance.enableWordVerifier = true;
    Settings.instance.enableSimilarLetterCheck = true;
    final json = Settings.instance.toJson();
    expect(json['enableWordVerifier'], isTrue);
    expect(json['enableSimilarLetterCheck'], isTrue);

    Settings.instance.initFromJson({
      'enableWordVerifier': false,
      'enableSimilarLetterCheck': false,
    });
    expect(Settings.instance.enableWordVerifier, isFalse);
    expect(Settings.instance.enableSimilarLetterCheck, isFalse);

    Settings.instance.initFromJson({
      'enableWordVerifier': true,
      'enableSimilarLetterCheck': true,
    });
    expect(Settings.instance.enableWordVerifier, isTrue);
    expect(Settings.instance.enableSimilarLetterCheck, isTrue);
  });
}
