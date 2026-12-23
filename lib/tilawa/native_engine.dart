// Dart FFI bindings to native libtilawa_engine.so (C++ Fbank + Adaptive VAD + ORT C API + CTC)
// and Android low-latency AudioRecord JNI capture.
import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter/services.dart' show MethodChannel;
import 'package:quran_memorization_helper/tilawa/listener.dart' show Phoneme;

final class _TilawaEngineOpaque extends ffi.Opaque {}

final class _NativeStats extends ffi.Struct {
  @ffi.Uint64()
  external int stepsRun;
  @ffi.Uint64()
  external int samplesPushed;
  @ffi.Uint64()
  external int chunksPushed;
  @ffi.Uint64()
  external int vadSpeechSamples;
  @ffi.Uint64()
  external int vadSilentSamples;
  @ffi.Uint64()
  external int ringOverruns;
  @ffi.Int32()
  external int numThreads;
  @ffi.Int32()
  external int usingXnnpack;
  @ffi.Int32()
  external int vadEnabled;
  @ffi.Int32()
  external int running;
}

class NativeEngineStats {
  final int stepsRun;
  final int samplesPushed;
  final int chunksPushed;
  final int vadSpeechSamples;
  final int vadSilentSamples;
  final int ringOverruns;
  final int numThreads;
  final bool usingXnnpack;
  final bool vadEnabled;
  final bool running;

  const NativeEngineStats({
    required this.stepsRun,
    required this.samplesPushed,
    required this.chunksPushed,
    required this.vadSpeechSamples,
    required this.vadSilentSamples,
    required this.ringOverruns,
    required this.numThreads,
    required this.usingXnnpack,
    required this.vadEnabled,
    required this.running,
  });
}

final class _NativeVerifyResult extends ffi.Struct {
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

enum TilawaSlipClass {
  none,
  shortVowel,
  longVowel,
  vowelLength,
  consonant;

  static TilawaSlipClass fromNative(int code) {
    return switch (code) {
      1 => TilawaSlipClass.shortVowel,
      2 => TilawaSlipClass.longVowel,
      3 => TilawaSlipClass.vowelLength,
      4 => TilawaSlipClass.consonant,
      _ => TilawaSlipClass.none,
    };
  }

  String get triggerSuffix => switch (this) {
    TilawaSlipClass.none => 'none',
    TilawaSlipClass.shortVowel => 'short_vowel',
    TilawaSlipClass.longVowel => 'long_vowel',
    TilawaSlipClass.vowelLength => 'vowel_length',
    TilawaSlipClass.consonant => 'consonant',
  };

  String get displayLabel => switch (this) {
    TilawaSlipClass.none => '',
    TilawaSlipClass.shortVowel => 'Tashkeel mistake',
    TilawaSlipClass.longVowel => 'Long vowel mistake',
    TilawaSlipClass.vowelLength => 'Madd length mistake',
    TilawaSlipClass.consonant => 'Letter mistake',
  };
}

class WordVerifyResult {
  /// 0 = clean, 1 = slip found, 2 = skipped, -1 = error
  final int status;
  final TilawaSlipClass slipClass;
  final int phonemeIndex;
  final int expectedId;
  final int observedId;
  final double llr;
  final int inferUs;

  const WordVerifyResult({
    required this.status,
    required this.slipClass,
    required this.phonemeIndex,
    required this.expectedId,
    required this.observedId,
    required this.llr,
    required this.inferUs,
  });

  bool get isSlip => status == 1 && slipClass != TilawaSlipClass.none;

  /// Formats a specific human-readable label describing the exact tashkeel,
  /// madd, or letter mistake (e.g. `Tashkeel (Kasra → Fatha)`, `Shortened madd`,
  /// `Extra madd`, `Letter (ح → ه)`).
  String formatLabel(List<String> tokens) {
    String? tok(int id) =>
        (id >= 1 && id <= tokens.length) ? tokens[id - 1] : null;
    final exp = tok(expectedId);
    final obs = tok(observedId);
    const lri = '\u2066';
    const pdi = '\u2069';

    switch (slipClass) {
      case TilawaSlipClass.none:
        return '';
      case TilawaSlipClass.shortVowel:
        const names = {'a': 'Fatha', 'i': 'Kasra', 'u': 'Damma'};
        final e = names[exp];
        final o = names[obs];
        if (e != null && o != null) return 'Tashkeel ($e → $o)';
        return 'Tashkeel mistake';
      case TilawaSlipClass.longVowel:
        const letters = {'A': 'ا', 'I': 'ي', 'U': 'و'};
        final e = letters[exp];
        final o = letters[obs];
        if (e != null && o != null) {
          return 'Long vowel ($lri$e$pdi → $lri$o$pdi)';
        }
        return 'Long vowel mistake';
      case TilawaSlipClass.vowelLength:
        const isLong = {'A', 'I', 'U'};
        if (exp != null && obs != null) {
          if (isLong.contains(exp) && !isLong.contains(obs)) {
            return 'Shortened madd';
          }
          if (!isLong.contains(exp) && isLong.contains(obs)) {
            return 'Extra madd';
          }
        }
        return 'Madd length mistake';
      case TilawaSlipClass.consonant:
        if (exp != null && obs != null) {
          return 'Letter ($lri$exp$pdi → $lri$obs$pdi)';
        }
        return 'Letter mistake';
    }
  }
}

class NativeStepEvent {
  final int fbankUs;
  final int gatherUs;
  final int ortUs;
  final int ctcUs;
  final bool vadActive;
  final List<Phoneme> phonemes;

