// SPDX-License-Identifier: AGPL-3.0-or-later
import 'package:chatloom/pages/chat/conversation_message_actions.dart';
import 'package:chatloom/personal/bridge_notices.dart';
import 'package:chatloom/personal/own_sender.dart';
import 'package:collection/collection.dart';
import 'package:matrix/matrix.dart';

/// The message "Reply to the latest message" (⌘R) quotes: the newest one in
/// [newestFirst] that somebody else sent and that can be replied to, or
/// null. Calls, notices about the chat and own messages are passed over.
/// [strict] is a merged chat's rule ([ConversationMessageActions.canReply]).
Event? latestMessageToReply(
  Iterable<Event> newestFirst, {
  bool strict = false,
}) => newestFirst.firstWhereOrNull(
  (event) =>
      const {
        EventTypes.Message,
        EventTypes.Sticker,
        PollEventContent.startType,
      }.contains(event.type) &&
      !OwnSenderResolver.of(
        event.room.client,
      ).isOwnSender(event.senderId, roomId: event.room.id) &&
      bridgeCallNotice(event) == null &&
      ConversationMessageActions.canReply(event, strict: strict),
);
