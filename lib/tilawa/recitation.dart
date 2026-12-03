// Recitation session shared by the reader and the Tilawa test page: microphone (or samples) → phoneme listener →
// word follower, and how each word of the Mushaf should be shown while reciting.
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_onnxruntime/flutter_onnxruntime.dart';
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
import 'package:record/record.dart';

enum RecitationStatus { idle, downloading, loading, searching, following }

enum WordDisplay { normal, hidden, current, hinted }

class Recitation extends ChangeNotifier {
  static final Recitation instance = Recitation._();
  Recitation._();

  RecitationStatus _status = RecitationStatus.idle;
  RecitationStatus get status => _status;
  bool get active =>
      _status == RecitationStatus.searching ||
      _status == RecitationStatus.following;

  /// Model download progress in [0, 1] while downloading.
  double? downloadProgress;

  /// Why the last session stopped by itself, if it did; cleared when a session starts.
  String? error;

  bool _hideWords = false;
  bool get hideWords => _hideWords;
  set hideWords(bool v) {
    if (v == _hideWords) return;
    _hideWords = v;
    notifyListeners();
  }

  ModelManifest? _manifest;
  OrtSession? _session;
  Reference? _reference;
  String? loadInfo;

  PhonemeListener? _listener;
  WordFollower? _follower;
  PhonemeListener? get listener => _listener;
  WordFollower? get follower => _follower;
  WordPos? get position => _follower?.current;

  /// Words before where the reciter was first found count as recited.
  int? _lockStartKey;

  /// Decoded phonemes of this session, for debugging.
  final StringBuffer phonemes = StringBuffer();

  /// Ticks on every processed audio batch, for debug views; [notifyListeners] only fires when what's shown changes.
  final ValueNotifier<int> debugTick = ValueNotifier(0);

  final AudioRecorder _recorder = AudioRecorder();
  StreamSubscription<Uint8List>? _micSub;
  int? _oddByte;
  Timer? _samplesTimer;

  final List<Float32List> _pending = [];
  int _pendingSamples = 0;
  bool _busy = false;

  void _setStatus(RecitationStatus s) {
    _status = s;
    notifyListeners();
  }

  Future<bool> modelPresent() => modelPresentOnDisk();

  Future<void> downloadModel() async {
    _setStatus(RecitationStatus.downloading);
    downloadProgress = 0;
    try {
      await downloadModelFile((p) {
        downloadProgress = p;
        notifyListeners();
      });
    } finally {
      downloadProgress = null;
      _setStatus(RecitationStatus.idle);
    }
  }

  Future<void> _ensureLoaded() async {
    if (_session != null) return;
    _setStatus(RecitationStatus.loading);
    try {
      final sw = Stopwatch()..start();
      _manifest = await ModelManifest.loadLite();
      _session = await OnnxRuntime().createSession(
        (await modelFile()).path,
        options: OrtSessionOptions(intraOpNumThreads: 2),
      );
      final modelMs = sw.elapsedMilliseconds;
      _reference = await Reference.load(_manifest!.tokens, [
        for (int s = 0; s < 114; s++) toAbsoluteAyahOffset(s, 0),
      ]);
      loadInfo =
          '${_manifest!.id}; model ${modelMs}ms, total ${sw.elapsedMilliseconds}ms';
    } catch (_) {
      _session = null;
      _setStatus(RecitationStatus.idle);
      rethrow;
    }
  }

  Future<void> _begin(int hintAyah) async {
    await _ensureLoaded();
    await _listener?.dispose();
    _listener = await PhonemeListener.create(_manifest!, _session!);
    _follower = WordFollower(
      _reference!,
      _manifest!.tokens,
      hintAyah: hintAyah,
    );
    _lockStartKey = null;
    error = null;
    phonemes.clear();
    _pending.clear();
    _pendingSamples = 0;
    _oddByte = null;
    _setStatus(RecitationStatus.searching);
  }

  /// Starts listening to the microphone. Throws if there's no permission or the model can't load.
  Future<void> startMic({required int hintAyah}) async {
    if (active) return;
    if (!await _recorder.hasPermission()) {
      throw 'No microphone permission';
    }
    await _begin(hintAyah);
    final stream = await _recorder.startStream(
      const RecordConfig(
        encoder: AudioEncoder.pcm16bits,
        sampleRate: 16000,
        numChannels: 1,
      ),
    );
    _micSub = stream.listen(_onPcmBytes);
  }

