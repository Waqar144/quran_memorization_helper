// A deliberately simple word follower for trying out the Tilawa model. It is NOT a port of Tilawa's tracker.
//
// - Until it locks, it searches the whole Quran for the recent phonemes (n-gram votes, then an edit-distance check of
//   the best candidates), preferring the candidate closest to a hint ayah (the page being read).
// - Once locked it only follows forward from there; it never searches the whole Quran again.
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/services.dart' show rootBundle;

/// Where the reciter is: absolute 0-based ayah index and 0-based word index (Tilawa's word numbering).
/// When `basmala` is true, `word` is a word of the basmala recited before the surah starting at `ayah`.
class WordPos {
  final int ayah;
  final int word;
  final bool basmala;
  const WordPos(this.ayah, this.word, {this.basmala = false});
  @override
  bool operator ==(Object other) =>
      other is WordPos &&
      other.ayah == ayah &&
      other.word == word &&
      other.basmala == basmala;
  @override
  int get hashCode => Object.hash(ayah, word, basmala);
}

const int _gram = 5;
const int _base = 40; // token ids are < 40

/// The whole Quran as one phoneme sequence (model token ids), from `assets/tilawa/phonemes-v3.txt` (the `p` field
/// of Tilawa's `ref-v3.json`, one ayah per line). A basmala is inserted before every surah except Al-Fatihah (whose
/// first ayah is the basmala) and At-Tawbah.
class Reference {
  final Uint8List ph;
  final Int32List ayahOf;
  final Int16List wordOf;
  final Uint8List isBasmala;

  /// `ayahStart[a]` is where ayah `a` starts in `ph`, including the basmala before it; `ayahStart[6236]` is the end.
  final Int32List ayahStart;

  /// N-gram index: the start of every `_gram`-phoneme run, sorted by its key.
  final Int32List _keys;
  final Int32List _starts;

  Reference._(
    this.ph,
    this.ayahOf,
    this.wordOf,
    this.isBasmala,
    this.ayahStart,
    this._keys,
    this._starts,
  );

  /// `tokens[k - 1]` is the phoneme for token id `k`. `surahStarts` are the absolute indices of each surah's first
  /// ayah.
  static Future<Reference> load(
    List<String> tokens,
    List<int> surahStarts,
  ) async {
    final text = await rootBundle.loadString('assets/tilawa/phonemes-v3.txt');
    return Isolate.run(() => _build(text, tokens, surahStarts));
  }

  static Reference _build(
    String text,
    List<String> tokens,
    List<int> surahStarts,
  ) {
    final idOf = {for (int i = 0; i < tokens.length; i++) tokens[i]: i + 1};
    final lines = text.split('\n')..removeWhere((l) => l.isEmpty);
    if (lines.length != 6236) throw 'phonemes-v3.txt has ${lines.length} ayahs';
    final basmalaBefore = {
      for (int s = 1; s < surahStarts.length; s++)
        if (s != 8) surahStarts[s],
    };

    final ph = <int>[], ayahOf = <int>[], wordOf = <int>[], isB = <int>[];
    void add(String p, int ayah, bool basmala) {
      int w = 0;
      for (final r in p.runes) {
        final c = String.fromCharCode(r);
        if (c == '|') {
          w++;
          continue;
        }
        final id = idOf[c];
        if (id == null) throw 'Unknown phoneme "$c" in ayah $ayah';
        ph.add(id);
        ayahOf.add(ayah);
        wordOf.add(w);
        isB.add(basmala ? 1 : 0);
      }
    }

    final ayahStart = Int32List(lines.length + 1);
    for (int a = 0; a < lines.length; a++) {
      ayahStart[a] = ph.length;
      if (basmalaBefore.contains(a)) add(lines[0], a, true);
      add(lines[a], a, false);
    }
    ayahStart[lines.length] = ph.length;

    final n = ph.length - _gram + 1;
    final keys = Int32List(n);
    for (int i = 0; i < n; i++) {
      int k = 0;
      for (int j = 0; j < _gram; j++) {
        k = k * _base + ph[i + j];
      }
      keys[i] = k;
    }
    final order = List<int>.generate(n, (i) => i)
      ..sort((x, y) => keys[x] != keys[y] ? keys[x] - keys[y] : x - y);
    return Reference._(
      Uint8List.fromList(ph),
      Int32List.fromList(ayahOf),
      Int16List.fromList(wordOf),
      Uint8List.fromList(isB),
      ayahStart,
      Int32List.fromList([for (final i in order) keys[i]]),
      Int32List.fromList(order),
    );
  }

