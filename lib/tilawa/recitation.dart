// Recitation session shared by the reader:
// Android AudioRecord (JNI) or samples → Native C++ TilawaEngine (VAD + Fbank + ORT C API + CTC) →
// WordFollower, and how each word of the Mushaf should be shown while reciting.
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show ValueListenable, kDebugMode;
import 'package:flutter/material.dart';
import 'package:quran_memorization_helper/debug/mistake_clip_recorder.dart';
import 'package:quran_memorization_helper/models/settings.dart';
import 'package:quran_memorization_helper/quran_data/fifteen_line_indopak_layout.dart';
import 'package:quran_memorization_helper/quran_data/fifteen_line_uthmani_layout.dart';
import 'package:quran_memorization_helper/quran_data/page_layout_types.dart'
    as layout;
import 'package:quran_memorization_helper/quran_data/para_bounds.dart';
import 'package:quran_memorization_helper/quran_data/quran_text.dart';
import 'package:quran_memorization_helper/quran_data/sixteen_line_indopak_layout.dart';
import 'package:quran_memorization_helper/quran_data/surahs.dart';
import 'package:quran_memorization_helper/quran_data/thirteen_line_indopak_layout.dart';
import 'package:quran_memorization_helper/tilawa/follower.dart';
import 'package:quran_memorization_helper/tilawa/listener.dart';
import 'package:quran_memorization_helper/tilawa/model_files.dart';
import 'package:quran_memorization_helper/tilawa/native_engine.dart';

enum RecitationStatus { idle, loading, searching, following }

enum WordDisplay { normal, hidden, current, hinted }

/// A single word flagged during a recitation session (either as an
/// auto-detected mistake or manually revealed via the Hint button), expressed
/// in app Mushaf word numbering.
class RecitationFlaggedWord {
  final int ayahIdx;
  final int wordIdx;
  final bool isMistake;
  final bool isHint;
  final bool isManualMark;

  /// Optional 16 kHz mono PCM16 audio clip recorded around the moment this
  /// word was flagged/marked, for playback and optional bug-report export.
  final Int16List? audioClip;

  /// Optional live follower diagnostics captured with [audioClip] (temporary).
  final MistakeClipDiagnostics? diagnostics;

  /// Optional human-readable slip reason (e.g. 'Vowel slip', 'Letter slip')
  /// when flagged by the second-pass word verifier.
  final String? slipLabel;

  const RecitationFlaggedWord({
    required this.ayahIdx,
    required this.wordIdx,
    required this.isMistake,
    required this.isHint,
    this.isManualMark = false,
    this.audioClip,
    this.diagnostics,
    this.slipLabel,
  });

  @override
  bool operator ==(Object other) =>
      other is RecitationFlaggedWord &&
      other.ayahIdx == ayahIdx &&
      other.wordIdx == wordIdx &&
      other.isMistake == isMistake &&
      other.isHint == isHint &&
      other.isManualMark == isManualMark;

  @override
  int get hashCode =>
      Object.hash(ayahIdx, wordIdx, isMistake, isHint, isManualMark);

  @override
  String toString() =>
      'RecitationFlaggedWord(ayah: $ayahIdx, word: $wordIdx, mistake: $isMistake, hint: $isHint, manual: $isManualMark)';
}

/// Summary of session mistakes and manually hinted words captured when a
/// recitation session ends. Presented for user review before anything is added
/// to `ParaAyatModel`.
class RecitationSessionSummary {
  final List<RecitationFlaggedWord> items;

  const RecitationSessionSummary(this.items);

  bool get isEmpty => items.isEmpty;
  bool get isNotEmpty => items.isNotEmpty;
  int get mistakeCount => items.where((i) => i.isMistake).length;
  int get hintCount => items.where((i) => i.isHint).length;
  int get manualMarkCount => items.where((i) => i.isManualMark).length;
}

/// Shared loaded native engine, phoneme 5-gram reference index, and manifest.
class TilawaRuntimeResources {
  final NativeTilawaEngine engine;
  final Reference reference;
  final ModelManifest manifest;

  const TilawaRuntimeResources({
    required this.engine,
    required this.reference,
    required this.manifest,
  });
}

/// Handle returned by [Recitation.addRangeListener] for scoped line/page updates.
class RecitationRangeSubscription {
  final int minKey;
  final int maxKey;
  final VoidCallback _listener;
  RecitationRangeSubscription._(this.minKey, this.maxKey, this._listener);
}

class Recitation extends ChangeNotifier {
  static final Recitation instance = Recitation._();
  Recitation._();

  /// Whether native recitation following is supported on the current platform.
  static bool get isSupported =>
      Platform.isAndroid || Platform.isIOS || Platform.isLinux;

  final ValueNotifier<RecitationStatus> _statusNotifier = ValueNotifier(
    RecitationStatus.idle,
  );
  ValueListenable<RecitationStatus> get statusListenable => _statusNotifier;
  RecitationStatus get status => _statusNotifier.value;
  bool get active =>
      status == RecitationStatus.searching ||
      status == RecitationStatus.following;

