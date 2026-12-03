import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:quran_memorization_helper/debug/mutashabiha_hl_editor.dart';
import 'package:quran_memorization_helper/models/settings.dart';
import 'package:quran_memorization_helper/quran_data/ayat.dart';
import 'package:quran_memorization_helper/quran_data/surahs.dart';
import 'package:quran_memorization_helper/utils/colors.dart';
import 'package:quran_memorization_helper/utils/utils.dart';

/// The text of a mutashabiha ayah with its highlights. In the (temporary)
/// highlights edit mode, tapping a word toggles its highlight.
class _MutashabihaAyahText extends StatefulWidget {
  final MutashabihaAyat ayah;
  const _MutashabihaAyahText(this.ayah);

  @override
  State<_MutashabihaAyahText> createState() => _MutashabihaAyahTextState();
}

class _MutashabihaAyahTextState extends State<_MutashabihaAyahText> {
  final List<TapGestureRecognizer> _recognizers = [];

  void _disposeRecognizers() {
    for (final r in _recognizers) {
      r.dispose();
    }
    _recognizers.clear();
  }

  @override
  void dispose() {
    _disposeRecognizers();
    super.dispose();
  }

  /// One span per word, each with its own tap recognizer
  List<TextSpan> _editableSpans(Color highlightColor) {
    final editor = MutashabihaHlEditor.instance;
    final highlighted = editor.highlightedWords(widget.ayah);
    final words = widget.ayah.text.split("\u200c");
    final List<TextSpan> spans = [];
    for (int i = 0; i < words.length; ++i) {
      final recognizer =
          TapGestureRecognizer()..onTap = () => editor.toggle(widget.ayah, i);
      _recognizers.add(recognizer);
      spans.add(
        TextSpan(
          text: "${words[i]} ",
          style:
              highlighted.contains(i)
                  ? TextStyle(inherit: true, color: highlightColor)
                  : null,
          recognizer: recognizer,
        ),
      );
    }
    return spans;
  }

  @override
  Widget build(BuildContext context) {
    final editor = MutashabihaHlEditor.instance;
    return ListenableBuilder(
      listenable: editor,
      builder: (context, _) {
        _disposeRecognizers();
        final highlightColor = mutashabihaHighlightColor(context);
        return RichText(
          text: TextSpan(
            children:
                editor.enabled
                    ? _editableSpans(highlightColor)
                    : textSpansForAyah(
                      widget.ayah,
                      highlightColor: highlightColor,
                    ),
            style: TextStyle(
              color: Theme.of(context).textTheme.bodyMedium?.color,
              fontFamily: getQuranFont(),
              fontSize: Settings.instance.fontSize.toDouble(),
              letterSpacing: 0,
              wordSpacing: Settings.wordSpacing,
              height: isIndoPak(Settings.instance.mushaf) ? 1.7 : null,
            ),
          ),
          softWrap: true,
          textAlign: TextAlign.right,
          textDirection: TextDirection.rtl,
        );
      },
    );
  }
}

/// "Surah:Ayahs - Para: N", in edit mode also with the absolute ayah indexes
String _ayahInfo(MutashabihaAyat a) {
  final info =
      "${surahNameForIdx(a.surahIdx)}:${a.surahAyahIndexesString()} - ${paraText()}: ${a.paraNumber()}";
  if (!MutashabihaHlEditor.instance.enabled) return info;
  return "$info [${a.ayahIdxes.join(",")}]";
}

class MutashabihaAyatListItem extends StatelessWidget {
  final Mutashabiha mutashabiha;
  final VoidCallback? onLongPress;
  final VoidCallback? onTap;
  final VoidCallback? onGoto;
  final Function(int) onGotoMutashabiha;

  const MutashabihaAyatListItem({
    super.key,
    required this.mutashabiha,
    required this.onGotoMutashabiha,
    this.onLongPress,
    this.onTap,
    this.onGoto,
  });

  List<Widget> _buildMatches(BuildContext context) {
    List<Widget> widgets = [];
    widgets.add(const Divider(height: 2));
    for (final m in mutashabiha.matches) {
      widgets.add(
        ListTile(
          title: _MutashabihaAyahText(m),
          subtitle: Row(
            children: [
              Flexible(child: Text(_ayahInfo(m))),
              IconButton(
                icon: const Icon(Icons.open_in_new),
                onPressed: () {
                  onGotoMutashabiha(m.ayahIdx);
                },
              ),
            ],
          ),
        ),
      );
      widgets.add(const Divider(height: 1));
    }
    return widgets;
  }

  @override
  Widget build(BuildContext context) {
    final editor = MutashabihaHlEditor.instance;
    return ListenableBuilder(
      listenable: editor,
      builder: (context, _) {
        final Widget title = _MutashabihaAyahText(mutashabiha.src);
        return ExpansionTile(
          // recreate on edit mode change so that it starts expanded in it
          key: ValueKey(editor.enabled),
          initiallyExpanded: editor.enabled,
          title:
              onLongPress != null
                  ? GestureDetector(onLongPress: onLongPress, child: title)
                  : title,
          subtitle: Row(
            children: [
              Flexible(child: Text(_ayahInfo(mutashabiha.src))),
              if (onGoto != null)
                IconButton(onPressed: onGoto, icon: const Icon(Icons.shortcut)),
            ],
          ),
          children: _buildMatches(context),
        );
      },
    );
  }
}