  const NativeStepEvent({
    required this.fbankUs,
    required this.gatherUs,
    required this.ortUs,
    required this.ctcUs,
    required this.vadActive,
    required this.phonemes,
  });
}

typedef _AllocNative = ffi.Pointer<ffi.Void> Function(ffi.Int64 bytes);
typedef _AllocDart = ffi.Pointer<ffi.Void> Function(int bytes);

typedef _FreeNative = ffi.Void Function(ffi.Pointer<ffi.Void> ptr);
typedef _FreeDart = void Function(ffi.Pointer<ffi.Void> ptr);

typedef _InitDartApiNative = ffi.Int32 Function(ffi.Pointer<ffi.Void> data);
typedef _InitDartApiDart = int Function(ffi.Pointer<ffi.Void> data);

typedef _CreateNative =
    ffi.Pointer<_TilawaEngineOpaque> Function(
      ffi.Pointer<ffi.Uint8> modelPath,
      ffi.Pointer<ffi.Uint8> manifestJson,
      ffi.Pointer<ffi.Uint8> ortLibPath,
      ffi.Pointer<ffi.Uint8> optimizedOrtPath,
      ffi.Int32 numThreads,
      ffi.Int32 useXnnpack,
      ffi.Int32 vadEnabled,
      ffi.Pointer<ffi.Uint8> errBuf,
      ffi.Int32 errBufLen,
    );
typedef _CreateDart =
    ffi.Pointer<_TilawaEngineOpaque> Function(
      ffi.Pointer<ffi.Uint8> modelPath,
      ffi.Pointer<ffi.Uint8> manifestJson,
      ffi.Pointer<ffi.Uint8> ortLibPath,
      ffi.Pointer<ffi.Uint8> optimizedOrtPath,
      int numThreads,
      int useXnnpack,
      int vadEnabled,
      ffi.Pointer<ffi.Uint8> errBuf,
      int errBufLen,
    );

typedef _DestroyNative =
    ffi.Void Function(ffi.Pointer<_TilawaEngineOpaque> engine);
typedef _DestroyDart = void Function(ffi.Pointer<_TilawaEngineOpaque> engine);

typedef _StartNative =
    ffi.Int32 Function(
      ffi.Pointer<_TilawaEngineOpaque> engine,
      ffi.Int64 dartPort,
      ffi.Int32 vadEnabled,
    );
typedef _StartDart =
    int Function(
      ffi.Pointer<_TilawaEngineOpaque> engine,
      int dartPort,
      int vadEnabled,
    );

typedef _StopNative =
    ffi.Void Function(ffi.Pointer<_TilawaEngineOpaque> engine);
typedef _StopDart = void Function(ffi.Pointer<_TilawaEngineOpaque> engine);

typedef _ResetNative =
    ffi.Void Function(ffi.Pointer<_TilawaEngineOpaque> engine);
typedef _ResetDart = void Function(ffi.Pointer<_TilawaEngineOpaque> engine);

typedef _PushFloatNative =
    ffi.Int32 Function(
      ffi.Pointer<_TilawaEngineOpaque> engine,
      ffi.Pointer<ffi.Float> samples,
      ffi.Int32 count,
    );
typedef _PushFloatDart =
    int Function(
      ffi.Pointer<_TilawaEngineOpaque> engine,
      ffi.Pointer<ffi.Float> samples,
      int count,
    );

typedef _PushPcm16Native =
    ffi.Int32 Function(
      ffi.Pointer<_TilawaEngineOpaque> engine,
      ffi.Pointer<ffi.Int16> pcm,
      ffi.Int32 count,
    );
typedef _PushPcm16Dart =
    int Function(
      ffi.Pointer<_TilawaEngineOpaque> engine,
      ffi.Pointer<ffi.Int16> pcm,
      int count,
    );

typedef _GetStatsNative =
    ffi.Void Function(
      ffi.Pointer<_TilawaEngineOpaque> engine,
      ffi.Pointer<_NativeStats> outStats,
    );
typedef _GetStatsDart =
    void Function(
      ffi.Pointer<_TilawaEngineOpaque> engine,
      ffi.Pointer<_NativeStats> outStats,
    );

typedef _CopyRecentPcm16Native =
    ffi.Int32 Function(
      ffi.Pointer<_TilawaEngineOpaque> engine,
      ffi.Int32 maxSamples,
      ffi.Pointer<ffi.Int16> outPcm,
    );
typedef _CopyRecentPcm16Dart =
    int Function(
      ffi.Pointer<_TilawaEngineOpaque> engine,
      int maxSamples,
      ffi.Pointer<ffi.Int16> outPcm,
    );

typedef _LoadVerifierNative =
    ffi.Int32 Function(
      ffi.Pointer<_TilawaEngineOpaque> engine,
      ffi.Pointer<ffi.Uint8> modelPath,
      ffi.Pointer<ffi.Uint8> optimizedOrtPath,
      ffi.Int32 numThreads,
      ffi.Pointer<ffi.Uint8> errBuf,
      ffi.Int32 errBufLen,
    );
typedef _LoadVerifierDart =
    int Function(
      ffi.Pointer<_TilawaEngineOpaque> engine,
      ffi.Pointer<ffi.Uint8> modelPath,
      ffi.Pointer<ffi.Uint8> optimizedOrtPath,
      int numThreads,
      ffi.Pointer<ffi.Uint8> errBuf,
      int errBufLen,
    );

typedef _VerifyWordNative =
    ffi.Int32 Function(
      ffi.Pointer<_TilawaEngineOpaque> engine,
      ffi.Int32 cropStartFrame40,
      ffi.Int32 cropEndFrame40,
      ffi.Pointer<ffi.Uint8> targetIds,
      ffi.Int32 totalLen,
      ffi.Int32 curStart,
      ffi.Int32 curLen,
      ffi.Int32 pausedAfter,
      ffi.Int32 checkConsonants,
      ffi.Float shortVowelNeed,
      ffi.Float otherNeed,
      ffi.Pointer<ffi.Uint8> hintObsIds,
      ffi.Pointer<_NativeVerifyResult> outResult,
    );
typedef _VerifyWordDart =
    int Function(
      ffi.Pointer<_TilawaEngineOpaque> engine,
      int cropStartFrame40,
      int cropEndFrame40,
      ffi.Pointer<ffi.Uint8> targetIds,
      int totalLen,
      int curStart,
      int curLen,
      int pausedAfter,
      int checkConsonants,
      double shortVowelNeed,
      double otherNeed,
      ffi.Pointer<ffi.Uint8> hintObsIds,
      ffi.Pointer<_NativeVerifyResult> outResult,
    );

class _TilawaBindings {
  static _TilawaBindings? _cached;

