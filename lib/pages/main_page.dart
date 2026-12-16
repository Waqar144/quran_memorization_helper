import 'package:flutter/material.dart';
import 'package:quran_memorization_helper/models/appbar.dart';
import 'package:quran_memorization_helper/models/ayat.dart';
import 'package:quran_memorization_helper/models/routing.dart';
import 'package:quran_memorization_helper/models/settings.dart';
import 'package:quran_memorization_helper/pages/page_constants.dart';
import 'package:quran_memorization_helper/quran_data/ayat.dart';
import 'package:quran_memorization_helper/quran_data/pages.dart';
import 'package:quran_memorization_helper/quran_data/para_bounds.dart';
import 'package:quran_memorization_helper/quran_data/quran_text.dart';
import 'package:quran_memorization_helper/quran_data/surahs.dart';
import 'package:quran_memorization_helper/tilawa/follower.dart';
import 'package:quran_memorization_helper/tilawa/recitation.dart';
import 'package:quran_memorization_helper/widgets/go_to_surah_ayah_list_view.dart';
import 'package:quran_memorization_helper/widgets/my_orientation_build.dart';
import 'package:quran_memorization_helper/widgets/read_quran.dart';
import 'package:quran_memorization_helper/widgets/recitation_review_sheet.dart';
import 'package:quran_memorization_helper/widgets/search_dialog.dart';
import 'package:quran_memorization_helper/widgets/surah_list_view.dart';
import 'package:quran_memorization_helper/widgets/para_list_view.dart';
import 'package:quran_memorization_helper/utils/utils.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;

class MainPage extends StatefulWidget {
  const MainPage({super.key});

  @override
  State<MainPage> createState() => MainPageState();
}