  /// Why the last session stopped by itself, if it did; cleared when a session starts.
  final ValueNotifier<String?> _errorNotifier = ValueNotifier(null);
  ValueListenable<String?> get errorListenable => _errorNotifier;
  String? get error => _errorNotifier.value;
  set error(String? v) => _errorNotifier.value = v;

  final ValueNotifier<bool> _hideWordsNotifier = ValueNotifier(false);
  ValueListenable<bool> get hideWordsListenable => _hideWordsNotifier;
  bool get hideWords => _hideWordsNotifier.value;
  set hideWords(bool v) {
    if (v == _hideWordsNotifier.value) return;
    _hideWordsNotifier.value = v;
    if (active) {
      _notifyAllRangeListeners();
    }
    notifyListeners();
  }

  /// Current matched word position; changes only when the matched word moves.
  final ValueNotifier<WordPos?> _currentWordNotifier = ValueNotifier(null);
  ValueListenable<WordPos?> get currentWordListenable => _currentWordNotifier;

  /// Elapsed duration of the active recitation session, updated every second.
  final ValueNotifier<Duration> _elapsedNotifier = ValueNotifier(Duration.zero);
  ValueListenable<Duration> get elapsedListenable => _elapsedNotifier;
  Duration get elapsed => _elapsedNotifier.value;
  final Stopwatch _sessionStopwatch = Stopwatch();
  Timer? _elapsedTimer;

  /// Non-null when a finished recitation session had mistakes or hinted words
  /// waiting for user review. Cleared via [consumePendingReview] or on new start.
  final ValueNotifier<RecitationSessionSummary?> _pendingReviewNotifier =
      ValueNotifier(null);
  ValueListenable<RecitationSessionSummary?> get pendingReviewListenable =>
      _pendingReviewNotifier;

  RecitationSessionSummary? consumePendingReview() {
    final s = _pendingReviewNotifier.value;
    if (s != null) {
      _pendingReviewNotifier.value = null;
    }
    return s;
  }

  final List<RecitationRangeSubscription> _rangeListeners = [];

  /// Registers [listener] to be notified only when recitation display changes
  /// touch a Tilawa word key in `[minKey, maxKey]` (or on global visibility changes
  /// like session start/stop, initial lock, or toggling `hideWords`).
  RecitationRangeSubscription addRangeListener(
    int minKey,
    int maxKey,
    VoidCallback listener,
  ) {
    final sub = RecitationRangeSubscription._(minKey, maxKey, listener);
    _rangeListeners.add(sub);
    return sub;
  }

  void removeRangeListener(RecitationRangeSubscription sub) {
    _rangeListeners.remove(sub);
  }

  void _notifyAllRangeListeners() {
    if (_rangeListeners.isEmpty) return;
    for (final sub in List<RecitationRangeSubscription>.of(_rangeListeners)) {
      sub._listener();
    }
  }

  void _notifyRangeListenersForKeys(List<int> keys) {
    if (_rangeListeners.isEmpty || keys.isEmpty) return;
    for (final sub in List<RecitationRangeSubscription>.of(_rangeListeners)) {
      for (int i = 0; i < keys.length; i++) {
        final k = keys[i];
        if (k >= sub.minKey && k <= sub.maxKey) {
          sub._listener();
          break;
        }
      }
    }
  }

  ModelManifest? _manifest;
  NativeTilawaEngine? _engine;
  Reference? _reference;
  Future<void>? _loadFuture;
  int _sessionGen = 0;
  String? loadInfo;

  WordFollower? _follower;
  WordFollower? get follower => _follower;
  WordPos? get position => _follower?.current;

  /// Words before where the reciter was first found count as recited.
  int? _lockStartKey;

  /// Decoded phonemes of this session, for debugging.
  final StringBuffer phonemes = StringBuffer();

  /// Ticks on every processed inference step, for debug views; [notifyListeners] only fires when what's shown changes.
  final ValueNotifier<int> debugTick = ValueNotifier(0);

  Timer? _samplesTimer;
  Timer? _pauseVerifyTimer;
  Future<void>? _verifierLoadFuture;
  Future<void>? _verifierChain;
  final Map<int, Int16List> _mistakeClips = {};
  final Map<int, MistakeClipDiagnostics> _mistakeDiagnostics = {};
  final Set<(int, int)> _manualMarks = {};
  final Map<(int, int), Int16List> _manualMarkClips = {};
  final Map<(int, int), MistakeClipDiagnostics> _manualMarkDiagnostics = {};
  final List<Timer> _clipFollowupTimers = [];
  final TilawaMicSession _mic = TilawaMicSession();

  static int get _maxMistakeClips => enableMistakeClipReport ? 150 : 200;
  static int get _immediateClipSamples =>
      enableMistakeClipReport ? 16000 * 8 + 8000 : 16000 * 4 + 8000; // 8.5s / 4.5s
  static int get _followupClipSamples =>
      enableMistakeClipReport ? 16000 * 10 : 16000 * 5 + 8000; // 10s / 5.5s
  static Duration get _followupDelay => Duration(
    milliseconds: enableMistakeClipReport ? 1500 : 1200,
  );