  final _AllocDart alloc;
  final _FreeDart free;
  final _InitDartApiDart initDartApi;
  final _CreateDart create;
  final _DestroyDart destroy;
  final _StartDart start;
  final _StopDart stop;
  final _ResetDart reset;
  final _PushFloatDart pushFloat;
  final _PushPcm16Dart pushPcm16;
  final _GetStatsDart getStats;
  final _CopyRecentPcm16Dart copyRecentPcm16;
  final _LoadVerifierDart loadVerifier;
  final _VerifyWordDart verifyWord;

  _TilawaBindings._(ffi.DynamicLibrary lib)
    : alloc = lib.lookupFunction<_AllocNative, _AllocDart>('tilawa_alloc'),
      free = lib.lookupFunction<_FreeNative, _FreeDart>('tilawa_free'),
      initDartApi = lib.lookupFunction<_InitDartApiNative, _InitDartApiDart>(
        'tilawa_init_dart_api',
      ),
      create = lib.lookupFunction<_CreateNative, _CreateDart>(
        'tilawa_engine_create',
      ),
      destroy = lib.lookupFunction<_DestroyNative, _DestroyDart>(
        'tilawa_engine_destroy',
      ),
      start = lib.lookupFunction<_StartNative, _StartDart>(
        'tilawa_engine_start',
      ),
      stop = lib.lookupFunction<_StopNative, _StopDart>('tilawa_engine_stop'),
      reset = lib.lookupFunction<_ResetNative, _ResetDart>(
        'tilawa_engine_reset',
      ),
      pushFloat = lib.lookupFunction<_PushFloatNative, _PushFloatDart>(
        'tilawa_engine_push_float',
      ),
      pushPcm16 = lib.lookupFunction<_PushPcm16Native, _PushPcm16Dart>(
        'tilawa_engine_push_pcm16',
      ),
      getStats = lib.lookupFunction<_GetStatsNative, _GetStatsDart>(
        'tilawa_engine_get_stats',
      ),
      copyRecentPcm16 = lib
          .lookupFunction<_CopyRecentPcm16Native, _CopyRecentPcm16Dart>(
            'tilawa_engine_copy_recent_pcm16',
          ),
      loadVerifier = lib
          .lookupFunction<_LoadVerifierNative, _LoadVerifierDart>(
            'tilawa_engine_load_verifier',
          ),
      verifyWord = lib.lookupFunction<_VerifyWordNative, _VerifyWordDart>(
        'tilawa_engine_verify_word',
      );

