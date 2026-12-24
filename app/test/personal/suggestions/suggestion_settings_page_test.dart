// SPDX-License-Identifier: AGPL-3.0-or-later
// Settings › Reply suggestions. Offline fixtures only.
import 'package:chatloom/config/setting_keys.dart';
import 'package:chatloom/personal/personal_client.dart';
import 'package:chatloom/personal/suggestions/suggestion_settings_page.dart';
import 'package:chatloom/personal/ui/notion_settings_body.dart';
import 'package:chatloom/ui/notion/notion.dart';
import 'package:chatloom/ui/notion/notion_theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:personal_core/personal_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../wear/watch_test_support.dart';
import 'suggestion_test_support.dart';

void main() {
  late SuggestionPersonal personal;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
  });

  Future<void> mount(WidgetTester tester) async {
    tester.view
      ..physicalSize = const Size(390, 2400)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final client = SuggestionClient();
    personal = SuggestionPersonal(client, MemoryStore());
    PersonalClient.debugUse(client, personal);
    addTearDown(personal.dispose);
    personal.workerReadiness = heartbeat();
    WatchRoom(client, '!anna:example.invalid', network: 'facebookgo');
    await tester.pumpWidget(
      MaterialApp(
        theme: NotionTheme.build(Brightness.dark),
        home: SuggestionSettingsPage(personal: personal),
      ),
    );
    await tester.pumpAndSettle();
  }

  SuggestionPolicy saved() => SuggestionPolicy.fromValue(personal.puts.last.$2);
  NotionButton button(WidgetTester tester, String label) =>
      tester.widget(find.widgetWithText(NotionButton, label));
  final field = find.descendant(
    of: find.byKey(const ValueKey('suggestions-style')),
    matching: find.byType(TextField),
  );

  testWidgets('says what leaves the device and that nothing is sent by '
      'itself', (tester) async {
    await mount(tester);
    expect(find.textContaining('up to 60 recent messages'), findsOneWidget);
    expect(find.textContaining('OpenRouter'), findsOneWidget);
    expect(find.textContaining('never sent by itself'), findsOneWidget);
    expect(find.text('Not set up on your server'), findsNothing);
    personal.workerReadiness = heartbeat(suggestions: 'not_configured');
    personal.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.text('Not set up on your server'), findsOneWidget);
  });

  testWidgets('the switch and a network are saved for every device', (
    tester,
  ) async {
    await mount(tester);
    await tester.tap(
      find.byKey(const ValueKey('suggestions-network-messenger')),
    );
    await tester.pumpAndSettle();
    expect(personal.puts.last.$1, suggestionPolicyEntity);
    // Under the bridge's own name and the common one.
    expect(saved().networksOff, {'facebookgo', 'messenger'});
    await tester.tap(
      find.byKey(const ValueKey('suggestions-network-messenger')),
    );
    await tester.pumpAndSettle();
    expect(saved().networksOff, isEmpty);
    await tester.tap(find.byKey(const ValueKey('suggestions-enabled')));
    await tester.pumpAndSettle();
    expect(saved().enabled, isFalse);
    expect(
      tester
          .widget<NotionSettingsToggle>(
            find.byKey(const ValueKey('suggestions-network-messenger')),
          )
          .onChanged,
      isNull,
    );
  });

  testWidgets('the instruction starts from the default and goes back to it', (
    tester,
  ) async {
    await mount(tester);
    expect(
      tester.widget<TextField>(field).controller!.text,
      defaultSuggestionStyle,
    );
    expect(button(tester, 'Save').onPressed, isNull);
    expect(button(tester, 'Reset to default').onPressed, isNull);
    await tester.enterText(field, '  Only questions ');
    await tester.pumpAndSettle();
    // Something else arriving does not touch an unsaved text.
    personal.notifyListeners();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(saved().style, 'Only questions');
    expect(button(tester, 'Save').onPressed, isNull);
    await tester.tap(find.text('Reset to default'));
    await tester.pumpAndSettle();
    expect(personal.puts, hasLength(1));
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    // The default is not stored as the user's own.
    expect(saved().style, isEmpty);
  });

  testWidgets('a too long instruction cannot be saved', (tester) async {
    await mount(tester);
    await tester.enterText(field, 'x' * (SuggestionLimits.maxStyleChars + 1));
    await tester.pumpAndSettle();
    expect(button(tester, 'Save').onPressed, isNull);
    expect(find.textContaining('Too long'), findsOneWidget);
  });

  testWidgets('settings of a newer app are not overwritten', (tester) async {
    await mount(tester);
    personal.values[suggestionPolicyEntity] = {'version': 2, 'enabled': true};
    personal.notifyListeners();
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<NotionSettingsToggle>(
            find.byKey(const ValueKey('suggestions-enabled')),
          )
          .onChanged,
      isNull,
    );
  });
}
