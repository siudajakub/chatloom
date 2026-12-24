// SPDX-License-Identifier: AGPL-3.0-or-later
// Fictional offline fixtures: when "Catch up" is offered and where it starts.
import 'dart:async';
import 'dart:convert';

import 'package:chatloom/config/setting_keys.dart';
import 'package:chatloom/l10n/l10n.dart';
import 'package:chatloom/pages/chat/chat.dart';
import 'package:chatloom/pages/chat/chat_timeline_preload.dart';
import 'package:chatloom/pages/chat_list/chat_actions_menu.dart';
import 'package:chatloom/pages/chat_list/chat_list.dart';
import 'package:chatloom/personal/merged_chat_page.dart';
import 'package:chatloom/personal/personal_client.dart';
import 'package:chatloom/personal/seen_positions.dart';
import 'package:chatloom/personal/summary/catch_up.dart';
import 'package:chatloom/personal/summary/summary_history.dart';
import 'package:chatloom/personal/worker_readiness.dart';
import 'package:chatloom/ui/notion/notion.dart';
import 'package:chatloom/ui/notion/notion_theme.dart';
import 'package:chatloom/widgets/app_lock.dart';
import 'package:chatloom/widgets/matrix.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';
import 'package:personal_core/personal_core.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../notion/conversation_test_support.dart';

class _Database extends ConversationDatabase {
  /// Holds [getEventList] back (a slow store).
  Completer<void>? gate;

  /// Events the device has besides the timeline (a reaction).
  final other = <String, Event>{};

  @override
  Future<List<Event>> getEventList(
    Room room, {
    int start = 0,
    bool onlySending = false,
    int? limit,
  }) async {
    await gate?.future;
    return (room as ConversationRoom).sourceEvents.take(limit!).toList();
  }

  @override
  Future<Event?> getEventById(String eventId, Room room) async =>
      other[eventId] ??
      (room as ConversationRoom).sourceEvents
          .where((event) => event.eventId == eventId)
          .firstOrNull;
}

class _Client extends ConversationClient {
  final stored = _Database();

  /// What the server answers as the newest event of any room.
  MatrixEvent? newest;

  @override
  DatabaseApi get database => stored;

  @override
  Future<GetRoomEventsResponse> getRoomEvents(
    String roomId,
    Direction dir, {
    String? from,
    String? to,
    int? limit,
    String? filter,
  }) async => GetRoomEventsResponse(chunk: [?newest], start: 'fixture');
}

class _Room extends ConversationRoom {
  final reads = <String?>[];
  _Room(super.client, super.id);

  @override
  Future<void> setReadMarker(
    String? eventId, {
    String? mRead,
    bool? public,
  }) async => reads.add(eventId);
}

/// Answers every request at once and keeps what was uploaded.
class _Personal extends ConversationPersonal {
  final uploads = <SummarySource>[];
  final _parts = <String>[];
  final _results = <String, Map<String, dynamic>>{};

  _Personal(super.client) {
    workerReadiness = _heartbeat(catchUp: 1);
  }
  @override
  bool get ready => true;
  @override
  Future<Map<String, dynamic>?> readLocalRecord(String key) async => null;
  @override
  Future<void> writeLocalRecord(String key, Map<String, dynamic> value) async {}
  @override
  Map<String, Map<String, dynamic>> get summaries => _results;
  @override
  Future<void> put(String key, Map<String, dynamic> value) async {
    if (key.startsWith('summary-source:')) _parts.add(value['text'] as String);
  }

  @override
  Future<PersonalOperation> command(
    String kind,
    String entityId,
    Map<String, dynamic> payload, {
    int? baseRevision,
    Map<String, dynamic>? optimisticJob,
  }) async {
    if (kind == 'summary.request') {
      final source = SummarySource.fromJson(
        jsonDecode(_parts.join()) as Map<String, dynamic>,
      );
      _parts.clear();
      uploads.add(source);
      _results[entityId] = {
        'state': 'done',
        ...SummaryResult(
          text: 'Fictional text',
          model: 'fixture/model',
          messageCount: source.messages.where((m) => m.missed).length,
          startedAt: source.messages.first.timestamp,
          endedAt: source.messages.last.timestamp,
          complete: source.complete,
          coverageNote: source.coverageNote,
          items: [
            CatchUpItem(
              section: CatchUpSection.forYou,
              text: 'Anna asks for the address',
              refs: [source.messages.length],
            ),
          ],
        ).toJson(),
      };
    }
    return PersonalOperation(
      opId: 'fixture',
      kind: kind,
      entityId: entityId,
      payload: payload,
      baseRevision: 0,
      createdAt: DateTime.utc(2026),
    );
  }
}

/// Only the inbox's menu: no rows, storage or native plugins.
class _Inbox extends ChatList {
  const _Inbox({super.key}) : super(activeChat: null);
  @override
  ChatListController createState() => _InboxController();
}

