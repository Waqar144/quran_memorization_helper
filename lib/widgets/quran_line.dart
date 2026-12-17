import 'dart:collection';
import 'dart:math' as math;

import 'package:flutter/gestures.dart' show GestureRecognizerState;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart' show HapticFeedback;
import 'package:flutter/widgets.dart';
import 'package:quran_memorization_helper/widgets/tap_and_longpress_gesture_recognizer.dart';

enum QuranWordKind { word, ayahMarker, rukuMarker, portionGlyph }

/// Immutable descriptor for a single visual token on a fixed-layout Mushaf line.
@immutable
class QuranLineWord {
  final String text;
  final int ayahIndex;
  final int wordIndex;
  final QuranWordKind kind;
  final Color? textColor;
  final Color? backgroundColor;
  final bool spaceBefore;
  final bool spaceAfter;
  final bool hidden;

  const QuranLineWord({
    required this.text,
    required this.ayahIndex,
    required this.wordIndex,
    this.kind = QuranWordKind.word,
    this.textColor,
    this.backgroundColor,
    this.spaceBefore = false,
    this.spaceAfter = false,
    this.hidden = false,
  });

  bool get isInteractive =>
      kind == QuranWordKind.word || kind == QuranWordKind.rukuMarker;

  bool sameShaping(QuranLineWord other) =>
      text == other.text && textColor == other.textColor;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is QuranLineWord &&
          text == other.text &&
          ayahIndex == other.ayahIndex &&
          wordIndex == other.wordIndex &&
          kind == other.kind &&
          textColor == other.textColor &&
          backgroundColor == other.backgroundColor &&
          spaceBefore == other.spaceBefore &&
          spaceAfter == other.spaceAfter &&
          hidden == other.hidden;

  @override
  int get hashCode => Object.hash(
    text,
    ayahIndex,
    wordIndex,
    kind,
    textColor,
    backgroundColor,
    spaceBefore,
    spaceAfter,
    hidden,
  );
}

class _CachedWordPainter {
  final _WordCacheKey key;
  final TextPainter painter;
  final double width;
  final double height;
  final double baseline;
  int refCount = 0;

  _CachedWordPainter(this.key, this.painter)
    : width = painter.width,
      height = painter.height,
      baseline = painter.computeDistanceToActualBaseline(
        TextBaseline.alphabetic,
      );
}

typedef _WordCacheKey =
    (String text, String? fontFamily, double fontSize, int? colorArgb);

/// Bounded ref-counted LRU cache of shaped single-word [TextPainter]s.
///
/// A laid-out [TextPainter] wraps an immutable Skia/Impeller paragraph, so it
/// can be safely shared across lines and pages on the UI thread. Common Quranic
/// words (الله، من، في، إن، الذين، ...) hit this cache with zero HarfBuzz work
/// during fast page swiping and word-highlight updates.
class QuranWordPainterCache {
  QuranWordPainterCache._();

  static const int _defaultMaxEntries = 2000;

  @visibleForTesting
  static int debugMaxEntries = _defaultMaxEntries;

  static final LinkedHashMap<_WordCacheKey, _CachedWordPainter> _cache =
      LinkedHashMap<_WordCacheKey, _CachedWordPainter>();
  static final Map<(String?, double), double> _spaceWidthCache = {};

  static int get debugCachedCount => _cache.length;

  /// Measures a single word via the production [_acquire] path without retaining
  /// it in the cache (used by regression tests).
  @visibleForTesting
  static Size debugMeasureWord(String text, TextStyle baseStyle) {
    final entry = _acquire(text, baseStyle, null);
    final size = Size(entry.width, entry.height);
    _release(entry);
    return size;
  }

