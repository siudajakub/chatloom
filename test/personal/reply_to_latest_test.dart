// SPDX-License-Identifier: AGPL-3.0-or-later
// ⌘R: which message a reply to "the latest" quotes. Fictional rooms.
import 'package:chatloom/pages/chat/reply_to_latest.dart';
import 'package:chatloom/personal/own_sender.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:personal_core/bridge_capabilities.dart';

import '../notion/conversation_test_support.dart';

void main() {
  late ConversationRoom room;
  setUp(
    () =>
        room = ConversationRoom(ConversationClient(), '!reply:example.invalid'),
  );

  tearDown(() => OwnSenderResolver.of(room.client).dispose());

  String? latest({bool strict = false}) =>
      latestMessageToReply(room.sourceEvents, strict: strict)?.eventId;

  test('the newest message somebody else sent, in both kinds of chat', () {
    expect(latest(), isNull);
    room.message(r'$old', 'Earlier');
    room.message(r'$new', 'Newest from Anna', minute: 41);
    room.message(r'$own', 'My answer', outgoing: true, minute: 42);
    room.sourceEvents.insert(
      0,
      Event(
        room: room,
        eventId: r'$topic',
        type: EventTypes.RoomTopic,
        stateKey: '',
        senderId: '@anna:example.invalid',
        originServerTs: DateTime.utc(2026, 10, 16, 17),
        content: {'topic': 'Fictional topic'},
      ),
    );
    expect(latest(), r'$new');
    expect(latest(strict: true), r'$new');
  });

  test('nothing where the network refuses replies', () {
    room
      ..message(r'$new', 'Newest from Anna')
      ..state(bridgeFeaturesEventType, {'reply': -2}, key: 'fixture');
    expect(latest(), isNull);
    expect(latest(strict: true), isNull);
  });
}
