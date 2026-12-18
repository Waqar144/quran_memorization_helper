// Voice recitation search: reuses NativeTilawaEngine, Reference's 5-gram index,
// and semi-global phoneme alignment to rank all matching ayahs across the Quran
// as the user recites a phrase or ayah fragment.
import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show ChangeNotifier, visibleForTesting;
import 'package:quran_memorization_helper/quran_data/quran_text.dart';
import 'package:quran_memorization_helper/tilawa/follower.dart';
import 'package:quran_memorization_helper/tilawa/listener.dart';
import 'package:quran_memorization_helper/tilawa/native_engine.dart';
import 'package:quran_memorization_helper/tilawa/recitation.dart';

/// One ranked ayah match returned by [VoiceSearcher].
class VoiceSearchMatch {
  /// Absolute 0-based ayah index where the matched phrase begins.
  final int ayahIdx;

  /// All ayahs substantially spanned by the match (usually `[ayahIdx]`, or
  /// `[ayahIdx, ayahIdx + 1]` when the recited phrase crosses an ayah boundary).
  final List<int> spannedAyahs;

  /// Sorted 0-based app Mushaf word indices inside [ayahIdx] covered by the match.
  final List<int> matchedWords;

  /// First matched Tilawa word index in [ayahIdx] (for accurate page lookup on
  /// multi-page ayahs via [pageForWord]).
  final int firstTilawaWord;

  /// Normalized alignment cost per observed phoneme (`0.0` = exact match).
  final double cost;

  const VoiceSearchMatch({
    required this.ayahIdx,
    required this.spannedAyahs,
    required this.matchedWords,
    required this.firstTilawaWord,
    required this.cost,
  });

  /// Similarity confidence in `[0.0, 1.0]` (`1.0` = exact phoneme match).
  double get confidence => (1.0 - cost).clamp(0.0, 1.0);

  @override
  String toString() =>
      'VoiceSearchMatch(ayah: $ayahIdx, words: $matchedWords, cost: ${cost.toStringAsFixed(3)})';
}

/// Searches the whole Quran for all ayahs matching a spoken phoneme sequence,
/// using [Reference]'s 5-gram index for candidate generation and semi-global
/// edit-distance alignment for scoring and exact span extraction.
class VoiceSearcher {
  final Reference ref;
  final Uint8List _isShortVowel;
  final Uint8List _isVowel;
  final Uint8List _isAlFollowing;
  final Float64List _subTable;
  final int _hamzaId;
  final int _haId;
  final int _taId;
  final int _nunId;
  final int _ghunnahId;

  final List<int> _obs = [];
  List<VoiceSearchMatch> _matches = const [];

  // Reusable semi-global DP rows + start-column tracking (zero per-step allocs).
  Float64List _prevRow = Float64List(256);
  Float64List _curRow = Float64List(256);
  Int32List _prevStart = Int32List(256);
  Int32List _curStart = Int32List(256);

  // Lazily built index of all non-basmala words in [ref] for fast short-query
  // (1-word / short-phrase) matching.
  Int32List? _wordStarts;
  Int32List? _wordEnds;
  List<int>? _wordMasks;

  static const int minQueryPhonemes = 2;
  static const int _ngramMinPhonemes = 10;
  static const int maxQueryPhonemes = 64;
  static const int maxCandidates = 120;
  static const int maxResults = 50;
  static const double maxRelativeGap = 0.14;

  VoiceSearcher(Reference ref, List<String> tokens)
    : this._withCosts(ref, PhonemeCosts(tokens), tokens);

  VoiceSearcher._withCosts(
    this.ref,
    PhonemeCosts costs,
    List<String> tokens,
  ) : _isShortVowel = costs.isShortVowel,
      _isVowel = costs.isVowel,
      _isAlFollowing = _buildAlFollowingTable(tokens),
      _subTable = costs.subTable,
      _hamzaId = tokens.indexOf('ء') + 1,
      _haId = tokens.indexOf('ه') + 1,
      _taId = tokens.indexOf('ت') + 1,
      _nunId = tokens.indexOf('ن') + 1,
      _ghunnahId = tokens.indexOf('ں') + 1;