  static _CachedWordPainter _acquire(
    String text,
    TextStyle baseStyle,
    Color? textColor,
  ) {
    final effectiveColor = textColor ?? baseStyle.color;
    final int? colorArgb = effectiveColor?.toARGB32();
    final fontFamily = baseStyle.fontFamily;
    final fontSize = baseStyle.fontSize ?? 14.0;
    final key = (text, fontFamily, fontSize, colorArgb);

    final existing = _cache.remove(key);
    if (existing != null) {
      _cache[key] = existing;
      existing.refCount++;
      return existing;
    }

    final style =
        textColor != null ? baseStyle.copyWith(color: textColor) : baseStyle;
    // Do not set maxLines: 1 here — single words have no break opportunities,
    // and omitting maxLines avoids SkParagraph's infinity+maxLines=1 drop bug.
    final tp = TextPainter(
      text: TextSpan(text: text, style: style),
      textDirection: TextDirection.rtl,
    )..layout();

    final entry = _CachedWordPainter(key, tp)..refCount = 1;
    _cache[key] = entry;
    _evictIfNeeded();
    return entry;
  }

  static void _release(_CachedWordPainter entry) {
    entry.refCount--;
    assert(entry.refCount >= 0);
    if (_cache.length > debugMaxEntries) {
      _evictIfNeeded();
    }
  }

  static double spaceWidth(TextStyle baseStyle) {
    final key = (baseStyle.fontFamily, baseStyle.fontSize ?? 14.0);
    final cached = _spaceWidthCache[key];
    if (cached != null) return cached;
    final tp = TextPainter(
      text: TextSpan(text: ' ', style: baseStyle),
      textDirection: TextDirection.rtl,
    )..layout();
    final w = tp.width > 0 ? tp.width : (baseStyle.fontSize ?? 24.0) * 0.16;
    tp.dispose();
    _spaceWidthCache[key] = w;
    return w;
  }

  /// Minimum inter-word gap used when measuring dense lines or centered text.
  ///
  /// DigitalKhattIndoPak ("Al Mushaf") has an unusually wide space advance
  /// (0.20 em vs Uthmani's 0.10 em); clamping the minimum gap to 0.13 em keeps
  /// words clearly separated while freeing ~4–5% width for larger uniform text.
  static double minWordGap(TextStyle baseStyle) {
    final spaceW = spaceWidth(baseStyle);
    if (baseStyle.fontFamily == 'Al Mushaf') {
      final fontSize = baseStyle.fontSize ?? 24.0;
      return math.min(spaceW, fontSize * 0.13);
    }
    return spaceW;
  }

  /// Measures the unscaled natural width of [words] under [baseStyle] while
  /// warming this cache so subsequent [RenderQuranLine] layout hits the cache
  /// with zero duplicate HarfBuzz shaping.
  static double measureNaturalWidth(
    List<QuranLineWord> words,
    TextStyle baseStyle,
  ) {
    final n = words.length;
    if (n == 0) return 0;
    final minGap = minWordGap(baseStyle);
    double total = 0;
    for (int i = 0; i < n; i++) {
      final w = words[i];
      final entry = _acquire(w.text, baseStyle, w.textColor);
      total += entry.width;
      _release(entry);
      if (i > 0 && (words[i - 1].spaceAfter || w.spaceBefore)) {
        total += minGap;
      }
    }
    return total;
  }

  static void _evictIfNeeded() {
    if (_cache.length <= debugMaxEntries) return;
    final toRemove = <_WordCacheKey>[];
    int excess = _cache.length - debugMaxEntries;
    for (final e in _cache.entries) {
      if (excess <= 0) break;
      if (e.value.refCount == 0) {
        toRemove.add(e.key);
        excess--;
      }
    }
    for (final k in toRemove) {
      _cache.remove(k)?.painter.dispose();
    }
  }

  /// Clears unreferenced cache entries (useful in tests).
  static void clearUnused() {
    final toRemove = <_WordCacheKey>[];
    for (final e in _cache.entries) {
      if (e.value.refCount == 0) {
        toRemove.add(e.key);
      }
    }
    for (final k in toRemove) {
      _cache.remove(k)?.painter.dispose();
    }
    _spaceWidthCache.clear();
  }
}

/// Single-RenderBox fixed-layout Mushaf line widget.
///
/// Shapes each word independently (1× HarfBuzz shaping with cross-line caching),
/// justifies or centres them RTL with alphabetic baseline alignment, scales
/// uniformly to fit, paints background highlights without reshaping text, and
/// handles all tap/long-press/ruku gestures with one recognizer per line.
class QuranLine extends LeafRenderObjectWidget {
  final List<QuranLineWord> words;
  final TextStyle baseStyle;
  final double lineHeight;
  final bool centered;
  final bool allowScaleUp;
  final double? maxScale;
  final void Function(int ayahIndex, int wordIndex, bool longPress)?
  onWordTapped;
  final void Function(int ayahIndex)? onRukuTapped;

