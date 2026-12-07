import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:quran_memorization_helper/models/ayat.dart';
import 'package:quran_memorization_helper/models/settings.dart';
import 'package:quran_memorization_helper/quran_data/ayat.dart';
import 'package:quran_memorization_helper/quran_data/quran_text.dart';
import 'package:quran_memorization_helper/tilawa/native_engine.dart';
import 'package:quran_memorization_helper/tilawa/recitation.dart';
import 'package:quran_memorization_helper/utils/colors.dart';
import 'package:quran_memorization_helper/utils/utils.dart';

/// Displays an end-of-session bottom sheet listing words flagged as mistakes
/// and/or manually hinted during a recitation session.
///
/// Returns the user-selected [Ayat] entries to add to [ParaAyatModel], or `null`
/// if dismissed. Never mutates [paraModel] directly.
Future<List<Ayat>?> showRecitationReviewSheet(
  BuildContext context, {
  required RecitationSessionSummary summary,
  required ParaAyatModel paraModel,
}) {
  return showModalBottomSheet<List<Ayat>>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (context) {
      return RecitationReviewSheet(summary: summary, paraModel: paraModel);
    },
  );
}

class _AyahReviewGroup {
  final int ayahIdx;
  final List<RecitationFlaggedWord> words;
  const _AyahReviewGroup(this.ayahIdx, this.words);
}

class RecitationReviewSheet extends StatefulWidget {
  final RecitationSessionSummary summary;
  final ParaAyatModel paraModel;
  final Future<void> Function(Int16List samples, VoidCallback onComplete)?
      onPlayClip;
  final Future<void> Function()? onStopClip;

  const RecitationReviewSheet({
    super.key,
    required this.summary,
    required this.paraModel,
    this.onPlayClip,
    this.onStopClip,
  });

  @override
  State<RecitationReviewSheet> createState() => _RecitationReviewSheetState();
}

class _RecitationReviewSheetState extends State<RecitationReviewSheet> {
  late final List<_AyahReviewGroup> _groups;
  final Set<(int, int)> _alreadySaved = {};
  final Set<(int, int)> _selected = {};
  (int, int)? _playingKey;

  @override
  void dispose() {
    if (_playingKey != null) {
      _stopPlayback();
    }
    super.dispose();
  }

  Future<void> _stopPlayback() async {
    final stopFn = widget.onStopClip ?? NativeAudioPlayback.stop;
    if (mounted && _playingKey != null) {
      setState(() => _playingKey = null);
    } else {
      _playingKey = null;
    }
    await stopFn();
  }

  Future<void> _toggleClip(RecitationFlaggedWord w) async {
    final clip = w.audioClip;
    if (clip == null || clip.isEmpty) return;
    final key = (w.ayahIdx, w.wordIdx);
    if (_playingKey == key) {
      await _stopPlayback();
      return;
    }
    setState(() => _playingKey = key);
    final playFn =
        widget.onPlayClip ??
        (samples, onComplete) =>
            NativeAudioPlayback.playPcm16(samples, onComplete: onComplete);
    await playFn(clip, () {
      if (mounted && _playingKey == key) {
        setState(() => _playingKey = null);
      }
    });
  }

  Widget _buildPlayButton(
    RecitationFlaggedWord w,
    ThemeData theme, {
    bool compact = false,
  }) {
    final key = (w.ayahIdx, w.wordIdx);
    final isPlaying = _playingKey == key;
    return IconButton(
      onPressed: () => _toggleClip(w),
      tooltip: isPlaying ? 'Stop clip' : 'Play clip',
      visualDensity: compact ? VisualDensity.compact : null,
      padding: compact ? EdgeInsets.zero : null,
      constraints:
          compact ? const BoxConstraints(minWidth: 32, minHeight: 32) : null,
      icon: Icon(
        isPlaying ? Icons.stop_circle : Icons.play_circle_outline,
        color: isPlaying ? theme.colorScheme.primary : null,
      ),
    );
  }

