// SPDX-License-Identifier: AGPL-3.0-or-later

/// Where an explicit "Mark as read" points, and the one way to send it.
///
/// `Room.lastEvent` is the chat preview: after the user's own pending or
/// failed message it is a local echo with a transaction id, and a chat with
/// no preview has none. Every manual read action (the incognito read button,
/// "Mark all sources as read", the notification action) therefore marks the
/// newest *server* event of each source it knows: from the page's loaded
/// timeline, then the preview. A source with nothing to mark is skipped, not
/// a failure (code-client CC-12).
library;

import 'package:chatloom/personal/privacy.dart';
import 'package:chatloom/personal/round_video/telegram_media_protocol.dart';
import 'package:chatloom/utils/matrix_sdk_extensions/filtered_timeline_extension.dart';
import 'package:matrix/matrix.dart';

/// The newest event of [room] a read marker may point at: a sent or synced
/// event with a server id, from [loaded] (any order) or the room preview.
/// [notAfter] skips newer events (the notification only showed up to there).
Event? conversationReadTarget(
  Room room, {
  Iterable<Event> loaded = const [],
  DateTime? notAfter,
}) {
  Event? best;
  for (final event in [...loaded, ?room.lastEvent]) {
    if (event.room.id != room.id ||
        !event.eventId.startsWith(r'$') ||
        !event.status.isSent) {
      continue;
    }
    if (notAfter != null && event.originServerTs.isAfter(notAfter)) continue;
    if (best == null || event.originServerTs.isAfter(best.originServerTs)) {
      best = event;
    }
  }
  return best;
}

/// The newest server event of [newestFirst] (a timeline's events) of any
/// type: the read marker of a chat seen at its live end while the server
/// still counts it unread. Rows and the preview skip reactions, edits,
/// redactions, call signalling and state events, but the server counts some
/// of them (Beeper notifies a reaction to the user's message, a bridge
/// edits its call notice when the call ends), and only a marker at or past
/// them clears the count. Telegram media controls (round video playback
/// state) never take a marker; local echoes have no server id yet.
Event? newestReadableEvent(Iterable<Event> newestFirst) {
  for (final event in newestFirst) {
    if (!event.eventId.startsWith(r'$') ||
        !event.status.isSent ||
        isTelegramMediaControl(event.type)) {
      continue;
    }
    return event;
  }
  return null;
}

/// The newest row of [newestFirst] (a timeline's events) with a server id:
/// where an incognito reopen starts ([SeenPositions]). The read marker may
/// sit on a newer reaction or edit ([newestReadableEvent]), which has no row
/// to reopen at.
Event? newestSeenRow(Iterable<Event> newestFirst) {
  for (final event in newestFirst) {
    if (!event.eventId.startsWith(r'$') ||
        !event.status.isSent ||
        !event.isVisibleInGui ||
        isTelegramMediaControl(event.type)) {
      continue;
    }
    return event;
  }
  return null;
}

/// Where the chat page puts its automatic read marker at the bottom of the
/// live timeline ([newestFirst] = `Timeline.events`). While the server counts
/// the chat unread it is the newest server event of any type
/// ([newestReadableEvent]); before 2026-12-13 it was the preview or the
/// newest event the local push rules notify for, so a newer reaction or
/// edit the server counted kept the chat unread on every device. Otherwise
/// (only a ChatLoom-silenced chat without a server count, or a manual flag)
/// the preview or the newest notifying event, as before: other devices read
/// such a chat by its preview ([PersonalPrivacy.hasUnread]).
String? chatReadMarkerTarget(
  Room room,
  List<Event> newestFirst, {
  bool Function(Event event)? notifies,
}) {
  if (room.notificationCount > 0) {
    final newest = newestReadableEvent(newestFirst);
    if (newest != null) return newest.eventId;
  }
  final last = room.lastEvent?.eventId;
  String? eventId;
  for (final event in newestFirst) {
    if (isTelegramMediaControl(event.type)) continue;
    if (event.eventId == last || (notifies?.call(event) ?? false)) {
      eventId = event.eventId;
      break;
    }
  }
  if (eventId == null && (room.hasNewMessages || room.isUnread)) {
    for (final event in newestFirst) {
      if (!isTelegramMediaControl(event.type) && event.isVisibleInGui) {
        return event.eventId;
      }
    }
  }
  return eventId;
}

