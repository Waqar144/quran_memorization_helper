// TEMPORARY feature for collecting recitation mistake audio clips and
// diagnostic metadata as a .zip bundle to improve the mistake detection model.
//
// To disable or remove later: set `enableMistakeClipReport = false` or delete
// this file and revert the small call-site hooks in `recitation.dart`,
// `follower.dart`, `read_quran.dart`, `recitation_review_sheet.dart`,
// `main_page.dart`, and `MainActivity.kt`.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:quran_memorization_helper/models/settings.dart';
import 'package:quran_memorization_helper/quran_data/quran_text.dart';
import 'package:quran_memorization_helper/quran_data/surahs.dart';

/// Runtime switch for the mistake-clip reporting feature, controlled from Settings.
bool get enableMistakeClipReport => Settings.instance.enableMistakeClipReport;

/// Sample rate of PCM16 clips captured from `NativeTilawaEngine`.
const int mistakeClipSampleRate = 16000;

/// Maximum clip length played during quick in-sheet preview (5.5s), while the
/// full ~10s buffer is preserved for offline WAV export and replay.
const int mistakePreviewMaxSamples = mistakeClipSampleRate * 5 + 8000;

const MethodChannel _exportChannel = MethodChannel(
  'org.quran_rev_helper/backupDB',
);

/// Diagnostic snapshot captured alongside a mistake/hint/manual-mark audio clip.
class MistakeClipDiagnostics {
  /// `'auto_mistake'`, `'hint'`, or `'manual_mark'`.
  final String source;

  /// Specific detector trigger for auto mistakes:
  /// `'stall'`, `'stall_pending'`, `'immediate_sub'`, `'current_word_sub'`,
  /// `'lookahead_verify'`, `'pause_verify'`, `'pause_current_sub'`, or null.
  final String? detectorTrigger;

  /// Tilawa word index (may differ from app Mushaf word index for 37:130).
  final int tilawaWordIdx;

  /// Where `WordFollower.current` was when this clip was captured.
  final int? followerAyahIdx;
  final int? followerWordIdx;
  final bool followerLocked;
  final double lastCost;

  /// Page hint window passed to `WordFollower` for this session.
  final int hintAyah;
  final int hintEndAyah;

  /// Recent decoded phoneme token string emitted by the live engine right
  /// before capture (up to ~80 phonemes).
  final String recentPhonemes;

  final String? modelId;
  final DateTime capturedAt;

  const MistakeClipDiagnostics({
    required this.source,
    this.detectorTrigger,
    required this.tilawaWordIdx,
    this.followerAyahIdx,
    this.followerWordIdx,
    required this.followerLocked,
    required this.lastCost,
    required this.hintAyah,
    required this.hintEndAyah,
    required this.recentPhonemes,
    this.modelId,
    required this.capturedAt,
  });

  Map<String, dynamic> toJson() => {
    'source': source,
    if (detectorTrigger != null) 'detectorTrigger': detectorTrigger,
    'tilawaWordIdx': tilawaWordIdx,
    'followerLocked': followerLocked,
    if (followerAyahIdx != null) 'followerAyahIdx': followerAyahIdx,
    if (followerWordIdx != null) 'followerWordIdx': followerWordIdx,
    'lastCost': double.parse(lastCost.toStringAsFixed(4)),
    'hintAyah': hintAyah,
    'hintEndAyah': hintEndAyah,
    if (modelId != null) 'modelId': modelId,
    'recentPhonemes': recentPhonemes,
    'capturedAt': capturedAt.toIso8601String(),
  };
}

/// One flagged clip selected by the user in `RecitationReviewSheet` to export.
class MistakeClipReportEntry {
  final int ayahIdx;
  final int wordIdx;
  final bool isMistake;
  final bool isHint;
  final bool isManualMark;
  final bool selectedToAdd;
  final bool alreadyMarkedInDb;
  final Int16List audioClip;
  final MistakeClipDiagnostics? diagnostics;

  const MistakeClipReportEntry({
    required this.ayahIdx,
    required this.wordIdx,
    required this.isMistake,
    required this.isHint,
    required this.isManualMark,
    required this.selectedToAdd,
    required this.alreadyMarkedInDb,
    required this.audioClip,
    this.diagnostics,
  });

  String get inferredLabel {
    if (isManualMark && !isMistake) return 'false_negative';
    if (isMistake && !selectedToAdd && !alreadyMarkedInDb) {
      return 'false_positive';
    }
    if (isMistake) return 'true_positive';
    return 'hint';
  }

