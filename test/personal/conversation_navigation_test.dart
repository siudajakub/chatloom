// SPDX-License-Identifier: AGPL-3.0-or-later
// Moving around a conversation (FX-06, FX-10, FX-11): a busy chat opens at
// its first unread message also when the read marker is far back, the read
// marker is never held back by the fallback, the merged chat opens at its
// divider, unread mentions and jump to date. Fictional offline fixtures.
import 'dart:async';
import 'dart:io';

import 'package:chatloom/config/setting_keys.dart';
import 'package:chatloom/l10n/l10n.dart';
import 'package:chatloom/pages/chat/chat.dart';
import 'package:chatloom/pages/chat/conversation_navigation.dart';
import 'package:chatloom/personal/merged_chat_page.dart';
import 'package:chatloom/personal/personal_client.dart';
import 'package:chatloom/personal/privacy.dart';
import 'package:chatloom/ui/notion/notion.dart';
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

/// A timeline whose history and future requests are recorded, not sent.
class _Timeline extends ConversationTimeline {
  int historyRequests = 0, futureRequests = 0;
  final Future<void>? historyGate;
  final List<Event> historyPage;
  bool pageable = false;
  @override
  bool get canRequestHistory => pageable;
  _Timeline({
    required super.room,
    required super.chunk,
    super.onUpdate,
    super.onInsert,
    this.historyGate,
    this.historyPage = const [],
  });

  @override
  Future<void> requestHistory({
    int historyCount = Room.defaultHistoryCount,
    StateFilter? filter,
  }) async {
    historyRequests++;
    if (historyGate != null) {
      onUpdate?.call();
      await historyGate;
      events.addAll(historyPage);
      onUpdate?.call();
    }
  }

  @override
  Future<void> requestFuture({
    int historyCount = Room.defaultHistoryCount,
    StateFilter? filter,
  }) async => futureRequests++;
}

/// The live timeline holds the newest [live] messages; the context around
/// the read marker holds the marker and everything after it.
class _BusyRoom extends ConversationRoom {
  final int live;
  bool pageable = false;
  Object? contextFailure;
  Completer<void>? contextGate;
  Future<void>? historyGate;
  List<Event> historyPage = const [];
  final loads = <String?>[];
  final readMarkers = <String?>[];
  _Timeline? timeline, liveTimeline;
  _BusyRoom(super.client, super.id, {this.live = 30});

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
    loads.add(eventContextId);
    if (eventContextId != null) {
      final failure = contextFailure;
      if (failure != null) throw failure;
      await contextGate?.future;
      final at = sourceEvents.indexWhere((e) => e.eventId == eventContextId);
      final context = _Timeline(
        room: this,
        chunk: TimelineChunk(
          events: sourceEvents.sublist(
            0,
            at + 5 > sourceEvents.length ? sourceEvents.length : at + 5,
          ),
        ),
        onUpdate: onUpdate,
      )..allowNewEvent = false;
      return timeline = context;
    }
    return timeline = liveTimeline = _Timeline(
      room: this,
      chunk: TimelineChunk(events: sourceEvents.sublist(0, live)),
      onUpdate: onUpdate,
      onInsert: onInsert,
      historyGate: historyGate,
      historyPage: historyPage,
    )..pageable = pageable;
  }

  @override
  Future<void> setReadMarker(
    String? eventId, {
    String? mRead,
    bool? public,
  }) async => readMarkers.add(eventId);
}

