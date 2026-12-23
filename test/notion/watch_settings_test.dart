// SPDX-License-Identifier: AGPL-3.0-or-later
// Settings › Watch: switch, watches, the app lock's effect and the quick
// replies editor, with golden references (fictional data).
import 'package:chatloom/config/setting_keys.dart';
import 'package:chatloom/personal/ui/notion_settings_page.dart';
import 'package:chatloom/personal/ui/watch_settings_page.dart';
import 'package:chatloom/personal/wear/watch_settings.dart';
import 'package:chatloom/personal/wear/watch_transport.dart';
import 'package:chatloom/ui/notion/notion_theme.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _boundary = Key('golden');
const _watches = [
  WatchNode(id: 'one', name: 'Fictional Watch', nearby: true),
  WatchNode(id: 'two', name: 'Spare Watch'),
];

Future<void> _pump(
  WidgetTester tester, {
  List<WatchNode>? watches = _watches,
  bool locked = false,
  Brightness brightness = Brightness.dark,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(390, 1040);
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    RepaintBoundary(
      key: _boundary,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        locale: const Locale('en'),
        theme: NotionTheme.build(brightness),
        home: WatchSettingsPage(
          watches: () async => watches,
          appLockSet: () async => locked,
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  expect(tester.takeException(), isNull);
}

void main() {
  setUpAll(() async {
    final loader = FontLoader('Roboto');
    for (final name in ['Regular', 'Medium', 'Bold']) {
      loader.addFont(rootBundle.load('assets/notion/fonts/Roboto-$name.ttf'));
    }
    await loader.load();
    final icons = FontLoader('MaterialIcons');
    icons.addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'));
    await icons.load();
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
    await AppSettings.store.clear();
    await KnownWatches.remember('one', secure: true);
  });

  testWidgets('with an app lock it says which watch shows chats', (
    tester,
  ) async {
    await _pump(tester, locked: true);
    expect(find.text('Your app lock also protects the watch'), findsOneWidget);
    expect(find.textContaining('Shows your chats'), findsOneWidget);
    expect(find.textContaining('Chats stay hidden'), findsOneWidget);
    await expectLater(
      find.byKey(_boundary),
      matchesGoldenFile('goldens/screens/watch-settings-390.png'),
    );
  });

  testWidgets('light theme, no lock, no watch', (tester) async {
    await _pump(tester, watches: const [], brightness: Brightness.light);
    expect(find.text('Your app lock also protects the watch'), findsNothing);
    expect(find.text('No watch with ChatLoom'), findsOneWidget);
    await expectLater(
      find.byKey(_boundary),
      matchesGoldenFile('goldens/screens/watch-settings-light-390.png'),
    );
  });

  testWidgets('quick replies are added, edited, removed and restored', (
    tester,
  ) async {
    await _pump(tester);
    await tester.tap(find.byKey(const ValueKey('quick-reply-add')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText), 'See you soon');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(WatchSettings.quickReplies.last, 'See you soon');

    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText), 'Okay');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(WatchSettings.quickReplies.first, 'Okay');

    await tester.tap(find.byTooltip('Remove “Yes”'));
    await tester.pumpAndSettle();
    expect(WatchSettings.quickReplies, isNot(contains('Yes')));

    await tester.ensureVisible(find.byKey(const ValueKey('quick-reply-reset')));
    await tester.tap(find.byKey(const ValueKey('quick-reply-reset')));
    await tester.pumpAndSettle();
    expect(WatchSettings.quickReplies, WatchSettings.defaultQuickReplies);
  });

  testWidgets('the switch turns the watch off', (tester) async {
    await _pump(tester);
    await tester.tap(find.text('ChatLoom on the watch'));
    await tester.pumpAndSettle();
    expect(WatchSettings.enabled, isFalse);
  });

  testWidgets('the settings index offers it only where a watch can be '
      'reached', (tester) async {
    for (final available in [false, true]) {
      await tester.pumpWidget(
        MaterialApp(
          theme: NotionTheme.build(Brightness.dark),
          home: NotionSettingsPage(
            data: NotionSettingsData(
              name: 'Fictional account',
              avatar: const SizedBox(),
              watchAvailable: available,
            ),
            actions: const NotionSettingsActions(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Watch'), available ? findsOneWidget : findsNothing);
    }
  });
}