  const QuranLine({
    super.key,
    required this.words,
    required this.baseStyle,
    required this.lineHeight,
    required this.centered,
    required this.allowScaleUp,
    this.maxScale,
    this.onWordTapped,
    this.onRukuTapped,
  });

  @override
  RenderQuranLine createRenderObject(BuildContext context) {
    return RenderQuranLine(
      words: words,
      baseStyle: baseStyle,
      lineHeight: lineHeight,
      centered: centered,
      allowScaleUp: allowScaleUp,
      maxScale: maxScale,
      onWordTapped: onWordTapped,
      onRukuTapped: onRukuTapped,
    );
  }

  @override
  void updateRenderObject(BuildContext context, RenderQuranLine renderObject) {
    renderObject
      ..onWordTapped = onWordTapped
      ..onRukuTapped = onRukuTapped
      ..updateProperties(
        words: words,
        baseStyle: baseStyle,
        lineHeight: lineHeight,
        centered: centered,
        allowScaleUp: allowScaleUp,
        maxScale: maxScale,
      );
  }
}

class RenderQuranLine extends RenderBox {
  static const double maxJustifyWidth = 700.0;

  /// Visual ascent and descent factors (in ems) for bundled Mushaf fonts.
  ///
  /// Both DigitalKhatt fonts declare generous OS/2/hhea vertical metrics
  /// (ascent=1.50, descent=0.70, lineGap=0.20 => 2.40 em total) while actual
  /// glyph + harakat ink fits inside ~1.75 em (IndoPak) / ~1.84 em (Uthmani).
  /// Trimming the unused top/bottom padding prevents artificial downscaling
  /// without clipping glyphs.
  static (double ascentFactor, double descentFactor)? _visualVerticalFactors(
    String? fontFamily,
  ) {
    return switch (fontFamily) {
      'Al Mushaf' => (1.20, 0.55),
      'Uthmanic' => (1.24, 0.60),
      _ => null,
    };
  }

  /// Expected unscaled visual line height for [baseStyle].
  static double visualLineHeight(TextStyle baseStyle) {
    final fontSize = baseStyle.fontSize ?? 14.0;
    final factors = _visualVerticalFactors(baseStyle.fontFamily);
    if (factors != null) {
      return fontSize * (factors.$1 + factors.$2);
    }
    final tp = TextPainter(
      text: TextSpan(text: 'ا', style: baseStyle),
      textDirection: TextDirection.rtl,
    )..layout();
    final h = tp.height;
    tp.dispose();
    return h;
  }

  List<QuranLineWord> _words;
  TextStyle _baseStyle;
  double _lineHeight;
  bool _centered;
  bool _allowScaleUp;
  double? _maxScale;

  void Function(int ayahIndex, int wordIndex, bool longPress)? onWordTapped;
  void Function(int ayahIndex)? onRukuTapped;

  List<_CachedWordPainter> _painters = [];

  // Computed layout state (unscaled content coordinates, plus transform to local)
  List<double> _wordX = const [];
  List<double> _wordY = const [];
  double _contentWidth = 0;
  double _visualTop = 0;
  double _visualHeight = 0;
  double _scale = 1.0;
  double _offsetX = 0;
  double _offsetY = 0;
  double _gap = 0;

  late final TapAndLongPressGestureRecognizer _recognizer;
  int _downWordIndex = -1;

  RenderQuranLine({
    required List<QuranLineWord> words,
    required TextStyle baseStyle,
    required double lineHeight,
    required bool centered,
    required bool allowScaleUp,
    double? maxScale,
    this.onWordTapped,
    this.onRukuTapped,
  }) : _words = words,
       _baseStyle = baseStyle,
       _lineHeight = lineHeight,
       _centered = centered,
       _allowScaleUp = allowScaleUp,
       _maxScale = maxScale {
    _recognizer = TapAndLongPressGestureRecognizer(
      onTap: _handleTap,
      onLongPress: _handleLongPress,
      enableFeedback: false,
    );
    _rebuildAllPainters();
  }

