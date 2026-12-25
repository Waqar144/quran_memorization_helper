// End-to-end Tilawa mistake-clip corpus evaluator and CI fixture generator.
//
// Replays every lossless FLAC clip in `test/tilawa_corpus/corpus.json` through
// the REAL native C++ `libtilawa_engine.so` (Fbank + VAD + Zipformer ONNX +
// v5 LocalWordMicroscope ONNX) and the REAL Dart `WordFollower`, reporting
// TP / TN / FP / FN metrics, per-clip diagnostics, and timings.
//
// Run via `./tool/eval_tilawa_corpus.sh [options]`.
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:quran_memorization_helper/quran_data/surahs.dart';
import 'package:quran_memorization_helper/tilawa/follower.dart';
import 'package:quran_memorization_helper/tilawa/native_engine.dart'
    show TilawaSlipClass, WordVerifyResult;

final class _EngineOpaque extends ffi.Opaque {}

final class _VerifyResultStruct extends ffi.Struct {
  @ffi.Int32()
  external int status;
  @ffi.Int32()
  external int slipClass;
  @ffi.Int32()
  external int phonemeIndex;
  @ffi.Int32()
  external int expectedId;
  @ffi.Int32()
  external int observedId;
  @ffi.Float()
  external double llr;
  @ffi.Int64()
  external int inferUs;
}

typedef _AllocN = ffi.Pointer<ffi.Void> Function(ffi.Int64);
typedef _AllocD = ffi.Pointer<ffi.Void> Function(int);
typedef _FreeN = ffi.Void Function(ffi.Pointer<ffi.Void>);
typedef _FreeD = void Function(ffi.Pointer<ffi.Void>);

typedef _CreateN =
    ffi.Pointer<_EngineOpaque> Function(
      ffi.Pointer<ffi.Uint8>,
      ffi.Pointer<ffi.Uint8>,
      ffi.Pointer<ffi.Uint8>,
      ffi.Pointer<ffi.Uint8>,
      ffi.Int32,
      ffi.Int32,
      ffi.Int32,
      ffi.Pointer<ffi.Uint8>,
      ffi.Int32,
    );
typedef _CreateD =
    ffi.Pointer<_EngineOpaque> Function(
      ffi.Pointer<ffi.Uint8>,
      ffi.Pointer<ffi.Uint8>,
      ffi.Pointer<ffi.Uint8>,
      ffi.Pointer<ffi.Uint8>,
      int,
      int,
      int,
      ffi.Pointer<ffi.Uint8>,
      int,
    );

typedef _DestroyN = ffi.Void Function(ffi.Pointer<_EngineOpaque>);
typedef _DestroyD = void Function(ffi.Pointer<_EngineOpaque>);

typedef _ResetN = ffi.Void Function(ffi.Pointer<_EngineOpaque>);
typedef _ResetD = void Function(ffi.Pointer<_EngineOpaque>);

typedef _ProcessSyncN =
    ffi.Int32 Function(
      ffi.Pointer<_EngineOpaque>,
      ffi.Pointer<ffi.Float>,
      ffi.Int32,
      ffi.Pointer<ffi.Int32>,
      ffi.Pointer<ffi.Int32>,
      ffi.Int32,
    );
typedef _ProcessSyncD =
    int Function(
      ffi.Pointer<_EngineOpaque>,
      ffi.Pointer<ffi.Float>,
      int,
      ffi.Pointer<ffi.Int32>,
      ffi.Pointer<ffi.Int32>,
      int,
    );

typedef _LoadVerifierN =
    ffi.Int32 Function(
      ffi.Pointer<_EngineOpaque>,
      ffi.Pointer<ffi.Uint8>,
      ffi.Pointer<ffi.Uint8>,
      ffi.Int32,
      ffi.Pointer<ffi.Uint8>,
      ffi.Int32,
    );
typedef _LoadVerifierD =
    int Function(
      ffi.Pointer<_EngineOpaque>,
      ffi.Pointer<ffi.Uint8>,
      ffi.Pointer<ffi.Uint8>,
      int,
      ffi.Pointer<ffi.Uint8>,
      int,
    );