  String get _shortTag {
    return switch (inferredLabel) {
      'false_negative' => 'manual_fn',
      'false_positive' => 'auto_fp',
      'true_positive' => 'auto_tp',
      _ => 'hint',
    };
  }
}

/// Returns the tail slice of [samples] for snappy in-sheet playback preview,
/// without mutating or shortening the full clip stored for WAV export.
Int16List previewSliceForClip(Int16List samples) {
  if (samples.length <= mistakePreviewMaxSamples) return samples;
  return Int16List.sublistView(
    samples,
    samples.length - mistakePreviewMaxSamples,
  );
}

/// Encodes 16-bit mono signed PCM [samples] as a standard RIFF/WAVE file.
Uint8List encodePcm16Wav(
  Int16List samples, {
  int sampleRate = mistakeClipSampleRate,
}) {
  final dataBytes = samples.length * 2;
  final totalBytes = 44 + dataBytes;
  final out = Uint8List(totalBytes);
  final bd = ByteData.sublistView(out);

  // RIFF chunk descriptor
  out.setRange(0, 4, const [0x52, 0x49, 0x46, 0x46]); // "RIFF"
  bd.setUint32(4, 36 + dataBytes, Endian.little);
  out.setRange(8, 12, const [0x57, 0x41, 0x56, 0x45]); // "WAVE"

  // fmt sub-chunk
  out.setRange(12, 16, const [0x66, 0x6D, 0x74, 0x20]); // "fmt "
  bd.setUint32(16, 16, Endian.little); // PCM header size
  bd.setUint16(20, 1, Endian.little); // AudioFormat = 1 (PCM)
  bd.setUint16(22, 1, Endian.little); // NumChannels = 1 (mono)
  bd.setUint32(24, sampleRate, Endian.little);
  bd.setUint32(28, sampleRate * 2, Endian.little); // ByteRate
  bd.setUint16(32, 2, Endian.little); // BlockAlign
  bd.setUint16(34, 16, Endian.little); // BitsPerSample

  // data sub-chunk
  out.setRange(36, 40, const [0x64, 0x61, 0x74, 0x61]); // "data"
  bd.setUint32(40, dataBytes, Endian.little);

  for (int i = 0; i < samples.length; i++) {
    bd.setInt16(44 + i * 2, samples[i], Endian.little);
  }
  return out;
}

final Uint32List _crc32Table = () {
  final table = Uint32List(256);
  for (int i = 0; i < 256; i++) {
    int c = i;
    for (int k = 0; k < 8; k++) {
      c = (c & 1) != 0 ? (0xEDB88320 ^ (c >>> 1)) : (c >>> 1);
    }
    table[i] = c;
  }
  return table;
}();

int _crc32(Uint8List data) {
  int crc = 0xFFFFFFFF;
  final table = _crc32Table;
  for (int i = 0; i < data.length; i++) {
    crc = table[(crc ^ data[i]) & 0xFF] ^ (crc >>> 8);
  }
  return (crc ^ 0xFFFFFFFF) & 0xFFFFFFFF;
}

(int dosTime, int dosDate) _toDosDateTime(DateTime dt) {
  final year = dt.year < 1980 ? 1980 : dt.year;
  final dosTime =
      ((dt.hour & 0x1F) << 11) |
      ((dt.minute & 0x3F) << 5) |
      ((dt.second >> 1) & 0x1F);
  final dosDate =
      (((year - 1980) & 0x7F) << 9) |
      ((dt.month & 0x0F) << 5) |
      (dt.day & 0x1F);
  return (dosTime, dosDate);
}

class _ZipCentralEntry {
  final Uint8List nameBytes;
  final int method;
  final int dosTime;
  final int dosDate;
  final int crc;
  final int compressedSize;
  final int uncompressedSize;
  final int localHeaderOffset;

  const _ZipCentralEntry({
    required this.nameBytes,
    required this.method,
    required this.dosTime,
    required this.dosDate,
    required this.crc,
    required this.compressedSize,
    required this.uncompressedSize,
    required this.localHeaderOffset,
  });
}

