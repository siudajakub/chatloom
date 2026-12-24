// SPDX-License-Identifier: AGPL-3.0-or-later
import 'package:matrix/matrix.dart';
import 'package:personal_core/bridge_capabilities.dart';
import 'package:personal_core/personal_core.dart';

import 'capabilities.dart';

/// A timer a chat may be set to: `after_send` or `after_read`, and how long.
typedef DisappearingChoice = ({String type, Duration timer});

/// Durations offered where the network takes any.
const _anyTimers = [
  Duration(hours: 1),
  Duration(hours: 8),
  Duration(days: 1),
  Duration(days: 7),
  Duration(days: 28),
];

/// The timers [room]'s bridge declares it can set, shortest first. Empty
/// when the network does not take a timer, does not say so, or the account
/// may not change the chat: nothing is offered then.
List<DisappearingChoice> disappearingChoices(Room room) {
  final options = RoomCapabilities.declared(room).disappearingOptions;
  if (options == null || options.types.isEmpty) return const [];
  // One mode: the chat's own when it can stay, else the first declared.
  final current = currentDisappearingChoice(room)?.type;
  final type = options.types.contains(current) ? current! : options.types.first;
  final timers = options.timers;
  return [
    for (final timer
        in timers == null
            ? _anyTimers
            : timers.map((ms) => Duration(milliseconds: ms)))
      if (RoomCapabilities.forFeature(
        BridgeFeature.disappearing,
        room,
        disappearingType: type,
        disappearingTimerMs: timer.inMilliseconds,
      ).allowed)
        (type: type, timer: timer),
  ];
}

bool canSetDisappearingTimer(Room room) => disappearingChoices(room).isNotEmpty;

/// The timer now, or null when it is off or not readable.
DisappearingChoice? currentDisappearingChoice(Room room) {
  final content = room.getState(beeperDisappearingTimerKey)?.content;
  if (content == null ||
      disappearingTimerState(content) == DisappearingTimerState.off) {
    return null;
  }
  final type = content['type'], timer = content['timer'];
  return type is String && timer is int && timer > 0
      ? (type: type, timer: Duration(milliseconds: timer))
      : null;
}

/// Sets [room]'s timer for everyone in the chat (null turns it off); the
/// bridge passes it on (mautrix `HandleMatrixDisappearingTimer`). Checked
/// again here: a stale sheet cannot write what the bridge does not take.
Future<void> setDisappearingTimer(Room room, DisappearingChoice? choice) async {
  final allowed = RoomCapabilities.forFeature(
    BridgeFeature.disappearing,
    room,
    disappearingType: choice?.type,
    disappearingTimerMs: choice?.timer.inMilliseconds,
  );
  if (!allowed.allowed) throw PersonalCapabilityUnavailable(allowed.reason);
  await room.client.setRoomStateWithKey(
    room.id,
    beeperDisappearingTimerKey,
    '',
    choice == null
        ? {}
        : {'type': choice.type, 'timer': choice.timer.inMilliseconds},
  );
}