/// The read marker for one source of a merged conversation whose newest
/// visible row is [seen]. When that row is the newest row of its source
/// ([newestRow]) on its live timeline and the server still counts the
/// source unread, the newest server event of [loaded] (its timeline's
/// events, newest first) of any type instead, as [chatReadMarkerTarget]
/// does for an ordinary chat.
Event sourceReadTarget(
  Event seen, {
  required Event? newestRow,
  Iterable<Event> loaded = const [],
  bool live = true,
}) {
  if (!live ||
      seen.room.notificationCount <= 0 ||
      newestRow?.eventId != seen.eventId) {
    return seen;
  }
  final newest = newestReadableEvent(loaded);
  return newest != null && !newest.originServerTs.isBefore(seen.originServerTs)
      ? newest
      : seen;
}

/// Freezes one target per room of [rooms] that has something to mark.
List<(Room, String)> conversationReadTargets(
  Iterable<Room> rooms, {
  Iterable<Event> Function(Room room)? loaded,
  DateTime? notAfter,
}) => [
  for (final room in rooms)
    if (conversationReadTarget(
          room,
          loaded: loaded?.call(room) ?? const [],
          notAfter: notAfter,
        )
        case final Event event)
      (room, event.eventId),
];

/// Events from someone else that make a conversation unread: what the chat
/// list previews and the timeline shows. Bridge delivery reports
/// (`com.beeper.message_send_status`), reactions, edits, redactions, state
/// and other hidden events never do.
const _unreadTypes = {
  EventTypes.Message,
  EventTypes.Encrypted,
  EventTypes.Sticker,
  EventTypes.CallInvite,
  PollEventContent.startType,
};

/// The user's own events that read everything before them (Matrix treats
/// the sender's own event as read; bridges echo messages the user wrote in
/// the network's app as the user's own, double puppeted).
const _ownActivityTypes = {
  ..._unreadTypes,
  EventTypes.Reaction,
  PollEventContent.responseType,
};

/// Whether any source of the conversation is actually unread
/// ([conversationSourceUnread]); the incognito read button shows only then.
bool conversationNeedsPublicRead(
  Iterable<Room> rooms, {
  Iterable<Event> Function(Room room)? loaded,
}) => rooms.any(
  (room) =>
      conversationSourceUnread(room, loaded: loaded?.call(room) ?? const []),
);

