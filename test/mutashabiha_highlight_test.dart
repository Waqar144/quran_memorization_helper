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

int _firstAyah(dynamic m) =>
    (m["ayah"] is List ? (m["ayah"] as List).first : m["ayah"]) as int;

List<int> _ayahs(dynamic m) =>
    m["ayah"] is List ? (m["ayah"] as List).cast<int>() : [m["ayah"] as int];

List<dynamic> _entries() {
  final map =
      jsonDecode(File('assets/mutashabiha_data.json').readAsStringSync())
          as Map<String, dynamic>;
  return [
    for (final para in map.values)
      for (final m in para as List<dynamic>)
        if (m != null) m,
  ];
}

/// ayah -> the partner ayahs it is compared with in mutashabiha_data.json
Map<int, Set<int>> _partners() {
  final Map<int, Set<int>> ret = {};
  for (final m in _entries()) {
    final muts = m["muts"] as List<dynamic>;
    for (final a in _ayahs(m["src"])) {
      (ret[a] ??= {}).add(_firstAyah(muts.first));
    }
    for (final match in muts) {
      for (final a in _ayahs(match)) {
        (ret[a] ??= {}).add(_firstAyah(m["src"]));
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
            9: {
              anyPartner: [1, 2, 3],
            },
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
              10: {
                anyPartner: [1],
              },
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
            53: {
              anyPartner: [first.length - 2],
            },
            54: {
              anyPartner: [0, 1],
            },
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
            9: {
              anyPartner: [1, 1000, -1],
            },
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
            9: {
              anyPartner: [words.length - 1],
            },
          },
        );
        final spans = textSpansForAyah(a, highlightColor: Colors.blue);
        final highlighted = spans.where((s) => s.style?.color == Colors.blue);
        expect(highlighted.length, 1);
        expect(highlighted.first.text, "${words.last} ");
      });

      test("each mutashabiha gets the highlight for its partner", () {
        final MutashabihaHighlights highlights = {
          1113: {
            63: [1],
            1121: [2],
          },
          63: {
            anyPartner: [3],
          },
        };
        // 1113 is the src, so its partner is the first match
        final asSrc = mutashabihaFromJson({
          "src": {"ayah": 1113},
          "muts": [
            {"ayah": 1121},
            {"ayah": 63},
          ],
        }, highlights);
        expect(asSrc.src.highlightedWords, [2]);
        expect(asSrc.matches[0].highlightedWords, isEmpty);
        expect(asSrc.matches[1].highlightedWords, [3]);

        // 1113 is a match, so its partner is the src
        final asMatch = mutashabihaFromJson({
          "src": {"ayah": 63},
          "muts": [
            {"ayah": 1113},
          ],
        }, highlights);
        expect(asMatch.src.highlightedWords, [3]);
        expect(asMatch.matches[0].highlightedWords, [1]);

        // no list for this partner means nothing is highlighted
        final other = mutashabihaFromJson({
          "src": {"ayah": 66},
          "muts": [
            {"ayah": 1113},
          ],
        }, highlights);
        expect(other.matches[0].highlightedWords, isEmpty);
      });

      test("mutashabiha_hl.json is valid", () {
        final map =
            jsonDecode(File('assets/mutashabiha_hl.json').readAsStringSync())
                as Map<String, dynamic>;
        final partners = _partners();
        void checkWords(int ayah, List<int> hl) {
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

        for (final e in map.entries) {
          final ayah = int.parse(e.key);
          expect(
            partners.containsKey(ayah),
            isTrue,
            reason: "$ayah is not in mutashabiha_data.json",
          );
          if (e.value is List) {
            checkWords(ayah, (e.value as List).cast<int>());
            continue;
          }
          for (final p in (e.value as Map<String, dynamic>).entries) {
            final partner = int.parse(p.key);
            expect(
              partners[ayah]!.contains(partner),
              isTrue,
              reason: "$partner is not a partner of $ayah",
            );
            checkWords(ayah, (p.value as List).cast<int>());
          }
        }
      });
    });
  }
}
