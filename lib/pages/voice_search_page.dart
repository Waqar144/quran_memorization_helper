import 'package:flutter/material.dart';
import 'package:quran_memorization_helper/models/routing.dart';
import 'package:quran_memorization_helper/models/settings.dart';
import 'package:quran_memorization_helper/pages/page_constants.dart';
import 'package:quran_memorization_helper/quran_data/ayat.dart';
import 'package:quran_memorization_helper/quran_data/para_bounds.dart';
import 'package:quran_memorization_helper/quran_data/quran_text.dart';
import 'package:quran_memorization_helper/tilawa/recitation.dart';
import 'package:quran_memorization_helper/tilawa/voice_search.dart';
import 'package:quran_memorization_helper/utils/colors.dart';
import 'package:quran_memorization_helper/utils/utils.dart';

class VoiceSearchPage extends StatefulWidget {
  final VoiceSearchPageArgs args;
  final VoiceSearchController? controller;
  final bool autoStart;

  const VoiceSearchPage(
    this.args, {
    super.key,
    this.controller,
    this.autoStart = true,
  });

  @override
  State<VoiceSearchPage> createState() => _VoiceSearchPageState();
}

class _VoiceSearchPageState extends State<VoiceSearchPage>
    with WidgetsBindingObserver {
  late final VoiceSearchController _controller;
  late final bool _ownsController;

  @override
  void initState() {
    super.initState();
    _ownsController = widget.controller == null;
    _controller = widget.controller ?? VoiceSearchController();
    WidgetsBinding.instance.addObserver(this);
    if (widget.autoStart) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _controller.startListening();
        }
      });
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (_ownsController) {
      _controller.dispose();
    } else {
      _controller.stopListening();
    }
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) {
      _controller.stopListening();
    }
  }

  Future<void> _previewMatch(VoiceSearchMatch match) async {
    await _controller.stopListening();
    if (!mounted) return;
    final page = pageForWord(match.ayahIdx, match.firstTilawaWord);
    await Navigator.of(context).pushNamed(
      goToPageModal,
      arguments: ReadOnlyQuranPageArgs(
        widget.args.model,
        page,
        ayahsToHighlight: match.spannedAyahs,
      ),
    );
  }

  Future<void> _jumpToMatch(VoiceSearchMatch match) async {
    await _controller.stopListening();
    if (!mounted) return;
    final page = pageForWord(match.ayahIdx, match.firstTilawaWord);
    Navigator.of(context).pop<int>(page);
  }

  Widget _buildStatusBanner(ThemeData theme) {
    final status = _controller.status;
    final matches = _controller.matches;
    final error = _controller.error;
    final phCount = _controller.phonemeCount;

    if (error != null) {
      return Material(
        color: theme.colorScheme.errorContainer,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          child: Row(
            children: [
              Icon(
                Icons.error_outline,
                size: 20,
                color: theme.colorScheme.onErrorContainer,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  error,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onErrorContainer,
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }

    if (status == VoiceSearchStatus.loading) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const LinearProgressIndicator(minHeight: 2),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: Row(
              children: [
                Text(
                  'Preparing offline voice model…',
                  style: theme.textTheme.bodySmall,
                ),
              ],
            ),
          ),
        ],
      );
    }

    if (status == VoiceSearchStatus.listening) {
      final String label;
      if (phCount > 0) {
        label = 'Listening… pause when finished to search';
      } else {
        label = 'Listening… recite a word or phrase';
      }
      return Material(
        color: theme.colorScheme.primaryContainer.withAlpha(110),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: Row(
            children: [
              Icon(Icons.graphic_eq, size: 18, color: theme.colorScheme.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  label,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurface,
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }

    if (matches.isNotEmpty) {
      final count = matches.length;
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
        child: Row(
          children: [
            Text(
              '$count ${count == 1 ? 'match' : 'matches'} found',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      );
    }

    return const SizedBox.shrink();
  }

  Widget _buildEmptyState(ThemeData theme) {
    final status = _controller.status;
    final error = _controller.error;
    final phCount = _controller.phonemeCount;

    if (status == VoiceSearchStatus.loading) {
      return const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircularProgressIndicator(),
            SizedBox(height: 16),
            Text('Loading voice search…'),
          ],
        ),
      );
    }

    if (error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.mic_off, size: 48, color: theme.colorScheme.error),
              const SizedBox(height: 12),
              Text(
                'Could not start voice search',
                style: theme.textTheme.titleMedium,
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 6),
              Text(
                error,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
                textAlign: TextAlign.center,
              ),
            ],
          ),
        ),
      );
    }

    if (status == VoiceSearchStatus.listening) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              CircleAvatar(
                radius: 34,
                backgroundColor: theme.colorScheme.primaryContainer,
                child: Icon(
                  Icons.mic,
                  size: 34,
                  color: theme.colorScheme.onPrimaryContainer,
                ),
              ),
              const SizedBox(height: 16),
              Text(
                phCount > 0 ? 'Listening…' : 'Recite a word or phrase',
                style: theme.textTheme.titleMedium,
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 8),
              Text(
                phCount > 0
                    ? 'Pause briefly when finished to run the search.'
                    : 'Search runs automatically when you pause, even for a single word.',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
                textAlign: TextAlign.center,
              ),
            ],
          ),
        ),
      );
    }

    final noMatchesAfterSpeech =
        _controller.hasSearched || phCount >= VoiceSearcher.minQueryPhonemes;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              noMatchesAfterSpeech ? Icons.search_off : Icons.mic_none,
              size: 48,
              color: theme.colorScheme.onSurfaceVariant,
            ),
            const SizedBox(height: 12),
            Text(
              noMatchesAfterSpeech
                  ? 'No matching ayahs found'
                  : 'Tap the microphone to search by voice',
              style: theme.textTheme.titleMedium,
              textAlign: TextAlign.center,
            ),
            if (noMatchesAfterSpeech) ...[
              const SizedBox(height: 6),
              Text(
                'Try speaking clearly or adding another word.',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
                textAlign: TextAlign.center,
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildMatchCard(VoiceSearchMatch match, ThemeData theme) {
    final isIndoPk = isIndoPak(Settings.instance.mushaf);
    final ayah = Ayat(
      QuranText.instance.ayahText(match.ayahIdx),
      match.matchedWords,
      ayahIdx: match.ayahIdx,
    );
    final pct = (match.confidence * 100).round();
    final paraNum = paraForAyah(match.ayahIdx) + 1;

    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => _previewMatch(match),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 6),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              RichText(
                text: TextSpan(
                  children: textSpansForAyah(ayah),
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
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '${ayah.surahAyahText()} · ${paraText()} $paraNum',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.secondaryContainer,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Text(
                      '$pct%',
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: theme.colorScheme.onSecondaryContainer,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: 'Go to page',
                    visualDensity: VisualDensity.compact,
                    onPressed: () => _jumpToMatch(match),
                    icon: const Icon(Icons.shortcut),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildBottomControls(ThemeData theme) {
    final status = _controller.status;
    final hasQuery =
        _controller.matches.isNotEmpty || _controller.phonemeCount > 0;

    return BottomAppBar(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          if (status == VoiceSearchStatus.listening) ...[
            FilledButton.icon(
              style: FilledButton.styleFrom(
                backgroundColor: Colors.red,
                foregroundColor: Colors.white,
              ),
              onPressed: _controller.stopListening,
              icon: const Icon(Icons.stop),
              label: const Text('Stop'),
            ),
            if (hasQuery) ...[
              const SizedBox(width: 12),
              OutlinedButton.icon(
                onPressed: _controller.clear,
                icon: const Icon(Icons.refresh),
                label: const Text('New Phrase'),
              ),
            ],
          ] else if (status == VoiceSearchStatus.loading)
            FilledButton.icon(
              onPressed: null,
              icon: const SizedBox.square(
                dimension: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
              label: const Text('Loading…'),
            )
          else ...[
            FilledButton.icon(
              onPressed: _controller.startListening,
              icon: const Icon(Icons.mic),
              label: Text(
                _controller.matches.isEmpty
                    ? 'Start Listening'
                    : 'Search Again',
              ),
            ),
            if (hasQuery) ...[
              const SizedBox(width: 12),
              OutlinedButton.icon(
                onPressed: _controller.clear,
                icon: const Icon(Icons.clear),
                label: const Text('Clear'),
              ),
            ],
          ],
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ListenableBuilder(
      listenable: _controller,
      builder: (context, _) {
        final matches = _controller.matches;
        return Scaffold(
          appBar: AppBar(title: const Text('Voice Search')),
          bottomNavigationBar: _buildBottomControls(theme),
          body: SafeArea(
            child: Column(
              children: [
                _buildStatusBanner(theme),
                Expanded(
                  child:
                      matches.isEmpty
                          ? _buildEmptyState(theme)
                          : ListView.builder(
                            padding: const EdgeInsets.symmetric(vertical: 4),
                            itemCount: matches.length,
                            itemBuilder: (context, index) {
                              return _buildMatchCard(matches[index], theme);
                            },
                          ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
