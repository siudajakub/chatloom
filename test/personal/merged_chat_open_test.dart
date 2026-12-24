// SPDX-License-Identifier: AGPL-3.0-or-later
// Opening a merged person chat (2026-12-24): the tap preloads every source,
// the first rows appear once and together, and a source without a drawable
// message neither blanks the others nor slips messages in between rows that
// are already on screen. Fictional offline fixtures only.
import 'dart:async';

import 'package:chatloom/config/setting_keys.dart';
import 'package:chatloom/l10n/l10n.dart';
import 'package:chatloom/pages/chat/chat_event_list.dart';
import 'package:chatloom/pages/chat/chat_timeline_preload.dart';
import 'package:chatloom/personal/merged_chat_page.dart';
import 'package:chatloom/personal/personal_client.dart';
import 'package:chatloom/personal/privacy.dart';
import 'package:chatloom/personal/seen_chat_notifications.dart';
import 'package:chatloom/widgets/matrix.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';
import 'package:matrix/src/models/timeline_chunk.dart';
import 'package:personal_core/personal_core.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../notion/conversation_test_support.dart';

/// Older pages come from [_Source.storedPages], then from its "server".
class _PagedTimeline extends Timeline {
  final _Source source;
  _PagedTimeline(this.source, {required super.chunk, super.onUpdate})
    : super(room: source);

  @override
  bool get canRequestHistory =>
      // As the SDK: an empty timeline always claims to have more.
      events.isEmpty ||
      source.storedPages.isNotEmpty ||
      source.serverPages.isNotEmpty;

  @override
  Future<bool> requestStoredHistory({
    int historyCount = Room.defaultHistoryCount,
  }) async {
    source.storedRequests++;
    if (source.storedFailure) throw StateError('fixture storage failure');
    if (source.storedPages.isEmpty) return false;
    events.addAll(source.storedPages.removeAt(0));
    onUpdate?.call();
    return true;
  }

  @override
  Future<void> requestHistory({
    int historyCount = Room.defaultHistoryCount,
    StateFilter? filter,
  }) async {
    source.serverRequests++;
    await source.serverGate?.future;
    if (source.serverFailure) throw StateError('fixture offline');
    if (source.serverPages.isEmpty) return;
    events.addAll(source.serverPages.removeAt(0));
    onUpdate?.call();
  }
}

class _Source extends ConversationRoom {
  final storedPages = <List<Event>>[];
  final serverPages = <List<Event>>[];
  bool loadFailure = false, storedFailure = false, serverFailure = false;
  Completer<void>? gate, serverGate;
  int loads = 0, storedRequests = 0, serverRequests = 0;
  _Source(super.client, super.id, {super.network});

  @override
  Future<Timeline> getTimeline({
    void Function(int)? onChange,
    void Function(int)? onRemove,
    void Function(int)? onInsert,
    void Function()? onNewEvent,
    void Function()? onUpdate,
    String? eventContextId,
    int? limit = Room.defaultHistoryCount,
  }) async {
    loads++;
    await gate?.future;
    if (loadFailure) throw StateError('fixture storage failure');
    return _PagedTimeline(
      this,
      chunk: TimelineChunk(events: List.of(sourceEvents)),
      onUpdate: onUpdate,
    );
  }

  /// A page of one message, not part of what is loaded at first.
  List<Event> page(String id, String text, {required int minute}) {
    message(id, text, minute: minute);
    return [sourceEvents.removeAt(0)];
  }

  /// A reaction: loaded, but no row.
  void noise({required int minute}) => sourceEvents.insert(
    0,
    Event(
      room: this,
      eventId: '\$noise-$minute',
      type: EventTypes.Reaction,
      senderId: '@anna:example.invalid',
      originServerTs: DateTime.utc(2026, 10, 16, 16, minute),
      content: {
        'm.relates_to': {
          'rel_type': RelationshipTypes.reaction,
          'event_id': r'$elsewhere',
          'key': '+',
        },
      },
    ),
  );
}

