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
  final Float64List _subTable;

  final List<int> _obs = [];
  List<VoiceSearchMatch> _matches = const [];

  // Reusable semi-global DP rows + start-column tracking (zero per-step allocs).
  Float64List _prevRow = Float64List(256);
  Float64List _curRow = Float64List(256);
  Int32List _prevStart = Int32List(256);
  Int32List _curStart = Int32List(256);

  static const int minQueryPhonemes = 10;
  static const int maxQueryPhonemes = 64;
  static const int maxCandidates = 120;
  static const int maxResults = 50;
  static const double maxRelativeGap = 0.14;

  VoiceSearcher(Reference ref, List<String> tokens)
    : this._withCosts(ref, PhonemeCosts(tokens));

  VoiceSearcher._withCosts(this.ref, PhonemeCosts costs)
    : _isShortVowel = costs.isShortVowel,
      _subTable = costs.subTable;

  int get phonemeCount => _obs.length;
  List<VoiceSearchMatch> get matches => _matches;

  void clear() {
    _obs.clear();
    _matches = const [];
  }

  /// Appends decoded phoneme token IDs (without word boundaries or `foreign`)
  /// and refreshes [matches].
  List<VoiceSearchMatch> push(List<int> phonemes) {
    if (phonemes.isEmpty) return _matches;
    _obs.addAll(phonemes);
    if (_obs.length > maxQueryPhonemes * 2) {
      _obs.removeRange(0, _obs.length - maxQueryPhonemes);
    }
    if (_obs.length < minQueryPhonemes) {
      _matches = const [];
      return _matches;
    }
    final hStart = math.max(0, _obs.length - maxQueryPhonemes);
    final hLen = _obs.length - hStart;
    _matches = search(_obs, hStart, hLen);
    return _matches;
  }

  /// Runs a standalone ranked search for `obs[start .. start + length)` across
  /// the whole Quran.
  List<VoiceSearchMatch> search(List<int> obs, [int start = 0, int? length]) {
    final hLen = math.min(length ?? (obs.length - start), maxQueryPhonemes);
    final hStart = start + ((length ?? (obs.length - start)) - hLen);
    if (hLen < minQueryPhonemes || hStart < 0 || hStart + hLen > obs.length) {
      return const [];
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
    if (buckets.isEmpty) return const [];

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
  Timer? _idleStopTimer;
  int _sessionGen = 0;
  bool _disposed = false;

  /// Auto-stop listening after this duration of silence once at least one
  /// match has been found, so the mic isn't left running while browsing results.
  static const Duration idleAutoStopDuration = Duration(seconds: 8);

  /// Starts a fresh voice search session (clearing any previous results).
  Future<void> startListening() async {
    if (_disposed || isLoading || isListening) return;
    final gen = ++_sessionGen;
    _error = null;
    _matches = const [];
    _phonemeCount = 0;
    _idleStopTimer?.cancel();
    _idleStopTimer = null;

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

  /// Stops listening while preserving the current [matches] on screen.
  Future<void> stopListening() async {
    _sessionGen++;
    _idleStopTimer?.cancel();
    _idleStopTimer = null;
    await _mic.stop();
    _engine?.stop();
    if (!_disposed && _status != VoiceSearchStatus.idle) {
      _setStatus(VoiceSearchStatus.idle);
    } else if (!_disposed) {
      notifyListeners();
    }
  }

  /// Clears the spoken query and current results. If currently listening,
  /// resets the engine cache so the next spoken phrase starts cleanly.
  void clear() {
    _idleStopTimer?.cancel();
    _idleStopTimer = null;
    _searcher?.clear();
    _engine?.reset();
    _matches = const [];
    _phonemeCount = 0;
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
    _matches = searcher.push(ids);
    _phonemeCount = searcher.phonemeCount;

    if (isListening && _matches.isNotEmpty) {
      _idleStopTimer?.cancel();
      _idleStopTimer = Timer(idleAutoStopDuration, () {
        if (!_disposed && isListening) {
          stopListening();
        }
      });
    }
    notifyListeners();
  }

  @visibleForTesting
  void debugAttachSearcher(
    VoiceSearcher searcher, {
    VoiceSearchStatus status = VoiceSearchStatus.listening,
  }) {
    _searcher = searcher;
    _matches = searcher.matches;
    _phonemeCount = searcher.phonemeCount;
    _error = null;
    _status = status;
    notifyListeners();
  }

  @visibleForTesting
  void debugPushPhonemes(List<int> ids) {
    _applyPhonemes(ids);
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
    _idleStopTimer?.cancel();
    _idleStopTimer = null;
    unawaited(_mic.stop());
    _engine?.stop();
    super.dispose();
  }
}
