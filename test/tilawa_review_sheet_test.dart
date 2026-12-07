import 'dart:io';

import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:quran_memorization_helper/models/ayat.dart';
import 'package:quran_memorization_helper/models/settings.dart';
import 'package:quran_memorization_helper/quran_data/ayat.dart';
import 'package:quran_memorization_helper/quran_data/quran_text.dart';
import 'package:quran_memorization_helper/tilawa/recitation.dart';
import 'package:quran_memorization_helper/widgets/recitation_review_sheet.dart';

class _TempPathProvider extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  final String dirPath;
  _TempPathProvider(this.dirPath);

  @override
  Future<String?> getApplicationDocumentsPath() async => dirPath;
}

void main() {
  late Directory tempDir;

  setUpAll(() {
    tempDir = Directory.systemTemp.createTempSync('tilawa_review_test_');
    PathProviderPlatform.instance = _TempPathProvider(tempDir.path);
    QuranText.instance.loadData(Mushaf.Indopak16Line);
  });

  tearDownAll(() {
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  test('ParaAyatModel.merge cleanly merges interleaved new and existing ayahs', () {
    final model = ParaAyatModel();
    model.addAyahs([
      Ayat('', [1], ayahIdx: 10),
      Ayat('', [2], ayahIdx: 20),
    ]);
    model.merge([
      Ayat('', [0], ayahIdx: 5),
      Ayat('', [2, 3], ayahIdx: 20),
      Ayat('', [4], ayahIdx: 10),
    ]);

    expect(model.ayahs.map((a) => a.ayahIdx).toList(), [5, 10, 20]);
    expect(model.getAyahInDB(5)!.markedWords, [0]);
    expect(model.getAyahInDB(10)!.markedWords, [1, 4]);
    expect(model.getAyahInDB(20)!.markedWords, [2, 3]);
    model.timer?.cancel();
  });

  testWidgets('RecitationReviewSheet never auto-adds on Dismiss and adds only selected words', (
    tester,
  ) async {
    final model = ParaAyatModel();
    // Pre-mark ayah 1 word 0 so we also test the "Already marked" handling.
    model.addAyahs([
      Ayat(QuranText.instance.ayahText(1), [0], ayahIdx: 1),
    ]);
    model.timer?.cancel();

    const summary = RecitationSessionSummary([
      RecitationFlaggedWord(ayahIdx: 1, wordIdx: 0, isMistake: true, isHint: false),
      RecitationFlaggedWord(ayahIdx: 2, wordIdx: 1, isMistake: true, isHint: false),
      RecitationFlaggedWord(ayahIdx: 5, wordIdx: 0, isMistake: true, isHint: false),
      RecitationFlaggedWord(ayahIdx: 5, wordIdx: 2, isMistake: false, isHint: true),
    ]);

    List<Ayat>? result;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) {
              return ElevatedButton(
                onPressed: () async {
                  result = await showRecitationReviewSheet(
                    context,
                    summary: summary,
                    paraModel: model,
                  );
                },
                child: const Text('Open'),
              );
            },
          ),
        ),
      ),
    );

    // 1. Open and Dismiss -> returns null and ParaAyatModel stays untouched.
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();

    expect(find.text('Recitation Review'), findsOneWidget);
    // 3 selectable words pre-selected (ayah 1 word 0 is already marked).
    expect(find.text('Add Selected (3)'), findsOneWidget);
    expect(find.textContaining('Already marked'), findsOneWidget);

    await tester.tap(find.text('Dismiss'));
    await tester.pumpAndSettle();
    expect(result, isNull);
    expect(model.ayahs.length, 1);

    // 2. Open again, uncheck ayah 2 word 1 (single-word checkbox) and one chip
    //    on ayah 5, leaving only 1 word selected -> returns only that word.
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();

    // Toggle the single-word CheckboxListTile for ayah 2 (the 2nd checkbox; 1st is disabled already-marked ayah 1).
    final checkboxes = find.byType(CheckboxListTile);
    expect(checkboxes, findsNWidgets(2));
    await tester.tap(checkboxes.at(1));
    await tester.pumpAndSettle();
    expect(find.text('Add Selected (2)'), findsOneWidget);

    // Toggle the first FilterChip on ayah 5 (word 0) off, keeping word 2 (Hint).
    final chips = find.byType(FilterChip);
    expect(chips, findsNWidgets(2));
    await tester.tap(chips.first);
    await tester.pumpAndSettle();
    expect(find.text('Add Selected (1)'), findsOneWidget);

    await tester.tap(find.text('Add Selected (1)'));
    await tester.pumpAndSettle();

    expect(result, isNotNull);
    expect(result!.length, 1);
    expect(result!.first.ayahIdx, 5);
    expect(result!.first.markedWords, [2]);

    model.merge(result!);
    expect(model.getAyahInDB(5)!.markedWords, [2]);
    expect(model.getAyahInDB(2), isNull);
    model.timer?.cancel();
  });

  testWidgets('RecitationReviewSheet plays and stops attached mistake audio clips', (
    tester,
  ) async {
    final model = ParaAyatModel();
    final clip = Int16List.fromList([100, -100, 200, -200]);
    final summary = RecitationSessionSummary([
      RecitationFlaggedWord(
        ayahIdx: 1,
        wordIdx: 2,
        isMistake: true,
        isHint: false,
        audioClip: clip,
      ),
      const RecitationFlaggedWord(
        ayahIdx: 2,
        wordIdx: 0,
        isMistake: false,
        isHint: true,
      ),
    ]);

    Int16List? playedSamples;
    VoidCallback? capturedComplete;
    int stopCalls = 0;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: RecitationReviewSheet(
            summary: summary,
            paraModel: model,
            onPlayClip: (samples, onComplete) async {
              playedSamples = samples;
              capturedComplete = onComplete;
            },
            onStopClip: () async {
              stopCalls++;
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Only the item with an audioClip gets a play button.
    expect(find.byIcon(Icons.play_circle_outline), findsOneWidget);
    expect(find.byIcon(Icons.stop_circle), findsNothing);

    await tester.tap(find.byIcon(Icons.play_circle_outline));
    await tester.pump();
    expect(playedSamples, equals(clip));
    expect(find.byIcon(Icons.stop_circle), findsOneWidget);

    // Tapping stop ends playback.
    await tester.tap(find.byIcon(Icons.stop_circle));
    await tester.pump();
    expect(stopCalls, 1);
    expect(find.byIcon(Icons.play_circle_outline), findsOneWidget);

    // Playing again and completing naturally resets the icon to play.
    await tester.tap(find.byIcon(Icons.play_circle_outline));
    await tester.pump();
    expect(find.byIcon(Icons.stop_circle), findsOneWidget);
    capturedComplete?.call();
    await tester.pump();
    expect(find.byIcon(Icons.play_circle_outline), findsOneWidget);

    model.timer?.cancel();
  });
}