  static _TilawaBindings load({String? libPath}) {
    if (_cached != null && libPath == null) return _cached!;
    final ffi.DynamicLibrary lib;
    if (libPath != null && libPath.isNotEmpty) {
      lib = ffi.DynamicLibrary.open(libPath);
    } else if (Platform.isAndroid) {
      lib = ffi.DynamicLibrary.open('libtilawa_engine.so');
    } else if (Platform.isIOS) {
      ffi.DynamicLibrary? opened;
      try {
        opened = ffi.DynamicLibrary.open('TilawaEngine.framework/TilawaEngine');
      } catch (_) {
        opened = ffi.DynamicLibrary.process();
      }
      lib = opened;
    } else if (Platform.isLinux) {
      lib = ffi.DynamicLibrary.open('libtilawa_engine.so');
    } else {
      throw UnsupportedError(
        'Native Tilawa engine is not supported on ${Platform.operatingSystem}',
      );
    }
    final b = _TilawaBindings._(lib);
    if (libPath == null) _cached = b;
    return b;
  }

  ffi.Pointer<ffi.Uint8> toCString(String s) {
    final bytes = utf8.encode(s);
    final ptr = alloc(bytes.length + 1).cast<ffi.Uint8>();
    final view = ptr.asTypedList(bytes.length + 1);
    view.setAll(0, bytes);
    view[bytes.length] = 0;
    return ptr;
  }

  String readCString(ffi.Pointer<ffi.Uint8> ptr, int maxLen) {
    final view = ptr.asTypedList(maxLen);
    int len = 0;
    while (len < maxLen && view[len] != 0) {
      len++;
    }
    return utf8.decode(view.sublist(0, len), allowMalformed: true);
  }
}

/// Manages a native C++ TilawaEngine instance (Fbank + VAD + ORT C API + CTC worker).
class NativeTilawaEngine {
  final _TilawaBindings _b;
  final String? _engineLibPath;
  ffi.Pointer<_TilawaEngineOpaque> _handle;
  final int numThreads;
  final bool useXnnpack;
  bool _verifierLoaded = false;
  int _inFlightBgCalls = 0;
  bool _disposePending = false;

  ReceivePort? _port;
  StreamSubscription<dynamic>? _portSub;

  // Reusable native scratch buffers for pushFloat / pushPcm16 (zero per-call allocs).
  ffi.Pointer<ffi.Float> _floatScratch = ffi.nullptr;
  int _floatScratchCap = 0;
  ffi.Pointer<ffi.Int16> _pcmScratch = ffi.nullptr;
  int _pcmScratchCap = 0;
  ffi.Pointer<_NativeStats> _statsBuf = ffi.nullptr;

  static bool _dartApiInitialized = false;

  NativeTilawaEngine._(
    this._b,
    this._handle, {
    required this.numThreads,
    required this.useXnnpack,
    String? engineLibPath,
  }) : _engineLibPath = engineLibPath;

  int get handleAddress => _handle.address;
  bool get isDisposed => _handle == ffi.nullptr || _disposePending;
  bool get verifierLoaded => _verifierLoaded;

  /// Creates the native engine on a background isolate so model loading (~1s) doesn't jank UI.
  static Future<NativeTilawaEngine> create({
    required String modelPath,
    required String manifestJson,
    int numThreads = 1,
    bool useXnnpack = false,
    bool vadEnabled = true,
    String? ortLibPath,
    String? optimizedOrtPath,
    String? engineLibPath,
  }) async {
    final b = _TilawaBindings.load(libPath: engineLibPath);
    if (!_dartApiInitialized) {
      final rc = b.initDartApi(ffi.NativeApi.initializeApiDLData);
      if (rc != 0) {
        throw StateError('tilawa_init_dart_api failed with code $rc');
      }
      _dartApiInitialized = true;
    }

    final handleAddr = await Isolate.run(() {
      final bg = _TilawaBindings.load(libPath: engineLibPath);
      final pModel = bg.toCString(modelPath);
      final pManifest = bg.toCString(manifestJson);
      final pOrt =
          (ortLibPath != null && ortLibPath.isNotEmpty)
              ? bg.toCString(ortLibPath)
              : ffi.nullptr.cast<ffi.Uint8>();
      final pOptOrt =
          (optimizedOrtPath != null && optimizedOrtPath.isNotEmpty)
              ? bg.toCString(optimizedOrtPath)
              : ffi.nullptr.cast<ffi.Uint8>();
      const errLen = 512;
      final pErr = bg.alloc(errLen).cast<ffi.Uint8>();
      try {
        final h = bg.create(
          pModel,
          pManifest,
          pOrt,
          pOptOrt,
          numThreads,
          useXnnpack ? 1 : 0,
          vadEnabled ? 1 : 0,
          pErr,
          errLen,
        );
        if (h == ffi.nullptr) {
          throw StateError(
            'Native engine init failed: ${bg.readCString(pErr, errLen)}',
          );
        }
        return h.address;
      } finally {
        bg.free(pModel.cast());
        bg.free(pManifest.cast());
        if (pOrt != ffi.nullptr) bg.free(pOrt.cast());
        if (pOptOrt != ffi.nullptr) bg.free(pOptOrt.cast());
        bg.free(pErr.cast());
      }
    });

    return NativeTilawaEngine._(
      b,
      ffi.Pointer<_TilawaEngineOpaque>.fromAddress(handleAddr),
      numThreads: numThreads,
      useXnnpack: useXnnpack,
      engineLibPath: engineLibPath,
    );
  }

