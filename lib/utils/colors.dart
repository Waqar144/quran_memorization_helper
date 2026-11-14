import 'package:flutter/material.dart';
import 'package:quran_memorization_helper/quran_data/ayat.dart';

final markedWordBgColorLight = Colors.red.shade100;
final markedWordBgColorDark = Colors.red.withAlpha(80);
const markedWordFgColor = Colors.red;

/// Color for the confusing words of a mutashabiha ayah
Color mutashabihaHighlightColor(BuildContext context) =>
    Theme.of(context).brightness == Brightness.dark
        ? Colors.lightBlue.shade300
        : Colors.blue.shade700;

/// Returns text spans for ayah where marked words are colored red.
/// If [ayah] is a [MutashabihaAyat], its highlighted words are colored with
/// [highlightColor].
List<TextSpan> textSpansForAyah(Ayat ayah, {Color? highlightColor}) {
  final List<String> words = ayah.text.split("\u200c");
  List<TextSpan> ret = [];
  String currentString = "";

  for (int i = 0; i < words.length; ++i) {
    if (ayah.markedWords.contains(i)) {
      // first add existing string
      if (currentString.isNotEmpty) {
        ret.add(TextSpan(text: currentString));
        currentString = "";
      }
      // now add the span for mistake
      ret.add(
        TextSpan(
          text: "${words[i]} ",
          style: TextStyle(inherit: true, color: markedWordFgColor),
        ),
      );
    } else if (highlightColor != null &&
        ayah is MutashabihaAyat &&
        ayah.highlightedWords.contains(i)) {
      if (currentString.isNotEmpty) {
        ret.add(TextSpan(text: currentString));
        currentString = "";
      }
      ret.add(
        TextSpan(
          text: "${words[i]} ",
          style: TextStyle(inherit: true, color: highlightColor),
        ),
      );
    } else {
      currentString += "${words[i]} ";
    }
  }

  if (currentString.isNotEmpty) {
    ret.add(TextSpan(text: currentString));
  }

  return ret;
}