/// Builds a standard ZIP archive from [files] (`filename -> bytes`).
/// Uses raw DEFLATE when smaller (e.g. JSON) and STORED otherwise (e.g. WAV).
Uint8List buildZipArchive(Map<String, Uint8List> files, {DateTime? timestamp}) {
  final (dosTime, dosDate) = _toDosDateTime(timestamp ?? DateTime.now());
  final deflate = ZLibCodec(raw: true);
  final out = BytesBuilder(copy: false);
  final centralEntries = <_ZipCentralEntry>[];
  int offset = 0;

  for (final entry in files.entries) {
    final nameBytes = Uint8List.fromList(utf8.encode(entry.key));
    final rawData = entry.value;
    final crc = _crc32(rawData);

    int method = 0; // STORED
    Uint8List payload = rawData;
    if (entry.key.endsWith('.json') || entry.key.endsWith('.txt')) {
      final compressed = Uint8List.fromList(deflate.encode(rawData));
      if (compressed.length < rawData.length) {
        method = 8; // DEFLATE
        payload = compressed;
      }
    }

    // Local file header (30 bytes + filename)
    final lh = ByteData(30);
    lh.setUint32(0, 0x04034b50, Endian.little);
    lh.setUint16(4, 20, Endian.little); // version needed: 2.0
    lh.setUint16(6, 0x0800, Endian.little); // UTF-8 filename flag
    lh.setUint16(8, method, Endian.little);
    lh.setUint16(10, dosTime, Endian.little);
    lh.setUint16(12, dosDate, Endian.little);
    lh.setUint32(14, crc, Endian.little);
    lh.setUint32(18, payload.length, Endian.little);
    lh.setUint32(22, rawData.length, Endian.little);
    lh.setUint16(26, nameBytes.length, Endian.little);
    lh.setUint16(28, 0, Endian.little); // extra len

    centralEntries.add(
      _ZipCentralEntry(
        nameBytes: nameBytes,
        method: method,
        dosTime: dosTime,
        dosDate: dosDate,
        crc: crc,
        compressedSize: payload.length,
        uncompressedSize: rawData.length,
        localHeaderOffset: offset,
      ),
    );

    out.add(lh.buffer.asUint8List());
    out.add(nameBytes);
    out.add(payload);
    offset += 30 + nameBytes.length + payload.length;
  }

  final centralDirOffset = offset;
  int centralDirSize = 0;

  for (final c in centralEntries) {
    final cd = ByteData(46);
    cd.setUint32(0, 0x02014b50, Endian.little);
    cd.setUint16(4, 20, Endian.little); // version made by
    cd.setUint16(6, 20, Endian.little); // version needed
    cd.setUint16(8, 0x0800, Endian.little); // UTF-8 flag
    cd.setUint16(10, c.method, Endian.little);
    cd.setUint16(12, c.dosTime, Endian.little);
    cd.setUint16(14, c.dosDate, Endian.little);
    cd.setUint32(16, c.crc, Endian.little);
    cd.setUint32(20, c.compressedSize, Endian.little);
    cd.setUint32(24, c.uncompressedSize, Endian.little);
    cd.setUint16(28, c.nameBytes.length, Endian.little);
    cd.setUint16(30, 0, Endian.little); // extra len
    cd.setUint16(32, 0, Endian.little); // comment len
    cd.setUint16(34, 0, Endian.little); // disk number
    cd.setUint16(36, 0, Endian.little); // internal attrs
    cd.setUint32(38, 0, Endian.little); // external attrs
    cd.setUint32(42, c.localHeaderOffset, Endian.little);

    out.add(cd.buffer.asUint8List());
    out.add(c.nameBytes);
    centralDirSize += 46 + c.nameBytes.length;
  }

  // End of central directory record (22 bytes)
  final eocd = ByteData(22);
  eocd.setUint32(0, 0x06054b50, Endian.little);
  eocd.setUint16(4, 0, Endian.little);
  eocd.setUint16(6, 0, Endian.little);
  eocd.setUint16(8, centralEntries.length, Endian.little);
  eocd.setUint16(10, centralEntries.length, Endian.little);
  eocd.setUint32(12, centralDirSize, Endian.little);
  eocd.setUint32(16, centralDirOffset, Endian.little);
  eocd.setUint16(20, 0, Endian.little);
  out.add(eocd.buffer.asUint8List());

  return out.takeBytes();
}

String suggestedMistakeReportFileName({DateTime? now}) {
  final t = now ?? DateTime.now();
  String p2(int v) => v.toString().padLeft(2, '0');
  return 'mistake_clips_'
      '${t.year}-${p2(t.month)}-${p2(t.day)}_'
      '${p2(t.hour)}-${p2(t.minute)}-${p2(t.second)}.zip';
}

