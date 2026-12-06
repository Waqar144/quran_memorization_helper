import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:quran_memorization_helper/models/routing.dart';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:async';
import 'package:quran_memorization_helper/models/settings.dart';
import 'package:quran_memorization_helper/models/ayat.dart';
import 'package:quran_memorization_helper/quran_data/pages.dart';
import 'package:quran_memorization_helper/quran_data/quran_text.dart';
import 'package:quran_memorization_helper/quran_data/salasa_nisf_ruba_data.dart';
import 'package:quran_memorization_helper/quran_data/surahs.dart';
import 'package:quran_memorization_helper/quran_data/para_bounds.dart';
import 'package:quran_memorization_helper/quran_data/ayat.dart';
import 'package:quran_memorization_helper/quran_data/rukus.dart';
import 'package:quran_memorization_helper/quran_data/sixteen_line_indopak_layout.dart';
import 'package:quran_memorization_helper/quran_data/fifteen_line_uthmani_layout.dart';
import 'package:quran_memorization_helper/quran_data/fifteen_line_indopak_layout.dart';
import 'package:quran_memorization_helper/quran_data/thirteen_line_indopak_layout.dart';
import 'package:quran_memorization_helper/tilawa/follower.dart';
import 'package:quran_memorization_helper/tilawa/recitation.dart';
import 'package:quran_memorization_helper/quran_data/page_layout_types.dart'
    as layout;
import 'package:quran_memorization_helper/utils/utils.dart';
import 'package:quran_memorization_helper/widgets/mutashabiha_ayat_list_item.dart';
import 'package:quran_memorization_helper/widgets/quran_line.dart';
import 'package:quran_memorization_helper/widgets/tap_and_longpress_gesture_recognizer.dart';
import 'package:quran_memorization_helper/pages/page_constants.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:flutter/gestures.dart';
import 'dart:math';

final _markedWordStyleLight = TextStyle(
  inherit: true,
  backgroundColor: Colors.red.shade100,
  color: Colors.red,
);
final _markedWordStyleDark = TextStyle(
  inherit: true,
  backgroundColor: Colors.red.withAlpha(80),
  color: Colors.red,
);

TextStyle _markedWordStyle(bool dark) {
  if (dark) {
    return _markedWordStyleDark;
  }
  return _markedWordStyleLight;
}

final _markedAyahBGStyleLight = TextStyle(
  inherit: true,
  backgroundColor: Colors.red.shade100,
);
final _markedAyahBGStyleDark = TextStyle(
  inherit: true,
  backgroundColor: Colors.red.withAlpha(80),
);

TextStyle _markedAyahBGStyle(bool dark) {
  if (dark) {
    return _markedAyahBGStyleDark;
  }
  return _markedAyahBGStyleLight;
}

final _markedMutAyahBGStyleLight = TextStyle(
  inherit: true,
  color: Colors.indigo,
  backgroundColor: Colors.red.shade100,
);
final _markedMutAyahBGStyleDark = _markedMutAyahBGStyleLight.copyWith(
  color: Colors.indigo.shade200,
  backgroundColor: Colors.red.withAlpha(80),
);
TextStyle _markedMutAyahBGStyle(bool dark) {
  if (dark) {
    return _markedMutAyahBGStyleDark;
  }
  return _markedMutAyahBGStyleLight;
}

const TextStyle _mutStyleLight = TextStyle(inherit: true, color: Colors.indigo);
TextStyle _mutStyle(bool dark) {
  if (dark) {
    return _mutStyleLight.copyWith(color: Colors.indigo.shade200);
  }
  return _mutStyleLight;
}

TextStyle _highlightStyle(bool dark) {
  final TextStyle _highlihtStyleLight = TextStyle(
    inherit: true,
    backgroundColor: Colors.yellow.shade300,
  );

  if (dark) {
    return _highlihtStyleLight.copyWith(
      backgroundColor: Colors.yellow.withAlpha(80),
    );
  }
  return _highlihtStyleLight;
}

double _availableHeight(BuildContext context) {
  // top,bottom padding, will include notch and stuff
  final mqPadding = MediaQuery.paddingOf(context);
  final viewPadding = View.of(context).viewPadding;
  final dpr = MediaQuery.devicePixelRatioOf(context);
  final double top = (viewPadding.top / dpr) + mqPadding.top;
  final double bottom = (viewPadding.bottom / dpr) + mqPadding.bottom;

  final dualPage = Settings.instance.temporaryState.dualPage;

  final appBarHeight = dualPage ? 0 : kToolbarHeight;
  final padding = top + bottom + appBarHeight;

  // dont go below 200, we will scroll if below
  return max(200, MediaQuery.sizeOf(context).height - (padding));
}

double _heightMultiplier() {
  if (!Settings.instance.reflowMode) return 1.0;

  final fontSize = Settings.instance.fontSize;
  return switch (fontSize) {
    24 => 1.0,
    28 => 1.2,
    30 => 1.4,
    32 => 1.6,
    34 => 1.8,
    36 => 2.0,
    38 => 2.2,
    _ => throw "unsupported font size $fontSize",
  };
}

class Translation {
  /// The filename of translation
  final String fileName;

  /// The translation buffer
  final ByteBuffer transUtf8;

  /// The line offsets into the buffer
  final List<int> transLineOffsets;

  /// Is this translation the builtin one?
  final bool isBundledTranslation;

  bool get isUrdu => isBundledTranslation || fileName.startsWith("ur.");

  Translation({
    required this.fileName,
    required this.transUtf8,
    required this.transLineOffsets,
    required this.isBundledTranslation,
  });
}

class TranslationTile extends StatefulWidget {
  final String translation;
  final bool isUrduTranslation;
  final bool hasNoMutashabihat;
  final int ayahIndex;

  const TranslationTile(
    this.translation,
    this.isUrduTranslation, {
    required this.hasNoMutashabihat,
    required this.ayahIndex,
    super.key,
  });

  @override
  State<StatefulWidget> createState() => _TranslationTileState();
}

class _TranslationTileState extends State<TranslationTile> {
  @override
  Widget build(BuildContext context) {
    final children = [
      Text(
        widget.translation.trim(),
        textDirection: widget.isUrduTranslation ? TextDirection.rtl : null,
        style:
            widget.isUrduTranslation
                ? const TextStyle(
                  fontFamily: "Urdu",
                  fontSize: 22,
                  letterSpacing: 0.0,
                  height: 1.8,
                )
                : null,
      ),
    ];

    if (widget.hasNoMutashabihat) {
      return ListTile(
        title: Column(
          children: [...children, const Divider(indent: 10, endIndent: 10)],
        ),
        subtitle: Text(
          QuranText.instance.spaceSplittedAyahText(widget.ayahIndex),
          textDirection: TextDirection.rtl,
          style: TextStyle(
            fontFamily: getQuranFont(),
            fontSize: 22,
            wordSpacing: 1,
            letterSpacing: 0,
          ),
        ),
      );
    }

    return ExpansionTile(
      title: const Text("Translation"),
      childrenPadding: EdgeInsets.only(left: 8, right: 8),
      children: children,
    );
  }
}

class LongPressActionSheet extends StatefulWidget {
  final Widget? mutashabihaList;
  final Translation translation;

  /// absoluteAyah index of tapped ayah
  final int tappedAyahIdx;