  // Letters that can follow hamzatul-wasl `ءa` in isolated definite nouns:
  // `ل` (lunar الـ) and Arabic sun letters (ت ث د ذ ر ز س ش ص ض ط ظ ل ن).
  static Uint8List _buildAlFollowingTable(List<String> tokens) {
    final table = Uint8List(Reference.tokenBase);
    for (final ch in const [
      'ل',
      'ت',
      'ث',
      'د',
      'ذ',
      'ر',
      'ز',
      'س',
      'ش',
      'ص',
      'ض',
      'ط',
      'ظ',
      'ن',
    ]) {
      final idx = tokens.indexOf(ch);
      if (idx >= 0 && idx + 1 < Reference.tokenBase) {
        table[idx + 1] = 1;
      }
    }
    return table;
  }

  int get phonemeCount => _obs.length;
  List<VoiceSearchMatch> get matches => _matches;

  void clear() {
    _obs.clear();
    _matches = const [];
  }

  /// Buffers decoded phoneme token IDs without running a search yet.
  /// Call [commit] when speech ends (silence) to search the complete utterance.
  void addPhonemes(List<int> phonemes) {
    if (phonemes.isEmpty) return;
    _obs.addAll(phonemes);
    if (_obs.length > maxQueryPhonemes * 2) {
      _obs.removeRange(0, _obs.length - maxQueryPhonemes);
    }
  }

  /// Runs a ranked search over all currently buffered phonemes and updates [matches].
  List<VoiceSearchMatch> commit() {
    if (_obs.length < minQueryPhonemes) {
      _matches = const [];
      return _matches;
    }
    final hStart = math.max(0, _obs.length - maxQueryPhonemes);
    final hLen = _obs.length - hStart;
    _matches = search(_obs, hStart, hLen);
    return _matches;
  }

  /// Appends decoded phoneme token IDs (without word boundaries or `foreign`)
  /// and refreshes [matches].
  List<VoiceSearchMatch> push(List<int> phonemes) {
    if (phonemes.isEmpty) return _matches;
    addPhonemes(phonemes);
    return commit();
  }

  /// Runs a standalone ranked search for `obs[start .. start + length)` across
  /// the whole Quran.
  List<VoiceSearchMatch> search(List<int> obs, [int start = 0, int? length]) {
    final hLen = math.min(length ?? (obs.length - start), maxQueryPhonemes);
    final hStart = start + ((length ?? (obs.length - start)) - hLen);
    if (hLen < minQueryPhonemes || hStart < 0 || hStart + hLen > obs.length) {
      return const [];
    }

    // Short queries (single words or very short phrases, < 10 phonemes) bypass
    // the 5-gram index and use whole-word / 2-word boundary-aligned search with
    // isolated-word waqf handling.
    if (hLen < _ngramMinPhonemes) {
      return _searchShortWords(obs, hStart, hLen);
    }

    // 1. 5-gram diagonal bucket voting (skipping inserted surah-header basmalas
    //    so they never crowd out real ayahs when someone recites Bismillah).
    final initialMinVotes = hLen >= 16 ? 2 : 1;
    var buckets = ref.findCandidateBuckets(
      obs,
      hStart,
      hLen,
      maxHits: 3000,
      minVotes: initialMinVotes,
      maxCandidates: maxCandidates,
      skipBasmala: true,
    );
    if (buckets.isEmpty && initialMinVotes > 1) {
      buckets = ref.findCandidateBuckets(
        obs,
        hStart,
        hLen,
        maxHits: 3000,
        minVotes: 1,
        maxCandidates: maxCandidates,
        skipBasmala: true,
      );
    }
    if (buckets.isEmpty) {
      buckets = ref.findCandidateBuckets(
        obs,
        hStart,
        hLen,
        maxHits: 10000,
        minVotes: 1,
        maxCandidates: maxCandidates,
        skipBasmala: true,
      );
    }
    if (buckets.isEmpty) {
      // Fallback for a single long word (10–16 phonemes) with a couple CTC slips
      // that broke every 5-gram.
      if (hLen <= 16) {
        return _searchShortWords(obs, hStart, hLen);
      }
      return const [];
    }

    final maxCost =
        hLen < 16
            ? 0.25
            : hLen < 24
            ? 0.32
            : 0.38;

    // 2. Semi-global alignment of each candidate bucket and deduplication by ayah.
    final bestByAyah = <int, VoiceSearchMatch>{};
    double globalBestCost = double.infinity;

    for (final bucketKey in buckets) {
      final diagStart = bucketKey << 4;
      final lo = math.max(0, diagStart - 24);
      final hi = math.min(ref.length, diagStart + 24 + hLen + 24);
      if (hi <= lo) continue;

      final (matchStart, matchEnd, rawCost) = _alignSpan(
        obs,
        hStart,
        hLen,
        lo,
        hi,
        diagStart + hLen,
      );
      if (matchEnd <= matchStart) continue;

      final normCost = rawCost / hLen;
      if (normCost > maxCost) continue;

      final match = _buildMatch(matchStart, matchEnd, normCost);
      if (match == null) continue;

      if (normCost < globalBestCost) {
        globalBestCost = normCost;
      }

      final existing = bestByAyah[match.ayahIdx];
      if (existing == null || normCost < existing.cost) {
        bestByAyah[match.ayahIdx] = match;
      }
    }

    if (bestByAyah.isEmpty) return const [];

    // 3. Keep matches within [maxRelativeGap] of the best match so unique
    //    phrases stay clean while repeated phrases / mutashabihat all appear.
    final cutoff = math.min(maxCost, globalBestCost + maxRelativeGap);
    final results =
        bestByAyah.values.where((m) => m.cost <= cutoff + 1e-9).toList();

    // Quantize cost into 0.005 buckets so ties / identical repeated phrases
    // appear in natural Surah:Ayah order while preserving strict weak ordering.
    results.sort((a, b) {
      final qa = (a.cost * 200).round();
      final qb = (b.cost * 200).round();
      if (qa != qb) return qa.compareTo(qb);
      return a.ayahIdx.compareTo(b.ayahIdx);
    });

    if (results.length > maxResults) {
      return results.sublist(0, maxResults);
    }
    return results;
  }