typedef _VerifyDumpN =
    ffi.Int32 Function(
      ffi.Pointer<_EngineOpaque>,
      ffi.Int32,
      ffi.Int32,
      ffi.Pointer<ffi.Uint8>,
      ffi.Int32,
      ffi.Int32,
      ffi.Int32,
      ffi.Int32,
      ffi.Int32,
      ffi.Float,
      ffi.Float,
      ffi.Pointer<ffi.Uint8>,
      ffi.Pointer<_VerifyResultStruct>,
      ffi.Pointer<ffi.Float>,
      ffi.Int32,
      ffi.Pointer<ffi.Int32>,
      ffi.Pointer<ffi.Int32>,
    );
typedef _VerifyDumpD =
    int Function(
      ffi.Pointer<_EngineOpaque>,
      int,
      int,
      ffi.Pointer<ffi.Uint8>,
      int,
      int,
      int,
      int,
      int,
      double,
      double,
      ffi.Pointer<ffi.Uint8>,
      ffi.Pointer<_VerifyResultStruct>,
      ffi.Pointer<ffi.Float>,
      int,
      ffi.Pointer<ffi.Int32>,
      ffi.Pointer<ffi.Int32>,
    );

class _SyncEngine {
  final _AllocD alloc;
  final _FreeD free;
  final _CreateD create;
  final _DestroyD destroy;
  final _ResetD resetFn;
  final _ProcessSyncD processSync;
  final _LoadVerifierD loadVerifier;
  final _VerifyDumpD verifyDump;
  late final ffi.Pointer<_EngineOpaque> handle;

  // Reusable native buffers.
  late final ffi.Pointer<ffi.Float> _chunkBuf;
  late final ffi.Pointer<ffi.Int32> _outIds;
  late final ffi.Pointer<ffi.Int32> _outFrames;
  late final ffi.Pointer<ffi.Float> _lpBuf;
  late final ffi.Pointer<ffi.Int32> _outT20;
  late final ffi.Pointer<ffi.Int32> _outVocab;
  late final ffi.Pointer<_VerifyResultStruct> _resBuf;

  static const int _maxOutPhonemes = 256;
  static const int _maxLogProbs = 256 * 64; // plenty for t20 <= 200, vocab = 38

  _SyncEngine(
    ffi.DynamicLibrary lib, {
    required String modelPath,
    required String verifierPath,
    required String manifestJson,
    required String ortLibPath,
    required bool vadEnabled,
  }) : alloc = lib.lookupFunction<_AllocN, _AllocD>('tilawa_alloc'),
       free = lib.lookupFunction<_FreeN, _FreeD>('tilawa_free'),
       create = lib.lookupFunction<_CreateN, _CreateD>('tilawa_engine_create'),
       destroy = lib.lookupFunction<_DestroyN, _DestroyD>(
         'tilawa_engine_destroy',
       ),
       resetFn = lib.lookupFunction<_ResetN, _ResetD>('tilawa_engine_reset'),
       processSync = lib.lookupFunction<_ProcessSyncN, _ProcessSyncD>(
         'tilawa_engine_process_sync',
       ),
       loadVerifier = lib.lookupFunction<_LoadVerifierN, _LoadVerifierD>(
         'tilawa_engine_load_verifier',
       ),
       verifyDump = lib.lookupFunction<_VerifyDumpN, _VerifyDumpD>(
         'tilawa_engine_verify_word_dump',
       ) {
    final pModel = _toCString(modelPath);
    final pManifest = _toCString(manifestJson);
    final pOrt = _toCString(ortLibPath);
    final pErr = alloc(512).cast<ffi.Uint8>();
    try {
      handle = create(
        pModel,
        pManifest,
        pOrt,
        ffi.nullptr.cast(),
        1,
        0,
        vadEnabled ? 1 : 0,
        pErr,
        512,
      );
      if (handle == ffi.nullptr) {
        throw StateError('tilawa_engine_create failed: ${_readCStr(pErr, 512)}');
      }
      final pVer = _toCString(verifierPath);
      try {
        final rc = loadVerifier(handle, pVer, ffi.nullptr.cast(), 1, pErr, 512);
        if (rc != 0) {
          throw StateError(
            'tilawa_engine_load_verifier failed: ${_readCStr(pErr, 512)}',
          );
        }
      } finally {
        free(pVer.cast());
      }
    } finally {
      free(pModel.cast());
      free(pManifest.cast());
      free(pOrt.cast());
      free(pErr.cast());
    }

    _chunkBuf = alloc(1600 * 4).cast<ffi.Float>();
    _outIds = alloc(_maxOutPhonemes * 4).cast<ffi.Int32>();
    _outFrames = alloc(_maxOutPhonemes * 4).cast<ffi.Int32>();
    _lpBuf = alloc(_maxLogProbs * 4).cast<ffi.Float>();
    _outT20 = alloc(4).cast<ffi.Int32>();
    _outVocab = alloc(4).cast<ffi.Int32>();
    _resBuf = alloc(ffi.sizeOf<_VerifyResultStruct>()).cast();
  }