  // Exposed for regression and hit-test verification.
  double get debugScale => _scale;
  double get debugOffsetX => _offsetX;
  double get debugOffsetY => _offsetY;
  double get debugContentWidth => _contentWidth;
  double get debugGap => _gap;
  int get wordCount => _words.length;

  /// Returns the painted bounding rect of word `i` in this RenderBox's local coordinates.
  Rect wordRectAt(int i) {
    final p = _painters[i];
    final left = _offsetX + _wordX[i] * _scale;
    final top = _offsetY + _visualTop * _scale;
    return Rect.fromLTWH(left, top, p.width * _scale, _visualHeight * _scale);
  }

  void updateProperties({
    required List<QuranLineWord> words,
    required TextStyle baseStyle,
    required double lineHeight,
    required bool centered,
    required bool allowScaleUp,
    double? maxScale,
  }) {
    final styleChanged =
        baseStyle.fontFamily != _baseStyle.fontFamily ||
        baseStyle.fontSize != _baseStyle.fontSize ||
        baseStyle.color != _baseStyle.color ||
        baseStyle.letterSpacing != _baseStyle.letterSpacing ||
        baseStyle.fontWeight != _baseStyle.fontWeight;
    final layoutFlagChanged =
        lineHeight != _lineHeight ||
        centered != _centered ||
        allowScaleUp != _allowScaleUp ||
        maxScale != _maxScale;

    _baseStyle = baseStyle;
    _lineHeight = lineHeight;
    _centered = centered;
    _allowScaleUp = allowScaleUp;
    _maxScale = maxScale;

    if (styleChanged || words.length != _words.length) {
      _words = words;
      _rebuildAllPainters();
      markNeedsLayout();
      return;
    }

    // Same length & base style: diff word-by-word so highlight-only updates do
    // ZERO reshaping and single-word color changes reshape ONLY that one word.
    bool anyLayoutChange = layoutFlagChanged;
    bool anyPaintChange = false;
    final prevWords = _words;
    _words = words;

    for (int i = 0; i < words.length; i++) {
      final oldW = prevWords[i];
      final newW = words[i];
      if (!oldW.sameShaping(newW)) {
        final oldEntry = _painters[i];
        final newEntry = QuranWordPainterCache._acquire(
          newW.text,
          _baseStyle,
          newW.textColor,
        );
        _painters[i] = newEntry;
        if (oldEntry.width != newEntry.width ||
            oldEntry.height != newEntry.height ||
            oldEntry.baseline != newEntry.baseline) {
          anyLayoutChange = true;
        }
        QuranWordPainterCache._release(oldEntry);
        anyPaintChange = true;
      }
      if (oldW.spaceBefore != newW.spaceBefore ||
          oldW.spaceAfter != newW.spaceAfter) {
        anyLayoutChange = true;
      }
      if (oldW.backgroundColor != newW.backgroundColor ||
          oldW.hidden != newW.hidden) {
        anyPaintChange = true;
      }
    }

    if (anyLayoutChange) {
      markNeedsLayout();
    } else if (anyPaintChange) {
      markNeedsPaint();
    }
  }

  void _rebuildAllPainters() {
    // Acquire new entries before releasing old ones so reusable entries aren't
    // evicted mid-swap and disposal stays exception-safe.
    final next = List<_CachedWordPainter>.generate(
      _words.length,
      (i) => QuranWordPainterCache._acquire(
        _words[i].text,
        _baseStyle,
        _words[i].textColor,
      ),
      growable: false,
    );
    final old = _painters;
    _painters = next;
    for (final p in old) {
      QuranWordPainterCache._release(p);
    }
  }

  bool _hasGapBetween(int leftLogicalIdx, int rightLogicalIdx) {
    return _words[leftLogicalIdx].spaceAfter ||
        _words[rightLogicalIdx].spaceBefore;
  }