  const LongPressActionSheet({
    super.key,
    required this.mutashabihaList,
    required this.translation,
    required this.tappedAyahIdx,
  });

  @override
  State<StatefulWidget> createState() => _LongPressActionSheetState();
}

class _LongPressActionSheetState extends State<LongPressActionSheet> {
  late PageController _controller;

  @override
  void initState() {
    int currentAyah = widget.tappedAyahIdx;
    _controller = PageController(initialPage: currentAyah);

    super.initState();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  String surahAyahText(int ayahIdx) {
    int surah = surahForAyah(ayahIdx);
    int ayah = toSurahAyahOffset(surah, ayahIdx);
    return "${surahNameForIdx(surah)}:${ayah + 1}";
  }

  @override
  Widget build(BuildContext context) {
    return PageView.builder(
      reverse: true,
      itemCount: QuranText.instance.ayahCount(),
      controller: _controller,
      itemBuilder: (context, index) {
        final int ayah = index;
        final int s = widget.translation.transLineOffsets[ayah];
        final int e = widget.translation.transLineOffsets[ayah + 1];
        String translation = utf8.decode(
          widget.translation.transUtf8.asUint8List(s, e - s),
        );
        String metadata = surahAyahText(ayah);
        final int surahIdx = surahForAyah(ayah);
        final int surahAyahIdx = toSurahAyahOffset(surahIdx, ayah);

        // if mutashabiha is null, we always show translation
        bool dontShowMutashabih =
            (widget.mutashabihaList == null) ||
            // else if user has swiped, then we expand
            (widget.mutashabihaList != null && widget.tappedAyahIdx != ayah);
        final translationWidget = TranslationTile(
          translation,
          widget.translation.isUrdu,
          ayahIndex: ayah,
          hasNoMutashabihat: dontShowMutashabih,
        );

        final openOnQuranCom = TextButton.icon(
          onPressed: () {
            launchUrl(
              Uri.parse(
                "https://quran.com/${surahIdx + 1}:${surahAyahIdx + 1}",
              ),
            );
          },
          icon: const Icon(Icons.open_in_new),
          label: Text("$metadata on Quran.com"),
        );

        const animDuration = Duration(milliseconds: 150);
        const curve = Curves.easeIn;
        final nextPageButton = FilledButton(
          child: const Icon(Icons.arrow_back),
          onPressed: () {
            _controller.nextPage(duration: animDuration, curve: curve);
          },
        );
        final prevPageButton = FilledButton(
          child: const Icon(Icons.arrow_forward),
          onPressed: () {
            _controller.previousPage(duration: animDuration, curve: curve);
          },
        );

        List<Widget> listChildren;

        if (widget.tappedAyahIdx == ayah && widget.mutashabihaList != null) {
          listChildren = [
            openOnQuranCom,
            translationWidget,
            const Divider(),
            widget.mutashabihaList!,
          ];
        } else {
          listChildren = [openOnQuranCom, translationWidget];
        }

        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Expanded(child: ListView(children: listChildren)),
            Padding(
              padding: const EdgeInsets.all(8.0),
              child: Row(
                children: [nextPageButton, const Spacer(), prevPageButton],
              ),
            ),
          ],
        );
      },
    );
  }
}

class LineAyah {
  final int ayahIndex;
  final String text;
  final int wordStartInAyahIdx;
  const LineAyah(this.ayahIndex, this.text, {this.wordStartInAyahIdx = 0});
}

class Line {
  final List<LineAyah> lineAyahs;
  const Line(this.lineAyahs);
}

class Page {
  final int pageNum;
  final List<Line> lines;
  const Page(this.pageNum, this.lines);
}

class ReadQuranWidget extends StatefulWidget {
  final ParaAyatModel model;
  final PageController pageController;
  final VoidCallback verticalScrollResetFn;
  final Function(int) pageChangedCallback;
  final Orientation orientation;
  final List<int> ayahsToHighlight;

  const ReadQuranWidget(
    this.model, {
    required this.pageController,
    super.key,
    required this.verticalScrollResetFn,
    required this.pageChangedCallback,
    required this.orientation,
    this.ayahsToHighlight = const [],
  });

  @override
  State<StatefulWidget> createState() => _ReadQuranWidget();
}

