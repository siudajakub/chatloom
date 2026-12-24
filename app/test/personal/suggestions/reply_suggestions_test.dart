// SPDX-License-Identifier: AGPL-3.0-or-later
// The reply suggestions above the composer. Offline fixtures: no worker, and
// nothing can be sent from here.
import 'dart:async';

import 'package:chatloom/pages/chat/conversation_source.dart';
import 'package:chatloom/pages/chat/reply_suggestions.dart';
import 'package:chatloom/personal/personal_client.dart';
import 'package:chatloom/personal/privacy.dart';
import 'package:chatloom/personal/suggestions/suggestion_service.dart';
import 'package:chatloom/ui/notion/notion_theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';
import 'package:personal_core/personal_core.dart';

import '../../notion/conversation_test_support.dart';
import 'suggestion_test_support.dart';

class _Host implements ConversationComposerHost {
  _Host(this.room);

  @override
  Room room;
  @override
  final FocusNode inputFocus = FocusNode();
  @override
  final TextEditingController sendController = TextEditingController();
  @override
  Event? replyEvent;
  @override
  Event? editEvent;
  @override
  bool composerEnabled = true;
  final changes = <String>[];
  int sends = 0;

  @override
  String? get activeThreadId => null;
  @override
  void onInputBarChanged(String text) => changes.add(text);
  @override
  Future<void> send() async => sends++;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late ConversationClient client;
  late ConversationRoom room;
  late ConversationPersonal personal;
  late FakeSuggestions service;
  late _Host host;
  late ReplySuggestionController controller;

  setUp(() {
    PersonalPrivacy.surfaceUnlocked = true;
    client = ConversationClient();
    personal = ConversationPersonal(client);
    PersonalClient.debugUse(client, personal);
    room = ConversationRoom(client, '!chat:example.invalid');
    service = FakeSuggestions(client);
    SuggestionService.debugUse(client, service);
    host = _Host(room);
    controller = ReplySuggestionController(host);
  });
  tearDown(() {
    controller.dispose();
    host.inputFocus.dispose();
    host.sendController.dispose();
    personal.dispose();
    PersonalPrivacy.surfaceUnlocked = true;
  });