  void _ensureWordIndex() {
    if (_wordStarts != null) return;
    final refLen = ref.length;
    final ph = ref.ph;
    final ayahOf = ref.ayahOf;
    final wordOf = ref.wordOf;
    final isBasmala = ref.isBasmala;

    final starts = <int>[];
    final ends = <int>[];
    final masks = <int>[];
    int i = 0;
    while (i < refLen) {
      if (isBasmala[i] == 1) {
        i++;
        continue;
      }
      final a = ayahOf[i];
      final w = wordOf[i];
      final ws = i;
      int mask = 0;
      while (i < refLen &&
          isBasmala[i] == 0 &&
          ayahOf[i] == a &&
          wordOf[i] == w) {
        mask |= 1 << ph[i];
        i++;
      }
      starts.add(ws);
      ends.add(i);
      masks.add(mask);
    }
    _wordStarts = Int32List.fromList(starts);
    _wordEnds = Int32List.fromList(ends);
    _wordMasks = masks;
  }

  static int _popCount(int x) {
    int c = 0;
    int v = x;
    while (v != 0) {
      v &= v - 1;
      c++;
    }
    return c;
  }

  /// Boundary-aligned 1-word / 2-word search for short spoken queries
  /// (including a single small word of 2+ phonemes), with isolated-word waqf
  /// and leading hamzatul-wasl handling.
  List<VoiceSearchMatch> _searchShortWords(List<int> obs, int hStart, int hLen) {
    _ensureWordIndex();
    final starts = _wordStarts!;
    final ends = _wordEnds!;
    final masks = _wordMasks!;
    final nWords = starts.length;
    if (nWords == 0) return const [];

    final maxCost =
        hLen <= 3
            ? 0.20
            : hLen <= 5
            ? 0.25
            : 0.28;
    final maxRawCost = maxCost * hLen;
    final maxMissingCons = maxRawCost.floor();

    // Build a lossless core-consonant bitmask for the query, excluding tokens
    // that can legitimately vanish/alternate at isolated-word edges:
    // leading ء (hamzatul wasl), trailing ن/ں (tanween), trailing ه/ت (ة waqf).
    int qCoreConsMask = 0;
    for (int i = 0; i < hLen; i++) {
      final tok = obs[hStart + i];
      if (_isVowel[tok] != 0) continue;
      if (i == 0 && tok == _hamzaId) continue;
      if (i >= hLen - 1 && (tok == _nunId || tok == _ghunnahId)) continue;
      if (i >= hLen - 2 && (tok == _haId || tok == _taId)) continue;
      qCoreConsMask |= 1 << tok;
    }

    final minSpan = math.max(1, hLen - 3);
    final maxSpan = hLen + 4;
    final bestByAyah = <int, VoiceSearchMatch>{};
    double globalBestCost = double.infinity;

    void evaluateSpan(int s, int e) {
      final rawCost = _wordEditDistance(obs, hStart, hLen, s, e, maxRawCost);
      if (rawCost > maxRawCost + 1e-9) return;
      final normCost = rawCost / hLen;
      if (normCost > maxCost + 1e-9) return;
      final match = _buildMatch(s, e, normCost);
      if (match == null) return;
      if (normCost < globalBestCost) {
        globalBestCost = normCost;
      }
      final existing = bestByAyah[match.ayahIdx];
      if (existing == null || normCost < existing.cost) {
        bestByAyah[match.ayahIdx] = match;
      }
    }

    for (int w = 0; w < nWords; w++) {
      final s = starts[w];
      final e = ends[w];
      final len1 = e - s;
      final m1 = masks[w];

      // 1-word span
      if (len1 >= minSpan && len1 <= maxSpan) {
        final missing = qCoreConsMask & ~m1;
        if (missing == 0 || _popCount(missing) <= maxMissingCons) {
          evaluateSpan(s, e);
        }
      }

      // 2-word span (for short 2-word phrases like "قُلْ هُوَ" or "مِنْ قَبْلِ")
      if (hLen >= 5 && len1 < hLen - 1 && w + 1 < nWords) {
        final e2 = ends[w + 1];
        // Only combine adjacent words in the same ayah (skip surah basmalas).
        if (starts[w + 1] == e) {
          final len2 = e2 - s;
          if (len2 >= minSpan && len2 <= maxSpan) {
            final missing2 = qCoreConsMask & ~(m1 | masks[w + 1]);
            if (missing2 == 0 || _popCount(missing2) <= maxMissingCons) {
              evaluateSpan(s, e2);
            }
          }
        }
      }
    }

    if (bestByAyah.isEmpty) return const [];

    final relGap = hLen <= 4 ? 0.08 : maxRelativeGap;
    final cutoff = math.min(maxCost, globalBestCost + relGap);
    final results =
        bestByAyah.values.where((m) => m.cost <= cutoff + 1e-9).toList();
    results.sort((a, b) {
      final qa = (a.cost * 200).round();
      final qb = (b.cost * 200).round();
      if (qa != qb) return qa.compareTo(qb);
      return a.ayahIdx.compareTo(b.ayahIdx);
    });
    if (results.length > maxResults) {
      return results.sublist(0, maxResults);
    }
    return results;
  }

