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

  @override
  String toString() => 'WordPos(ayah: $ayah, word: $word, basmala: $basmala)';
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
    return Isolate.run(() => buildFromText(text, tokens, surahStarts));
  }

  /// Exposed for unit testing; builds the full phoneme sequence and radix-sorted 5-gram index.
  static Reference buildFromText(
    String text,
    List<String> tokens,
    List<int> surahStarts,
  ) {
    // Fast flat code-unit lookup table (all Arabic/ASCII phoneme tokens fit in < 2048).
    const int tableSize = 2048;
    const int wordBoundarySentinel = 255;
    final codeToId = Uint8List(tableSize);
    Map<int, int>? overflowIdOf;
    for (int i = 0; i < tokens.length; i++) {
      final cu = tokens[i].codeUnitAt(0);
      if (cu < tableSize) {
        codeToId[cu] = i + 1;
      } else {
        (overflowIdOf ??= {})[cu] = i + 1;
      }
    }
    const int pipeCode = 124; // '|'
    codeToId[pipeCode] = wordBoundarySentinel;

    final lines = text.split('\n')..removeWhere((l) => l.isEmpty);
    if (lines.length != 6236) throw 'phonemes-v3.txt has ${lines.length} ayahs';

    final basmalaBefore = Uint8List(lines.length);
    for (int s = 1; s < surahStarts.length; s++) {
      if (s != 8 && surahStarts[s] < lines.length) {
        basmalaBefore[surahStarts[s]] = 1;
      }
    }

    // Pre-allocate flat typed buffers (upper bound: text.length + 112 basmalas).
    final basmalaLine = lines[0];
    final maxLen = text.length + 114 * basmalaLine.length;
    final phBuf = Uint8List(maxLen);
    final ayahBuf = Int32List(maxLen);
    final wordBuf = Int16List(maxLen);
    final isBBuf = Uint8List(maxLen);
    int len = 0;

    void add(String p, int ayah, int basmalaFlag) {
      int w = 0;
      final pLen = p.length;
      for (int i = 0; i < pLen; i++) {
        final cu = p.codeUnitAt(i);
        final id = cu < tableSize ? codeToId[cu] : (overflowIdOf?[cu] ?? 0);
        if (id == wordBoundarySentinel) {
          w++;
          continue;
        }
        if (id == 0) {
          throw 'Unknown phoneme "${String.fromCharCode(cu)}" in ayah $ayah';
        }
        phBuf[len] = id;
        ayahBuf[len] = ayah;
        wordBuf[len] = w;
        isBBuf[len] = basmalaFlag;
        len++;
      }
    }

    final ayahStart = Int32List(lines.length + 1);
    for (int a = 0; a < lines.length; a++) {
      ayahStart[a] = len;
      if (basmalaBefore[a] == 1) add(basmalaLine, a, 1);
      add(lines[a], a, 0);
    }
    ayahStart[lines.length] = len;

    final ph = phBuf.sublist(0, len);
    final ayahOf = ayahBuf.sublist(0, len);
    final wordOf = wordBuf.sublist(0, len);
    final isBasmala = isBBuf.sublist(0, len);

    // Compute 5-gram keys (all < 40^5 = 102,400,000 < 2^27) with a rolling window.
    final n = len - _gram + 1;
    final keys = Int32List(n);
    if (n > 0) {
      const int highPow = _base * _base * _base * _base; // 40^4 = 2,560,000
      int k = 0;
      for (int j = 0; j < _gram; j++) {
        k = k * _base + ph[j];
      }
      keys[0] = k;
      for (int i = 1; i < n; i++) {
        k = (k - ph[i - 1] * highPow) * _base + ph[i + _gram - 1];
        keys[i] = k;
      }
    }

    // 2-pass stable LSB radix sort on 27-bit keys: low 14 bits (16384 buckets) + high 13 bits (8192 buckets).
    // Preserves ascending start index for ties, matching the original comparator bit-for-bit.
    const int lowBits = 14;
    const int lowRadix = 1 << lowBits; // 16384
    const int lowMask = lowRadix - 1;
    const int highRadix = 1 << (27 - lowBits); // 8192

    final counts = Int32List(lowRadix);
    final tmpKeys = Int32List(n);
    final tmpStarts = Int32List(n);

    // Pass 1: low 14 bits
    for (int i = 0; i < n; i++) {
      counts[keys[i] & lowMask]++;
    }
    int sum = 0;
    for (int b = 0; b < lowRadix; b++) {
      final c = counts[b];
      counts[b] = sum;
      sum += c;
    }
    for (int i = 0; i < n; i++) {
      final kv = keys[i];
      final dst = counts[kv & lowMask]++;
      tmpKeys[dst] = kv;
      tmpStarts[dst] = i;
    }

    // Pass 2: high 13 bits (writes sorted output into `keys` and `starts`)
    counts.fillRange(0, highRadix, 0);
    for (int i = 0; i < n; i++) {
      counts[tmpKeys[i] >> lowBits]++;
    }
    sum = 0;
    for (int b = 0; b < highRadix; b++) {
      final c = counts[b];
      counts[b] = sum;
      sum += c;
    }
    final starts = Int32List(n);
    for (int i = 0; i < n; i++) {
      final kv = tmpKeys[i];
      final dst = counts[kv >> lowBits]++;
      keys[dst] = kv;
      starts[dst] = tmpStarts[i];
    }

    return Reference._(
      ph,
      ayahOf,
      wordOf,
      isBasmala,
      ayahStart,
      keys,
      starts,
    );
  }

  int get length => ph.length;
  int get indexLength => _keys.length;

  WordPos posAt(int i) =>
      WordPos(ayahOf[i], wordOf[i], basmala: isBasmala[i] == 1);

  int _lowerBound(int key) {
    int lo = 0, hi = _keys.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (_keys[mid] < key) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo;
  }

  int _upperBound(int key, int from) {
    int lo = from, hi = _keys.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (_keys[mid] <= key) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo;
  }

  /// Starts of every occurrence of `key`.
  Iterable<int> occurrences(int key) sync* {
    final lo = _lowerBound(key);
    for (int i = lo; i < _keys.length && _keys[i] == key; i++) {
      yield _starts[i];
    }
  }

  int countOf(int key) {
    final lo = _lowerBound(key);
    if (lo >= _keys.length || _keys[lo] != key) return 0;
    return _upperBound(key, lo) - lo;
  }

  static const int _maxHits = 2000;
}

