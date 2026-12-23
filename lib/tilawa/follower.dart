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

/// Completed word crop + reference phoneme context queued for the Tilawa v5
/// second-pass word verifier (`word-microscope.onnx`).
class CompletedWordSite {
  final int wordKey;
  final int ayahIdx;
  final int wordIdx;
  final int cropStartFrame40;
  final int cropEndFrame40;
  final Uint8List targetIds;
  final int curStart;
  final int curLen;
  final bool pausedAfter;

  /// Any short-vowel substitutions (`a/i/u` -> different `a/i/u`) observed by
  /// the streaming Zipformer inside `[ws, we)` during local DP alignment.
  final List<(int ci, int expId, int obsId)> streamingShortVowelSubs;

  /// Any distinct (non-makharij, non-labial-waw) consonant substitutions
  /// observed by the streaming Zipformer inside `[ws, we)` during local DP
  /// alignment (e.g. `ف -> م` in `تَفْرَحُونَ` -> `تَمْرَحُونَ`).
  final List<(int ci, int expId, int obsId)> streamingConsonantSubs;

  const CompletedWordSite({
    required this.wordKey,
    required this.ayahIdx,
    required this.wordIdx,
    required this.cropStartFrame40,
    required this.cropEndFrame40,
    required this.targetIds,
    required this.curStart,
    required this.curLen,
    required this.pausedAfter,
    this.streamingShortVowelSubs = const [],
    this.streamingConsonantSubs = const [],
  });

  /// Packs per-position streaming substitution hints into a `curLen`-byte
  /// array (`0` = no hint) for `tilawa_engine_verify_word`, or returns `null`
  /// when there are no hints.
  Uint8List? buildHintObsIds() {
    if (streamingShortVowelSubs.isEmpty && streamingConsonantSubs.isEmpty) {
      return null;
    }
    final hints = Uint8List(curLen);
    for (final (ci, _, obsId) in streamingShortVowelSubs) {
      if (ci >= 0 && ci < curLen && obsId > 0 && obsId < 256) {
        hints[ci] = obsId;
      }
    }
    for (final (ci, _, obsId) in streamingConsonantSubs) {
      if (ci >= 0 && ci < curLen && obsId > 0 && obsId < 256) {
        hints[ci] = obsId;
      }
    }
    return hints;
  }
}

const int _gram = 5;
const int _base = 40; // token ids are < 40

/// The whole Quran as one phoneme sequence (model token ids), from `assets/tilawa/phonemes-v3.txt` (the `p` field
/// of Tilawa's `ref-v3.json`, one ayah per line). A basmala is inserted before every surah except Al-Fatihah (whose
/// first ayah is the basmala) and At-Tawbah.
class Reference {
  final Uint8List ph;
  final Uint16List ayahOf;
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
    final ayahBuf = Uint16List(maxLen);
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

  /// Votes for alignment diagonals (`(refStart - queryOffset) >> 4`) matching
  /// 5-grams in `obs[hStart .. hStart + hLen)` and returns up to
  /// [maxCandidates] bucket keys sorted by descending vote count.
  ///
  /// When [skipBasmala] is true, 5-grams starting inside an inserted surah-header
  /// basmala (`isBasmala == 1`) are skipped so they don't crowd out real ayahs.
  List<int> findCandidateBuckets(
    List<int> obs,
    int hStart,
    int hLen, {
    int maxHits = _maxHits,
    int minVotes = 2,
    int maxCandidates = 40,
    bool skipBasmala = false,
  }) {
    final votes = <int, int>{};
    final keys = _keys;
    final starts = _starts;
    final basmala = isBasmala;
    for (int k = 0; k + _gram <= hLen; k++) {
      int key = 0;
      for (int j = 0; j < _gram; j++) {
        key = key * _base + obs[hStart + k + j];
      }
      final lo = _lowerBound(key);
      if (lo >= keys.length || keys[lo] != key) continue;
      final hi = _upperBound(key, lo);
      if (hi - lo > maxHits) continue;
      for (int idx = lo; idx < hi; idx++) {
        final pos = starts[idx];
        if (skipBasmala && basmala[pos] == 1) continue;
        final b = (pos - k) >> 4;
        votes[b] = (votes[b] ?? 0) + 1;
      }
    }
    if (votes.isEmpty) return const [];
    final entries =
        votes.entries.where((e) => e.value >= minVotes).toList()
          ..sort((x, y) => y.value - x.value);
    final limit = math.min(entries.length, maxCandidates);
    return [for (int i = 0; i < limit; i++) entries[i].key];
  }

  static const int tokenBase = _base;
  static const int gramLength = _gram;
  static const int _maxHits = 2000;
}

/// Precomputed flat typed phoneme alignment cost tables shared by
/// [WordFollower] and voice search.
class PhonemeCosts {
  final Uint8List isShortVowel = Uint8List(_base);
  final Uint8List isVowel = Uint8List(_base);
  // Tokens that legitimately appear as waqf->wasl endings after an ayah boundary
  // (omitted in phonemes-v3.txt): 1 = short vowel (a/i/u), 2 = tanween nasal (ن/ں).
  final Uint8List isAyahWasl = Uint8List(_base);
  // Flat `_base * _base` table marking acoustically similar consonant pairs
  // (makharij confusion groups + labial `و↔ب`/`و↔م`) that should be judged by
  // the acoustic verifier rather than triggering streaming `immediate_sub`.
  final Uint8List isSoftConsPair = Uint8List(_base * _base);
  final Float64List subTable = Float64List(_base * _base);

  PhonemeCosts(List<String> tokens) {
    for (final v in const ['a', 'i', 'u']) {
      final idx = tokens.indexOf(v);
      if (idx >= 0 && idx + 1 < _base) {
        isShortVowel[idx + 1] = 1;
        isVowel[idx + 1] = 1;
        isAyahWasl[idx + 1] = 1;
      }
    }
    for (final n in const ['ن', 'ں']) {
      final idx = tokens.indexOf(n);
      if (idx >= 0 && idx + 1 < _base) {
        isAyahWasl[idx + 1] = 2;
      }
    }
    for (final v in const ['A', 'I', 'U']) {
      final idx = tokens.indexOf(v);
      if (idx >= 0 && idx + 1 < _base) {
        isVowel[idx + 1] = 1;
      }
    }
    const softGroups = [
      'قك',
      'صس',
      'ضد',
      'طت',
      'حه',
      'عء',
      'ذزد',
      'ثست',
      'ظذزض',
      'خحغ',
      'شس',
      'وب',
      'وم',
    ];
    for (final g in softGroups) {
      final ids = <int>[];
      for (final r in g.runes) {
        final idx = tokens.indexOf(String.fromCharCode(r));
        if (idx >= 0 && idx + 1 < _base) ids.add(idx + 1);
      }
      for (final a in ids) {
        for (final b in ids) {
          if (a != b) isSoftConsPair[a * _base + b] = 1;
        }
      }
    }
    subTable.fillRange(0, subTable.length, 1.0);
    for (int i = 0; i < _base; i++) {
      subTable[i * _base + i] = 0.0;
    }
    for (final (s, l) in const [('a', 'A'), ('i', 'I'), ('u', 'U')]) {
      final si = tokens.indexOf(s) + 1;
      final li = tokens.indexOf(l) + 1;
      if (si > 0 && li > 0 && si < _base && li < _base) {
        subTable[si * _base + li] = 0.3;
        subTable[li * _base + si] = 0.3;
      }
    }
  }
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

  /// Parallel 40 ms output frame index for each observed phoneme (`-1` if omitted).
  final List<int> _obsFrames = [];

  /// Start index in `_obs` of the current contiguous recitation segment
  /// (advanced on initial lock and on backtrack so stale pre-backtrack audio
  /// cannot contaminate forward alignment costs).
  int _obsSegmentStart = 0;

  bool _locked = false;
  bool get locked => _locked;

  /// Index into `ref` just past the last matched phoneme.
  int _pos = 0;
  WordPos? current;

  /// Words recited so far (not basmala), keyed by [wordKey].
  final Set<int> revealed = {};

  /// Words revealed manually via the Hint button, keyed by [wordKey].
  final Set<int> hinted = {};

  /// Words automatically detected as recitation mistakes (when
  /// [enableMistakeDetection] is true), keyed by [wordKey].
  final Set<int> mistakes = {};

  /// Detector trigger reason for each flagged mistake key (for diagnostics).
  final Map<int, String> mistakeTriggers = {};

  /// Optional human-readable slip reason (e.g. 'Vowel slip', 'Letter slip')
  /// set when the second-pass word verifier flags a pronunciation slip.
  final Map<int, String> slipLabels = {};

  /// Completed words whose streaming check passed and are ready for second-pass
  /// verification by `word-microscope.onnx`. Drained by `Recitation`.
  final List<CompletedWordSite> pendingVerifierSites = [];
  final Set<int> _verifierQueued = {};
  final List<_PendingWord> _pendingV5Sites = [];

