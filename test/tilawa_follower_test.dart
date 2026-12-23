import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:quran_memorization_helper/models/settings.dart';
import 'package:quran_memorization_helper/quran_data/fifteen_line_indopak_layout.dart';
import 'package:quran_memorization_helper/quran_data/fifteen_line_uthmani_layout.dart';
import 'package:quran_memorization_helper/quran_data/sixteen_line_indopak_layout.dart';
import 'package:quran_memorization_helper/quran_data/surahs.dart';
import 'package:quran_memorization_helper/quran_data/thirteen_line_indopak_layout.dart';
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

  test('WordFollower initial search resists false locks, prioritizes page, and confirms jumps', () {
    final ref = Reference.buildFromText(phonemesText, tokens, surahStarts);
    final idOf = {for (int i = 0; i < tokens.length; i++) tokens[i]: i + 1};

    // 1. Does NOT lock on short (<16 phonemes) or noisy/unrelated phoneme streams.
    final noisyFollower = WordFollower(
      ref,
      tokens,
      hintAyah: 0,
      hintEndAyah: 6,
    );
    final noiseIds = [
      for (int i = 0; i < 40; i++) ((i * 7 + 3) % tokens.length) + 1,
    ];
    for (int i = 0; i < noiseIds.length; i += 4) {
      noisyFollower.push(noiseIds.sublist(i, (i + 4).clamp(0, noiseIds.length)));
    }
    expect(noisyFollower.locked, isFalse);

    // 2. Does NOT lock prematurely on an inter-surah basmala before the surah's first word.
    final ikhlasAyah = toAbsoluteAyahOffset(111, 0); // Surah 112 (Al-Ikhlas)
    final basmalaOnlyStart = ref.ayahStart[ikhlasAyah];
    int basmalaOnlyEnd = basmalaOnlyStart;
    while (basmalaOnlyEnd < ref.length && ref.isBasmala[basmalaOnlyEnd] == 1) {
      basmalaOnlyEnd++;
    }
    final basmalaFollower = WordFollower(
      ref,
      tokens,
      hintAyah: toAbsoluteAyahOffset(108, 0), // Juz Amma multi-surah page
      hintEndAyah: toAbsoluteAyahOffset(113, 5),
    );
    for (int i = basmalaOnlyStart; i < basmalaOnlyEnd; i += 4) {
      basmalaFollower.push([
        for (int j = i; j < (i + 4).clamp(0, basmalaOnlyEnd); j++) ref.ph[j],
      ]);
    }
    expect(basmalaFollower.locked, isFalse);

    // Once Al-Ikhlas ayah 1-2 follow the basmala, it locks accurately on Al-Ikhlas!
    final ikhlasEnd = ref.ayahStart[ikhlasAyah + 2];
    for (int i = basmalaOnlyEnd; i < ikhlasEnd; i += 4) {
      basmalaFollower.push([
        for (int j = i; j < (i + 4).clamp(0, ikhlasEnd); j++) ref.ph[j],
      ]);
    }
    expect(basmalaFollower.locked, isTrue);
    expect(
      basmalaFollower.current!.ayah,
      inInclusiveRange(ikhlasAyah, ikhlasAyah + 2),
    );

    // 3. Off-page recitation (reading Fatiha page 0, reciting golden Al-Mulk):
    // waits past basmala, never false-locks on Fatiha, and locks accurately on Al-Mulk.
    final mulkFile = File('tilawa_spike/golden/golden_mulk.json');
    if (mulkFile.existsSync()) {
      final g = jsonDecode(mulkFile.readAsStringSync()) as Map<String, dynamic>;
      final phList = g['phonemes'] as List;
      final ids = <int>[];
      for (final entry in phList) {
        final p = (entry as List)[0] as String;
        if (p == '|' || p == '~') continue;
        final id = idOf[p];
        if (id != null) ids.add(id);
      }
      final offPageFollower = WordFollower(
        ref,
        tokens,
        hintAyah: 0,
        hintEndAyah: 6,
      );
      final mulkStartAyah = toAbsoluteAyahOffset(66, 0);
      final mulkEndAyah = toAbsoluteAyahOffset(66, 5);
      int? firstLockedAyah;
      for (int i = 0; i < ids.length; i += 4) {
        offPageFollower.push(ids.sublist(i, (i + 4).clamp(0, ids.length)));
        if (firstLockedAyah == null && offPageFollower.locked) {
          firstLockedAyah = offPageFollower.current!.ayah;
        }
      }
      expect(offPageFollower.locked, isTrue);
      expect(firstLockedAyah, inInclusiveRange(mulkStartAyah, mulkEndAyah));
      expect(offPageFollower.current!.ayah, toAbsoluteAyahOffset(66, 4));
    }

    // 4. Auto-unlock safeguard: if a fresh lock immediately stalls on unrelated
    // recitation, it unlocks cleanly and re-locks on the new surah.
    final yasinStartAyah = toAbsoluteAyahOffset(35, 0);
    final autoUnlockFollower = WordFollower(
      ref,
      tokens,
      hintAyah: 0,
      hintEndAyah: 6,
    );
    // Feed just enough of Fatiha to lock on ayah 0-1.
    final fatihaPrefixEnd = ref.ayahStart[2];
    for (
      int i = ref.ayahStart[0];
      i < fatihaPrefixEnd && !autoUnlockFollower.locked;
      i += 4
    ) {
      autoUnlockFollower.push([
        for (int j = i; j < (i + 4).clamp(0, fatihaPrefixEnd); j++) ref.ph[j],
      ]);
    }
    expect(autoUnlockFollower.locked, isTrue);
    expect(autoUnlockFollower.current!.ayah, inInclusiveRange(0, 2));

    // Immediately switch to Surah Yasin (ayahs 1..5) without advancing on Fatiha.
    final yasinStart = ref.ayahStart[yasinStartAyah + 1];
    final yasinEnd = ref.ayahStart[yasinStartAyah + 6];
    bool sawUnlock = false;
    int unlockAt = -1;
    for (int i = yasinStart; i < yasinEnd; i += 4) {
      autoUnlockFollower.push([
        for (int j = i; j < (i + 4).clamp(0, yasinEnd); j++) ref.ph[j],
      ]);
      if (!autoUnlockFollower.locked && !sawUnlock) {
        sawUnlock = true;
        unlockAt = i - yasinStart;
      }
    }
    expect(sawUnlock, isTrue);
    expect(
      autoUnlockFollower.locked,
      isTrue,
      reason:
          'unlockAt=$unlockAt total=${yasinEnd - yasinStart} lastCost=${autoUnlockFollower.lastCost}',
    );
    expect(
      autoUnlockFollower.current!.ayah,
      inInclusiveRange(yasinStartAyah + 1, yasinStartAyah + 6),
    );
  });

  test('Recitation.revealNextHint reveals successive words as hinted and notifies only affected line', () async {
    final ref = Reference.buildFromText(phonemesText, tokens, surahStarts);
    final follower = WordFollower(ref, tokens, hintAyah: 0, hintEndAyah: 6);
    final rec = Recitation.instance;

    int line0Events = 0;
    int offScreenEvents = 0;
    final sub0 = rec.addRangeListener(0, 6999, () => line0Events++);
    final subOff = rec.addRangeListener(20000, 30999, () => offScreenEvents++);

    try {
      rec.debugStartWithFollower(follower);
      // Before lock, hint returns null.
      expect(rec.revealNextHint(), isNull);

      // Lock on early Fatiha (ayah 0..1).
      final fatihaStart = ref.ayahStart[0];
      final fatihaPrefixEnd = ref.ayahStart[2];
      for (int i = fatihaStart; i < fatihaPrefixEnd && !follower.locked; i += 4) {
        rec.debugPushPhonemes([
          for (int j = i; j < (i + 4).clamp(0, fatihaPrefixEnd); j++) ref.ph[j],
        ]);
      }
      expect(follower.locked, isTrue);

      final line0Before = line0Events;
      final offBefore = offScreenEvents;

      final h1 = rec.revealNextHint();
      expect(h1, isNotNull);
      expect(rec.wordDisplay(h1!.ayah, h1.word), WordDisplay.hinted);
      expect(line0Events, line0Before + 1);
      expect(offScreenEvents, offBefore);

      // Tapping Hint again reveals the *next* word, not the same one.
      final h2 = rec.revealNextHint();
      expect(h2, isNotNull);
      expect(h2, isNot(h1));
      expect(rec.wordDisplay(h2!.ayah, h2.word), WordDisplay.hinted);
      expect(line0Events, line0Before + 2);
      expect(offScreenEvents, offBefore);
    } finally {
      rec.removeRangeListener(sub0);
      rec.removeRangeListener(subOff);
      await rec.stop();
    }
  });

  test('WordFollower allows ayah backtracking without marking mistakes when mistake detection is off', () {
    final ref = Reference.buildFromText(phonemesText, tokens, surahStarts);
    final follower = WordFollower(
      ref,
      tokens,
      hintAyah: 0,
      hintEndAyah: 6,
      enableMistakeDetection: false,
    );

    // Recite Fatiha ayahs 0..3 cleanly.
    final fatiha0to3End = ref.ayahStart[4];
    for (int i = ref.ayahStart[0]; i < fatiha0to3End; i += 4) {
      follower.push([
        for (int j = i; j < (i + 4).clamp(0, fatiha0to3End); j++) ref.ph[j],
      ]);
    }
    expect(follower.locked, isTrue);
    expect(follower.current!.ayah, 3);

    // Restart from ayah 2 ("الرَّحْمَٰنِ الرَّحِيمِ") and continue through ayah 4:
    // backtracking must follow cleanly and never mark mistakes.
    final restartStart = ref.ayahStart[2];
    final ayah4End = ref.ayahStart[5];
    for (int i = restartStart; i < ayah4End; i += 4) {
      follower.push([
        for (int j = i; j < (i + 4).clamp(0, ayah4End); j++) ref.ph[j],
      ]);
    }
    expect(follower.current!.ayah, 4);
    expect(follower.hinted, isEmpty);
    expect(follower.mistakes, isEmpty);
  });

  test('WordFollower mistake detection: zero false positives on golden audio and Hifz backtracking', () {
    final ref = Reference.buildFromText(phonemesText, tokens, surahStarts);
    final idOf = {for (int i = 0; i < tokens.length; i++) tokens[i]: i + 1};

    // 1. Clean golden Fatiha & Al-Mulk recordings must produce ZERO mistakes.
    for (final (path, surahIdx) in const [
      ('tilawa_spike/golden/golden_fatiha.json', 0),
      ('tilawa_spike/golden/golden_mulk.json', 66),
    ]) {
      final f = File(path);
      if (!f.existsSync()) continue;
      final g = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
      final phList = g['phonemes'] as List;
      final ids = <int>[];
      for (final entry in phList) {
        final p = (entry as List)[0] as String;
        if (p == '|' || p == '~') continue;
        final id = idOf[p];
        if (id != null) ids.add(id);
      }
      final follower = WordFollower(
        ref,
        tokens,
        hintAyah: toAbsoluteAyahOffset(surahIdx, 0),
        enableMistakeDetection: true,
      );
      for (int i = 0; i < ids.length; i += 4) {
        follower.push(ids.sublist(i, (i + 4).clamp(0, ids.length)));
      }
      expect(follower.locked, isTrue, reason: path);
      expect(
        follower.mistakes,
        isEmpty,
        reason: 'Clean golden recitation ($path) must have 0 false mistakes',
      );
    }

    // 2. Natural Hifz backtracking / ayah restart with mistake detection ON:
    // Recite Al-Mulk ayahs 0..2, restart ayah 2 from word 0, then backtrack to
    // ayah 1 and continue through ayah 3 -> must NOT flag any mistakes.
    final mulk0 = toAbsoluteAyahOffset(66, 0);
    final btFollower = WordFollower(
      ref,
      tokens,
      hintAyah: mulk0,
      hintEndAyah: mulk0 + 10,
      enableMistakeDetection: true,
    );
    void feedRange(int start, int end) {
      for (int i = start; i < end; i += 4) {
        btFollower.push([
          for (int j = i; j < (i + 4).clamp(0, end); j++) ref.ph[j],
        ]);
      }
    }

    feedRange(ref.ayahStart[mulk0], ref.ayahStart[mulk0 + 3]);
    expect(btFollower.locked, isTrue);
    expect(btFollower.current!.ayah, mulk0 + 2);

    // Restart ayah 2 from its beginning.
    feedRange(ref.ayahStart[mulk0 + 2], ref.ayahStart[mulk0 + 3]);
    // Backtrack to ayah 1 and continue through ayah 3.
    feedRange(ref.ayahStart[mulk0 + 1], ref.ayahStart[mulk0 + 4]);

    expect(btFollower.current!.ayah, mulk0 + 3);
    expect(btFollower.mistakes, isEmpty);
  });

  test('WordFollower detects skipped, substituted, and stalled words when enabled (and not when disabled)', () async {
    final ref = Reference.buildFromText(phonemesText, tokens, surahStarts);
    final mulk0 = toAbsoluteAyahOffset(66, 0);
    final mulk1 = mulk0 + 1;

    // Helper: phoneme span [start, end) of word `targetWord` in `ayah`.
    (int, int) wordSpan(int ayah, int targetWord) {
      int s = ref.ayahStart[ayah];
      final e = ref.ayahStart[ayah + 1];
      while (s < e && (ref.isBasmala[s] == 1 || ref.wordOf[s] != targetWord)) {
        s++;
      }
      int end = s;
      while (end < e && ref.isBasmala[end] == 0 && ref.wordOf[end] == targetWord) {
        end++;
      }
      return (s, end);
    }

    // Target word: Al-Mulk ayah 2 (mulk1), word 2 (الْمَوْتَ).
    final (ws, we) = wordSpan(mulk1, 2);
    expect(we - ws, greaterThanOrEqualTo(4));
    final targetKey = WordFollower.wordKey(mulk1, 2);

    // 1. Skipped word: recite mulk0 + mulk1 omitting word 2, then continue into mulk2.
    final skipStream = <int>[
      for (int i = ref.ayahStart[mulk0]; i < ws; i++) ref.ph[i],
      for (int i = we; i < ref.ayahStart[mulk0 + 3]; i++) ref.ph[i],
    ];
    final skipOn = WordFollower(
      ref,
      tokens,
      hintAyah: mulk0,
      enableMistakeDetection: true,
    );
    final skipOff = WordFollower(
      ref,
      tokens,
      hintAyah: mulk0,
      enableMistakeDetection: false,
    );
    int? detectedAtAyah;
    for (int i = 0; i < skipStream.length; i += 4) {
      final chunk = skipStream.sublist(i, (i + 4).clamp(0, skipStream.length));
      skipOn.push(chunk);
      skipOff.push(chunk);
      if (detectedAtAyah == null && skipOn.mistakes.contains(targetKey)) {
        detectedAtAyah = skipOn.current?.ayah;
      }
    }
    expect(skipOn.mistakes, contains(targetKey));
    expect(detectedAtAyah, mulk1, reason: 'Skipped word should be flagged while still in the same ayah (1-2 words ahead)');
    expect(skipOff.mistakes, isEmpty);

    // 2. Substituted word: replace word 2 of mulk1 with a clearly different word
    //    (first word of Surah Al-Fatiha ayah 2: "الْحَمْدُ"), then continue cleanly.
    final (wrongS, wrongE) = wordSpan(1, 0);
    final subStream = <int>[
      for (int i = ref.ayahStart[mulk0]; i < ws; i++) ref.ph[i],
      for (int i = wrongS; i < wrongE; i++) ref.ph[i],
      for (int i = we; i < ref.ayahStart[mulk0 + 3]; i++) ref.ph[i],
    ];
    final subOn = WordFollower(
      ref,
      tokens,
      hintAyah: mulk0,
      enableMistakeDetection: true,
    );
    for (int i = 0; i < subStream.length; i += 4) {
      subOn.push(subStream.sublist(i, (i + 4).clamp(0, subStream.length)));
    }
    expect(subOn.mistakes, contains(targetKey));

    // 3. Stall / wrong continuation: recite mulk0 cleanly, then unrelated phonemes
    //    (from Surah An-Nas: "قُلْ أَعُوذُ بِرَبِّ النَّاسِ") -> flags the next expected word in mulk1.
    final stallOn = WordFollower(
      ref,
      tokens,
      hintAyah: mulk0,
      enableMistakeDetection: true,
    );
    for (int i = ref.ayahStart[mulk0]; i < ref.ayahStart[mulk1]; i += 4) {
      stallOn.push([
        for (int j = i; j < (i + 4).clamp(0, ref.ayahStart[mulk1]); j++) ref.ph[j],
      ]);
    }
    expect(stallOn.locked, isTrue);
    final nas0 = toAbsoluteAyahOffset(113, 0);
    int nasStart = ref.ayahStart[nas0];
    while (ref.isBasmala[nasStart] == 1) {
      nasStart++;
    }
    final wrongCont = [
      for (int i = nasStart; i < nasStart + 20; i++) ref.ph[i],
    ];
    for (int i = 0; i < wrongCont.length; i += 4) {
      stallOn.push(wrongCont.sublist(i, (i + 4).clamp(0, wrongCont.length)));
    }
    expect(stallOn.mistakes, contains(WordFollower.wordKey(mulk1, 0)));

    // 4. Session summary via Recitation.stop() merges mistakes + hints & emits pending review.
    final rec = Recitation.instance;
    final sumFollower = WordFollower(
      ref,
      tokens,
      hintAyah: mulk0,
      enableMistakeDetection: true,
    );
    try {
      rec.debugStartWithFollower(sumFollower);
      for (int i = 0; i < skipStream.length; i += 4) {
        rec.debugPushPhonemes(
          skipStream.sublist(i, (i + 4).clamp(0, skipStream.length)),
        );
      }
      expect(rec.wordDisplay(mulk1, 2), WordDisplay.hinted);
      final hintedPos = rec.revealNextHint();
      expect(hintedPos, isNotNull);

      final summary = await rec.stop();
      expect(summary, isNotNull);
      expect(summary!.mistakeCount, greaterThanOrEqualTo(1));
      expect(summary.hintCount, 1);
      expect(
        summary.items.any(
          (i) => i.ayahIdx == mulk1 && i.wordIdx == 2 && i.isMistake,
        ),
        isTrue,
      );
      expect(rec.pendingReviewListenable.value, equals(summary));
      expect(rec.consumePendingReview(), equals(summary));
      expect(rec.pendingReviewListenable.value, isNull);
    } finally {
      await rec.stop(emitReview: false);
    }
  });

  test('WordFollower never skips ayahs or multi-word phrases and flags the exact divergence word', () {
    final ref = Reference.buildFromText(phonemesText, tokens, surahStarts);
    final mulk0 = toAbsoluteAyahOffset(66, 0);
    final mulk1 = mulk0 + 1;
    final mulk2 = mulk0 + 2;
    final mulk3 = mulk0 + 3;
    final mulk4 = mulk0 + 4;

    // 1a. Mutashabiha wrong next ayah: Al-Mulk:2 and Al-Mulk:3 both open with
    //     "الَّذِي خَلَقَ" (words 0..1). Reciting Al-Mulk:3 instead of Al-Mulk:2
    //     must NOT jump forward to Al-Mulk:3 — it stays at Al-Mulk:2 and flags
    //     word 2 ("الْمَوْتَ", exact divergence point).
    final skipAyahStream = <int>[
      for (int i = ref.ayahStart[mulk0]; i < ref.ayahStart[mulk1]; i++) ref.ph[i],
      for (int i = ref.ayahStart[mulk2]; i < ref.ayahStart[mulk2 + 1]; i++) ref.ph[i],
    ];
    final followerOn = WordFollower(
      ref,
      tokens,
      hintAyah: mulk0,
      enableMistakeDetection: true,
    );
    final followerOff = WordFollower(
      ref,
      tokens,
      hintAyah: mulk0,
      enableMistakeDetection: false,
    );
    for (int i = 0; i < skipAyahStream.length; i += 4) {
      final chunk = skipAyahStream.sublist(
        i,
        (i + 4).clamp(0, skipAyahStream.length),
      );
      followerOn.push(chunk);
      followerOff.push(chunk);
    }

    expect(followerOn.locked, isTrue);
    expect(followerOn.current!.ayah, mulk1, reason: 'Must never jump into mulk2');
    expect(followerOn.mistakes, equals({WordFollower.wordKey(mulk1, 2)}));
    expect(followerOff.current!.ayah, mulk1);
    expect(followerOff.mistakes, isEmpty);

    // 1b. Non-overlapping wrong next ayah: recite Al-Mulk:1..3, then recite
    //     Al-Mulk:5 ("وَلَقَدْ زَيَّنَّا...") instead of Al-Mulk:4 -> must NOT
    //     jump to Al-Mulk:5; stays at end of Al-Mulk:3 and flags word 0 of Al-Mulk:4!
    final skipAyah4Stream = <int>[
      for (int i = ref.ayahStart[mulk0]; i < ref.ayahStart[mulk3]; i++) ref.ph[i],
      for (int i = ref.ayahStart[mulk4]; i < ref.ayahStart[mulk4 + 1]; i++) ref.ph[i],
    ];
    final ayah4Follower = WordFollower(
      ref,
      tokens,
      hintAyah: mulk0,
      enableMistakeDetection: true,
    );
    for (int i = 0; i < skipAyah4Stream.length; i += 4) {
      ayah4Follower.push(
        skipAyah4Stream.sublist(i, (i + 4).clamp(0, skipAyah4Stream.length)),
      );
    }
    expect(ayah4Follower.current!.ayah, lessThan(mulk4));
    expect(ayah4Follower.mistakes, equals({WordFollower.wordKey(mulk3, 0)}));

    // 2. Skipping a 6-word phrase inside Al-Mulk:3 (words 2..7) must NOT jump to word 8;
    //    must stay at word 1 and flag word 2 exactly (not off-by-1).
    (int, int) wordSpan(int ayah, int targetWord) {
      int s = ref.ayahStart[ayah];
      final e = ref.ayahStart[ayah + 1];
      while (s < e && (ref.isBasmala[s] == 1 || ref.wordOf[s] != targetWord)) {
        s++;
      }
      int end = s;
      while (end < e && ref.isBasmala[end] == 0 && ref.wordOf[end] == targetWord) {
        end++;
      }
      return (s, end);
    }

    final (w2Start, _) = wordSpan(mulk2, 2);
    final (w8Start, _) = wordSpan(mulk2, 8);
    final skipPhraseStream = <int>[
      for (int i = ref.ayahStart[mulk0]; i < w2Start; i++) ref.ph[i],
      for (int i = w8Start; i < ref.ayahStart[mulk2 + 1]; i++) ref.ph[i],
    ];
    final phraseFollower = WordFollower(
      ref,
      tokens,
      hintAyah: mulk0,
      enableMistakeDetection: true,
    );
    for (int i = 0; i < skipPhraseStream.length; i += 4) {
      phraseFollower.push(
        skipPhraseStream.sublist(
          i,
          (i + 4).clamp(0, skipPhraseStream.length),
        ),
      );
    }
    expect(phraseFollower.current!.ayah, mulk2);
    expect(phraseFollower.current!.word, lessThan(4));
    expect(phraseFollower.mistakes, equals({WordFollower.wordKey(mulk2, 2)}));
  });

  test('WordFollower catches similar-pattern Arabic wrong words and avoids off-by-1 on stalls', () {
    final ref = Reference.buildFromText(phonemesText, tokens, surahStarts);
    final idOf = {for (int i = 0; i < tokens.length; i++) tokens[i]: i + 1};
    List<int> phOf(String s) => [
      for (final r in s.runes) idOf[String.fromCharCode(r)]!,
    ];

    (int, int) wordSpan(int ayah, int targetWord) {
      int s = ref.ayahStart[ayah];
      final e = ref.ayahStart[ayah + 1];
      while (s < e && (ref.isBasmala[s] == 1 || ref.wordOf[s] != targetWord)) {
        s++;
      }
      int end = s;
      while (end < e && ref.isBasmala[end] == 0 && ref.wordOf[end] == targetWord) {
        end++;
      }
      return (s, end);
    }

    // 1. Single wrong word mid-recitation with shared Arabic prefix/suffix
    //    (1:2:3 العالمين -> المؤمنين, 1:3:1 الرحيم -> الرحمن, 1:6:2 المستقيم -> العظيم):
    //    Option A: advances past that 1 wrong word and flags that EXACT word (no off-by-1).
    for (final (label, ayah, wIdx, wrongPh) in [
      ('العالمين -> المؤمنين', 1, 3, 'aلمuءمiنIنa'),
      ('الرحيم -> الرحمن', 2, 1, 'aرaحمAنi'),
      ('المستقيم -> العظيم', 5, 2, 'aلعaظIمa'),
      ('يوم -> ملك', 3, 1, 'مaلiكi'),
    ]) {
      final (ws, we) = wordSpan(ayah, wIdx);
      final stream = <int>[
        for (int i = ref.ayahStart[0]; i < ws; i++) ref.ph[i],
        ...phOf(wrongPh),
        for (int i = we; i < ref.ayahStart[7]; i++) ref.ph[i],
      ];
      final f = WordFollower(
        ref,
        tokens,
        hintAyah: 0,
        enableMistakeDetection: true,
      );
      for (int i = 0; i < stream.length; i += 4) {
        f.push(stream.sublist(i, (i + 4).clamp(0, stream.length)));
      }
      f.flushPendingVerification();
      expect(
        f.mistakes,
        equals({WordFollower.wordKey(ayah, wIdx)}),
        reason: 'Case "$label" should flag exact word $ayah:$wIdx (got ${f.mistakes})',
      );
    }

    // 2. Stall with partial prefix overlap: recite Fatiha up to 1:2:1 (لِلَّهِ),
    //    then say wrong continuation starting with `رa` ("رaسUلi كaرIمa...") instead
    //    of 1:2:2 (رَبِّ). Must flag 1:2:2 (رَبِّ), NOT 1:2:3 (الْعَالَمِينَ)!
    final (rabbiStart, _) = wordSpan(1, 2);
    final stallPrefixStream = <int>[
      for (int i = ref.ayahStart[0]; i < rabbiStart; i++) ref.ph[i],
      ...phOf('رaسUلiكaرIمaعaظIمaحaكIمaغaفUر'),
    ];
    final stallFollower = WordFollower(
      ref,
      tokens,
      hintAyah: 0,
      enableMistakeDetection: true,
    );
    for (int i = 0; i < stallPrefixStream.length; i += 4) {
      stallFollower.push(
        stallPrefixStream.sublist(
          i,
          (i + 4).clamp(0, stallPrefixStream.length),
        ),
      );
    }
    expect(
      stallFollower.mistakes,
      equals({WordFollower.wordKey(1, 2)}),
      reason: 'Prefix overlap on رَبِّ must flag رَبِّ (1:2), not الْعَالَمِينَ (1:3)',
    );

    // 3. Real live session regression (Hud 11:22-23 vs An-Nahl 16:109-119):
    //    Reciter says 11:22 with wrong final word "الْخَاسِرُونَ" instead of
    //    "الْأَخْسَرُونَ" (11:22:6), then wrong next ayah "ثُمَّ إِنَّ رَبَّكَ لِلَّذِينَ
    //    عَمِلُوا السُّوءَ بِجَهَالَةٍ" instead of 11:23 ("إِنَّ الَّذِينَ آمَنُوا...").
    //    Must flag BOTH 11:22:6 (الْأَخْسَرُونَ) AND 11:23:0 (إِنَّ, first word of 11:23),
    //    and must NOT off-by-1 flag 11:23:1 (الَّذِينَ).
    final hud22 = toAbsoluteAyahOffset(10, 21); // 11:22
    final hud23 = toAbsoluteAyahOffset(10, 22); // 11:23
    final liveSteps = [
      'ل', 'Aجa', 'رaمa', 'ءaنa', 'هu', 'مفi', 'لءAخ', 'iرaت', 'i', 'هuمu',
      'لخA', 'سi', 'رUن', 'ثuمa', 'ءi', 'نaرa', 'بaكa', 'لiلa', 'ذIنa',
      'عaم', 'iلu', 'سUء', 'aبi', 'جaه', 'Aلa', 'تi',
    ];
    final liveFollower = WordFollower(
      ref,
      tokens,
      hintAyah: hud22,
      enableMistakeDetection: true,
    );
    for (final step in liveSteps) {
      liveFollower.push(phOf(step));
    }
    expect(
      liveFollower.mistakes,
      equals({
        WordFollower.wordKey(hud22, 6),
        WordFollower.wordKey(hud23, 0),
      }),
      reason: 'Must catch 11:22:6 (الْأَخْسَرُونَ) AND 11:23:0 (إِنَّ), not 11:23:1',
    );

    // 4. Instant detection on word completion (Run 1 chunking where `هuمu|ل`
    //    crosses 2 words in one step): finishing "الْخَاسِرُونَ" flags 11:22:6
    //    IMMEDIATELY on the final phoneme — zero pause or next-ayah delay!
    final instantWrongSteps = [
      'لA', 'جaرaم', 'aءa', 'نaهu', 'مفi', 'لءAخi', 'رaتi', 'هuمuل',
      'خA', 'سiرU', 'نa',
    ];
    final instantWrongFollower = WordFollower(
      ref,
      tokens,
      hintAyah: hud22,
      enableMistakeDetection: true,
    );
    for (final step in instantWrongSteps) {
      instantWrongFollower.push(phOf(step));
    }
    expect(
      instantWrongFollower.mistakes,
      equals({WordFollower.wordKey(hud22, 6)}),
      reason: 'Must flag 11:22:6 IMMEDIATELY upon finishing الْخَاسِرُونَ',
    );

    final pauseCleanFollower = WordFollower(
      ref,
      tokens,
      hintAyah: hud22,
      enableMistakeDetection: true,
    );
    final clean1122 = [
      for (int i = ref.ayahStart[hud22]; i < ref.ayahStart[hud23]; i++) ref.ph[i],
    ];
    for (int i = 0; i < clean1122.length; i += 4) {
      pauseCleanFollower.push(
        clean1122.sublist(i, (i + 4).clamp(0, clean1122.length)),
      );
    }
    expect(pauseCleanFollower.verifyAtPause(), isFalse);
    expect(pauseCleanFollower.mistakes, isEmpty);

    // 5. Rhyming fa'il / fa'ul ayah-ending mutashabiha (Hud 11:26:10 أَلِيمٍ -> عَظِيمٍ):
    //    Shares vowel pattern `a-I` and final `م`, differs on 2/3 root consonants.
    final hud26 = toAbsoluteAyahOffset(10, 25); // 11:26
    final (aleemStart, aleemEnd) = wordSpan(hud26, 10);
    final aleemStream = <int>[
      for (int i = ref.ayahStart[hud26]; i < aleemStart; i++) ref.ph[i],
      ...phOf('عaظIم'),
      for (int i = aleemEnd; i < ref.ayahStart[hud26 + 2]; i++) ref.ph[i],
    ];
    final aleemFollower = WordFollower(
      ref,
      tokens,
      hintAyah: hud26,
      enableMistakeDetection: true,
    );
    for (int i = 0; i < aleemStream.length; i += 4) {
      aleemFollower.push(
        aleemStream.sublist(i, (i + 4).clamp(0, aleemStream.length)),
      );
    }
    expect(
      aleemFollower.mistakes,
      equals({WordFollower.wordKey(hud26, 10)}),
      reason: 'Must catch rhyming fa-il swap أَلِيمٍ -> عَظِيمٍ (11:26:10)',
    );
  });

  test('WordFollower does not loop back on repeated phrase + extra word in Hud 11:31', () {
    final ref = Reference.buildFromText(phonemesText, tokens, surahStarts);
    final tokenId = {for (int i = 0; i < tokens.length; i++) tokens[i]: i + 1};
    List<int> phOf(String s) => [
      for (final ch in s.runes.map(String.fromCharCode))
        if (ch != '|') tokenId[ch]!,
    ];

    final hud31 = toAbsoluteAyahOffset(10, 30); // 11:31
    // Real decoded chunks from reciting 11:31:0..10 (وَلَا أَقُولُ...),
    // inserting extra `لَكُمْ` (mutashabiha from 6:50), then continuing `إِنِّي مَلَكٌ`.
    final chunks = [
      'وa',
      'لA',
      '|لaكu',
      'م|عiں',
      'دI|',
      'خaزA',
      'ءiنu',
      '|لAه',
      'i|وaل',
      'A|ءaع',
      'لaمu|ل',
      'غaيبa',
      '|وaل',
      'A',
      'ءa',
      'قU',
      'للu|',
      'لaك',
      'uم|',
      'ءi',
      'نI|',
      'مa',
      'لaك',
    ];

    final follower = WordFollower(
      ref,
      tokens,
      hintAyah: hud31,
      enableMistakeDetection: true,
    );
    bool loopedBackToStart = false;
    for (final c in chunks) {
      follower.push(phOf(c));
      final cur = follower.current;
      if (cur != null && cur.ayah == hud31 && cur.word <= 3 && follower.revealed.contains(WordFollower.wordKey(hud31, 10))) {
        loopedBackToStart = true;
      }
    }
    expect(
      loopedBackToStart,
      isFalse,
      reason: 'Inserting extra لَكُمْ after repeated وَلَا أَقُولُ must not loop back to 11:31:2',
    );
    expect(follower.current, WordPos(hud31, 12));
    expect(
      follower.mistakes,
      equals({WordFollower.wordKey(hud31, 10)}),
      reason: 'Must flag word before extraneous لَكُمْ (11:31:10 أَقُولُ)',
    );

    // Genuine Hifz backtrack (actually restarting 11:31 from word 0 after 11:31:10)
    // must still backtrack cleanly once fresh phonemes match the start.
    final btChunks = [
      'وaلA',
      'ءaقUلu',
      'لaكuم',
      'عiںدI',
    ];
    for (final c in btChunks) {
      follower.push(phOf(c));
    }
    expect(follower.current, WordPos(hud31, 3));
  });

  test('WordFollower tolerates ayah-boundary wasl tanween on w0 without false-flagging', () {
    final ref = Reference.buildFromText(phonemesText, tokens, surahStarts);
    final idOf = {for (int i = 0; i < tokens.length; i++) tokens[i]: i + 1};
    List<int> phOf(String s) => [
      for (final ch in s.runes.map(String.fromCharCode)) idOf[ch]!,
    ];

    // Regression from Luqman 31:7 -> 31:8: phonemes-v3.txt ends 31:7 in waqf
    // (`ءaلIم`), so reciting wasl (`بِعَذَابٍ أَلِيمٍ إِنَّ الَّذِينَ`) emits
    // `iن` right before 31:8:0 (`ءiنa`). Even if CTC drops `ن` of `إِنَّ`
    // (`ءia`), the wasl `iن` must not be shifted into or blamed on `إِنَّ`.
    final luqman7 = toAbsoluteAyahOffset(30, 6); // 31:7 == 3475
    final luqman8 = luqman7 + 1; // 31:8 == 3476
    final stream = phOf(
      'لAمuستaكبiرaںكaءaلaميaسمaعهAكaءaنaفIءuذuنaيهiوaقرaںفaبaشiرهuبiعaذAبiنءaلIمiنءiaلaذIنaءAمaنU',
    );
    final f = WordFollower(
      ref,
      tokens,
      hintAyah: luqman7,
      hintEndAyah: luqman8 + 2,
      enableMistakeDetection: true,
    );
    for (int i = 0; i < stream.length; i += 4) {
      f.push(stream.sublist(i, (i + 4).clamp(0, stream.length)));
    }
    f.flushPendingVerification();
    expect(f.locked, isTrue);
    expect(
      f.mistakes,
      isNot(contains(WordFollower.wordKey(luqman8, 0))),
      reason: 'Wasl tanween iن from 31:7 must not false-flag 31:8:0 (إِنَّ)',
    );
  });

  test('WordFollower does not false-flag 2-consonant function words on streaming CTC glitches', () {
    final ref = Reference.buildFromText(phonemesText, tokens, surahStarts);
    final idOf = {for (int i = 0; i < tokens.length; i++) tokens[i]: i + 1};
    List<int> phOf(String s) => [
      for (final ch in s.runes.map(String.fromCharCode)) idOf[ch]!,
    ];

    final cases = [
      (
        '37:28 w4 عَنِ (عaنi -> عaلa)',
        toAbsoluteAyahOffset(36, 27),
        4,
        'ستaسلiمUنaوaءaقبaلaبaعضuهuمعaلAبaعضiيaتaسAءaلUنaقAلUءiنaكuمكuںتuمتaءتUنaنAعaلaليaمIنi',
      ),
      (
        '39:14 w0 قُلِ (قuلi -> وaلi)',
        toAbsoluteAyahOffset(38, 13),
        0,
        'تuلiءaنءaكUنaءaبaلaلمuسلiمIنaقuلءiنIءaخAفuءiنعaصaيتuرaبIعaذAبaيaومiنعaظIمiوaلiلAهaءaعبuدu',
      ),
      (
        '45:26 w0 قُلِ (قuلi -> وaلi)',
        toAbsoluteAyahOffset(44, 25),
        0,
        'iمءAيAتuنAبaيiنAتiمAكAنaحuجaتuهuمءiلAءaںقAلuءتUبiءAبAءiنAءiںكuںتuمصAدiقIنaوaلiلAهuيuحيIكuم',
      ),
      (
        '39:56 w0 اَنْ (ءaں -> لمں)',
        toAbsoluteAyahOffset(38, 55),
        0,
        'ںزiلaءiلaيكuمiرaبiكuمiںقaبلiءaيaءتiيaكuمuلعaذAبuبaغتaتaوaءaںتuملAتaشعuرUنaلمںتaقUلaنaفسu',
      ),
      (
        '40:13 w0 هُوَ (هuوa -> وaua)',
        toAbsoluteAyahOffset(39, 12),
        0,
        'aلAهuوaحدaهUكaفaرتuموaءiيuشرiكبiهIتuءمiنUفaلحuكمuلiلAهiلعaلiيiلكaبIرiوauaلaذIيuرIكuم',
      ),
    ];

    for (final (label, ayahIdx, wordIdx, streamStr) in cases) {
      final stream = phOf(streamStr);
      final f = WordFollower(
        ref,
        tokens,
        hintAyah: ayahIdx - 3,
        hintEndAyah: ayahIdx + 3,
        enableMistakeDetection: true,
      );
      for (int i = 0; i < stream.length; i += 4) {
        f.push(stream.sublist(i, (i + 4).clamp(0, stream.length)));
      }
      f.flushPendingVerification();
      expect(f.locked, isTrue, reason: label);
      expect(
        f.mistakes,
        isNot(contains(WordFollower.wordKey(ayahIdx, wordIdx))),
        reason: '$label must not be false-flagged by streaming isSub',
      );
    }
  });

  test('WordFollower handles single-word Hifz repetition and soft makharij/labial confusions', () {
    final ref = Reference.buildFromText(phonemesText, tokens, surahStarts);
    final idOf = {for (int i = 0; i < tokens.length; i++) tokens[i]: i + 1};
    List<int> phOf(String s) => [
      for (final ch in s.runes.map(String.fromCharCode)) idOf[ch]!,
    ];

    // 1. Regression from Ghafir 40:7 w13..14: repeating `رَبَّنَا` (6 phonemes)
    //    after a breath before `وَسِعْتَ` (decoded `بaصiعتa`) must neither jump
    //    prematurely onto w14, trigger a stall, nor false-flag w14 as immediate_sub.
    final ghafir7 = toAbsoluteAyahOffset(39, 6); // 40:7 == 4139
    final repStream = phOf(
      'سaبiحUنaبiحaمدiرaبiهiموaيuءمiنUنaبiهIوaيaستaغفiرUنaلiلaذIنaءAمaنUرaبaنAرaبaنAبaصiعتaكuلaشa',
    );
    for (final chunkSize in const [3, 4]) {
      final f = WordFollower(
        ref,
        tokens,
        hintAyah: ghafir7 - 2,
        hintEndAyah: ghafir7 + 2,
        enableMistakeDetection: true,
      );
      for (int i = 0; i < repStream.length; i += chunkSize) {
        f.push(repStream.sublist(i, (i + chunkSize).clamp(0, repStream.length)));
      }
      f.flushPendingVerification();
      expect(f.locked, isTrue);
      expect(
        f.mistakes,
        isNot(contains(WordFollower.wordKey(ghafir7, 14))),
        reason: 'Repeating رَبَّنَا before وَسِعْتَ (chunk=$chunkSize) must not false-flag 40:7 w14',
      );
    }

    // 2. Regression from Al-Jathiyah 45:28 w0: `وَتَرٰي` (`وaتaرA`) decoded as
    //    `مaطرA` (labial `و->م` + emphatic `ت->ط`) has zero hard consonant errors
    //    and must be deferred to the acoustic verifier instead of immediate_sub.
    final jathiyah28 = toAbsoluteAyahOffset(44, 27); // 45:28 == 4500
    final softStream = phOf(
      'aلiلAهiمuلكuسaمAوAتiوaلءaرضiوaيaومaتaقUمuسAعaتuيaومaءiذiيaخسaرuلمuبطiلUنaمaطرAكuلaءuمaتiں',
    );
    final fSoft = WordFollower(
      ref,
      tokens,
      hintAyah: jathiyah28 - 2,
      hintEndAyah: jathiyah28 + 2,
      enableMistakeDetection: true,
    );
    for (int i = 0; i < softStream.length; i += 4) {
      fSoft.push(softStream.sublist(i, (i + 4).clamp(0, softStream.length)));
    }
    fSoft.flushPendingVerification();
    expect(fSoft.locked, isTrue);
    expect(
      fSoft.mistakes,
      isNot(contains(WordFollower.wordKey(jathiyah28, 0))),
      reason: 'Soft labial/emphatic confusion on 45:28 w0 (وَتَرٰي -> مaطرA) must not trigger immediate_sub',
    );
  });

  test('pageForWord keeps split-ayah words on their actual page across all Mushafs', () {
    final prevMushaf = Settings.instance.mushaf;
    addTearDown(() {
      Settings.instance.mushaf = prevMushaf;
      Settings.instance.timer?.cancel();
    });

    // Regression: 16-line IndoPak Surah 30:6 (ayahIdx 3414) starts at the bottom
    // of page index 363 (Page 364) for words 0..4 and continues at word 5 on
    // page index 364 (Page 365).
    Settings.instance.mushaf = Mushaf.Indopak16Line;
    final rum6 = toAbsoluteAyahOffset(29, 5); // 30:6 == 3414
    for (int w = 0; w < 5; w++) {
      expect(pageForWord(rum6, w), 363, reason: '30:6 word $w is on page 364');
    }
    expect(pageForWord(rum6, 5), 364, reason: '30:6 word 5 starts page 365');
    expect(pageForWord(rum6, 6), 364);

    // Exhaustive check: at every page boundary where page `p` starts mid-ayah
    // (`wordStartInAyahIdx > 0`), `wordStartInAyahIdx - 1` must map to `p - 1`
    // and `wordStartInAyahIdx` must map to `p`.
    final layouts = {
      Mushaf.Indopak16Line: pages16Indopak,
      Mushaf.Indopak15Line: pages15Indopak,
      Mushaf.Indopak13Line: pages13Indopak,
      Mushaf.Uthmani15Line: pages15Uthmani,
    };
    for (final entry in layouts.entries) {
      Settings.instance.mushaf = entry.key;
      final pages = entry.value;
      for (int p = 1; p < pages.length; p++) {
        final first = pages[p].lines.firstWhere((l) => l.ayahIdx >= 0);
        if (first.wordStartInAyahIdx > 0 && first.ayahIdx != 3917) {
          expect(
            pageForWord(first.ayahIdx, first.wordStartInAyahIdx - 1),
            p - 1,
            reason:
                '${entry.key} page $p split ayah ${first.ayahIdx} word ${first.wordStartInAyahIdx - 1}',
          );
          expect(
            pageForWord(first.ayahIdx, first.wordStartInAyahIdx),
            p,
            reason:
                '${entry.key} page $p split ayah ${first.ayahIdx} word ${first.wordStartInAyahIdx}',
          );
        }
      }
    }
  });

  test('formatRecitationDuration formats MM:SS and H:MM:SS cleanly', () {
    expect(formatRecitationDuration(Duration.zero), '00:00');
    expect(formatRecitationDuration(const Duration(seconds: 7)), '00:07');
    expect(
      formatRecitationDuration(const Duration(minutes: 4, seconds: 59)),
      '04:59',
    );
    expect(
      formatRecitationDuration(const Duration(hours: 1, minutes: 2, seconds: 5)),
      '1:02:05',
    );
    expect(formatRecitationDuration(const Duration(seconds: -5)), '00:00');
  });
}