  /// Global edit distance between spoken query `obs[hStart..hStart+hLen)` and
  /// reference word(s) `ref.ph[refStart..refEnd)` with isolated-word edge
  /// accommodations:
  /// - optional leading hamzatul-wasl (`ء` + short vowel) when speaking a
  ///   mid-ayah `الـ` word in isolation (e.g. `ءaلخaلق` matching `لخaلقa`),
  /// - optional trailing waqf harakah / tanween deletion or insertion,
  /// - ta marbuta waqf (`ت + vowel (+ ن/ں)` ↔ `ه`).
  double _wordEditDistance(
    List<int> obs,
    int hStart,
    int hLen,
    int refStart,
    int refEnd,
    double maxRawCost,
  ) {
    final refPh = ref.ph;
    final isShort = _isShortVowel;
    final subTable = _subTable;
    const base = Reference.tokenBase;

    // Normalize optional leading hamzatul-wasl (`ء` + short vowel) when one
    // side has it and the other does not (e.g. user says `ءaلخaلق` for mid-ayah
    // `لخaلقa`, or `ءaسAعaه` for `سAعaتu`).
    int qLo = hStart;
    int qHi = hStart + hLen;
    int rLo = refStart;
    int rHi = refEnd;
    double edgePenalty = 0.0;

    bool hasWaslPrefix(List<int> seq, int lo, int hi) {
      if (hi - lo < 5) return false;
      if (seq[lo] != _hamzaId || isShort[seq[lo + 1]] == 0) return false;
      final c = seq[lo + 2];
      if (_isAlFollowing[c] != 0) return true;
      // Imperative / derived-verb hamzatul-wasl before a consonant cluster (CC).
      return _isVowel[c] == 0 && _isVowel[seq[lo + 3]] == 0;
    }

    final qHasHamzaPrefix = hasWaslPrefix(obs, qLo, qHi);
    final rHasHamzaPrefix = hasWaslPrefix(refPh, rLo, rHi);
    if (qHasHamzaPrefix && !rHasHamzaPrefix) {
      qLo += 2;
      edgePenalty += 0.12;
    } else if (rHasHamzaPrefix && !qHasHamzaPrefix) {
      rLo += 2;
      edgePenalty += 0.12;
    }

    // Strip optional trailing tanween nasal (`ن`/`ں`) and final short vowel on
    // the reference word when the user paused (waqf) without pronouncing it, or
    // vice versa, and handle ta marbuta waqf (`ت` ↔ `ه`).
    int rEffHi = rHi;
    int qEffHi = qHi;
    if (rEffHi - rLo >= 3 &&
        (refPh[rEffHi - 1] == _nunId || refPh[rEffHi - 1] == _ghunnahId) &&
        isShort[refPh[rEffHi - 2]] != 0 &&
        obs[qEffHi - 1] != refPh[rEffHi - 1]) {
      rEffHi -= 2;
      edgePenalty += 0.08;
    } else if (rEffHi - rLo >= 2 &&
        isShort[refPh[rEffHi - 1]] != 0 &&
        obs[qEffHi - 1] != refPh[rEffHi - 1]) {
      rEffHi -= 1;
      edgePenalty += 0.05;
    } else if (qEffHi - qLo >= 2 &&
        isShort[obs[qEffHi - 1]] != 0 &&
        refPh[rEffHi - 1] != obs[qEffHi - 1]) {
      qEffHi -= 1;
      edgePenalty += 0.05;
    }

    // Ta marbuta waqf: spoken `...ه` matching reference `...ت` (after stripping
    // trailing short vowel / tanween above), or spoken `...ت` matching waqf `...ه`.
    if (qEffHi - qLo >= 2 && rEffHi - rLo >= 2) {
      final qLast = obs[qEffHi - 1];
      final rLast = refPh[rEffHi - 1];
      if ((qLast == _haId && rLast == _taId) ||
          (qLast == _taId && rLast == _haId)) {
        qEffHi -= 1;
        rEffHi -= 1;
        edgePenalty += 0.08;
      }
    }

    final n = qEffHi - qLo;
    final m = rEffHi - rLo;
    if (n <= 0 || m <= 0) return double.infinity;

    // Quick length lower bound before running DP.
    if (edgePenalty > maxRawCost + 1e-9) return double.infinity;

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
    prev[0] = 0.0;
    for (int j = 1; j <= m; j++) {
      final r = refPh[rLo + j - 1];
      prev[j] = prev[j - 1] + (isShort[r] != 0 ? 0.5 : 1.0);
    }

    for (int i = 1; i <= n; i++) {
      final subRow = obs[qLo + i - 1] * base;
      cur[0] = prev[0] + (isShort[obs[qLo + i - 1]] != 0 ? 0.5 : 1.0);
      double rowMin = cur[0];
      double prevLeft = cur[0];
      double prevDiag = prev[0];
      for (int j = 1; j <= m; j++) {
        final r = refPh[rLo + j - 1];
        final del = isShort[r] != 0 ? 0.5 : 1.0;
        final ins = isShort[obs[qLo + i - 1]] != 0 ? 0.5 : 1.0;
        final diagCost = prevDiag + subTable[subRow + r];
        final upVal = prev[j];
        final upCost = upVal + ins;
        final leftCost = prevLeft + del;
        double best = diagCost < upCost ? diagCost : upCost;
        if (leftCost < best) best = leftCost;
        cur[j] = best;
        if (best < rowMin) rowMin = best;
        prevLeft = best;
        prevDiag = upVal;
      }
      final t = prev;
      prev = cur;
      cur = t;
      if (edgePenalty + rowMin > maxRawCost + 1e-9) {
        _prevRow = prev;
        _curRow = cur;
        return double.infinity;
      }
    }

    _prevRow = prev;
    _curRow = cur;
    return edgePenalty + prev[m];
  }