  @override
  void performLayout() {
    final requestedWidth =
        constraints.hasBoundedWidth
            ? constraints.maxWidth
            : maxJustifyWidth;
    final width = constraints.constrainWidth(requestedWidth);
    final height = constraints.constrainHeight(_lineHeight);
    size = Size(width, height);

    final n = _words.length;
    if (n == 0) {
      _wordX = const [];
      _wordY = const [];
      _contentWidth = 0;
      _visualTop = 0;
      _visualHeight = 0;
      _scale = 1.0;
      _offsetX = 0;
      _offsetY = 0;
      _gap = 0;
      return;
    }

    final minGap = QuranWordPainterCache.minWordGap(_baseStyle);
    double totalWordsWidth = 0;
    double maxAscent = 0;
    double maxDescent = 0;
    int gapCount = 0;

    for (int i = 0; i < n; i++) {
      final p = _painters[i];
      totalWordsWidth += p.width;
      if (p.baseline > maxAscent) maxAscent = p.baseline;
      final descent = p.height - p.baseline;
      if (descent > maxDescent) maxDescent = descent;
      if (i > 0 && _hasGapBetween(i - 1, i)) {
        gapCount++;
      }
    }

    final fontSize = _baseStyle.fontSize ?? 14.0;
    final factors = _visualVerticalFactors(_baseStyle.fontFamily);
    final visualAscent =
        factors != null ? math.min(maxAscent, fontSize * factors.$1) : maxAscent;
    final visualDescent =
        factors != null
            ? math.min(maxDescent, fontSize * factors.$2)
            : maxDescent;
    final visualTop = maxAscent - visualAscent;
    final visualHeight = visualAscent + visualDescent;

    final naturalWidth = totalWordsWidth + gapCount * minGap;
    final scaleY = visualHeight > 0 ? (height / visualHeight) : 1.0;
    double upperScale = _allowScaleUp ? scaleY : math.min(1.0, scaleY);
    if (_maxScale != null && _maxScale! > 0) {
      upperScale = math.min(upperScale, _maxScale!);
    }
    final targetFillWidth = math.min(width, maxJustifyWidth);
    // Account for vertical/page-uniform scaling so justified lines still span
    // edge-to-edge after uniform scaling, while capping extreme inter-word gaps
    // on vertically compressed viewports.
    final effectiveTargetWidth =
        upperScale > 0 ? (targetFillWidth / upperScale) : targetFillWidth;
    final maxJustifyGap = math.max(minGap, visualHeight * 1.5);

    double gap;
    double contentWidth;
    if (!_centered && gapCount > 0 && naturalWidth < effectiveTargetWidth) {
      final idealGap = (effectiveTargetWidth - totalWordsWidth) / gapCount;
      gap = math.min(idealGap, maxJustifyGap);
      contentWidth = totalWordsWidth + gapCount * gap;
    } else {
      gap = minGap;
      contentWidth = naturalWidth;
    }

    // Use targetFillWidth (capped at 700) for scaleX too so justified and dense
    // lines share identical margins on wide viewports (tablets / desktop).
    final scaleX = contentWidth > 0 ? (targetFillWidth / contentWidth) : 1.0;
    final scale = math.min(scaleX, upperScale);

    _contentWidth = contentWidth;
    _visualTop = visualTop;
    _visualHeight = visualHeight;
    _scale = scale;
    _gap = gap;
    _offsetX = (width - contentWidth * scale) * 0.5;
    _offsetY = (height - visualHeight * scale) * 0.5 - visualTop * scale;

    final wx =
        _wordX.length == n ? _wordX : List<double>.filled(n, 0, growable: false);
    final wy =
        _wordY.length == n ? _wordY : List<double>.filled(n, 0, growable: false);

    // Place words right-to-left in unscaled content space [0, contentWidth].
    double cursor = contentWidth;
    for (int i = 0; i < n; i++) {
      if (i > 0 && _hasGapBetween(i - 1, i)) {
        cursor -= gap;
      }
      final p = _painters[i];
      cursor -= p.width;
      wx[i] = cursor;
      wy[i] = maxAscent - p.baseline;
    }
    _wordX = wx;
    _wordY = wy;
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final n = _words.length;
    if (n == 0 || _scale <= 0 || _wordX.length != n) return;

    final canvas = context.canvas;
    canvas.save();
    canvas.translate(offset.dx + _offsetX, offset.dy + _offsetY);
    if (_scale != 1.0) {
      canvas.scale(_scale, _scale);
    }

    // Pass 1: coalesce each contiguous run sharing the same backgroundColor
    // into a single drawRect so semi-transparent dark-mode highlights never
    // show 1px anti-aliasing seams at fractional scale.
    Paint? bgPaint;
    int i = 0;
    while (i < n) {
      final bg = _words[i].backgroundColor;
      if (bg == null) {
        i++;
        continue;
      }
      int end = i;
      while (end + 1 < n && _words[end + 1].backgroundColor == bg) {
        end++;
      }
      bgPaint ??= Paint();
      bgPaint.color = bg;
      // In RTL, word `i` is rightmost and word `end` is leftmost.
      final left = _wordX[end];
      final right = _wordX[i] + _painters[i].width;
      canvas.drawRect(
        Rect.fromLTRB(left, _visualTop, right, _visualTop + _visualHeight),
        bgPaint,
      );
      i = end + 1;
    }

    // Pass 2: paint shaped glyphs (skip hidden words while preserving layout).
    for (int j = 0; j < n; j++) {
      if (!_words[j].hidden) {
        _painters[j].painter.paint(canvas, Offset(_wordX[j], _wordY[j]));
      }
    }

    canvas.restore();
  }

