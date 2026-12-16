// SPDX-License-Identifier: AGPL-3.0-or-later
// Fictional offline fixtures: the share sheet's network and HD step.
import 'package:chatloom/config/setting_keys.dart';
import 'package:chatloom/personal/bridge_health.dart';
import 'package:chatloom/personal/bridge_health_monitor.dart';
import 'package:chatloom/personal/ui/forward_sheet.dart';
import 'package:chatloom/ui/notion/notion.dart';
import 'package:chatloom/ui/notion/notion_theme.dart';
import 'package:chatloom/widgets/matrix.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';
import 'package:personal_core/personal_core.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'conversation_test_support.dart';

class _Monitor extends BridgeHealthMonitor {
  final Set<String> signedOut;
  _Monitor(super.client, this.signedOut)
    : super(watchLifecycle: false, bridges: () => const []);

  @override
  BridgeHealth? problemFor(Room room) {
    final network = bridgeNetworkOfRoom(room);
    if (!signedOut.contains(network)) return null;
    return BridgeHealth(
      network: network!,
      state: BridgeHealthState.loggedOut,
      title: 'Fictional',
      reason: '',
      signature: 'fixture',
    );
  }
}

Widget _host(Client client, Widget child) => Provider<MatrixState>.value(
  value: ConversationMatrix(client, AppSettings.store),
  child: MaterialApp(
    theme: NotionTheme.build(Brightness.dark),
    home: Scaffold(body: child),
  ),
);

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
  });

  testWidgets('a merged chat stays one row; only deliverable networks', (
    tester,
  ) async {
    final client = ConversationClient();
    final personal = ConversationPersonal(client);
    final whatsapp = ConversationRoom(client, '!wa:example.invalid');
    final messenger = ConversationRoom(
      client,
      '!fb:example.invalid',
      network: 'facebookgo',
    );
    final telegram = ConversationRoom(
      client,
      '!tg:example.invalid',
      network: 'telegram',
    );
    final group = PersonGroup(
      id: 'fictional-person',
      name: 'Anna',
      members: [
        personal.ref(whatsapp),
        personal.ref(messenger),
        personal.ref(telegram),
      ],
      defaultRoomId: messenger.id,
    );
    personal.values['person:${group.id}'] = group.toJson().cast();
    BridgeHealthMonitor.debugOverride(client, _Monitor(client, {'messenger'}));

    Object? result;
    await tester.pumpWidget(
      _host(
        client,
        Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              result = await showNotionSheet<Object>(
                context: context,
                builder: (_) => ForwardSheet(
                  personal: personal,
                  multiple: false,
                  chooseRoute: true,
                  offerHd: true,
                  actionLabel: 'Next',
                  unavailableReason: (room) =>
                      forwardUnavailableReason(room, const []),
                ),
              );
            },
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    final rows = find.byWidgetPredicate(
      (w) => w.key == const ValueKey('person:fictional-person'),
    );
    expect(rows, findsOneWidget);
    await tester.tap(rows);
    await tester.pumpAndSettle();

    expect(find.text('Send via'), findsOneWidget);
    expect(find.text('Messenger is signed out'), findsOneWidget);
    // The signed-out default is not preselected.
    final messengerRow = tester.widget<NotionChoiceRow>(
      find.byKey(ValueKey(('share-network', messenger.id))),
    );
    expect(messengerRow.onTap, isNull);
    expect(messengerRow.selected, isFalse);

    await tester.tap(find.byKey(ValueKey(('share-network', telegram.id))));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('share-hd')));
    await tester.pump();
    expect(find.textContaining('Best quality Telegram keeps'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('share-next')));
    await tester.pumpAndSettle();

    expect(result, isA<ShareSelection>());
    final selection = result! as ShareSelection;
    expect(selection.room, telegram);
    expect(selection.hd, isTrue);
    expect(selection.target.group?.id, group.id);
  });

  testWidgets('an ordinary chat: only the HD toggle, off by default', (
    tester,
  ) async {
    final client = ConversationClient();
    final personal = ConversationPersonal(client);
    final room = ConversationRoom(client, '!one:example.invalid');
    BridgeHealthMonitor.debugOverride(client, _Monitor(client, const {}));
    late Future<Object?> pending;
    await tester.pumpWidget(
      _host(
        client,
        Builder(
          builder: (context) => TextButton(
            onPressed: () => pending = showNotionSheet<Object>(
              context: context,
              builder: (_) => ForwardSheet(
                personal: personal,
                multiple: false,
                chooseRoute: true,
                offerHd: true,
                actionLabel: 'Next',
              ),
            ),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Fictional conversation'));
    await tester.pumpAndSettle();
    expect(find.text('Send via'), findsNothing);
    expect(find.byKey(const ValueKey('share-hd')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('share-next')));
    await tester.pumpAndSettle();
    final selection = await pending as ShareSelection;
    expect(selection.room, room);
    expect(selection.hd, isFalse);
  });

  testWidgets('documents only and one network: no extra step', (tester) async {
    final client = ConversationClient();
    final personal = ConversationPersonal(client);
    final room = ConversationRoom(client, '!one:example.invalid');
    BridgeHealthMonitor.debugOverride(client, _Monitor(client, const {}));
    late Future<Object?> pending;
    await tester.pumpWidget(
      _host(
        client,
        Builder(
          builder: (context) => TextButton(
            onPressed: () => pending = showNotionSheet<Object>(
              context: context,
              builder: (_) => ForwardSheet(
                personal: personal,
                multiple: false,
                chooseRoute: true,
              ),
            ),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Fictional conversation'));
    await tester.pumpAndSettle();
    final selection = await pending as ShareSelection;
    expect(selection.room, room);
  });
}