class _InboxController extends ChatListController {
  @override
  // ignore: must_call_super
  void initState() {
    activeFilter = ActiveFilter.allChats;
  }

  @override
  Widget build(BuildContext context) => const SizedBox.expand();
}

WorkerReadiness _heartbeat({int? catchUp}) => WorkerReadiness(
  receivedAt: DateTime.now(),
  healthy: true,
  verified: true,
  summary: 'ready',
  summaryVersion: 1,
  summaryCatchUp: catchUp,
);

void main() {
  late _Client client;
  late _Room room;
  late _Personal personal;

  var fixture = 0;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
    await AppSettings.personalIncognito.setItem(false);
    SeenPositions.instance.storageFor = (_) => null;
    client = _Client();
    // Its own id per test: the last result is kept for the whole process.
    room = _Room(client, '!fictional-${fixture++}:example.invalid');
    personal = _Personal(client);
    PersonalClient.debugUse(client, personal);
  });
  tearDown(() {
    SeenPositions.instance.storageFor = SeenPositions.defaultStorage;
    personal.dispose();
  });

  BasicEvent marker(String eventId) =>
      BasicEvent(type: 'm.fully_read', content: {'event_id': eventId});

  /// One read message, then [count] new ones, newest last.
  void fill(ConversationRoom room, int count, {String text = 'Hello'}) {
    room.message(r'$read', 'Read before', minute: 0);
    for (var i = 1; i <= count; i++) {
      room.message('\$new-$i', text, minute: i);
    }
    room.lastEvent = room.sourceEvents.first;
    room.roomAccountData['m.fully_read'] = marker(r'$read');
  }

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> mount(WidgetTester tester, Widget home) async {
    await tester.pumpWidget(
      Provider<MatrixState>.value(
        value: ConversationMatrix(
          client,
          await SharedPreferences.getInstance(),
        ),
        child: MaterialApp(
          theme: NotionTheme.build(Brightness.dark),
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          builder: (context, child) =>
              AppLockWidget(isLoggedIn: true, child: child!),
          home: home,
        ),
      ),
    );
    await settle(tester);
  }

  Future<void> openFromDivider(WidgetTester tester) async {
    final button = find.byKey(const ValueKey('catch-up'));
    expect(button, findsOneWidget);
    tester.widget<NotionButton>(button).onPressed!();
    await settle(tester);
  }

  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  }

  test('only enough readable messages of others are worth it', () {
    fill(room, catchUpMinMessages - 1);
    List<Event> unread() =>
        room.sourceEvents.where((e) => e.eventId != r'$read').toList();
    expect(worthCatchingUp(personal, unread()), isFalse);
    room.message(r'$own', 'My own words', outgoing: true);
    room.message(
      r'$photo',
      '',
      content: {'msgtype': MessageTypes.Image, 'body': 'photo.jpg'},
    );
    expect(worthCatchingUp(personal, unread()), isFalse);
    room.message(r'$one-more', 'Hello');
    expect(worthCatchingUp(personal, unread()), isTrue);

    final long = ConversationRoom(client, '!long:example.invalid');
    long.message(r'$a', 'x' * catchUpMinCharacters);
    long.message(r'$b', 'Hello');
    expect(worthCatchingUp(personal, long.sourceEvents), isFalse);
    long.message(r'$c', 'Hello');
    expect(worthCatchingUp(personal, long.sourceEvents), isTrue);
  });

  test('the inbox offers it for enough stored new messages', () async {
    fill(room, catchUpMinMessages);
    expect(await offersInboxCatchUp(personal, room), isTrue);

    final short = ConversationRoom(client, '!short:example.invalid');
    fill(short, 5);
    expect(await offersInboxCatchUp(personal, short), isFalse);
  });

  test('an older worker or a disappearing chat hides it', () async {
    fill(room, catchUpMinMessages);
    personal.workerReadiness = _heartbeat();
    expect(await offersInboxCatchUp(personal, room), isFalse);
    personal.workerReadiness = null;
    expect(await offersInboxCatchUp(personal, room), isFalse);

    personal.workerReadiness = _heartbeat(catchUp: 1);
    room.state(beeperDisappearingTimerKey, {
      'type': 'after_send',
      'timer': 60000,
    });
    expect(await offersInboxCatchUp(personal, room), isFalse);
  });

  test('a chat without a read position or news is not offered', () async {
    fill(room, catchUpMinMessages);
    room.roomAccountData.clear();
    // Known to be missing, but nothing to start from.
    expect(catchUpPositions([room]), {room: isEmpty});
    expect(await offersInboxCatchUp(personal, room), isFalse);

    fill(room, 1);
    room.lastEvent = room.message(r'$own', 'Answered', outgoing: true);
    expect(catchUpPositions([room]), isEmpty);
  });

  test('incognito starts after what this device already showed', () async {
    await AppSettings.personalIncognito.setItem(true);
    fill(room, catchUpMinMessages);
    SeenPositions.instance.record(
      room,
      r'$new-3',
      originServerTs: DateTime.utc(2026, 10, 16, 16, 3),
    );
    expect(catchUpPositions([room])[room], {r'$read', r'$new-3'});
    // Everything was on screen: nothing was missed.
    SeenPositions.instance.record(
      room,
      room.lastEvent!.eventId,
      originServerTs: room.lastEvent!.originServerTs,
    );
    expect(catchUpPositions([room]), isEmpty);
    SeenPositions.instance.flush(client);
  });

  test('history before the newest read position is context', () async {
    fill(room, 3);
    final (:source, :links) = await const SummaryHistoryCollector()
        .collectSince(
          sources: {
            personal.ref(room): MatrixSummaryHistorySource(
              room: room,
              personal: personal,
              readUpTo: const {r'$read', r'$new-1'},
            ),
          },
          now: DateTime.utc(2026, 11, 3),
        );
    expect(source.messages.map((m) => m.context), [true, true, false, false]);
    expect(links[2], isNull);
    expect(links[3]?.eventId, r'$new-2');
    expect(links[4]?.eventId, r'$new-3');
  });

  test('the row menu lists it first and only when offered', () {
    List<ChatMenuAction> menu({required bool catchUp}) => [
      for (final item in chatMenuItems(
        personal,
        room,
        pinLabel: 'Pin',
        unpinLabel: 'Unpin',
        catchUp: catchUp,
      ))
        item.action,
    ];
    expect(menu(catchUp: true).first, ChatMenuAction.catchUp);
    expect(menu(catchUp: false), isNot(contains(ChatMenuAction.catchUp)));
  });

  for (final (name, count, catchUp, offered) in [
    ('enough messages', catchUpMinMessages, 1, true),
    ('few messages', 5, 1, false),
    ('an older worker', catchUpMinMessages, null, false),
  ]) {
    testWidgets('the unread divider with $name', (tester) async {
      fill(room, count);
      personal.workerReadiness = _heartbeat(catchUp: catchUp);
      await mount(tester, ChatPage(roomId: room.id));
      expect(find.text('$count unread messages'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('catch-up')),
        offered ? findsOneWidget : findsNothing,
      );
      await unmount(tester);
    });
  }

  testWidgets('the open chat starts where it was read before it opened', (
    tester,
  ) async {
    fill(room, 30);
    await mount(tester, ChatPage(roomId: room.id));
    // What the page's own reading does a moment later.
    room.roomAccountData['m.fully_read'] = marker(room.lastEvent!.eventId);
    tester.state<ChatController>(find.byType(ChatPageWithRoom)).updateView();
    await settle(tester);
    await openFromDivider(tester);
    final messages = personal.uploads.single.messages;
    expect(messages.where((m) => m.missed), hasLength(30));
    expect(messages.first.context, isTrue);
    expect(find.text('Anna asks for the address'), findsOneWidget);
    await unmount(tester);
  });

  testWidgets('a thread reply as the newest event does not move the start', (
    tester,
  ) async {
    // The divider sits at the thread's root, which was read long ago.
    room.message(r'$root', 'Thread root', minute: -9);
    room.message(r'$read-too', 'Also read before', minute: -5);
    fill(room, 30);
    room.lastEvent = room.message(
      r'$reply',
      '',
      minute: 40,
      content: {
        'msgtype': MessageTypes.Text,
        'body': 'Reply in the thread',
        'm.relates_to': {
          'rel_type': RelationshipTypes.thread,
          'event_id': r'$root',
        },
      },
    );
    await mount(tester, ChatPage(roomId: room.id));
    final page = tester.state<ChatController>(find.byType(ChatPageWithRoom));
    expect(page.readMarkerEventId, r'$root');
    expect(page.readPositions, {
      room: {r'$read'},
    });
    await openFromDivider(tester);
    final messages = personal.uploads.single.messages;
    expect(messages.where((m) => m.context).map((m) => m.text), [
      'Thread root',
      'Also read before',
      'Read before',
    ]);
    expect(messages.where((m) => m.missed), hasLength(31));
    await unmount(tester);
  });

  testWidgets('a merged chat counts a source without a read position, and the '
      'inbox reuses its result', (tester) async {
    fill(room, 30);
    final other = _Room(client, '!other-$fixture:example.invalid');
    other.lastEvent = other.message(r'$other', 'Never read here', minute: 31);
    final group = PersonGroup(
      id: 'fictional-person',
      name: 'Anna',
      members: [personal.ref(room), personal.ref(other)],
      defaultRoomId: room.id,
    );
    personal.values['person:${group.id}'] = group
        .toJson()
        .cast<String, dynamic>();
    await mount(tester, MergedChatPage(personal: personal, group: group));
    await openFromDivider(tester);
    final source = personal.uploads.single;
    expect(source.messages.where((m) => m.missed), hasLength(30));
    expect(
      source.messages.map((m) => m.text),
      isNot(contains('Never read here')),
    );
    expect(source.complete, isFalse);
    expect(source.coverageNote, contains('1 linked chat not included'));
    expect(find.textContaining('1 linked chat not included'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('summary-close')));
    await settle(tester);
    expect(find.text('Anna asks for the address'), findsNothing);
    // From the row of the other source: another order of the same chats.
    unawaited(
      showInboxCatchUp(
        tester.element(find.byType(MergedChatPage)),
        personal,
        other,
        onOpenChat: () {},
      ),
    );
    await settle(tester);
    expect(find.text('Anna asks for the address'), findsOneWidget);
    expect(personal.uploads, hasLength(1));

    // A new message is a new range.
    await tester.tap(find.byKey(const ValueKey('summary-close')));
    await settle(tester);
    room.lastEvent = room.message(r'$later', 'One more', minute: 50);
    unawaited(
      showInboxCatchUp(
        tester.element(find.byType(MergedChatPage)),
        personal,
        room,
        onOpenChat: () {},
      ),
    );
    await settle(tester);
    expect(personal.uploads, hasLength(2));
    await unmount(tester);
  });

  testWidgets('a merged chat read ahead by the inbox tap offers it at once', (
    tester,
  ) async {
    fill(room, 30);
    final other = _Room(client, '!other-$fixture:example.invalid');
    other.message(r'$other', 'Read there', minute: 0);
    final group = PersonGroup(
      id: 'fictional-person',
      name: 'Anna',
      members: [personal.ref(room), personal.ref(other)],
      defaultRoomId: room.id,
    );
    await tester.runAsync(() => ChatTimelinePreload.warmAll([room, other]));
    await mount(tester, MergedChatPage(personal: personal, group: group));
    await openFromDivider(tester);
    expect(
      personal.uploads.single.messages.where((m) => m.missed),
      hasLength(30),
    );
    await unmount(tester);
  });

  test('"Mark as read" never passes what the device has not seen', () async {
    fill(room, 5);
    room.notificationCount = 5;
    client.baseUri = Uri.parse('https://example.invalid');
    final frozen = {room: room.lastEvent!.eventId};
    MatrixEvent server(String id, String type) => MatrixEvent(
      type: type,
      content: const {},
      senderId: '@anna:example.invalid',
      eventId: id,
      originServerTs: DateTime.utc(2026, 10, 16, 17),
    );

    // Only the server has this one so far.
    client.newest = server(r'$unseen', EventTypes.Message);
    expect(await markCatchUpRead(frozen), isTrue);
    expect(room.reads, [r'$new-5']);

    // A reaction that the device has clears the server's count.
    client.newest = server(r'$reaction', EventTypes.Reaction);
    client.stored.other[r'$reaction'] = Event(
      room: room,
      type: EventTypes.Reaction,
      content: const {},
      senderId: '@anna:example.invalid',
      eventId: r'$reaction',
      originServerTs: DateTime.utc(2026, 10, 16, 17),
    );
    expect(await markCatchUpRead(frozen), isTrue);
    expect(room.reads.last, r'$reaction');

    // A message that arrived after the catch-up opened stays unread.
    room.lastEvent = room.message(r'$later', 'One more', minute: 50);
    client.newest = server(r'$later', EventTypes.Message);
    expect(await markCatchUpRead(frozen), isTrue);
    expect(room.reads.last, r'$new-5');
  });

  testWidgets('one menu opens although its row is gone meanwhile', (
    tester,
  ) async {
    fill(room, catchUpMinMessages);
    client.stored.gate = Completer<void>();
    final inbox = GlobalKey<ChatListController>();
    final row = GlobalKey();
    final shown = ValueNotifier(true);
    addTearDown(shown.dispose);
    await mount(
      tester,
      Scaffold(
        body: Stack(
          children: [
            _Inbox(key: inbox),
            ValueListenableBuilder(
              valueListenable: shown,
              builder: (_, shown, _) => shown
                  ? SizedBox(key: row, height: 60)
                  : const SizedBox.shrink(),
            ),
          ],
        ),
      ),
    );
    final controller = inbox.currentState!;
    unawaited(controller.chatContextAction(room, row.currentContext!));
    unawaited(controller.chatContextAction(room, row.currentContext!));
    shown.value = false;
    await tester.pump();
    expect(row.currentContext, isNull);
    expect(find.text('Catch up'), findsNothing);
    client.stored.gate!.complete();
    await settle(tester);
    expect(find.text('Catch up'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await unmount(tester);
  });
}