class WordFollower {
  final Reference ref;

  /// Absolute ayah range `[hintAyah, hintEndAyah]` of the page being read.
  /// Initial search strongly prioritizes this window before considering a
  /// global jump elsewhere in the Quran.
  final int hintAyah;
  final int hintEndAyah;
  final bool enableMistakeDetection;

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

  /// Distinct word advances observed since locking; if a fresh lock stalls
  /// immediately before reaching [_minConfirmedWords], it auto-unlocks.
  int _postLockWordMoves = 0;

  /// Pending candidate waiting for forward confirmation before locking.
  int? _pendingEnd;
  int _pendingObsLen = 0;
  int _pendingConfirmations = 0;
  bool _pendingIsLocal = false;

  /// Last alignment cost per observed phoneme, for debugging.
  double lastCost = 0;

  /// Word keys (via [wordKey]) whose display state changed on the most recent
  /// [push] call (previous/new current word, newly revealed words, or newly hinted word).
  final List<int> lastChangedKeys = [];

  static int wordKey(int ayah, int word) => ayah * 1000 + word;

  static const int _tail = 28;
  static const int _searchTail = 40;
  static const double _accept = 0.45;

  // Jumps (back up to 2 ayahs, forward over 1 ayah) are recognised from the most recent phonemes only.
  static const int _jumpTail = 14;
  static const double _jumpAccept = 0.3;

  // A wrong recitation: this many phonemes heard without moving reveals the next word.
  static const int _stuckAfter = 10;

  // Auto-unlock if a fresh lock stalls before seeing this many clean word advances.
  static const int _minConfirmedWords = 3;
  static const double _confirmMoveCost = 0.22;
  static const int _freshLockStuckAfter = 14;

