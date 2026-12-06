// Model manifest and decoded phoneme types for the Tilawa streaming listener.
import 'dart:convert';

import 'package:flutter/services.dart' show rootBundle;

class StateSpec {
  final String name;
  final List<int> shape;
  final String dtype;
  StateSpec(this.name, this.shape, this.dtype);
}

class ModelManifest {
  final String id;
  final String rawJson;

  /// Token id `k` (k >= 1) is the phoneme `tokens[k - 1]`; id 0 is the CTC blank.
  final List<String> tokens;
  final int window;
  final int shift;
  final int wordBoundaryId;
  final int foreignId;
  final List<StateSpec> states;

  ModelManifest._(
    this.id,
    this.rawJson,
    this.tokens,
    this.window,
    this.shift,
    this.wordBoundaryId,
    this.foreignId,
    this.states,
  );

  int get vocab => tokens.length + 1;

  static Future<ModelManifest> loadLite() async {
    final raw = await rootBundle.loadString('assets/tilawa/lite-manifest.json');
    final m = jsonDecode(raw) as Map<String, dynamic>;
    final tokens =
        (m['tokens'] as String).runes.map(String.fromCharCode).toList();
    final wbIdx = tokens.indexOf('|');
    final foreignIdx = tokens.indexOf('~');
    return ModelManifest._(
      m['id'] as String,
      raw,
      tokens,
      m['window'] as int,
      m['shift'] as int,
      wbIdx >= 0 ? wbIdx + 1 : -1,
      foreignIdx >= 0 ? foreignIdx + 1 : -1,
      [
        for (final s in m['states'] as List)
          StateSpec(
            s['name'] as String,
            List<int>.from(s['shape'] as List),
            s['dtype'] as String,
          ),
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