  /// Records a second-pass verifier slip on [key] if not already flagged or hinted.
  /// Returns true if the display state changed.
  bool recordVerifierSlip(int key, String trigger, {String? label}) {
    lastChangedKeys.clear();
    if (mistakes.contains(key) || hinted.contains(key)) return false;
    mistakes.add(key);
    mistakeTriggers[key] = trigger;
    if (label != null && label.isNotEmpty) {
      slipLabels[key] = label;
    }
    lastChangedKeys.add(key);
    revealed.add(key);
    return true;
  }

  /// Returns up to the last [maxCount] observed phoneme token IDs.
  List<int> recentObservedPhonemes([int maxCount = 80]) {
    if (_obs.isEmpty || maxCount <= 0) return const [];
    final start = math.max(0, _obs.length - maxCount);
    return _obs.sublist(start);
  }

  /// Phonemes heard since the position last moved; a stall mistake is flagged
  /// at most once per stall position.
  int _sinceMove = 0;
  bool _mistakeGivenAtPos = false;
  int? _lastStallMistakeKey;
  int _lastStallObsLen = 0;

  /// Recently passed words awaiting ~1–2 words of forward lookahead before
  /// local verification (to detect skipped/substituted words).
  final List<_PendingWord> _pendingVerify = [];

  /// Words already verified clean in this session (avoids redundant checks on
  /// natural Hifz backtracking).
  final Set<int> _verifiedClean = {};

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

  // A wrong continuation / stall: this many fresh phonemes heard without moving
  // (after backtrack/restart checks fail) flags the stalled word as a mistake.
  static const int _stuckAfter = 8;

  // Natural Hifz backtracking / ayah restart detection: align ONLY the fresh
  // phonemes heard since stalling against earlier reference positions so
  // repeated phrases within an ayah (e.g. `وَلَا أَقُولُ` in 11:31) plus an
  // inserted word can never trigger a false jump back to an earlier occurrence.
  static const int _backtrackMinPhonemes = 8;
  static const int _backtrackMaxTail = 14;
  static const double _backtrackShortAccept = 0.12; // 8–9 fresh phonemes
  static const double _backtrackAccept = 0.18; // >= 10 fresh phonemes

  // Lookahead verification of recently passed words (~1 word ahead for skips).
  static const int _verifyLookahead = 5;
  static const int _maxVerifyGapWords = 4;

  // Auto-unlock if a fresh lock stalls before seeing this many clean word advances.
  static const int _minConfirmedWords = 2;
  static const double _confirmMoveCost = 0.38;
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
  final Uint8List _isShortVowel;
  final Uint8List _isVowel;
  final Uint8List _isAyahWasl;
  final Uint8List _isSoftConsPair;
  final Float64List _subTable;

  // Reusable DP rows (grown only when window width exceeds capacity; zero per-step allocs).
  Float64List _prevRow = Float64List(512);
  Float64List _curRow = Float64List(512);

  // Reusable local backtrace buffers for lookahead mistake verification.
  Float64List _btPrev = Float64List(128);
  Float64List _btCur = Float64List(128);
  Uint8List _btDir = Uint8List(48 * 128);
  Uint8List _skipRefBuf = Uint8List(128);

  WordFollower(
    Reference ref,
    List<String> tokens, {
    required int hintAyah,
    int? hintEndAyah,
    bool enableMistakeDetection = false,
  }) : this._withCosts(
         ref,
         PhonemeCosts(tokens),
         hintAyah: hintAyah,
         hintEndAyah: hintEndAyah,
         enableMistakeDetection: enableMistakeDetection,
       );

  WordFollower._withCosts(
    this.ref,
    PhonemeCosts costs, {
    required this.hintAyah,
    int? hintEndAyah,
    this.enableMistakeDetection = false,
  }) : hintEndAyah =
           (hintEndAyah ?? math.min(ref.ayahStart.length - 2, hintAyah + 14))
               .clamp(hintAyah, ref.ayahStart.length - 2),
       _isShortVowel = costs.isShortVowel,
       _isVowel = costs.isVowel,
       _isAyahWasl = costs.isAyahWasl,
       _isSoftConsPair = costs.isSoftConsPair,
       _subTable = costs.subTable;

  /// Adds decoded phonemes (token ids, without word boundaries or `foreign`). Returns whether anything shown
  /// changed: the current word, the revealed words, or a hint.
  bool push(List<int> phonemes, {List<int>? frames}) {
    lastChangedKeys.clear();
    if (phonemes.isEmpty) return false;
    _obs.addAll(phonemes);
    if (frames != null && frames.length == phonemes.length) {
      _obsFrames.addAll(frames);
    } else {
      for (int i = 0; i < phonemes.length; i++) {
        _obsFrames.add(-1);
      }
    }
    if (!_locked) {
      final hStart = math.max(0, _obs.length - _searchTail);
      final hLen = _obs.length - hStart;
      if (hLen >= _minLocalSearch) _search(_obs, hStart, hLen);
      return _locked;
    }

    final hStart = math.max(_obsSegmentStart, _obs.length - _tail);
    final hLen = _obs.length - hStart;
    final ayah = ref.ayahOf[_pos - 1];
    int lo = ref.ayahStart[math.max(0, ayah - 2)];
    while (lo < _pos && ref.isBasmala[lo] == 1) {
      lo++;
    }
    final hi = _forwardWindowEnd(_pos);

    final (end, cost, _) = _alignWithRunnerUp(
      _obs,
      hStart,
      hLen,
      lo,
      hi,
      _pos,
      maxStartRef: _pos,
      minEndRef: _pos,
    );
    lastCost = cost / hLen;
    if (end > _pos && lastCost <= _accept) {
      bool acceptMove = true;
      double moveRecentCost = lastCost;
      // Guard against `_tail` creeping forward on wrong/unrelated speech or a
      // single-word repetition while the older prefix of the 28-phoneme window
      // still matches cleanly: require the freshest 6 phonemes to match PAST
      // `_pos`, not back onto the word we just finished.
      if (hLen >= 6) {
        const recentLen = 6;
        final rStart = _obs.length - recentLen;
        final rLo = math.max(lo, _pos - 6);
        final rHi = math.min(hi, end + 4);
        if (rHi > rLo) {
          final (rEnd, rCost, _) = _alignWithRunnerUp(
            _obs,
            rStart,
            recentLen,
            rLo,
            rHi,
            end,
          );
          moveRecentCost = rCost / recentLen;
          if (moveRecentCost > 0.38 || rEnd <= _pos || rEnd < end - 2) {
            acceptMove = false;
          }
        }
      }
      if (acceptMove) {
        return _moveTo(
          end,
          from: _pos,
          moveCost: moveRecentCost,
        );
      }
    }

    _sinceMove += phonemes.length;

    // Tolerate a single-word Hifz repetition after a breath/pause (e.g.
    // `رَبَّنَا ... رَبَّنَا وَسِعْتَ` where the repeated word is 4–7 phonemes,
    // shorter than `_backtrackMinPhonemes`, or arrives in the same 320 ms chunk
    // as the first 1–3 phonemes of the next word): if the prefix of `_sinceMove`
    // cleanly matches the word just finished at `_pos`, advance
    // `_obsSegmentStart` to that fresh utterance so the duplicate neither
    // triggers a stall nor bleeds into `boundIns` of the following word.
    if (_sinceMove >= 4 &&
        _pos > lo &&
        ref.isBasmala[_pos - 1] == 0) {
      final pa = ref.ayahOf[_pos - 1];
      final pw = ref.wordOf[_pos - 1];
      int prevWStart = _pos - 1;
      while (prevWStart > lo &&
          ref.isBasmala[prevWStart - 1] == 0 &&
          ref.ayahOf[prevWStart - 1] == pa &&
          ref.wordOf[prevWStart - 1] == pw) {
        prevWStart--;
      }
      final prevWLen = _pos - prevWStart;
      if (prevWLen >= 4 && _sinceMove <= prevWLen + 4) {
        // The first 1–3 phonemes of the repeated word may have arrived in the
        // same chunk that finished the original utterance (before `_sinceMove`
        // started counting), so check up to 3 phonemes earlier while ensuring
        // `repStart >= _obsSegmentStart + prevWLen` (never matching the original).
        final minRepStart = _obsSegmentStart + prevWLen;
        for (int back = 0; back <= 3; back++) {
          final repStart = _obs.length - _sinceMove - back;
          if (repStart < minRepStart) break;
          if (repStart + prevWLen > _obs.length) continue;
          final (repEnd, repCost, _) = _alignWithRunnerUp(
            _obs,
            repStart,
            prevWLen,
            prevWStart,
            _pos,
            _pos,
          );
          if (repEnd == _pos && repCost / prevWLen <= 0.15) {
            _obsSegmentStart = repStart;
            _sinceMove = _obs.length - (repStart + prevWLen);
            _mistakeGivenAtPos = false;
            return false;
          }
        }
      }
    }

    // Tolerate natural Hifz backtracking / restarting an ayah: align ONLY the
    // fresh phonemes heard since stalling (`_sinceMove`) against earlier
    // positions `[lo, _pos)` so previously matched forward phonemes (such as a
    // repeated phrase in the same ayah) can never trigger a false loop back.
    if (_sinceMove >= _backtrackMinPhonemes && _pos > lo) {
      final bLen = math.min(_sinceMove, _backtrackMaxTail);
      final bStart = _obs.length - bLen;
      final (bEnd, bCost, _) = _alignWithRunnerUp(
        _obs,
        bStart,
        bLen,
        lo,
        _pos,
        _pos,
      );
      final maxNormCost =
          bLen >= 10 ? _backtrackAccept : _backtrackShortAccept;
      if (bEnd > 0 &&
          bEnd < _pos &&
          ref.isBasmala[bEnd - 1] == 0 &&
          bCost / bLen <= maxNormCost) {
        return _moveTo(
          bEnd,
          from: math.max(lo, bEnd - bLen),
          isBacktrack: true,
          segmentObsLen: bLen,
        );
      }
    }

    // Safeguard: if a brand-new lock immediately stalls without advancing,
    // assume the initial lock was wrong and return to searching.
    if (_postLockWordMoves < _minConfirmedWords &&
        _sinceMove >= _freshLockStuckAfter) {
      _unlock();
      return true;
    }
    if (enableMistakeDetection &&
        _postLockWordMoves >= _minConfirmedWords &&
        _sinceMove >= _stuckAfter &&
        !_mistakeGivenAtPos) {
      _mistakeGivenAtPos = true;
      bool anyFlagged = false;
      // Verify any earlier unverified words in `_pendingVerify` (e.g. a wrong
      // final word of the previous ayah right before stalling on a wrong next
      // ayah) against the pre-stall observation.
      final preStallEnd = _obs.length - _sinceMove;
      for (int idx = 0; idx + 1 < _pendingVerify.length; idx++) {
        final pw = _pendingVerify[idx];
        if (mistakes.contains(pw.key) ||
            hinted.contains(pw.key) ||
            _verifiedClean.contains(pw.key)) {
          continue;
        }
        if (_isWordMistake(
          pw.start,
          pw.end,
          _pos,
          obsEnd: preStallEnd,
          minRightContext: 2,
        )) {
          if (mistakes.add(pw.key)) {
            mistakeTriggers[pw.key] = 'stall_pending';
            lastChangedKeys.add(pw.key);
            anyFlagged = true;
          }
          if (revealed.add(pw.key)) {
            lastChangedKeys.add(pw.key);
          }
        }
      }
      final stalled = _stalledWord();
      if (stalled != null) {
        final k = wordKey(stalled.ayah, stalled.word);
        if (mistakes.add(k)) {
          mistakeTriggers[k] = 'stall';
          lastChangedKeys.add(k);
          _lastStallMistakeKey = k;
          _lastStallObsLen = _obs.length;
          anyFlagged = true;
        }
        if (revealed.add(k)) {
          lastChangedKeys.add(k);
        }
      }
      if (anyFlagged) return true;
    }
    return false;
  }