  int get length => ph.length;

  WordPos posAt(int i) =>
      WordPos(ayahOf[i], wordOf[i], basmala: isBasmala[i] == 1);

  /// Starts of every occurrence of `key`.
  Iterable<int> occurrences(int key) sync* {
    int lo = 0, hi = _keys.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (_keys[mid] < key) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    for (int i = lo; i < _keys.length && _keys[i] == key; i++) {
      yield _starts[i];
    }
  }

  int countOf(int key) {
    int n = 0;
    for (final _ in occurrences(key)) {
      if (++n > _maxHits) break;
    }
    return n;
  }

  static const int _maxHits = 2000;
}

class WordFollower {
  final Reference ref;

  /// Absolute ayah of the page being read; ties in the search go to the candidate closest to it.
  final int hintAyah;

  /// Observed phonemes so far, as token ids (word boundaries and `foreign` dropped).
  final List<int> _obs = [];

  bool _locked = false;
  bool get locked => _locked;

  /// Index into `ref` just past the last matched phoneme.
  int _pos = 0;
  WordPos? current;

  /// Words recited so far (not basmala), keyed by [wordKey].
  final Set<int> revealed = {};

  /// Words revealed because the reciter got stuck before them (shown in red), keyed by [wordKey].
  final Set<int> hinted = {};

  /// Phonemes heard since the position last moved; a hint is given once per position.
  int _sinceMove = 0;
  bool _hintGiven = false;

  /// Last alignment cost per observed phoneme, for debugging.
  double lastCost = 0;

  static int wordKey(int ayah, int word) => ayah * 1000 + word;

  static const int _tail = 28;
  static const double _accept = 0.45;

  // Jumps (back up to 2 ayahs, forward over 1 ayah) are recognised from the most recent phonemes only.
  static const int _jumpTail = 14;
  static const double _jumpAccept = 0.3;

  // A wrong recitation: this many phonemes heard without moving reveals the next word.
  static const int _stuckAfter = 10;

  // Search: how much to hear before locking, how good the match must be, and how close to the best a candidate must
  // be to count as a tie (per phoneme).
  static const int _minSearch = 12;
  static const double _lockCost = 0.35;
  static const double _tie = 0.08;
  static const int _maxCandidates = 30;

  final Set<int> _shortVowels;
  final Map<int, int> _long;

  WordFollower(this.ref, List<String> tokens, {required this.hintAyah})
    : _shortVowels = {
        for (final v in ['a', 'i', 'u']) tokens.indexOf(v) + 1,
      },
      _long = {
        for (final (s, l) in [('a', 'A'), ('i', 'I'), ('u', 'U')])
          tokens.indexOf(s) + 1: tokens.indexOf(l) + 1,
      };

  /// Adds decoded phonemes (token ids, without word boundaries or `foreign`). Returns whether anything shown
  /// changed: the position, the revealed words or a hint.
  bool push(List<int> phonemes) {
    if (phonemes.isEmpty) return false;
    _obs.addAll(phonemes);
    final h = _obs.sublist(math.max(0, _obs.length - _tail));
    if (!_locked) {
      if (h.length >= _minSearch) _search(h);
      return _locked;
    }

    final ayah = ref.ayahOf[_pos - 1];
    final lo = ref.ayahStart[math.max(0, ayah - 2)];
    final hi = ref.ayahStart[math.min(ref.ayahStart.length - 1, ayah + 3)];

    final (end, cost) = _align(h, lo, hi, _pos);
    lastCost = cost / h.length;
    if (end > 0 && lastCost <= _accept) {
      return _moveTo(end, from: _pos);
    }
    // Maybe a jump: only the latest phonemes belong to the new place.
    final j = h.sublist(math.max(0, h.length - _jumpTail));
    final (jEnd, jCost) = _align(j, lo, hi, _pos);
    if (jEnd > 0 && jCost / j.length <= _jumpAccept) {
      return _moveTo(jEnd, from: math.max(lo, jEnd - j.length));
    }

    _sinceMove += phonemes.length;
    if (_sinceMove >= _stuckAfter && !_hintGiven) {
      _hintGiven = true;
      final next = _nextWord();
      if (next != null) {
        final k = wordKey(next.ayah, next.word);
        hinted.add(k);
        revealed.add(k);
        return true;
      }
    }
    return false;
  }