  /// Plays 16 kHz samples through the session in real time, 100 ms at a time, like a microphone.
  Future<void> startSamples(
    Float32List samples, {
    required int hintAyah,
  }) async {
    if (active) return;
    await _begin(hintAyah);
    int off = 0;
    _samplesTimer = Timer.periodic(const Duration(milliseconds: 100), (t) {
      final end = (off + 1600).clamp(0, samples.length);
      _enqueue(Float32List.sublistView(samples, off, end));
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
    await _micSub?.cancel();
    _micSub = null;
    if (await _recorder.isRecording()) await _recorder.stop();
    _pending.clear();
    _pendingSamples = 0;
    _follower = null;
    if (_status != RecitationStatus.idle) _setStatus(RecitationStatus.idle);
  }

  void _onPcmBytes(Uint8List bytes) {
    // PCM16 little-endian; a chunk can end in the middle of a sample.
    final b = BytesBuilder(copy: false);
    if (_oddByte != null) b.addByte(_oddByte!);
    b.add(bytes);
    final all = b.takeBytes();
    final n = all.length ~/ 2;
    _oddByte = all.length.isOdd ? all.last : null;
    final data = ByteData.sublistView(all);
    final f = Float32List(n);
    for (int i = 0; i < n; i++) {
      f[i] = data.getInt16(i * 2, Endian.little) / 32768.0;
    }
    _enqueue(f);
  }

  void _enqueue(Float32List f) {
    _pending.add(f);
    _pendingSamples += f.length;
    _pump();
  }

  Future<void> _pump() async {
    if (_busy) return;
    _busy = true;
    try {
      while (_pending.isNotEmpty && active) {
        final all = Float32List(_pendingSamples);
        int o = 0;
        for (final p in _pending) {
          all.setAll(o, p);
          o += p.length;
        }
        _pending.clear();
        _pendingSamples = 0;
        final ph = await _listener!.push(all);
        final f = _follower;
        if (f == null) break; // stopped meanwhile
        final tokens = _manifest!.tokens;
        for (final p in ph) {
          phonemes.write(tokens[p.id - 1]);
        }
        // Word boundaries and `foreign` aren't in the expected phonemes.
        final ids = [
          for (final p in ph)
            if (tokens[p.id - 1] != '|' && tokens[p.id - 1] != '~') p.id,
        ];
        final changed = f.push(ids);
        if (f.locked && _status == RecitationStatus.searching) {
          final p = f.current!;
          _lockStartKey = WordFollower.wordKey(p.ayah, p.basmala ? 0 : p.word);
          _status = RecitationStatus.following;
          notifyListeners();
        } else if (changed) {
          notifyListeners();
        }
        debugTick.value++;
      }
    } catch (e) {
      error = '$e';
      await stop();
    } finally {
      _busy = false;
    }
  }

  /// How the reader should show word `word` (the app's word index) of absolute ayah `ayah`.
  WordDisplay wordDisplay(int ayah, int word) {
    final f = _follower;
    if (!active || f == null) return WordDisplay.normal;
    final keys = _tilawaKeys(ayah, word);
    final pos = f.current;
    if (pos != null &&
        !pos.basmala &&
        keys.contains(WordFollower.wordKey(pos.ayah, pos.word))) {
      return keys.any(f.hinted.contains)
          ? WordDisplay.hinted
          : WordDisplay.current;
    }
    if (keys.any(f.hinted.contains)) return WordDisplay.hinted;
    if (!_hideWords) return WordDisplay.normal;
    if (keys.any(f.revealed.contains)) return WordDisplay.normal;
    final start = _lockStartKey;
    if (start != null && keys.first < start) return WordDisplay.normal;
    return WordDisplay.hidden;
  }

  // 37:130: Tilawa splits إِلْ يَاسِينَ into two words; the app's text has one.
  static final int _ilYaseen = toAbsoluteAyahOffset(36, 129);

  static List<int> _tilawaKeys(int ayah, int word) {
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
    WordDisplay.hinted => TextStyle(
      color: Colors.red,
      backgroundColor: dark ? Colors.red.withAlpha(80) : Colors.red.shade100,
    ),
    // Transparent keeps the word's width, so lines don't reflow as words appear.
    WordDisplay.hidden => const TextStyle(
      color: Colors.transparent,
      backgroundColor: Colors.transparent,
    ),
  };
}