  void _unlock() {
    _locked = false;
    _pos = 0;
    current = null;
    revealed.clear();
    hinted.clear();
    mistakes.clear();
    mistakeTriggers.clear();
    slipLabels.clear();
    pendingVerifierSites.clear();
    _verifierQueued.clear();
    _pendingV5Sites.clear();
    _pendingVerify.clear();
    _verifiedClean.clear();
    _sinceMove = 0;
    _mistakeGivenAtPos = false;
    _lastStallMistakeKey = null;
    _lastStallObsLen = 0;
    _postLockWordMoves = 0;
    _clearPending();
    // Retain only the freshest phonemes so the stale wrong prefix doesn't
    // bias the new search.
    if (_obs.length > _minLocalSearch) {
      final drop = _obs.length - _minLocalSearch;
      _obs.removeRange(0, drop);
      _obsFrames.removeRange(0, drop);
    }
    _obsSegmentStart = 0;
  }

  /// Upper bound (exclusive) in `ref.ph` for forward alignment from `pos`.
  ///
  /// Strictly forbids skipping an entire ayah (`<= ayahStart[curAyah + 2]`) and
  /// limits forward reach to the remainder of the current word plus the next 2
  /// non-basmala words (or 3 if the 2nd word is very short, < 6 phonemes),
  /// allowing crossing at most 1 wrong/skipped word while preventing jumps down
  /// the page.
  int _forwardWindowEnd(int pos) {
    if (pos >= ref.length) return ref.length;
    final curAyah = ref.ayahOf[pos - 1];
    final ayahCeiling =
        ref.ayahStart[math.min(ref.ayahStart.length - 1, curAyah + 2)];

    int i = pos;
    // Finish remainder of the current word if `pos` is mid-word.
    final curW = ref.wordOf[pos - 1];
    final curB = ref.isBasmala[pos - 1];
    while (i < ayahCeiling &&
        ref.ayahOf[i] == curAyah &&
        ref.wordOf[i] == curW &&
        ref.isBasmala[i] == curB) {
      i++;
    }

    int wordsAdded = 0;
    while (i < ayahCeiling) {
      // Skip optional basmala between surahs without counting it as a word.
      if (ref.isBasmala[i] == 1) {
        i++;
        continue;
      }
      final a = ref.ayahOf[i];
      final w = ref.wordOf[i];
      while (i < ayahCeiling &&
          ref.isBasmala[i] == 0 &&
          ref.ayahOf[i] == a &&
          ref.wordOf[i] == w) {
        i++;
      }
      wordsAdded++;
      if (wordsAdded >= 3) {
        break;
      }
    }
    return i;
  }

  void _clearPending() {
    _pendingEnd = null;
    _pendingObsLen = 0;
    _pendingConfirmations = 0;
    _pendingIsLocal = false;
  }

  /// Moves to `end`, revealing the words matched in `[from, end)`.
  ///
  /// Returns `true` only when the visible word position, revealed set, hinted
  /// set, or mistakes set changed (intra-word phoneme movement does not trigger
  /// UI rebuilds).
  bool _moveTo(
    int end, {
    required int from,
    bool isInitialLock = false,
    bool isBacktrack = false,
    int? segmentObsLen,
    double moveCost = 0.0,
  }) {
    final prevPos = _pos;
    final phonemeMoved = end != _pos;
    if (phonemeMoved) {
      _sinceMove = 0;
      _mistakeGivenAtPos = false;
    }
    if (segmentObsLen != null) {
      _obsSegmentStart = math.max(0, _obs.length - segmentObsLen);
    }
    _pos = end;
    final prevCurrent = current;
    final nextCurrent = ref.posAt(end - 1);
    current = nextCurrent;
    final wordChanged = nextCurrent != prevCurrent;
    if (wordChanged) {
      if (!isInitialLock &&
          !isBacktrack &&
          prevCurrent != null &&
          end > prevPos &&
          lastCost <= _confirmMoveCost) {
        // Count every distinct non-basmala word entered in `[prevPos, end)` so
        // a fast chunk crossing two short words (e.g. `هuمu|ل`) increments by 2.
        int prevA = prevCurrent.basmala ? -1 : prevCurrent.ayah;
        int prevW = prevCurrent.basmala ? -1 : prevCurrent.word;
        for (int i = prevPos; i < end; i++) {
          if (ref.isBasmala[i] == 1) continue;
          final a = ref.ayahOf[i];
          final w = ref.wordOf[i];
          if (a != prevA || w != prevW) {
            _postLockWordMoves++;
            prevA = a;
            prevW = w;
          }
        }
      }
      if (prevCurrent != null && !prevCurrent.basmala) {
        lastChangedKeys.add(wordKey(prevCurrent.ayah, prevCurrent.word));
      }
      if (!nextCurrent.basmala) {
        lastChangedKeys.add(wordKey(nextCurrent.ayah, nextCurrent.word));
      }
    }
    if (isBacktrack &&
        _lastStallMistakeKey != null &&
        (_obs.length - _lastStallObsLen) <= 10) {
      // A clean Hifz restart arrived right after a stall flag — retract it.
      final retracted = _lastStallMistakeKey!;
      if (mistakes.remove(retracted)) {
        mistakeTriggers.remove(retracted);
        lastChangedKeys.add(retracted);
      }
      _lastStallMistakeKey = null;
    }
    for (int i = math.max(0, from); i < end; i++) {
      if (ref.isBasmala[i] == 0) {
        final k = wordKey(ref.ayahOf[i], ref.wordOf[i]);
        if (revealed.add(k)) {
          lastChangedKeys.add(k);
        }
      }
    }
    if (isBacktrack || isInitialLock) {
      _pendingVerify.clear();
      _pendingV5Sites.clear();
      if (isBacktrack && !nextCurrent.basmala) {
        final backKey = wordKey(nextCurrent.ayah, nextCurrent.word);
        _verifiedClean.removeWhere((k) => k >= backKey);
        _verifierQueued.removeWhere((k) => k >= backKey);
      }
    } else if (enableMistakeDetection &&
        end > prevPos &&
        _postLockWordMoves >= _minConfirmedWords) {
      _enqueueAndVerifyPassedWords(prevPos, end, from: from, moveCost: moveCost);
    }
    return lastChangedKeys.isNotEmpty;
  }

