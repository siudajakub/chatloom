// SPDX-License-Identifier: AGPL-3.0-or-later
// Setting the disappearing-message timer: only what the bridge declares,
// said to change the chat for everyone, put back when refused. Fictional.
import 'package:chatloom/personal/capabilities.dart';
import 'package:chatloom/personal/disappearing_timer.dart';
import 'package:chatloom/personal/message_delivery.dart';
import 'package:chatloom/personal/network_rejections.dart';
import 'package:chatloom/personal/ui/disappearing_timer_sheet.dart';
import 'package:chatloom/ui/notion/notion.dart';
import 'package:chatloom/ui/notion/notion_theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';
import 'package:personal_core/bridge_capabilities.dart';
import 'package:personal_core/personal_core.dart';

import '../notion/conversation_test_support.dart';

const _bot = '@bridgebot:example.invalid';
const _day = 86400000;

class _Client extends ConversationClient {
  final writes = <(String, String, Map<String, Object?>)>[];
  @override
  Future<String> setRoomStateWithKey(
    String roomId,
    String eventType,
    String stateKey,
    Map<String, Object?> body,
  ) async {
    writes.add((roomId, eventType, body));
    return '\$write-${writes.length}';
  }
}

class _Room extends ConversationRoom {
  final lookup = <String, Event>{};
  _Room(super.client, super.id, {super.network, List<int>? timers = _whatsApp})
    : super() {
    state('m.bridge', {
      'protocol': {'id': 'whatsapp'},
      'bridgebot': _bot,
    }, key: 'fixture');
    state(bridgeFeaturesEventType, {
      'id': 'fixture.capabilities',
      'state': {
        beeperDisappearingTimerKey: {'level': 2},
      },
      'disappearing_timer': {
        'types': ['after_send'],
        'timers': ?timers,
      },
    }, key: 'fixture');
  }
  static const _whatsApp = [_day, 7 * _day, 90 * _day];

  @override
  Future<Event?> getEventById(String eventID) async => lookup[eventID];
}