  /// Loads the v5 word-microscope verifier onto this engine on a background isolate.
  Future<void> loadVerifier({
    required String modelPath,
    String? optimizedOrtPath,
    int numThreads = 1,
  }) async {
    if (isDisposed) throw StateError('Engine disposed');
    final handleAddr = _handle.address;
    final libPath = _engineLibPath;
    _inFlightBgCalls++;
    try {
      await Isolate.run(() {
        final bg = _TilawaBindings.load(libPath: libPath);
        final h = ffi.Pointer<_TilawaEngineOpaque>.fromAddress(handleAddr);
        final pModel = bg.toCString(modelPath);
        final pOpt =
            (optimizedOrtPath != null && optimizedOrtPath.isNotEmpty)
                ? bg.toCString(optimizedOrtPath)
                : ffi.nullptr.cast<ffi.Uint8>();
        const errLen = 512;
        final pErr = bg.alloc(errLen).cast<ffi.Uint8>();
        try {
          final rc = bg.loadVerifier(h, pModel, pOpt, numThreads, pErr, errLen);
          if (rc != 0) {
            throw StateError(
              'Verifier load failed: ${bg.readCString(pErr, errLen)}',
            );
          }
        } finally {
          bg.free(pModel.cast());
          if (pOpt != ffi.nullptr) bg.free(pOpt.cast());
          bg.free(pErr.cast());
        }
      });
      if (!isDisposed) {
        _verifierLoaded = true;
      }
    } finally {
      _inFlightBgCalls--;
      if (_disposePending && _inFlightBgCalls == 0) {
        _finalizeDispose();
      }
    }
  }

  /// Runs the loaded word verifier off the UI isolate on the engine's rolling
  /// 10 ms fbank history for `[cropStartFrame40, cropEndFrame40)`.
  Future<WordVerifyResult> verifyWord({
    required int cropStartFrame40,
    required int cropEndFrame40,
    required Uint8List targetIds,
    required int curStart,
    required int curLen,
    required bool pausedAfter,
    bool checkConsonants = true,
    double shortVowelNeed = 0.0,
    double otherNeed = 0.0,
    Uint8List? hintObsIds,
  }) async {
    if (isDisposed || !_verifierLoaded || targetIds.isEmpty) {
      return const WordVerifyResult(
        status: 2,
        slipClass: TilawaSlipClass.none,
        phonemeIndex: -1,
        expectedId: -1,
        observedId: -1,
        llr: 0,
        inferUs: 0,
      );
    }
    final handleAddr = _handle.address;
    final libPath = _engineLibPath;
    final idsCopy = Uint8List.fromList(targetIds);
    final hintsCopy =
        (hintObsIds != null && hintObsIds.length == curLen)
            ? Uint8List.fromList(hintObsIds)
            : null;
    _inFlightBgCalls++;
    try {
      final raw = await Isolate.run(() {
        final bg = _TilawaBindings.load(libPath: libPath);
        final h = ffi.Pointer<_TilawaEngineOpaque>.fromAddress(handleAddr);
        final pIds = bg.alloc(idsCopy.length).cast<ffi.Uint8>();
        final pHints =
            hintsCopy != null
                ? bg.alloc(hintsCopy.length).cast<ffi.Uint8>()
                : ffi.nullptr.cast<ffi.Uint8>();
        final pOut =
            bg
                .alloc(ffi.sizeOf<_NativeVerifyResult>())
                .cast<_NativeVerifyResult>();
        try {
          pIds.asTypedList(idsCopy.length).setAll(0, idsCopy);
          if (hintsCopy != null) {
            pHints.asTypedList(hintsCopy.length).setAll(0, hintsCopy);
          }
          bg.verifyWord(
            h,
            cropStartFrame40,
            cropEndFrame40,
            pIds,
            idsCopy.length,
            curStart,
            curLen,
            pausedAfter ? 1 : 0,
            checkConsonants ? 1 : 0,
            shortVowelNeed,
            otherNeed,
            pHints,
            pOut,
          );
          final r = pOut.ref;
          return (
            r.status,
            r.slipClass,
            r.phonemeIndex,
            r.expectedId,
            r.observedId,
            r.llr,
            r.inferUs,
          );
        } finally {
          bg.free(pIds.cast());
          if (pHints != ffi.nullptr) bg.free(pHints.cast());
          bg.free(pOut.cast());
        }
      });
      return WordVerifyResult(
        status: raw.$1,
        slipClass: TilawaSlipClass.fromNative(raw.$2),
        phonemeIndex: raw.$3,
        expectedId: raw.$4,
        observedId: raw.$5,
        llr: raw.$6,
        inferUs: raw.$7,
      );
    } finally {
      _inFlightBgCalls--;
      if (_disposePending && _inFlightBgCalls == 0) {
        _finalizeDispose();
      }
    }
  }

