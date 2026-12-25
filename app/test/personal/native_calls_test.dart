// SPDX-License-Identifier: AGPL-3.0-or-later
// Call buttons and "Open in …" for bridged one-to-one chats. Every person,
// number and bridge is fictional; the native side is a recorded fake.
import 'package:chatloom/personal/native_app/native_calls.dart';
import 'package:chatloom/personal/native_app/native_chat.dart';
import 'package:chatloom/personal/personal_hub.dart';
import 'package:chatloom/ui/notion/notion.dart';
import 'package:chatloom/ui/notion/notion_theme.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';

import '../notion/conversation_test_support.dart';

var _rooms = 0;

/// Bridged chats name their own person; none is in `m.direct`.
class _Client extends ConversationClient {
  @override
  Map<String, List<String>> get directChats => const {};
}

Room _chat(
  Client client,
  String network,
  String ghost, {
  List<String>? identifiers,
  bool dm = true,
}) {
  final bot = '@sh-${network}bot:beeper.local';
  final room = Room(
    id: '!native-${_rooms++}:example.invalid',
    client: client,
    membership: Membership.join,
    summary: RoomSummary.fromJson({
      'm.heroes': [ghost],
      'm.joined_member_count': 3,
      'm.invited_member_count': 0,
    }),
  );
  client.rooms.add(room);
  void state(String type, String key, Map<String, dynamic> content) =>
      room.setState(
        Event(
          room: room,
          type: type,
          stateKey: key,
          eventId: '\$$type-$key',
          senderId: bot,
          originServerTs: DateTime.utc(2026),
          content: content,
        ),
      );
  state('m.bridge', 'fixture', {
    'bridgebot': bot,
    'protocol': {'id': network},
    'com.beeper.room_type.v2': dm ? 'dm' : 'group',
  });
  for (final id in [client.userID!, bot, ghost]) {
    state(EventTypes.RoomMember, id, {
      'membership': 'join',
      'displayname': id == ghost ? 'Anna' : id,
      if (id == ghost) 'com.beeper.bridge.identifiers': ?identifiers,
    });
  }
  return room;
}