  Future<void> mount(WidgetTester tester, {bool reduced = false}) =>
      tester.pumpWidget(
        MaterialApp(
          theme: NotionTheme.build(Brightness.dark),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(disableAnimations: reduced),
            child: child!,
          ),
          home: Scaffold(
            body: Column(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                ReplySuggestionStrip(controller: controller),
                TextField(
                  controller: host.sendController,
                  focusNode: host.inputFocus,
                ),
              ],
            ),
          ),
        ),
      );

  testWidgets('three suggestions; a tap fills the field and sends nothing', (
    tester,
  ) async {
    await mount(tester);
    expect(find.text('Suggested replies'), findsNothing);
    controller.start();
    await tester.pumpAndSettle();
    for (final text in service.texts) {
      expect(find.text(text), findsOneWidget);
    }
    await tester.tap(find.text('Not today'));
    await tester.pumpAndSettle();
    expect(host.sendController.text, 'Not today');
    expect(
      host.sendController.selection,
      const TextSelection.collapsed(offset: 9),
    );
    expect(host.changes, ['Not today']);
    expect(host.inputFocus.hasFocus, isTrue);
    expect(host.sends, 0);
    expect(find.text('Suggested replies'), findsNothing);
  });

  testWidgets('the wait is announced and refresh asks for other ones', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await mount(tester, reduced: true);
    service.gate = Completer<void>();
    controller.start();
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.bySemanticsLabel('Getting suggestions'), findsOneWidget);
    // A second tap in the menu does not pay twice.
    controller.start();
    expect(service.asks, hasLength(1));
    service.gate!.complete();
    service.gate = null;
    await tester.pumpAndSettle();
    service.texts = ['Maybe', 'Tomorrow'];
    await tester.tap(find.byTooltip('Other suggestions'));
    await tester.pumpAndSettle();
    expect(service.asks.last.avoid, ['Sure', 'Not today', 'Later?']);
    expect(find.text('Tomorrow'), findsOneWidget);
    expect(find.text('Sure'), findsNothing);
    await tester.tap(find.byTooltip('Close suggestions'));
    await tester.pumpAndSettle();
    expect(find.text('Tomorrow'), findsNothing);
    semantics.dispose();
  });

  testWidgets('an error is one short line with another try', (tester) async {
    await mount(tester);
    service.failure = const SuggestionException(SuggestionErrors.dailyBudget);
    controller.start();
    await tester.pumpAndSettle();
    expect(
      find.text(suggestionErrorText(SuggestionErrors.dailyBudget)),
      findsOneWidget,
    );
    service.failure = null;
    await tester.tap(find.byTooltip('Try again'));
    await tester.pumpAndSettle();
    expect(find.text('Sure'), findsOneWidget);
  });

  testWidgets('long suggestions scroll on a small screen with large text', (
    tester,
  ) async {
    tester.view
      ..physicalSize = const Size(320, 640)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    service.texts = [for (var i = 0; i < 3; i++) '$i ${'word ' * 70}'.trim()];
    await mount(tester);
    controller.start();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  group('closes', () {
    Future<void> open() async {
      controller.start();
      await pumpEventQueue();
      expect(controller.state, ReplySuggestionState.ready);
    }

    test('when the user types, and never writes over it', () async {
      await open();
      host.sendController.text = 'My own words';
      expect(controller.state, ReplySuggestionState.closed);
      controller.use('Sure');
      expect(host.sendController.text, 'My own words');
    });

    test('when a new message arrives, not for a reaction', () async {
      await open();
      client.onTimelineEvent.add(
        Event(
          room: room,
          eventId: r'$reaction',
          type: EventTypes.Reaction,
          senderId: '@anna:example.invalid',
          originServerTs: DateTime.utc(2026),
          content: {
            'm.relates_to': {
              'rel_type': 'm.annotation',
              'event_id': r'$one',
              'key': '👍',
            },
          },
        ),
      );
      await pumpEventQueue();
      expect(controller.state, ReplySuggestionState.ready);
      client.onTimelineEvent.add(room.message(r'$new', 'And another thing'));
      await pumpEventQueue();
      expect(controller.state, ReplySuggestionState.closed);
    });

    test('with the chat, the reply, sending or an app lock', () async {
      final other = ConversationRoom(client, '!other:example.invalid');
      final message = room.message(r'$one', 'Hi');
      for (final change in <void Function()>[
        () => host.room = other,
        () => host.replyEvent = message,
        () => host.composerEnabled = false,
        () => PersonalPrivacy.surfaceUnlocked = false,
      ]) {
        host
          ..room = room
          ..replyEvent = null
          ..composerEnabled = true;
        PersonalPrivacy.surfaceUnlocked = true;
        controller.hostChanged(host);
        await open();
        change();
        controller.hostChanged(host);
        expect(controller.state, ReplySuggestionState.closed);
      }
    });

    test('and drops an answer that comes later', () async {
      service.gate = Completer<void>();
      controller.start();
      controller.close();
      expect(service.cancelled, 1);
      service.gate!.complete();
      await pumpEventQueue();
      expect(controller.state, ReplySuggestionState.closed);
    });
  });

  test('asks about the message the user is replying to', () async {
    host.replyEvent = room.message(r'$one', 'Eight or nine?');
    controller.start();
    await pumpEventQueue();
    expect(service.asks.single.replyTo?.eventId, r'$one');
    expect(service.asks.single.target.id, room.id);
  });

  test('is offered only where it may and can be used', () {
    bool offered() => ReplySuggestionController.offered(host);
    expect(offered(), isTrue);
    host.sendController.text = 'Hi';
    expect(offered(), isFalse);
    host.sendController.clear();
    host.editEvent = room.message(r'$one', 'Hi', outgoing: true);
    expect(offered(), isFalse);
    host.editEvent = null;
    service.ready = false;
    expect(offered(), isFalse);
    service.ready = true;
    personal.values[suggestionPolicyEntity] = SuggestionPolicy(
      chatsOff: {room.id},
    ).toJson();
    expect(offered(), isFalse);
    controller.start();
    expect(service.asks, isEmpty);
    personal.values.remove(suggestionPolicyEntity);
    room.state(beeperDisappearingTimerKey, {
      'type': 'after_read',
      'timer': 60000,
    });
    expect(offered(), isFalse);
  });
}