  // Initial search parameters:
  // - Current-page window is always aligned directly and requires fewer
  //   phonemes than jumping off-page.
  // - Off-page jumps require more phonemes, tighter cost, clear separation from
  //   competing matches, and 2 forward confirmations.
  static const int _minLocalSearch = 16;
  static const int _minGlobalSearch = 22;
  static const double _localLockCost = 0.28;
  static const double _globalLockCost = 0.25;
  static const double _minMargin = 0.08;
  static const double _localAdvantageMargin = 0.10;
  static const int _confirmStepPhonemes = 3;
  static const int _clusterRadius = 24;
  static const int _maxCandidates = 40;

  // Flat typed lookup tables (zero Set/Map hash lookups in _align inner loop).
  final Uint8List _isShortVowel = Uint8List(_base);
  final Float64List _subTable = Float64List(_base * _base);

  // Reusable DP rows (grown only when window width exceeds capacity; zero per-step allocs).
  Float64List _prevRow = Float64List(512);
  Float64List _curRow = Float64List(512);

  WordFollower(
    this.ref,
    List<String> tokens, {
    required this.hintAyah,
    int? hintEndAyah,
    this.enableMistakeDetection = false,
  }) : hintEndAyah =
           (hintEndAyah ?? math.min(ref.ayahStart.length - 2, hintAyah + 14))
               .clamp(hintAyah, ref.ayahStart.length - 2) {
    for (final v in const ['a', 'i', 'u']) {
      final idx = tokens.indexOf(v);
      if (idx >= 0 && idx + 1 < _base) {
        _isShortVowel[idx + 1] = 1;
      }
    }
    _subTable.fillRange(0, _subTable.length, 1.0);
    for (int i = 0; i < _base; i++) {
      _subTable[i * _base + i] = 0.0;
    }
    for (final (s, l) in const [('a', 'A'), ('i', 'I'), ('u', 'U')]) {
      final si = tokens.indexOf(s) + 1;
      final li = tokens.indexOf(l) + 1;
      if (si > 0 && li > 0 && si < _base && li < _base) {
        _subTable[si * _base + li] = 0.3;
        _subTable[li * _base + si] = 0.3;
      }
    }
  }

  /// Adds decoded phonemes (token ids, without word boundaries or `foreign`). Returns whether anything shown
  /// changed: the current word, the revealed words, or a hint.
  bool push(List<int> phonemes) {
    lastChangedKeys.clear();
    if (phonemes.isEmpty) return false;
    _obs.addAll(phonemes);
    if (!_locked) {
      final hStart = math.max(0, _obs.length - _searchTail);
      final hLen = _obs.length - hStart;
      if (hLen >= _minLocalSearch) _search(_obs, hStart, hLen);
      return _locked;
    }

    final hStart = math.max(0, _obs.length - _tail);
    final hLen = _obs.length - hStart;
    final ayah = ref.ayahOf[_pos - 1];
    final lo = ref.ayahStart[math.max(0, ayah - 2)];
    final hi = ref.ayahStart[math.min(ref.ayahStart.length - 1, ayah + 3)];

    final (end, cost, _) = _alignWithRunnerUp(_obs, hStart, hLen, lo, hi, _pos);
    lastCost = cost / hLen;
    if (end > 0 && end != _pos && lastCost <= _accept) {
      return _moveTo(end, from: _pos);
    }
    // Maybe a jump (backtrack to repeat words/ayah or catch up): only the latest phonemes.
    final jStart = math.max(hStart, _obs.length - _jumpTail);
    final jLen = _obs.length - jStart;
    final (jEnd, jCost, _) = _alignWithRunnerUp(
      _obs,
      jStart,
      jLen,
      lo,
      hi,
      _pos,
    );
    if (jEnd > 0 && jEnd != _pos && jCost / jLen <= _jumpAccept) {
      return _moveTo(jEnd, from: math.max(lo, jEnd - jLen));
    }

    _sinceMove += phonemes.length;
    // Safeguard: if a brand-new lock immediately stalls without advancing,
    // assume the initial lock was wrong and return to searching.
    if (_postLockWordMoves < _minConfirmedWords &&
        _sinceMove >= _freshLockStuckAfter) {
      _unlock();
      return true;
    }
    if (enableMistakeDetection && _sinceMove >= _stuckAfter && !_hintGiven) {
      _hintGiven = true;
      final next = _nextWord();
      if (next != null) {
        final k = wordKey(next.ayah, next.word);
        hinted.add(k);
        revealed.add(k);
        lastChangedKeys.add(k);
        return true;
      }
    }
    return false;
  }

