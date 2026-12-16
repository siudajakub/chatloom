// SPDX-FileCopyrightText: 2019-Present Christian Kußowski
// SPDX-FileCopyrightText: 2019-Present Contributors to FluffyChat
//
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:matrix/matrix.dart';

extension OtherPartyCanReceiveExtension on Room {
  /// A bridge serves this chat (its bridge info state is present): the
  /// recipient that decrypts is the bridge bot, not the contact's ghost.
  bool get isBridgedForRecipients => const [
    'm.bridge',
    'uk.half-shot.bridge',
    'com.beeper.bridge',
  ].any((type) => states[type]?.isNotEmpty ?? false);

  bool get otherPartyCanReceiveMessages {
    if (!encrypted) return true;
    final users = getParticipants()
        .map((u) => u.id)
        .where((userId) => userId != client.userID)
        .toSet();
    if (users.isEmpty) return true;

    for (final userId in users) {
      if (client.userDeviceKeys[userId]?.deviceKeys.values.isNotEmpty == true) {
        return true;
      }
    }
    return false;
  }

  /// [otherPartyCanReceiveMessages] once it can be trusted. The synchronous
  /// answer only reads what this device has loaded: sync lazy-loads members,
  /// so in a bridged chat it often sees only the contact's ghost (which never
  /// has devices) and not the bridge bot that decrypts, and reports "nobody"
  /// (the "other party is not logged in" refusal of shares, wave 17). A
  /// bridged chat is therefore never refused here: the SDK queries the
  /// bot's keys itself before it encrypts and the bubble shows the result.
  /// Other chats load device keys and members first, like the SDK does.
  /// Failure or [timeout] count as "can receive": missing evidence must not
  /// block a send.
  Future<bool> confirmOtherPartyCanReceive({
    Duration timeout = const Duration(seconds: 10),
  }) async {
    if (isBridgedForRecipients || otherPartyCanReceiveMessages) return true;
    try {
      await Future.wait<void>([
        ?client.userDeviceKeysLoading,
        requestParticipants(const [Membership.join, Membership.invite], true),
      ]).timeout(timeout);
    } catch (_) {
      return true;
    }
    return otherPartyCanReceiveMessages;
  }
}

class OtherPartyCanNotReceiveMessages implements Exception {}