  /// Semi-global alignment of `obs[hStart .. hStart + hLen)` against a
  /// substring of `ref[lo .. hi)`, returning `(bestStart, bestEnd, bestCost)`.
  (int, int, double) _alignSpan(
    List<int> obs,
    int hStart,
    int hLen,
    int lo,
    int hi,
    int expectEnd,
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
      _prevStart = Int32List(cap);
      _curStart = Int32List(cap);
    }

    var prev = _prevRow;
    var cur = _curRow;
    var prevStart = _prevStart;
    var curStart = _curStart;

    for (int j = 0; j <= m; j++) {
      prev[j] = 0.0;
      prevStart[j] = lo + j;
    }

    final refPh = ref.ph;
    final refBasmala = ref.isBasmala;
    final isShort = _isShortVowel;
    final subTable = _subTable;
    const base = Reference.tokenBase;

    for (int i = 1; i <= hLen; i++) {
      final subRow = obs[hStart + i - 1] * base;
      cur[0] = i.toDouble();
      curStart[0] = lo;
      double prevLeft = i.toDouble();
      int prevLeftStart = lo;
      double prevDiag = prev[0];
      int prevDiagStart = prevStart[0];

      for (int j = 1; j <= m; j++) {
        final k = lo + j - 1;
        final r = refPh[k];
        final del =
            refBasmala[k] == 1
                ? 0.02
                : isShort[r] != 0
                ? 0.5
                : 1.0;

        final diagCost = prevDiag + subTable[subRow + r];
        final upVal = prev[j];
        final upStart = prevStart[j];
        final upCost = upVal + 1.0;
        final leftCost = prevLeft + del;

        double best;
        int bestS;
        if (diagCost <= upCost && diagCost <= leftCost) {
          best = diagCost;
          bestS = prevDiagStart;
        } else if (upCost <= leftCost) {
          best = upCost;
          bestS = upStart;
        } else {
          best = leftCost;
          bestS = prevLeftStart;
        }

        cur[j] = best;
        curStart[j] = bestS;
        prevLeft = best;
        prevLeftStart = bestS;
        prevDiag = upVal;
        prevDiagStart = upStart;
      }

      final tRow = prev;
      prev = cur;
      cur = tRow;
      final tStart = prevStart;
      prevStart = curStart;
      curStart = tStart;
    }

