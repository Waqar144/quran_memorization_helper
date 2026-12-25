import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:quran_memorization_helper/quran_data/surahs.dart';
import 'package:quran_memorization_helper/tilawa/follower.dart';

/// Fast, zero-ONNX CI regression suite over real streaming Zipformer traces
/// auto-extracted from `test/tilawa_corpus/` by `./tool/eval_tilawa_corpus.sh --dump-fixtures`.
///
/// Guards every currently-passing clip in the corpus against streaming-follower
/// regressions (`immediate_sub`, `lookahead_verify`, `stall`, and `CompletedWordSite`
/// framing for verifier-handled slips). The companion C++ binary
/// `word_verifier_corpus_test` guards the real v5 log-prob scoring on the same corpus.
void main() {
  late Reference ref;
  late List<String> tokens;
  late List<Map<String, dynamic>> clips;

  setUpAll(() {
    final manifest =
        jsonDecode(File('assets/tilawa/lite-manifest.json').readAsStringSync())
            as Map<String, dynamic>;
    tokens =
        (manifest['tokens'] as String).runes
            .map(String.fromCharCode)
            .toList();
    final surahStarts = [
      for (int s = 0; s < 114; s++) toAbsoluteAyahOffset(s, 0),
    ];
    ref = Reference.buildFromText(
      File('assets/tilawa/phonemes-v3.txt').readAsStringSync(),
      tokens,
      surahStarts,
    );
    final rawGz =
        File(
          'test/tilawa_corpus/fixtures/streaming_traces.json.gz',
        ).readAsBytesSync();
    final decoded =
        jsonDecode(utf8.decode(gzip.decode(rawGz))) as Map<String, dynamic>;
    clips = (decoded['clips'] as List).cast<Map<String, dynamic>>();
  });

  test('Real streaming corpus traces preserve follower behavior without regression', () {
    expect(clips, isNotEmpty);

    int guardedPassing = 0;
    int knownFailing = 0;
    final regressions = <String>[];

    for (final clip in clips) {
      final id = clip['id'] as String;
      final ayahIdx = clip['ayahIdx'] as int;
      final wordIdx = clip['tilawaWordIdx'] as int;
      final expectFlag = clip['expectFlag'] as bool;
      final hintAyah = clip['hintAyah'] as int;
      final hintEndAyah = clip['hintEndAyah'] as int;
      final streamingFlagged = clip['streamingFlaggedTarget'] as bool;
      final verifierSiteQueued = clip['verifierSiteQueued'] as bool;
      final verifierSiteHadHints =
          clip['verifierSiteHadHints'] as bool? ?? false;
      final currentlyPassing = clip['currentlyPassing'] as bool;
      final steps = clip['steps'] as List<dynamic>;

      final f = WordFollower(
        ref,
        tokens,
        hintAyah: hintAyah,
        hintEndAyah: hintEndAyah,
        enableMistakeDetection: true,
      );

      final targetKey = WordFollower.wordKey(ayahIdx, wordIdx);
      bool queuedTargetSite = false;
      bool queuedTargetHadHints = false;

      void drainQueued() {
        for (final s in f.pendingVerifierSites) {
          if (s.wordKey == targetKey) {
            queuedTargetSite = true;
            if (s.buildHintObsIds() != null) {
              queuedTargetHadHints = true;
            }
          }
        }
        f.pendingVerifierSites.clear();
      }

      for (final step in steps) {
        if (step == null) {
          f.verifyAtPause();
        } else {
          final pair = step as List<dynamic>;
          final ids = (pair[0] as List<dynamic>).cast<int>();
          final frames = (pair[1] as List<dynamic>).cast<int>();
          f.push(ids, frames: frames);
        }
        drainQueued();
      }
      f.flushPendingVerification();
      drainQueued();

      if (!currentlyPassing) {
        knownFailing++;
        continue;
      }

      guardedPassing++;
      final flagged = f.mistakes.contains(targetKey);
      if (!expectFlag) {
        if (flagged) {
          regressions.add(
            '$id: expected NO_FLAG but streaming follower flagged '
            '(trigger=${f.mistakeTriggers[targetKey]})',
          );
        }
      } else if (streamingFlagged) {
        if (!flagged) {
          regressions.add(
            '$id: expected streaming FLAG but follower missed target word',
          );
        }
      } else if (verifierSiteQueued) {
        if (!flagged && !queuedTargetSite) {
          regressions.add(
            '$id: expected target CompletedWordSite queued for verifier but none was emitted',
          );
        } else if (!flagged && verifierSiteHadHints && !queuedTargetHadHints) {
          regressions.add(
            '$id: expected streaming hint(s) on target CompletedWordSite for verifier ensemble',
          );
        }
      }
    }

    expect(guardedPassing, greaterThan(0));
    expect(
      regressions,
      isEmpty,
      reason:
          'Streaming corpus regressions ($guardedPassing guarded, '
          '$knownFailing known open):\n${regressions.join('\n')}',
    );
  });
}