@visibleForTesting
class MainPageState extends State<MainPage>
    with WidgetsBindingObserver, TickerProviderStateMixin {
  final ParaAyatModel _paraModel = ParaAyatModel();
  final ScrollController _scrollController = ScrollController();
  late final TabController _drawerTabController;
  late final AppBarModel _appBarModel;
  PageController _pageController = PageController(initialPage: 0);
  Mushaf _currentFontStyle = Mushaf.Indopak16Line;
  late final Future<void> _initialLoadFuture;
  WordPos? _lastRecitedPos;
  String? _shownRecitationError;
  bool _reviewSheetOpen = false;

  ParaAyatModel get model => _paraModel;
  Future<void> get initialLoadFuture => _initialLoadFuture;

  @override
  void initState() {
    _drawerTabController = TabController(length: 3, vsync: this);
    _initialLoadFuture = _load();

    _currentFontStyle = Settings.instance.mushaf;
    QuranText.instance.loadData(_currentFontStyle);

    Settings.instance.addListener(_onSettingsChanged);
    Recitation.instance.currentWordListenable.addListener(
      _onRecitationWordChanged,
    );
    Recitation.instance.errorListenable.addListener(_onRecitationError);
    Recitation.instance.pendingReviewListenable.addListener(
      _onPendingReviewChanged,
    );

    WidgetsBinding.instance.addObserver(this);
    super.initState();
  }

  @override
  void dispose() {
    _paraModel.dispose();
    WidgetsBinding.instance.removeObserver(this);
    Settings.instance.removeListener(_onSettingsChanged);
    Recitation.instance.currentWordListenable.removeListener(
      _onRecitationWordChanged,
    );
    Recitation.instance.errorListenable.removeListener(_onRecitationError);
    Recitation.instance.pendingReviewListenable.removeListener(
      _onPendingReviewChanged,
    );
    Recitation.instance.stop(emitReview: false);
    _scrollController.dispose();
    _drawerTabController.dispose();
    _pageController.dispose();
    super.dispose();
  }

  void _onSettingsChanged() {
    if (_currentFontStyle != Settings.instance.mushaf) {
      setState(() {
        _currentFontStyle = Settings.instance.mushaf;
        QuranText.instance.loadData(_currentFontStyle);
      });
    }
  }

  /// Shows why recitation stopped, if it reported an error.
  void _onRecitationError() {
    final err = Recitation.instance.error;
    if (err != null && err != _shownRecitationError && mounted) {
      _shownRecitationError = err;
      showSnackBarMessage(context, error: true, "Recitation stopped: $err");
    }
  }

  void _onPendingReviewChanged() {
    _maybeShowPendingReview();
  }

  Future<void> _maybeShowPendingReview() async {
    if (!mounted || _reviewSheetOpen) return;
    if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.paused) {
      return;
    }
    final summary = Recitation.instance.consumePendingReview();
    if (summary == null || summary.isEmpty) return;

    _reviewSheetOpen = true;
    try {
      final selected = await showRecitationReviewSheet(
        context,
        summary: summary,
        paraModel: _paraModel,
      );
      if (!mounted || selected == null || selected.isEmpty) return;
      final wordCount = selected.fold<int>(
        0,
        (sum, a) => sum + a.markedWords.length,
      );
      _paraModel.merge(selected);
      showSnackBarMessage(
        context,
        "Added $wordCount ${wordCount == 1 ? 'word' : 'words'} to marked ayahs",
      );
    } finally {
      _reviewSheetOpen = false;
    }
  }

  /// Turns the page as the reciter moves on to a new page.
  void _onRecitationWordChanged() {
    final rec = Recitation.instance;
    if (!rec.active) {
      _lastRecitedPos = null;
      return;
    }
    final pos = rec.currentWordListenable.value;
    if (pos == null || pos == _lastRecitedPos) return;
    _lastRecitedPos = pos;
    final page = pageForWord(pos.ayah, pos.basmala ? 0 : pos.word);
    final current = Settings.instance.currentReadingPage;
    if (mapToDualModePage(page) != mapToDualModePage(current)) {
      _goToPage(page, animate: true);
    }
  }

  Future<void> _onMicPressed() async {
    final rec = Recitation.instance;
    if (rec.active) {
      await rec.stop();
      return;
    }
    try {
      final range = pageAyahRange(
        Settings.instance.currentReadingPage,
        Settings.instance.mushaf,
        dualPage: Settings.instance.temporaryState.dualPage,
      );
      await rec.startMic(hintAyah: range?.$1 ?? 0, hintEndAyah: range?.$2);
    } catch (e) {
      if (mounted) showSnackBarMessage(context, error: true, "Error: $e");
    }
  }

  Future<void> _load() async {
    final (ok, error) = await _paraModel.readJsonDB();
    if (ok) {
      int jumpToPage = Settings.instance.currentReadingPage;
      try {
        // The PageView is only built after loading, so the initial
        // controller was never attached
        _pageController.dispose();
        _pageController = PageController(initialPage: jumpToPage);
        _appBarModel = AppBarModel(_paraModel, _goToPage);
      } catch (e) {
        showSnackBarMessage(context, error: true, "Error: $e");
      }
    } else {
      if (mounted) showSnackBarMessage(context, error: true, "Error: $error");
    }
  }

  void _saveScrollPosition(int page) {
    page = Settings.instance.temporaryState.dualPage ? page * 2 : page;

    Settings.instance.saveScrollPositionDelayed(page);
  }

  void _resetVerticalScrollToZero() {
    _scrollController.jumpTo(0.0);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) async {
    if (state == AppLifecycleState.paused) {
      // The microphone isn't available in the background.
      Recitation.instance.stop();
      if (!_pageController.hasClients) return;

      int page = _pageController.page?.floor() ?? 0;
      page = Settings.instance.temporaryState.dualPage ? page * 2 : page;

      await Settings.instance.saveScrollPosition(page);
    } else if (state == AppLifecycleState.resumed) {
      _maybeShowPendingReview();
    }
  }

  void _openQuizParaSelectionPage() async {
    final quizCreationArgs =
        await Navigator.of(context).pushNamed(quizSelectionPage)
            as QuizCreationArgs?;
    if (!mounted) return;
    if (quizCreationArgs == null) return;
    if (quizCreationArgs.selectedParas.isEmpty) return;
    final ayahsToAdd =
        await Navigator.of(
              context,
            ).pushNamed(quizPage, arguments: quizCreationArgs)
            as List<Ayat>?;
    if (!mounted) return;
    if (ayahsToAdd == null || ayahsToAdd.isEmpty) return;
    _paraModel.merge(ayahsToAdd);
  }

  void _openSettings() async {
    await Navigator.pushNamed(
      context,
      settingsPageRoute,
      arguments: _paraModel,
    );
  }

  void _openMutashabihat() {
    Navigator.pushNamed(context, mutashabihatPage, arguments: _paraModel);
  }

  void _openMarkedAyahsPage() async {
    final mushaf = Settings.instance.mushaf;
    final para = paraForPage(_pageController.page!.toInt(), mushaf) + 1;
    int? page =
        await Navigator.pushNamed(
              context,
              markedAyahsPage,
              arguments: {'model': _paraModel, 'para': para},
            )
            as int?;
    if (page != null) {
      _goToPage(page, animate: false);
    }
  }

  void _openBookmarksPage() async {
    final res =
        await Navigator.pushNamed(context, bookmarksPage, arguments: _paraModel)
            as int?;
    if (res != null) {
      _goToPage(res, animate: false);
    }
  }

  void _openVoiceSearchPage() async {
    final page =
        await Navigator.pushNamed(
              context,
              voiceSearchPage,
              arguments: VoiceSearchPageArgs(model: _paraModel),
            )
            as int?;
    if (page != null && mounted) {
      _goToPage(page, animate: false);
    }
  }

  void _openSearchPage() async {
    final SearchDialogResult? result = await showDialog(
      context: context,
      builder: (context) => const SearchDialog(),
    );

    if (result != null && mounted) {
      if (result.voiceSearch) {
        _openVoiceSearchPage();
        return;
      }
      final String term = result.term;
      if (term.isEmpty) {
        return;
      }
      final bool wholeWord = result.wholeWord;

      Navigator.pushNamed(
        context,
        openSearchPage,
        arguments: QuranSearchPageArgs(
          searchTerm: term,
          model: _paraModel,
          wholeWord: wholeWord,
        ),
      );
    }
  }

  Widget buildThreeDotMenu() {
    final Map<String, VoidCallback> actions = {
      'Search': _openSearchPage,
      if (Recitation.isSupported) 'Voice Search': _openVoiceSearchPage,
      'Take Quiz': _openQuizParaSelectionPage,
      'Show Marked Ayahs': _openMarkedAyahsPage,
      'Bookmarks': _openBookmarksPage,
      'Mutashabihat': _openMutashabihat,
      'Settings': _openSettings,
    };
    return PopupMenuButton<String>(
      popUpAnimationStyle: AnimationStyle(
        duration: const Duration(milliseconds: 150),
      ),
      onSelected: (String value) {
        final VoidCallback? actionCallback = actions[value];
        if (actionCallback == null) throw "Unknown action: $value";
        actionCallback();
      },
      icon: const Icon(Icons.more_vert),
      itemBuilder: (BuildContext context) {
        return actions.keys.map((String choice) {
          return PopupMenuItem<String>(
            height:
                Settings.instance.temporaryState.dualPage
                    ? 40
                    : kMinInteractiveDimension,
            value: choice,
            child: Text(choice),
          );
        }).toList();
      },
    );
  }

  void _onSurahTapped(int surahIndex) {
    if (surahIndex >= 0 && surahIndex < 114) {
      final mushaf = Settings.instance.mushaf;
      int jumpToPage = surahStartPage(surahIndex, mushaf);
      _goToPage(jumpToPage, animate: false);
    }
  }

  Future<void> _goToPage(int page, {required bool animate}) async {
    // int x = page;
    page = mapToDualModePage(page);
    // print("mapped to : $x => $page");
    try {
      if (animate) {
        await _pageController.animateToPage(
          page,
          duration: const Duration(milliseconds: 130),
          curve: Curves.easeInOut,
        );
      } else {
        _pageController.jumpToPage(page);
      }
    } catch (e) {
      if (!mounted) return;
      showSnackBarMessage(context, error: true, "Error: $e");
    }
  }

  Widget _buildTOC() {
    final int currentPage = (_pageController.page?.floor() ?? 0);
    final int currentParaIdx = paraForPage(
      currentPage,
      Settings.instance.mushaf,
    );
    return Column(
      children: [
        SizedBox(
          height: 48,
          child: TabBar(
            controller: _drawerTabController,
            tabs: [
              Tab(text: paraText()),
              Tab(text: "Surah"),
              Tab(text: "Ayah"),
            ],
          ),
        ),
        Expanded(
          child: TabBarView(
            controller: _drawerTabController,
            children: [
              ParaListView(
                model: _paraModel,
                currentParaIdx: currentParaIdx,
                onParaTapped: (int idx) {
                  final mushaf = Settings.instance.mushaf;
                  _goToPage(paraStartPage(idx, mushaf), animate: false);
                  Navigator.of(context).pop();
                },
              ),
              SurahListView(
                currentPage: _pageController.page?.floor() ?? 0,
                onSurahTapped: (int idx) {
                  _onSurahTapped(idx);
                  Navigator.of(context).pop();
                },
              ),
              GotoSurahAyahListView(
                currentPage: _pageController.page?.floor() ?? 0,
                onGoToAyah: (int ayahIdx) {
                  int page = getPageForAyah(ayahIdx, Settings.instance.mushaf);
                  _goToPage(page, animate: false);
                  Navigator.of(context).pop();
                },
              ),
            ],
          ),
        ),
      ],
    );
  }

  Map<ShortcutActivator, VoidCallback> _shortcutBindings() {
    return <ShortcutActivator, VoidCallback>{
      const SingleActivator(LogicalKeyboardKey.arrowLeft):
          () => _appBarModel.nextPage,
      const SingleActivator(LogicalKeyboardKey.arrowRight):
          () => _appBarModel.previousPage,
      const SingleActivator(LogicalKeyboardKey.pageDown):
          () => _appBarModel.nextPage,
      const SingleActivator(LogicalKeyboardKey.pageUp):
          () => _appBarModel.previousPage,
      const SingleActivator(LogicalKeyboardKey.home):
          () => _goToPage(0, animate: false),
      const SingleActivator(LogicalKeyboardKey.end): () {
        _appBarModel.nextPara(_pageController.page?.round() ?? 0);
        _appBarModel.previousPage(_pageController.page?.round());
      },
      const SingleActivator(LogicalKeyboardKey.arrowLeft, control: true):
          () => _appBarModel.nextPara,
      const SingleActivator(LogicalKeyboardKey.arrowRight, control: true):
          () => _appBarModel.previousPara,
      const SingleActivator(LogicalKeyboardKey.arrowLeft, shift: true): () {
        final mushaf = Settings.instance.mushaf;
        int currentPage = _pageController.page?.round() ?? 0;
        int currentSurah = surahForPage(currentPage, mushaf);
        _onSurahTapped(currentSurah == 113 ? 0 : currentSurah + 1);
      },
      const SingleActivator(LogicalKeyboardKey.arrowRight, shift: true): () {
        final mushaf = Settings.instance.mushaf;
        int currentPage = _pageController.page?.round() ?? 0;
        int currentSurah = surahForPage(currentPage, mushaf);
        _onSurahTapped(currentSurah == 0 ? 113 : currentSurah - 1);
      },
    };
  }

  Widget _recitationButton() {
    return ValueListenableBuilder<RecitationStatus>(
      valueListenable: Recitation.instance.statusListenable,
      builder: (context, status, _) {
        final active =
            status == RecitationStatus.searching ||
            status == RecitationStatus.following;
        final busy = status == RecitationStatus.loading;
        return IconButton(
          tooltip: switch (status) {
            RecitationStatus.searching => "Listening… (tap to stop)",
            RecitationStatus.following => "Following (tap to stop)",
            _ => "Recite",
          },
          onPressed: busy ? null : _onMicPressed,
          icon:
              busy
                  ? const SizedBox.square(
                    dimension: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                  : Icon(
                    active ? Icons.stop : Icons.mic_none,
                    color: active ? Colors.red : null,
                  ),
        );
      },
    );
  }

  Widget _hideWordsButton() {
    return ValueListenableBuilder<bool>(
      valueListenable: Recitation.instance.hideWordsListenable,
      builder: (context, hideWords, _) {
        return IconButton(
          tooltip: hideWords ? "Show all words" : "Hide words not recited yet",
          onPressed: () => Recitation.instance.hideWords = !hideWords,
          icon: Icon(hideWords ? Icons.visibility_off : Icons.visibility),
        );
      },
    );
  }

  List<Widget> _appBarActions() {
    return [
      if (Recitation.isSupported) _recitationButton(),
      IconButton(
        tooltip: "Index",
        icon: const Icon(Icons.toc),
        onPressed: () async {
          return await showModalBottomSheet(
            context: context,
            scrollControlDisabledMaxHeightRatio:
                Settings.instance.temporaryState.dualPage ? 0.8 : 0.6,
            builder: (context) {
              return SizedBox(
                width: MediaQuery.sizeOf(context).width - 32.0,
                child: Padding(
                  padding: const EdgeInsets.only(top: 8.0, bottom: 8.0),
                  child: _buildTOC(),
                ),
              );
            },
          );
        },
      ),
      TapRegion(
        onTapUpOutside: (_) => _appBarModel.arrowButtonTapUp(),
        onTapUpInside: (_) => _appBarModel.arrowButtonTapUp(),
        child: IconButton(
          tooltip: "Next page",
          icon: const Icon(Icons.arrow_back),
          onPressed: () => _appBarModel.nextPage(_pageController.page?.round()),
          onLongPress: () {
            int page = _pageController.page?.round() ?? 0;
            _appBarModel.longPressFwdBackButton(page, true);
          },
        ),
      ),
      TapRegion(
        onTapUpOutside: (_) => _appBarModel.arrowButtonTapUp(),
        onTapUpInside: (_) => _appBarModel.arrowButtonTapUp(),
        child: IconButton(
          tooltip: "Previous page",
          icon: const Icon(Icons.arrow_forward),
          onPressed:
              () => _appBarModel.previousPage(_pageController.page?.round()),
          onLongPress: () {
            int page = _pageController.page?.round() ?? 0;
            _appBarModel.longPressFwdBackButton(page, false);
          },
        ),
      ),
      IconButton(
        tooltip: "Add Bookmark",
        icon: const Icon(Icons.bookmark),
        onPressed:
            () =>
                _appBarModel.toggleBookmark(_pageController.page?.round() ?? 0),
      ),
      IconButton(
        onPressed: () => _appBarModel.changeTheme(context),
        icon: Icon(
          Theme.of(context).brightness == Brightness.light
              ? Icons.mode_night
              : Icons.light_mode,
        ),
        tooltip:
            Theme.of(context).brightness == Brightness.light
                ? "Switch to night mode"
                : "Switch to light mode",
      ),
      buildThreeDotMenu(),
    ];
  }

  void _onHintPressed() {
    final pos = Recitation.instance.revealNextHint();
    if (pos == null) return;
    final page = pageForWord(pos.ayah, pos.word);
    final current = Settings.instance.currentReadingPage;
    if (mapToDualModePage(page) != mapToDualModePage(current)) {
      _goToPage(page, animate: true);
    }
  }

  Widget _hintButton(RecitationStatus status) {
    final canHint = status == RecitationStatus.following;
    return IconButton(
      tooltip: "Show next word",
      onPressed: canHint ? _onHintPressed : null,
      icon: const Icon(Icons.lightbulb_outline),
    );
  }

  Widget _recitationTimer({bool compact = false}) {
    return ValueListenableBuilder<Duration>(
      valueListenable: Recitation.instance.elapsedListenable,
      builder: (context, elapsed, _) {
        final text = Text(
          formatRecitationDuration(elapsed),
          style: Theme.of(context).textTheme.labelLarge?.copyWith(
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        );
        if (compact) {
          return Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: FittedBox(fit: BoxFit.scaleDown, child: text),
          );
        }
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: text,
        );
      },
    );
  }

  Widget _activeRecitationBar(RecitationStatus status) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        _recitationTimer(),
        IconButton(
          tooltip: "Stop reciting",
          onPressed: _onMicPressed,
          icon: const Icon(Icons.stop, color: Colors.red),
        ),
        _hideWordsButton(),
        _hintButton(status),
      ],
    );
  }

  BottomAppBar _bottomAppBar() {
    return BottomAppBar(
      padding: EdgeInsets.zero,
      height: kToolbarHeight,
      child: ValueListenableBuilder<RecitationStatus>(
        valueListenable: Recitation.instance.statusListenable,
        builder: (context, status, _) {
          final active =
              status == RecitationStatus.searching ||
              status == RecitationStatus.following;
          if (active) {
            return _activeRecitationBar(status);
          }
          return AppBar(actions: _appBarActions());
        },
      ),
    );
  }

  void reinitPageController() {
    _pageController.dispose();

    int page = Settings.instance.currentReadingPage;
    if (Settings.instance.temporaryState.dualPage) {
      page = mapToDualModePage(Settings.instance.currentReadingPage);
    }

    _pageController = PageController(initialPage: page);
  }

  @override
  void didUpdateWidget(covariant MainPage oldWidget) {
    if (_pageController.initialPage != Settings.instance.currentReadingPage) {
      // This is called right before build(), e.g., when hot reloading or when the
      // widget is rebuilt because settings changed. Update the initialPage of the
      // widget so that we dont end up jumping somewhere else
      // print("didUpdateWidget: ${Settings.instance.currentReadingPage}");
      reinitPageController();
    }
    super.didUpdateWidget(oldWidget);
  }

  @override
  Widget build(BuildContext context) {
    return MyOrientationBuilder(
      builder: (context, orientation) {
        // Update state
        final oldWasDualPage = Settings.instance.temporaryState.dualPage;
        Settings.instance.temporaryState.dualPage =
            orientation == Orientation.landscape;

        if (oldWasDualPage != Settings.instance.temporaryState.dualPage) {
          reinitPageController();
        }

        final bgColor =
            Theme.of(context).brightness == Brightness.dark
                ? Colors.black
                : null;

        if (Settings.instance.temporaryState.dualPage) {
          return Scaffold(
            backgroundColor: bgColor,
            body: SafeArea(
              child: Row(
                children: [
                  Expanded(child: buildQuranWidget(Orientation.landscape)),
                  _buildVerticalAppBar(),
                ],
              ),
            ),
          );
        }

        // Single page mode
        return Scaffold(
          backgroundColor: bgColor,
          body: SafeArea(child: buildQuranWidget(Orientation.portrait)),
          bottomNavigationBar: _bottomAppBar(),
        );
      },
    );
  }

  Widget buildQuranWidget(Orientation orientation) {
    return FutureBuilder<void>(
      future: _initialLoadFuture,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return Center(child: const CircularProgressIndicator());
        }
        return CallbackShortcuts(
          bindings: _shortcutBindings(),
          child: Focus(
            autofocus: true,
            child: ReadQuranWidget(
              _paraModel,
              pageController: _pageController,
              verticalScrollResetFn: _resetVerticalScrollToZero,
              pageChangedCallback: _saveScrollPosition,
              orientation: Orientation.landscape,
            ),
          ),
        );
      },
    );
  }

  Widget _buildVerticalAppBar() {
    return Container(
      width: kToolbarHeight,
      color: Theme.of(context).colorScheme.surface,
      child: ValueListenableBuilder<RecitationStatus>(
        valueListenable: Recitation.instance.statusListenable,
        builder: (context, status, _) {
          final active =
              status == RecitationStatus.searching ||
              status == RecitationStatus.following;
          if (active) {
            return Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                _hintButton(status),
                _hideWordsButton(),
                IconButton(
                  tooltip: "Stop reciting",
                  onPressed: _onMicPressed,
                  icon: const Icon(Icons.stop, color: Colors.red),
                ),
                const SizedBox(height: 4),
                _recitationTimer(compact: true),
              ],
            );
          }
          return Column(children: [..._appBarActions().reversed]);
        },
      ),
    );
  }
}