  @override
  void initState() {
    super.initState();
    final byAyah = <int, List<RecitationFlaggedWord>>{};
    for (final item in widget.summary.items) {
      (byAyah[item.ayahIdx] ??= []).add(item);
      final existing = widget.paraModel.getAyahInDB(item.ayahIdx);
      final saved =
          existing != null && existing.markedWords.contains(item.wordIdx);
      final key = (item.ayahIdx, item.wordIdx);
      if (saved) {
        _alreadySaved.add(key);
      } else {
        _selected.add(key);
      }
    }
    final sortedAyahs = byAyah.keys.toList()..sort();
    _groups = [
      for (final a in sortedAyahs) _AyahReviewGroup(a, byAyah[a]!),
    ];
  }

  List<(int, int)> get _selectableKeys => [
    for (final item in widget.summary.items)
      if (!_alreadySaved.contains((item.ayahIdx, item.wordIdx)))
        (item.ayahIdx, item.wordIdx),
  ];

  void _toggleWord(int ayahIdx, int wordIdx) {
    final key = (ayahIdx, wordIdx);
    if (_alreadySaved.contains(key)) return;
    setState(() {
      if (!_selected.remove(key)) {
        _selected.add(key);
      }
    });
  }

  void _toggleSelectAll() {
    final selectable = _selectableKeys;
    if (selectable.isEmpty) return;
    setState(() {
      if (_selected.isNotEmpty) {
        _selected.clear();
      } else {
        _selected.addAll(selectable);
      }
    });
  }

  List<Ayat> _buildSelectedAyats() {
    final byAyah = <int, List<int>>{};
    for (final (ayahIdx, wordIdx) in _selected) {
      (byAyah[ayahIdx] ??= []).add(wordIdx);
    }
    final ayahs = byAyah.keys.toList()..sort();
    final hasText = QuranText.instance.ayahCount() > 0;
    return [
      for (final a in ayahs)
        Ayat(
          hasText ? QuranText.instance.ayahText(a) : '',
          byAyah[a]!..sort(),
          ayahIdx: a,
        ),
    ];
  }

  String _subtitleText() {
    final m = widget.summary.mistakeCount;
    final h = widget.summary.hintCount;
    final parts = <String>[];
    if (m > 0) parts.add('$m ${m == 1 ? 'mistake' : 'mistakes'}');
    if (h > 0) parts.add('$h ${h == 1 ? 'hint' : 'hints'}');
    return '${parts.join(', ')} — select words to add to Marked Ayahs';
  }

  Widget _buildAyahRichText(_AyahReviewGroup group, ThemeData theme) {
    final hasText = QuranText.instance.ayahCount() > 0;
    if (!hasText) {
      return Text(
        Ayat('', const [], ayahIdx: group.ayahIdx).surahAyahText(),
        style: theme.textTheme.bodyLarge,
      );
    }
    final words = QuranText.instance.ayahText(group.ayahIdx).split('\u200c');
    final savedWords =
        widget.paraModel.getAyahInDB(group.ayahIdx)?.markedWords ?? const [];
    final flaggedStyle = recitationWordStyle(WordDisplay.hinted, theme);
    final unselectedFlaggedStyle = TextStyle(
      inherit: true,
      decoration: TextDecoration.underline,
      decorationStyle: TextDecorationStyle.dotted,
      color: theme.colorScheme.onSurfaceVariant,
    );
    final flaggedIndices = {for (final w in group.words) w.wordIdx};

    final spans = <TextSpan>[];
    for (int i = 0; i < words.length; i++) {
      final key = (group.ayahIdx, i);
      TextStyle? style;
      if (_selected.contains(key)) {
        style = flaggedStyle;
      } else if (savedWords.contains(i)) {
        style = const TextStyle(inherit: true, color: markedWordFgColor);
      } else if (flaggedIndices.contains(i)) {
        style = unselectedFlaggedStyle;
      }
      spans.add(TextSpan(text: '${words[i]} ', style: style));
    }

    final isIndoPk = isIndoPak(Settings.instance.mushaf);
    return RichText(
      text: TextSpan(
        children: spans,
        style: TextStyle(
          color: theme.textTheme.bodyMedium?.color,
          fontFamily: getQuranFont(),
          fontSize: Settings.instance.fontSize.toDouble(),
          letterSpacing: 0,
          wordSpacing: Settings.wordSpacing,
          height: isIndoPk ? 1.7 : null,
        ),
      ),
      softWrap: true,
      textAlign: TextAlign.right,
      textDirection: TextDirection.rtl,
    );
  }

