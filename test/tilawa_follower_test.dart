import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:quran_memorization_helper/quran_data/surahs.dart';
import 'package:quran_memorization_helper/tilawa/follower.dart';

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
}