  /// Starts the C++ worker thread and routes decoded steps to [onStep].
  void start({
    required void Function(NativeStepEvent event) onStep,
    void Function(String error)? onError,
    bool vadEnabled = true,
  }) {
    if (_handle == ffi.nullptr) throw StateError('Engine disposed');
    stop();

    final port = ReceivePort();
    _port = port;
    _portSub = port.listen((dynamic msg) {
      if (msg is! Int64List || msg.length < 6) return;
      final n = msg[5];
      if (n < 0) {
        onError?.call('Recitation engine inference failed');
        return;
      }
      final phonemes =
          n > 0
              ? List<Phoneme>.generate(
                n,
                (i) => Phoneme(msg[6 + 2 * i], msg[6 + 2 * i + 1]),
                growable: false,
              )
              : const <Phoneme>[];
      onStep(
        NativeStepEvent(
          fbankUs: msg[0],
          gatherUs: msg[1],
          ortUs: msg[2],
          ctcUs: msg[3],
          vadActive: msg[4] != 0,
          phonemes: phonemes,
        ),
      );
    });

    final rc = _b.start(_handle, port.sendPort.nativePort, vadEnabled ? 1 : 0);
    if (rc != 0) {
      stop();
      throw StateError('tilawa_engine_start failed ($rc)');
    }
  }

  void stop() {
    if (_handle != ffi.nullptr) {
      _b.stop(_handle);
    }
    _portSub?.cancel();
    _portSub = null;
    _port?.close();
    _port = null;
  }

  void reset() {
    if (_handle != ffi.nullptr) {
      _b.reset(_handle);
    }
  }

  int pushFloat(Float32List samples) {
    if (_handle == ffi.nullptr || samples.isEmpty) return 0;
    if (samples.length > _floatScratchCap) {
      if (_floatScratch != ffi.nullptr) _b.free(_floatScratch.cast());
      _floatScratch = _b.alloc(samples.length * 4).cast<ffi.Float>();
      _floatScratchCap = samples.length;
    }
    _floatScratch.asTypedList(samples.length).setAll(0, samples);
    return _b.pushFloat(_handle, _floatScratch, samples.length);
  }

  int pushPcm16(Int16List pcm) {
    if (_handle == ffi.nullptr || pcm.isEmpty) return 0;
    if (pcm.length > _pcmScratchCap) {
      if (_pcmScratch != ffi.nullptr) _b.free(_pcmScratch.cast());
      _pcmScratch = _b.alloc(pcm.length * 2).cast<ffi.Int16>();
      _pcmScratchCap = pcm.length;
    }
    _pcmScratch.asTypedList(pcm.length).setAll(0, pcm);
    return _b.pushPcm16(_handle, _pcmScratch, pcm.length);
  }

  NativeEngineStats getStats() {
    if (_handle == ffi.nullptr) {
      return const NativeEngineStats(
        stepsRun: 0,
        samplesPushed: 0,
        chunksPushed: 0,
        vadSpeechSamples: 0,
        vadSilentSamples: 0,
        ringOverruns: 0,
        numThreads: 0,
        usingXnnpack: false,
        vadEnabled: false,
        running: false,
      );
    }
    if (_statsBuf == ffi.nullptr) {
      _statsBuf = _b.alloc(ffi.sizeOf<_NativeStats>()).cast<_NativeStats>();
    }
    _b.getStats(_handle, _statsBuf);
    final s = _statsBuf.ref;
    return NativeEngineStats(
      stepsRun: s.stepsRun,
      samplesPushed: s.samplesPushed,
      chunksPushed: s.chunksPushed,
      vadSpeechSamples: s.vadSpeechSamples,
      vadSilentSamples: s.vadSilentSamples,
      ringOverruns: s.ringOverruns,
      numThreads: s.numThreads,
      usingXnnpack: s.usingXnnpack != 0,
      vadEnabled: s.vadEnabled != 0,
      running: s.running != 0,
    );
  }

