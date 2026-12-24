// SPDX-License-Identifier: AGPL-3.0-or-later
// Root cause of "The other party is currently not logged in" on shares into
// a freshly opened bridged chat: the synchronous check read a ghost without
// devices before the bridge bot's member event was loaded.
import 'package:chatloom/utils/other_party_can_receive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import '../../notion/conversation_test_support.dart';

const _bot = '@fictionalbot:example.invalid';

class _LazyRoom extends ConversationRoom {
  _LazyRoom(super.client, super.id);
  int loads = 0;
  Object? failure;

  @override
  Future<List<User>> requestParticipants([
    List<Membership> membershipFilter = const [
      Membership.join,
      Membership.invite,
      Membership.knock,
    ],
    bool suppressWarning = false,
    bool? cache,
    bool enforceFetchFromServer = false,
  ]) async {
    loads++;
    if (failure != null) throw failure!;
    // The member list from the server: one more member, with devices.
    state(EventTypes.RoomMember, {'membership': 'join'}, key: _bot);
    return getParticipants();
  }
}

void main() {
  _LazyRoom encryptedRoom(ConversationClient client, {bool bridged = false}) {
    final room = _LazyRoom(client, '!encrypted:example.invalid');
    if (!bridged) room.states.remove('m.bridge');
    room.state(EventTypes.Encryption, {
      'algorithm': AlgorithmTypes.megolmV1AesSha2,
    });
    client.userDeviceKeys[_bot] = DeviceKeysList(
      _bot,
      client,
      deviceKeys: {
        'BOTDEVICE': DeviceKeys.fromJson({
          'user_id': _bot,
          'device_id': 'BOTDEVICE',
          'algorithms': [AlgorithmTypes.megolmV1AesSha2],
          'keys': {
            'curve25519:BOTDEVICE': 'fictional',
            'ed25519:BOTDEVICE': 'fictional',
          },
          'signatures': <String, Object?>{},
        }, client),
      },
    );
    return room;
  }

  test(
    'a bridged chat is never refused, even before anything loaded',
    () async {
      final client = ConversationClient();
      final room = encryptedRoom(client, bridged: true);
      client.userDeviceKeys.remove(_bot);
      // The synchronous check sees only the ghost (no devices): "nobody".
      expect(room.otherPartyCanReceiveMessages, isFalse);
      expect(await room.confirmOtherPartyCanReceive(), isTrue);
      expect(room.loads, 0);
    },
  );

  test('a native chat: loading members finds the other device', () async {
    final client = ConversationClient();
    final room = encryptedRoom(client);
    // Before the member list: only the ghost (no devices) is known.
    expect(room.otherPartyCanReceiveMessages, isFalse);
    expect(await room.confirmOtherPartyCanReceive(), isTrue);
    expect(room.loads, 1);
    // Known now: no second load.
    expect(await room.confirmOtherPartyCanReceive(), isTrue);
    expect(room.loads, 1);
  });

  test('a failed load does not block the send', () async {
    final client = ConversationClient();
    final room = encryptedRoom(client)..failure = StateError('offline');
    expect(await room.confirmOtherPartyCanReceive(), isTrue);
  });

  test(
    'a native chat with nobody\'s devices after loading: "nobody"',
    () async {
      final client = ConversationClient();
      final room = encryptedRoom(client);
      client.userDeviceKeys.remove(_bot);
      expect(await room.confirmOtherPartyCanReceive(), isFalse);
    },
  );
}