class _ReadQuranWidget extends State<ReadQuranWidget>
    with SingleTickerProviderStateMixin {
  List<layout.Page> _pages = [];
  List<(int, int)> _dualPages = [];
  List<Mutashabiha> _mutashabihat = [];
  Set<int> _mutashabihaAyahs = {};
  Translation? _translation;
  final _repaintNotifier = StreamController<int>.broadcast();

  @override
  void initState() {
    widget.model.addListener(onModelChanged);
    Settings.instance.addListener(clearCachedTranslation);
    // WidgetsBinding.instance.addPostFrameCallback((_) {
    //   Future.delayed(const Duration(milliseconds: 100), () {
    //     _fwdPgs();
    //   });
    // });
    super.initState();
    WakelockPlus.enable(); // disable auto screen turn off
  }

  /* Test code to scroll through all pages */
  // void _fwdPgs() {
  //   if (widget.pageController.positions.isEmpty) {
  //     Future.delayed(const Duration(milliseconds: 10), () {
  //       _fwdPgs();
  //     });
  //     return;
  //   }
  //
  //   if (widget.pageController.page == null) {
  //     return;
  //   }
  //   if (widget.pageController.page!.toInt() + 1 < _pages.length) {
  //     widget.pageController.jumpToPage(widget.pageController.page!.toInt() + 1);
  //     Future.delayed(const Duration(milliseconds: 30), () {
  //       // print("Next! ${widget.pageController.page!.toInt()} ${_pages.length}");
  //       _fwdPgs();
  //     });
  //   }
  // }

  @override
  void dispose() {
    widget.model.removeListener(onModelChanged);
    Settings.instance.removeListener(clearCachedTranslation);
    _repaintNotifier.close();
    super.dispose();
    WakelockPlus.disable();
  }

  void clearCachedTranslation() {
    // rebuild as reflow mode or other setting might have changed
    setState(() {
      _translation = null;
    });
  }

  void onModelChanged() {
    _repaintNotifier.add(0);
  }

  List<layout.Page> _getPageLayoutList() {
    return switch (Settings.instance.mushaf) {
      Mushaf.Indopak16Line => pages16Indopak,
      Mushaf.Uthmani15Line => pages15Uthmani,
      Mushaf.Indopak15Line => pages15Indopak,
      Mushaf.Indopak13Line => pages13Indopak,
    };
  }

  Future<Object> doload() async {
    // we lazy load the mutashabiha ayat text
    _pages = _getPageLayoutList();
    _mutashabihat = await importAllMutashabihat();
    _mutashabihaAyahs = {
      for (final m in _mutashabihat)
        for (final a in m.src.surahAyahIndexes)
          toAbsoluteAyahOffset(m.src.surahIdx, a),
    };

    _dualPages = [];
    if (Settings.instance.temporaryState.dualPage) {
      int i = 0;
      for (; i + 2 < _pages.length; i += 2) {
        _dualPages.add((i + 1, i));
      }

      if (i < _pages.length) {
        _dualPages.add((i + 1, i));
      }
      return _dualPages;
    }

    return _pages;
  }

  bool _isMutashabihaAyat(int surahAyahIdx, int surahIdx) {
    return _mutashabihaAyahs.contains(
      toAbsoluteAyahOffset(surahIdx, surahAyahIdx),
    );
  }

  List<Mutashabiha> _getMutashabihaAyat(int surahAyahIdx, int surahIdx) {
    List<Mutashabiha> ret = [];
    for (final m in _mutashabihat) {
      if (m.src.surahIdx == surahIdx &&
          m.src.surahAyahIndexes.contains(surahAyahIdx)) {
        ret.add(m);
      }
    }
    return ret;
  }

  Ayat? _getAyatInDB(int ayahIdx) {
    return widget.model.getAyahInDB(ayahIdx);
  }

  static Future<Translation> _loadTranslation() async {
    ByteBuffer transUtf8;
    final isBundledTranslation = Settings.instance.translationFile.isEmpty;
    if (isBundledTranslation) {
      transUtf8 = (await rootBundle.load("assets/ur.junagarhi.txt")).buffer;
    } else {
      final data = File(Settings.instance.translationFile).readAsBytesSync();
      transUtf8 = data.buffer;
    }

    List<int> transLineOffsets = [];
    transLineOffsets.add(0);
    int start = 0;
    final utf = transUtf8.asUint8List();
    int next = utf.indexOf(10);
    while (next != -1) {
      transLineOffsets.add(next);

      start = next + 1;
      next = utf.indexOf(10, start);
    }

    return Translation(
      fileName: Settings.instance.translationFile,
      transUtf8: transUtf8,
      transLineOffsets: transLineOffsets,
      isBundledTranslation: isBundledTranslation,
    );
  }

  void _onAyahLongPressed(int ayahIdx) async {
    int surahIdx = surahForAyah(ayahIdx);
    int surahAyah = toSurahAyahOffset(surahIdx, ayahIdx);
    List<Mutashabiha> mutashabihat = _getMutashabihaAyat(surahAyah, surahIdx);

    _translation ??= await _loadTranslation();

    for (int i = 0; i < mutashabihat.length; ++i) {
      mutashabihat[i].loadText();
    }

    Widget? mutashabihaWidget;
    if (mutashabihat.isNotEmpty) {
      mutashabihaWidget = ListView.separated(
        physics: const NeverScrollableScrollPhysics(),
        shrinkWrap: true,
        separatorBuilder: (ctx, index) => const Divider(height: 1),
        itemCount: mutashabihat.length,
        itemBuilder: (ctx, index) {
          return MutashabihaAyatListItem(
            mutashabiha: mutashabihat[index],
            onGotoMutashabiha: (int ayah) {
              final page = getPageForAyah(ayah, Settings.instance.mushaf);
              Navigator.of(context).pushNamed(
                goToPageModal,
                arguments: ReadOnlyQuranPageArgs(widget.model, page),
              );
            },
          );
        },
      );
    }

    if (!mounted) return;

    return await showModalBottomSheet(
      context: context,
      scrollControlDisabledMaxHeightRatio:
          Settings.instance.temporaryState.dualPage ? 0.8 : 0.6,
      builder: (context) {
        return SizedBox(
          width: MediaQuery.sizeOf(context).width,
          child: Padding(
            padding: const EdgeInsets.only(top: 8.0, bottom: 8.0),
            child: LongPressActionSheet(
              mutashabihaList: mutashabihaWidget,
              translation: _translation!,
              tappedAyahIdx: ayahIdx,
            ),
          ),
        );
      },
    );
  }

  void _onAyahTapped(int ayahIdx, int wordIdx, bool longPress) async {
    bool tapToShowBottomSheet = Settings.instance.tapToShowTranslation;
    if ((longPress && !tapToShowBottomSheet) ||
        (!longPress && tapToShowBottomSheet)) {
      _onAyahLongPressed(ayahIdx);
      return;
    }

    Ayat? ayatInDb = _getAyatInDB(ayahIdx);
    // otherwise we add/remove ayah
    if (ayatInDb != null && ayatInDb.markedWords.contains(wordIdx)) {
      // remove
      widget.model.removeMarkedWordInAyat(ayahIdx, wordIdx);
    } else {
      // add
      Ayat ayat = Ayat("", [wordIdx], ayahIdx: ayahIdx);
      widget.model.addAyahs([ayat]);
    }
  }

  static List<Line> _linesForPage(List<layout.Page> pages, int pageIndex) {
    final page = pages[pageIndex];
    final List<Line> pageLines = List.filled(
      page.lines.length,
      Line(const []),
      growable: false,
    );
    int currentLine = 0;

    for (
      int lineIdx = 0;
      lineIdx < page.lines.length;
      ++lineIdx, ++currentLine
    ) {
      final l = page.lines[lineIdx];
      final ayah = l.ayahIdx;
      final start = l.wordStartInAyahIdx;

      if (ayah < 0) {
        pageLines[currentLine] = Line([
          LineAyah(start == -999 ? start : start - 1, ""),
        ]);
        continue;
      }

      int? nextAyah;
      int? nextAyahStart;
      if (lineIdx + 1 < page.lines.length) {
        if (page.lines[lineIdx + 1].ayahIdx >= 0) {
          final nextLine = page.lines[lineIdx + 1];
          nextAyah = nextLine.ayahIdx;
          nextAyahStart = nextLine.wordStartInAyahIdx;
        } else {
          // find next valid ayah
          for (int j = lineIdx + 1; j < page.lines.length; ++j) {
            if (page.lines[j].ayahIdx >= 0) {
              nextAyah = page.lines[j].ayahIdx;
              nextAyahStart = 0;
              break;
            } else if (page.lines[j].ayahIdx < 0) {
              // we are at the end of surah. Check if there are any ayahs left
              int surah = surahForAyah(ayah);
              assert(surah >= 0);
              int surahAyah = toSurahAyahOffset(surah, ayah);
              final surahData = surahDataForIdx(surah);
              if (surahAyah + 1 < surahData.ayahCount) {
                // go to the end of surah
                nextAyah = toAbsoluteAyahOffset(surah, surahData.ayahCount);
                nextAyahStart = 0;
              }
            }
          }
        }
      } else if (pageIndex + 1 < pages.length) {
        final nextPage = pages[pageIndex + 1];
        if (nextPage.lines.first.ayahIdx >= 0) {
          final nextPageFirstLine = nextPage.lines.first;
          nextAyah = nextPageFirstLine.ayahIdx;
          nextAyahStart = nextPageFirstLine.wordStartInAyahIdx;
        } else {
          // find next valid ayah
          for (int j = 0; j < nextPage.lines.length; ++j) {
            if (nextPage.lines[j].ayahIdx >= 0) {
              nextAyah = nextPage.lines[j].ayahIdx;
              nextAyahStart = 0;
              break;
            }
          }
        }
      }
      // last page, second last ayah
      else if (pageIndex + 1 == pages.length &&
          ayah == 6234 &&
          lineIdx + 1 >= page.lines.length) {
        // Do a +1 so that it adds the whole last ayah
        // ayahsForRanges adds all ayahs (ayah, nextAyah]
        // and for the nextAyah it adds upto nextAyahStart
        nextAyah = 6235 + 1;
        nextAyahStart = 0;
      }

      final ayahsForRanges = QuranText.instance.ayahsForRanges(
        ayah,
        start,
        nextAyah,
        nextAyahStart,
      );
      List<LineAyah> lineAyahs = List<LineAyah>.generate(
        ayahsForRanges.length,
        (i) {
          final a = ayahsForRanges[i];
          return LineAyah(
            a.$1,
            a.$2,
            wordStartInAyahIdx: i == 0 ? start : 0,
          );
        },
        growable: false,
      );
      pageLines[currentLine] = Line(lineAyahs);
    }
    return pageLines;
  }

  static int _numPageLinesForMushaf(Mushaf mushaf) {
    return switch (mushaf) {
      Mushaf.Indopak16Line => 16,
      Mushaf.Indopak15Line || Mushaf.Uthmani15Line => 15,
      Mushaf.Indopak13Line => 13,
    };
  }

  Widget _getPageWidget(
    int index, {
    double? fixedRowHeight,
    bool embeddedInScrollView = false,
  }) {
    if (index >= _pages.length || index < 0) {
      return const SizedBox.shrink();
    }

    List<int>? ayahsToHighlight;
    if (widget.ayahsToHighlight.isNotEmpty) {
      ayahsToHighlight =
          _pages[index].lines
              .where((line) => widget.ayahsToHighlight.contains(line.ayahIdx))
              .map((line) => line.ayahIdx)
              .toList();
    }

    return PageWidget(
      index,
      _pages[index].pageNum,
      _linesForPage(_pages, index),
      getAyatInDB: _getAyatInDB,
      onAyahTapped: _onAyahTapped,
      isMutashabihaAyat: _isMutashabihaAyat,
      repaintStream: _repaintNotifier.stream,
      isBookmarked: () => widget.model.bookmarks.contains(index),
      onToggleBookmark: () {
        if (widget.model.bookmarks.contains(index)) {
          widget.model.removeBookmark(index);
        } else {
          widget.model.addBookmark(index);
        }
      },
      ayahsToHighlight: ayahsToHighlight,
      fixedRowHeight: fixedRowHeight,
      embeddedInScrollView: embeddedInScrollView,
    );
  }

  @override
  Widget build(BuildContext context) {
    // set to true when swiping to load next para
    return FutureBuilder(
      future: doload(),
      builder: (context, snapshot) {
        if (_pages.isEmpty ||
            snapshot.connectionState != ConnectionState.done) {
          return SizedBox.shrink();
        }
        final bool isDualPage = snapshot.data is List<(int, int)>;

        return LayoutBuilder(
          builder: (context, constraints) {
            final baseHeight =
                constraints.hasBoundedHeight
                    ? constraints.maxHeight
                    : _availableHeight(context);
            final pageViewHeight = baseHeight * _heightMultiplier();

            double? dualRowHeight;
            bool dualNeedsScroll = false;
            if (isDualPage && !Settings.instance.reflowMode) {
              final mushaf = Settings.instance.mushaf;
              final numLines = _numPageLinesForMushaf(mushaf);
              final dividerCount = isIndoPak(mushaf) ? numLines + 1 : 2;
              const double topBorderHeight = 16.0;
              final usableHeight =
                  baseHeight - (dividerCount + 2 + topBorderHeight);
              final naturalRowHeight = usableHeight / numLines;
              // Scroll both pages together only when the screen is too short
              // (e.g. phone rotated to landscape); tablets/desktop stay unscrollable.
              const double minReadableRowHeight = 30.0;
              const double scrolledDualRowHeight = 32.0;
              dualNeedsScroll = naturalRowHeight < minReadableRowHeight;
              dualRowHeight =
                  dualNeedsScroll
                      ? scrolledDualRowHeight
                      : max(naturalRowHeight, 10.0);
            }

            return SizedBox(
              height: pageViewHeight,
              child: NotificationListener<OverscrollNotification>(
                onNotification: (noti) {
                  if (noti.depth == 0) {
                    int dir = noti.overscroll >= 0 ? 1 : -1;
                    bool lastpage = dir < 0;
                    if (lastpage) {
                      widget.pageController.jumpToPage(_pages.length - 1);
                    } else {
                      widget.pageController.jumpToPage(0);
                    }
                  }
                  return false;
                },
                child: PageView.builder(
                  onPageChanged: (newPage) {
                    // reset vertical scroll only if in reflow mode
                    // because otherwise its annoying as we usually
                    // have vertical scroll of 1 line and the user
                    // keeps scrolling that 1 line again and again
                    if (Settings.instance.reflowMode) {
                      widget.verticalScrollResetFn();
                    }
                    widget.pageChangedCallback(newPage);
                  },
                  controller: widget.pageController,
                  reverse: true,
                  itemCount: isDualPage ? _dualPages.length : _pages.length,
                  scrollBehavior:
                      const ScrollBehavior()..copyWith(overscroll: false),
                  itemBuilder: (ctx, index) {
                    if (isDualPage) {
                      final (first, second) = _dualPages[index];
                      if (dualNeedsScroll) {
                        return SingleChildScrollView(
                          physics: const ClampingScrollPhysics(),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Expanded(
                                child: _getPageWidget(
                                  first,
                                  fixedRowHeight: dualRowHeight,
                                  embeddedInScrollView: true,
                                ),
                              ),
                              Expanded(
                                child: _getPageWidget(
                                  second,
                                  fixedRowHeight: dualRowHeight,
                                  embeddedInScrollView: true,
                                ),
                              ),
                            ],
                          ),
                        );
                      }
                      return Row(
                        children: [
                          Expanded(
                            child: _getPageWidget(
                              first,
                              fixedRowHeight: dualRowHeight,
                            ),
                          ),
                          Expanded(
                            child: _getPageWidget(
                              second,
                              fixedRowHeight: dualRowHeight,
                            ),
                          ),
                        ],
                      );
                    } else {
                      return ExcludeSemantics(child: _getPageWidget(index));
                    }
                  },
                ),
              ),
            );
          },
        );
      },
    );
  }
}

