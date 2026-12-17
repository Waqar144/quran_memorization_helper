import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:quran_memorization_helper/debug/mistake_clip_recorder.dart';
import 'package:quran_memorization_helper/models/ayat.dart';
import 'package:quran_memorization_helper/models/settings.dart';
import 'package:quran_memorization_helper/quran_data/ayat.dart';
import 'package:quran_memorization_helper/quran_data/quran_text.dart';
import 'package:quran_memorization_helper/quran_data/surahs.dart';
import 'package:quran_memorization_helper/tilawa/follower.dart';
import 'package:quran_memorization_helper/tilawa/recitation.dart';
import 'package:quran_memorization_helper/widgets/recitation_review_sheet.dart';

import 'temp_path_provider.dart';

void main() {
  late TempPathProvider tempPath;

  setUpAll(() {
    tempPath = TempPathProvider.install('mistake_clip_test_');
    QuranText.instance.loadData(Mushaf.Indopak16Line);
  });

  tearDownAll(() {
    tempPath.dispose();
  });

  test('encodePcm16Wav writes valid 16kHz mono PCM16 RIFF/WAVE header and payload', () {
    final samples = Int16List.fromList([0, 1234, -5678, 32767, -32768]);
    final wav = encodePcm16Wav(samples);

    expect(wav.length, 44 + samples.length * 2);
    expect(ascii.decode(wav.sublist(0, 4)), 'RIFF');
    expect(ascii.decode(wav.sublist(8, 12)), 'WAVE');
    expect(ascii.decode(wav.sublist(12, 16)), 'fmt ');
    expect(ascii.decode(wav.sublist(36, 40)), 'data');

    final bd = ByteData.sublistView(wav);
    expect(bd.getUint32(4, Endian.little), 36 + samples.length * 2);
    expect(bd.getUint16(20, Endian.little), 1); // PCM
    expect(bd.getUint16(22, Endian.little), 1); // mono
    expect(bd.getUint32(24, Endian.little), 16000);
    expect(bd.getUint32(28, Endian.little), 32000);
    expect(bd.getUint16(34, Endian.little), 16);
    expect(bd.getUint32(40, Endian.little), samples.length * 2);

    for (int i = 0; i < samples.length; i++) {
      expect(bd.getInt16(44 + i * 2, Endian.little), samples[i]);
    }
  });

  test('buildMistakeReportZip produces a valid zip with manifest.json and WAVs', () {
    final fpClip = Int16List.fromList(List.generate(1600, (i) => i - 800));
    final fnClip = Int16List.fromList(List.generate(3200, (i) => -i));
    final now = DateTime(2026, 12, 17, 14, 5, 12);

    final zipBytes = buildMistakeReportZip([
      MistakeClipReportEntry(
        ayahIdx: 1, // Surah 1 Ayah 2
        wordIdx: 0,
        isMistake: true,
        isHint: false,
        isManualMark: false,
        selectedToAdd: false,
        alreadyMarkedInDb: false,
        audioClip: fpClip,
        diagnostics: MistakeClipDiagnostics(
          source: 'auto_mistake',
          detectorTrigger: 'lookahead_verify',
          tilawaWordIdx: 0,
          followerAyahIdx: 1,
          followerWordIdx: 1,
          followerLocked: true,
          lastCost: 0.25,
          hintAyah: 0,
          hintEndAyah: 6,
          recentPhonemes: 'alHamdu',
          modelId: 'lite-v3',
          capturedAt: now,
        ),
      ),
      MistakeClipReportEntry(
        ayahIdx: 2, // Surah 1 Ayah 3
        wordIdx: 1,
        isMistake: false,
        isHint: false,
        isManualMark: true,
        selectedToAdd: false,
        alreadyMarkedInDb: true,
        audioClip: fnClip,
        diagnostics: MistakeClipDiagnostics(
          source: 'manual_mark',
          tilawaWordIdx: 1,
          followerAyahIdx: 2,
          followerWordIdx: 1,
          followerLocked: true,
          lastCost: 0.12,
          hintAyah: 0,
          hintEndAyah: 6,
          recentPhonemes: 'arraHmAn',
          modelId: 'lite-v3',
          capturedAt: now,
        ),
      ),
    ], now: now);

    // Verify with python3 zipfile if available (standard zip integrity + CRC check).
    final tmpDir = Directory.systemTemp.createTempSync('zip_verify_');
    try {
      final zipFile = File('${tmpDir.path}/report.zip')
        ..writeAsBytesSync(zipBytes);
      final proc = Process.runSync('python3', [
        '-c',
        'import zipfile, json, sys; '
            'z = zipfile.ZipFile(sys.argv[1]); '
            'assert z.testzip() is None; '
            'names = z.namelist(); '
            'm = json.loads(z.read("manifest.json").decode("utf-8")); '
            'print(json.dumps({"names": names, "manifest": m}))',
        zipFile.path,
      ]);
      expect(proc.exitCode, 0, reason: 'python3 stderr: ${proc.stderr}');
      final decoded = jsonDecode(proc.stdout as String) as Map<String, dynamic>;
      final names = List<String>.from(decoded['names'] as List);
      expect(
        names,
        containsAll([
          '01_s001_a002_w00_auto_fp.wav',
          '02_s001_a003_w01_manual_fn.wav',
          'manifest.json',
        ]),
      );
      final manifest = decoded['manifest'] as Map<String, dynamic>;
      expect(manifest['clipCount'], 2);
      final clips = manifest['clips'] as List;
      expect((clips[0] as Map)['inferredLabel'], 'false_positive');
      expect((clips[0] as Map)['diagnostics']['detectorTrigger'], 'lookahead_verify');
      expect((clips[1] as Map)['inferredLabel'], 'false_negative');
      expect((clips[1] as Map)['isManualMark'], true);
      expect((clips[1] as Map)['durationMs'], 200);
    } finally {
      tmpDir.deleteSync(recursive: true);
    }
  });

  test('Recitation.recordManualMark respects enableMistakeClipReport setting', () async {
    final prev = Settings.instance.enableMistakeClipReport;
    addTearDown(() {
      Settings.instance.enableMistakeClipReport = prev;
      Settings.instance.timer?.cancel();
    });

    final manifest =
        jsonDecode(File('assets/tilawa/lite-manifest.json').readAsStringSync())
            as Map<String, dynamic>;
    final tokens =
        (manifest['tokens'] as String).runes.map(String.fromCharCode).toList();
    final surahStarts = [for (int s = 0; s < 114; s++) toAbsoluteAyahOffset(s, 0)];
    final ref = Reference.buildFromText(
      File('assets/tilawa/phonemes-v3.txt').readAsStringSync(),
      tokens,
      surahStarts,
    );
    final fakeClip = Int16List.fromList([10, 20, 30, 40]);

    // When disabled (default), manual marks are not collected for export.
    Settings.instance.enableMistakeClipReport = false;
    final followerOff = WordFollower(ref, tokens, hintAyah: 0);
    Recitation.instance.debugStartWithFollower(followerOff);
    Recitation.instance.recordManualMark(1, 2, debugClip: fakeClip);
    final summaryOff = await Recitation.instance.stop(emitReview: false);
    expect(summaryOff == null || summaryOff.isEmpty, isTrue);

    // When enabled, manual marks surface with their clip and diagnostics.
    Settings.instance.enableMistakeClipReport = true;
    final follower = WordFollower(ref, tokens, hintAyah: 0);
    Recitation.instance.debugStartWithFollower(follower);
    Recitation.instance.recordManualMark(1, 2, debugClip: fakeClip);
    final summary = await Recitation.instance.stop(emitReview: false);

    expect(summary, isNotNull);
    expect(summary!.items.length, 1);
    final item = summary.items.first;
    expect(item.ayahIdx, 1);
    expect(item.wordIdx, 2);
    expect(item.isMistake, false);
    expect(item.isManualMark, true);
    expect(item.audioClip, equals(fakeClip));
    expect(item.diagnostics?.source, 'manual_mark');
  });

  testWidgets('RecitationReviewSheet hides clip export UI when setting is off', (
    tester,
  ) async {
    final prev = Settings.instance.enableMistakeClipReport;
    Settings.instance.enableMistakeClipReport = false;
    addTearDown(() {
      Settings.instance.enableMistakeClipReport = prev;
      Settings.instance.timer?.cancel();
    });

    final model = ParaAyatModel();
    final summary = RecitationSessionSummary([
      RecitationFlaggedWord(
        ayahIdx: 1,
        wordIdx: 0,
        isMistake: true,
        isHint: false,
        audioClip: Int16List.fromList([1, 2, 3, 4]),
      ),
    ]);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: RecitationReviewSheet(summary: summary, paraModel: model),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byIcon(Icons.play_circle_outline), findsOneWidget);
    expect(find.byIcon(Icons.flag_outlined), findsNothing);
    expect(find.textContaining('Save Clips'), findsNothing);
    model.timer?.cancel();
  });

  testWidgets('RecitationReviewSheet flags items and exports zip with inferred labels', (
    tester,
  ) async {
    final prev = Settings.instance.enableMistakeClipReport;
    Settings.instance.enableMistakeClipReport = true;
    addTearDown(() {
      Settings.instance.enableMistakeClipReport = prev;
      Settings.instance.timer?.cancel();
    });
    final model = ParaAyatModel();
    // Simulate a word manually marked during recitation (already in ParaAyatModel).
    model.addAyahs([
      Ayat(QuranText.instance.ayahText(2), [0], ayahIdx: 2),
    ]);
    model.timer?.cancel();

    final longClip = Int16List(mistakePreviewMaxSamples + 4000);
    for (int i = 0; i < longClip.length; i++) {
      longClip[i] = i % 1000;
    }
    final manualClip = Int16List.fromList([1, 2, 3, 4]);

    final summary = RecitationSessionSummary([
      RecitationFlaggedWord(
        ayahIdx: 1,
        wordIdx: 0,
        isMistake: true,
        isHint: false,
        audioClip: longClip,
      ),
      RecitationFlaggedWord(
        ayahIdx: 2,
        wordIdx: 0,
        isMistake: false,
        isHint: false,
        isManualMark: true,
        audioClip: manualClip,
      ),
    ]);

    List<MistakeClipReportEntry>? exported;
    Int16List? previewPlayed;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: RecitationReviewSheet(
            summary: summary,
            paraModel: model,
            onPlayClip: (samples, onComplete) async {
              previewPlayed = samples;
              onComplete();
            },
            onExportClips: (entries) async {
              exported = entries;
              return 'mistake_clips_test.zip';
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Save Clips button hidden until at least one item is flagged.
    expect(find.textContaining('Save Clips'), findsNothing);
    expect(find.byIcon(Icons.flag_outlined), findsNWidgets(2));
    expect(find.textContaining('Already marked · Manual'), findsOneWidget);

    // Playing the long clip plays only the tail preview slice, keeping full clip for export.
    await tester.tap(find.byIcon(Icons.play_circle_outline).first);
    await tester.pump();
    expect(previewPlayed?.length, mistakePreviewMaxSamples);

    // Uncheck the auto-detected mistake (marking it as False Positive).
    await tester.tap(find.byType(CheckboxListTile).first);
    await tester.pumpAndSettle();

    // Flag both items for export.
    await tester.tap(find.byIcon(Icons.flag_outlined).first);
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.flag_outlined).first);
    await tester.pumpAndSettle();

    expect(find.text('Save Clips (2)'), findsOneWidget);
    await tester.tap(find.text('Save Clips (2)'));
    await tester.pumpAndSettle();

    expect(exported, isNotNull);
    expect(exported!.length, 2);
    expect(exported![0].inferredLabel, 'false_positive');
    expect(exported![0].audioClip.length, longClip.length);
    expect(exported![1].inferredLabel, 'false_negative');
    expect(find.text('Saved 2 clips to zip'), findsOneWidget);

    model.timer?.cancel();
  });
}