  void _startElapsedTimer() {
    _elapsedTimer?.cancel();
    _sessionStopwatch
      ..reset()
      ..start();
    _elapsedNotifier.value = Duration.zero;
    _elapsedTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!active) {
        _stopElapsedTimer();
        return;
      }
      final nextSec = math.max(
        _elapsedNotifier.value.inSeconds + 1,
        _sessionStopwatch.elapsed.inSeconds,
      );
      _elapsedNotifier.value = Duration(seconds: nextSec);
    });
  }

  void _stopElapsedTimer() {
    _elapsedTimer?.cancel();
    _elapsedTimer = null;
    _sessionStopwatch
      ..stop()
      ..reset();
    if (_elapsedNotifier.value != Duration.zero) {
      _elapsedNotifier.value = Duration.zero;
    }
  }

  void _setStatus(RecitationStatus s) {
    final wasActive = active;
    _statusNotifier.value = s;
    final isNowActive = active;
    if (wasActive != isNowActive) {
      if (isNowActive) {
        _startElapsedTimer();
      } else {
        _stopElapsedTimer();
      }
      _notifyAllRangeListeners();
    }
    notifyListeners();
  }

  /// Ensures the native Tilawa engine, 5-gram [Reference], and [ModelManifest]
  /// are loaded in memory (reused across recitation following and voice search).
  Future<TilawaRuntimeResources> ensureRuntimeResources() async {
    await _ensureLoaded();
    return TilawaRuntimeResources(
      engine: _engine!,
      reference: _reference!,
      manifest: _manifest!,
    );
  }

  Future<void> _ensureLoaded() {
    if (_engine != null && _reference != null && _manifest != null) {
      return Future.value();
    }
    final pending = _loadFuture;
    if (pending != null) return pending;
    final future = _doLoad();
    _loadFuture = future;
    return future.whenComplete(() {
      if (_loadFuture == future) _loadFuture = null;
    });
  }

  Future<void> _doLoad() async {
    try {
      final sw = Stopwatch()..start();
      _manifest ??= await ModelManifest.loadLite();

      // Extract the bundled model (once on first use) in parallel with loading
      // the 5-gram Reference index on a background isolate.
      final refFuture =
          _reference != null
              ? Future.value(_reference!)
              : Reference.load(_manifest!.tokens, [
                for (int s = 0; s < 114; s++) toAbsoluteAyahOffset(s, 0),
              ]);
      final plan = await resolveModelLoadPlan(manifestId: _manifest!.id);

      final modelSw = Stopwatch()..start();
      try {
        _engine = await NativeTilawaEngine.create(
          modelPath: plan.loadPath,
          manifestJson: _manifest!.rawJson,
          optimizedOrtPath: plan.saveOrtPath,
          numThreads: 1,
          useXnnpack: false,
          vadEnabled: true,
        );
        if (plan.saveOrtPath != null) {
          await markOptimizedModelReady(
            manifestId: _manifest!.id,
            cleanupOnnxFile: plan.cleanupOnnxFile,
          );
        }
      } catch (_) {
        if (plan.saveOrtPath != null) rethrow;
        // Cached .ort failed (e.g. after an ORT upgrade); regenerate from .onnx.
        await clearOptimizedModelCache();
        final fallback = await resolveModelLoadPlan(manifestId: _manifest!.id);
        _engine = await NativeTilawaEngine.create(
          modelPath: fallback.loadPath,
          manifestJson: _manifest!.rawJson,
          optimizedOrtPath: fallback.saveOrtPath,
          numThreads: 1,
          useXnnpack: false,
          vadEnabled: true,
        );
        if (fallback.saveOrtPath != null) {
          await markOptimizedModelReady(
            manifestId: _manifest!.id,
            cleanupOnnxFile: fallback.cleanupOnnxFile,
          );
        }
      }
      modelSw.stop();
      _reference = await refFuture;
      sw.stop();

      loadInfo =
          '${_manifest!.id}; model ${modelSw.elapsedMilliseconds}ms, total ${sw.elapsedMilliseconds}ms';
    } catch (_) {
      _engine?.dispose();
      _engine = null;
      rethrow;
    }
  }

  Future<void> _ensureVerifierLoaded() async {
    final eng = _engine;
    if (eng == null || eng.verifierLoaded) return;
    final pending = _verifierLoadFuture;
    if (pending != null) return pending;
    final future = _doLoadVerifier(eng);
    _verifierLoadFuture = future;
    return future.whenComplete(() {
      if (_verifierLoadFuture == future) _verifierLoadFuture = null;
    });
  }

  Future<void> _doLoadVerifier(NativeTilawaEngine eng) async {
    final plan = await resolveVerifierLoadPlan();
    try {
      await eng.loadVerifier(
        modelPath: plan.loadPath,
        optimizedOrtPath: plan.saveOrtPath,
        numThreads: 1,
      );
      if (plan.saveOrtPath != null) {
        await markOptimizedVerifierReady(cleanupOnnxFile: plan.cleanupOnnxFile);
      }
    } catch (_) {
      if (plan.saveOrtPath != null) rethrow;
      await clearOptimizedVerifierCache();
      final fallback = await resolveVerifierLoadPlan();
      await eng.loadVerifier(
        modelPath: fallback.loadPath,
        optimizedOrtPath: fallback.saveOrtPath,
        numThreads: 1,
      );
      if (fallback.saveOrtPath != null) {
        await markOptimizedVerifierReady(
          cleanupOnnxFile: fallback.cleanupOnnxFile,
        );
      }
    }
  }

  Future<bool> _begin(
    int hintAyah, {
    required int sessionGen,
    int? hintEndAyah,
    bool vadEnabled = true,
  }) async {
    final wantVerifier =
        Settings.instance.enableMistakeDetection &&
        Settings.instance.enableWordVerifier;
    if (_engine == null ||
        _reference == null ||
        _manifest == null ||
        (wantVerifier && !_engine!.verifierLoaded)) {
      _setStatus(RecitationStatus.loading);
    }
    try {
      await _ensureLoaded();
      if (wantVerifier && sessionGen == _sessionGen) {
        await _ensureVerifierLoaded();
      }
    } catch (_) {
      if (status == RecitationStatus.loading) {
        _setStatus(RecitationStatus.idle);
      }
      rethrow;
    }
    if (sessionGen != _sessionGen) {
      if (status == RecitationStatus.loading) {
        _setStatus(RecitationStatus.idle);
      }
      return false;
    }
    _follower = WordFollower(
      _reference!,
      _manifest!.tokens,
      hintAyah: hintAyah,
      hintEndAyah: hintEndAyah,
      enableMistakeDetection: Settings.instance.enableMistakeDetection,
    );
    _lockStartKey = null;
    _currentWordNotifier.value = null;
    _pendingReviewNotifier.value = null;
    _clearMistakeClips();
    error = null;
    phonemes.clear();
    _engine!.start(
      onStep: _onNativeStep,
      onError: (msg) {
        error = msg;
        stop();
      },
      vadEnabled: vadEnabled,
    );
    _setStatus(RecitationStatus.searching);
    return true;
  }

  /// Starts listening to the microphone. Throws if there's no permission or the model can't load.
  Future<void> startMic({required int hintAyah, int? hintEndAyah}) async {
    if (active || status == RecitationStatus.loading) return;
    final gen = ++_sessionGen;
    await TilawaMicSession.ensurePermission();
    if (gen != _sessionGen) return;
    final started = await _begin(
      hintAyah,
      sessionGen: gen,
      hintEndAyah: hintEndAyah,
      vadEnabled: true,
    );
    if (!started || gen != _sessionGen) return;
    try {
      await _mic.start(
        engine: _engine!,
        shouldContinue: () => active && gen == _sessionGen,
        onInterrupted: (_) {
          stop();
        },
        onError: (msg) {
          error = msg;
          stop();
        },
      );
    } catch (e) {
      if (gen == _sessionGen) await stop();
      rethrow;
    }
  }

  /// Plays 16 kHz samples through the native C++ engine in real time, 40 ms at a time.
  Future<void> startSamples(
    Float32List samples, {
    required int hintAyah,
    int? hintEndAyah,
    bool vadEnabled = false,
  }) async {
    if (active || status == RecitationStatus.loading) return;
    final gen = ++_sessionGen;
    final started = await _begin(
      hintAyah,
      sessionGen: gen,
      hintEndAyah: hintEndAyah,
      vadEnabled: vadEnabled,
    );
    if (!started || gen != _sessionGen) return;
    int off = 0;
    _samplesTimer = Timer.periodic(const Duration(milliseconds: 40), (t) {
      if (!active || _engine == null) {
        t.cancel();
        _samplesTimer = null;
        return;
      }
      final end = (off + 640).clamp(0, samples.length);
      _engine!.pushFloat(Float32List.sublistView(samples, off, end));
      off = end;
      if (off >= samples.length) {
        t.cancel();
        _samplesTimer = null;
      }
    });
  }

  /// Builds a deduplicated, Quran-ordered summary of all mistakes, hinted
  /// words, and (when clip reporting is enabled) manually marked words from
  /// [follower], mapped into app Mushaf word indices.
  static RecitationSessionSummary buildSessionSummary(
    WordFollower follower, {
    Map<int, Int16List>? clips,
    Map<int, MistakeClipDiagnostics>? diagnostics,
    Set<(int, int)>? manualMarks,
    Map<(int, int), Int16List>? manualMarkClips,
    Map<(int, int), MistakeClipDiagnostics>? manualMarkDiagnostics,
  }) {
    final merged =
        <(int, int), (
          bool isMistake,
          bool isHint,
          bool isManualMark,
          Int16List? clip,
          MistakeClipDiagnostics? diag,
          String? slipLabel,
        )>{};
    final hasQuranText = QuranText.instance.ayahCount() > 0;

    void record(int tilawaKey, {required bool isMistake, required bool isHint}) {
      final ayah = tilawaKey ~/ 1000;
      final tilawaWord = tilawaKey % 1000;
      if (ayah < 0 || ayah >= 6236 || tilawaWord < 0) return;
      final appWord = appWordIndex(ayah, tilawaWord);
      if (hasQuranText &&
          !QuranText.instance.ayahContainsWordIndex(ayah, appWord)) {
        return;
      }
      final prev = merged[(ayah, appWord)];
      final clip = prev?.$4 ?? clips?[tilawaKey];
      final diag = prev?.$5 ?? diagnostics?[tilawaKey];
      final slipLabel = prev?.$6 ?? follower.slipLabels[tilawaKey];
      merged[(ayah, appWord)] = (
        (prev?.$1 ?? false) || isMistake,
        (prev?.$2 ?? false) || isHint,
        prev?.$3 ?? false,
        clip,
        diag,
        slipLabel,
      );
    }

    for (final k in follower.mistakes) {
      record(k, isMistake: true, isHint: false);
    }
    for (final k in follower.hinted) {
      record(k, isMistake: false, isHint: true);
    }
    if (manualMarks != null) {
      for (final key in manualMarks) {
        final (ayah, appWord) = key;
        if (ayah < 0 || ayah >= 6236 || appWord < 0) continue;
        if (hasQuranText &&
            !QuranText.instance.ayahContainsWordIndex(ayah, appWord)) {
          continue;
        }
        final prev = merged[key];
        final clip = prev?.$4 ?? manualMarkClips?[key];
        final diag = prev?.$5 ?? manualMarkDiagnostics?[key];
        merged[key] = (
          prev?.$1 ?? false,
          prev?.$2 ?? false,
          true,
          clip,
          diag,
          prev?.$6,
        );
      }
    }

    final keys = merged.keys.toList()
      ..sort((a, b) {
        final c = a.$1.compareTo(b.$1);
        return c != 0 ? c : a.$2.compareTo(b.$2);
      });

    return RecitationSessionSummary([
      for (final key in keys)
        RecitationFlaggedWord(
          ayahIdx: key.$1,
          wordIdx: key.$2,
          isMistake: merged[key]!.$1,
          isHint: merged[key]!.$2,
          isManualMark: merged[key]!.$3,
          audioClip: merged[key]!.$4,
          diagnostics: merged[key]!.$5,
          slipLabel: merged[key]!.$6,
        ),
    ]);
  }

  void _clearMistakeClips() {
    for (final t in _clipFollowupTimers) {
      t.cancel();
    }
    _clipFollowupTimers.clear();
    _mistakeClips.clear();
    _mistakeDiagnostics.clear();
    _manualMarks.clear();
    _manualMarkClips.clear();
    _manualMarkDiagnostics.clear();
  }

  MistakeClipDiagnostics? _snapshotDiagnostics({
    required String source,
    required int tilawaWordIdx,
    String? detectorTrigger,
  }) {
    if (!enableMistakeClipReport) return null;
    final f = _follower;
    if (f == null) return null;
    final tokens = _manifest?.tokens;
    final recentIds = f.recentObservedPhonemes(80);
    final sb = StringBuffer();
    if (tokens != null) {
      for (final id in recentIds) {
        if (id >= 1 && id <= tokens.length) {
          sb.write(tokens[id - 1]);
        }
      }
    }
    final cur = f.current;
    return MistakeClipDiagnostics(
      source: source,
      detectorTrigger: detectorTrigger,
      tilawaWordIdx: tilawaWordIdx,
      followerAyahIdx: cur?.ayah,
      followerWordIdx: cur?.word,
      followerLocked: f.locked,
      lastCost: f.lastCost,
      hintAyah: f.hintAyah,
      hintEndAyah: f.hintEndAyah,
      recentPhonemes: sb.toString(),
      modelId: _manifest?.id,
      capturedAt: DateTime.now(),
    );
  }

  /// Records a word manually marked by the user while recitation is active
  /// (captures a False Negative clip for temporary model improvement).
  void recordManualMark(int ayahIdx, int wordIdx, {Int16List? debugClip}) {
    if (!enableMistakeClipReport || !active) return;
    final key = (ayahIdx, wordIdx);
    _manualMarks.add(key);
    final tilawaKey = tilawaKeys(ayahIdx, wordIdx).first;
    final diag = _snapshotDiagnostics(
      source: 'manual_mark',
      tilawaWordIdx: tilawaKey % 1000,
    );
    if (diag != null) {
      _manualMarkDiagnostics[key] = diag;
    }
    if (debugClip != null) {
      _manualMarkClips[key] = debugClip;
      return;
    }
    final eng = _engine;
    if (eng == null) return;
    if (_mistakeClips.length + _manualMarkClips.length >= _maxMistakeClips) {
      return;
    }
    final immediate = eng.copyRecentPcm16(_immediateClipSamples);
    if (immediate.isNotEmpty) {
      _manualMarkClips[key] = immediate;
    }
    late final Timer t;
    t = Timer(_followupDelay, () {
      _clipFollowupTimers.remove(t);
      final curEng = _engine;
      if (!active || curEng == null || !_manualMarks.contains(key)) return;
      final extended = curEng.copyRecentPcm16(_followupClipSamples);
      if (extended.isNotEmpty) {
        _manualMarkClips[key] = extended;
      }
    });
    _clipFollowupTimers.add(t);
  }

  void _captureClipsForNewMistakes(Set<int> mistakes) {
    final eng = _engine;
    final f = _follower;
    if (eng == null || mistakes.isEmpty) return;
    for (final k in mistakes) {
      if (_mistakeClips.containsKey(k)) continue;
      if (_mistakeClips.length + _manualMarkClips.length >= _maxMistakeClips) {
        break;
      }
      final immediate = eng.copyRecentPcm16(_immediateClipSamples);
      if (immediate.isEmpty) continue;
      _mistakeClips[k] = immediate;
      final diag = _snapshotDiagnostics(
        source: 'auto_mistake',
        tilawaWordIdx: k % 1000,
        detectorTrigger: f?.mistakeTriggers[k],
      );
      if (diag != null) {
        _mistakeDiagnostics[k] = diag;
      }
      late final Timer t;
      t = Timer(_followupDelay, () {
        _clipFollowupTimers.remove(t);
        final curEng = _engine;
        final curFollower = _follower;
        if (!active ||
            curEng == null ||
            curFollower == null ||
            !curFollower.mistakes.contains(k)) {
          return;
        }
        final extended = curEng.copyRecentPcm16(_followupClipSamples);
        if (extended.isNotEmpty) {
          _mistakeClips[k] = extended;
        }
      });
      _clipFollowupTimers.add(t);
    }
  }

  void _enqueuePendingVerifierSites(WordFollower follower, int sessionGen) {
    if (follower.pendingVerifierSites.isEmpty) return;
    final sites = List<CompletedWordSite>.of(follower.pendingVerifierSites);
    follower.pendingVerifierSites.clear();
    final eng = _engine;
    if (!Settings.instance.enableMistakeDetection ||
        !Settings.instance.enableWordVerifier ||
        eng == null ||
        !eng.verifierLoaded) {
      return;
    }
    for (final site in sites) {
      late final Future<void> next;
      next = (_verifierChain ?? Future<void>.value()).then((_) async {
        if (sessionGen != _sessionGen || _follower != follower) return;
        if (follower.mistakes.contains(site.wordKey) ||
            follower.hinted.contains(site.wordKey)) {
          return;
        }
        final hintSub =
            site.streamingShortVowelSubs.isNotEmpty
                ? site.streamingShortVowelSubs.first
                : null;
        final res = await eng.verifyWord(
          cropStartFrame40: site.cropStartFrame40,
          cropEndFrame40: site.cropEndFrame40,
          targetIds: site.targetIds,
          curStart: site.curStart,
          curLen: site.curLen,
          pausedAfter: site.pausedAfter,
          checkConsonants: Settings.instance.enableSimilarLetterCheck,
          hintCi: hintSub?.$1 ?? -1,
          hintObsId: hintSub?.$3 ?? -1,
        );
        if (sessionGen != _sessionGen || _follower != follower) return;
        if (res.isSlip) {
          final trigger = 'verifier:${res.slipClass.triggerSuffix}';
          final label =
              _manifest != null
                  ? res.formatLabel(_manifest!.tokens)
                  : res.slipClass.displayLabel;
          if (follower.recordVerifierSlip(
            site.wordKey,
            trigger,
            label: label,
          )) {
            _captureClipsForNewMistakes(follower.mistakes);
            _notifyRangeListenersForKeys(follower.lastChangedKeys);
            notifyListeners();
          }
        }
      }).whenComplete(() {
        if (_verifierChain == next) _verifierChain = null;
      });
      _verifierChain = next;
    }
  }

  Future<RecitationSessionSummary?> stop({bool emitReview = true}) async {
    final stoppingGen = _sessionGen;
    _samplesTimer?.cancel();
    _samplesTimer = null;
    _pauseVerifyTimer?.cancel();
    _pauseVerifyTimer = null;
    await _mic.stop();
    _engine?.stop();
    final follower = _follower;
    if (follower != null) {
      follower.flushPendingVerification();
      _captureClipsForNewMistakes(follower.mistakes);
      _enqueuePendingVerifierSites(follower, stoppingGen);
      final pendingVerify = _verifierChain;
      if (pendingVerify != null) {
        await pendingVerify;
      }
    }
    _sessionGen++;
    final summary =
        follower != null
            ? buildSessionSummary(
              follower,
              clips: _mistakeClips,
              diagnostics: _mistakeDiagnostics,
              manualMarks: _manualMarks,
              manualMarkClips: _manualMarkClips,
              manualMarkDiagnostics: _manualMarkDiagnostics,
            )
            : null;
    _clearMistakeClips();
    _follower = null;
    _lockStartKey = null;
    _currentWordNotifier.value = null;
    if (status != RecitationStatus.idle) _setStatus(RecitationStatus.idle);
    if (emitReview && summary != null && summary.isNotEmpty) {
      _pendingReviewNotifier.value = summary;
    }
    return summary;
  }

  void _applyFollowerIds(List<int> ids, {List<int>? frames}) {
    final f = _follower;
    if (!active || f == null) return;
    final changed = f.push(ids, frames: frames);
    if (f.locked && status == RecitationStatus.searching) {
      final p = f.current!;
      _lockStartKey = WordFollower.wordKey(p.ayah, p.basmala ? 0 : p.word);
      _statusNotifier.value = RecitationStatus.following;
      _currentWordNotifier.value = p;
      _notifyAllRangeListeners();
      notifyListeners();
    } else if (!f.locked && status == RecitationStatus.following) {
      // Fresh lock stalled immediately and auto-unlocked back to searching.
      _lockStartKey = null;
      _currentWordNotifier.value = null;
      _statusNotifier.value = RecitationStatus.searching;
      _notifyAllRangeListeners();
      notifyListeners();
    } else if (changed) {
      _currentWordNotifier.value = f.current;
      _notifyRangeListenersForKeys(f.lastChangedKeys);
      notifyListeners();
    }
    debugTick.value++;
  }

  /// Starts a test recitation session backed by [follower] without native audio/ORT.
  @visibleForTesting
  void debugStartWithFollower(WordFollower follower) {
    _follower = follower;
    _lockStartKey = null;
    _currentWordNotifier.value = null;
    _pendingReviewNotifier.value = null;
    _clearMistakeClips();
    error = null;
    _setStatus(RecitationStatus.searching);
  }

  /// Pushes decoded phoneme token IDs directly into the active follower in tests.
  @visibleForTesting
  void debugPushPhonemes(List<int> ids, {List<int>? frames}) {
    _applyFollowerIds(ids, frames: frames);
  }

  void _onNativeStep(NativeStepEvent ev) {
    final f = _follower;
    final m = _manifest;
    if (!active || f == null || m == null) return;

    final tokens = m.tokens;
    final wbId = m.wordBoundaryId;
    final foreignId = m.foreignId;
    final ids = <int>[];
    final frames = <int>[];
    for (final p in ev.phonemes) {
      if (kDebugMode && p.id >= 1 && p.id <= tokens.length) {
        if (phonemes.length >= 4096) phonemes.clear();
        phonemes.write(tokens[p.id - 1]);
      }
      if (p.id != wbId && p.id != foreignId) {
        ids.add(p.id);
        frames.add(p.frame);
      }
    }

    final prevMistakeCount = f.mistakes.length;
    _applyFollowerIds(ids, frames: frames);
    if (f.mistakes.length > prevMistakeCount) {
      _captureClipsForNewMistakes(f.mistakes);
    }
    _enqueuePendingVerifierSites(f, _sessionGen);

    // Schedule a brief pause verification (~400ms of silence) so a mistake on
    // the final word of an ayah highlights immediately when the reciter pauses
    // instead of waiting until they start the next ayah.
    if (ids.isNotEmpty && f.locked && f.enableMistakeDetection) {
      _pauseVerifyTimer?.cancel();
      final gen = _sessionGen;
      _pauseVerifyTimer = Timer(const Duration(milliseconds: 400), () {
        final curFollower = _follower;
        if (!active ||
            curFollower == null ||
            !curFollower.locked ||
            gen != _sessionGen) {
          return;
        }
        if (curFollower.verifyAtPause()) {
          _captureClipsForNewMistakes(curFollower.mistakes);
          _notifyRangeListenersForKeys(curFollower.lastChangedKeys);
          notifyListeners();
        }
        _enqueuePendingVerifierSites(curFollower, gen);
      });
    }
  }

  /// Manually reveals the next unrevealed word as a hint (shown in red) and
  /// notifies only the line containing it. Returns the hinted [WordPos] (in
  /// Tilawa word numbering), or null if not currently following.
  WordPos? revealNextHint() {
    final f = _follower;
    if (!active || f == null || !f.locked) return null;
    final pos = f.revealNextHint();
    if (pos == null) return null;
    // 37:130: Tilawa splits إِلْ يَاسِينَ into two words (indices 2 and 3); mark
    // both keys so a second Hint tap advances to the following Mushaf word.
    if (pos.ayah == _ilYaseen && pos.word == 2) {
      final k3 = WordFollower.wordKey(pos.ayah, 3);
      f.hinted.add(k3);
      f.revealed.add(k3);
      f.lastChangedKeys.add(k3);
    }
    if (enableMistakeClipReport) {
      final eng = _engine;
      final hk = WordFollower.wordKey(pos.ayah, pos.word);
      if (eng != null &&
          !_mistakeClips.containsKey(hk) &&
          _mistakeClips.length + _manualMarkClips.length < _maxMistakeClips) {
        final immediate = eng.copyRecentPcm16(_immediateClipSamples);
        if (immediate.isNotEmpty) {
          _mistakeClips[hk] = immediate;
          final diag = _snapshotDiagnostics(
            source: 'hint',
            tilawaWordIdx: pos.word,
          );
          if (diag != null) {
            _mistakeDiagnostics[hk] = diag;
          }
        }
      }
    }
    _notifyRangeListenersForKeys(f.lastChangedKeys);
    notifyListeners();
    return pos;
  }

  /// Converts a Tilawa word index into the app's Mushaf word index.
  static int appWordIndex(int ayah, int tilawaWord) {
    if (ayah == _ilYaseen && tilawaWord >= 3) return tilawaWord - 1;
    return tilawaWord;
  }

  /// How the reader should show word `word` (the app's word index) of absolute ayah `ayah`.
  WordDisplay wordDisplay(int ayah, int word) {
    final f = _follower;
    if (!active || f == null) return WordDisplay.normal;
    final keys = tilawaKeys(ayah, word);
    final isFlagged =
        keys.any(f.hinted.contains) || keys.any(f.mistakes.contains);
    final pos = f.current;
    if (pos != null &&
        !pos.basmala &&
        keys.contains(WordFollower.wordKey(pos.ayah, pos.word))) {
      return isFlagged ? WordDisplay.hinted : WordDisplay.current;
    }
    if (isFlagged) return WordDisplay.hinted;
    if (!hideWords) return WordDisplay.normal;
    if (keys.any(f.revealed.contains)) return WordDisplay.normal;
    final start = _lockStartKey;
    if (start != null && keys.first < start) return WordDisplay.normal;
    return WordDisplay.hidden;
  }

  // 37:130: Tilawa splits إِلْ يَاسِينَ into two words; the app's text has one.
  static final int _ilYaseen = toAbsoluteAyahOffset(36, 129);

  static List<int> tilawaKeys(int ayah, int word) {
    if (ayah == _ilYaseen && word >= 2) {
      return word == 2
          ? [WordFollower.wordKey(ayah, 2), WordFollower.wordKey(ayah, 3)]
          : [WordFollower.wordKey(ayah, word + 1)];
    }
    return [WordFollower.wordKey(ayah, word)];
  }
}

