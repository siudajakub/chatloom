// SPDX-License-Identifier: AGPL-3.0-or-later
// Fictional rooms only: which chat of a share target a share goes to.
import 'package:chatloom/personal/bridge_health.dart';
import 'package:chatloom/personal/bridge_health_monitor.dart';
import 'package:chatloom/personal/capabilities.dart';
import 'package:chatloom/personal/share/share_choices.dart';
import 'package:chatloom/personal/share/share_route.dart';
import 'package:chatloom/personal/ui/forward_sheet.dart';
import 'package:chatloom/widgets/share_scaffold_dialog.dart';
import 'package:cross_file/cross_file.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import '../../notion/conversation_test_support.dart';

class _Monitor extends BridgeHealthMonitor {
  final Map<String, BridgeHealthState> states;
  _Monitor(super.client, this.states)
    : super(watchLifecycle: false, bridges: () => const []);

  @override
  BridgeHealth? problemFor(Room room) {
    final network = bridgeNetworkOfRoom(room);
    final state = states[network];
    if (state == null || !state.isProblem) return null;
    return BridgeHealth(
      network: network!,
      state: state,
      title: 'Fictional title',
      summary: state == BridgeHealthState.disconnected ? 'Reconnecting' : '',
      reason: '',
      signature: 'fixture',
    );
  }
}

void main() {
  late ConversationClient client;
  late ConversationRoom whatsapp, messenger, telegram;

  setUp(() {
    client = ConversationClient();
    whatsapp = ConversationRoom(client, '!wa:example.invalid');
    messenger = ConversationRoom(
      client,
      '!fb:example.invalid',
      network: 'facebookgo',
    );
    telegram = ConversationRoom(
      client,
      '!tg:example.invalid',
      network: 'telegram',
    );
  });

  group('planShareRoute', () {
    test('a blocked chat is never preselected, stays listed last', () {
      final plan = planShareRoute(
        [messenger, whatsapp],
        blockedReason: (room) =>
            room == messenger ? 'Messenger is signed out' : null,
      );
      expect(plan.preselected?.room, whatsapp);
      expect(plan.options.map((o) => o.room), [whatsapp, messenger]);
      expect(plan.options.last.blocked, 'Messenger is signed out');
      expect(plan.hasChoice, isFalse);
    });

    test('the last network used is preselected while it can deliver', () {
      final plan = planShareRoute(
        [whatsapp, messenger, telegram],
        blockedReason: (_) => null,
        lastRoomId: telegram.id,
      );
      expect(plan.preselected?.room, telegram);
      expect(plan.hasChoice, isTrue);
      final blocked = planShareRoute(
        [whatsapp, messenger, telegram],
        blockedReason: (room) => room == telegram ? 'No' : null,
        lastRoomId: telegram.id,
      );
      expect(blocked.preselected?.room, whatsapp);
    });

    test('nothing deliverable: no room and the reason', () {
      final plan = planShareRoute([
        whatsapp,
      ], blockedReason: (_) => 'WhatsApp is signed out');
      expect(plan.preselected, isNull);
      expect(plan.blockedReason, 'WhatsApp is signed out');
    });
  });

  group('reasons', () {
    test('a signed-out network blocks, a reconnecting one warns', () {
      final monitor = _Monitor(client, {
        'messenger': BridgeHealthState.loggedOut,
        'telegram': BridgeHealthState.disconnected,
      });
      expect(
        signedOutReason(messenger, monitor: monitor),
        'Messenger is signed out',
      );
      expect(signedOutReason(whatsapp, monitor: monitor), isNull);
      expect(signedOutReason(telegram, monitor: monitor), isNull);
      expect(networkWarning(telegram, monitor: monitor), 'Reconnecting');
      expect(networkWarning(messenger, monitor: monitor), isNull);
    });

    test('forwarding never picks a signed-out network', () {
      BridgeHealthMonitor.debugOverride(
        client,
        _Monitor(client, {'messenger': BridgeHealthState.loggedOut}),
      );
      expect(
        forwardUnavailableReason(messenger, [TextShareItem('fictional')]),
        'Messenger is signed out',
      );
      expect(
        forwardUnavailableReason(whatsapp, [TextShareItem('fictional')]),
        isNull,
      );
    });

    test('a bridge that refuses videos refuses a shared video', () {
      whatsapp.state(bridgeFeaturesEventType, {
        'id': 'fixture-caps',
        'file': {
          'm.image': {
            'mime_types': {'image/jpeg': 2},
          },
        },
      }, key: 'fixture');
      final video = FileShareItem(
        XFile('/fictional/clip.mp4', mimeType: 'video/mp4'),
      );
      final photo = FileShareItem(XFile('/fictional/photo.jpg'));
      expect(shareUnavailableReason(whatsapp, [video]), isNotNull);
      expect(shareUnavailableReason(whatsapp, [photo]), isNull);
      // Size is not judged here: photos and videos are compressed first.
      expect(shareUnavailableReason(telegram, [video]), isNull);
    });

    test('file kinds', () {
      expect(shareFeatureOf('image/jpeg'), BridgeFeature.image);
      expect(shareFeatureOf('video/quicktime'), BridgeFeature.video);
      expect(shareFeatureOf('application/pdf'), BridgeFeature.upload);
      expect(shareFeatureOf(null), BridgeFeature.upload);
    });
  });

  group('ShareChoices', () {
    test('remembers per chat, bounded, survives a storage failure', () async {
      Map<String, dynamic>? stored;
      final choices = ShareChoices(
        read: () async => stored,
        write: (value) async => stored = value,
        limit: 2,
      );
      final at = DateTime.utc(2026, 12, 13);
      await choices.remember(
        'person:a',
        ShareChoice(roomId: '!a', hd: true, at: at),
      );
      await choices.remember(
        '!b',
        ShareChoice(hd: false, at: at.add(const Duration(minutes: 1))),
      );
      await choices.remember(
        '!c',
        ShareChoice(hd: true, at: at.add(const Duration(minutes: 2))),
      );
      expect(choices.cached('person:a'), isNull);
      expect(choices.cached('!c')?.hd, isTrue);
      final reloaded = ShareChoices(
        read: () async => stored,
        write: (_) async {},
      );
      expect((await reloaded.choiceFor('!c'))?.hd, isTrue);
      expect((await reloaded.choiceFor('!b'))?.roomId, isNull);
      final broken = ShareChoices(
        read: () async => throw StateError('No store'),
        write: (_) async => throw StateError('No store'),
      );
      await broken.remember('!x', ShareChoice(hd: true, at: at));
      expect(broken.cached('!x')?.hd, isTrue);
    });
  });
}
