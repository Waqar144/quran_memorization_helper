// Recitation session shared by the reader:
// Android AudioRecord (JNI) or samples → Native C++ TilawaEngine (VAD + Fbank + ORT C API + CTC) →
// WordFollower, and how each word of the Mushaf should be shown while reciting.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:quran_memorization_helper/models/settings.dart';
import 'package:quran_memorization_helper/quran_data/fifteen_line_indopak_layout.dart';
import 'package:quran_memorization_helper/quran_data/fifteen_line_uthmani_layout.dart';
import 'package:quran_memorization_helper/quran_data/page_layout_types.dart'
    as layout;
import 'package:quran_memorization_helper/quran_data/para_bounds.dart';
import 'package:quran_memorization_helper/quran_data/sixteen_line_indopak_layout.dart';
import 'package:quran_memorization_helper/quran_data/surahs.dart';
import 'package:quran_memorization_helper/quran_data/thirteen_line_indopak_layout.dart';
import 'package:quran_memorization_helper/tilawa/follower.dart';
import 'package:quran_memorization_helper/tilawa/listener.dart';
import 'package:quran_memorization_helper/tilawa/model_files.dart';
import 'package:quran_memorization_helper/tilawa/native_engine.dart';

enum RecitationStatus { idle, loading, searching, following }

enum WordDisplay { normal, hidden, current, hinted }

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
  bool _micActive = false;

  void _setStatus(RecitationStatus s) {
    final wasActive = active;
    _statusNotifier.value = s;
    final isNowActive = active;
    if (wasActive != isNowActive) {
      _notifyAllRangeListeners();
    }
    notifyListeners();
  }

  Future<void> _ensureLoaded() async {
    if (_engine != null && _reference != null) return;
    _setStatus(RecitationStatus.loading);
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
      final modelPath = (await ensureModelFile()).path;

      final modelSw = Stopwatch()..start();
      _engine = await NativeTilawaEngine.create(
        modelPath: modelPath,
        manifestJson: _manifest!.rawJson,
        numThreads: 1,
        useXnnpack: false,
        vadEnabled: true,
      );
      modelSw.stop();
      _reference = await refFuture;
      sw.stop();

      loadInfo =
          '${_manifest!.id}; model ${modelSw.elapsedMilliseconds}ms, total ${sw.elapsedMilliseconds}ms';
    } catch (_) {
      _engine?.dispose();
      _engine = null;
      _setStatus(RecitationStatus.idle);
      rethrow;
    }
  }

  Future<void> _begin(
    int hintAyah, {
    int? hintEndAyah,
    bool vadEnabled = true,
  }) async {
    await _ensureLoaded();
    _follower = WordFollower(
      _reference!,
      _manifest!.tokens,
      hintAyah: hintAyah,
      hintEndAyah: hintEndAyah,
      enableMistakeDetection: Settings.instance.enableMistakeDetection,
    );
    _lockStartKey = null;
    _currentWordNotifier.value = null;
    error = null;
    phonemes.clear();
    _engine!.start(onStep: _onNativeStep, vadEnabled: vadEnabled);
    _setStatus(RecitationStatus.searching);
  }

  /// Starts listening to the microphone. Throws if there's no permission or the model can't load.
  Future<void> startMic({required int hintAyah, int? hintEndAyah}) async {
    if (active) return;
    if (Platform.isAndroid) {
      var granted = await NativeAudioCapture.hasPermission();
      if (!granted) {
        granted = await NativeAudioCapture.requestPermission();
      }
      if (!granted) {
        throw 'No microphone permission';
      }
    } else {
      throw 'Microphone capture is only supported on Android';
    }
    await _begin(hintAyah, hintEndAyah: hintEndAyah, vadEnabled: true);
    try {
      await NativeAudioCapture.start(
        engineHandle: _engine!.handleAddress,
        onInterrupted: (_) {
          // Android already stopped AudioRecord when audio focus was lost;
          // mirror that cleanly into the Dart engine + UI state.
          _micActive = false;
          stop();
        },
      );
      _micActive = true;
    } catch (e) {
      await stop();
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
    if (active) return;
    await _begin(hintAyah, hintEndAyah: hintEndAyah, vadEnabled: vadEnabled);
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

  Future<void> stop() async {
    _samplesTimer?.cancel();
    _samplesTimer = null;
    if (_micActive) {
      _micActive = false;
      await NativeAudioCapture.stop();
    }
    _engine?.stop();
    _follower = null;
    _lockStartKey = null;
    _currentWordNotifier.value = null;
    if (status != RecitationStatus.idle) _setStatus(RecitationStatus.idle);
  }

  void _applyFollowerIds(List<int> ids) {
    final f = _follower;
    if (!active || f == null) return;
    final changed = f.push(ids);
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
    error = null;
    _setStatus(RecitationStatus.searching);
  }

  /// Pushes decoded phoneme token IDs directly into the active follower in tests.
  @visibleForTesting
  void debugPushPhonemes(List<int> ids) {
    _applyFollowerIds(ids);
  }

  void _onNativeStep(NativeStepEvent ev) {
    final f = _follower;
    final m = _manifest;
    if (!active || f == null || m == null) return;

    final tokens = m.tokens;
    final wbId = m.wordBoundaryId;
    final foreignId = m.foreignId;
    final ids = <int>[];
    for (final p in ev.phonemes) {
      if (p.id >= 1 && p.id <= tokens.length) {
        phonemes.write(tokens[p.id - 1]);
      }
      if (p.id != wbId && p.id != foreignId) {
        ids.add(p.id);
      }
    }

    _applyFollowerIds(ids);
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
    final pos = f.current;
    if (pos != null &&
        !pos.basmala &&
        keys.contains(WordFollower.wordKey(pos.ayah, pos.word))) {
      return keys.any(f.hinted.contains)
          ? WordDisplay.hinted
          : WordDisplay.current;
    }
    if (keys.any(f.hinted.contains)) return WordDisplay.hinted;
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
  int p = getPageForAyah(ayah, m).clamp(0, pages.length - 1);
  while (p + 1 < pages.length) {
    final first = _firstAyahLine(pages[p + 1]);
    if (first == null) break;
    if (first.ayahIdx < ayah ||
        (first.ayahIdx == ayah && first.wordStartInAyahIdx <= word)) {
      p++;
    } else {
      break;
    }
  }
  return p;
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