List<layout.Page> _pagesFor(Mushaf m) => switch (m) {
  Mushaf.Indopak16Line => pages16Indopak,
  Mushaf.Uthmani15Line => pages15Uthmani,
  Mushaf.Indopak15Line => pages15Indopak,
  Mushaf.Indopak13Line => pages13Indopak,
};

layout.Line? _firstAyahLine(layout.Page p) {
  for (final l in p.lines) {
    if (l.ayahIdx >= 0) return l;
  }
  return null;
}

/// Page index of word `word` (Tilawa's word index) of absolute ayah `ayah` in the current Mushaf.
int pageForWord(int ayah, int word) {
  final m = Settings.instance.mushaf;
  final pages = _pagesFor(m);
  if (ayah == Recitation._ilYaseen && word >= 3) word -= 1;
  // Binary search for the last page whose first ayah line starts at or before
  // `(ayah, word)`. Using binary search directly over page boundaries avoids
  // `getPageForAyah` jumping to the next page when an ayah splits across pages.
  int lo = 0;
  int hi = pages.length - 1;
  int ans = 0;
  while (lo <= hi) {
    final mid = (lo + hi) >> 1;
    final first = _firstAyahLine(pages[mid]);
    if (first == null) {
      hi = mid - 1;
      continue;
    }
    if (first.ayahIdx < ayah ||
        (first.ayahIdx == ayah && first.wordStartInAyahIdx <= word)) {
      ans = mid;
      lo = mid + 1;
    } else {
      hi = mid - 1;
    }
  }
  return ans;
}