/// Whether [room] holds a message from someone else newer than everything
/// that already counts as read there: the user's own message, sticker or
/// reaction (also while it is still sending, so the button goes at once),
/// the account's public or private read receipt, the fully read marker, or
/// a read marked on this device ([PersonalPrivacy.readCutoff]).
///
/// While the server still counts the room unread, any newer event from
/// someone else counts too: Beeper notifies a reaction to the user's
/// message, and only a read marker at or past it clears that count.
///
/// Events come from [loaded] (any order) and the room preview. A failed own
/// send reads nothing. A receipt can reach past the preview only if the
/// referenced event has a known position.
bool conversationSourceUnread(Room room, {Iterable<Event> loaded = const []}) {
  final own = room.client.userID;
  final events = <String, Event>{};
  for (final event in [...loaded, ?room.lastEvent]) {
    if (event.room.id != room.id || event.status.isError) continue;
    events.putIfAbsent(event.eventId, () => event);
  }
  // A pending own echo is newer than every server event, whatever its
  // local clock says.
  int position(Event event) => event.status.isSending
      ? 8640000000000000 // DateTime's maximum.
      : event.originServerTs.millisecondsSinceEpoch;

  Event? newest;
  Event? counted;
  for (final event in events.values) {
    if (event.senderId == own ||
        !event.eventId.startsWith(r'$') ||
        !event.status.isSent) {
      continue;
    }
    if (counted == null || position(event) > position(counted)) {
      counted = event;
    }
    if (!_unreadTypes.contains(event.type) || !event.isVisibleInGui) continue;
    if (newest == null || position(event) > position(newest)) newest = event;
  }

  bool readAt(Event unread) {
    final cutoff = position(unread);
    bool readsPast(String? eventId) {
      if (eventId == null) return false;
      if (eventId == unread.eventId) return true;
      final event = events[eventId];
      return event != null && position(event) > cutoff;
    }

    if (events.values.any(
      (event) =>
          event.senderId == own &&
          _ownActivityTypes.contains(event.type) &&
          position(event) >= cutoff,
    )) {
      return true;
    }
    if (readsPast(room.fullyRead) ||
        readsPast(PersonalPrivacy.readCutoff(room))) {
      return true;
    }
    for (final receipt in room.receiptState.ownMainTimelineReceipts) {
      if (readsPast(receipt.eventId) ||
          (!events.containsKey(receipt.eventId) &&
              (receipt.eventOriginServerTs ?? cutoff) > cutoff)) {
        return true;
      }
    }
    return false;
  }

  if (newest != null && !readAt(newest)) return true;
  if (room.notificationCount <= 0) return false;
  // The server counts an event that is not loaded (a reaction to the
  // user's message is aggregated, not a timeline row): only a read marker
  // can clear it, so the button stays.
  if (counted == null) return true;
  return !identical(counted, newest) && !readAt(counted);
}

/// The newest server event of [room] of any type, for a read marker that
/// must clear the server's unread count. The preview skips reactions,
/// which Beeper counts (a reaction to the user's message), so a marker on
/// the preview leaves such a chat unread forever. Asks the homeserver for
/// the room's last event and falls back to [conversationReadTarget].
Future<String?> newestServerEventId(Room room) async {
  final fallback = conversationReadTarget(room);
  try {
    final response = await room.client.getRoomEvents(
      room.id,
      Direction.b,
      limit: 1,
    );
    final newest = response.chunk.firstOrNull;
    if (newest != null &&
        newest.eventId.startsWith(r'$') &&
        (fallback == null ||
            !newest.originServerTs.isBefore(fallback.originServerTs))) {
      return newest.eventId;
    }
  } catch (_) {
    // Offline or refused: the preview is still better than nothing.
  }
  return fallback?.eventId;
}

/// Sends one manual read marker per target, then clears its account-wide
/// manual unread flag. [clearUnreadIn] also clears flags in rooms that have
/// no marker to send. Sources run in parallel and the result counts failures.
/// [publicReceipt] makes the receipt public even
/// when public receipts are off (the incognito read button's explicit
/// choice); [privateReceipt] keeps it private even when they are on (the
/// incognito notification action, CS-32) and leaves manual flags alone because
/// some bridges forward that account data to their network. Otherwise the
/// receipt follows the user's receipt setting.
Future<int> markConversationRead(
  List<(Room, String)> targets, {
  Iterable<Room> clearUnreadIn = const [],
  bool publicReceipt = false,
  bool privateReceipt = false,
}) async {
  final sources = <Room, String?>{
    if (!privateReceipt)
      for (final room in clearUnreadIn)
        if (room.markedUnread) room: null,
    for (final (room, eventId) in targets) room: eventId,
  };
  var failed = 0;
  await Future.wait(
    sources.entries.map((source) async {
      final MapEntry(key: room, value: eventId) = source;
      final clearManualFlag = !privateReceipt && room.markedUnread;
      try {
        if (room.client.baseUri == null) {
          throw StateError('Read target unavailable');
        }
        if (eventId != null) {
          await PersonalPrivacy.markRead(
            room,
            eventId,
            manual: true,
            publicReceipt: publicReceipt,
            privateReceipt: privateReceipt,
          );
        }
        if (clearManualFlag && room.markedUnread) await room.markUnread(false);
      } catch (_) {
        failed++;
      }
    }),
  );
  return failed;
}