  /// Moves to `end`, revealing the words matched in `[from, end)`.
  bool _moveTo(int end, {required int from}) {
    final moved = end != _pos;
    if (moved) {
      _sinceMove = 0;
      _hintGiven = false;
    }
    _pos = end;
    current = ref.posAt(end - 1);
    int before = revealed.length;
    for (int i = math.max(0, from); i < end; i++) {
      if (ref.isBasmala[i] == 0) {
        revealed.add(wordKey(ref.ayahOf[i], ref.wordOf[i]));
      }
    }
    return moved || revealed.length != before;
  }

  /// The first (non-basmala) word after the current one.
  WordPos? _nextWord() {
    final cur = current;
    for (int i = _pos; i < ref.length; i++) {
      if (ref.isBasmala[i] == 1) continue;
      final p = ref.posAt(i);
      if (cur == null || p != cur) return p;
    }
    return null;
  }

  void _search(List<int> h) {
    // Vote for alignment diagonals (reference start - observed offset), in buckets of 16 to absorb insertions and
    // deletions.
    final votes = <int, int>{};
    for (int k = 0; k + _gram <= h.length; k++) {
      int key = 0;
      for (int j = 0; j < _gram; j++) {
        key = key * _base + h[k + j];
      }
      // Too common to say anything.
      if (ref.countOf(key) > Reference._maxHits) continue;
      for (final p in ref.occurrences(key)) {
        final b = (p - k) >> 4;
        votes[b] = (votes[b] ?? 0) + 1;
      }
    }
    final buckets =
        votes.entries.where((e) => e.value >= 2).toList()
          ..sort((x, y) => y.value - x.value);

    final found = <(int end, double cost)>[];
    for (final b in buckets.take(_maxCandidates)) {
      final start = b.key << 4;
      final lo = math.max(0, start - 16);
      final hi = math.min(ref.length, start + 16 + h.length + 16);
      if (hi <= lo) continue;
      final (end, cost) = _align(h, lo, hi, start + h.length);
      if (end > 0) found.add((end, cost / h.length));
    }
    if (found.isEmpty) return;
    final best = found.map((f) => f.$2).reduce(math.min);
    lastCost = best;
    if (best > _lockCost) return;

    // Among (near-)equally good matches, the one closest to the page being read.
    int distance(int end) => (ref.ayahOf[end - 1] - hintAyah).abs();
    final chosen = found
        .where((f) => f.$2 <= best + _tie)
        .reduce((x, y) => distance(x.$1) <= distance(y.$1) ? x : y);
    _locked = true;
    _moveTo(chosen.$1, from: math.max(0, chosen.$1 - h.length));
  }

  double _sub(int a, int b) {
    if (a == b) return 0;
    if (_long[a] == b || _long[b] == a) return 0.3; // short vs long vowel
    return 1;
  }

  /// Semi-global alignment of all of `h` against a substring of `ref[lo..hi)` that may start anywhere.
  /// Returns the end (exclusive) of the best match and its cost; ties go to the end closest to `expect`.
  (int, double) _align(List<int> h, int lo, int hi, int expect) {
    final m = hi - lo;
    var prev = List<double>.filled(
      m + 1,
      0,
    ); // free start anywhere in the window
    var cur = List<double>.filled(m + 1, 0);
    for (int i = 1; i <= h.length; i++) {
      cur[0] = i.toDouble();
      for (int j = 1; j <= m; j++) {
        final k = lo + j - 1;
        final r = ref.ph[k];
        // Skipping the basmala between surahs is nearly free (it's optional); CTC often drops short vowels.
        final del =
            ref.isBasmala[k] == 1
                ? 0.02
                : _shortVowels.contains(r)
                ? 0.5
                : 1.0;
        cur[j] = math.min(
          prev[j - 1] + _sub(h[i - 1], r),
          math.min(prev[j] + 1, cur[j - 1] + del),
        );
      }
      final t = prev;
      prev = cur;
      cur = t;
    }
    int best = -1;
    double bestCost = double.infinity;
    for (int j = 1; j <= m; j++) {
      final c = prev[j];
      if (c < bestCost - 1e-9 ||
          (c < bestCost + 1e-9 &&
              (lo + j - expect).abs() < (best - expect).abs())) {
        bestCost = c;
        best = lo + j;
      }
    }
    return (best, bestCost);
  }
}
