// SPDX-License-Identifier: AGPL-3.0-or-later
import 'package:chatloom/config/setting_keys.dart';
import 'package:chatloom/personal/hidden_messages.dart';
import 'package:chatloom/utils/matrix_sdk_extensions/filtered_timeline_extension.dart';
import 'package:matrix/matrix.dart';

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
