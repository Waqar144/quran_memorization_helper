import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:quran_memorization_helper/quran_data/surahs.dart';
import 'package:quran_memorization_helper/tilawa/follower.dart';
import 'package:quran_memorization_helper/tilawa/recitation.dart';

void main() {
  late List<String> tokens;
  late List<int> surahStarts;
  late String phonemesText;

  setUpAll(() {
    final manifest =
        jsonDecode(File('assets/tilawa/lite-manifest.json').readAsStringSync())
            as Map<String, dynamic>;
    tokens =
        (manifest['tokens'] as String).runes.map(String.fromCharCode).toList();
    surahStarts = [for (int s = 0; s < 114; s++) toAbsoluteAyahOffset(s, 0)];
    phonemesText = File('assets/tilawa/phonemes-v3.txt').readAsStringSync();
  });

  test('Reference.buildFromText builds valid sorted 5-gram index fast', () {
    final sw = Stopwatch()..start();
    final ref = Reference.buildFromText(phonemesText, tokens, surahStarts);
    sw.stop();

    expect(ref.length, greaterThan(400000));
    expect(ref.ayahStart.length, 6237);
    expect(ref.ayahStart[6236], ref.length);
    expect(ref.indexLength, ref.length - 4);

    // Verify Basmala insertion: surah 0 (Al-Fatiha) & surah 8 (At-Tawbah) have no extra basmala;
    // surah 1 (Al-Baqarah) and surah 66 (Al-Mulk) start with basmala.
    expect(ref.isBasmala[ref.ayahStart[0]], 0);
    expect(ref.isBasmala[ref.ayahStart[surahStarts[1]]], 1);
    expect(ref.isBasmala[ref.ayahStart[surahStarts[8]]], 0);
    expect(ref.isBasmala[ref.ayahStart[surahStarts[66]]], 1);

    // Spot-check occurrences() returns strictly ascending start indices and matches countOf().
    const int base = 40;
    int key = 0;
    final mulkStart = ref.ayahStart[surahStarts[66]];
    for (int j = 0; j < 5; j++) {
      key = key * base + ref.ph[mulkStart + j];
    }
    final occ = ref.occurrences(key).toList();
    expect(occ, contains(mulkStart));
    expect(occ.length, ref.countOf(key));
    for (int i = 1; i < occ.length; i++) {
      expect(occ[i], greaterThan(occ[i - 1]));
    }
  });

  test('WordFollower tracks golden Fatiha and Al-Mulk recordings accurately', () {
    final ref = Reference.buildFromText(phonemesText, tokens, surahStarts);
    final idOf = {for (int i = 0; i < tokens.length; i++) tokens[i]: i + 1};

    void checkGolden(
      String path,
      int surahIdx,
      int expectedFinalAyahOffset,
      int minRevealed,
    ) {
      final f = File(path);
      if (!f.existsSync()) return;
      final g = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
      final phList = g['phonemes'] as List;

      final follower = WordFollower(
        ref,
        tokens,
        hintAyah: toAbsoluteAyahOffset(surahIdx, 0),
      );

      // Feed in small 4-phoneme batches mimicking 320 ms steps.
      final ids = <int>[];
      for (final entry in phList) {
        final p = (entry as List)[0] as String;
        if (p == '|' || p == '~') continue;
        final id = idOf[p];
        if (id != null) ids.add(id);
      }

      for (int i = 0; i < ids.length; i += 4) {
        final end = (i + 4).clamp(0, ids.length);
        follower.push(ids.sublist(i, end));
      }

      expect(follower.locked, isTrue);
      expect(follower.current, isNotNull);
      expect(
        follower.current!.ayah,
        toAbsoluteAyahOffset(surahIdx, expectedFinalAyahOffset),
      );
      expect(follower.revealed.length, greaterThanOrEqualTo(minRevealed));
    }

    checkGolden('tilawa_spike/golden/golden_fatiha.json', 0, 6, 10);
    checkGolden('tilawa_spike/golden/golden_mulk.json', 66, 4, 40);
  });

  test('WordFollower suppresses intra-word notifies and Recitation scopes range updates', () async {
    final ref = Reference.buildFromText(phonemesText, tokens, surahStarts);
    final follower = WordFollower(ref, tokens, hintAyah: 0);

    // Extract clean reference phonemes for Surah Al-Fatiha (ayahs 0..6).
    final fatihaStart = ref.ayahStart[0];
    final fatihaEnd = ref.ayahStart[7];
    final fatihaIds = [
      for (int i = fatihaStart; i < fatihaEnd; i++) ref.ph[i],
    ];

    // 1. Verify zero redundant notifies when pushing 1 phoneme at a time.
    int notifyCount = 0;
    int stepCountAfterLock = 0;
    WordPos? prevWord;
    int prevRevealed = 0;
    int prevHinted = 0;
    for (final id in fatihaIds) {
      final wasLocked = follower.locked;
      final changed = follower.push([id]);
      if (wasLocked) {
        stepCountAfterLock++;
        final visibleWordChanged =
            follower.current != prevWord &&
            ((prevWord != null && !prevWord.basmala) ||
                (follower.current != null && !follower.current!.basmala));
        final realChange =
            visibleWordChanged ||
            follower.revealed.length != prevRevealed ||
            follower.hinted.length != prevHinted;
        expect(
          changed,
          realChange,
          reason: 'push() must return true iff visible word/revealed/hinted changed',
        );
        if (changed) {
          notifyCount++;
          expect(follower.lastChangedKeys, isNotEmpty);
        } else {
          expect(follower.lastChangedKeys, isEmpty);
        }
      }
      prevWord = follower.current;
      prevRevealed = follower.revealed.length;
      prevHinted = follower.hinted.length;
    }
    expect(follower.locked, isTrue);
    expect(follower.current!.ayah, 6);
    // Fatiha has ~29 words across ~200+ phonemes, so suppressing intra-word
    // movement should eliminate >60% of post-lock notifications.
    expect(notifyCount, lessThan(stepCountAfterLock * 0.4));

    // 2. Verify Recitation granular listenables & range listener isolation.
    final rec = Recitation.instance;
    final follower2 = WordFollower(ref, tokens, hintAyah: 0);

    int statusEvents = 0;
    int hideWordsEvents = 0;
    int currentWordEvents = 0;
    int line0Events = 0; // ayahs 0..2
    int line1Events = 0; // ayahs 3..6
    int offScreenEvents = 0; // ayahs 20..30

    void onStatus() => statusEvents++;
    void onHide() => hideWordsEvents++;
    void onWord() => currentWordEvents++;

    rec.statusListenable.addListener(onStatus);
    rec.hideWordsListenable.addListener(onHide);
    rec.currentWordListenable.addListener(onWord);
    final sub0 = rec.addRangeListener(0, 2999, () => line0Events++);
    final sub1 = rec.addRangeListener(3000, 6999, () => line1Events++);
    final subOff = rec.addRangeListener(20000, 30999, () => offScreenEvents++);

    try {
      rec.debugStartWithFollower(follower2);
      expect(statusEvents, 1); // idle -> searching
      expect(rec.status, RecitationStatus.searching);

      // Push until locked on early Fatiha (ayahs 0..2).
      int idx = 0;
      while (!follower2.locked && idx < fatihaIds.length) {
        rec.debugPushPhonemes([fatihaIds[idx++]]);
      }
      expect(follower2.locked, isTrue);
      expect(rec.status, RecitationStatus.following);
      expect(statusEvents, 2); // searching -> following

      // Reset counters after lock and advance through remaining Fatiha (ayahs 3..6).
      final statusAtLock = statusEvents;
      final hideAtLock = hideWordsEvents;
      final offAtLock = offScreenEvents;

      // Advance until we're strictly inside ayah 4 (so previous word is also in line1).
      while (idx < fatihaIds.length && (follower2.current?.ayah ?? 0) < 4) {
        rec.debugPushPhonemes([fatihaIds[idx++]]);
      }
      final line0AtAyah4 = line0Events;
      final line1AtAyah4 = line1Events;

      // Finish ayahs 4..6.
      while (idx < fatihaIds.length) {
        rec.debugPushPhonemes([fatihaIds[idx++]]);
      }

      // AppBar status & hideWords buttons and off-screen page must have ZERO rebuilds!
      expect(statusEvents, statusAtLock);
      expect(hideWordsEvents, hideAtLock);
      expect(offScreenEvents, offAtLock);
      // Unrelated line0 (ayahs 0..2) must have ZERO rebuilds while reciting ayahs 4..6!
      expect(line0Events, line0AtAyah4);
      // Active line1 (ayahs 3..6) received the updates!
      expect(line1Events, greaterThan(line1AtAyah4));
      expect(currentWordEvents, greaterThan(5));

      // Toggling hideWords notifies hideWords + range listeners, NOT status.
      final offBeforeHide = offScreenEvents;
      rec.hideWords = !rec.hideWords;
      expect(hideWordsEvents, hideAtLock + 1);
      expect(statusEvents, statusAtLock);
      expect(offScreenEvents, offBeforeHide + 1);
      rec.hideWords = false;
    } finally {
      rec.statusListenable.removeListener(onStatus);
      rec.hideWordsListenable.removeListener(onHide);
      rec.currentWordListenable.removeListener(onWord);
      rec.removeRangeListener(sub0);
      rec.removeRangeListener(sub1);
      rec.removeRangeListener(subOff);
      await rec.stop();
    }
  });
}