    _prevRow = prev;
    _curRow = cur;
    _prevStart = prevStart;
    _curStart = curStart;

    int bestJ = -1;
    double bestCost = double.infinity;
    for (int j = 1; j <= m; j++) {
      final c = prev[j];
      if (c < bestCost - 1e-9 ||
          (c < bestCost + 1e-9 &&
              (lo + j - expectEnd).abs() < (lo + bestJ - expectEnd).abs())) {
        bestCost = c;
        bestJ = j;
      }
    }

    if (bestJ <= 0) return (0, 0, double.infinity);
    return (prevStart[bestJ], lo + bestJ, bestCost);
  }

  /// Extracts the primary ayah, spanned ayahs, and matched app Mushaf words
  /// from reference phoneme span `[spanStart, spanEnd)`.
  VoiceSearchMatch? _buildMatch(int spanStart, int spanEnd, double normCost) {
    final ayahCounts = <int, int>{};
    final ayahOrder = <int>[];
    for (int i = spanStart; i < spanEnd; i++) {
      if (ref.isBasmala[i] == 1) continue;
      final a = ref.ayahOf[i];
      if (!ayahCounts.containsKey(a)) {
        ayahOrder.add(a);
        ayahCounts[a] = 1;
      } else {
        ayahCounts[a] = ayahCounts[a]! + 1;
      }
    }
    if (ayahOrder.isEmpty) return null;

    // Pick the first ayah with >= 3 matched phonemes (so grazing 1-2 trailing
    // phonemes of the previous ayah never misattributes the match), falling
    // back to the ayah with the most matched phonemes.
    int primaryAyah = ayahOrder.first;
    bool foundSubstantial = false;
    for (final a in ayahOrder) {
      if (ayahCounts[a]! >= 3) {
        primaryAyah = a;
        foundSubstantial = true;
        break;
      }
    }
    if (!foundSubstantial) {
      int bestCount = -1;
      for (final a in ayahOrder) {
        final c = ayahCounts[a]!;
        if (c > bestCount) {
          bestCount = c;
          primaryAyah = a;
        }
      }
    }

    final spanned = <int>[
      for (final a in ayahOrder)
        if (ayahCounts[a]! >= 3) a,
    ];
    if (spanned.isEmpty) spanned.add(primaryAyah);

    // Count matched phonemes per Tilawa word inside primaryAyah.
    final wordMatchedPh = <int, int>{};
    for (int i = spanStart; i < spanEnd; i++) {
      if (ref.isBasmala[i] == 1 || ref.ayahOf[i] != primaryAyah) continue;
      final w = ref.wordOf[i];
      wordMatchedPh[w] = (wordMatchedPh[w] ?? 0) + 1;
    }

    // Filter out barely-grazed boundary words (1 phoneme out of a multi-phoneme
    // word) while keeping genuine 1-phoneme words.
    final ayahLo = ref.ayahStart[primaryAyah];
    final ayahHi = ref.ayahStart[primaryAyah + 1];
    final hasQuranText = QuranText.instance.ayahCount() > 0;
    final matchedAppWords = <int>{};
    int? firstTilawaWord;

    final sortedTilawaWords = wordMatchedPh.keys.toList()..sort();
    for (final w in sortedTilawaWords) {
      final matched = wordMatchedPh[w]!;
      bool include = matched >= 2;
      if (!include) {
        // Count total phonemes of this word in primaryAyah.
        int totalPh = 0;
        for (int i = ayahLo; i < ayahHi; i++) {
          if (ref.isBasmala[i] == 0 && ref.wordOf[i] == w) {
            totalPh++;
          }
        }
        include = totalPh > 0 && matched >= totalPh;
      }
      if (!include) continue;
      firstTilawaWord ??= w;
      final appW = Recitation.appWordIndex(primaryAyah, w);
      if (!hasQuranText ||
          QuranText.instance.ayahContainsWordIndex(primaryAyah, appW)) {
        matchedAppWords.add(appW);
      }
    }

    if (matchedAppWords.isEmpty && sortedTilawaWords.isNotEmpty) {
      final w = sortedTilawaWords.first;
      firstTilawaWord = w;
      final appW = Recitation.appWordIndex(primaryAyah, w);
      if (!hasQuranText ||
          QuranText.instance.ayahContainsWordIndex(primaryAyah, appW)) {
        matchedAppWords.add(appW);
      }
    }

    final sortedAppWords = matchedAppWords.toList()..sort();
    return VoiceSearchMatch(
      ayahIdx: primaryAyah,
      spannedAyahs: spanned,
      matchedWords: sortedAppWords,
      firstTilawaWord: firstTilawaWord ?? 0,
      cost: normCost,
    );
  }
}

