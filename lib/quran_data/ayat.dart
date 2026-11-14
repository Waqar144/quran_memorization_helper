import 'package:quran_memorization_helper/quran_data/quran_text.dart';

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
  /// These come from the "hl" field in assets/mutashabiha_data.json.
  final List<int> highlightedWords;

  MutashabihaAyat(
    this.surahIdx,
    this.surahAyahIndexes,
    super.text,
    super.markedWords, {
    required super.ayahIdx,
    this.highlightedWords = const [],
  });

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

/// Words of each ayah that need to be highlighted in a mutashabiha because
/// they are where the reciter gets confused. Loaded from
/// assets/mutashabiha_hl.json which maps an absolute ayah index to the
/// indexes of its words (split on ZWNJ, counted within that ayah only).
Map<int, List<int>>? _highlightsCache;

Future<Map<int, List<int>>> loadMutashabihaHighlights() async {
  if (_highlightsCache != null) return _highlightsCache!;
  final bytes = await rootBundle.load("assets/mutashabiha_hl.json");
  final map =
      jsonDecode(utf8.decode(bytes.buffer.asUint8List()))
          as Map<String, dynamic>;
  _highlightsCache = {
    for (final e in map.entries)
      int.parse(e.key): <int>[for (final w in e.value as List) w as int],
  };
  return _highlightsCache!;
}

/// Converts the per ayah highlighted word indexes into word indexes of the
/// displayed text of the given ayahs, where there is one separator word
/// between consecutive ayahs.
List<int> _highlightedWords(
  List<int> ayahIdxes,
  Map<int, List<int>> highlights,
) {
  final List<int> ret = [];
  int offset = 0;
  for (final ayahIdx in ayahIdxes) {
    final wordCount =
        QuranText.instance.ayahText(ayahIdx).split('\u200c').length;
    for (final w in highlights[ayahIdx] ?? const <int>[]) {
      // out of range indexes are ignored
      if (w >= 0 && w < wordCount) ret.add(offset + w);
    }
    offset += wordCount + 1; // +1 for the separator
  }
  return ret;
}

MutashabihaAyat ayatFromJsonObj(
  dynamic m,
  int ctx, [
  Map<int, List<int>> highlights = const {},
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
      highlightedWords: _highlightedWords(ayahIdxes, highlights),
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
    try {
      int ctx = (m["ctx"] as int?) ?? 0;
      MutashabihaAyat src = ayatFromJsonObj(m["src"], ctx, highlights);
      List<MutashabihaAyat> matches = [];
      for (final match in m["muts"] as List<dynamic>) {
        matches.add(ayatFromJsonObj(match, ctx, highlights));
      }
      mutashabihat.add(Mutashabiha(src, matches));
    } catch (e) {
      rethrow;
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
      try {
        int ctx = (m["ctx"] as int?) ?? 0;
        MutashabihaAyat src = ayatFromJsonObj(m["src"], ctx, highlights);
        List<MutashabihaAyat> matches = [];
        for (final match in m["muts"] as List<dynamic>) {
          matches.add(ayatFromJsonObj(match, ctx, highlights));
        }
        mutashabihat.add(Mutashabiha(src, matches));
      } catch (e) {
        rethrow;
      }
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