  /// Finds the interactive word index at [localPosition], or -1 if none.
  int hitTestWordIndex(Offset localPosition) {
    final n = _words.length;
    if (n == 0 || _scale <= 0 || _wordX.length != n) return -1;
    if (localPosition.dy < 0 || localPosition.dy > size.height) return -1;

    final cx = (localPosition.dx - _offsetX) / _scale;
    if (cx < -_gap * 0.5 || cx > _contentWidth + _gap * 0.5) return -1;

    // Direct hit inside a word's bounding box first.
    for (int i = 0; i < n; i++) {
      final left = _wordX[i];
      final right = left + _painters[i].width;
      if (cx >= left && cx <= right) {
        return _words[i].isInteractive ? i : -1;
      }
    }

    // Fallback: if tapped in the whitespace gap between words, pick the nearest
    // interactive word within half-gap tolerance.
    int bestIdx = -1;
    double bestDist = _gap * 0.55;
    for (int i = 0; i < n; i++) {
      if (!_words[i].isInteractive) continue;
      final left = _wordX[i];
      final right = left + _painters[i].width;
      final dist = cx < left ? (left - cx) : (cx > right ? cx - right : 0.0);
      if (dist <= bestDist) {
        bestDist = dist;
        bestIdx = i;
      }
    }
    return bestIdx;
  }

  @override
  bool hitTestSelf(Offset position) => true;

  @override
  void handleEvent(PointerEvent event, BoxHitTestEntry entry) {
    assert(debugHandleEvent(event, entry));
    if (event is PointerDownEvent &&
        _recognizer.state == GestureRecognizerState.ready) {
      final idx = hitTestWordIndex(event.localPosition);
      if (idx != -1) {
        _downWordIndex = idx;
        _recognizer.addPointer(event);
      } else {
        _downWordIndex = -1;
      }
    }
  }

  void _handleTap() {
    final idx = _downWordIndex;
    if (idx < 0 || idx >= _words.length) return;
    final w = _words[idx];
    if (w.kind == QuranWordKind.rukuMarker) {
      onRukuTapped?.call(w.ayahIndex);
    } else if (w.kind == QuranWordKind.word) {
      onWordTapped?.call(w.ayahIndex, w.wordIndex, false);
    }
  }

  void _handleLongPress() {
    final idx = _downWordIndex;
    if (idx < 0 || idx >= _words.length) return;
    final w = _words[idx];
    if (w.kind == QuranWordKind.word) {
      HapticFeedback.vibrate();
      onWordTapped?.call(w.ayahIndex, w.wordIndex, true);
    }
  }

  @override
  void dispose() {
    _recognizer.dispose();
    for (final p in _painters) {
      QuranWordPainterCache._release(p);
    }
    _painters = const [];
    super.dispose();
  }
}