/// Formats a recitation duration as `MM:SS`, or `H:MM:SS` once >= 1 hour.
String formatRecitationDuration(Duration d) {
  final totalSeconds = d.inSeconds < 0 ? 0 : d.inSeconds;
  final hours = totalSeconds ~/ 3600;
  final minutes = (totalSeconds % 3600) ~/ 60;
  final seconds = totalSeconds % 60;
  final mm = minutes.toString().padLeft(2, '0');
  final ss = seconds.toString().padLeft(2, '0');
  if (hours > 0) {
    return '$hours:$mm:$ss';
  }
  return '$mm:$ss';
}

/// The style a word gets while reciting; null for normal.
TextStyle? recitationWordStyle(WordDisplay d, ThemeData theme) {
  final dark = theme.brightness == Brightness.dark;
  return switch (d) {
    WordDisplay.normal => null,
    WordDisplay.current => TextStyle(
      backgroundColor: theme.colorScheme.primaryContainer,
      color: theme.colorScheme.onPrimaryContainer,
    ),
    // Session hints/mistakes use amber/orange so they remain visually distinct
    // from saved red mistakes in ParaAyatModel.
    WordDisplay.hinted => TextStyle(
      color: dark ? Colors.amber.shade300 : Colors.orange.shade900,
      backgroundColor:
          dark ? Colors.orange.withAlpha(80) : Colors.orange.shade100,
    ),
    // Transparent keeps the word's width, so lines don't reflow as words appear.
    WordDisplay.hidden => const TextStyle(
      color: Colors.transparent,
      backgroundColor: Colors.transparent,
    ),
  };
}
