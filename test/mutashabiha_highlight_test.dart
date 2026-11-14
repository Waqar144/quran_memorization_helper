import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:quran_memorization_helper/models/settings.dart';
import 'package:quran_memorization_helper/quran_data/ayat.dart';
import 'package:quran_memorization_helper/quran_data/quran_text.dart';
import 'package:quran_memorization_helper/utils/colors.dart';

List<String> _words(int ayahIdx) =>
    QuranText.instance.ayahText(ayahIdx).split('‌');

/// All ayah indexes referenced in mutashabiha_data.json
Set<int> _mutashabihaAyahs() {
  final map =
      jsonDecode(File('assets/mutashabiha_data.json').readAsStringSync())
          as Map<String, dynamic>;
  final Set<int> ret = {};
  for (final para in map.values) {
    for (final m in para as List<dynamic>) {
      if (m == null) continue;
      for (final a in [m["src"], ...m["muts"] as List<dynamic>]) {
        final ayah = a["ayah"];
        if (ayah is List) {
          ret.addAll(ayah.cast<int>());
        } else {
          ret.add(ayah as int);
        }
      }
    }
  }
  return ret;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final mushaf in [Mushaf.Indopak16Line, Mushaf.Uthmani15Line]) {
    group("$mushaf", () {
      setUp(() => QuranText.instance.loadData(mushaf));

      test("single ayah highlight indexes map directly", () {
        final a = ayatFromJsonObj(
          {"ayah": 9},
          0,
          {
            9: [1, 2, 3],
          },
        );
        expect(a.highlightedWords, [1, 2, 3]);
        final words = a.text.split('‌');
        expect(words[1], _words(9)[1]);
        expect(words[3], _words(9)[3]);
      });

      test("no highlights means no highlighted words", () {
        expect(ayatFromJsonObj({"ayah": 9}, 0).highlightedWords, isEmpty);
        expect(
          ayatFromJsonObj(
            {"ayah": 9},
            0,
            {
              10: [1],
            },
          ).highlightedWords,
          isEmpty,
        );
      });

      test("multi ayah highlights use per ayah indexes", () {
        final first = _words(53);
        final second = _words(54);
        final a = ayatFromJsonObj(
          {
            "ayah": [53, 54],
          },
          0,
          {
            53: [first.length - 2],
            54: [0, 1],
          },
        );
        final words = a.text.split('‌');
        expect(words.length, first.length + 1 + second.length);
        expect(words[first.length], '۞');
        expect(
          [for (final w in a.highlightedWords) words[w]],
          [first[first.length - 2], second[0], second[1]],
        );
      });

      test("out of range indexes are ignored", () {
        final a = ayatFromJsonObj(
          {"ayah": 9},
          0,
          {
            9: [1, 1000, -1],
          },
        );
        expect(a.highlightedWords, [1]);
      });

      test("context does not get highlighted with the last word", () {
        final words = _words(9);
        final a = ayatFromJsonObj(
          {"ayah": 9},
          2,
          {
            9: [words.length - 1],
          },
        );
        final spans = textSpansForAyah(a, highlightColor: Colors.blue);
        final highlighted = spans.where((s) => s.style?.color == Colors.blue);
        expect(highlighted.length, 1);
        expect(highlighted.first.text, "${words.last} ");
      });

      test("mutashabiha_hl.json is valid", () {
        final map =
            jsonDecode(File('assets/mutashabiha_hl.json').readAsStringSync())
                as Map<String, dynamic>;
        final ayahs = _mutashabihaAyahs();
        for (final e in map.entries) {
          final ayah = int.parse(e.key);
          expect(
            ayahs.contains(ayah),
            isTrue,
            reason: "$ayah is not in mutashabiha_data.json",
          );
          final hl = (e.value as List).cast<int>();
          final count = _words(ayah).length;
          expect(hl, isNotEmpty, reason: "empty list for $ayah");
          for (final w in hl) {
            expect(
              w >= 0 && w < count,
              isTrue,
              reason: "invalid word index $w for ayah $ayah",
            );
          }
          expect(hl.toSet().length, hl.length, reason: "dupes in $ayah");
        }
      });
    });
  }
}