class PageWidget extends StatefulWidget {
  final int pageIndex;
  final int pageNumber;
  final List<Line> _pageLines;
  final bool Function(int ayahIdx, int surahIdx) isMutashabihaAyat;
  final Ayat? Function(int ayahIdx) getAyatInDB;
  final void Function(int ayahIdx, int wordIdx, bool longPress) onAyahTapped;
  final Stream<int> repaintStream;
  final bool Function() isBookmarked;
  final void Function() onToggleBookmark;
  final List<int>? ayahsToHighlight;
  final double? fixedRowHeight;
  final bool embeddedInScrollView;

  const PageWidget(
    this.pageIndex,
    this.pageNumber,
    this._pageLines, {
    required this.isMutashabihaAyat,
    required this.getAyatInDB,
    required this.onAyahTapped,
    required this.repaintStream,
    required this.isBookmarked,
    required this.onToggleBookmark,
    required this.ayahsToHighlight,
    this.fixedRowHeight,
    this.embeddedInScrollView = false,
    super.key,
  });

  @override
  State<StatefulWidget> createState() => _PageWidgetState();
}

class _PageWidgetState extends State<PageWidget> {
  StreamSubscription<int>? _subscription;
  // Page-scoped recitation subscription used ONLY in reflow mode so off-screen
  // cached pages never rebuild; fixed-layout lines subscribe individually via
  // [_RecitationQuranLine] so PageWidget does zero work on word ticks.
  RecitationRangeSubscription? _reflowRecitationSub;
  int _reflowMinKey = -1;
  int _reflowMaxKey = -1;
  // Recognizers attached to the text spans of the last reflow-mode build;
  // fixed-layout lines each own a single persistent recognizer in RenderQuranLine.
  final List<GestureRecognizer> _recognizers = [];

