// SPDX-License-Identifier: AGPL-3.0-or-later
// Reminder suggestions: rules, memory, Undo and the chip in ordinary and
// merged chats. Fictional offline fixtures only.
import 'dart:async';

import 'package:chatloom/config/setting_keys.dart';
import 'package:chatloom/l10n/l10n.dart';
import 'package:chatloom/pages/chat/chat.dart';
import 'package:chatloom/personal/merged_chat_page.dart';
import 'package:chatloom/personal/personal_client.dart';
import 'package:chatloom/personal/reminder_list.dart';
import 'package:chatloom/personal/reminder_suggestion.dart';
import 'package:chatloom/personal/reminder_undo.dart';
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

/// Midday: "in 3 days" is refused after midnight, and the test must not
/// depend on when it runs.
final _now = DateTime(2026, 12, 22, 12);

/// Private sync with a worker that answers only when the test says so.
class _Personal extends ConversationPersonal {
  _Personal(super.client, {Map<String, Map<String, dynamic>>? records})
    : records = records ?? {};

  /// The encrypted local records; shared by two instances for a restart.
  final Map<String, Map<String, dynamic>> records;
  final sent = <PersonalOperation>[];
  final Map<String, PersonalOperation> _pending = {};
  final Map<String, Map<String, dynamic>> _reminders = {};
  final Map<String, TranscriptionJob> notes = {};

  @override
  bool get ready => true;
  @override
  Map<String, PersonalOperation> get pending => _pending;
  @override
  Map<String, Map<String, dynamic>> get reminders => _reminders;
  @override
  Map<String, TranscriptionJob> get transcripts => notes;
  @override
  Future<Map<String, dynamic>?> readLocalRecord(String key) async =>
      records[key];
  @override
  Future<void> writeLocalRecord(String key, Map<String, dynamic> value) async =>
      records[key] = value;
  @override
  Future<void> deleteLocalRecord(String key) async => records.remove(key);

  @override
  Future<PersonalOperation> command(
    String kind,
    String entityId,
    Map<String, dynamic> payload, {
    int? baseRevision,
    Map<String, dynamic>? optimisticJob,
  }) async {
    if (_pending.values.any((op) => op.entityId == entityId)) {
      throw StateError(
        'Wait for the job acknowledgement before another action',
      );
    }
    final op = PersonalOperation(
      opId: 'op-${sent.length}',
      kind: kind,
      entityId: entityId,
      baseRevision: baseRevision ?? 0,
      createdAt: DateTime.now(),
      payload: payload,
    );
    sent.add(op);
    _pending[op.opId] = op;
    notifyListeners();
    return op;
  }

  /// The worker's answer to every waiting command, by its own rules.
  void acknowledge() {
    for (final op in _pending.values.toList()) {
      final job = _reminders[op.entityId];
      final revision = job?['revision'] as int? ?? 0;
      if (op.baseRevision == revision) {
        _reminders[op.entityId] = {
          ...?job,
          if (op.kind == 'reminder.create') ...op.payload,
          'state': op.kind == 'reminder.create' ? 'queued' : 'cancelled',
          'revision': revision + 1,
        };
      }
      _pending.remove(op.opId);
    }
    notifyListeners();
  }
}

class _Client extends ConversationClient {
  final groups = <String>{};
  @override
  Map<String, List<String>> get directChats => {
    '@anna:example.invalid': [
      for (final room in rooms)
        if (!groups.contains(room.id)) room.id,
    ],
  };
}

Event _message(
  ConversationRoom room,
  String id,
  String text, {
  bool outgoing = false,
  Duration age = const Duration(minutes: 5),
  Map<String, dynamic>? extra,
}) {
  final event = Event(
    room: room,
    eventId: id,
    type: EventTypes.Message,
    senderId: outgoing ? room.client.userID! : '@anna:example.invalid',
    originServerTs: _now.subtract(age),
    status: EventStatus.synced,
    content: {'msgtype': MessageTypes.Text, 'body': text, ...?extra},
  );
  room.sourceEvents.insert(0, event);
  return event;
}

