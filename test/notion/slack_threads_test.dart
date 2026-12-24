// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:chatloom/config/setting_keys.dart';
import 'package:chatloom/l10n/l10n.dart';
import 'package:chatloom/pages/chat/chat.dart';
import 'package:chatloom/pages/chat/chat_thread_card.dart';
import 'package:chatloom/pages/chat/chat_thread_data.dart';
import 'package:chatloom/pages/chat/chat_thread_divider.dart';
import 'package:chatloom/pages/chat/conversation_message_actions.dart';
import 'package:chatloom/pages/chat/conversation_navigation.dart';
import 'package:chatloom/personal/capabilities.dart';
import 'package:chatloom/personal/personal_client.dart';
import 'package:chatloom/personal/privacy.dart';
import 'package:chatloom/ui/notion/notion_theme.dart';
import 'package:chatloom/utils/matrix_sdk_extensions/filtered_timeline_extension.dart';
import 'package:chatloom/widgets/matrix.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';
import 'package:provider/provider.dart';

import '../perf/perf_fixtures.dart';
import 'conversation_test_support.dart';

const _rootId = r'$root';
const _olderId = r'$older';
const _newerId = r'$newer';
const _frame = Key('slack-thread-golden');

Event _reply(
  Room room,
  String id,
  String label,
  int minute, {
  String sender = '@anna:example.invalid',
  bool broadcast = false,
}) => Event(
  room: room,
  eventId: id,
  type: EventTypes.Message,
  senderId: sender,
  originServerTs: DateTime.utc(2026, 10, 16, 16, minute),
  status: EventStatus.synced,
  content: {
    'msgtype': MessageTypes.Text,
    'body': label,
    'm.relates_to': {'rel_type': RelationshipTypes.thread, 'event_id': _rootId},
    if (broadcast) 'com.beeper.broadcast_outside_thread': true,
  },
);

({PerfClient client, PerfRoom room, Event root, Event other}) _fixture({
  int history = 0,
}) {
  final fixture = perfConversation(events: history);
  final room = fixture.room;
  room.state(bridgeFeaturesEventType, {
    // As mautrix-slack declares it: a complete value (with `id`) that leaves
    // `reply` out, which means "not supported".
    'id': 'fi.mau.slack.capabilities.fixture',
    'thread': 2,
  }, key: 'fixture');
  room.state(EventTypes.RoomName, {'name': 'Project channel'});
  final other = room.message(r'$other', 'Another topic', minute: 399);
  final root = room.message(_rootId, 'Prepare the release notes', minute: 400);
  final older = _reply(room, _olderId, 'I have a first draft', 401);
  final newer = _reply(
    room,
    _newerId,
    'I can review it today',
    402,
    sender: fixture.client.userID,
    broadcast: true,
  );
  final latest = _reply(
    room,
    r'$latest',
    'I will share it this afternoon',
    403,
  );
  room.sourceEvents.insertAll(0, [latest, newer, older]);
  room.receiptState.byThread[_rootId] = LatestReceiptStateForTimeline.empty()
    ..latestOwnReceipt = LatestReceiptStateData(_olderId, 0);
  return (client: fixture.client, room: room, root: root, other: other);
}