  @override
  void initState() {
    super.initState();
    _subscription = widget.repaintStream.listen(_triggerRepaint);
    _syncReflowRecitationSub();
  }

  @override
  void didUpdateWidget(covariant PageWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncReflowRecitationSub();
  }

  void _syncReflowRecitationSub() {
    if (!Settings.instance.reflowMode) {
      if (_reflowRecitationSub != null) {
        Recitation.instance.removeRangeListener(_reflowRecitationSub!);
        _reflowRecitationSub = null;
        _reflowMinKey = -1;
        _reflowMaxKey = -1;
      }
      return;
    }

    int? minKey;
    int? maxKey;
    for (final line in widget._pageLines) {
      for (final a in line.lineAyahs) {
        if (a.ayahIndex < 0) continue;
        final lo = WordFollower.wordKey(a.ayahIndex, a.wordStartInAyahIdx);
        final hi = WordFollower.wordKey(a.ayahIndex, 999);
        minKey = minKey == null ? lo : min(minKey, lo);
        maxKey = maxKey == null ? hi : max(maxKey, hi);
      }
    }
    if (minKey == null || maxKey == null) return;
    if (_reflowRecitationSub != null &&
        _reflowMinKey == minKey &&
        _reflowMaxKey == maxKey) {
      return;
    }
    if (_reflowRecitationSub != null) {
      Recitation.instance.removeRangeListener(_reflowRecitationSub!);
    }
    _reflowMinKey = minKey;
    _reflowMaxKey = maxKey;
    _reflowRecitationSub = Recitation.instance.addRangeListener(
      minKey,
      maxKey,
      _onRecitationChanged,
    );
  }

  void _onRecitationChanged() {
    if (mounted) setState(() {});
  }

  void _triggerRepaint(v) {
    setState(() {});
  }

  @override
  void dispose() {
    _disposeRecognizers();
    _subscription?.cancel();
    if (_reflowRecitationSub != null) {
      Recitation.instance.removeRangeListener(_reflowRecitationSub!);
      _reflowRecitationSub = null;
    }
    super.dispose();
  }

  void _disposeRecognizers() {
    for (final r in _recognizers) {
      r.dispose();
    }
    _recognizers.clear();
  }

  Widget _getBism(TextStyle style, double rowHeight) {
    return Container(
      height: rowHeight,
      width: MediaQuery.sizeOf(context).width,
      decoration: BoxDecoration(
        color: Colors.green.withValues(alpha: 0.4),
        border: Border.all(color: Theme.of(context).dividerColor, width: 1),
      ),
      child: Text(
        String.fromCharCode(0xFDFD),
        textAlign: TextAlign.center,
        textDirection: TextDirection.rtl,
        style: style.copyWith(
          fontFamily: "Bismillah",
          fontSize: Theme.of(context).textTheme.headlineLarge?.fontSize,
        ),
      ),
    );
  }