  ffi.Pointer<ffi.Uint8> _toCString(String s) {
    final bytes = utf8.encode(s);
    final p = alloc(bytes.length + 1).cast<ffi.Uint8>();
    final view = p.asTypedList(bytes.length + 1);
    view.setAll(0, bytes);
    view[bytes.length] = 0;
    return p;
  }

  String _readCStr(ffi.Pointer<ffi.Uint8> p, int maxLen) {
    final view = p.asTypedList(maxLen);
    int len = 0;
    while (len < maxLen && view[len] != 0) {
      len++;
    }
    return utf8.decode(view.sublist(0, len), allowMalformed: true);
  }

  void reset() => resetFn(handle);

  (List<int> ids, List<int> frames) stepChunk(Float32List samples) {
    _chunkBuf.asTypedList(samples.length).setAll(0, samples);
    final n = processSync(
      handle,
      _chunkBuf,
      samples.length,
      _outIds,
      _outFrames,
      _maxOutPhonemes,
    );
    if (n < 0) {
      throw StateError('tilawa_engine_process_sync failed ($n)');
    }
    if (n == 0) return (const <int>[], const <int>[]);
    final ids = List<int>.from(_outIds.asTypedList(n));
    final frames = List<int>.from(_outFrames.asTypedList(n));
    return (ids, frames);
  }

  ({
    WordVerifyResult result,
    Float32List? logProbs,
    int t20,
    int vocab,
  }) verifySite(
    CompletedWordSite site, {
    required bool checkConsonants,
    required bool captureLogProbs,
  }) {
    final hints = site.buildHintObsIds();
    final pIds = alloc(site.targetIds.length).cast<ffi.Uint8>();
    final pHints =
        hints != null
            ? alloc(hints.length).cast<ffi.Uint8>()
            : ffi.nullptr.cast<ffi.Uint8>();
    try {
      pIds.asTypedList(site.targetIds.length).setAll(0, site.targetIds);
      if (hints != null) {
        pHints.asTypedList(hints.length).setAll(0, hints);
      }
      verifyDump(
        handle,
        site.cropStartFrame40,
        site.cropEndFrame40,
        pIds,
        site.targetIds.length,
        site.curStart,
        site.curLen,
        site.pausedAfter ? 1 : 0,
        checkConsonants ? 1 : 0,
        0.0,
        0.0,
        pHints,
        _resBuf,
        captureLogProbs ? _lpBuf : ffi.nullptr.cast(),
        captureLogProbs ? _maxLogProbs : 0,
        _outT20,
        _outVocab,
      );
      final r = _resBuf.ref;
      final res = WordVerifyResult(
        status: r.status,
        slipClass: TilawaSlipClass.fromNative(r.slipClass),
        phonemeIndex: r.phonemeIndex,
        expectedId: r.expectedId,
        observedId: r.observedId,
        llr: r.llr,
        inferUs: r.inferUs,
      );
      Float32List? lp;
      final t20 = _outT20.value;
      final vocab = _outVocab.value;
      if (captureLogProbs && t20 > 0 && vocab > 0) {
        final elems = math.min(t20 * vocab, _maxLogProbs);
        lp = Float32List.fromList(_lpBuf.asTypedList(elems));
      }
      return (result: res, logProbs: lp, t20: t20, vocab: vocab);
    } finally {
      free(pIds.cast());
      if (pHints != ffi.nullptr) free(pHints.cast());
    }
  }

  void dispose() {
    free(_chunkBuf.cast());
    free(_outIds.cast());
    free(_outFrames.cast());
    free(_lpBuf.cast());
    free(_outT20.cast());
    free(_outVocab.cast());
    free(_resBuf.cast());
    destroy(handle);
  }
}

