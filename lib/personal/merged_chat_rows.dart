// SPDX-License-Identifier: AGPL-3.0-or-later
import 'package:chatloom/config/setting_keys.dart';
import 'package:chatloom/personal/hidden_messages.dart';
import 'package:chatloom/personal/inbox_projection.dart';
import 'package:chatloom/personal/personal_client.dart';
import 'package:chatloom/utils/matrix_sdk_extensions/filtered_timeline_extension.dart';
import 'package:matrix/matrix.dart';
import 'package:personal_core/personal_core.dart' show PersonGroup;

/// The event types a merged conversation draws as rows.
const mergedChatRowTypes = {
  EventTypes.Message,
  EventTypes.Sticker,
  EventTypes.Encrypted,
  PollEventContent.startType,
};

/// Whether [e] is a row of a merged person's conversation, on the phone and
/// on the watch.
bool isMergedChatRow(Event e) =>
    mergedChatRowTypes.contains(e.type) &&
    e.relationshipType != RelationshipTypes.edit &&
    // The ordinary timeline's settings: "Hide deleted messages" (also a
    // message the user is deleting right now) and "Hide unknown events".
    e.isDeletedShown &&
    (!AppSettings.hideUnknownEvents.value || e.isEventTypeKnown) &&
    // "Remove for you" (FX-16): hidden in ChatLoom only.
    !HiddenMessages.hides(e);

/// The source chats a merged conversation of [group] opens, by room id: not
/// those that were left, are only invited or are shown by another person.
Map<String, Room> mergedChatRooms(
  PersonalClient personal,
  PersonGroup group,
) => {
  for (final source in InboxProjection.snapshot(personal).sourcesOf(group))
    if (source.sendable && source.member.accountId == personal.client.userID)
      source.member.roomId: ?source.room,
};