  void _unlock() {
    _locked = false;
    _pos = 0;
    current = null;
    revealed.clear();
    hinted.clear();
    _sinceMove = 0;
    _hintGiven = false;
    _postLockWordMoves = 0;
    _clearPending();
    // Retain only the freshest phonemes so the stale wrong prefix doesn't
    // bias the new search.
    if (_obs.length > _minLocalSearch) {
      _obs.removeRange(0, _obs.length - _minLocalSearch);
    }
  }

  void _clearPending() {
    _pendingEnd = null;
    _pendingObsLen = 0;
    _pendingConfirmations = 0;
    _pendingIsLocal = false;
  }

  /// Moves to `end`, revealing the words matched in `[from, end)`.
  ///
  /// Returns `true` only when the visible word position or revealed set changed
  /// (intra-word phoneme movement does not trigger UI rebuilds).
  bool _moveTo(int end, {required int from, bool isInitialLock = false}) {
    final phonemeMoved = end != _pos;
    if (phonemeMoved) {
      _sinceMove = 0;
      _hintGiven = false;
    }
    _pos = end;
    final prevCurrent = current;
    final nextCurrent = ref.posAt(end - 1);
    current = nextCurrent;
    final wordChanged = nextCurrent != prevCurrent;
    if (wordChanged) {
      if (!isInitialLock &&
          prevCurrent != null &&
          !nextCurrent.basmala &&
          lastCost <= _confirmMoveCost) {
        _postLockWordMoves++;
      }
      if (prevCurrent != null && !prevCurrent.basmala) {
        lastChangedKeys.add(wordKey(prevCurrent.ayah, prevCurrent.word));
      }
      if (!nextCurrent.basmala) {
        lastChangedKeys.add(wordKey(nextCurrent.ayah, nextCurrent.word));
      }
    }
    for (int i = math.max(0, from); i < end; i++) {
      if (ref.isBasmala[i] == 0) {
        final k = wordKey(ref.ayahOf[i], ref.wordOf[i]);
        if (revealed.add(k)) {
          lastChangedKeys.add(k);
        }
      }
    }
    return lastChangedKeys.isNotEmpty;
  }