enum VoiceSearchStatus { idle, loading, listening }

/// Manages a live voice search session reusing [Recitation]'s native engine and
/// 5-gram [Reference] index.
class VoiceSearchController extends ChangeNotifier {
  VoiceSearchStatus _status = VoiceSearchStatus.idle;
  VoiceSearchStatus get status => _status;
  bool get isLoading => _status == VoiceSearchStatus.loading;
  bool get isListening => _status == VoiceSearchStatus.listening;

  String? _error;
  String? get error => _error;

  List<VoiceSearchMatch> _matches = const [];
  List<VoiceSearchMatch> get matches => _matches;

  int _phonemeCount = 0;
  int get phonemeCount => _phonemeCount;

  NativeTilawaEngine? _engine;
  ModelManifest? _manifest;
  VoiceSearcher? _searcher;
  final TilawaMicSession _mic = TilawaMicSession();
  Timer? _silenceTimer;
  bool _hasSearched = false;
  int _sessionGen = 0;
  bool _disposed = false;

  /// Whether a completed silence-triggered (or manual-stop) search has run for
  /// the current utterance.
  bool get hasSearched => _hasSearched;

  /// Silence duration after the last decoded phoneme before finalizing the
  /// spoken utterance as the search query and stopping the microphone.
  static const Duration silenceSubmitDuration = Duration(milliseconds: 1200);

  /// Starts a fresh voice search session (clearing any previous results).
  Future<void> startListening() async {
    if (_disposed || isLoading || isListening) return;
    final gen = ++_sessionGen;
    _error = null;
    _matches = const [];
    _phonemeCount = 0;
    _hasSearched = false;
    _silenceTimer?.cancel();
    _silenceTimer = null;

    // Stop any active recitation-following session so mic & engine are free.
    if (Recitation.instance.active ||
        Recitation.instance.status == RecitationStatus.loading) {
      await Recitation.instance.stop(emitReview: false);
    }
    if (_disposed || gen != _sessionGen) return;

    try {
      await TilawaMicSession.ensurePermission();
      if (_disposed || gen != _sessionGen) return;

      _setStatus(VoiceSearchStatus.loading);
      final resources = await Recitation.instance.ensureRuntimeResources();
      if (_disposed || gen != _sessionGen) {
        if (!_disposed && _status == VoiceSearchStatus.loading) {
          _setStatus(VoiceSearchStatus.idle);
        }
        return;
      }

      _engine = resources.engine;
      _manifest = resources.manifest;
      _searcher = VoiceSearcher(resources.reference, resources.manifest.tokens);

      _engine!.start(
        onStep: _onNativeStep,
        onError: (msg) {
          _error = msg;
          stopListening();
        },
        vadEnabled: true,
      );

      _setStatus(VoiceSearchStatus.listening);

      await _mic.start(
        engine: _engine!,
        shouldContinue: () => !_disposed && isListening && gen == _sessionGen,
        onInterrupted: (_) {
          stopListening();
        },
        onError: (msg) {
          _error = msg;
          stopListening();
        },
      );
    } catch (e) {
      if (!_disposed && gen == _sessionGen) {
        _error = '$e';
        await stopListening();
      }
    }
  }