Future<ChatController> _mount(
  WidgetTester tester,
  ({PerfClient client, PerfRoom room, Event root, Event other}) fixture, {
  Brightness brightness = Brightness.dark,
  double width = 390,
  double scale = 1,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = Size(width, 760);
  tester.platformDispatcher.textScaleFactorTestValue = scale;
  addTearDown(tester.view.reset);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  final matrix = ConversationMatrix(fixture.client, AppSettings.store);
  await tester.pumpWidget(
    RepaintBoundary(
      key: _frame,
      child: Provider<MatrixState>.value(
        value: matrix,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          locale: const Locale('en'),
          theme: NotionTheme.build(brightness),
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          home: ChatPage(roomId: fixture.room.id),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return tester.state<ChatController>(find.byType(ChatPageWithRoom));
}

class _ReceiptClient extends PerfClient {
  final receipts = <(ReceiptType, String, String?)>[];

  @override
  Future<void> postReceipt(
    String roomId,
    ReceiptType receiptType,
    String eventId, {
    String? threadId,
  }) async => receipts.add((receiptType, eventId, threadId));
}

void main() {
  setUpAll(() async {
    await initPerfSettings();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final name in ['connectivity', 'connectivity_status']) {
      messenger.setMockMethodCallHandler(
        MethodChannel('dev.fluttercommunity.plus/$name'),
        (call) async => call.method == 'check' ? ['wifi'] : null,
      );
    }
    final fonts = FontLoader('Roboto');
    for (final name in ['Regular', 'Medium', 'Bold']) {
      fonts.addFont(rootBundle.load('assets/notion/fonts/Roboto-$name.ttf'));
    }
    await fonts.load();
  });

  test(
    'broadcast replies appear in both scopes and normal replies only in their thread',
    () {
      final fixture = _fixture();
      final events = fixture.room.sourceEvents;
      expect(events.filterByVisibleInGui().map((e) => e.eventId), [
        _newerId,
        _rootId,
        fixture.other.eventId,
      ]);
      expect(
        events.filterByVisibleInGui(threadId: _rootId).map((e) => e.eventId),
        [r'$latest', _newerId, _olderId, _rootId],
      );
    },
  );

  test(
    'card uses chronological, unique replies, recent people and a scoped receipt',
    () {
      final fixture = _fixture();
      final events = fixture.room.sourceEvents;
      final newest = events.first;
      final replies = orderedThreadReplies([
        ...events.reversed,
        newest,
      ], _rootId);
      final data = ChatThreadData.fromReplies(
        fixture.root,
        replies,
        ownReceiptId: _olderId,
        live: true,
      );
      expect(data.count, 3);
      expect(data.repliers.map((e) => e.eventId), [r'$latest', _newerId]);
      expect(data.lastReplyAt, newest.originServerTs);
      expect(data.unreadCount, 1);
      expect(data.firstUnreadId, newest.eventId);
      fixture.root.unsigned = {
        'm.relations': {
          RelationshipTypes.thread: {'count': 8},
        },
      };
      final partial = ChatThreadData.fromReplies(
        fixture.root,
        replies,
        ownReceiptId: _olderId,
        live: true,
      );
      expect(partial.count, 8);
      expect(partial.unreadCount, 0);
      expect(partial.firstUnreadId, isNull);
    },
  );

  test('incognito sends no thread read receipt', () async {
    final client = _ReceiptClient();
    final room = Room(id: '!thread:example.invalid', client: client);
    final incognito = AppSettings.personalIncognito.value;
    final public = AppSettings.sendPublicReadReceipts.value;
    addTearDown(() async {
      await AppSettings.personalIncognito.setItem(incognito);
      await AppSettings.sendPublicReadReceipts.setItem(public);
    });
    await AppSettings.sendPublicReadReceipts.setItem(true);
    await AppSettings.personalIncognito.setItem(true);
    await PersonalPrivacy.markThreadRead(room, _rootId, _newerId);
    expect(client.receipts, isEmpty);
    await AppSettings.personalIncognito.setItem(false);
    await PersonalPrivacy.markThreadRead(room, _rootId, _newerId);
    expect(client.receipts, [(ReceiptType.mRead, _newerId, _rootId)]);
    await AppSettings.sendPublicReadReceipts.setItem(false);
    await PersonalPrivacy.markThreadRead(room, _rootId, _newerId);
    expect(client.receipts.last.$1, ReceiptType.mReadPrivate);
  });

  testWidgets(
    'reply routing, thread draft isolation, back and channel scroll',
    (tester) async {
      final fixture = _fixture(history: 70);
      final chat = await _mount(tester, fixture);
      chat.scrollController.jumpTo(120);
      await tester.pumpAndSettle();
      final position = chat.scrollController.offset;
      chat.sendController.text = 'Channel draft';
      chat.onInputBarChanged(chat.sendController.text);
      expect(
        ConversationMessageActions.threadOnlyReplies(fixture.room),
        isTrue,
      );
      chat.replyAction(replyTo: fixture.root);
      await tester.pumpAndSettle();
      expect(chat.activeThreadId, _rootId);
      expect(chat.inputFocus.hasFocus, isTrue);
      expect(chat.sendController.text, isEmpty);
      chat.sendController.text = 'Thread draft';
      chat.onInputBarChanged(chat.sendController.text);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(chat.activeThreadId, isNull);
      expect(chat.scrollController.offset, closeTo(position, 0.1));
      expect(chat.sendController.text, 'Channel draft');
      expect(
        await PersonalClient.of(fixture.client).loadDraft(fixture.room),
        'Channel draft',
      );
      chat.enterThread(fixture.other.eventId);
      await tester.pumpAndSettle();
      expect(chat.sendController.text, isEmpty);
      chat.enterThread(_rootId);
      await tester.pumpAndSettle();
      expect(chat.sendController.text, 'Thread draft');
      await tester.tap(find.byTooltip('Back to main chat'));
      await tester.pumpAndSettle();
      expect(chat.sendController.text, 'Channel draft');
      fixture.room.state(bridgeFeaturesEventType, {
        'thread': 2,
        'reply': 2,
      }, key: 'fixture');
      chat.replyAction(replyTo: fixture.root);
      await tester.pumpAndSettle();
      expect(chat.activeThreadId, isNull);
      expect(chat.replyEvent, fixture.root);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  for (final brightness in Brightness.values) {
    testWidgets('thread card and open thread in ${brightness.name}', (
      tester,
    ) async {
      final fixture = _fixture();
      final chat = await _mount(tester, fixture, brightness: brightness);
      chat.inputFocus.unfocus();
      await tester.pumpAndSettle();
      expect(find.byType(ChatThreadCard), findsOneWidget);
      expect(
        find.text('Replied to a thread: Prepare the release notes'),
        findsOneWidget,
      );
      await expectLater(
        find.byKey(_frame),
        matchesGoldenFile(
          'goldens/primitives/slack-thread-card-${brightness.name}.png',
        ),
      );
      await tester.tap(find.byType(ChatThreadCard));
      await tester.pumpAndSettle();
      expect(find.text('Thread'), findsOneWidget);
      expect(find.text('Project channel'), findsOneWidget);
      expect(find.text('Reply in thread'), findsOneWidget);
      final rootY = tester
          .getTopLeft(find.text('Prepare the release notes'))
          .dy;
      final repliesY = tester.getTopLeft(find.text('3 replies')).dy;
      final olderY = tester.getTopLeft(find.text('I have a first draft')).dy;
      final newerY = tester.getTopLeft(find.text('I can review it today')).dy;
      final unreadY = tester.getTopLeft(find.text('New')).dy;
      final newestY = tester
          .getTopLeft(find.text('I will share it this afternoon'))
          .dy;
      expect(
        [rootY, repliesY, olderY, newerY, unreadY, newestY],
        orderedEquals(
          [rootY, repliesY, olderY, newerY, unreadY, newestY]..sort(),
        ),
      );
      expect(find.byType(ChatThreadDivider), findsNWidgets(2));
      await expectLater(
        find.byKey(_frame),
        matchesGoldenFile(
          'goldens/primitives/slack-thread-open-${brightness.name}.png',
        ),
      );
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('a broadcast names its thread and its sender in a group chat', (
    tester,
  ) async {
    final fixture = _fixture();
    fixture.room.sourceEvents.insertAll(0, [
      _reply(
        fixture.room,
        r'$second',
        'Also for the channel',
        405,
        broadcast: true,
      ),
      fixture.room.message(r'$before', 'Same sender just before', minute: 404),
    ]);
    final chat = await _mount(tester, fixture);
    expect(
      find.text('Replied to a thread: Prepare the release notes'),
      findsNWidgets(2),
    );
    await tester.tap(
      find.text('Replied to a thread: Prepare the release notes').last,
    );
    await tester.pumpAndSettle();
    expect(chat.activeThreadId, _rootId);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a jump to a reply only its thread shows opens the thread', (
    tester,
  ) async {
    final fixture = _fixture();
    final chat = await _mount(tester, fixture);
    final reply = fixture.room.sourceEvents.firstWhere(
      (event) => event.eventId == r'$latest',
    );
    expect(ConversationJumpTargets.open(chat.context, reply), isTrue);
    await tester.pumpAndSettle();
    expect(chat.activeThreadId, _rootId);
    expect(find.text('I will share it this afternoon'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('thread card fits at 320 dp and double text size', (
    tester,
  ) async {
    await _mount(tester, _fixture(), width: 320, scale: 2);
    expect(find.byType(ChatThreadCard), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.tap(find.byType(ChatThreadCard));
    await tester.pumpAndSettle();
    expect(find.text('Thread'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