Float32List _decodeFlacToFloat32(String flacPath) {
  final res = Process.runSync(
    'flac',
    ['-dc', '--silent', '--force-raw-format', '--endian=little', '--sign=signed', flacPath],
    stdoutEncoding: null,
  );
  if (res.exitCode != 0) {
    throw StateError('flac decode failed for $flacPath: ${res.stderr}');
  }
  final raw = res.stdout as Uint8List;
  final nSamples = raw.lengthInBytes ~/ 2;
  final bd = ByteData.sublistView(raw);
  final out = Float32List(nSamples);
  const scale = 1.0 / 32768.0;
  for (int i = 0; i < nSamples; i++) {
    out[i] = bd.getInt16(i * 2, Endian.little) * scale;
  }
  return out;
}

class _DumpedVerifierSite {
  final String clipId;
  final int ayahIdx;
  final int wordIdx;
  final bool expectFlag;
  final bool isTargetWord;
  final bool pausedAfter;
  final bool checkConsonants;
  final bool currentlyPassing;
  final Uint8List targetIds;
  final int curStart;
  final int curLen;
  final Uint8List? hintObsIds;
  final int t20;
  final int vocab;
  final Float32List logProbs;
  final WordVerifyResult result;

  const _DumpedVerifierSite({
    required this.clipId,
    required this.ayahIdx,
    required this.wordIdx,
    required this.expectFlag,
    required this.isTargetWord,
    required this.pausedAfter,
    required this.checkConsonants,
    required this.currentlyPassing,
    required this.targetIds,
    required this.curStart,
    required this.curLen,
    required this.hintObsIds,
    required this.t20,
    required this.vocab,
    required this.logProbs,
    required this.result,
  });
}

void _writeVerifierBinary(String path, List<_DumpedVerifierSite> sites, int vocab) {
  final bb = BytesBuilder(copy: false);
  void u8(int v) => bb.addByte(v & 0xFF);
  void u16(int v) {
    final b = ByteData(2)..setUint16(0, v, Endian.little);
    bb.add(b.buffer.asUint8List());
  }

  void u32(int v) {
    final b = ByteData(4)..setUint32(0, v, Endian.little);
    bb.add(b.buffer.asUint8List());
  }

  // Magic "TVC1"
  bb.add(ascii.encode('TVC1'));
  u32(sites.length);
  u32(vocab);

  for (final s in sites) {
    final idBytes = utf8.encode(s.clipId);
    u16(idBytes.length);
    bb.add(idBytes);

    int flags = 0;
    if (s.expectFlag) flags |= 1 << 0;
    if (s.isTargetWord) flags |= 1 << 1;
    if (s.pausedAfter) flags |= 1 << 2;
    if (s.checkConsonants) flags |= 1 << 3;
    if (s.hintObsIds != null) flags |= 1 << 4;
    if (!s.currentlyPassing) flags |= 1 << 5;
    u8(flags);

    u8(s.targetIds.length);
    u8(s.curStart);
    u8(s.curLen);
    bb.add(s.targetIds);
    if (s.hintObsIds != null) {
      bb.add(s.hintObsIds!);
    }
    u16(s.t20);

    // Quantize log-probs to int16 fixed-point (scale 1000 => 0.001 nat resolution).
    final n = s.t20 * vocab;
    final q = Int16List(n);
    for (int i = 0; i < n; i++) {
      final v = s.logProbs[i].clamp(-32.0, 0.0);
      q[i] = (v * 1000.0).round().clamp(-32768, 32767);
    }
    bb.add(q.buffer.asUint8List());
  }

  final file = File(path);
  file.parent.createSync(recursive: true);
  file.writeAsBytesSync(bb.takeBytes(), flush: true);
}