  /// Manually reveals and hints the next unrevealed non-basmala word after
  /// [current] (for an explicit user Hint button tap). Calling repeatedly while
  /// stuck reveals successive words. Returns the hinted [WordPos], or null if
  /// not locked or at the end of the Quran.
  WordPos? revealNextHint() {
    lastChangedKeys.clear();
    if (!_locked) return null;
    final cur = current;
    for (int i = _pos; i < ref.length; i++) {
      if (ref.isBasmala[i] == 1) continue;
      final p = ref.posAt(i);
      if (cur != null && p == cur) continue;
      final k = wordKey(p.ayah, p.word);
      if (hinted.contains(k) || revealed.contains(k)) continue;
      hinted.add(k);
      revealed.add(k);
      lastChangedKeys.add(k);
      return p;
    }
    return null;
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

  void _search(List<int> obs, int hStart, int hLen) {
    // 1. Always evaluate the current visible page window directly so a noisy
    // onset phoneme can never cause the current page to be dropped by n-gram
    // vote pruning.
    final localAyahLo = math.max(0, hintAyah);
    final localAyahHi = math.min(ref.ayahStart.length - 1, hintEndAyah + 2);
    final localLo = ref.ayahStart[localAyahLo];
    final localHi = ref.ayahStart[localAyahHi];

    int localEnd = -1;
    double localCost = double.infinity;
    double localRunnerUpCost = double.infinity;
    if (localHi > localLo) {
      final (end, cost, runnerUp) = _alignWithRunnerUp(
        obs,
        hStart,
        hLen,
        localLo,
        localHi,
        localLo + hLen,
      );
      if (end > 0) {
        localEnd = end;
        localCost = cost / hLen;
        localRunnerUpCost = runnerUp / hLen;
      }
    }
    lastCost = localCost;

    // A clean, non-basmala, locally unambiguous match on the current page wins
    // immediately after 1 forward confirmation step.
    if (localEnd > 0 &&
        localCost <= _localLockCost &&
        ref.isBasmala[localEnd - 1] == 0) {
      final locallyUnique = (localRunnerUpCost - localCost) >= _minMargin;
      if (locallyUnique || hLen >= _searchTail) {
        _considerCandidate(localEnd, hLen, isLocal: true);
        return;
      }
    }

    // 2. Global search across the entire Quran (only once we have enough
    // phonemes to avoid accidental short-phrase collisions).
    if (hLen < _minGlobalSearch) return;

    // Vote for alignment diagonals (reference start - observed offset), in
    // buckets of 16 to absorb insertions and deletions.
    final votes = <int, int>{};
    final keys = ref._keys;
    final starts = ref._starts;
    for (int k = 0; k + _gram <= hLen; k++) {
      int key = 0;
      for (int j = 0; j < _gram; j++) {
        key = key * _base + obs[hStart + k + j];
      }
      final lo = ref._lowerBound(key);
      if (lo >= keys.length || keys[lo] != key) continue;
      final hi = ref._upperBound(key, lo);
      // Too common to say anything.
      if (hi - lo > Reference._maxHits) continue;
      for (int idx = lo; idx < hi; idx++) {
        final b = (starts[idx] - k) >> 4;
        votes[b] = (votes[b] ?? 0) + 1;
      }
    }
    final buckets =
        votes.entries.where((e) => e.value >= 2).toList()
          ..sort((x, y) => y.value - x.value);

    // Align top candidate buckets and cluster matches within `_clusterRadius`
    // so adjacent buckets hitting the exact same ayah don't look like a tie.
    final clusters = <(int end, double cost)>[];
    for (final b in buckets.take(_maxCandidates)) {
      final start = b.key << 4;
      final lo = math.max(0, start - 16);
      final hi = math.min(ref.length, start + 16 + hLen + 16);
      if (hi <= lo) continue;
      final (end, rawCost, _) = _alignWithRunnerUp(
        obs,
        hStart,
        hLen,
        lo,
        hi,
        start + hLen,
      );
      if (end <= 0) continue;
      final normCost = rawCost / hLen;
      int merged = -1;
      for (int i = 0; i < clusters.length; i++) {
        if ((clusters[i].$1 - end).abs() <= _clusterRadius) {
          merged = i;
          break;
        }
      }
      if (merged >= 0) {
        if (normCost < clusters[merged].$2) {
          clusters[merged] = (end, normCost);
        }
      } else {
        clusters.add((end, normCost));
      }
    }
    if (clusters.isEmpty) return;

    clusters.sort((a, b) => a.$2.compareTo(b.$2));
    final best = clusters[0];
    final runnerUpCost =
        clusters.length > 1 ? clusters[1].$2 : double.infinity;
    lastCost = math.min(lastCost, best.$2);

    if (best.$2 > _globalLockCost) return;
    if (ref.isBasmala[best.$1 - 1] != 0) return;

    // Don't jump away from the current page if the current page is still a
    // plausible contender.
    final bestIsOnPage = best.$1 > localLo && best.$1 <= localHi;
    if (!bestIsOnPage && localCost <= best.$2 + _localAdvantageMargin) {
      return;
    }

    // Require clear separation from any distinct competing match (e.g.
    // mutashabihat or shared openings) unless we have a full search window.
    final margin = runnerUpCost - best.$2;
    if (margin < _minMargin) {
      // If tied even at full search window, only allow tie-breaking if one of
      // the tied candidates is on the current page.
      if (hLen < _searchTail) return;
      final tied = clusters.where((c) => c.$2 <= best.$2 + _minMargin).toList();
      final onPageTied =
          tied.where((c) => c.$1 > localLo && c.$1 <= localHi).toList();
      if (onPageTied.isEmpty) return;
      int distance(int end) => (ref.ayahOf[end - 1] - hintAyah).abs();
      final chosen = onPageTied.reduce(
        (x, y) => distance(x.$1) <= distance(y.$1) ? x : y,
      );
      _considerCandidate(chosen.$1, hLen, isLocal: true);
      return;
    }

    _considerCandidate(best.$1, hLen, isLocal: bestIsOnPage);
  }

  /// Requires forward confirmation before committing a lock:
  /// - Local (current-page) candidates lock after 1 confirmation step (~3+ new
  ///   phonemes of monotonic forward continuation).
  /// - Off-page candidates require 2 confirmation steps (~6+ new phonemes) so
  ///   we never jump across the Quran on a transient match.
  void _considerCandidate(int end, int hLen, {required bool isLocal}) {
    final prevEnd = _pendingEnd;
    if (prevEnd != null && _pendingIsLocal == isLocal) {
      final deltaObs = _obs.length - _pendingObsLen;
      if (deltaObs < _confirmStepPhonemes) {
        // Wait for enough new phonemes before checking continuation.
        return;
      }
      final maxAdvance = deltaObs * 2 + 8;
      if (end >= prevEnd && end <= prevEnd + maxAdvance) {
        _pendingEnd = end;
        _pendingObsLen = _obs.length;
        _pendingConfirmations++;
        final requiredConfirmations = isLocal ? 1 : 2;
        if (_pendingConfirmations >= requiredConfirmations) {
          _clearPending();
          _locked = true;
          _postLockWordMoves = 0;
          _moveTo(end, from: math.max(0, end - hLen), isInitialLock: true);
        }
        return;
      }
    }
    // Start tracking this new pending candidate.
    _pendingEnd = end;
    _pendingObsLen = _obs.length;
    _pendingConfirmations = 0;
    _pendingIsLocal = isLocal;
  }

  /// Semi-global alignment of `obs[hStart..hStart+hLen)` against a substring of
  /// `ref[lo..hi)` that may start anywhere. Returns `(bestEnd, bestCost,
  /// runnerUpCost)` where `runnerUpCost` is the lowest cost outside
  /// `bestEnd ± _clusterRadius` (or `double.infinity` if none).
  (int, double, double) _alignWithRunnerUp(
    List<int> obs,
    int hStart,
    int hLen,
    int lo,
    int hi,
    int expect,
  ) {
    final m = hi - lo;
    final needed = m + 1;
    if (_prevRow.length < needed) {
      int cap = _prevRow.length;
      while (cap < needed) {
        cap <<= 1;
      }
      _prevRow = Float64List(cap);
      _curRow = Float64List(cap);
    }

    var prev = _prevRow;
    var cur = _curRow;
    prev.fillRange(0, needed, 0.0); // free start anywhere in the window

    final refPh = ref.ph;
    final refBasmala = ref.isBasmala;
    final isShort = _isShortVowel;
    final subTable = _subTable;

    for (int i = 1; i <= hLen; i++) {
      final subRow = obs[hStart + i - 1] * _base;
      cur[0] = i.toDouble();
      double prevLeft = i.toDouble();
      double prevDiag = prev[0];
      for (int j = 1; j <= m; j++) {
        final k = lo + j - 1;
        final r = refPh[k];
        // Skipping the basmala between surahs is nearly free (it's optional); CTC often drops short vowels.
        final del =
            refBasmala[k] == 1
                ? 0.02
                : isShort[r] != 0
                ? 0.5
                : 1.0;
        final diagCost = prevDiag + subTable[subRow + r];
        final upVal = prev[j];
        final upCost = upVal + 1.0;
        final leftCost = prevLeft + del;
        double best = diagCost < upCost ? diagCost : upCost;
        if (leftCost < best) best = leftCost;
        cur[j] = best;
        prevLeft = best;
        prevDiag = upVal;
      }
      final t = prev;
      prev = cur;
      cur = t;
    }
    // Keep references in fields in case swapped an odd number of times.
    _prevRow = prev;
    _curRow = cur;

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

    double runnerUpCost = double.infinity;
    if (best > 0) {
      for (int j = 1; j <= m; j++) {
        if ((lo + j - best).abs() > _clusterRadius) {
          final c = prev[j];
          if (c < runnerUpCost) runnerUpCost = c;
        }
      }
    }
    return (best, bestCost, runnerUpCost);
  }
}