  /// Copies up to [maxSamples] of the most recent 16 kHz mono PCM16 audio
  /// recorded by the engine (for per-mistake review clip playback).
  Int16List copyRecentPcm16(int maxSamples) {
    if (_handle == ffi.nullptr || maxSamples <= 0) return Int16List(0);
    final ptr = _b.alloc(maxSamples * 2).cast<ffi.Int16>();
    try {
      final n = _b.copyRecentPcm16(_handle, maxSamples, ptr);
      if (n <= 0) return Int16List(0);
      final out = Int16List(n);
      out.setAll(0, ptr.asTypedList(n));
      return out;
    } finally {
      _b.free(ptr.cast());
    }
  }

  void dispose() {
    stop();
    _verifierLoaded = false;
    if (_inFlightBgCalls > 0) {
      _disposePending = true;
      return;
    }
    _finalizeDispose();
  }

  void _finalizeDispose() {
    _disposePending = false;
    if (_handle != ffi.nullptr) {
      _b.destroy(_handle);
      _handle = ffi.nullptr;
    }
    if (_floatScratch != ffi.nullptr) {
      _b.free(_floatScratch.cast());
      _floatScratch = ffi.nullptr;
      _floatScratchCap = 0;
    }
    if (_pcmScratch != ffi.nullptr) {
      _b.free(_pcmScratch.cast());
      _pcmScratch = ffi.nullptr;
      _pcmScratchCap = 0;
    }
    if (_statsBuf != ffi.nullptr) {
      _b.free(_statsBuf.cast());
      _statsBuf = ffi.nullptr;
    }
  }
}

/// Thin channel to Android `AudioCapture` (`VOICE_RECOGNITION`, 20ms chunks, JNI DirectByteBuffer).
class NativeAudioCapture {
  NativeAudioCapture._();

  static const MethodChannel _channel = MethodChannel(
    'org.quran_rev_helper/tilawaAudio',
  );

  static void Function(String reason)? _onInterrupted;
  static void Function()? _onPlaybackComplete;
  static bool _handlerRegistered = false;

  static void _ensureHandler() {
    if (_handlerRegistered) return;
    _handlerRegistered = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onInterrupted') {
        final reason = call.arguments?.toString() ?? 'interrupted';
        _onInterrupted?.call(reason);
      } else if (call.method == 'onPlaybackComplete') {
        final cb = _onPlaybackComplete;
        _onPlaybackComplete = null;
        cb?.call();
      }
    });
  }

  static bool get _isMobileNative => Platform.isAndroid || Platform.isIOS;

  static Future<bool> hasPermission() async {
    if (!_isMobileNative) return false;
    return (await _channel.invokeMethod<bool>('hasPermission')) ?? false;
  }

  static Future<bool> requestPermission() async {
    if (!_isMobileNative) return false;
    return (await _channel.invokeMethod<bool>('requestPermission')) ?? false;
  }

  static Future<void> start({
    required int engineHandle,
    void Function(String reason)? onInterrupted,
  }) async {
    if (!_isMobileNative) {
      throw UnsupportedError(
        'Native mic capture is only implemented on Android and iOS',
      );
    }
    _ensureHandler();
    _onInterrupted = onInterrupted;
    await _channel.invokeMethod<void>('startCapture', {
      'engineHandle': engineHandle,
    });
  }

  static Future<void> stop() async {
    _onInterrupted = null;
    if (!_isMobileNative) return;
    await _channel.invokeMethod<void>('stopCapture');
  }
}

/// Cross-platform microphone capture session (Android/iOS `NativeAudioCapture`,
/// Linux `parec`) streaming 16 kHz mono PCM16 into a [NativeTilawaEngine].
class TilawaMicSession {
  bool _mobileActive = false;
  Process? _linuxProc;
  StreamSubscription<List<int>>? _linuxSub;

  bool get isActive => _mobileActive || _linuxProc != null;

  /// Requests microphone permission on mobile platforms. Throws if denied or
  /// if the current platform does not support microphone capture.
  static Future<void> ensurePermission() async {
    if (Platform.isAndroid || Platform.isIOS) {
      var granted = await NativeAudioCapture.hasPermission();
      if (!granted) {
        granted = await NativeAudioCapture.requestPermission();
      }
      if (!granted) {
        throw 'No microphone permission';
      }
    } else if (!Platform.isLinux) {
      throw 'Microphone capture is only supported on Android, iOS, and Linux';
    }
  }

