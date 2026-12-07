// ignore_for_file: avoid_print
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:quran_memorization_helper/pages/main_page.dart';
import 'package:quran_memorization_helper/quran_data/pages.dart';
import 'package:quran_memorization_helper/main.dart';
import 'package:quran_memorization_helper/models/settings.dart';

import 'temp_path_provider.dart';

void main() {
  late TempPathProvider tempPath;

  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    tempPath = TempPathProvider.install('ui_test_');
    // Stub WakelockPlus pigeon channel so enable()/disable() during widget
    // init/dispose don't throw PlatformException after a fast test completes.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMessageHandler(
          'dev.flutter.pigeon.wakelock_plus_platform_interface.WakelockPlusApi.toggle',
          (_) async => const StandardMessageCodec().encodeMessage(<Object?>[]),
        );
  });

  tearDownAll(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMessageHandler(
          'dev.flutter.pigeon.wakelock_plus_platform_interface.WakelockPlusApi.toggle',
          null,
        );
    tempPath.dispose();
  });

  testWidgets('Ui_Unit_Test', (tester) async {
    await tester.runAsync(() async {
      await tester.binding.setSurfaceSize(Size(600, 800));

      await tester.pumpWidget(const MyApp());

      final mainPageFinder = find.byType(MainPage);
      expect(mainPageFinder, findsOneWidget);

      expect(find.byType(AppBar), findsOneWidget);
      expect(find.byIcon(Icons.arrow_back), findsOneWidget);
      expect(find.byIcon(Icons.arrow_forward), findsOneWidget);

      final state = tester.state<MainPageState>(mainPageFinder);
      print("Start await");
      await state.initialLoadFuture;
      print("End await");

      expect(state.model.bookmarks, isEmpty);
      expect(state.model.ayahs, isEmpty);
      expect(Settings.instance.mushaf, equals(Mushaf.Indopak16Line));

      await tester.pumpAndSettle();

      expect(Settings.instance.temporaryState.dualPage, equals(false));

      final pageViewFinder = find.byType(PageView);
      expect(pageViewFinder, findsOneWidget);
      final pageView = tester.widget<PageView>(pageViewFinder);
      expect(pageView.controller, isNotNull);
      expect(pageView.controller!.page!.floor(), equals(0));

      const double speed = 8800;
      const double distance = 200;

      // swipe page
      print("Swipe forward 2 pages");
      await tester.fling(pageViewFinder, Offset((distance), 0), speed);
      await tester.pumpAndSettle();
      expect(pageView.controller!.page!.floor(), equals(1));

      await tester.fling(pageViewFinder, Offset((distance), 0), speed);
      await tester.pumpAndSettle();
      expect(pageView.controller!.page!.floor(), equals(2));

      print("Swipe back now");

      // swipe back
      print("swipe back to page 0");
      await tester.fling(pageViewFinder, Offset(-(distance), 0), speed);
      await tester.pumpAndSettle();
      expect(pageView.controller!.page!.floor(), equals(1));

      await tester.fling(pageViewFinder, Offset(-(distance), 0), speed);
      await tester.pumpAndSettle();
      expect(pageView.controller!.page!.floor(), equals(0));

      print("swipe back, go to last page");
      await tester.fling(pageViewFinder, Offset(-(distance), 0), speed);
      await tester.pumpAndSettle();
      expect(pageView.controller!.page!.floor(), equals(547));

      print("swipe forward again, go to page 0");
      await tester.fling(pageViewFinder, Offset((distance), 0), speed);
      await tester.pumpAndSettle();
      expect(pageView.controller!.page!.floor(), equals(0));

      print("Swipe forward 2 pages, test taping");
      await tester.fling(pageViewFinder, Offset((distance), 0), speed);
      await tester.pumpAndSettle();
      await tester.fling(pageViewFinder, Offset((distance), 0), speed);
      await tester.pumpAndSettle();
      expect(pageView.controller!.page!.floor(), equals(2));

      // tap once, should have a mistake
      Offset offset = Offset(200, 200);
      for (int i = 200; i < 500; i++) {
        offset = Offset(i.toDouble(), i.toDouble());
        await tester.tapAt(offset);
        if (state.model.ayahs.isNotEmpty) {
          print("Match at $i");
          break;
        }
      }
      expect(state.model.ayahs, isNotEmpty);

      // tap once more, mistake is removed
      await tester.tapAt(offset);
      expect(state.model.ayahs, isEmpty);

      expect(find.byType(PopupMenuButton<String>), findsOneWidget);
      await tester.tap(find.byType(PopupMenuButton<String>));
      await tester.pumpAndSettle();
      expect(find.byType(PopupMenuItem<String>), findsAtLeast(6));

      final lastPage = pageCount(Mushaf.Indopak16Line) - 1;
      for (final p in [0, 1, lastPage ~/ 2, lastPage - 1, lastPage]) {
        pageView.controller!.jumpToPage(p);
        await tester.pump();
        expect(pageView.controller!.page!.floor(), p);
      }

      await tester.binding.setSurfaceSize(Size(800, 500));
      await tester.pumpAndSettle();
      expect(Settings.instance.temporaryState.dualPage, equals(true));
      state.model.timer?.cancel();

      print("Ui_Unit_Test Ok");
    });
  });

  testWidgets('Scroll through all pages', (tester) async {
    await tester.runAsync(() async {
      await tester.binding.setSurfaceSize(Size(600, 800));

      await tester.pumpWidget(const MyApp());
      final state = tester.state<MainPageState>(find.byType(MainPage));
      await state.initialLoadFuture;
      await tester.pumpAndSettle();

      final pageView = tester.widget<PageView>(find.byType(PageView));
      for (int i = 0; i < pageCount(Mushaf.Indopak16Line); ++i) {
        pageView.controller!.jumpToPage(i);
        await tester.pump();
        expect(pageView.controller!.page!.floor(), i);
      }
      state.model.timer?.cancel();
    });
  }, tags: 'slow');
}