void main() {
  late _Client client;
  setUp(() => client = _Client());

  test('offers exactly what the bridge declares', () {
    final room = _Room(client, '!wa:example.invalid');
    expect(disappearingChoices(room), [
      for (final days in [1, 7, 90])
        (type: 'after_send', timer: Duration(days: days)),
    ]);
    // Any duration: a few common ones.
    expect(
      disappearingChoices(_Room(client, '!any:example.invalid', timers: null)),
      isNotEmpty,
    );
    expect(
      disappearingChoices(_Room(client, '!none:example.invalid', timers: [])),
      isEmpty,
    );
  });

  test('nothing where the bridge is silent or the account may not', () {
    // Undeclared (another network, plain Matrix): unknown is not allowed.
    expect(
      canSetDisappearingTimer(ConversationRoom(client, '!x:example.invalid')),
      isFalse,
    );
    final room = _Room(client, '!group:example.invalid')
      ..state(EventTypes.RoomPowerLevels, {
        'users': {client.userID: 0},
        'state_default': 50,
      });
    expect(canSetDisappearingTimer(room), isFalse);
  });

  test('writes the bridge format and refuses anything undeclared', () async {
    final room = _Room(client, '!wa:example.invalid');
    await setDisappearingTimer(room, (
      type: 'after_send',
      timer: const Duration(days: 7),
    ));
    await setDisappearingTimer(room, null);
    expect(client.writes.map((w) => (w.$1, w.$2)).toSet(), {
      (room.id, beeperDisappearingTimerKey),
    });
    expect(client.writes.first.$3, {'type': 'after_send', 'timer': 7 * _day});
    expect(client.writes.last.$3, isEmpty);
    expect(
      disappearingTimerState(client.writes.last.$3),
      DisappearingTimerState.off,
    );
    await expectLater(
      setDisappearingTimer(room, (
        type: 'after_send',
        timer: const Duration(hours: 1),
      )),
      throwsA(isA<PersonalCapabilityUnavailable>()),
    );
    expect(client.writes, hasLength(2));
  });

  testWidgets('says it is for everyone and writes only on the button', (
    tester,
  ) async {
    final room = _Room(
      client,
      '!wa:example.invalid',
    )..state(beeperDisappearingTimerKey, {'type': 'after_send', 'timer': _day});
    await tester.pumpWidget(
      MaterialApp(
        theme: NotionTheme.build(Brightness.dark),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => changeDisappearingTimer(context, [room]),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    NotionChoiceRow row(String key) => tester.widget(find.byKey(ValueKey(key)));
    NotionButton save() =>
        tester.widget(find.byKey(const ValueKey('timer-save')));

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.textContaining('for everyone in it'), findsOneWidget);
    expect(row('timer-86400').selected, isTrue);
    expect(row('timer-off').selected, isFalse);
    expect(save().onPressed, isNull);

    await tester.tap(find.byKey(const ValueKey('timer-604800')));
    await tester.pumpAndSettle();
    expect(client.writes, isEmpty);
    await tester.tap(find.byKey(const ValueKey('timer-save')));
    await tester.pumpAndSettle();
    expect(client.writes.single.$3['timer'], 7 * _day);
    expect(find.text('New messages disappear after 1 week'), findsOneWidget);
  });

  group('refused by the network', () {
    late _Room room;
    late List<String> notices;
    late NetworkRejectionWatcher watcher;
    setUp(() {
      room = _Room(client, '!wa:example.invalid');
      notices = [];
      watcher = NetworkRejectionWatcher(
        client,
        rooms: () => {room.id},
        notify: notices.add,
      );
      addTearDown(watcher.dispose);
    });

    /// The room's timer event [id], as the server returns it.
    Event timer(
      String id,
      Map<String, Object?> content, {
      Map<String, Object?>? before,
      String? replaces,
    }) {
      final change = Event(
        room: room,
        eventId: id,
        type: beeperDisappearingTimerKey,
        stateKey: '',
        senderId: client.userID,
        originServerTs: DateTime.now(),
        content: content,
        unsigned: {'prev_content': ?before, 'replaces_state': ?replaces},
      );
      room
        ..setState(change)
        ..lookup[id] = change;
      return change;
    }

    Future<void> refuse(String id, {String status = 'FAIL_PERMANENT'}) =>
        watcher.handle(
          Event(
            room: room,
            eventId: '\$report-$id-$status',
            senderId: _bot,
            originServerTs: DateTime.now(),
            type: beeperMessageSendStatusType,
            content: {
              'network': 'whatsapp',
              'status': status,
              'reason': 'com.beeper.unsupported_event',
              'm.relates_to': {
                'rel_type': RelationshipTypes.reference,
                'event_id': id,
              },
            },
          ),
        );

    Map<String, Object?> days(int count) => {
      'type': 'after_send',
      'timer': count * _day,
    };

    test('every refused change is put back once, a put-back never', () async {
      timer(r'$first', days(7), before: days(1));
      await refuse(r'$first');
      await refuse(r'$first');
      expect(notices.single, contains('didn’t change the disappearing'));
      expect(client.writes.single.$3, {
        ...days(1),
        NetworkRejectionWatcher.timerRevertKey: r'$first',
      });

      // The bridge refuses the put-back too: no loop, nothing said.
      timer(r'$back', client.writes.last.$3, before: days(7));
      await refuse(r'$back');
      expect(client.writes, hasLength(1));
      expect(notices, hasLength(1));

      // Another change in the same chat.
      timer(r'$second', days(90), before: client.writes.last.$3);
      await refuse(r'$second');
      expect(client.writes, hasLength(2));
      expect(client.writes.last.$3, {
        ...days(1),
        NetworkRejectionWatcher.timerRevertKey: r'$second',
      });
      expect(notices, hasLength(2));
    });

    test('a change made on top of a refused one goes back to the real '
        'timer', () async {
      timer(r'$first', days(7), before: days(1), replaces: r'$old');
      timer(r'$second', days(90), before: days(7), replaces: r'$first');
      await refuse(r'$first');
      expect(client.writes, isEmpty);
      await refuse(r'$second');
      expect(client.writes.single.$3['timer'], _day);
    });

    test('an unclear failure changes nothing and says so', () async {
      timer(r'$first', days(7), before: days(1));
      await refuse(r'$first', status: 'FAIL_RETRIABLE');
      await refuse(r'$first', status: 'FAIL_RETRIABLE');
      expect(client.writes, isEmpty);
      expect(notices.single, contains('isn’t known whether WhatsApp'));
      // A final refusal of the same event still counts.
      await refuse(r'$first');
      expect(client.writes, hasLength(1));
      expect(notices, hasLength(2));
    });
  });
}
