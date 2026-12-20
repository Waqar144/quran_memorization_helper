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

  test('WordFollower defers v5 queuing until nextWord completes, and clamps when flushed mid-nextWord', () {
    // Surah 30:55 (`وَيَوْمَ تَقُومُ السَّاعَةُ يُقْسِمُ...`): word 2 is
    // `السَّاعَةُ` (`سAعaتu`) followed immediately by 7-phoneme `يُقْسِمُ`
    // (`يuقسiمu`). During continuous recitation, v5 queuing defers until
    // `يُقْسِمُ` completes so `targetIds` brackets `prev | cur | next` cleanly.
    // If the reciter pauses/stops mid-`يُقْسِمُ`, the flushed unbracketed crop
    // clamps `cropEndFrame40` near `nextWord`'s onset.
    final rum55 = toAbsoluteAyahOffset(29, 54); // 30:55 == 3463
    final start = ref.ayahStart[rum55 - 1];
    final end = ref.ayahStart[rum55 + 1];

    // 1. Continuous recitation: nextWord finishes and is bracketed in targetIds.
    final fCont = WordFollower(
      ref,
      tokens,
      hintAyah: rum55 - 1,
      hintEndAyah: rum55 + 2,
      enableMistakeDetection: true,
    );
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
      fCont.push(ids, frames: frames);
    }
    final w2Key = WordFollower.wordKey(rum55, 2);
    final contSite = fCont.pendingVerifierSites.firstWhere(
      (s) => s.wordKey == w2Key,
    );
    expect(
      contSite.targetIds.length,
      greaterThan(contSite.curStart + contSite.curLen),
      reason: 'Deferred site should bracket completed nextWord (يُقْسِمُ)',
    );

    // 2. Pause mid-nextWord (after 5 phonemes of `يُقْسِمُ`): flushed unbracketed
    //    site must still clamp `cropEndFrame40 <= w3MinFrame`.
    final fMid = WordFollower(
      ref,
      tokens,
      hintAyah: rum55 - 1,
      hintEndAyah: rum55 + 2,
      enableMistakeDetection: true,
    );
    int w3Count = 0;
    int stopAt = end;
    for (int k = start; k < end; k++) {
      if (ref.isBasmala[k] == 0 && ref.ayahOf[k] == rum55 && ref.wordOf[k] == 3) {
        w3Count++;
        if (w3Count == 5) {
          stopAt = k + 1;
          break;
        }
      }
    }
    frame = 10;
    int? w2MaxFrame;
    int? w3MinFrame;
    for (int i = start; i < stopAt; i += 4) {
      final chunkEnd = (i + 4 < stopAt) ? i + 4 : stopAt;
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
      fMid.push(ids, frames: frames);
    }
    fMid.verifyAtPause();

    final midSite = fMid.pendingVerifierSites.firstWhere(
      (s) => s.wordKey == w2Key,
    );
    expect(w2MaxFrame, isNotNull);
    expect(w3MinFrame, isNotNull);
    expect(
      midSite.curStart + midSite.curLen,
      equals(midSite.targetIds.length),
      reason: 'Paused mid-nextWord site should remain unbracketed',
    );
    expect(
      midSite.cropEndFrame40,
      lessThanOrEqualTo(w3MinFrame!),
      reason: 'Unbracketed crop tail must not bleed +6 frames into nextWord',
    );
    expect(midSite.cropEndFrame40, greaterThan(w2MaxFrame!));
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