void main() {
  late Client client;
  setUp(() => client = _Client());

  group('NativeChat', () {
    setUp(() => NativeChat.debugSupported = true);
    tearDown(() => NativeChat.debugSupported = null);

    List<String> links(Room room) => [
      for (final link in NativeChat.of(room)!.links) '$link',
    ];

    test('WhatsApp uses the full number', () {
      const expected = [
        'whatsapp://send?phone=48600100200',
        'https://wa.me/48600100200',
      ];
      expect(
        links(
          _chat(client, 'whatsapp', '@sh-whatsapp_48600100200:beeper.local'),
        ),
        expected,
      );
      expect(
        links(
          _chat(
            client,
            'whatsapp',
            '@sh-whatsapp_lid-77:beeper.local',
            identifiers: ['tel:+48600100200'],
          ),
        ),
        expected,
      );
    });

    test('a hidden WhatsApp number offers nothing', () {
      final room = _chat(
        client,
        'whatsapp',
        '@sh-whatsapp_lid-123456789:beeper.local',
      );
      expect(NativeChat.of(room), isNull);
    });

    test('Messenger opens the app, else the website', () {
      final room = _chat(
        client,
        'facebook',
        '@sh-meta_1000200030:beeper.local',
      );
      expect(links(room), [
        'fb-messenger://user-thread/1000200030',
        'https://www.facebook.com/messages/t/1000200030',
      ]);
    });

    test('the Mac offers nothing, not even in the menu', () {
      final room = _chat(
        client,
        'whatsapp',
        '@sh-whatsapp_48600100200:beeper.local',
      );
      NativeChat.debugSupported = false;
      expect(NativeChat.of(room), isNull);
      expect(NativeChat.all([room]), isEmpty);
    });

    test('Instagram needs a clean username', () {
      Room room(String name) => _chat(
        client,
        'instagram',
        '@sh-instagram_555000:beeper.local',
        identifiers: ['instagram:$name'],
      );
      expect(links(room('anna.example')), ['https://ig.me/m/anna.example']);
      expect(NativeChat.of(room('../x?y=1')), isNull);
    });

    test('groups and other networks offer nothing', () {
      expect(
        NativeChat.of(
          _chat(
            client,
            'whatsapp',
            '@sh-whatsapp_48600100200:beeper.local',
            dm: false,
          ),
        ),
        isNull,
      );
      expect(
        NativeChat.of(
          _chat(client, 'signal', '@sh-signal_48600100200:beeper.local'),
        ),
        isNull,
      );
    });

    test('opening falls back to the website', () async {
      final chat = NativeChat.of(
        _chat(client, 'whatsapp', '@sh-whatsapp_48600100200:beeper.local'),
      )!;
      final tried = <String>[];
      expect(
        await chat.open(
          launch: (link) async {
            tried.add(link.scheme);
            if (link.scheme == 'whatsapp') {
              throw PlatformException(code: 'ACTIVITY_NOT_FOUND');
            }
            return true;
          },
        ),
        isTrue,
      );
      expect(tried, ['whatsapp', 'https']);
      expect(await chat.open(launch: (_) async => false), isFalse);
      expect('$chat', isNot(contains('48600100200')));
    });

    test('the menu names the app, and the number only for two chats', () {
      final one = _chat(
        client,
        'whatsapp',
        '@sh-whatsapp_48600100200:beeper.local',
      );
      final two = _chat(
        client,
        'whatsapp',
        '@sh-whatsapp_48600100201:beeper.local',
      );
      List<(String?, String?)> rows(List<Room> rooms) => [
        for (final entry in conversationQuickActions(
          nativeChats: NativeChat.all(rooms),
        ))
          if (entry.value?.startsWith(NativeChat.actionPrefix) ?? false)
            (entry.label, entry.subtitle),
      ];
      expect(rows([]), isEmpty);
      expect(rows([one, one]), [('Open in WhatsApp', null)]);
      expect(rows([one, two]), [
        ('Open in WhatsApp', '+48600100200'),
        ('Open in WhatsApp', '+48600100201'),
      ]);
    });
  });

  group('NativeCallButtons', () {
    final calls = <Map<Object?, Object?>>[];
    final others = <String>[];
    var canRead = true;
    var answer = 'started';

    setUp(() {
      calls.clear();
      others.clear();
      canRead = true;
      answer = 'started';
      NativeChat.debugSupported = true;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(NativeCalls.channel, (call) async {
            if (call.method == 'canReadContacts') return canRead;
            if (call.method == 'call') {
              calls.add(call.arguments as Map<Object?, Object?>);
              return answer;
            }
            others.add(call.method);
            return true;
          });
    });
    tearDown(() {
      NativeChat.debugSupported = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(NativeCalls.channel, null);
    });

    Room whatsapp([String number = '48600100200']) =>
        _chat(client, 'whatsapp', '@sh-whatsapp_$number:beeper.local');

    Future<void> pump(WidgetTester tester, List<Room> rooms) =>
        tester.pumpWidget(
          MaterialApp(
            theme: NotionTheme.build(Brightness.dark),
            home: Scaffold(
              appBar: AppBar(
                actions: [NativeCallButtons(rooms: rooms, name: 'Anna')],
              ),
            ),
          ),
        );

    final voice = find.byTooltip('Voice call in WhatsApp');
    final video = find.byTooltip('Video call in WhatsApp');
    Finder button(String label) => find.widgetWithText(NotionButton, label);

    testWidgets('a call starts only after the confirmation', (tester) async {
      await pump(tester, [whatsapp()]);
      await tester.tap(voice);
      await tester.pumpAndSettle();
      expect(find.text('Call Anna?'), findsOneWidget);
      expect(calls, isEmpty);
      await tester.tap(button('Cancel'));
      await tester.pumpAndSettle();
      expect(calls, isEmpty);

      await tester.tap(video);
      await tester.pumpAndSettle();
      expect(find.text('Video call Anna?'), findsOneWidget);
      await tester.tap(button('Video call'));
      await tester.pumpAndSettle();
      expect(calls, [
        {'number': '48600100200', 'video': true},
      ]);
    });

    testWidgets('the first call explains the contacts question', (
      tester,
    ) async {
      canRead = false;
      await pump(tester, [whatsapp()]);
      await tester.tap(voice);
      await tester.pumpAndSettle();
      expect(find.textContaining('access to contacts'), findsOneWidget);
    });

    testWidgets('the confirmation fits a small screen with large text', (
      tester,
    ) async {
      canRead = false;
      tester.view
        ..devicePixelRatio = 1
        ..physicalSize = const Size(320, 620);
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await pump(tester, [whatsapp()]);
      await tester.tap(voice);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.tap(button('Call'));
      await tester.pumpAndSettle();
      expect(calls, hasLength(1));
    });

    testWidgets('every failed start says what to do', (tester) async {
      await pump(tester, [whatsapp()]);
      for (final (result, text) in [
        ('not_in_contacts', 'Not in your contacts'),
        ('unavailable', 'The call didn’t start'),
        ('contacts_blocked', 'Allow access to contacts'),
        ('contacts_denied', 'Calls need access to contacts.'),
        ('app_missing', 'WhatsApp isn’t installed on this phone.'),
      ]) {
        answer = result;
        await tester.tap(voice);
        await tester.pumpAndSettle();
        await tester.tap(button('Call'));
        await tester.pumpAndSettle();
        expect(find.text(text), findsOneWidget, reason: result);
        if (result == 'contacts_blocked') {
          await tester.tap(button('Open settings'));
        } else if (button('Cancel').evaluate().isNotEmpty) {
          await tester.tap(button('Cancel'));
        } else {
          ScaffoldMessenger.of(tester.element(voice)).clearSnackBars();
        }
        await tester.pumpAndSettle();
      }
      expect(others, ['openSettings']);
    });

    testWidgets('two numbers ask which one', (tester) async {
      await pump(tester, [whatsapp(), whatsapp('48600100201')]);
      await tester.tap(voice);
      await tester.pumpAndSettle();
      await tester.tap(find.text('+48600100201'));
      await tester.pumpAndSettle();
      await tester.tap(button('Call'));
      await tester.pumpAndSettle();
      expect(calls.single['number'], '48600100201');
    });

    testWidgets('no buttons without a way to call', (tester) async {
      await pump(tester, [
        _chat(client, 'facebook', '@sh-meta_1000200030:beeper.local'),
      ]);
      expect(find.byType(NotionIconButton), findsNothing);
      NativeChat.debugSupported = false;
      await pump(tester, [whatsapp()]);
      expect(find.byType(NotionIconButton), findsNothing);
    });
  });
}