  String _reasonLabel(RecitationFlaggedWord w) {
    if (_alreadySaved.contains((w.ayahIdx, w.wordIdx))) {
      return 'Already marked';
    }
    if (w.isMistake && w.isHint) return 'Mistake · Hint';
    if (w.isMistake) return 'Mistake';
    return 'Hint';
  }

  Widget _buildGroupTile(_AyahReviewGroup group, ThemeData theme) {
    final label = Ayat('', const [], ayahIdx: group.ayahIdx).surahAyahText();
    final ayahRichText = _buildAyahRichText(group, theme);

    if (group.words.length == 1) {
      final w = group.words.first;
      final key = (w.ayahIdx, w.wordIdx);
      final saved = _alreadySaved.contains(key);
      final hasClip = w.audioClip != null && w.audioClip!.isNotEmpty;
      return CheckboxListTile(
        value: saved ? true : _selected.contains(key),
        onChanged: saved ? null : (_) => _toggleWord(w.ayahIdx, w.wordIdx),
        controlAffinity: ListTileControlAffinity.leading,
        title: ayahRichText,
        subtitle: Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Text('$label · ${_reasonLabel(w)}'),
        ),
        secondary: hasClip ? _buildPlayButton(w, theme) : null,
      );
    }

    // Multiple flagged words in the same ayah: show the ayah once with
    // per-word FilterChips underneath so each word can be toggled individually.
    final hasText = QuranText.instance.ayahCount() > 0;
    final ayahWords =
        hasText
            ? QuranText.instance.ayahText(group.ayahIdx).split('\u200c')
            : const <String>[];

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ayahRichText,
          const SizedBox(height: 6),
          Text(label, style: theme.textTheme.bodySmall),
          const SizedBox(height: 6),
          Directionality(
            textDirection: TextDirection.rtl,
            child: Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                for (final w in group.words)
                  Builder(
                    builder: (context) {
                      final key = (w.ayahIdx, w.wordIdx);
                      final saved = _alreadySaved.contains(key);
                      final wordText =
                          w.wordIdx < ayahWords.length
                              ? ayahWords[w.wordIdx]
                              : '#${w.wordIdx + 1}';
                      final hasClip =
                          w.audioClip != null && w.audioClip!.isNotEmpty;
                      final chip = FilterChip(
                        selected: saved ? true : _selected.contains(key),
                        onSelected:
                            saved
                                ? null
                                : (_) => _toggleWord(w.ayahIdx, w.wordIdx),
                        label: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              wordText,
                              style: TextStyle(
                                fontFamily: getQuranFont(),
                                fontSize: 18,
                              ),
                            ),
                            const SizedBox(width: 6),
                            Text(
                              _reasonLabel(w),
                              textDirection: TextDirection.ltr,
                              style: theme.textTheme.labelSmall,
                            ),
                          ],
                        ),
                      );
                      if (!hasClip) return chip;
                      return Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          chip,
                          _buildPlayButton(w, theme, compact: true),
                        ],
                      );
                    },
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final selectable = _selectableKeys;
    final maxHeight = MediaQuery.sizeOf(context).height * 0.85;

    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: maxHeight),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 8, 8),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Recitation Review',
                        style: theme.textTheme.titleMedium,
                      ),
                      const SizedBox(height: 2),
                      Text(
                        _subtitleText(),
                        style: theme.textTheme.bodySmall,
                      ),
                    ],
                  ),
                ),
                if (selectable.isNotEmpty)
                  TextButton(
                    onPressed: _toggleSelectAll,
                    child: Text(_selected.isNotEmpty ? 'Clear' : 'Select all'),
                  ),
              ],
            ),
          ),
          const Divider(height: 1),
          Flexible(
            child: ListView.separated(
              shrinkWrap: true,
              itemCount: _groups.length,
              separatorBuilder: (_, _) => const Divider(height: 1),
              itemBuilder: (context, index) {
                return _buildGroupTile(_groups[index], theme);
              },
            ),
          ),
          const Divider(height: 1),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(
                  onPressed: () => Navigator.of(context).pop(null),
                  child: const Text('Dismiss'),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  onPressed:
                      _selected.isEmpty
                          ? null
                          : () =>
                              Navigator.of(context).pop(_buildSelectedAyats()),
                  child: Text('Add Selected (${_selected.length})'),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
