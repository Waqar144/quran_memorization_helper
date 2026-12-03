import 'package:quran_memorization_helper/quran_data/quran_text.dart';
import 'package:quran_memorization_helper/debug/mutashabiha_hl_editor.dart';

import 'surahs.dart';
import 'dart:convert';
import 'dart:typed_data';
import 'para_bounds.dart';
import 'package:flutter/services.dart' show rootBundle;

class Ayat {
  Ayat(this.text, this.markedWords, {required this.ayahIdx});
  List<int> markedWords;
  String text = "";
  final int ayahIdx;

  @override
  bool operator ==(Object other) {
    return (other is Ayat) && other.ayahIdx == ayahIdx;
  }

  dynamic toJson() {
    return {'idx': ayahIdx, 'words': markedWords};
  }

  /// returns "SurahName":AyahNumInSurah
  String surahAyahText() {
    int surah = surahForAyah(ayahIdx);
    int ayah = toSurahAyahOffset(surah, ayahIdx);
    return "${surah + 1}:${ayah + 1}";
  }

  @override
  int get hashCode => ayahIdx.hashCode;
}

/// Represent an ayat in a "Mutashabiha"
class MutashabihaAyat extends Ayat {
  final int surahIdx;
  final Uint16List surahAyahIndexes;

  /// Indexes of the words in [text] (split on ZWNJ) that differ from the
  /// other ayahs of the mutashabiha in a way that confuses the reciter.
  /// These come from assets/mutashabiha_hl.json.
  final List<int> highlightedWords;

  /// The ayah this one is compared with in its mutashabiha, used as the key
  /// for its highlights. See [MutashabihaHighlights].
  final int partner;

  MutashabihaAyat(
    this.surahIdx,
    this.surahAyahIndexes,
    super.text,
    super.markedWords, {
    required super.ayahIdx,
    this.highlightedWords = const [],
    this.partner = anyPartner,
  });

  /// The absolute indexes of the ayahs in this item
  List<int> get ayahIdxes => [
    for (final a in surahAyahIndexes) toAbsoluteAyahOffset(surahIdx, a),
  ];

  String surahAyahIndexesString() {
    return surahAyahIndexes.fold("", (String s, int v) {
      return s.isEmpty ? "${v + 1}" : "$s, ${v + 1}";
    });
  }

  int paraNumber() {
    int ayah = toAbsoluteAyahOffset(surahIdx, surahAyahIndexes.first);
    return paraForAyah(ayah) + 1;
  }

  @override
  Map<String, dynamic> toJson() {
    return surahAyahIndexes.length == 1
        ? {'ayah': ayahIdx}
        : {
          'ayah':
              surahAyahIndexes
                  .map((ayahIdx) => toSurahAyahOffset(surahIdx, ayahIdx))
                  .toList(),
        };
  }
}

/// Represents a Mutashabiha
class Mutashabiha {
  final MutashabihaAyat src;
  final List<MutashabihaAyat> matches;
  Mutashabiha(this.src, this.matches);

  @override
  bool operator ==(Object other) {
    return (other is Mutashabiha) && other.src.ayahIdx == src.ayahIdx;
  }

  dynamic toJson() {
    return {
      'src': src.toJson(),
      'muts': matches.map((m) => m.toJson()).toList(),
    };
  }

  void loadText() {
    if (src.text.isEmpty) {
      src.text = QuranText.instance.ayahText(src.ayahIdx);
    }
    for (final MutashabihaAyat m in matches) {
      if (m.text.isEmpty) {
        m.text = QuranText.instance.ayahText(m.ayahIdx);
      }
    }
  }

  @override
  int get hashCode => src.ayahIdx.hashCode;
}

/// Separator placed between ayahs (and before the context) of a
/// mutashabiha. It is wrapped in ZWNJs so that it becomes a word of its own
/// when the text is split into words, instead of being glued to the
/// neighbouring words.
const String _ayahSeparatorWord = "\u200c\u06de\u200c"; // ۞

String _getContext(int ayahIdx, String text) {
  final words = QuranText.instance.ayahText(ayahIdx + 1).split('\u200c');
  final firstFive = words.take(5);
  final String threeDot = firstFive.length == words.length ? "" : "...";
  return "$text$_ayahSeparatorWord${firstFive.join(' ')}$threeDot";
}

/// The words of each ayah that need to be highlighted in a mutashabiha
/// because they are where the reciter gets confused:
/// ayah -> (partner ayah -> word indexes).
///
/// The partner identifies the mutashabiha: it is the first ayah of the
/// entry's "src", or of its first match when the ayah itself is the "src".
/// [anyPartner] is used for ayahs that have the same highlight in every
/// mutashabiha they are in.
typedef MutashabihaHighlights = Map<int, Map<int, List<int>>>;
const int anyPartner = -1;

/// Loads assets/mutashabiha_hl.json. It maps an absolute ayah index to either
/// a list of word indexes (split on ZWNJ, counted within that ayah only), or
/// to an object mapping the partner ayah index to such a list.
Future<MutashabihaHighlights> loadMutashabihaHighlights() async {
  // TEMPORARY: in debug builds, prefer the file the highlights editor writes
  final String json =
      await readEditedHighlightsJson() ??
      utf8.decode(
        (await rootBundle.load(
          "assets/mutashabiha_hl.json",
        )).buffer.asUint8List(),
      );
  return parseMutashabihaHighlights(json);
}