  Widget _getSurahHeaddress(
    int surahIdx,
    TextStyle style,
    double rowHeight, {
    bool includeBismillah = false,
  }) {
    SurahData surahData = surahDataForIdx(surahIdx, arabic: true);
    final isSurahTawba = surahIdx == 8;
    return Container(
      padding: const EdgeInsets.only(left: 2, right: 2),
      height: rowHeight,
      decoration: BoxDecoration(
        color: Colors.green.withValues(alpha: 0.4),
        border: Border.all(color: Theme.of(context).dividerColor, width: 1),
      ),
      child: Row(
        children: [
          FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              " ${toArabicNumber(surahData.ayahCount)}",
              textDirection: TextDirection.rtl,
              textAlign: TextAlign.center,
              style: style.copyWith(fontFamily: "Urdu"),
            ),
          ),
          FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              "آياتها",
              textDirection: TextDirection.rtl,
              textAlign: TextAlign.center,
              style: style.copyWith(fontFamily: "Al Mushaf"),
            ),
          ),
          if (includeBismillah && !isSurahTawba) const Spacer(),
          if (includeBismillah && !isSurahTawba)
            FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                isSurahTawba ? "-" : String.fromCharCode(0xFDFD),
                textDirection: TextDirection.rtl,
                style: style.copyWith(
                  fontFamily: "Bismillah",
                  fontSize: Theme.of(context).textTheme.headlineLarge?.fontSize,
                ),
              ),
            ),
          const Spacer(),
          FittedBox(
            fit: BoxFit.contain,
            child: Text(
              String.fromCharCodes([surahGlyphCode(surahIdx), 0xe903]),
              textDirection: TextDirection.rtl,
              style: style.copyWith(fontFamily: "SurahNames"),
            ),
          ),
        ],
      ),
    );
  }

  void _onRukuTapped(int ayahIndex) async {
    final rukuData = getRukuData(ayahIndex)!;
    await showDialog(
      context: context,
      builder: (context) {
        return SimpleDialog(
          title: const Text("Ruku"),
          children: [
            ListTile(title: Text("Para Ruku No: ${rukuData.paraRuku + 1}")),
            ListTile(title: Text("Surah Ruku No: ${rukuData.surahRuku + 1}")),
          ],
        );
      },
    );
  }

  T _addRecognizer<T extends GestureRecognizer>(T recognizer) {
    _recognizers.add(recognizer);
    return recognizer;
  }

  /// Builds fixed-layout word tokens for [RenderQuranLine].
  List<QuranLineWord> _buildLineWords(
    Line line,
    List<(int ayahIndex, int, int, Ayat?, bool)> ayahData,
    ThemeData themeData,
    Mushaf mushaf,
  ) {
    final wordsOut = <QuranLineWord>[];
    final isIndoPk = isIndoPak(mushaf);
    final darkMode = themeData.brightness == Brightness.dark;
    final portionBg =
        darkMode ? Colors.lightGreen.withAlpha(180) : Colors.lightGreen;
    final rukuBg =
        darkMode ? Colors.amber.shade700.withAlpha(125) : Colors.amber.shade100;
    final markedWordBg =
        darkMode ? Colors.red.withAlpha(80) : Colors.red.shade100;
    final mutColor = darkMode ? Colors.indigo.shade200 : Colors.indigo;
    final highlightBg =
        darkMode ? Colors.yellow.withAlpha(80) : Colors.yellow.shade300;

    for (final a in line.lineAyahs) {
      final (_, _, _, Ayat? ayahInDb, bool isMutashabihaAyat) = ayahData
          .firstWhere(
            (data) => data.$1 == a.ayahIndex,
            orElse: () {
              throw "Unexpected unable to find the index for given ayahIdx: ${a.ayahIndex}";
            },
          );

      final isHighlighted =
          widget.ayahsToHighlight?.contains(a.ayahIndex) ?? false;
      final rawWords = a.text.split('\u200c');
      int lastNonEmpty = rawWords.length - 1;
      while (lastNonEmpty >= 0 && rawWords[lastNonEmpty].isEmpty) {
        lastNonEmpty--;
      }

      int wordIdx = a.wordStartInAyahIdx;
      for (int idx = 0; idx <= lastNonEmpty; idx++) {
        final w = rawWords[idx];
        if (w.isEmpty) continue;

        if (w.contains("\u06dd")) {
          if (isIndoPk) {
            final kind = isPortion(a.ayahIndex);
            if (kind != PortionKind.none) {
              wordsOut.add(
                QuranLineWord(
                  text: glyphForPortionKind(kind),
                  ayahIndex: a.ayahIndex,
                  wordIndex: -1,
                  kind: QuranWordKind.portionGlyph,
                  backgroundColor: portionBg,
                ),
              );
            }
          }

          final ruku = isIndoPk ? getRukuData(a.ayahIndex) : null;
          final hasRukuMarker = ruku != null;
          wordsOut.add(
            QuranLineWord(
              text: w,
              ayahIndex: a.ayahIndex,
              wordIndex: wordIdx,
              kind:
                  hasRukuMarker
                      ? QuranWordKind.rukuMarker
                      : QuranWordKind.ayahMarker,
              backgroundColor: hasRukuMarker ? rukuBg : null,
              spaceAfter: true,
            ),
          );
          wordIdx++;
          continue;
        }

        Color? textColor;
        Color? bgColor;
        if (ayahInDb != null) {
          if (ayahInDb.markedWords.contains(wordIdx)) {
            textColor = Colors.red;
            bgColor = markedWordBg;
          } else if (isMutashabihaAyat) {
            textColor = mutColor;
            bgColor = markedWordBg;
          } else {
            bgColor = markedWordBg;
          }
        } else if (isMutashabihaAyat) {
          textColor = mutColor;
        }

        if (isHighlighted) {
          bgColor = highlightBg;
        }

        wordsOut.add(
          QuranLineWord(
            text: w,
            ayahIndex: a.ayahIndex,
            wordIndex: wordIdx,
            kind: QuranWordKind.word,
            textColor: textColor,
            backgroundColor: bgColor,
            spaceAfter: idx != lastNonEmpty,
          ),
        );
        wordIdx++;
      }
    }
    return wordsOut;
  }

  List<TextSpan> _buildReflowLineSpans(
    Line line,
    List<(int ayahIndex, int, int, Ayat?, bool)> ayahData,
    ThemeData themeData,
  ) {
    List<TextSpan> spans = [];
    final isIndoPk = isIndoPak(Settings.instance.mushaf);
    bool darkMode = themeData.brightness == Brightness.dark;

    for (final a in line.lineAyahs) {
      final (_, _, _, Ayat? ayahInDb, bool isMutashabihaAyat) = ayahData
          .firstWhere(
            (data) => data.$1 == a.ayahIndex,
            orElse: () {
              throw "Unexpected unable to find the index for given ayahIdx: ${a.ayahIndex}";
            },
          );

      final words = a.text.split('\u200c');
      int lastWordInLineIndex = words.length - 1;
      while (lastWordInLineIndex >= 0 && words[lastWordInLineIndex].isEmpty) {
        lastWordInLineIndex--;
      }

      int i = a.wordStartInAyahIdx;
      for (int idx = 0; idx <= lastWordInLineIndex; idx++) {
        final w = words[idx];
        if (w.isEmpty) continue;

        int wordIdx = i;
        TextStyle? style;

        if (w.contains("\u06dd")) {
          if (isIndoPk) {
            final kind = isPortion(a.ayahIndex);
            if (kind != PortionKind.none) {
              spans.add(
                TextSpan(
                  text: glyphForPortionKind(kind),
                  style: TextStyle(
                    backgroundColor:
                        (darkMode
                            ? Colors.lightGreen.withAlpha(180)
                            : Colors.lightGreen),
                  ),
                ),
              );
            }
          }

          final ruku = isIndoPk ? getRukuData(a.ayahIndex) : null;
          final hasRukuMarker = ruku != null;
          spans.add(
            TextSpan(
              text: hasRukuMarker ? " $w" : w,
              recognizer:
                  hasRukuMarker
                      ? _addRecognizer(
                        TapGestureRecognizer()
                          ..onTap = () => _onRukuTapped(a.ayahIndex),
                      )
                      : null,
              style: TextStyle(
                inherit: true,
                color: themeData.textTheme.bodyMedium?.color,
                backgroundColor:
                    hasRukuMarker
                        ? (darkMode
                            ? Colors.amber.shade700.withAlpha(125)
                            : Colors.amber.shade100)
                        : null,
              ),
            ),
          );
          i++;
          continue;
        }

        if (ayahInDb != null) {
          if (ayahInDb.markedWords.contains(wordIdx)) {
            style = _markedWordStyle(darkMode);
          } else if (isMutashabihaAyat) {
            style = _markedMutAyahBGStyle(darkMode);
          } else {
            style = _markedAyahBGStyle(darkMode);
          }
        } else if (isMutashabihaAyat) {
          style = _mutStyle(darkMode);
        }

        if (widget.ayahsToHighlight?.contains(a.ayahIndex) ?? false) {
          if (style != null) {
            style = style.merge(_highlightStyle(darkMode));
          } else {
            style = _highlightStyle(darkMode);
          }
        }

        // While reciting: hidden until recited, the current word, or a hint (the word the reciter got stuck on).
        final recStyle = recitationWordStyle(
          Recitation.instance.wordDisplay(a.ayahIndex, wordIdx),
          themeData,
        );
        if (recStyle != null) {
          style = style == null ? recStyle : style.merge(recStyle);
        }

        final tapHandler = _addRecognizer(
          TapAndLongPressGestureRecognizer(
            onTap: () => widget.onAyahTapped(a.ayahIndex, wordIdx, false),
            onLongPress: () => widget.onAyahTapped(a.ayahIndex, wordIdx, true),
          ),
        );

        // word
        spans.add(TextSpan(recognizer: tapHandler, text: w, style: style));
        // space
        spans.add(TextSpan(text: ' ', style: style));

        i++;
      }
    }
    return spans;
  }

  TextStyle _getQuranTextStyle(double fontSize, {double wordSpacing = 1.0}) {
    return TextStyle(
      color: Theme.of(context).textTheme.bodyMedium?.color,
      fontFamily: getQuranFont(),
      fontSize: fontSize,
      letterSpacing: 0,
      wordSpacing: wordSpacing,
    );
  }

  int _getLastLineAyah() {
    for (final line in widget._pageLines.reversed) {
      for (final a in line.lineAyahs) {
        if (a.ayahIndex >= 0) {
          return a.ayahIndex;
        }
      }
    }
    throw "Did not find any ayahs!!";
  }

  Widget _pageTopBorder(double height) {
    final fontSize = Theme.of(context).textTheme.bodySmall?.fontSize;
    return SizedBox(
      height: height,
      child: Row(
        children: [
          const SizedBox(width: 4),
          Text(
            surahDataForIdx(
              surahForAyah(_getLastLineAyah()),
              arabic: true,
            ).name,
            style: TextStyle(
              fontFamily: getQuranFont(),
              letterSpacing: 0,
              fontSize: fontSize,
            ),
          ),
          Expanded(
            child:
                widget.isBookmarked()
                    ? const Icon(
                      Icons.bookmark_added,
                      size: 24,
                      color: Colors.orange,
                    )
                    : Container(),
          ),
          InkWell(
            onTap: widget.onToggleBookmark,
            child: Text(
              (widget.pageNumber + 1).toString(),
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: fontSize),
            ),
          ),
          const Spacer(),
          Text(
            getParaNameForIndex(
              paraForPage(widget.pageIndex, Settings.instance.mushaf),
            ),
            style: TextStyle(
              fontFamily: getQuranFont(),
              letterSpacing: 0,
              fontSize: fontSize,
            ),
          ),
          const SizedBox(width: 4),
        ],
      ),
    );
  }

  List<Widget> _buildSurahHeaddress(int lineIdx, Line line, double rowHeight) {
    List<Widget> widgets = [];
    final style = TextStyle(
      color: Theme.of(context).textTheme.bodyMedium?.color,
      fontFamily: getQuranFont(),
      fontSize: Theme.of(context).textTheme.titleLarge?.fontSize,
      letterSpacing: 0.0,
      wordSpacing: 0,
    );
    final isIndoPk = isIndoPak(Settings.instance.mushaf);
    if (line.lineAyahs.first.ayahIndex == -999) {
      widgets.add(_getBism(style, rowHeight));
    } else {
      bool drawBismillah =
          isIndoPk &&
          lineIdx + 1 < widget._pageLines.length &&
          widget._pageLines[lineIdx + 1].lineAyahs.first.ayahIndex >= 0;
      widgets.add(
        _getSurahHeaddress(
          -(line.lineAyahs.first.ayahIndex + 1),
          style,
          rowHeight,
          includeBismillah: drawBismillah,
        ),
      );
    }
    return widgets;
  }

  List<Widget> _reflowModeText(
    double rowHeight,
    List<(int, int, int, Ayat?, bool)> ayahData,
    ThemeData themeData,
  ) {
    List<Widget> widgets = [];
    List<TextSpan> spans = [];
    for (final (lineIdx, line) in widget._pageLines.indexed) {
      if (line.lineAyahs.first.ayahIndex < 0) {
        if (spans.isNotEmpty) {
          widgets.add(
            Text.rich(
              TextSpan(children: spans),
              textDirection: TextDirection.rtl,
              textAlign: TextAlign.center,
              softWrap: true,
              style: _getQuranTextStyle(Settings.instance.fontSize.toDouble()),
            ),
          );
          spans = [];
        }

        widgets.addAll(_buildSurahHeaddress(lineIdx, line, rowHeight));
        continue;
      }

      spans.addAll(_buildReflowLineSpans(line, ayahData, themeData));
    }
    if (spans.isNotEmpty) {
      widgets.add(
        Text.rich(
          TextSpan(children: spans),
          textDirection: TextDirection.rtl,
          textAlign: TextAlign.center,
          softWrap: true,
          style: _getQuranTextStyle(Settings.instance.fontSize.toDouble()),
        ),
      );
      spans = [];
    }
    return widgets;
  }

  List<Widget> _pageLines(double rowHeight, double textWidth) {
    int lastAyah = -1;
    List<(int, int, int, Ayat?, bool)> ayahData = [];
    final colorMutashabihat = Settings.instance.colorMutashabihat;

    for (final l in widget._pageLines) {
      if (l.lineAyahs.first.ayahIndex < 0) {
        continue; // bismillah
      }
      for (final a in l.lineAyahs) {
        if (lastAyah == a.ayahIndex) {
          continue;
        } else {
          lastAyah = a.ayahIndex;
          final int surahIdx = surahForAyah(a.ayahIndex);
          final int surahAyahIdx = toSurahAyahOffset(surahIdx, a.ayahIndex);
          final Ayat? ayahInDb = widget.getAyatInDB(a.ayahIndex);
          final bool isMutashabihaAyat =
              colorMutashabihat
                  ? widget.isMutashabihaAyat(surahAyahIdx, surahIdx)
                  : false;

          ayahData.add((
            a.ayahIndex,
            surahIdx,
            surahAyahIdx,
            ayahInDb,
            isMutashabihaAyat,
          ));
        }
      }
    }

    final themeData = Theme.of(context);

    if (Settings.instance.reflowMode) {
      return _reflowModeText(rowHeight, ayahData, themeData);
    }

    const divider = Divider(color: Colors.grey, height: 1);
    final baseFontSize = Settings.defaultTextFontSize();
    final zoomFactor = Settings.instance.fixedLayoutFontSize / baseFontSize;
    final defaultTextStyle = _getQuranTextStyle(baseFontSize);

    final mushaf = Settings.instance.mushaf;
    final isIndoPk = isIndoPak(mushaf);
    final int firstTwo = isIndoPk ? 3 : 2;
    final bool isFirstTwoPages = widget.pageNumber < firstTwo;
    final leftRightBorder = BoxDecoration(
      border: Border.symmetric(
        vertical: BorderSide(color: themeData.dividerColor, width: 1),
      ),
    );

    // Pre-build line word lists and measure natural widths (warming the shared
    // word painter cache) to pick one uniform scale across the entire page.
    final builtLines = List<({List<QuranLineWord> words, bool centered})?>.filled(
      widget._pageLines.length,
      null,
      growable: false,
    );
    final justifiedWidths = <double>[];
    final allWidths = <double>[];

    for (final (idx, l) in widget._pageLines.indexed) {
      if (l.lineAyahs.first.ayahIndex < 0) continue;
      final lineWords = _buildLineWords(l, ayahData, themeData, mushaf);
      final centered =
          isFirstTwoPages || isSurahLastLine(widget.pageIndex, idx, mushaf);
      builtLines[idx] = (words: lineWords, centered: centered);
      if (lineWords.isNotEmpty) {
        final w = QuranWordPainterCache.measureNaturalWidth(
          lineWords,
          defaultTextStyle,
        );
        allWidths.add(w);
        if (!centered && lineWords.length >= 4) {
          justifiedWidths.add(w);
        }
      }
    }

    final targetFillWidth = min(textWidth, RenderQuranLine.maxJustifyWidth);
    final visualHeight = RenderQuranLine.visualLineHeight(defaultTextStyle);
    final scaleY = visualHeight > 0 ? (rowHeight / visualHeight) : 1.0;

    final refPool = justifiedWidths.isNotEmpty ? justifiedWidths : allWidths;
    double uniformScale = scaleY;
    if (refPool.isNotEmpty) {
      refPool.sort((a, b) => b.compareTo(a));
      // Use the 2nd-widest line on full pages so one outlier dense line doesn't
      // drag down the entire page, while ~95% of lines render identically.
      final refWidth = refPool.length >= 6 ? refPool[1] : refPool[0];
      if (refWidth > 0) {
        uniformScale = min(scaleY, targetFillWidth / refWidth);
      }
    }
    final pageMaxScale = uniformScale * zoomFactor;

    List<Widget> widgets = [];
    const double innerPadding = 3;

    for (final (idx, l) in widget._pageLines.indexed) {
      if (l.lineAyahs.first.ayahIndex < 0) {
        widgets.addAll(_buildSurahHeaddress(idx, l, rowHeight));
        continue;
      }

      // 15 line uthmani is not separated by divider
      if (isIndoPk) widgets.add(divider);
      // except first line, as its the top border of page
      if (!isIndoPk && idx == 0) widgets.add(divider);

      final built = builtLines[idx]!;
      widgets.add(
        Container(
          height: rowHeight,
          width: double.infinity,
          padding: const EdgeInsets.only(
            left: innerPadding,
            right: innerPadding,
          ),
          decoration: leftRightBorder,
          child: _RecitationQuranLine(
            baseWords: built.words,
            baseStyle: defaultTextStyle,
            lineHeight: rowHeight,
            centered: built.centered,
            allowScaleUp: true,
            maxScale: pageMaxScale,
            onWordTapped: widget.onAyahTapped,
            onRukuTapped: _onRukuTapped,
          ),
        ),
      );
    }
    widgets.add(divider);

    return widgets;
  }

  @override
  Widget build(BuildContext context) {
    // The spans from the previous build are being replaced
    _disposeRecognizers();
    _syncReflowRecitationSub();

    final mushaf = Settings.instance.mushaf;
    final numPageLines = switch (mushaf) {
      Mushaf.Indopak16Line => 16,
      Mushaf.Indopak15Line || Mushaf.Uthmani15Line => 15,
      Mushaf.Indopak13Line => 13,
    };

    const double topBorderHeight = 16.0;
    const double outerPadding = 2;
    const double innerPadding = 3;
    const double borderWidth = 1;

    return LayoutBuilder(
      builder: (context, constraints) {
        final double availWidth =
            constraints.hasBoundedWidth
                ? constraints.maxWidth
                : MediaQuery.sizeOf(context).width;
        final double availHeight =
            constraints.hasBoundedHeight
                ? constraints.maxHeight
                : _availableHeight(context);

        final int dividerCount = isIndoPak(mushaf) ? numPageLines + 1 : 2;
        final double height =
            availHeight - (dividerCount + 2 + topBorderHeight);
        final double rowHeight =
            widget.fixedRowHeight ?? max((height / numPageLines), 10.0);
        final double textWidth = max(
          10.0,
          availWidth - 2 * (outerPadding + innerPadding + borderWidth),
        );

        final children = <Widget>[
          // Top border
          _pageTopBorder(topBorderHeight),
          // Divider
          if (Settings.instance.reflowMode)
            const Divider(color: Colors.grey, height: 1),
          // The actual page text
          ..._pageLines(rowHeight, textWidth),
        ];

        return Padding(
          padding: const EdgeInsets.only(
            left: outerPadding,
            right: outerPadding,
          ),
          child:
              widget.embeddedInScrollView
                  ? Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: children,
                  )
                  : ListView(
                    physics: const ClampingScrollPhysics(),
                    children: children,
                  ),
        );
      },
    );
  }
}