  /// Tracks words newly finished in `(prevPos, end]` and runs local lookahead
  /// verification once the reciter is ~1–2 words (`_verifyLookahead` phonemes)
  /// past each word, flagging skipped or substituted words in [mistakes].
  ///
  /// When a single forward jump skips more than [_maxVerifyGapWords] words,
  /// clears the pending verification queue instead of verifying across the gap
  /// (larger skips are handled by stall detection).
  void _enqueueAndVerifyPassedWords(
    int prevPos,
    int end, {
    required int from,
    required double moveCost,
  }) {
    final passed = <_PendingWord>[];
    int i = math.max(0, prevPos - 1);
    // Walk back to the start of the word containing `prevPos - 1`.
    int wStart = i;
    final startAyah = ref.ayahOf[i];
    final startWord = ref.wordOf[i];
    final startBasmala = ref.isBasmala[i];
    while (wStart > 0 &&
        ref.ayahOf[wStart - 1] == startAyah &&
        ref.wordOf[wStart - 1] == startWord &&
        ref.isBasmala[wStart - 1] == startBasmala) {
      wStart--;
    }

    while (wStart < end) {
      final a = ref.ayahOf[wStart];
      final w = ref.wordOf[wStart];
      final b = ref.isBasmala[wStart];
      int wEnd = wStart + 1;
      while (wEnd < ref.length &&
          ref.ayahOf[wEnd] == a &&
          ref.wordOf[wEnd] == w &&
          ref.isBasmala[wEnd] == b) {
        wEnd++;
      }
      if (wEnd > end) break;
      if (wEnd > prevPos && b == 0) {
        passed.add(_PendingWord(wStart, wEnd, wordKey(a, w), moveCost));
      }
      wStart = wEnd;
    }

    if (passed.length > _maxVerifyGapWords) {
      _pendingVerify.clear();
      _pendingV5Sites.clear();
      return;
    }

    for (final pw in passed) {
      if (_verifiedClean.contains(pw.key) ||
          mistakes.contains(pw.key) ||
          hinted.contains(pw.key)) {
        continue;
      }
      // Immediate substitution check as soon as a word finishes (zero delay!),
      // without waiting for `_verifyLookahead` phonemes of the next word.
      if (_isWordMistake(
        pw.start,
        pw.end,
        end,
        minRightContext: 0,
        allowSkipHypothesis: false,
      )) {
        if (mistakes.add(pw.key)) {
          mistakeTriggers[pw.key] = 'immediate_sub';
          lastChangedKeys.add(pw.key);
        }
        if (revealed.add(pw.key)) {
          lastChangedKeys.add(pw.key);
        }
        continue;
      }
      if (!_pendingVerify.any((e) => e.key == pw.key)) {
        _pendingVerify.add(pw);
      }
    }

    // Also check the current word immediately if `_pos` just finished all of
    // its core phonemes (`remCore == 0`, e.g. final word of an ayah where only
    // an optional short vowel remains or `_pos == curEnd`).
    final cur = current;
    if (cur != null && !cur.basmala && end > 0 && end <= ref.length) {
      final ck = wordKey(cur.ayah, cur.word);
      if (!mistakes.contains(ck) &&
          !hinted.contains(ck) &&
          !_verifiedClean.contains(ck)) {
        int curStart = end - 1;
        while (curStart > 0 &&
            ref.isBasmala[curStart - 1] == 0 &&
            ref.ayahOf[curStart - 1] == cur.ayah &&
            ref.wordOf[curStart - 1] == cur.word) {
          curStart--;
        }
        int curEnd = end;
        while (curEnd < ref.length &&
            ref.isBasmala[curEnd] == 0 &&
            ref.ayahOf[curEnd] == cur.ayah &&
            ref.wordOf[curEnd] == cur.word) {
          curEnd++;
        }
        int remCore = 0;
        for (int k = end; k < curEnd; k++) {
          if (_isShortVowel[ref.ph[k]] == 0) remCore++;
        }
        if (remCore == 0 &&
            _isWordMistake(
              curStart,
              curEnd,
              end,
              minRightContext: 0,
              allowSkipHypothesis: false,
            )) {
          if (mistakes.add(ck)) {
            mistakeTriggers[ck] = 'current_word_sub';
            lastChangedKeys.add(ck);
          }
          if (revealed.add(ck)) {
            lastChangedKeys.add(ck);
          }
        }
      }
    }

    while (_pendingVerify.isNotEmpty &&
        end - _pendingVerify.first.end >= _verifyLookahead) {
      final pw = _pendingVerify.removeAt(0);
      if (mistakes.contains(pw.key) || hinted.contains(pw.key)) continue;
      if (_isWordMistake(
        pw.start,
        pw.end,
        end,
        captureSite: true,
        pausedAfter: false,
      )) {
        if (mistakes.add(pw.key)) {
          mistakeTriggers[pw.key] = 'lookahead_verify';
          lastChangedKeys.add(pw.key);
        }
        if (revealed.add(pw.key)) {
          lastChangedKeys.add(pw.key);
        }
      } else {
        _verifiedClean.add(pw.key);
      }
    }

    // Drain any clean words whose v5 verifier site was deferred until their
    // following word completed so `targetIds` can bracket `prev | cur | next`
    // without chopping off `cur`'s final vowel.
    if (_pendingV5Sites.isNotEmpty) {
      final remaining = <_PendingWord>[];
      for (final pw in _pendingV5Sites) {
        if (mistakes.contains(pw.key) ||
            hinted.contains(pw.key) ||
            _verifierQueued.contains(pw.key)) {
          continue;
        }
        final nextEnd = _nextWordEnd(pw.end);
        if (end >= nextEnd || end - pw.end >= 18) {
          _isWordMistake(
            pw.start,
            pw.end,
            end,
            captureSite: true,
            pausedAfter: false,
            forceQueueV5: true,
            v5Only: true,
          );
        } else {
          remaining.add(pw);
        }
      }
      _pendingV5Sites
        ..clear()
        ..addAll(remaining);
    }
  }

  /// End index (exclusive) of the first non-basmala word starting at or after
  /// [afterPos], or [afterPos] if at the end of the Quran.
  int _nextWordEnd(int afterPos) {
    int i = afterPos;
    while (i < ref.length && ref.isBasmala[i] == 1) {
      i++;
    }
    if (i >= ref.length) return afterPos;
    final na = ref.ayahOf[i];
    final nw = ref.wordOf[i];
    while (i < ref.length &&
        ref.isBasmala[i] == 0 &&
        ref.ayahOf[i] == na &&
        ref.wordOf[i] == nw) {
      i++;
    }
    return i;
  }

