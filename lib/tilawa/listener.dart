// Streaming phoneme listener, simplified from tilawa `packages/tilawa-core/src/runtime/listener.ts`
// (MIT, github.com/yazinsai/tilawa, @tilawa/core 2.0.1): fbank, then the streaming Zipformer one window at a time,
// then a greedy CTC decode. Only the main `log_probs` head is read; the extra v2 heads are ignored.
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_onnxruntime/flutter_onnxruntime.dart';
import 'package:quran_memorization_helper/tilawa/fbank.dart';

class StateSpec {
  final String name;
  final List<int> shape;
  final String dtype;
  StateSpec(this.name, this.shape, this.dtype);
}

class ModelManifest {
  final String id;

  /// Token id `k` (k >= 1) is the phoneme `tokens[k - 1]`; id 0 is the CTC blank.
  final List<String> tokens;
  final int window;
  final int shift;
  final List<StateSpec> states;

  ModelManifest._(this.id, this.tokens, this.window, this.shift, this.states);

  int get vocab => tokens.length + 1;

  static Future<ModelManifest> loadLite() async {
    final m = jsonDecode(
      await rootBundle.loadString('assets/tilawa/lite-manifest.json'),
    );
    return ModelManifest._(
      m['id'],
      (m['tokens'] as String).runes.map(String.fromCharCode).toList(),
      m['window'],
      m['shift'],
      [
        for (final s in m['states'])
          StateSpec(s['name'], List<int>.from(s['shape']), s['dtype']),
      ],
    );
  }
}

/// One decoded phoneme: a token id (>= 1) and the 40 ms output frame where it starts.
class Phoneme {
  final int id;
  final int frame;
  const Phoneme(this.id, this.frame);
}

class PhonemeListener {
  final ModelManifest manifest;
  final OrtSession _session;
  final Fbank _fbank = Fbank();
  Map<String, OrtValue> _states;

  final List<Float32List> _feats = [];
  int _consumed = 0;
  int _prev = 0;
  int _outFrames = 0;

  /// Time spent in `session.run` (including the platform channel), for a real-time factor.
  final Stopwatch inference = Stopwatch();

  /// Audio time pushed so far, in ms.
  double audioMs = 0;

  PhonemeListener._(this.manifest, this._session, this._states);

  static Future<PhonemeListener> create(
    ModelManifest manifest,
    OrtSession session,
  ) async {
    return PhonemeListener._(manifest, session, await _zeroStates(manifest));
  }

  static Future<Map<String, OrtValue>> _zeroStates(ModelManifest m) async {
    final states = <String, OrtValue>{};
    for (final s in m.states) {
      final n = s.shape.fold(1, (a, b) => a * b);
      final data = s.dtype == 'int64' ? Int64List(n) : Float32List(n);
      states[s.name] = await OrtValue.fromList(data, s.shape);
    }
    return states;
  }

  /// 16 kHz mono samples in [-1, 1]. Returns the phonemes that were decoded from them.
  /// Calls must not overlap: await each one before the next.
  Future<List<Phoneme>> push(Float32List samples) async {
    audioMs += samples.length / 16.0;
    _feats.addAll(_fbank.push(samples));
    final out = <Phoneme>[];
    while (_feats.length - _consumed >= manifest.window) {
      await _step(_consumed, out);
      _consumed += manifest.shift;
    }
    if (_consumed > 4 * manifest.window) {
      _feats.removeRange(0, _consumed);
      _consumed = 0;
    }
    return out;
  }

  Future<void> _step(int from, List<Phoneme> out) async {
    final w = manifest.window;
    final x = Float32List(w * kMels);
    for (int i = 0; i < w; i++) {
      x.setAll(i * kMels, _feats[from + i]);
    }
    final xv = await OrtValue.fromList(x, [1, w, kMels]);
    inference.start();
    final outputs = await _session.run({'x': xv, ..._states});
    inference.stop();
    await xv.dispose();
    for (final v in _states.values) {
      await v.dispose();
    }
    _states = {
      for (final s in manifest.states) s.name: outputs.remove('new_${s.name}')!,
    };
    final lpValue = outputs.remove('log_probs')!;
    final lp = await lpValue.asFlattenedList();
    await lpValue.dispose();
    for (final v in outputs.values) {
      await v.dispose();
    }

    final vocab = manifest.vocab;
    final n = lp.length ~/ vocab;
    for (int t = 0; t < n; t++) {
      int best = 0;
      double bestV = double.negativeInfinity;
      for (int k = 0; k < vocab; k++) {
        final v = (lp[t * vocab + k] as num).toDouble();
        if (v > bestV) {
          bestV = v;
          best = k;
        }
      }
      // Greedy CTC: a token run counts once; blank (0) separates repeats.
      if (best != 0 && best != _prev) out.add(Phoneme(best, _outFrames + t));
      _prev = best;
    }
    _outFrames += n;
  }

  Future<void> dispose() async {
    for (final v in _states.values) {
      await v.dispose();
    }
    _states = {};
  }
}