/// Wraps a single fixed-layout [QuranLine] and subscribes ONLY to recitation
/// updates touching this line's `(ayah, word)` range.
///
/// Advancing one word during recitation rebuilds only the 1–2 affected lines
/// (zero [PageWidget] rebuilds, zero off-screen page work, zero relayouts).
class _RecitationQuranLine extends StatefulWidget {
  final List<QuranLineWord> baseWords;
  final TextStyle baseStyle;
  final double lineHeight;
  final bool centered;
  final bool allowScaleUp;
  final double? maxScale;
  final void Function(int ayahIndex, int wordIndex, bool longPress)?
  onWordTapped;
  final void Function(int ayahIndex)? onRukuTapped;

  const _RecitationQuranLine({
    required this.baseWords,
    required this.baseStyle,
    required this.lineHeight,
    required this.centered,
    required this.allowScaleUp,
    this.maxScale,
    this.onWordTapped,
    this.onRukuTapped,
  });

  @override
  State<_RecitationQuranLine> createState() => _RecitationQuranLineState();
}

class _RecitationQuranLineState extends State<_RecitationQuranLine> {
  RecitationRangeSubscription? _sub;
  int _minKey = -1;
  int _maxKey = -1;

  @override
  void initState() {
    super.initState();
    _syncSubscription();
  }