  /// Verifies any remaining words in `_pendingVerify` AND (if finished) the
  /// current word when the reciter pauses (e.g. at the end of an ayah) or when
  /// the session stops. Returns `true` if any new mistake was flagged (updating
  /// [lastChangedKeys] so the UI updates immediately).
  bool verifyAtPause() {
    lastChangedKeys.clear();
    if (!enableMistakeDetection ||
        !_locked ||
        _postLockWordMoves < _minConfirmedWords) {
      return false;
    }
    bool flagged = false;
    // 1. Check any older words waiting in `_pendingVerify` that already have
    //    at least 2 phonemes of right context.
    while (_pendingVerify.isNotEmpty) {
      final pw = _pendingVerify.first;
      if (_pos - pw.end < 2) break;
      _pendingVerify.removeAt(0);
      if (mistakes.contains(pw.key) ||
          hinted.contains(pw.key) ||
          _verifiedClean.contains(pw.key)) {
        continue;
      }
      if (_isWordMistake(
        pw.start,
        pw.end,
        _pos,
        minRightContext: 2,
        captureSite: true,
        pausedAfter: false,
        forceQueueV5: true,
      )) {
        if (mistakes.add(pw.key)) {
          mistakeTriggers[pw.key] = 'pause_verify';
          lastChangedKeys.add(pw.key);
          flagged = true;
        }
        if (revealed.add(pw.key)) {
          lastChangedKeys.add(pw.key);
        }
      } else {
        _verifiedClean.add(pw.key);
      }
    }

    // Flush any deferred v5 verifier sites when the reciter pauses/stops so
    // words whose nextWord was still in progress are still verified.
    if (_pendingV5Sites.isNotEmpty) {
      final deferred = List<_PendingWord>.of(_pendingV5Sites);
      _pendingV5Sites.clear();
      for (final pw in deferred) {
        if (mistakes.contains(pw.key) ||
            hinted.contains(pw.key) ||
            _verifierQueued.contains(pw.key)) {
          continue;
        }
        _isWordMistake(
          pw.start,
          pw.end,
          _pos,
          minRightContext: 2,
          captureSite: true,
          pausedAfter: false,
          forceQueueV5: true,
          v5Only: true,
        );
      }
    }

    // 2. Check the current word itself if the reciter has finished all of its
    //    core phonemes (`remCore == 0`, so mid-word pauses / long madds are
    //    never false-flagged). Only substitution checks run (never skip check).
    final cur = current;
    if (cur != null && !cur.basmala && _pos > 0 && _pos <= ref.length) {
      final a = cur.ayah;
      final w = cur.word;
      final k = wordKey(a, w);
      if (!mistakes.contains(k) &&
          !hinted.contains(k) &&
          !_verifiedClean.contains(k)) {
        int curStart = _pos - 1;
        while (curStart > 0 &&
            ref.isBasmala[curStart - 1] == 0 &&
            ref.ayahOf[curStart - 1] == a &&
            ref.wordOf[curStart - 1] == w) {
          curStart--;
        }
        int curEnd = _pos;
        while (curEnd < ref.length &&
            ref.isBasmala[curEnd] == 0 &&
            ref.ayahOf[curEnd] == a &&
            ref.wordOf[curEnd] == w) {
          curEnd++;
        }
        int remCore = 0;
        for (int idx = _pos; idx < curEnd; idx++) {
          if (_isShortVowel[ref.ph[idx]] == 0) remCore++;
        }
        if (remCore == 0 &&
            _isWordMistake(
              curStart,
              curEnd,
              _pos,
              minRightContext: 0,
              allowSkipHypothesis: false,
              captureSite: true,
              pausedAfter: true,
            )) {
          if (mistakes.add(k)) {
            mistakeTriggers[k] = 'pause_current_sub';
            lastChangedKeys.add(k);
            flagged = true;
          }
          if (revealed.add(k)) {
            lastChangedKeys.add(k);
          }
        }
      }
    }
    return flagged;
  }

  /// Verifies any remaining words in `_pendingVerify` and the finished current
  /// word when a session stops.
  void flushPendingVerification() {
    verifyAtPause();
  }