Future<void> _mount(WidgetTester tester, Client client, Widget home) async {
  final state = ConversationMatrix(
    client,
    await SharedPreferences.getInstance(),
  );
  await tester.pumpWidget(
    Provider<MatrixState>.value(
      value: state,
      child: MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: home,
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _unmount(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pumpAndSettle();
}

Event _at(ConversationRoom room, String id, String text, DateTime at) {
  final event = Event(
    room: room,
    eventId: id,
    type: EventTypes.Message,
    senderId: '@anna:example.invalid',
    originServerTs: at,
    content: {'msgtype': MessageTypes.Text, 'body': text},
  );
  room.sourceEvents.insert(0, event);
  return event;
}

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
  });

  late ConversationClient client;
  late ConversationPersonal personal;

  setUp(() {
    client = ConversationClient();
    personal = ConversationPersonal(client);
    PersonalClient.debugUse(client, personal);
  });
  tearDown(() => personal.dispose());

  group('FX-06 busy chats open at the first unread', () {
    late _BusyRoom room;

    setUp(() {
      room = _BusyRoom(client, '!busy:example.invalid');
      // 0–59: 0–9 read, 10–59 unread; the live page holds only 30–59.
      for (var i = 0; i < 60; i++) {
        room.message('\$busy-$i', 'Fictional message $i', minute: i % 60);
      }
      room.lastEvent = room.sourceEvents.first;
      room.roomAccountData['m.fully_read'] = BasicEvent(
        type: 'm.fully_read',
        content: {'event_id': r'$busy-9'},
      );
    });

    testWidgets('a marker beyond the first page loads its context', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(400, 700));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await _mount(tester, client, ChatPage(roomId: room.id));
      final controller = tester.state<ChatController>(
        find.byType(ChatPageWithRoom),
      );
      // Live page first, then the history around the read marker.
      expect(room.loads, [null, r'$busy-9']);
      expect(controller.timelineHold.value, isFalse);
      expect(controller.scrollUpBannerEventId, isNull);
      final divider = find.text('50 unread messages');
      expect(divider, findsOneWidget);
      final header = tester.getBottomLeft(find.byType(AppBar)).dy;
      final top = tester.getTopLeft(divider).dy;
      expect(top, greaterThan(header));
      expect(top, lessThan(header + 48));
      expect(controller.newBelow.value, 50);
      expect(controller.jumpButtonVisible.value, isTrue);
      // No banner: the Notion "First unread" button is not needed either.
      expect(find.text('First unread'), findsNothing);

      // Positioning never loaded newer messages by itself...
      expect(room.timeline!.futureRequests, 0);
      // ...reading down to the newest loaded row does.
      await tester.drag(find.byType(ListView).first, const Offset(0, -6000));
      await tester.pumpAndSettle();
      expect(room.timeline!.futureRequests, greaterThan(0));
      final reading = controller.timeline;
      room.roomAccountData['m.fully_read'] = BasicEvent(
        type: 'm.fully_read',
        content: {'event_id': r'$busy-55'},
      );
      client.onSync.add(
        SyncUpdate(
          nextBatch: 'fresh',
          rooms: RoomsUpdate(join: {room.id: JoinedRoomUpdate()}),
        ),
      );
      await tester.pumpAndSettle();
      expect(controller.timeline, same(reading));
      await _unmount(tester);
    });

    testWidgets('loading the opening marker leaves the newest row unread', (
      tester,
    ) async {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await AppSettings.personalIncognito.setItem(false);
      addTearDown(() => AppSettings.personalIncognito.setItem(true));
      final history = Completer<void>();
      room.historyGate = history.future;
      await _mount(tester, client, ChatPage(roomId: room.id));
      final controller = tester.state<ChatController>(
        find.byType(ChatPageWithRoom),
      );
      expect(room.timeline!.historyRequests, 1);
      // One view: nothing is shown before the position is known.
      expect(controller.timelineHold.value, isTrue);
      expect(room.readMarkers, isEmpty);
      expect(controller.personalSeenEventId, isNull);

      history.complete();
      await tester.pumpAndSettle();
      expect(room.loads, [null, r'$busy-9']);
      expect(find.text('50 unread messages'), findsOneWidget);
      expect(room.readMarkers, isEmpty);
      await _unmount(tester);
    });

    testWidgets('far unread goes straight to the read marker', (tester) async {
      room.notificationCount = 50;
      await _mount(tester, client, ChatPage(roomId: room.id));
      expect(room.loads, [null, r'$busy-9']);
      expect(room.liveTimeline!.historyRequests, 0);
      expect(find.text('50 unread messages'), findsOneWidget);
      await _unmount(tester);
    });

    testWidgets('a slow search shows the newest messages and never jumps', (
      tester,
    ) async {
      room.notificationCount = 50;
      room.contextGate = Completer<void>();
      await _mount(tester, client, ChatPage(roomId: room.id));
      final controller = tester.state<ChatController>(
        find.byType(ChatPageWithRoom),
      );
      final live = controller.timeline;
      expect(room.loads, [null, r'$busy-9']);
      await tester.pump(ChatController.markerSearchLimit);
      await tester.pumpAndSettle();
      expect(controller.timelineHold.value, isFalse);
      expect(controller.scrollUpBannerEventId, r'$busy-9');
      expect(find.text('Fictional message 59'), findsOneWidget);

      // The late answer is dropped.
      room.contextGate!.complete();
      await tester.pumpAndSettle();
      expect(controller.timeline, same(live));
      expect(controller.scrollController.position.pixels, 0);
      await _unmount(tester);
    });

    /// Opens the chat with receipts on and lets the marker search run out.
    Future<ChatController> giveUp(WidgetTester tester) async {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.binding.setSurfaceSize(const Size(400, 700));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await AppSettings.personalIncognito.setItem(false);
      addTearDown(() => AppSettings.personalIncognito.setItem(true));
      await _mount(tester, client, ChatPage(roomId: room.id));
      await tester.pump(ChatController.markerSearchLimit);
      await tester.pumpAndSettle();
      final controller = tester.state<ChatController>(
        find.byType(ChatPageWithRoom),
      );
      expect(controller.timelineHold.value, isFalse);
      expect(controller.scrollUpBannerEventId, r'$busy-9');
      return controller;
    }

    testWidgets('a given-up search marks nothing read until the user scrolls', (
      tester,
    ) async {
      room.notificationCount = 50;
      room.contextGate = Completer<void>();
      final controller = await giveUp(tester);
      // An arrival, coming back to the app and the late answer change nothing.
      controller.updateView();
      await tester.pumpAndSettle();
      controller.didChangeAppLifecycleState(AppLifecycleState.resumed);
      room.contextGate!.complete();
      await tester.pumpAndSettle();
      expect(room.readMarkers, isEmpty);
      expect(controller.personalSeenEventId, isNull);

      await tester.drag(find.byType(ListView).first, const Offset(0, 300));
      await tester.pumpAndSettle();
      expect(room.readMarkers, isEmpty);
      await tester.drag(find.byType(ListView).first, const Offset(0, -3000));
      await tester.pumpAndSettle();
      expect(controller.scrollController.position.pixels, 0);
      expect(room.readMarkers, contains(r'$busy-59'));
      await _unmount(tester);
    });

    testWidgets('a search that fails offline marks nothing read either', (
      tester,
    ) async {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.binding.setSurfaceSize(const Size(400, 700));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await AppSettings.personalIncognito.setItem(false);
      addTearDown(() => AppSettings.personalIncognito.setItem(true));
      final history = Completer<void>();
      room.historyGate = history.future;
      await _mount(tester, client, ChatPage(roomId: room.id));
      history.completeError(StateError('fixture offline'));
      await tester.pumpAndSettle();
      final controller = tester.state<ChatController>(
        find.byType(ChatPageWithRoom),
      );
      expect(controller.timelineHold.value, isFalse);
      expect(controller.scrollUpBannerEventId, r'$busy-9');
      controller.updateView();
      await tester.pumpAndSettle();
      expect(room.readMarkers, isEmpty);
      await _unmount(tester);
    });

    testWidgets('sending after a given-up search marks read again', (
      tester,
    ) async {
      room.notificationCount = 50;
      room.contextGate = Completer<void>();
      final controller = await giveUp(tester);
      expect(room.readMarkers, isEmpty);
      // By its fixed date the SDK would take it for a message left over from
      // an earlier run and mark it as failed; not without a last event.
      final last = room.lastEvent;
      room.lastEvent = null;
      final echo = room.message(
        'fictional-transaction',
        'Fictional reply',
        outgoing: true,
        minute: 60,
        status: EventStatus.sending,
      );
      room.lastEvent = last;
      final live = controller.timeline!;
      live.events.insert(0, echo);
      live.onInsert!(0);
      live.onUpdate!();
      // Not pumpAndSettle: a message being sent may keep animating.
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(room.readMarkers, isNotEmpty);
      room.contextGate!.complete();
      await _unmount(tester);
    });

    testWidgets('a given-up search records no seen position in incognito', (
      tester,
    ) async {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      room.notificationCount = 50;
      room.contextGate = Completer<void>();
      expect(AppSettings.personalIncognito.value, isTrue);
      await _mount(tester, client, ChatPage(roomId: room.id));
      await tester.pump(ChatController.markerSearchLimit);
      await tester.pumpAndSettle();
      tester.state<ChatController>(find.byType(ChatPageWithRoom)).updateView();
      await tester.pumpAndSettle();
      await _unmount(tester);

      // Reopened, it still starts at the first unread message.
      room.contextGate!.complete();
      await _mount(tester, client, ChatPage(roomId: room.id));
      expect(find.text('50 unread messages'), findsOneWidget);
      await _unmount(tester);
    });

    testWidgets('"First unread" uses the late answer of the search', (
      tester,
    ) async {
      final history = Completer<void>();
      room
        ..historyGate = history.future
        ..historyPage = room.sourceEvents.sublist(30);
      final controller = await giveUp(tester);
      final live = controller.timeline;
      history.complete();
      await tester.pumpAndSettle();
      expect(controller.scrollController.position.pixels, 0);
      expect(room.readMarkers, isEmpty);

      await tester.tap(find.byKey(const ValueKey('conversation-first-unread')));
      await tester.pumpAndSettle();
      expect(find.text('Fictional message 9'), findsOneWidget);
      expect(controller.timeline, same(live));
      expect(room.loads, [null]);
      expect(room.readMarkers, isEmpty);
      await _unmount(tester);
    });

    testWidgets('older messages load before the reader reaches the end', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(400, 700));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final long = _BusyRoom(client, '!long:example.invalid', live: 200)
        ..pageable = true;
      for (var i = 0; i < 200; i++) {
        long.message('\$long-$i', 'Fictional message $i', minute: i);
      }
      await _mount(tester, client, ChatPage(roomId: long.id));
      final scroll = tester
          .state<ChatController>(find.byType(ChatPageWithRoom))
          .scrollController;
      expect(long.timeline!.historyRequests, 0);
      final screen = scroll.position.viewportDimension;
      var ahead = double.infinity;
      while (long.timeline!.historyRequests == 0 &&
          scroll.position.extentAfter > 0) {
        ahead = scroll.position.extentAfter;
        scroll.jumpTo(
          (scroll.offset + screen / 4).clamp(
            0.0,
            scroll.position.maxScrollExtent,
          ),
        );
        await tester.pump();
      }
      expect(long.timeline!.historyRequests, 1);
      expect(ahead, greaterThan(2 * screen));
      await tester.pumpAndSettle();
      // The fixture brought nothing: no request on every scroll frame.
      scroll.jumpTo(scroll.offset + 10);
      await tester.pumpAndSettle();
      expect(long.timeline!.historyRequests, 1);
      await _unmount(tester);
    });

    testWidgets('a synced read marker rejoins live without a tap', (
      tester,
    ) async {
      await _mount(tester, client, ChatPage(roomId: room.id));
      expect(room.timeline!.canRequestFuture, isTrue);
      room.roomAccountData['m.fully_read'] = BasicEvent(
        type: 'm.fully_read',
        content: {'event_id': r'$busy-55'},
      );
      client.onSync.add(
        SyncUpdate(
          nextBatch: 'fresh',
          rooms: RoomsUpdate(join: {room.id: JoinedRoomUpdate()}),
        ),
      );
      await tester.pumpAndSettle();
      expect(room.timeline!.allowNewEvent, isTrue);
      expect(room.loads, [null, r'$busy-9', null]);
      expect(find.text('4 unread messages'), findsOneWidget);
      await _unmount(tester);
    });

    testWidgets('a visible newer edge pages without a gesture', (tester) async {
      await tester.binding.setSurfaceSize(const Size(400, 12000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await _mount(tester, client, ChatPage(roomId: room.id));
      expect(room.timeline!.futureRequests, 1);
      // The fixture returns the same cursor. Rebuilds must not spin.
      await tester.pump(const Duration(seconds: 2));
      expect(room.timeline!.futureRequests, 1);
      await _unmount(tester);
    });

    testWidgets('a failed context keeps the chat usable and marks it read', (
      tester,
    ) async {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      // Receipts are on (incognito, the default, never sends them).
      await AppSettings.personalIncognito.setItem(false);
      addTearDown(() => AppSettings.personalIncognito.setItem(true));
      room.contextFailure = const SocketException('fixture offline');
      await _mount(tester, client, ChatPage(roomId: room.id));
      final controller = tester.state<ChatController>(
        find.byType(ChatPageWithRoom),
      );
      // The live timeline stays, the Notion button offers the way up.
      expect(controller.scrollUpBannerEventId, r'$busy-9');
      expect(
        find.byKey(const ValueKey('conversation-first-unread')),
        findsOneWidget,
      );
      expect(find.text('Jump to last read message'), findsNothing);
      // At the newest message the read marker is set (FluffyChat held it
      // back while its banner showed).
      expect(room.readMarkers, isNotEmpty);
      await _unmount(tester);
    });

    testWidgets('incognito reopens at the newest message this device showed', (
      tester,
    ) async {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.binding.setSurfaceSize(const Size(400, 700));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      expect(AppSettings.personalIncognito.value, isTrue);
      await _mount(tester, client, ChatPage(roomId: room.id));
      var controller = tester.state<ChatController>(
        find.byType(ChatPageWithRoom),
      );
      expect(room.loads, [null, r'$busy-9']);
      // Down to the newest message (the jump button: unread, then newest).
      for (var i = 0; i < 3 && controller.jumpButtonVisible.value; i++) {
        final down = controller.scrollDown();
        await tester.pumpAndSettle();
        await down;
      }
      expect(controller.timeline!.allowNewEvent, isTrue);
      expect(controller.jumpButtonVisible.value, isFalse);
      controller.setReadMarker();
      await tester.pumpAndSettle();
      await _unmount(tester);
      // Incognito sent nothing: the server's marker stays on $busy-9.
      expect(room.readMarkers, isEmpty);
      expect(room.fullyRead, r'$busy-9');

      room.loads.clear();
      await _mount(tester, client, ChatPage(roomId: room.id));
      controller = tester.state<ChatController>(find.byType(ChatPageWithRoom));
      // Opens on the live timeline at the bottom: no context, no jump.
      expect(room.loads, [null]);
      expect(controller.readMarkerEventId, isEmpty);
      expect(controller.timeline!.allowNewEvent, isTrue);
      expect(controller.jumpButtonVisible.value, isFalse);
      expect(find.textContaining('unread message'), findsNothing);

      // A new message after that: the divider sits above it.
      room.message(r'$busy-60', 'Fictional message 60', minute: 60);
      room.lastEvent = room.sourceEvents.first;
      await _unmount(tester);
      room.loads.clear();
      await _mount(tester, client, ChatPage(roomId: room.id));
      controller = tester.state<ChatController>(find.byType(ChatPageWithRoom));
      expect(room.loads, [null]);
      expect(controller.readMarkerEventId, r'$busy-59');
      expect(find.text('1 unread message'), findsOneWidget);
      expect(controller.timeline!.allowNewEvent, isTrue);
      expect(room.readMarkers, isEmpty);
      await _unmount(tester);
    });

    testWidgets('a context with nothing unread from others is not kept', (
      tester,
    ) async {
      // Anna replied in a thread to the last message read: the read marker
      // is the thread root, everything after it in the chat is from the
      // owner (and the thread reply has no row in the chat).
      final owner = _BusyRoom(client, '!thread:example.invalid');
      for (var i = 0; i < 60; i++) {
        owner.message(
          '\$own-$i',
          'Fictional message $i',
          outgoing: i >= 10,
          minute: i % 60,
        );
      }
      owner.message(
        r'$thread-reply',
        'Fictional thread reply',
        minute: 59,
        content: {
          'msgtype': MessageTypes.Text,
          'body': 'Fictional thread reply',
          'm.relates_to': {
            'rel_type': RelationshipTypes.thread,
            'event_id': r'$own-9',
          },
        },
      );
      owner.lastEvent = owner.sourceEvents.first;
      owner.roomAccountData['m.fully_read'] = BasicEvent(
        type: 'm.fully_read',
        content: {'event_id': r'$own-9'},
      );
      await _mount(tester, client, ChatPage(roomId: owner.id));
      final controller = tester.state<ChatController>(
        find.byType(ChatPageWithRoom),
      );
      // The context was tried beside the live timeline, which stayed.
      expect(owner.loads, [null, r'$own-9']);
      expect(controller.timeline!.allowNewEvent, isTrue);
      expect(controller.jumpButtonVisible.value, isFalse);
      expect(controller.timelineHold.value, isFalse);
      expect(controller.scrollUpBannerEventId, isNull);
      expect(find.text('Fictional message 59'), findsOneWidget);
      await _unmount(tester);
    });

    testWidgets('editing an own message keeps the live timeline', (
      tester,
    ) async {
      final own = room.message(
        r'$busy-60',
        'Fictional own message',
        outgoing: true,
        minute: 59,
      );
      room.lastEvent = own;
      await _mount(tester, client, ChatPage(roomId: room.id));
      final controller = tester.state<ChatController>(
        find.byType(ChatPageWithRoom),
      );
      expect(room.loads, [null]);
      final timeline = controller.timeline;
      controller.editEventAction(
        controller.timeline!.events.firstWhere((e) => e.eventId == own.eventId),
      );
      await tester.pumpAndSettle();
      expect(controller.editEvent?.eventId, own.eventId);
      // No reload at the read marker ($busy-9): same timeline, no jump.
      expect(room.loads, [null]);
      expect(controller.timeline, same(timeline));
      expect(controller.timeline!.allowNewEvent, isTrue);
      expect(controller.jumpButtonVisible.value, isFalse);
      await _unmount(tester);
    });
  });

  group('FX-10 merged chat', () {
    testWidgets('opens with the unread divider under the header', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(400, 700));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final a = ConversationRoom(client, '!merged-a:example.invalid');
      final b = ConversationRoom(
        client,
        '!merged-b:example.invalid',
        network: 'messenger',
      );
      for (var i = 0; i < 40; i++) {
        a.message('\$a-$i', 'Fictional merged $i', minute: i);
      }
      b.message(r'$b-0', 'Messenger fictional', minute: 0);
      a.lastEvent = a.sourceEvents.first;
      a.roomAccountData['m.fully_read'] = BasicEvent(
        type: 'm.fully_read',
        content: {'event_id': r'$a-9'},
      );
      final group = PersonGroup(
        id: 'merged-person',
        name: 'Anna',
        members: [personal.ref(a), personal.ref(b)],
        defaultRoomId: a.id,
      );
      await _mount(
        tester,
        client,
        MergedChatPage(personal: personal, group: group),
      );
      final divider = find.text('30 unread messages');
      expect(divider, findsOneWidget);
      final header = tester.getBottomLeft(find.byType(AppBar)).dy;
      final top = tester.getTopLeft(divider).dy;
      expect(top, greaterThan(header));
      expect(top, lessThan(header + 48));
      // The jump button counts what is below.
      expect(find.text('30'), findsOneWidget);
      await _unmount(tester);
    });
  });

  testWidgets('a merged chat reads nothing while it is being positioned', (
    tester,
  ) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.binding.setSurfaceSize(const Size(400, 700));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final a = ConversationRoom(client, '!position-a:example.invalid');
    final b = ConversationRoom(
      client,
      '!position-b:example.invalid',
      network: 'messenger',
    );
    for (var i = 0; i < 40; i++) {
      a.message('\$a-$i', 'Fictional merged $i', minute: i);
    }
    b.message(r'$b-0', 'Messenger fictional', minute: 0);
    a.lastEvent = a.sourceEvents.first;
    a.roomAccountData['m.fully_read'] = BasicEvent(
      type: 'm.fully_read',
      content: {'event_id': r'$a-9'},
    );
    await _mount(
      tester,
      client,
      MergedChatPage(
        personal: personal,
        group: PersonGroup(
          id: 'positioned-person',
          name: 'Anna',
          members: [personal.ref(a), personal.ref(b)],
          defaultRoomId: a.id,
        ),
      ),
    );
    expect(find.text('30 unread messages'), findsOneWidget);
    expect(find.text('Fictional merged 39'), findsNothing);
    // The newest message was laid out, invisible, before the list moved up.
    expect(PersonalPrivacy.frozenReadCutoff(a), isNotNull);
    expect(PersonalPrivacy.frozenReadCutoff(a), isNot(r'$a-39'));
    await _unmount(tester);
  });

  group('FX-11 unread mentions', () {
    test('oldest unread highlighted message first, skipping handled', () {
      final room = ConversationRoom(client, '!mentions:example.invalid');
      for (var i = 0; i < 10; i++) {
        room.message(
          '\$m-$i',
          i.isOdd ? 'hey @owner $i' : 'plain $i',
          minute: i,
        );
      }
      room.message(r'$own', '@owner own', outgoing: true, minute: 11);
      final rows = room.sourceEvents;
      bool mention(Event e) => e.body.contains('@owner');
      // Rows are newest first; the marker row is "plain 4".
      final marker = rows.indexWhere((e) => e.eventId == r'$m-4');
      final unread = conversationUnreadMentions(
        rows,
        marker,
        highlighted: mention,
      );
      expect(unread.map((e) => e.eventId), [r'$m-5', r'$m-7', r'$m-9']);
      expect(
        conversationUnreadMentions(
          rows,
          marker,
          highlighted: mention,
          handled: {r'$m-5'},
        ).first.eventId,
        r'$m-7',
      );
      // Marker not loaded: every loaded row counts.
      expect(
        conversationUnreadMentions(rows, -1, highlighted: mention),
        hasLength(5),
      );
    });

    testWidgets('the @ button counts the server highlights minus visits', (
      tester,
    ) async {
      final room = ConversationRoom(client, '!at:example.invalid')
        ..highlightCount = 2;
      final handled = ValueNotifier(0);
      addTearDown(handled.dispose);
      var taps = 0;
      await tester.pumpWidget(
        MaterialApp(
          theme: NotionTheme.build(Brightness.dark),
          home: Scaffold(
            body: Center(
              child: ConversationMentionButton(
                rooms: [room],
                handled: handled,
                onPressed: () => taps++,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('2'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('conversation-mention')));
      expect(taps, 1);
      handled.value = 1;
      await tester.pumpAndSettle();
      expect(find.text('1'), findsOneWidget);
      handled.value = 2;
      await tester.pumpAndSettle();
      expect(conversationMentionCount([room], 2), 0);
      expect(
        tester
            .widget<ExcludeSemantics>(
              find
                  .ancestor(
                    of: find.byType(NotionSizeReveal),
                    matching: find.byType(ExcludeSemantics),
                  )
                  .first,
            )
            .excluding,
        isTrue,
      );
    });
  });

  group('FX-11 jump to date', () {
    test('the oldest row on or after the day', () {
      final room = ConversationRoom(client, '!days:example.invalid');
      _at(room, r'$d1', 'one', DateTime(2026, 10, 1, 9));
      _at(room, r'$d3a', 'three a', DateTime(2026, 10, 3, 8));
      _at(room, r'$d3b', 'three b', DateTime(2026, 10, 3, 20));
      _at(room, r'$d5', 'five', DateTime(2026, 10, 5, 12));
      final rows = room.sourceEvents;
      String? on(DateTime day) {
        final i = conversationRowForDay(rows, day);
        return i < 0 ? null : rows[i].eventId;
      }

      expect(on(DateTime(2026, 10, 3)), r'$d3a');
      // A day without messages lands on the next one.
      expect(on(DateTime(2026, 10, 4)), r'$d5');
      expect(on(DateTime(2026, 9, 1)), r'$d1');
      expect(on(DateTime(2026, 10, 6)), isNull);
      expect(conversationRowsReachDay(rows, DateTime(2026, 10, 3)), isTrue);
      expect(conversationRowsReachDay(rows, DateTime(2026, 10, 1)), isFalse);
    });

    testWidgets('a picked day puts its first message under the header', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(400, 700));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final room = ConversationRoom(client, '!jump-days:example.invalid');
      for (var day = 1; day <= 6; day++) {
        for (var i = 0; i < 6; i++) {
          _at(
            room,
            '\$day$day-$i',
            'Day $day message $i',
            DateTime(2026, 10, day, 9, i),
          );
        }
      }
      await _mount(tester, client, ChatPage(roomId: room.id));
      final controller = tester.state<ChatController>(
        find.byType(ChatPageWithRoom),
      );
      expect(controller.scrollController.position.pixels, 0);
      // The jump waits for frames; the tester pumps them.
      var done = false;
      controller
          .jumpToDay(DateTime(2026, 10, 2))
          .whenComplete(() => done = true);
      for (var i = 0; i < 60 && !done; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(done, isTrue);
      await tester.pumpAndSettle();
      // Taken from the loaded rows: no snackbar about a missing day.
      expect(find.text('Couldn’t load messages from that day.'), findsNothing);
      final header = tester.getBottomLeft(find.byType(AppBar)).dy;
      final first = tester.getTopLeft(find.text('Day 2 message 0')).dy;
      expect(first, greaterThan(header));
      expect(first, lessThan(header + 96));
      await _unmount(tester);
    });

    testWidgets('the Notion date picker returns the tapped day', (
      tester,
    ) async {
      DateTime? picked;
      await tester.pumpWidget(
        MaterialApp(
          theme: NotionTheme.build(Brightness.dark),
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () async => picked = await showNotionDatePicker(
                  context: context,
                  initialDate: DateTime(2026, 10, 16),
                  firstDate: DateTime(2026),
                  lastDate: DateTime(2026, 10, 23),
                ),
                child: const Text('Pick'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Pick'));
      await tester.pumpAndSettle();
      expect(find.text('Jump to date'), findsOneWidget);
      await tester.tap(find.text('12'));
      await tester.pumpAndSettle();
      expect(picked, DateTime(2026, 10, 12));
      expect(find.text('Jump to date'), findsNothing);
    });
  });
}