void main() {
  test('Tilawa end-to-end audio corpus evaluation', () {
    final env = Platform.environment;
    final corpusDir = env['TILAWA_CORPUS_DIR'] ?? 'test/tilawa_corpus';
    final libPath =
        env['TILAWA_ENGINE_LIB'] ?? 'build/tilawa_host/libtilawa_engine.so';
    final ortPath =
        env['TILAWA_ORT_LIB'] ?? '.ort_cache/host/linux-x86_64/libonnxruntime.so';
    final filter = env['TILAWA_FILTER'] ?? '';
    final dumpFixtures = env['TILAWA_DUMP_FIXTURES'] == '1';
    final checkConsonants = env['TILAWA_CHECK_CONSONANTS'] == '1';
    final vadEnabled = env['TILAWA_NO_VAD'] != '1';
    final strictExit = env['TILAWA_STRICT'] == '1';

    final totalSw = Stopwatch()..start();

    final manifestRaw =
        File('assets/tilawa/lite-manifest.json').readAsStringSync();
    final manifestJson = jsonDecode(manifestRaw) as Map<String, dynamic>;
    final tokens =
        (manifestJson['tokens'] as String).runes
            .map(String.fromCharCode)
            .toList();
    final vocab = manifestJson['vocabSize'] as int? ?? (tokens.length + 1);
    final wordBoundaryId = tokens.indexOf('|') + 1;
    final foreignId = tokens.indexOf('~') + 1;

    final refSw = Stopwatch()..start();
    final surahStarts = [
      for (int s = 0; s < 114; s++) toAbsoluteAyahOffset(s, 0),
    ];
    final ref = Reference.buildFromText(
      File('assets/tilawa/phonemes-v3.txt').readAsStringSync(),
      tokens,
      surahStarts,
    );
    refSw.stop();

    final loadSw = Stopwatch()..start();
    final engine = _SyncEngine(
      ffi.DynamicLibrary.open(libPath),
      modelPath: 'assets/tilawa/model.onnx',
      verifierPath: 'assets/tilawa/word-microscope.onnx',
      manifestJson: manifestRaw,
      ortLibPath: ortPath,
      vadEnabled: vadEnabled,
    );
    loadSw.stop();

    final corpusData =
        jsonDecode(File('$corpusDir/corpus.json').readAsStringSync())
            as Map<String, dynamic>;
    final allClips =
        (corpusData['clips'] as List).cast<Map<String, dynamic>>();
    final clips =
        filter.isEmpty
            ? allClips
            : allClips
                .where(
                  (c) =>
                      (c['id'] as String).contains(filter) ||
                      '${c['surah']}:${c['ayah']}'.contains(filter),
                )
                .toList();

    stdout.writeln(
      'Tilawa Corpus Eval: ${clips.length} clips '
      '(ref ${refSw.elapsedMilliseconds}ms, engine+models ${loadSw.elapsedMilliseconds}ms, '
      'vad=$vadEnabled, checkConsonants=$checkConsonants)',
    );
    stdout.writeln('-' * 110);

    int tp = 0, tn = 0, fp = 0, fn = 0;
    int totalExtraFlags = 0;
    int totalVerifiedWords = 0;
    int totalVerifyUs = 0;
    final failures = <String>[];

    final streamingTraces = <Map<String, dynamic>>[];
    final verifierSites = <_DumpedVerifierSite>[];

    try {
      for (final clip in clips) {
        final clipSw = Stopwatch()..start();
        final id = clip['id'] as String;
        final ayahIdx = clip['ayahIdx'] as int;
        final tilawaWordIdx = clip['tilawaWordIdx'] as int;
        final expectFlag = clip['expectFlag'] as bool;
        final surah = clip['surah'] as int;
        final ayah = clip['ayah'] as int;
        final expectedWord = clip['expectedWord'] as String? ?? '';
        final audioRel = clip['audio'] as String;

        final samples = _decodeFlacToFloat32('$corpusDir/$audioRel');
        engine.reset();

        final hintStart = math.max(0, ayahIdx - 2);
        final hintEnd = math.min(6235, ayahIdx + 2);
        final follower = WordFollower(
          ref,
          tokens,
          hintAyah: hintStart,
          hintEndAyah: hintEnd,
          enableMistakeDetection: true,
        );

        final targetKey = WordFollower.wordKey(ayahIdx, tilawaWordIdx);
        final traceSteps = <dynamic>[];
        WordVerifyResult? targetVerifyResult;
        bool targetSiteQueued = false;
        bool targetSiteHadHints = false;

        void drainVerifierSites() {
          if (follower.pendingVerifierSites.isEmpty) return;
          final sites = List<CompletedWordSite>.of(follower.pendingVerifierSites);
          follower.pendingVerifierSites.clear();
          for (final site in sites) {
            if (site.wordKey == targetKey) {
              targetSiteQueued = true;
              if (site.buildHintObsIds() != null) {
                targetSiteHadHints = true;
              }
            }
            if (follower.mistakes.contains(site.wordKey)) continue;
            final isTarget = site.wordKey == targetKey;
            final shouldDump = dumpFixtures && isTarget;
            final out = engine.verifySite(
              site,
              checkConsonants: checkConsonants,
              captureLogProbs: shouldDump,
            );
            totalVerifiedWords++;
            totalVerifyUs += out.result.inferUs;
            if (isTarget) {
              targetVerifyResult = out.result;
            }
            if (out.result.isSlip) {
              follower.recordVerifierSlip(
                site.wordKey,
                'verifier:${out.result.slipClass.triggerSuffix}',
                label: out.result.formatLabel(tokens),
              );
            }
            if (shouldDump && out.logProbs != null && out.t20 > 0) {
              final verifierPassed = (out.result.isSlip == expectFlag);
              verifierSites.add(
                _DumpedVerifierSite(
                  clipId: id,
                  ayahIdx: site.ayahIdx,
                  wordIdx: site.wordIdx,
                  expectFlag: expectFlag,
                  isTargetWord: true,
                  pausedAfter: site.pausedAfter,
                  checkConsonants: checkConsonants,
                  currentlyPassing: verifierPassed,
                  targetIds: Uint8List.fromList(site.targetIds),
                  curStart: site.curStart,
                  curLen: site.curLen,
                  hintObsIds: site.buildHintObsIds(),
                  t20: out.t20,
                  vocab: out.vocab,
                  logProbs: out.logProbs!,
                  result: out.result,
                ),
              );
            }
          }
        }

        // Feed 40 ms chunks (640 samples), matching live AudioRecord cadence.
        const chunkSamples = 640;
        int chunksSincePhoneme = 0;
        for (int off = 0; off < samples.length; off += chunkSamples) {
          final end = math.min(off + chunkSamples, samples.length);
          final chunk = Float32List.sublistView(samples, off, end);
          final (rawIds, rawFrames) = engine.stepChunk(chunk);
          if (rawIds.isNotEmpty) {
            final ids = <int>[];
            final frames = <int>[];
            for (int i = 0; i < rawIds.length; i++) {
              final tid = rawIds[i];
              if (tid != wordBoundaryId && tid != foreignId) {
                ids.add(tid);
                frames.add(rawFrames[i]);
              }
            }
            if (ids.isNotEmpty) {
              chunksSincePhoneme = 0;
              if (dumpFixtures) {
                traceSteps.add([ids, frames]);
              }
              follower.push(ids, frames: frames);
              drainVerifierSites();
            } else {
              chunksSincePhoneme++;
            }
          } else {
            chunksSincePhoneme++;
          }
          if (chunksSincePhoneme == 10 && follower.locked) {
            // 400 ms pause verification, matching Recitation._pauseVerifyTimer.
            if (dumpFixtures) {
              traceSteps.add(null);
            }
            follower.verifyAtPause();
            drainVerifierSites();
          }
        }
        follower.flushPendingVerification();
        drainVerifierSites();

        final streamingFlaggedTarget =
            follower.mistakes.contains(targetKey) &&
            !(follower.mistakeTriggers[targetKey]?.startsWith('verifier:') ??
                false);

        clipSw.stop();

        final flaggedTarget = follower.mistakes.contains(targetKey);
        final passed = flaggedTarget == expectFlag;
        if (expectFlag) {
          if (flaggedTarget) {
            tp++;
          } else {
            fn++;
          }
        } else {
          if (flaggedTarget) {
            fp++;
          } else {
            tn++;
          }
        }

        final targetTrig = follower.mistakeTriggers[targetKey] ?? '-';
        final targetLabel = follower.slipLabels[targetKey] ?? '';
        final vInfo =
            targetVerifyResult != null
                ? 'v5(st=${targetVerifyResult!.status},llr=${targetVerifyResult!.llr.toStringAsFixed(2)})'
                : (targetSiteQueued ? 'v5(skipped)' : 'v5(none)');
        final extras = <String>[];
        for (final k in follower.mistakes) {
          if (k == targetKey) continue;
          final a = k ~/ 1000;
          final w = k % 1000;
          final t = follower.mistakeTriggers[k] ?? '?';
          extras.add('a$a:w$w($t)');
        }
        totalExtraFlags += extras.length;

        final statusTag = passed ? 'PASS' : 'FAIL';
        final expTag = expectFlag ? 'FLAG   ' : 'NO_FLAG';
        final gotTag = flaggedTarget ? 'FLAG   ' : 'NO_FLAG';
        final lockInfo =
            follower.locked
                ? 'cur=${follower.current!.ayah}:w${follower.current!.word}'
                : 'UNLOCKED';
        final extraStr = extras.isEmpty ? '' : ' extras=${extras.join(",")}';
        final labelStr = targetLabel.isEmpty ? '' : ' [$targetLabel]';

        final line =
            '$statusTag | $id ($surah:$ayah w$tilawaWordIdx $expectedWord) '
            'exp=$expTag got=$gotTag trig=$targetTrig$labelStr $vInfo '
            '$lockInfo ${clipSw.elapsedMilliseconds}ms$extraStr';
        stdout.writeln(line);
        if (!passed) failures.add(line);

        if (dumpFixtures) {
          streamingTraces.add({
            'id': id,
            'surah': surah,
            'ayah': ayah,
            'ayahIdx': ayahIdx,
            'tilawaWordIdx': tilawaWordIdx,
            'expectFlag': expectFlag,
            'hintAyah': hintStart,
            'hintEndAyah': hintEnd,
            'locked': follower.locked,
            'streamingFlaggedTarget': streamingFlaggedTarget,
            'verifierSiteQueued': targetSiteQueued,
            'verifierSiteHadHints': targetSiteHadHints,
            'verifierFlaggedTarget': targetVerifyResult?.isSlip ?? false,
            'currentlyPassing': passed,
            'steps': traceSteps,
          });
        }
      }
    } finally {
      engine.dispose();
    }

    totalSw.stop();
    final total = tp + tn + fp + fn;
    final passedCount = tp + tn;
    final precision = (tp + fp) > 0 ? (tp * 100.0 / (tp + fp)) : 100.0;
    final recall = (tp + fn) > 0 ? (tp * 100.0 / (tp + fn)) : 100.0;

    stdout.writeln('-' * 110);
    stdout.writeln(
      'SUMMARY: $passedCount/$total passed '
      '(TP=$tp, TN=$tn, FP=$fp, FN=$fn | '
      'Precision=${precision.toStringAsFixed(1)}%, '
      'Recall=${recall.toStringAsFixed(1)}%)',
    );
    stdout.writeln(
      'STATS: verifiedWords=$totalVerifiedWords '
      '(avg ${(totalVerifiedWords > 0 ? totalVerifyUs / totalVerifiedWords / 1000.0 : 0.0).toStringAsFixed(2)}ms/word), '
      'extraNonTargetFlags=$totalExtraFlags, '
      'totalTime=${(totalSw.elapsedMilliseconds / 1000.0).toStringAsFixed(2)}s',
    );

    if (failures.isNotEmpty) {
      stdout.writeln('\nFAILURES (${failures.length}):');
      for (final f in failures) {
        stdout.writeln('  $f');
      }
    }

    if (dumpFixtures && filter.isEmpty) {
      final tracesPath = '$corpusDir/fixtures/streaming_traces.json.gz';
      final verifierPath = '$corpusDir/fixtures/verifier_corpus.bin';
      final tracesFile = File(tracesPath)..parent.createSync(recursive: true);
      final encoded = gzip.encode(
        utf8.encode(
          jsonEncode({
            'schemaVersion': 1,
            'checkConsonants': checkConsonants,
            'vadEnabled': vadEnabled,
            'clipCount': streamingTraces.length,
            'clips': streamingTraces,
          }),
        ),
      );
      tracesFile.writeAsBytesSync(encoded, flush: true);
      _writeVerifierBinary(verifierPath, verifierSites, vocab);

      final tSizeKb = tracesFile.lengthSync() / 1024.0;
      final vSizeKb = File(verifierPath).lengthSync() / 1024.0;
      stdout.writeln(
        '\nDUMPED CI FIXTURES:\n'
        '  $tracesPath (${tSizeKb.toStringAsFixed(1)} KiB, ${streamingTraces.length} traces)\n'
        '  $verifierPath (${vSizeKb.toStringAsFixed(1)} KiB, ${verifierSites.length} real log-prob sites)',
      );
    }

    if (strictExit) {
      expect(
        failures,
        isEmpty,
        reason: '${failures.length} corpus clip(s) failed',
      );
    }
  }, timeout: const Timeout(Duration(minutes: 5)));
}