  /// Verifies whether word `ref[ws..we)` was skipped or substituted using a
  /// bracketed local DP backtrace + skip-hypothesis comparison against the
  /// recent observation tail.
  bool _isWordMistake(
    int ws,
    int we,
    int refEnd, {
    int? obsEnd,
    int minRightContext = 4,
    bool allowSkipHypothesis = true,
    bool captureSite = false,
    bool pausedAfter = false,
    bool forceQueueV5 = false,
    bool v5Only = false,
  }) {
    final wLen = we - ws;
    if (wLen <= 0) return false;
    final refPh = ref.ph;
    final isShort = _isShortVowel;
    final isVowel = _isVowel;
    double wDelMax = 0.0;
    int consTotal = 0;
    int coreTotal = 0;
    for (int k = ws; k < we; k++) {
      final r = refPh[k];
      wDelMax += isShort[r] != 0 ? 0.5 : 1.0;
      if (isVowel[r] == 0) consTotal++;
      if (isShort[r] == 0) coreTotal++;
    }
    if (wDelMax < 2.0) return false;

    final ctxLo = math.max(0, ws - 24);
    final ctxHi = math.min(ref.length, math.min(refEnd, we + 18));
    if (minRightContext > 0) {
      if (ctxHi < we + minRightContext || ws <= ctxLo) return false;
    } else {
      if (ctxHi <= ws || ws <= ctxLo) return false;
    }

    final effectiveObsEnd = (obsEnd ?? _obs.length).clamp(0, _obs.length);
    final availObs = effectiveObsEnd - _obsSegmentStart;
    if (availObs < 4) return false;
    final m = ctxHi - ctxLo;
    final n = math.min(availObs, (ctxHi - ws) + 12).clamp(1, 44);
    final obsStart = effectiveObsEnd - n;

    final stride = m + 1;
    if (_btPrev.length < stride) {
      _btPrev = Float64List(stride * 2);
      _btCur = Float64List(stride * 2);
    }
    final dirNeeded = (n + 1) * stride;
    if (_btDir.length < dirNeeded) {
      _btDir = Uint8List(dirNeeded * 2);
    }

    var prev = _btPrev;
    var cur = _btCur;
    final dir = _btDir;
    final refBasmala = ref.isBasmala;
    final subTable = _subTable;
    final isAyahWasl = _isAyahWasl;
    // `phonemes-v3.txt` stores every ayah in waqf form (omitting final harakah
    // and tanween). When the reciter continues in wasl across an ayah boundary,
    // allow up to 2 optional waqf->wasl ending phonemes (a/i/u and ن/ں) right
    // before `ws` so they are neither shifted into `w0` nor blamed on it.
    final isAyahStart =
        ws > 0 &&
        (refBasmala[ws - 1] == 1 || ref.ayahOf[ws - 1] != ref.ayahOf[ws]);
    final ayahStartCol = isAyahStart ? (ws - ctxLo) : -1;

    prev.fillRange(0, stride, 0.0); // free start in reference context
    for (int i = 1; i <= n; i++) {
      final rowOff = i * stride;
      final obsTok = _obs[obsStart + i - 1];
      final subRow = obsTok * _base;
      final waslKind = isAyahWasl[obsTok];
      cur[0] = i.toDouble();
      dir[rowOff] = 2; // insertion
      double prevLeft = i.toDouble();
      double prevDiag = prev[0];
      for (int j = 1; j <= m; j++) {
        final k = ctxLo + j - 1;
        final r = refPh[k];
        final del =
            refBasmala[k] == 1
                ? 0.02
                : isShort[r] != 0
                ? 0.5
                : 1.0;
        final cDiag = prevDiag + subTable[subRow + r];
        final upVal = prev[j];
        final insCost =
            (j == ayahStartCol && waslKind != 0)
                ? (waslKind == 1 ? 0.05 : 0.15)
                : 1.0;
        final cUp = upVal + insCost;
        final cLeft = prevLeft + del;
        double best;
        int d;
        if (cDiag <= cUp && cDiag <= cLeft) {
          best = cDiag;
          d = 1;
        } else if (cUp <= cLeft) {
          best = cUp;
          d = 2;
        } else {
          best = cLeft;
          d = 3;
        }
        cur[j] = best;
        dir[rowOff + j] = d;
        prevLeft = best;
        prevDiag = upVal;
      }
      final t = prev;
      prev = cur;
      cur = t;
    }
    _btPrev = prev;
    _btCur = cur;

    int bestJ = 1;
    double fullBest = prev[1];
    for (int j = 2; j <= m; j++) {
      final c = prev[j];
      if (c < fullBest - 1e-9 || (c < fullBest + 1e-9 && j > bestJ)) {
        fullBest = c;
        bestJ = j;
      }
    }

    final alignedEnd = ctxLo + bestJ;
    if (minRightContext > 0 && alignedEnd < we + minRightContext) return false;
    if (minRightContext == 0 && alignedEnd < ctxHi - 1) return false;

    // Locate the immediately preceding non-basmala word `[prevWs, prevWe)` inside
    // `[ctxLo, ws)` for second-pass verifier context.
    int prevWe = ws;
    while (prevWe > ctxLo && refBasmala[prevWe - 1] == 1) {
      prevWe--;
    }
    int prevWs = prevWe;
    if (prevWe > ctxLo) {
      final pa = ref.ayahOf[prevWe - 1];
      final pwIdx = ref.wordOf[prevWe - 1];
      while (prevWs > ctxLo &&
          refBasmala[prevWs - 1] == 0 &&
          ref.ayahOf[prevWs - 1] == pa &&
          ref.wordOf[prevWs - 1] == pwIdx) {
        prevWs--;
      }
      // Only include prev word if it wasn't clipped by ctxLo.
      if (prevWs > 0 &&
          refBasmala[prevWs - 1] == 0 &&
          ref.ayahOf[prevWs - 1] == pa &&
          ref.wordOf[prevWs - 1] == pwIdx) {
        prevWs = prevWe;
      }
    }

    // Locate the immediately following non-basmala word `[nextWs, nextWe)` inside
    // `[we, ctxHi)` so we can distinguish an extraneous word inserted between
    // two clean words from bleed-over of a substituted/longer next word.
    int nextWs = we;
    while (nextWs < ctxHi && refBasmala[nextWs] == 1) {
      nextWs++;
    }
    int nextWe = nextWs;
    bool nextWordFull = false;
    if (nextWs < ctxHi) {
      final na = ref.ayahOf[nextWs];
      final nw = ref.wordOf[nextWs];
      while (nextWe < ctxHi &&
          refBasmala[nextWe] == 0 &&
          ref.ayahOf[nextWe] == na &&
          ref.wordOf[nextWe] == nw) {
        nextWe++;
      }
      nextWordFull =
          nextWe >= ref.length ||
          refBasmala[nextWe] != 0 ||
          ref.ayahOf[nextWe] != na ||
          ref.wordOf[nextWe] != nw;
    }

    // Backtrace to measure cost, matched phonemes, consonant errors, and core
    // (consonant + long vowel) errors specifically within `[ws, we)`, plus
    // right-boundary insertions and match quality of the following word.
    double wCost = 0.0;
    double subOrInsCost = 0.0;
    int boundIns = 0;
    int ayahWaslIns = 0;
    int rightBoundIns = 0;
    int rightBoundCons = 0;
    int wordIns = 0;
    int wordInsCons = 0;
    int wExact = 0;
    int wNear = 0;
    int consMatched = 0;
    int consErr = 0;
    int hardConsErr = 0;
    int coreErr = 0;
    int nextConsMatched = 0;
    int nextConsErr = 0;
    int nextWordMatched = 0;
    int prevMinF = -1;
    int prevMaxF = -1;
    int curMinF = -1;
    int curMaxF = -1;
    int nextMinF = -1;
    int nextMaxF = -1;
    List<(int ci, int expId, int obsId)>? streamSvSubs;
    List<(int ci, int expId, int obsId)>? streamConsSubs;
    int bi = n;
    int bj = bestJ;
    while (bi > 0) {
      final d = dir[bi * stride + bj];
      if (d == 1) {
        final rk = ctxLo + bj - 1;
        final r = refPh[rk];
        final obsIdx = obsStart + bi - 1;
        final frame = _obsFrames[obsIdx];
        final obsTok = _obs[obsIdx];
        final sc = subTable[obsTok * _base + r];
        if (rk >= ws && rk < we) {
          if (frame >= 0) {
            if (curMinF < 0 || frame < curMinF) curMinF = frame;
            if (frame > curMaxF) curMaxF = frame;
          }
          wCost += sc;
          if (sc == 0.0) {
            wExact++;
            if (isVowel[r] == 0) consMatched++;
          } else if (sc < 0.5) {
            wNear++;
          } else {
            subOrInsCost += sc;
            if (isVowel[r] == 0) {
              consErr++;
              final isSoft =
                  isVowel[obsTok] == 0 &&
                  _isSoftConsPair[obsTok * _base + r] != 0;
              if (!isSoft) {
                hardConsErr++;
                if (isVowel[obsTok] == 0) {
                  (streamConsSubs ??= []).add((rk - ws, r, obsTok));
                }
              }
            }
            if (isShort[r] == 0) coreErr++;
            if (isShort[r] != 0 && isShort[obsTok] != 0) {
              (streamSvSubs ??= []).add((rk - ws, r, obsTok));
            }
          }
        } else if (rk >= nextWs && rk < nextWe) {
          if (frame >= 0) {
            if (nextMinF < 0 || frame < nextMinF) nextMinF = frame;
            if (frame > nextMaxF) nextMaxF = frame;
          }
          if (sc == 0.0) {
            nextWordMatched++;
            if (isVowel[r] == 0) nextConsMatched++;
          } else if (sc >= 0.5 && isVowel[r] == 0) {
            nextConsErr++;
          }
        } else if (rk >= prevWs && rk < prevWe) {
          if (frame >= 0) {
            if (prevMinF < 0 || frame < prevMinF) prevMinF = frame;
            if (frame > prevMaxF) prevMaxF = frame;
          }
        }
        bi--;
        bj--;
      } else if (d == 2) {
        final posRef = ctxLo + bj;
        final o = _obs[obsStart + bi - 1];
        if (posRef > ws && posRef < we) {
          wCost += 1.0;
          subOrInsCost += 1.0;
          wordIns++;
          if (isVowel[o] == 0) {
            consErr++;
            hardConsErr++;
            wordInsCons++;
          }
          if (isShort[o] == 0) coreErr++;
        } else if (posRef == ws || posRef == we) {
          if (posRef == ws &&
              isAyahStart &&
              isAyahWasl[o] != 0 &&
              ayahWaslIns < 2) {
            ayahWaslIns++;
          } else {
            boundIns++;
            if (posRef == we) {
              rightBoundIns++;
              if (isVowel[o] == 0) rightBoundCons++;
            }
          }
        } else if (posRef > nextWs && posRef < nextWe) {
          if (isVowel[o] == 0) nextConsErr++;
        }
        bi--;
      } else {
        final rk = ctxLo + bj - 1;
        final r = refPh[rk];
        if (rk >= ws && rk < we) {
          wCost += isShort[r] != 0 ? 0.5 : 1.0;
          if (isVowel[r] == 0) {
            consErr++;
            hardConsErr++;
          }
          if (isShort[r] == 0) coreErr++;
        } else if (rk >= nextWs && rk < nextWe) {
          if (isVowel[r] == 0) nextConsErr++;
        }
        bj--;
      }
    }

    final alignedStart = ctxLo + bj;
    // Word must be bracketed on the left too so truncated windows never false-flag.
    if (alignedStart > ws) return false;

    // Extraneous word inserted right after this word (before a cleanly-recited
    // next word), e.g. Hud 11:31 `وَلَا أَقُولُ [لَكُمْ] إِنِّي`: flag the word
    // before the extra word. Requiring the following word to match cleanly
    // ensures a substituted/longer next word never bleeds backward to blame W.
    final isExtraWordAfter =
        minRightContext > 0 &&
        nextConsErr == 0 &&
        (nextConsMatched >= 1 || nextWordMatched >= 2) &&
        ((rightBoundIns >= 4 && rightBoundCons >= 2) ||
            (consMatched == consTotal &&
                (wordIns + rightBoundIns) >= 4 &&
                (wordInsCons + rightBoundCons) >= 2));
    if (isExtraWordAfter) return true;

    final matchRatio = (wExact + 0.5 * wNear) / wLen;
    final consMatchRate = consTotal > 0 ? consMatched / consTotal : 1.0;
    final consErrRate = consTotal > 0 ? consErr / consTotal : 0.0;
    // Only count word-boundary insertions when the word itself already has
    // internal consonant errors, so a neighboring wrong word cannot bleed into
    // a clean word and cause an off-by-1 false positive.
    final effBoundIns = consErr > 0 ? 0.5 * boundIns : 0.0;
    final errWithBound = (wCost + effBoundIns) / wDelMax;
    // Require >= 2.0 spoken mismatch (substitutions/insertions) to call a word
    // substituted, so fast-Hadr CTC tail compression (e.g. `مَثَلُ` -> `فa`,
    // which has <= 1.0 sub cost + deleted tail) is never false-flagged.
    final hasSpokenMismatch = (subOrInsCost + effBoundIns) >= 2.0;

    // Morphological / same-root mutashabiha substitution on longer words
    // (e.g. الْأَخْسَرُونَ -> الْخَاسِرُونَ or الْعَالَمِينَ -> الظَّالِمِينَ):
    // shares the 3-letter root but differs by >= 2 core letters (consonants or
    // long vowels A/I/U) with >= 3.0 total error and >= 2.0 spoken sub/ins cost.
    final isMorphSub =
        coreTotal >= 5 &&
        wCost >= 3.0 &&
        errWithBound >= 0.40 &&
        subOrInsCost >= 2.0 &&
        coreErr >= 2;
    if (isMorphSub) return true;

    void maybeQueueVerifierSite() {
      if (!captureSite || curMinF < 0 || curMaxF < curMinF) return;
      final a = ref.ayahOf[ws];
      final w = ref.wordOf[ws];
      final k = wordKey(a, w);
      if (_verifierQueued.contains(k)) return;

      // Detect mid-ayah waqf pause: a >= 640 ms gap (16 frames at 40 ms) before
      // the next word means the reciter paused on this word (dropping final harakah).
      // Shorter 400–600 ms gaps naturally occur across shadda holds and 2-harakah
      // ghunnah/madd without pausing (e.g. `حَيًّا وَيَحِقَّ الْقَوْلُ`).
      final effectivePausedAfter =
          pausedAfter || (nextMinF >= 0 && (nextMinF - curMaxF) >= 16);

      // If `nextWord` is still in progress (not yet finished in `ctxHi`) and
      // the reciter didn't pause, defer v5 queuing briefly until `nextWord`
      // completes so `targetIds` brackets `prev | cur | next` cleanly without
      // clamping/chopping off `cur`'s final vowel.
      if (!forceQueueV5 &&
          !effectivePausedAfter &&
          nextWs < ctxHi &&
          !nextWordFull) {
        if (!_pendingV5Sites.any((e) => e.key == k)) {
          _pendingV5Sites.add(_PendingWord(ws, we, k, 0.0));
        }
        return;
      }

      if (!_verifierQueued.add(k)) return;

      // Keep crop <= ~80 40 ms frames (~3.2s) so it fits within word-microscope's 3.8s max.
      const int maxSpan40 = 78;
      int startF = curMinF;
      int endF = curMaxF;
      bool usePrev = false;
      bool useNext = false;
      // Only include prevWord if it is acoustically adjacent (< 640 ms gap),
      // so a long silence before this word doesn't skew per-crop CMVN.
      if (prevWs < prevWe &&
          prevMinF >= 0 &&
          prevMaxF >= 0 &&
          (curMinF - prevMaxF) < 16 &&
          prevMinF <= startF &&
          (endF - prevMinF) <= maxSpan40) {
        startF = prevMinF;
        usePrev = true;
      }
      if (!effectivePausedAfter &&
          nextWordFull &&
          nextWs < nextWe &&
          alignedEnd >= nextWe &&
          nextMaxF >= endF &&
          (nextMaxF - startF) <= maxSpan40) {
        endF = nextMaxF;
        useNext = true;
      }

      final prevLen = usePrev ? (prevWe - prevWs) : 0;
      final curLen = we - ws;
      final nextLen = useNext ? (nextWe - nextWs) : 0;
      final targetIds = Uint8List(prevLen + curLen + nextLen);
      int off = 0;
      if (usePrev) {
        for (int idx = prevWs; idx < prevWe; idx++) {
          targetIds[off++] = refPh[idx];
        }
      }
      for (int idx = ws; idx < we; idx++) {
        targetIds[off++] = refPh[idx];
      }
      if (useNext) {
        for (int idx = nextWs; idx < nextWe; idx++) {
          targetIds[off++] = refPh[idx];
        }
      }

      // When `nextWord` isn't included in `targetIds` and the reciter didn't
      // pause after `cur`, clamp the crop tail at `nextMinF` so the onset of
      // the unbracketed next word doesn't bleed into `cur`'s final vowel.
      final cropEnd =
          (!useNext && !effectivePausedAfter && nextMinF >= 0)
              ? math.min(endF + 6, math.max(endF + 1, nextMinF))
              : endF + 6;

      pendingVerifierSites.add(
        CompletedWordSite(
          wordKey: k,
          ayahIdx: a,
          wordIdx: w,
          cropStartFrame40: math.max(0, startF - 2),
          cropEndFrame40: cropEnd,
          targetIds: targetIds,
          curStart: prevLen,
          curLen: curLen,
          pausedAfter: effectivePausedAfter,
          streamingShortVowelSubs:
              streamSvSubs != null ? streamSvSubs.reversed.toList() : const [],
          streamingConsonantSubs:
              streamConsSubs != null
                  ? streamConsSubs.reversed.toList()
                  : const [],
        ),
      );
    }

    if (v5Only) {
      maybeQueueVerifierSite();
      return false;
    }

    // Fast path: clearly well-matched word doesn't need skip-hypothesis DP.
    if (consErrRate < 0.45 && matchRatio > 0.40) {
      maybeQueueVerifierSite();
      return false;
    }

    // Require substantial content words (>= 3 consonants, >= 2 consonant errors,
    // and at least 1 non-soft consonant error) for streaming `isSub` so short
    // 2-consonant function words (`قُلِ`, `عَنِ`, `أَنْ`, `هُوَ` — frequently
    // compressed/transposed by CTC at fast Hadr pace or after ayah-boundary
    // breaths) and soft makharij/labial confusions (`وَتَرَىٰ` -> `مaطرA`) are
    // verified acoustically by `word-microscope.onnx` instead.
    final isSub =
        wDelMax >= 2.5 &&
        consTotal >= 3 &&
        consErr >= 2 &&
        hardConsErr >= 1 &&
        consErrRate >= 0.50 &&
        consMatchRate <= 0.70 &&
        hasSpokenMismatch &&
        (errWithBound >= 0.58 ||
            (consErrRate >= 0.60 &&
                consMatchRate <= 0.40 &&
                errWithBound >= 0.42));
    if (isSub) return true;
    if (!allowSkipHypothesis) {
      maybeQueueVerifierSite();
      return false;
    }
    // Only flag single-word pure skips on substantial content words (>= 3
    // consonants, wDelMax >= 5.0); shorter function words (like `إِنِّي`, `فِي`,
    // `مِنْ`, `مَثَلُ`) are frequently compressed/dropped by CTC at fast Hadr pace.
    if (wDelMax < 5.0 || consTotal < 3) {
      maybeQueueVerifierSite();
      return false;
    }

    // Compare against skip hypothesis: `ref[ctxLo..ws) + ref[we..ctxHi)`.
    final ms = (ws - ctxLo) + (ctxHi - we);
    if (_skipRefBuf.length < ms) {
      _skipRefBuf = Uint8List(ms * 2);
    }
    int si = 0;
    for (int k = ctxLo; k < ws; k++) {
      _skipRefBuf[si++] = refPh[k];
    }
    for (int k = we; k < ctxHi; k++) {
      _skipRefBuf[si++] = refPh[k];
    }
    final skipStride = ms + 1;
    if (_btPrev.length < skipStride) {
      _btPrev = Float64List(skipStride * 2);
      _btCur = Float64List(skipStride * 2);
    }
    prev = _btPrev;
    cur = _btCur;
    prev.fillRange(0, skipStride, 0.0);
    for (int i = 1; i <= n; i++) {
      final subRow = _obs[obsStart + i - 1] * _base;
      cur[0] = i.toDouble();
      double prevLeft = i.toDouble();
      double prevDiag = prev[0];
      final leftLen = ws - ctxLo;
      for (int j = 1; j <= ms; j++) {
        final origK = j <= leftLen ? ctxLo + j - 1 : we + (j - 1 - leftLen);
        final r = _skipRefBuf[j - 1];
        final del =
            refBasmala[origK] == 1
                ? 0.02
                : isShort[r] != 0
                ? 0.5
                : 1.0;
        final cDiag = prevDiag + subTable[subRow + r];
        final upVal = prev[j];
        final cUp = upVal + 1.0;
        final cLeft = prevLeft + del;
        double best = cDiag < cUp ? cDiag : cUp;
        if (cLeft < best) best = cLeft;
        cur[j] = best;
        prevLeft = best;
        prevDiag = upVal;
      }
      final t = prev;
      prev = cur;
      cur = t;
    }
    _btPrev = prev;
    _btCur = cur;

    double skipBest = double.infinity;
    for (int j = 1; j <= ms; j++) {
      if (prev[j] < skipBest) skipBest = prev[j];
    }
    final skipDelta = fullBest - skipBest;

    final isSkip = skipDelta >= 0.50 * wDelMax && matchRatio <= 0.35;
    if (!isSkip) maybeQueueVerifierSite();
    return isSkip;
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

  /// Identifies the exact word the reciter stalled/erred on (preventing
  /// off-by-1 errors when `_pos` crept over a wrong word via substitutions or
  /// stopped 1 phoneme early on a dropped trailing short vowel).
  ///
  /// Checks the earliest unverified recent word (at most 1 word before `cur`)
  /// and `cur` itself via a local DP backtrace against the pre-stall audio
  /// ending at `_pos`. If that word was not cleanly recited, returns it;
  /// otherwise returns `_nextWord()`.
  WordPos? _stalledWord() {
    final cur = current;
    if (cur == null || cur.basmala || _pos <= 0 || _pos >= ref.length) {
      return _nextWord();
    }

    final a = cur.ayah;
    final w = cur.word;
    int curStart = _pos - 1;
    while (curStart > 0 &&
        ref.isBasmala[curStart - 1] == 0 &&
        ref.ayahOf[curStart - 1] == a &&
        ref.wordOf[curStart - 1] == w) {
      curStart--;
    }
    int curEnd = _pos;
    while (curEnd < ref.length &&
        ref.isBasmala[curEnd] == 0 &&
        ref.ayahOf[curEnd] == a &&
        ref.wordOf[curEnd] == w) {
      curEnd++;
    }

    // If wrong speech barely crept (<= 2 phonemes) past the previous word in
    // the same ayah and that previous word was ALREADY flagged immediately as a
    // mistake, don't also flag `cur` (+1 duplicate).
    if ((_pos - curStart) <= 2 && curStart > 0) {
      int prevEnd = curStart - 1;
      while (prevEnd >= 0 && ref.isBasmala[prevEnd] == 1) {
        prevEnd--;
      }
      if (prevEnd >= 0 && ref.ayahOf[prevEnd] == a) {
        final prevKey = wordKey(ref.ayahOf[prevEnd], ref.wordOf[prevEnd]);
        if (mistakes.contains(prevKey)) {
          return WordPos(ref.ayahOf[prevEnd], ref.wordOf[prevEnd]);
        }
      }
    }

    // If wrong speech crept slightly (<= 2 phonemes) past an unverified word
    // into `cur` (e.g. "ثُمَّ إِنَّ رَبَّكَ" matching "إِنَّ" with "ثُمَّ" inserted
    // before it and creeping 2 phonemes into "الَّذِينَ"), check that preceding
    // word first; otherwise check `cur`.
    final candidates = <_PendingWord>[];
    if (_pendingVerify.isNotEmpty) {
      final prev = _pendingVerify.last;
      if (prev.end <= curStart &&
          (_pos - curStart) <= 2 &&
          !_verifiedClean.contains(prev.key) &&
          !mistakes.contains(prev.key) &&
          !hinted.contains(prev.key)) {
        candidates.add(prev);
      }
    }
    candidates.add(_PendingWord(curStart, curEnd, wordKey(a, w), 0.0));

    for (final cand in candidates) {
      if (_stalledCandidateFailed(cand.start, cand.end)) {
        return WordPos(cand.key ~/ 1000, cand.key % 1000);
      }
    }
    return _nextWord();
  }

  /// Returns true if candidate word `ref[ws..we)` was not cleanly recited in
  /// the pre-stall observation segment ending at `_pos`.
  bool _stalledCandidateFailed(int ws, int we) {
    final wLen = we - ws;
    if (wLen <= 0) return false;

    // 1. Structural completeness check (for `cur` when `_pos < we`):
    //    if at least 1/3 of the word's core phonemes (consonants + long vowels)
    //    were never even reached by `_pos`, the reciter stalled ON this word.
    if (_pos < we) {
      int matchedCore = 0;
      int remCore = 0;
      for (int k = ws; k < we; k++) {
        if (_isShortVowel[ref.ph[k]] == 0) {
          if (k < _pos) {
            matchedCore++;
          } else {
            remCore++;
          }
        }
      }
      final totalCore = matchedCore + remCore;
      if (totalCore > 0 && remCore * 3 >= totalCore) {
        return true;
      }
    }

    // 2. Local backtrace check against the pre-stall phonemes that moved `_pos`
    //    to its current position: catches cases where wrong speech crept to the
    //    end of `ws..we` via high-cost substitutions (e.g. `رَبِّ` vs `رَسُولِ`).
    final preStallEnd = _obs.length - _sinceMove;
    final availObs = preStallEnd - _obsSegmentStart;
    if (availObs < 4) return false;

    final ctxLo = math.max(0, ws - 20);
    final ctxHi = math.min(ref.length, _pos);
    if (ctxHi <= ws) return true;

    final m = ctxHi - ctxLo;
    final n = math.min(availObs, math.min(28, m + 8));
    final obsStart = preStallEnd - n;

    final stride = m + 1;
    if (_btPrev.length < stride) {
      _btPrev = Float64List(stride * 2);
      _btCur = Float64List(stride * 2);
    }
    final dirNeeded = (n + 1) * stride;
    if (_btDir.length < dirNeeded) {
      _btDir = Uint8List(dirNeeded * 2);
    }

    var prev = _btPrev;
    var cur = _btCur;
    final dir = _btDir;
    final refPh = ref.ph;
    final refBasmala = ref.isBasmala;
    final isShort = _isShortVowel;
    final isVowel = _isVowel;
    final subTable = _subTable;

    prev.fillRange(0, stride, 0.0);
    for (int i = 1; i <= n; i++) {
      final rowOff = i * stride;
      final subRow = _obs[obsStart + i - 1] * _base;
      cur[0] = i.toDouble();
      dir[rowOff] = 2;
      double prevLeft = i.toDouble();
      double prevDiag = prev[0];
      for (int j = 1; j <= m; j++) {
        final k = ctxLo + j - 1;
        final r = refPh[k];
        final del =
            refBasmala[k] == 1
                ? 0.02
                : isShort[r] != 0
                ? 0.5
                : 1.0;
        final cDiag = prevDiag + subTable[subRow + r];
        final upVal = prev[j];
        final cUp = upVal + 1.0;
        final cLeft = prevLeft + del;
        double best;
        int d;
        if (cDiag <= cUp && cDiag <= cLeft) {
          best = cDiag;
          d = 1;
        } else if (cUp <= cLeft) {
          best = cUp;
          d = 2;
        } else {
          best = cLeft;
          d = 3;
        }
        cur[j] = best;
        dir[rowOff + j] = d;
        prevLeft = best;
        prevDiag = upVal;
      }
      final t = prev;
      prev = cur;
      cur = t;
    }
    _btPrev = prev;
    _btCur = cur;

    // Backtrace from the end of `ctxHi` (`_pos`) to measure error inside `[ws, we)`.
    double wDelMax = 0.0;
    int consTotal = 0;
    for (int k = ws; k < we; k++) {
      final r = refPh[k];
      wDelMax += isShort[r] != 0 ? 0.5 : 1.0;
      if (isVowel[r] == 0) consTotal++;
    }
    if (wDelMax < 1.5) return false;

    double wCost = 0.0;
    int consErr = 0;
    // Account for any trailing phonemes of `[ws, we)` past `_pos`.
    for (int k = ctxHi; k < we; k++) {
      final r = refPh[k];
      wCost += isShort[r] != 0 ? 0.5 : 1.0;
      if (isVowel[r] == 0) consErr++;
    }

    int bi = n;
    int bj = m;
    while (bi > 0) {
      final d = dir[bi * stride + bj];
      if (d == 1) {
        final rk = ctxLo + bj - 1;
        if (rk >= ws && rk < we) {
          final r = refPh[rk];
          final sc = subTable[_obs[obsStart + bi - 1] * _base + r];
          wCost += sc;
          if (sc >= 0.5 && isVowel[r] == 0) consErr++;
        }
        bi--;
        bj--;
      } else if (d == 2) {
        final posRef = ctxLo + bj;
        if (posRef > ws && posRef < we) {
          wCost += 1.0;
          if (isVowel[_obs[obsStart + bi - 1]] == 0) consErr++;
        } else if (posRef == ws) {
          // Wrong phonemes inserted right before `cur` (e.g. "سَبْعَ" before
          // "سَمَاوَاتٍ" partially matching "الْمَوْتَ") indicate `cur` itself
          // was replaced/garbled rather than cleanly recited.
          wCost += 0.5;
          if (isVowel[_obs[obsStart + bi - 1]] == 0) consErr++;
        }
        bi--;
      } else {
        final rk = ctxLo + bj - 1;
        if (rk >= ws && rk < we) {
          final r = refPh[rk];
          wCost += isShort[r] != 0 ? 0.5 : 1.0;
          if (isVowel[r] == 0) consErr++;
        }
        bj--;
      }
    }

    final errRatio = wCost / wDelMax;
    final consErrRate = consTotal > 0 ? consErr / consTotal : 0.0;
    return errRatio >= 0.45 && (consTotal == 0 || consErrRate >= 0.45);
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
    final buckets = ref.findCandidateBuckets(
      obs,
      hStart,
      hLen,
      maxCandidates: _maxCandidates,
    );

    // Align top candidate buckets and cluster matches within `_clusterRadius`
    // so adjacent buckets hitting the exact same ayah don't look like a tie.
    final clusters = <(int end, double cost)>[];
    for (final bucketKey in buckets) {
      final start = bucketKey << 4;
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
          _moveTo(
            end,
            from: math.max(0, end - hLen),
            isInitialLock: true,
            segmentObsLen: hLen,
          );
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
  /// `ref[lo..hi)` that may start anywhere up to `maxStartRef` (or anywhere in
  /// `[lo, hi]` when `maxStartRef` is null). Returns `(bestEnd, bestCost,
  /// runnerUpCost)` where `runnerUpCost` is the lowest cost outside
  /// `bestEnd ± _clusterRadius` (or `double.infinity` if none).
  (int, double, double) _alignWithRunnerUp(
    List<int> obs,
    int hStart,
    int hLen,
    int lo,
    int hi,
    int expect, {
    int? maxStartRef,
    int? minEndRef,
  }) {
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
    if (maxStartRef == null) {
      prev.fillRange(0, needed, 0.0); // free start anywhere in the window
    } else {
      final freeEnd = (maxStartRef - lo).clamp(0, m);
      prev.fillRange(0, freeEnd + 1, 0.0);
      if (freeEnd + 1 < needed) {
        prev.fillRange(freeEnd + 1, needed, 1e9);
      }
    }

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
    final jMin = minEndRef != null ? (minEndRef - lo).clamp(1, m) : 1;
    for (int j = jMin; j <= m; j++) {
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

class _PendingWord {
  final int start;
  final int end;
  final int key;
  final double passCost;
  const _PendingWord(this.start, this.end, this.key, this.passCost);
}