/// Packages [entries] into a `.zip` containing one 16 kHz mono `.wav` per clip
/// plus a `manifest.json` describing every clip and its live diagnostics.
Uint8List buildMistakeReportZip(
  List<MistakeClipReportEntry> entries, {
  DateTime? now,
}) {
  final ts = now ?? DateTime.now();
  final hasText = QuranText.instance.ayahCount() > 0;
  final files = <String, Uint8List>{};
  final manifestClips = <Map<String, dynamic>>[];

  for (int i = 0; i < entries.length; i++) {
    final e = entries[i];
    final surahIdx = surahForAyah(e.ayahIdx);
    final ayahInSurahIdx = toSurahAyahOffset(surahIdx, e.ayahIdx);
    final surahNum = surahIdx + 1;
    final ayahNum = ayahInSurahIdx + 1;

    final idxStr = (i + 1).toString().padLeft(2, '0');
    final sStr = surahNum.toString().padLeft(3, '0');
    final aStr = ayahNum.toString().padLeft(3, '0');
    final wStr = e.wordIdx.toString().padLeft(2, '0');
    final wavName = '${idxStr}_s${sStr}_a${aStr}_w${wStr}_${e._shortTag}.wav';

    files[wavName] = encodePcm16Wav(e.audioClip);

    String ayahText = '';
    String expectedWord = '';
    if (hasText && e.ayahIdx >= 0 && e.ayahIdx < QuranText.instance.ayahCount()) {
      ayahText = QuranText.instance.ayahText(e.ayahIdx);
      final words = ayahText.split('\u200c');
      if (e.wordIdx >= 0 && e.wordIdx < words.length) {
        expectedWord = words[e.wordIdx];
      }
    }

    manifestClips.add({
      'file': wavName,
      'surah': surahNum,
      'surahName': surahNameForIdx(surahIdx),
      'ayah': ayahNum,
      'ayahIdx': e.ayahIdx,
      'appWordIdx': e.wordIdx,
      'expectedWord': expectedWord,
      'ayahText': ayahText,
      'isMistake': e.isMistake,
      'isHint': e.isHint,
      'isManualMark': e.isManualMark,
      'selectedToAdd': e.selectedToAdd,
      'alreadyMarkedInDb': e.alreadyMarkedInDb,
      'inferredLabel': e.inferredLabel,
      'sampleRate': mistakeClipSampleRate,
      'sampleCount': e.audioClip.length,
      'durationMs': (e.audioClip.length * 1000) ~/ mistakeClipSampleRate,
      if (e.diagnostics != null) 'diagnostics': e.diagnostics!.toJson(),
    });
  }

  final manifest = {
    'schemaVersion': 1,
    'createdAt': ts.toIso8601String(),
    'mushaf': Settings.instance.mushaf.name,
    'clipCount': manifestClips.length,
    'clips': manifestClips,
  };
  final manifestJson = const JsonEncoder.withIndent('  ').convert(manifest);
  files['manifest.json'] = Uint8List.fromList(utf8.encode(manifestJson));

  return buildZipArchive(files, timestamp: ts);
}

/// Builds the `.zip` for [entries] and prompts the user to save it (prefilled
/// to Downloads on Android via `ACTION_CREATE_DOCUMENT`, or file save dialog on
/// desktop). Returns `null` if canceled, or a status/path string on success.
Future<String?> exportMistakeReportZip(
  List<MistakeClipReportEntry> entries, {
  DateTime? now,
}) async {
  if (entries.isEmpty) return null;
  final ts = now ?? DateTime.now();
  final fileName = suggestedMistakeReportFileName(now: ts);
  final zipBytes = buildMistakeReportZip(entries, now: ts);

  if (Platform.isAndroid) {
    final tmpDir = await getTemporaryDirectory();
    final tmpFile = File('${tmpDir.path}${Platform.pathSeparator}$fileName');
    await tmpFile.writeAsBytes(zipBytes, flush: true);
    try {
      final res = await _exportChannel.invokeMethod<String>('saveZipFile', {
        'filePath': tmpFile.path,
        'fileName': fileName,
      });
      if (res == null || res == 'CANCELED') return null;
      return fileName;
    } finally {
      try {
        if (await tmpFile.exists()) await tmpFile.delete();
      } catch (_) {}
    }
  } else {
    final savePath = await FilePicker.platform.saveFile(
      dialogTitle: 'Save Mistake Clips Report',
      fileName: fileName,
      type: FileType.custom,
      allowedExtensions: const ['zip'],
    );
    if (savePath == null || savePath.isEmpty) return null;
    final finalPath = savePath.endsWith('.zip') ? savePath : '$savePath.zip';
    await File(finalPath).writeAsBytes(zipBytes, flush: true);
    return finalPath;
  }
}
