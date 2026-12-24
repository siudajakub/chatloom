// SPDX-License-Identifier: AGPL-3.0-or-later
// "Remind me" and "Delete for everyone…" in the message menu of an ordinary
// chat. Fictional offline fixtures only.
import 'package:chatloom/config/setting_keys.dart';
import 'package:chatloom/l10n/l10n.dart';
import 'package:chatloom/pages/chat/chat.dart';
import 'package:chatloom/pages/chat/chat_message_actions.dart';
import 'package:chatloom/personal/capabilities.dart';
import 'package:chatloom/personal/personal_client.dart';
import 'package:chatloom/personal/privacy.dart';
import 'package:chatloom/personal/ui/reminders_page.dart';
import 'package:chatloom/ui/notion/notion_theme.dart';
import 'package:chatloom/widgets/matrix.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';
import 'package:matrix/src/models/timeline_chunk.dart';
import 'package:personal_core/personal_core.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../notion/conversation_test_support.dart';

/// Records the commands instead of sending them.
class _Private extends ConversationPersonal {
  _Private(super.client);
  final commands = <(String, Map<String, dynamic>)>[];
  bool fail = false;

  @override
  Future<PersonalOperation> command(
    String kind,
    String entityId,
    Map<String, dynamic> payload, {
    int? baseRevision,
    Map<String, dynamic>? optimisticJob,
  }) async {
    if (fail) throw StateError('Offline fixture');
    commands.add((kind, payload));
    return PersonalOperation(
      opId: 'fixture-op',
      kind: kind,
      entityId: entityId,
      payload: payload,
      createdAt: DateTime.utc(2026),
    );
  }
}

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
  });

  late ConversationClient client;
  late ConversationRoom room;
  late _Private personal;

  setUp(() {
    PersonalPrivacy.surfaceUnlocked = true;
    client = ConversationClient();
    room = ConversationRoom(client, '!reminder:example.invalid')
      ..state(bridgeFeaturesEventType, {
        'reply': 2,
        'edit': 2,
        'delete': 2,
      }, key: 'fixture');
    personal = _Private(client);
    PersonalClient.debugUse(client, personal);
  });
  tearDown(() => personal.dispose());

  Future<void> mount(WidgetTester tester, Widget home) async {
    // Tall enough for the whole reminder sheet.
    tester.view.physicalSize = const Size(420, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final state = ConversationMatrix(
      client,
      await SharedPreferences.getInstance(),
    );
    await tester.pumpWidget(
      Provider<MatrixState>.value(
        value: state,
        child: MaterialApp(
          theme: NotionTheme.build(Brightness.dark),
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          home: home,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  }

  testWidgets('the reminder points at the chosen message, not the latest', (
    tester,
  ) async {
    final older = room.message(r'$older', 'Fictional question', minute: 1);
    room.message(r'$latest', 'Fictional latest message', minute: 9);
    await mount(
      tester,
      Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => requestMessageReminder(
              context,
              personal,
              older,
              isCurrent: () => true,
            ),
            child: const Text('Remind'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Remind'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save reminder'));
    await tester.pumpAndSettle();
    final (kind, payload) = personal.commands.single;
    expect(kind, 'reminder.create');
    expect(payload['anchorEventId'], r'$older');
    expect(find.textContaining('Reminder set'), findsOneWidget);

    personal.fail = true;
    await tester.tap(find.text('Remind'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save reminder'));
    await tester.pumpAndSettle();
    expect(personal.commands, hasLength(1));
    expect(
      find.textContaining('The reminder could not be saved'),
      findsOneWidget,
    );
    await close(tester);
  });

  testWidgets('a coming time the message names is offered first', (
    tester,
  ) async {
    final event = Event(
      room: room,
      eventId: r'$named',
      type: EventTypes.Message,
      senderId: '@anna:example.invalid',
      originServerTs: DateTime.now(),
      content: {'msgtype': MessageTypes.Text, 'body': 'Dam znać za 3 dni o 15'},
    );
    final timeline = Timeline(
      room: room,
      chunk: TimelineChunk(events: [event]),
    );
    addTearDown(timeline.cancelSubscriptions);
    await mount(
      tester,
      Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => requestMessageReminder(
              context,
              personal,
              event,
              timeline: timeline,
              isCurrent: () => true,
            ),
            child: const Text('Remind'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Remind'));
    await tester.pumpAndSettle();
    expect(find.textContaining('from message'), findsOneWidget);
    await close(tester);
  });

  testWidgets('labels: sent messages delete for everyone, failed ones only '
      'here', (tester) async {
    final sent = room.message(r'$sent', 'Fictional sent', outgoing: true);
    final failed = room.message(
      'fixture-transaction',
      'Fictional failed',
      outgoing: true,
      minute: 41,
      status: EventStatus.error,
    );
    await mount(tester, ChatPage(roomId: room.id));
    final controller = tester.state<ChatController>(
      find.byType(ChatPageWithRoom),
    );
    final context = tester.element(find.byType(ChatPageWithRoom));
    List<String> labels(Event event) => [
      for (final action in chatMessageActions(controller, context, event))
        action.label,
    ];
    final delete = L10n.of(context).delete;

    final forSent = labels(sent);
    expect(forSent, contains(deleteForEveryoneLabel));
    expect(forSent, contains('Remove for you'));
    expect(forSent, contains('Remind me'));
    expect(forSent, isNot(contains(delete)));

    final forFailed = labels(failed);
    expect(forFailed, contains(delete));
    expect(forFailed, isNot(contains(deleteForEveryoneLabel)));
    expect(forFailed, isNot(contains('Remind me')));
    await close(tester);
  });
}