class _NoNotifications implements FlutterLocalNotificationsPlugin {
  @override
  Future<List<ActiveNotification>> getActiveNotifications() async => const [];

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected notification operation');
}

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
  });

  late ConversationClient client;
  late ConversationPersonal personal;
  late _Source a, b;
  late PersonGroup group;

  setUp(() {
    client = ConversationClient();
    personal = ConversationPersonal(client);
    PersonalClient.debugUse(client, personal);
    a = _Source(client, '!merged-a:example.invalid');
    b = _Source(client, '!merged-b:example.invalid', network: 'messenger');
    a
      ..message(r'$a10', 'First WhatsApp message', minute: 10)
      ..message(r'$a20', 'Second WhatsApp message', minute: 20);
    group = PersonGroup(
      id: 'open-person',
      name: 'Anna',
      members: [personal.ref(a), personal.ref(b)],
      defaultRoomId: a.id,
    );
  });
  tearDown(() => personal.dispose());

  Future<void> mount(WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(400, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final preferences = await SharedPreferences.getInstance();
    await tester.pumpWidget(
      Provider<MatrixState>.value(
        value: ConversationMatrix(client, preferences),
        child: MaterialApp(
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          home: MergedChatPage(personal: personal, group: group),
        ),
      ),
    );
    // Localizations finish loading in a zero timer, which only a pump with a
    // duration runs. No time passes until the page is built, and nothing is
    // drawn after its first frame.
    for (
      var i = 0;
      i < 20 && find.byType(MergedChatPage).evaluate().isEmpty;
      i++
    ) {
      await tester.pump(Duration.zero);
    }
    expect(find.byType(MergedChatPage), findsOneWidget);
  }

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  }

  final waiting = find.byKey(const ValueKey('merged_waiting_sources'));
  Finder notice(String text) => find.descendant(
    of: waiting,
    matching: find.textContaining(text, findRichText: true),
  );
  double y(WidgetTester tester, String text) =>
      tester.getTopLeft(find.text(text)).dy;

  testWidgets('a preloaded person shows every source in the first frame', (
    tester,
  ) async {
    b.message(r'$b15', 'Messenger message', minute: 15);
    await tester.runAsync(() => ChatTimelinePreload.warmAll([a, b]));
    await mount(tester);
    expect(find.text('Second WhatsApp message'), findsOneWidget);
    expect(find.text('Messenger message'), findsOneWidget);
    expect(find.byType(ConversationTimelineSkeleton), findsNothing);
    await settle(tester);
    expect(a.loads, 1);
    expect(b.loads, 1);
    expect(waiting, findsNothing);
    await unmount(tester);
  });

  testWidgets('sources read at different speed appear together', (
    tester,
  ) async {
    b.message(r'$b15', 'Messenger message', minute: 15);
    b.gate = Completer<void>();
    await mount(tester);
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('Second WhatsApp message'), findsNothing);
    b.gate!.complete();
    await settle(tester);
    expect(find.text('Second WhatsApp message'), findsOneWidget);
    expect(find.text('Messenger message'), findsOneWidget);
    expect(waiting, findsNothing);
    await unmount(tester);
  });

  testWidgets('a source later than the deadline never slips in between', (
    tester,
  ) async {
    b.message(r'$b15', 'Messenger message', minute: 15);
    b.gate = Completer<void>();
    await mount(tester);
    await tester.pump(const Duration(milliseconds: 450));
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('Second WhatsApp message'), findsOneWidget);
    expect(notice('Loading Messenger messages'), findsWidgets);

    b.gate!.complete();
    await settle(tester);
    expect(find.text('Messenger message'), findsNothing);
    expect(notice('Older Messenger messages are ready'), findsWidgets);

    await tester.tap(find.text('Show'));
    await settle(tester);
    expect(waiting, findsNothing);
    expect(
      y(tester, 'First WhatsApp message'),
      lessThan(y(tester, 'Messenger message')),
    );
    expect(
      y(tester, 'Messenger message'),
      lessThan(y(tester, 'Second WhatsApp message')),
    );
    await unmount(tester);
  });

  testWidgets('a source without a row is paged from storage first', (
    tester,
  ) async {
    b
      ..noise(minute: 50)
      ..storedPages.add(b.page(r'$b15', 'Messenger message', minute: 15));
    await mount(tester);
    await settle(tester);
    expect(find.text('Second WhatsApp message'), findsOneWidget);
    expect(find.text('Messenger message'), findsOneWidget);
    expect(waiting, findsNothing);
    expect(b.storedRequests, 1);
    expect(b.serverRequests, 0);
    await unmount(tester);
  });

  testWidgets('a source without a row does not blank the others', (
    tester,
  ) async {
    b
      ..noise(minute: 50)
      ..serverGate = Completer<void>()
      ..serverPages.add(b.page(r'$b5', 'Messenger message', minute: 5));
    await mount(tester);
    await settle(tester);
    expect(find.text('First WhatsApp message'), findsOneWidget);
    expect(find.text('Second WhatsApp message'), findsOneWidget);
    expect(notice('Loading Messenger messages'), findsWidgets);
    final before = y(tester, 'Second WhatsApp message');

    // Older than everything on screen: it joins above without a question.
    b.serverGate!.complete();
    await settle(tester);
    expect(waiting, findsNothing);
    expect(find.text('Messenger message'), findsOneWidget);
    expect(y(tester, 'Second WhatsApp message'), before);
    await unmount(tester);
  });

  testWidgets('messages for the middle of the screen are offered', (
    tester,
  ) async {
    b
      ..noise(minute: 50)
      ..storedFailure = true
      ..serverPages.add(b.page(r'$b15', 'Messenger message', minute: 15));
    await mount(tester);
    await settle(tester);
    expect(find.text('Second WhatsApp message'), findsOneWidget);
    expect(find.text('Messenger message'), findsNothing);
    await tester.tap(find.text('Show'));
    await settle(tester);
    expect(find.text('Messenger message'), findsOneWidget);
    expect(waiting, findsNothing);
    await unmount(tester);
  });

  testWidgets('a source that does not load says so and can be retried', (
    tester,
  ) async {
    b
      ..noise(minute: 50)
      ..serverFailure = true
      ..serverPages.add(b.page(r'$b5', 'Messenger message', minute: 5));
    await mount(tester);
    await settle(tester);
    expect(find.text('Second WhatsApp message'), findsOneWidget);
    expect(notice('Older Messenger messages didn’t load'), findsWidgets);
    expect(b.serverRequests, 1, reason: 'no loop while offline');

    b.serverFailure = false;
    await tester.tap(find.text('Retry'));
    await settle(tester);
    expect(find.text('Messenger message'), findsOneWidget);
    expect(waiting, findsNothing);
    await unmount(tester);
  });

  /// A Messenger message (:15) belongs between the WhatsApp ones on screen
  /// (:10, :20) and is offered; WhatsApp has an older page left.
  void offered() {
    a.message(r'$a4', 'Early WhatsApp message', minute: 4);
    a.sourceEvents.add(a.sourceEvents.removeAt(0));
    a.serverPages.add(a.page(r'$a2', 'Oldest WhatsApp message', minute: 2));
    b
      ..noise(minute: 50)
      ..serverPages.add(b.page(r'$b15', 'Messenger message', minute: 15))
      ..serverPages.add(b.page(r'$b8', 'Older Messenger message', minute: 8))
      ..serverPages.add(b.page(r'$b1', 'Oldest Messenger message', minute: 1));
  }

  testWidgets('older messages keep loading while a source is offered', (
    tester,
  ) async {
    offered();
    await mount(tester);
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('Retry'), findsNothing, reason: 'nothing failed');
    }
    // WhatsApp went back by itself; Messenger then had to follow.
    expect(a.serverRequests, 1);
    expect(find.text('Oldest WhatsApp message'), findsOneWidget);
    expect(b.serverRequests, 3);
    expect(find.text('Messenger message'), findsNothing);
    expect(notice('Older Messenger messages are ready'), findsWidgets);

    await tester.tap(find.text('Show'));
    await settle(tester);
    expect(waiting, findsNothing);
    expect(
      y(tester, 'Oldest Messenger message'),
      lessThan(y(tester, 'Oldest WhatsApp message')),
    );
    expect(
      y(tester, 'Messenger message'),
      lessThan(y(tester, 'Second WhatsApp message')),
    );
    await unmount(tester);
  });

  testWidgets('"Load more" pages the shown sources while one is offered', (
    tester,
  ) async {
    offered();
    a.serverFailure = true;
    await mount(tester);
    await settle(tester);
    expect(a.serverRequests, 1, reason: 'no loop while offline');
    // The failure is of the history on screen, not of the offered source.
    expect(notice('Older Messenger messages are ready'), findsWidgets);
    expect(find.text('Retry'), findsNothing);

    a.serverFailure = false;
    await tester.tap(find.text('Some older history could not load. Retry.'));
    await settle(tester);
    expect(a.serverRequests, 2);
    expect(find.text('Oldest WhatsApp message'), findsOneWidget);
    expect(notice('Older Messenger messages are ready'), findsWidgets);
    await unmount(tester);
  });

  testWidgets('a long source stops after a few pages without a failure', (
    tester,
  ) async {
    b.noise(minute: 50);
    for (var minute = 49; minute > 42; minute--) {
      b.serverPages.add(
        b.page('\$b$minute', 'Messenger $minute', minute: minute),
      );
    }
    await mount(tester);
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(b.serverRequests, 6);
    expect(notice('Older Messenger messages aren’t loaded yet'), findsWidgets);
    expect(find.text('Retry'), findsNothing);

    await tester.tap(find.text('Load'));
    await settle(tester);
    expect(b.serverRequests, 7);
    expect(waiting, findsNothing);
    expect(find.text('Messenger 43'), findsOneWidget);
    await unmount(tester);
  });

  testWidgets('a locked app does not use up the attempts', (tester) async {
    PersonalPrivacy.surfaceUnlocked = false;
    addTearDown(() => PersonalPrivacy.surfaceUnlocked = true);
    b
      ..noise(minute: 50)
      ..serverPages.add(b.page(r'$b5', 'Messenger message', minute: 5));
    await mount(tester);
    await settle(tester);
    expect(b.serverRequests, 0);
    expect(notice('Loading Messenger messages'), findsWidgets);
    expect(find.text('Retry'), findsNothing);

    PersonalPrivacy.surfaceUnlocked = true;
    await settle(tester);
    expect(b.serverRequests, 1);
    expect(find.text('Messenger message'), findsOneWidget);
    expect(waiting, findsNothing);
    await unmount(tester);
  });

  testWidgets('a source waits for the page in flight, then loads', (
    tester,
  ) async {
    a
      ..serverGate = Completer<void>()
      ..serverPages.add(a.page(r'$a2', 'Oldest WhatsApp message', minute: 2));
    b
      ..gate = Completer<void>()
      ..noise(minute: 50)
      ..serverPages.add(b.page(r'$b1', 'Messenger message', minute: 1));
    await mount(tester);
    await settle(tester);
    // WhatsApp is on screen and pages on; only now Messenger is read.
    expect(a.serverRequests, 1);
    b.gate!.complete();
    await settle(tester);
    expect(b.serverRequests, 0);
    expect(notice('Loading Messenger messages'), findsWidgets);
    expect(find.text('Retry'), findsNothing);

    a.serverGate!.complete();
    await settle(tester);
    expect(a.serverRequests, 1);
    expect(b.serverRequests, 1);
    expect(find.text('Messenger message'), findsOneWidget);
    expect(waiting, findsNothing);
    await unmount(tester);
  });

  testWidgets('a held-back source still counts as open for its pushes', (
    tester,
  ) async {
    SeenChatNotifications.debugPlugin = _NoNotifications.new;
    SeenChatNotifications.debugSurfaceVisible = () => true;
    SeenChatNotifications.debugUpdatesSummary = false;
    SeenChatNotifications.debugGroupOf = (_) => null;
    SeenChatNotifications.debugReset();
    addTearDown(() {
      SeenChatNotifications.debugPlugin = null;
      SeenChatNotifications.debugSurfaceVisible = null;
      SeenChatNotifications.debugUpdatesSummary = null;
      SeenChatNotifications.debugGroupOf = null;
      SeenChatNotifications.debugReset();
    });
    offered();
    await mount(tester);
    await settle(tester);
    expect(notice('Older Messenger messages are ready'), findsWidgets);
    expect(SeenChatNotifications.isOpen(client.clientName, a.id), isTrue);
    expect(SeenChatNotifications.isOpen(client.clientName, b.id), isTrue);
    await unmount(tester);
  });

  testWidgets('a source that never had messages holds nothing back', (
    tester,
  ) async {
    await mount(tester);
    await settle(tester);
    expect(find.text('Second WhatsApp message'), findsOneWidget);
    expect(waiting, findsNothing);
    await unmount(tester);
  });

  group('unread messages beyond the first page', () {
    final pill = find.text('First unread');

    /// Two loaded messages, one more unread page and the read one behind it.
    void farUnread() {
      b.message(r'$b0', 'Messenger message', minute: 0);
      a.serverPages
        ..add(a.page(r'$a5', 'Third unread', minute: 5))
        ..add(a.page(r'$a1', 'Read before', minute: 1));
      a.lastEvent = a.sourceEvents.first;
      a.roomAccountData['m.fully_read'] = BasicEvent(
        type: 'm.fully_read',
        content: {'event_id': r'$a1'},
      );
    }

    testWidgets('are looked up before the chat shows', (tester) async {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      farUnread();
      await mount(tester);
      await settle(tester);
      expect(a.serverRequests, 2);
      expect(find.text('3 unread messages'), findsOneWidget);
      expect(pill, findsNothing);
      await unmount(tester);
    });

    testWidgets('stay unread when that takes too long', (tester) async {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      farUnread();
      a.serverGate = Completer<void>();
      await mount(tester);
      await settle(tester);
      expect(PersonalPrivacy.frozenReadCutoff(a), isNull);
      await tester.pump(const Duration(milliseconds: 1500));
      await settle(tester);
      expect(find.text('Second WhatsApp message'), findsOneWidget);
      expect(pill, findsOneWidget);
      expect(PersonalPrivacy.frozenReadCutoff(a), isNull);

      a.serverGate!.complete();
      await settle(tester);
      expect(PersonalPrivacy.frozenReadCutoff(a), isNull);
      await tester.tap(pill);
      await settle(tester);
      expect(find.text('3 unread messages'), findsOneWidget);
      expect(pill, findsNothing);
      expect(PersonalPrivacy.frozenReadCutoff(a), r'$a20');
      await unmount(tester);
    });
  });

  testWidgets('a preload nobody adopts is dropped', (tester) async {
    await tester.runAsync(() => ChatTimelinePreload.warmAll([a, b]));
    final other = _Source(client, '!other:example.invalid');
    expect(ChatTimelinePreload.takeAll([other]), isEmpty);
    expect(ChatTimelinePreload.takeAll([a, b]), isEmpty);
    // A failing source does not hold up or break the tap.
    b.loadFailure = true;
    await tester.runAsync(() => ChatTimelinePreload.warmAll([a, b]));
    final taken = ChatTimelinePreload.takeAll([a, b]);
    expect(taken.map((preload) => preload.timeline != null), [true, false]);
    for (final preload in taken) {
      preload.discard();
    }
  });
}