Future<void> _mount(WidgetTester tester, Widget child, Client client) async {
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
        home: child,
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _close(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(seconds: 10));
}

final _chip = find.byKey(const Key('reminder_suggestion'));
final _hide = find.byKey(const Key('reminder_suggestion_hide'));

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
  });
  setUp(() async {
    ReminderSuggestions.debugClock = () => _now;
    addTearDown(() => ReminderSuggestions.debugClock = null);
    await AppSettings.store.remove(AppSettings.suggestReminders.key);
    await AppSettings.store.remove(AppSettings.suggestRemindersSince.key);
  });

  group('rules', () {
    // Tuesday 22 December 2026, 10:00 local.
    final now = DateTime(2026, 12, 22, 10);
    DateTime? suggest(
      String text, {
      bool own = false,
      bool direct = true,
      bool addressed = false,
      DateTime? sentAt,
    }) => suggestReminder(
      readMessageDate(text, sentAt: sentAt ?? now),
      sentAt: sentAt ?? now,
      own: own,
      isDirect: direct,
      addressed: () => addressed,
      now: now,
    );

    test('an own promise, a request to you, a direct appointment', () {
      expect(suggest('Wyślę to jutro', own: true), DateTime(2026, 12, 23, 9));
      expect(suggest('Call me on Friday'), DateTime(2026, 12, 25, 9));
      expect(
        suggest('Dentysta w piątek o 15'),
        DateTime(2026, 12, 25, 14),
        reason: 'an hour before',
      );
    });

    test('nobody else’s plans', () {
      expect(suggest('Wyślę to jutro'), isNull);
      expect(suggest('Call me on Friday', own: true), isNull);
      expect(suggest('Do zobaczenia jutro'), isNull);
      expect(suggest('Sklep czynny do 21:00'), isNull);
    });

    test('in a group only own promises and requests addressed to you', () {
      expect(suggest('Dentysta w piątek o 15', direct: false), isNull);
      expect(suggest('Call me on Friday', direct: false), isNull);
      expect(
        suggest('Call me on Friday', direct: false, addressed: true),
        DateTime(2026, 12, 25, 9),
      );
      expect(
        suggest('Wyślę to jutro', own: true, direct: false),
        DateTime(2026, 12, 23, 9),
      );
    });

    test('not for messages older than 48 hours', () {
      expect(
        suggest('Call me on Friday', sentAt: DateTime(2026, 12, 20, 11)),
        DateTime(2026, 12, 25, 9),
      );
      expect(
        suggest('Call me on Friday', sentAt: DateTime(2026, 12, 20, 9)),
        isNull,
      );
    });

    test('a reminder close by or for the same message is enough', () {
      ReminderList list(Duration later, {String? anchor}) => ReminderList(
        upcoming: [
          ReminderEntry(
            id: 'one',
            conversation: const {'roomId': '!a:example.invalid'},
            dueAt: now.add(later),
            untilReply: false,
            anchorEventId: anchor,
            status: ReminderStatus.scheduled,
          ),
        ],
      );
      bool set(ReminderList reminders, {bool Function(String)? undone}) =>
          reminderAlreadySet(
            reminders,
            eventId: r'$event',
            roomIds: {'!a:example.invalid'},
            at: now,
            undone: undone,
          );
      expect(set(list(const Duration(hours: 11))), isTrue);
      expect(set(list(const Duration(hours: 13))), isFalse);
      expect(set(list(const Duration(days: 9), anchor: r'$event')), isTrue);
      expect(
        set(list(const Duration(hours: 1)), undone: (id) => id == 'one'),
        isFalse,
      );
    });
  });

  group('messages', () {
    late _Client client;
    late ConversationRoom room;
    late _Personal personal;
    setUp(() {
      client = _Client();
      room = ConversationRoom(client, '!chat:example.invalid');
      personal = _Personal(client);
      PersonalClient.debugUse(client, personal);
    });
    tearDown(() => personal.dispose());

    bool readable(Event event) =>
        reminderSuggestionText(
          event,
          ConversationTimeline(
            room: room,
            chunk: TimelineChunk(events: room.sourceEvents),
          ),
          personal,
        ) !=
        null;

    test('texts, but no forwards, deletions or service notices', () {
      expect(readable(_message(room, r'$1', 'Call me on Friday')), isTrue);
      expect(
        readable(
          _message(
            room,
            r'$2',
            'Forwarded message from Fictional channel\n> Call me on Friday',
          ),
        ),
        isFalse,
      );
      expect(
        readable(
          _message(
            room,
            r'$3',
            'Call me on Friday',
            extra: {'msgtype': MessageTypes.Notice},
          ),
        ),
        isFalse,
      );
      final deleted = _message(room, r'$4', 'Call me on Friday')
        ..setRedactionEvent(
          Event(
            room: room,
            eventId: r'$redaction',
            type: EventTypes.Redaction,
            senderId: '@anna:example.invalid',
            originServerTs: _now,
            content: {'redacts': r'$4'},
          ),
        );
      expect(readable(deleted), isFalse);
    });

    test('nothing in a chat with disappearing messages', () {
      final event = _message(room, r'$1', 'Call me on Friday');
      room.state(beeperDisappearingTimerKey, {
        'type': 'after_send',
        'timer': 86400000,
      });
      expect(readable(event), isFalse);
    });

    test('a short finished transcript, not a long one', () {
      final event = _message(
        room,
        r'$voice',
        'voice.ogg',
        extra: {
          'msgtype': MessageTypes.Audio,
          'url': 'mxc://example.invalid/voice',
        },
      );
      expect(readable(event), isFalse);
      final id = personal.transcriptId(event);
      void transcript(String text, {JobState state = JobState.done}) =>
          personal.notes[id] = TranscriptionJob(
            id: id,
            source: personal.source(event),
            state: state,
            text: text,
          );
      transcript('Zadzwoń jutro o 15');
      expect(readable(event), isTrue);
      transcript('Zadzwoń jutro o 15', state: JobState.processing);
      expect(readable(event), isFalse);
      transcript('Zadzwoń jutro o 15 ${'i tak dalej ' * 14}');
      expect(readable(event), isFalse);
    });
  });

  group('memory', () {
    final now = DateTime(2026, 12, 22, 10);
    late _Client client;
    late _Personal personal;
    setUp(() {
      client = _Client();
      personal = _Personal(client);
    });
    tearDown(() => personal.dispose());

    test('three hidden suggestions in a row pause the chat for 30 days', () {
      final memory = ReminderSuggestionMemory(personal);
      memory
        ..dismiss(r'$1', ['!a'], now)
        ..dismiss(r'$2', ['!a'], now)
        ..accepted(['!a'])
        ..dismiss(r'$3', ['!a'], now)
        ..dismiss(r'$4', ['!a'], now);
      expect(memory.allowedIn(['!a'], now), isTrue);
      memory.dismiss(r'$5', ['!a'], now);
      expect(memory.allowedIn(['!a'], now), isFalse);
      expect(memory.allowedIn(['!b'], now), isTrue);
      expect(
        memory.allowedIn(['!a'], now.add(const Duration(days: 31))),
        isTrue,
      );
    });

    test('survives a restart and stays bounded', () async {
      final memory = ReminderSuggestionMemory(personal);
      for (var i = 0; i < 600; i++) {
        memory.dismiss('\$$i', ['!room-$i'], now);
      }
      memory.turnOff(['!off'], now);
      await memory.saved;
      final record = personal.records[ReminderSuggestionMemory.recordKey]!;
      expect(record['dismissed'], hasLength(500));
      expect((record['streaks'] as Map).length, lessThanOrEqualTo(200));

      final again = ReminderSuggestionMemory(personal);
      expect(again.loaded, isFalse);
      await again.load();
      expect(again.isDismissed(r'$599'), isTrue);
      expect(again.isDismissed(r'$0'), isFalse);
      expect(again.allowedIn(['!off'], now), isFalse);
      again.turnOn(['!off']);
      expect(again.allowedIn(['!off'], now), isTrue);
    });

    test('turning the setting on again includes every chat', () async {
      final memory = ReminderSuggestionMemory(personal)..turnOff(['!a'], now);
      expect(memory.allowedIn(['!a'], now), isFalse);
      await AppSettings.suggestRemindersSince.setItem(
        now.millisecondsSinceEpoch + 1,
      );
      expect(memory.allowedIn(['!a'], now), isTrue);
    });
  });

  group('undo', () {
    late _Client client;
    late _Personal personal;
    setUp(() {
      client = _Client();
      personal = _Personal(client);
    });
    tearDown(() => personal.dispose());

    Future<String> create() => createReminder(
      personal.command,
      conversation: const {'roomId': '!a:example.invalid'},
      dueAt: DateTime.now().add(const Duration(days: 1)),
      untilReply: false,
    );

    test('waits for the worker, then cancels at its revision', () async {
      final id = await create();
      final undo = ReminderUndo(personal);
      await undo.request(id);
      expect(personal.sent.map((op) => op.kind), ['reminder.create']);
      expect(undo.contains(id), isTrue);

      personal.acknowledge();
      await pumpEventQueue();
      expect(personal.sent.last.kind, 'reminder.cancel');
      expect(personal.sent.last.baseRevision, 1);

      personal.acknowledge();
      await pumpEventQueue();
      expect(personal.reminders[id]!['state'], 'cancelled');
      expect(undo.contains(id), isFalse);
      expect(personal.records, isEmpty);
      expect(personal.sent, hasLength(2));
    });

    test('continues after a restart', () async {
      final id = await create();
      await ReminderUndo(personal).request(id);
      expect(personal.records[ReminderUndo.recordKey], {
        'ids': [id],
      });

      final later = _Personal(client, records: personal.records);
      addTearDown(later.dispose);
      later.reminders[id] = {'state': 'queued', 'revision': 1};
      ReminderUndo(later).resume();
      await pumpEventQueue();
      expect(later.sent.single.kind, 'reminder.cancel');
      expect(later.sent.single.entityId, id);
    });

    test('a reminder that already fired is left alone', () async {
      final id = await create();
      personal.acknowledge();
      personal.reminders[id]!['state'] = 'done';
      final undo = ReminderUndo(personal);
      await undo.request(id);
      expect(personal.sent, hasLength(1));
      expect(undo.contains(id), isFalse);
    });
  });

  group('chat', () {
    late _Client client;
    late ConversationRoom room;
    late _Personal personal;
    setUp(() {
      client = _Client();
      room = ConversationRoom(client, '!chat:example.invalid');
      personal = _Personal(client);
      PersonalClient.debugUse(client, personal);
    });
    tearDown(() => personal.dispose());

    Future<void> open(WidgetTester tester) =>
        _mount(tester, ChatPageWithRoom(room: room), client);

    testWidgets('one chip, under the newest message that qualifies', (
      tester,
    ) async {
      _message(room, r'$old', 'Call me in 5 days');
      _message(room, r'$new', 'Send the file in 3 days');
      _message(room, r'$chat', 'Thanks!');
      await open(tester);
      expect(_chip, findsOneWidget);
      expect(
        tester.getTopLeft(_chip).dy,
        greaterThan(tester.getTopLeft(find.text('Send the file in 3 days')).dy),
      );
      expect(
        tester.getTopLeft(_chip).dy,
        lessThan(tester.getTopLeft(find.text('Thanks!')).dy),
      );
      expect(personal.sent, isEmpty, reason: 'nothing leaves before the tap');
      await _close(tester);
    });

    testWidgets('a tap sets it for that message; Undo works at once', (
      tester,
    ) async {
      _message(room, r'$new', 'Send the file in 3 days');
      _message(room, r'$chat', 'Thanks!');
      await open(tester);
      await tester.tap(_chip);
      await tester.pumpAndSettle();
      final op = personal.sent.single;
      expect(op.kind, 'reminder.create');
      expect(op.payload['anchorEventId'], r'$new');
      expect(op.payload['untilReply'], isFalse);
      final due = DateTime.parse(op.payload['dueAt'] as String).toLocal();
      expect((due.hour, due.minute), (9, 0));
      expect(_chip, findsNothing);
      expect(find.text('Change'), findsOneWidget);

      await tester.tap(find.text('Undo'));
      await tester.pumpAndSettle();
      expect(
        personal.sent,
        hasLength(1),
        reason: 'the worker has not answered',
      );
      expect(_chip, findsOneWidget);

      personal.acknowledge();
      await tester.pumpAndSettle();
      expect(personal.sent.last.kind, 'reminder.cancel');
      expect(personal.sent.last.baseRevision, 1);
      await _close(tester);
    });

    testWidgets('Change opens the editor on the suggested time', (
      tester,
    ) async {
      _message(room, r'$new', 'Send the file in 3 days');
      await open(tester);
      await tester.tap(_chip);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Change'));
      await tester.pumpAndSettle();
      expect(find.textContaining('· from message'), findsOneWidget);
      await tester.tap(find.text('Next week'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Save reminder'));
      await tester.tap(find.text('Save reminder'));
      await tester.pumpAndSettle();
      expect(personal.sent.map((op) => op.kind), [
        'reminder.create',
        'reminder.create',
      ]);
      expect(personal.sent.last.payload['anchorEventId'], r'$new');
      personal.acknowledge();
      await tester.pumpAndSettle();
      expect(personal.sent.last.kind, 'reminder.cancel');
      expect(personal.sent.last.entityId, personal.sent.first.entityId);
      await _close(tester);
    });

    testWidgets('a hidden suggestion stays hidden after a restart', (
      tester,
    ) async {
      _message(room, r'$old', 'Call me in 5 days');
      _message(room, r'$new', 'Send the file in 3 days');
      await open(tester);
      await tester.tap(_hide);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Hide suggestion'));
      await tester.pumpAndSettle();
      expect(_chip, findsNothing, reason: 'no older one takes its place');
      await _close(tester);

      final later = _Personal(client, records: personal.records);
      addTearDown(later.dispose);
      PersonalClient.debugUse(client, later);
      await open(tester);
      expect(_chip, findsNothing);
      await _close(tester);
    });

    testWidgets('Don’t suggest in this chat, and its Undo', (tester) async {
      _message(room, r'$new', 'Send the file in 3 days');
      await open(tester);
      await tester.tap(_hide);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Don’t suggest in this chat'));
      await tester.pumpAndSettle();
      expect(_chip, findsNothing);
      await tester.tap(find.text('Undo'));
      await tester.pumpAndSettle();
      expect(_chip, findsOneWidget);
      await _close(tester);
    });

    testWidgets('a group shows it only when you are addressed', (tester) async {
      client.groups.add(room.id);
      final question = _message(room, r'$own', 'Who can help?', outgoing: true);
      _message(room, r'$any', 'Send the file in 3 days');
      await open(tester);
      expect(_chip, findsNothing);
      await _close(tester);

      _message(
        room,
        r'$reply',
        'Send the other file in 3 days',
        extra: {
          'm.relates_to': {
            'm.in_reply_to': {'event_id': question.eventId},
          },
        },
      );
      await open(tester);
      expect(_chip, findsOneWidget);
      await _close(tester);
    });

    testWidgets('none in a disappearing or muted chat, or when turned off', (
      tester,
    ) async {
      _message(room, r'$new', 'Send the file in 3 days');
      room.state(beeperDisappearingTimerKey, {
        'type': 'after_send',
        'timer': 86400000,
      });
      await open(tester);
      expect(_chip, findsNothing);
      await _close(tester);

      room.state(beeperDisappearingTimerKey, {});
      personal.values['org:${room.id}'] = {'notificationMode': 'muted'};
      await open(tester);
      expect(_chip, findsNothing);
      await _close(tester);

      personal.values.remove('org:${room.id}');
      await AppSettings.suggestReminders.setItem(false);
      await open(tester);
      expect(_chip, findsNothing);
      await _close(tester);

      await AppSettings.suggestReminders.setItem(true);
      await open(tester);
      expect(_chip, findsOneWidget);
      await _close(tester);
    });

    testWidgets('away from the bottom nothing moves, and scrolling parses '
        'nothing', (tester) async {
      for (var i = 0; i < 40; i++) {
        _message(
          room,
          '\$row-$i',
          'Fictional row $i',
          age: Duration(minutes: 90 - i),
        );
      }
      _message(room, r'$new', 'Send the file in 3 days');
      _message(room, r'$last', 'Thanks!', age: const Duration(minutes: 1));
      await open(tester);
      await tester.pump(const Duration(seconds: 1));
      expect(_chip, findsOneWidget);
      final memory = ReminderSuggestionMemory.of(personal);
      final parsed = memory.debugParsed;

      final list = find.byType(ListView).first;
      await tester.drag(list, const Offset(0, 160));
      await tester.pumpAndSettle();
      expect(memory.debugParsed, parsed);
      final row = find.text('Fictional row 38');
      final before = tester.getTopLeft(row).dy;

      memory.turnOff([room.id], _now);
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(row).dy, before);
      expect(_chip.hitTestable(), findsNothing);

      await tester.drag(list, const Offset(0, -600));
      await tester.pumpAndSettle();
      expect(_chip, findsNothing);

      // And none appears until the list is back at the bottom.
      await tester.drag(list, const Offset(0, 160));
      await tester.pumpAndSettle();
      final still = tester.getTopLeft(row).dy;
      memory.turnOn([room.id]);
      await tester.pumpAndSettle();
      expect(_chip, findsNothing);
      expect(tester.getTopLeft(row).dy, still);
      await tester.drag(list, const Offset(0, -600));
      await tester.pumpAndSettle();
      expect(_chip, findsOneWidget);
      await _close(tester);
    });

    testWidgets('a merged chat sets it in the room the message came from', (
      tester,
    ) async {
      final other = ConversationRoom(
        client,
        '!other:example.invalid',
        network: 'telegram',
      );
      _message(room, r'$a', 'Hello');
      _message(
        other,
        r'$b',
        'Send the file in 3 days',
        age: const Duration(minutes: 2),
      );
      final person = PersonGroup(
        id: 'fixture-person',
        name: 'Anna',
        members: [personal.ref(room), personal.ref(other)],
        defaultRoomId: room.id,
      );
      await _mount(
        tester,
        MergedChatPage(personal: personal, group: person),
        client,
      );
      expect(_chip, findsOneWidget);
      await tester.tap(_chip);
      await tester.pumpAndSettle();
      final op = personal.sent.single;
      expect((op.payload['conversation'] as Map)['roomId'], other.id);
      expect(op.payload['anchorEventId'], r'$b');
      await _close(tester);
    });
  });

  testWidgets('the editor puts the suggested time first and selects it', (
    tester,
  ) async {
    final now = DateTime(2026, 12, 22, 10);
    ReminderEditorResult? result;
    await tester.pumpWidget(
      MaterialApp(
        theme: NotionTheme.build(Brightness.dark),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async => result = await showReminderEditor(
                context,
                chatName: 'Anna',
                clock: () => now,
                suggestedAt: DateTime(2026, 12, 25, 14),
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    final preset = find.textContaining('· from message');
    expect(preset, findsOneWidget);
    expect(tester.widget<Text>(preset).data, startsWith('Fri '));
    await tester.ensureVisible(find.text('Save reminder'));
    await tester.tap(find.text('Save reminder'));
    await tester.pumpAndSettle();
    expect(result?.dueAt, DateTime(2026, 12, 25, 14));
  });
}