  @override
  void didUpdateWidget(covariant _RecitationQuranLine oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncSubscription();
  }

  @override
  void dispose() {
    if (_sub != null) {
      Recitation.instance.removeRangeListener(_sub!);
      _sub = null;
    }
    super.dispose();
  }

  void _syncSubscription() {
    int? lo;
    int? hi;
    for (final w in widget.baseWords) {
      if (w.kind != QuranWordKind.word) continue;
      for (final k in Recitation.tilawaKeys(w.ayahIndex, w.wordIndex)) {
        lo = lo == null ? k : min(lo, k);
        hi = hi == null ? k : max(hi, k);
      }
    }
    if (lo == null || hi == null) {
      if (_sub != null) {
        Recitation.instance.removeRangeListener(_sub!);
        _sub = null;
        _minKey = -1;
        _maxKey = -1;
      }
      return;
    }
    if (_sub != null && _minKey == lo && _maxKey == hi) return;
    if (_sub != null) {
      Recitation.instance.removeRangeListener(_sub!);
    }
    _minKey = lo;
    _maxKey = hi;
    _sub = Recitation.instance.addRangeListener(lo, hi, _onRecitationChanged);
  }

  void _onRecitationChanged() {
    if (mounted) setState(() {});
  }

  List<QuranLineWord> _effectiveWords(BuildContext context) {
    final rec = Recitation.instance;
    if (!rec.active) return widget.baseWords;

    final theme = Theme.of(context);
    final dark = theme.brightness == Brightness.dark;
    final currentBg = theme.colorScheme.primaryContainer;
    final currentFg = theme.colorScheme.onPrimaryContainer;
    final hintBg = dark ? Colors.red.withAlpha(80) : Colors.red.shade100;

    return List<QuranLineWord>.generate(widget.baseWords.length, (i) {
      final w = widget.baseWords[i];
      if (w.kind != QuranWordKind.word) return w;
      final d = rec.wordDisplay(w.ayahIndex, w.wordIndex);
      return switch (d) {
        WordDisplay.normal => w,
        WordDisplay.current => QuranLineWord(
          text: w.text,
          ayahIndex: w.ayahIndex,
          wordIndex: w.wordIndex,
          kind: w.kind,
          textColor: currentFg,
          backgroundColor: currentBg,
          spaceBefore: w.spaceBefore,
          spaceAfter: w.spaceAfter,
        ),
        WordDisplay.hinted => QuranLineWord(
          text: w.text,
          ayahIndex: w.ayahIndex,
          wordIndex: w.wordIndex,
          kind: w.kind,
          textColor: Colors.red,
          backgroundColor: hintBg,
          spaceBefore: w.spaceBefore,
          spaceAfter: w.spaceAfter,
        ),
        WordDisplay.hidden => QuranLineWord(
          text: w.text,
          ayahIndex: w.ayahIndex,
          wordIndex: w.wordIndex,
          kind: w.kind,
          textColor: Colors.transparent,
          backgroundColor: null,
          spaceBefore: w.spaceBefore,
          spaceAfter: w.spaceAfter,
        ),
      };
    }, growable: false);
  }

  @override
  Widget build(BuildContext context) {
    return QuranLine(
      words: _effectiveWords(context),
      baseStyle: widget.baseStyle,
      lineHeight: widget.lineHeight,
      centered: widget.centered,
      allowScaleUp: widget.allowScaleUp,
      maxScale: widget.maxScale,
      onWordTapped: widget.onWordTapped,
      onRukuTapped: widget.onRukuTapped,
    );
  }
}