MutashabihaHighlights parseMutashabihaHighlights(String json) {
  final map = jsonDecode(json) as Map<String, dynamic>;
  List<int> words(dynamic list) => <int>[
    for (final w in list as List) w as int,
  ];
  return {
    for (final e in map.entries)
      int.parse(e.key):
          e.value is List
              ? {anyPartner: words(e.value)}
              : {
                for (final p in (e.value as Map<String, dynamic>).entries)
                  int.parse(p.key): words(p.value),
              },
  };
}

/// Converts the per ayah highlighted word indexes into word indexes of the
/// displayed text of the given ayahs, where there is one separator word
/// between consecutive ayahs.
List<int> highlightedWordsFor(
  List<int> ayahIdxes,
  MutashabihaHighlights highlights,
  int partner,
) {
  final List<int> ret = [];
  int offset = 0;
  for (final ayahIdx in ayahIdxes) {
    final wordCount =
        QuranText.instance.ayahText(ayahIdx).split('\u200c').length;
    final ayahHighlights = highlights[ayahIdx];
    final words =
        ayahHighlights?[partner] ??
        ayahHighlights?[anyPartner] ??
        const <int>[];
    for (final w in words) {
      // out of range indexes are ignored
      if (w >= 0 && w < wordCount) ret.add(offset + w);
    }
    offset += wordCount + 1; // +1 for the separator
  }
  return ret;
}

int _firstAyah(dynamic m) =>
    (m["ayah"] is List ? (m["ayah"] as List).first : m["ayah"]) as int;

/// Creates a Mutashabiha from its json entry in mutashabiha_data.json
Mutashabiha mutashabihaFromJson(
  dynamic m, [
  MutashabihaHighlights highlights = const {},
]) {
  final int ctx = (m["ctx"] as int?) ?? 0;
  final muts = m["muts"] as List<dynamic>;
  final int srcFirstAyah = _firstAyah(m["src"]);
  return Mutashabiha(
    ayatFromJsonObj(m["src"], ctx, highlights, _firstAyah(muts.first)),
    [
      for (final match in muts)
        ayatFromJsonObj(match, ctx, highlights, srcFirstAyah),
    ],
  );
}

MutashabihaAyat ayatFromJsonObj(
  dynamic m,
  int ctx, [
  MutashabihaHighlights highlights = const {},
  int partner = anyPartner,
]) {
  try {
    List<int> ayahIdxes;
    if (m["ayah"] is List) {
      ayahIdxes = <int>[for (final a in m["ayah"] as List<dynamic>) a as int];
    } else {
      ayahIdxes = <int>[m["ayah"] as int];
    }
    String text = "";
    final List<int> surahAyahIdxes = [];
    int surahIdx = -1;
    for (final int ayahIdx in ayahIdxes) {
      text += QuranText.instance.ayahText(ayahIdx);
      if (ayahIdx != ayahIdxes.last) {
        text += _ayahSeparatorWord;
      }

      if (surahIdx == -1) {
        surahIdx = surahForAyah(ayahIdx);
      }
      surahAyahIdxes.add(toSurahAyahOffset(surahIdx, ayahIdx));
    }

    final bool showContext = ctx != 0;
    if (showContext) {
      text = _getContext(ayahIdxes.last, text);
    }
    return MutashabihaAyat(
      surahIdx,
      Uint16List.fromList(surahAyahIdxes),
      text,
      [],
      ayahIdx: ayahIdxes.first,
      highlightedWords: highlightedWordsFor(ayahIdxes, highlights, partner),
      partner: partner,
    );
  } catch (e) {
    // print(e);
    rethrow;
  }
}

Future<List<Mutashabiha>> importParaMutashabihat(int paraIdx) async {
  final mutashabihatJsonBytes = await rootBundle.load(
    "assets/mutashabiha_data.json",
  );
  final mutashabihatJson = utf8.decode(
    mutashabihatJsonBytes.buffer.asUint8List(),
  );
  final map = jsonDecode(mutashabihatJson) as Map<String, dynamic>;
  int paraNum = paraIdx + 1;
  final list = map[paraNum.toString()] as List<dynamic>;

  final highlights = await loadMutashabihaHighlights();
  List<Mutashabiha> mutashabihat = [];
  for (final m in list) {
    if (m == null) continue;
    mutashabihat.add(mutashabihaFromJson(m, highlights));
  }

  mutashabihat.sort((a, b) {
    if (a.src.surahIdx != b.src.surahIdx) {
      return (a.src.surahIdx - b.src.surahIdx);
    }
    return (a.src.ayahIdx - b.src.ayahIdx);
  });

  return mutashabihat;
}

Future<List<Mutashabiha>> importAllMutashabihat() async {
  final mutashabihatJsonBytes = await rootBundle.load(
    "assets/mutashabiha_data.json",
  );
  final mutashabihatJson = utf8.decode(
    mutashabihatJsonBytes.buffer.asUint8List(),
  );
  final map = jsonDecode(mutashabihatJson) as Map<String, dynamic>;

  final highlights = await loadMutashabihaHighlights();
  List<Mutashabiha> mutashabihat = [];
  for (final paraMutashabihat in map.entries) {
    for (final m in paraMutashabihat.value as List) {
      if (m == null) continue;
      mutashabihat.add(mutashabihaFromJson(m, highlights));
    }
  }

  mutashabihat.sort((a, b) {
    if (a.src.surahIdx != b.src.surahIdx) {
      return (a.src.surahIdx - b.src.surahIdx);
    }
    return (a.src.ayahIdx - b.src.ayahIdx);
  });

  return mutashabihat;
}