  /// Starts streaming microphone audio into [engine]. Call [ensurePermission]
  /// first. [shouldContinue] is checked after async steps to abort if cancelled.
  Future<bool> start({
    required NativeTilawaEngine engine,
    required bool Function() shouldContinue,
    required void Function(String reason) onInterrupted,
    required void Function(String error) onError,
  }) async {
    if (Platform.isAndroid || Platform.isIOS) {
      await NativeAudioCapture.start(
        engineHandle: engine.handleAddress,
        onInterrupted: (reason) {
          _mobileActive = false;
          onInterrupted(reason);
        },
      );
      if (!shouldContinue()) {
        await NativeAudioCapture.stop();
        return false;
      }
      _mobileActive = true;
      return true;
    } else if (Platform.isLinux) {
      final proc = await Process.start('parec', const [
        '--raw',
        '--format=s16le',
        '--rate=16000',
        '--channels=1',
        '--latency-msec=20',
        '--process-time-msec=20',
      ]);
      if (!shouldContinue()) {
        proc.kill();
        return false;
      }
      _linuxProc = proc;
      int? carryByte;
      _linuxSub = proc.stdout.listen(
        (chunk) {
          if (!shouldContinue() || engine.isDisposed || chunk.isEmpty) return;
          final int totalBytes = chunk.length + (carryByte != null ? 1 : 0);
          final int sampleCount = totalBytes >> 1;
          if (sampleCount == 0) {
            carryByte = chunk[0];
            return;
          }
          final pcm = Int16List(sampleCount);
          int src = 0;
          int dst = 0;
          if (carryByte != null) {
            final lo = carryByte!;
            final hi = chunk[src++];
            int v = lo | (hi << 8);
            if (v >= 0x8000) v -= 0x10000;
            pcm[dst++] = v;
            carryByte = null;
          }
          while (dst < sampleCount) {
            final lo = chunk[src++];
            final hi = chunk[src++];
            int v = lo | (hi << 8);
            if (v >= 0x8000) v -= 0x10000;
            pcm[dst++] = v;
          }
          if (src < chunk.length) {
            carryByte = chunk[src];
          }
          engine.pushPcm16(pcm);
        },
        onError: (Object err) {
          onError('Linux mic error: $err');
        },
        onDone: () {
          if (_linuxProc == proc) {
            _linuxProc = null;
            _linuxSub = null;
            if (shouldContinue()) {
              onInterrupted('mic_closed');
            }
          }
        },
      );
      return true;
    } else {
      throw 'Microphone capture is only supported on Android, iOS, and Linux';
    }
  }

  Future<void> stop() async {
    if (_mobileActive) {
      _mobileActive = false;
      if (Platform.isAndroid || Platform.isIOS) {
        await NativeAudioCapture.stop();
      }
    }
    final sub = _linuxSub;
    _linuxSub = null;
    await sub?.cancel();
    final proc = _linuxProc;
    _linuxProc = null;
    proc?.kill();
  }
}

/// Plays 16 kHz mono PCM16 review clips (Android `AudioTrack` or Linux `pacat`).
class NativeAudioPlayback {
  NativeAudioPlayback._();

  static Process? _linuxPlayProc;
  static int _playGeneration = 0;

  static Future<void> playPcm16(
    Int16List samples, {
    void Function()? onComplete,
  }) async {
    await stop();
    if (samples.isEmpty) {
      onComplete?.call();
      return;
    }
    final gen = ++_playGeneration;
    final bytes = Uint8List.fromList(
      samples.buffer.asUint8List(samples.offsetInBytes, samples.lengthInBytes),
    );
    if (Platform.isAndroid || Platform.isIOS) {
      NativeAudioCapture._ensureHandler();
      NativeAudioCapture._onPlaybackComplete = () {
        if (gen == _playGeneration) onComplete?.call();
      };
      await NativeAudioCapture._channel.invokeMethod<void>('playPcm16', {
        'pcm': bytes,
      });
    } else if (Platform.isLinux) {
      try {
        final proc = await Process.start('pacat', const [
          '--playback',
          '--raw',
          '--format=s16le',
          '--rate=16000',
          '--channels=1',
        ]);
        _linuxPlayProc = proc;
        proc.stdin.add(bytes);
        await proc.stdin.flush();
        await proc.stdin.close();
        unawaited(
          proc.exitCode.then((_) {
            if (_linuxPlayProc == proc) _linuxPlayProc = null;
            if (gen == _playGeneration) onComplete?.call();
          }),
        );
      } catch (_) {
        if (gen == _playGeneration) onComplete?.call();
      }
    } else {
      onComplete?.call();
    }
  }

  static Future<void> stop() async {
    _playGeneration++;
    NativeAudioCapture._onPlaybackComplete = null;
    if (Platform.isAndroid || Platform.isIOS) {
      await NativeAudioCapture._channel.invokeMethod<void>('stopPlayback');
    } else if (Platform.isLinux) {
      final p = _linuxPlayProc;
      _linuxPlayProc = null;
      p?.kill();
    }
  }
}