  /// Stops listening, finalizing any buffered spoken query if it hasn't been
  /// searched yet, and preserving [matches] on screen.
  Future<void> stopListening() async {
    _sessionGen++;
    _silenceTimer?.cancel();
    _silenceTimer = null;
    await _mic.stop();
    _engine?.stop();
    final searcher = _searcher;
    if (searcher != null &&
        !_hasSearched &&
        searcher.phonemeCount >= VoiceSearcher.minQueryPhonemes) {
      _matches = searcher.commit();
      _hasSearched = true;
    }
    if (!_disposed && _status != VoiceSearchStatus.idle) {
      _setStatus(VoiceSearchStatus.idle);
    } else if (!_disposed) {
      notifyListeners();
    }
  }

  /// Clears the spoken query and current results. If currently listening,
  /// resets the engine cache so the next spoken phrase starts cleanly.
  void clear() {
    _silenceTimer?.cancel();
    _silenceTimer = null;
    _searcher?.clear();
    _engine?.reset();
    _matches = const [];
    _phonemeCount = 0;
    _hasSearched = false;
    _error = null;
    if (!_disposed) notifyListeners();
  }

  void _setStatus(VoiceSearchStatus s) {
    if (_status == s) return;
    _status = s;
    if (!_disposed) notifyListeners();
  }

  void _onNativeStep(NativeStepEvent ev) {
    if (_disposed || !isListening) return;
    final m = _manifest;
    final searcher = _searcher;
    if (m == null || searcher == null) return;

    final wbId = m.wordBoundaryId;
    final foreignId = m.foreignId;
    final ids = <int>[];
    for (final p in ev.phonemes) {
      if (p.id != wbId && p.id != foreignId) {
        ids.add(p.id);
      }
    }
    if (ids.isEmpty) return;

    _applyPhonemes(ids);
  }

  void _applyPhonemes(List<int> ids) {
    final searcher = _searcher;
    if (_disposed || searcher == null || ids.isEmpty) return;
    searcher.addPhonemes(ids);
    _phonemeCount = searcher.phonemeCount;
    _hasSearched = false;

    if (isListening) {
      _silenceTimer?.cancel();
      final gen = _sessionGen;
      _silenceTimer = Timer(silenceSubmitDuration, () {
        if (_disposed || !isListening || gen != _sessionGen) return;
        _finalizeOnSilence();
      });
    }
    notifyListeners();
  }

  void _finalizeOnSilence() {
    final searcher = _searcher;
    if (_disposed || searcher == null) return;
    if (searcher.phonemeCount < VoiceSearcher.minQueryPhonemes) {
      // Discard stray 1-phoneme noise and keep listening.
      searcher.clear();
      _phonemeCount = 0;
      notifyListeners();
      return;
    }
    _matches = searcher.commit();
    _hasSearched = true;
    unawaited(stopListening());
  }

  @visibleForTesting
  void debugAttachSearcher(
    VoiceSearcher searcher, {
    VoiceSearchStatus status = VoiceSearchStatus.listening,
  }) {
    _searcher = searcher;
    _matches = searcher.matches;
    _phonemeCount = searcher.phonemeCount;
    _hasSearched = searcher.matches.isNotEmpty;
    _error = null;
    _status = status;
    notifyListeners();
  }

  @visibleForTesting
  void debugPushPhonemes(List<int> ids) {
    _applyPhonemes(ids);
  }

  @visibleForTesting
  void debugTriggerSilence() {
    _silenceTimer?.cancel();
    _silenceTimer = null;
    _finalizeOnSilence();
  }

  @visibleForTesting
  void debugSetError(String? message) {
    _error = message;
    _status = VoiceSearchStatus.idle;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _sessionGen++;
    _silenceTimer?.cancel();
    _silenceTimer = null;
    unawaited(_mic.stop());
    _engine?.stop();
    super.dispose();
  }
}
