// SPDX-License-Identifier: AGPL-3.0-or-later

/// "Catch up": what happened in a chat since the user last read it, from the
/// unread divider of an open chat and from the inbox row menu. This file
/// decides where it starts and when it is offered; reading, transport and the
/// sheet are those of a summary (`conversation_summary.dart`).
library;

import 'dart:async';

import 'package:chatloom/pages/chat/conversation_navigation.dart'
    show ConversationJumpTargets;
import 'package:chatloom/personal/disappearing_state.dart';
import 'package:chatloom/personal/inbox_projection.dart';
import 'package:chatloom/personal/inbox_row_actions.dart';
import 'package:chatloom/personal/own_sender.dart';
import 'package:chatloom/personal/person_location.dart';
import 'package:chatloom/personal/personal_client.dart';
import 'package:chatloom/personal/privacy.dart';
import 'package:chatloom/personal/push_rule_mirror.dart';
import 'package:chatloom/personal/read_targets.dart';
import 'package:chatloom/personal/seen_positions.dart';
import 'package:chatloom/personal/summary/conversation_summary.dart';
import 'package:chatloom/utils/matrix_sdk_extensions/filtered_timeline_extension.dart';
import 'package:chatloom/widgets/matrix.dart';
import 'package:collection/collection.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';
import 'package:personal_core/personal_core.dart';

/// Per chat with new messages, the events up to which it counts as read;
/// empty when it has no known read position. Always a copy made at one moment
/// ([catchUpPositions]): the open chat's own read marker moves on right after
/// it opens.
typedef ReadPositions = Map<Room, Set<String>>;

/// Enough to be worth a catch-up: this many readable messages of others, or
/// fewer long ones (three voice notes of two minutes).
const catchUpMinMessages = 25;
const catchUpMinCharacters = 2500;
const catchUpFewestMessages = 3;

/// How long opening the inbox row menu may wait for the local database.
const _menuPatience = Duration(milliseconds: 200);

/// Whether the background service says that it answers a catch-up. An older
/// one does not, and then nothing offers it.
bool workerCatchesUp(PersonalClient personal) {
  final heartbeat = personal.workerReadiness;
  return personal.ready &&
      heartbeat != null &&
      heartbeat.summary == 'ready' &&
      heartbeat.summaryVersion == 1 &&
      (heartbeat.summaryCatchUp ?? 0) >= 1;
}

/// The length of what a summary could read of [event], or null for anything
/// without text of its own (a photo, a voice note without a transcript).
int? _readableLength(PersonalClient personal, Event event) {
  if (event.redacted || !event.isVisibleInGui) return null;
  if (const {PollEventContent.startType, 'm.poll.start'}.contains(event.type)) {
    return 0;
  }
  if (event.type != EventTypes.Message) return null;
  switch (event.messageType) {
    case MessageTypes.Text || MessageTypes.Notice || MessageTypes.Emote:
      return event.body.length;
    case MessageTypes.Audio || MessageTypes.Video:
      final job = personal.transcripts[personal.transcriptId(event)];
      return job?.state == JobState.done ? job?.text?.length : null;
    default:
      return null;
  }
}

/// Whether the unread messages [unread] are enough for a catch-up. Stops at
/// the first message that decides it.
bool worthCatchingUp(PersonalClient personal, Iterable<Event> unread) {
  final own = OwnSenderResolver.of(personal.client);
  var messages = 0;
  var characters = 0;
  for (final event in unread) {
    if (own.isStronglyOwnEvent(event)) continue;
    final length = _readableLength(personal, event);
    if (length == null) continue;
    messages++;
    characters += length;
    if (messages >= catchUpMinMessages ||
        (messages >= catchUpFewestMessages &&
            characters >= catchUpMinCharacters)) {
      return true;
    }
  }
  return false;
}

/// Whether some chat of [positions] can be caught up on and none has a
/// disappearing-message timer. A chat whose state is not loaded is not
/// refused here: [_withLoadedState] sets it aside.
bool _eligible(ReadPositions positions) =>
    positions.values.any((ids) => ids.isNotEmpty) &&
    positions.keys.every(
      (room) =>
          canUseConversationAssistant(room) &&
          (room.partial || !roomMayDisappear(room)),
    );

/// Reads the stored state of every chat. One whose state stays unknown may
/// be disappearing: it is not read, only counted as not included.
Future<ReadPositions> _withLoadedState(ReadPositions positions) async {
  await Future.wait(positions.keys.map(loadRoomState));
  return {
    for (final MapEntry(key: room, value: ids) in positions.entries)
      room: room.partial ? const {} : ids,
  };
}

/// What a tap on the unread divider does, or null when no catch-up is
/// offered there. [positions] are those at the moment the chat opened, and
/// [timelineOf] is the loaded history of a chat.
VoidCallback? catchUpAction(
  BuildContext context,
  ReadPositions positions,
  Timeline? Function(Room room) timelineOf,
) {
  if (positions.isEmpty) return null;
  final personal = PersonalClient.of(positions.keys.first.client);
  if (!workerCatchesUp(personal) ||
      !_eligible(positions) ||
      !worthCatchingUp(personal, [
        for (final MapEntry(key: room, value: ids) in positions.entries)
          if (ids.isNotEmpty)
            ...?timelineOf(
              room,
            )?.events.takeWhile((event) => !ids.contains(event.eventId)),
      ])) {
    return null;
  }
  return () => unawaited(_show(context, positions));
}

/// Where a catch-up of [rooms] starts now: every chat with new messages, at
/// the newest of its read marker, the account's own receipts and what this
/// device marked as read or, in incognito, already showed. A chat with new
/// messages that was never read has no such position; it is listed without
/// one, so that the result can say it is missing. An open chat, a merged one
/// and an inbox row all use this, so the same range is the same request.
ReadPositions catchUpPositions(Iterable<Room> rooms) {
  final positions = <Room, Set<String>>{};
  for (final room in rooms.sortedBy((room) => room.id)) {
    if (!canUseConversationAssistant(room) || !room.hasNewMessages) continue;
    final ids = {
      if (room.fullyRead.isNotEmpty) room.fullyRead,
      for (final receipt in room.receiptState.ownMainTimelineReceipts)
        receipt.eventId,
      ?PersonalPrivacy.readCutoff(room),
    };
    if (!PersonalPrivacy.policy.allowAutomaticRead) {
      final seen = SeenPositions.instance.openMarker(room, room.fullyRead);
      // Empty also when there is no marker at all.
      if (seen.isEmpty && room.fullyRead.isNotEmpty) continue;
      if (seen.isNotEmpty) ids.add(seen);
    }
    positions[room] = ids;
  }
  return Map.unmodifiable(positions);
}

/// Whether the menu of [room]'s inbox row offers a catch-up. Reads only the
/// local database, and gives up when that takes too long.
Future<bool> offersInboxCatchUp(PersonalClient personal, Room room) async {
  if (!workerCatchesUp(personal)) return false;
  final positions = catchUpPositions(inboxSources(personal, room));
  if (positions.values.every((ids) => ids.isEmpty)) return false;
  try {
    return await _enoughStored(
      personal,
      positions,
    ).timeout(_menuPatience, onTimeout: () => false);
  } catch (_) {
    return false;
  }
}

Future<bool> _enoughStored(
  PersonalClient personal,
  ReadPositions frozen,
) async {
  final positions = await _withLoadedState(frozen);
  if (!_eligible(positions)) return false;
  final readable = positions.entries.where((e) => e.value.isNotEmpty);
  // Incognito keeps the server's count although this device showed messages.
  if (PersonalPrivacy.policy.allowAutomaticRead) {
    var counted = 0;
    for (final MapEntry(key: room) in readable) {
      counted += room.notificationCount;
    }
    if (counted >= catchUpMinMessages) return true;
  }
  // The server does not count a muted chat, and few messages can be long.
  final unread = <Event>[];
  for (final MapEntry(key: room, value: ids) in readable) {
    final stored = await room.client.database.getEventList(
      room,
      limit: 4 * catchUpMinMessages,
    );
    unread.addAll(stored.takeWhile((event) => !ids.contains(event.eventId)));
  }
  return worthCatchingUp(personal, unread);
}

/// The catch-up of an inbox row. The chat stays closed and unread: only
/// "Mark as read" in the sheet changes that.
Future<void> showInboxCatchUp(
  BuildContext context,
  PersonalClient personal,
  Room room, {
  required VoidCallback onOpenChat,
}) {
  final newest = {
    for (final source in inboxSources(personal, room))
      source: conversationReadTarget(source)?.eventId,
  };
  return _show(
    context,
    catchUpPositions(inboxSources(personal, room)),
    onOpenChat: onOpenChat,
    onMarkRead: () => unawaited(_markRead(context, newest)),
  );
}

Future<void> _markRead(BuildContext context, Map<Room, String?> newest) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (await markCatchUpRead(newest)) return;
  messenger?.showSnackBar(
    const SnackBar(content: Text('Couldn’t mark the chat as read. Try again.')),
  );
}

/// Marks each chat read up to its [newest] event of the moment the catch-up
/// opened, never past it: a message that came later stays unread, also one
/// that only the server has so far. False when one failed.
///
/// The server's count may need a marker on a later reaction or edit
/// ([newestServerEventId]). That one is taken only when this device has it
/// and has no newer message.
Future<bool> markCatchUpRead(Map<Room, String?> newest) async {
  Future<String?> target(Room room, String? frozen) async {
    if (frozen == null || room.notificationCount <= 0) return frozen;
    final id = await newestServerEventId(room);
    if (id == null || id == frozen) return frozen;
    Event? known;
    try {
      known = await room.client.database.getEventById(id, room);
    } catch (_) {
      // Unknown here.
    }
    return known != null && conversationReadTarget(room)?.eventId == frozen
        ? id
        : frozen;
  }

  final unread = [
    for (final MapEntry(key: room, value: frozen) in newest.entries)
      if (room.membership == Membership.join && personalRoomUnread(room))
        (room, frozen),
  ];
  final targets = await Future.wait([
    for (final (room, frozen) in unread)
      target(room, frozen).then((id) => (room, id)),
  ]);
  return await markConversationRead(
        [
          for (final (room, id) in targets)
            if (id != null) (room, id),
        ],
        clearUnreadIn: [for (final (room, _) in unread) room],
      ) ==
      0;
}

Future<void> _show(
  BuildContext context,
  ReadPositions frozen, {
  VoidCallback? onOpenChat,
  VoidCallback? onMarkRead,
}) async {
  final positions = await _withLoadedState(frozen);
  if (!context.mounted) return;
  final room = positions.keys.first;
  final personal = PersonalClient.of(room.client);
  final projection = InboxProjection(personal);
  final entity = projection.entityFor(room);
  await showConversationCatchUp(
    context,
    positions: positions,
    chatName: projection.displayName(room),
    isCurrent: () =>
        context.mounted &&
        identical(Matrix.of(context).client, room.client) &&
        positions.keys.every(
          (room) => InboxProjection(personal).entityFor(room) == entity,
        ),
    onOpenMessage: (room, eventId) =>
        unawaited(_openMessage(context, room, eventId)),
    onOpenChat: onOpenChat,
    onMarkRead: onMarkRead,
  );
}

/// Shows a message in the chat that is already open, or opens its chat there.
Future<void> _openMessage(
  BuildContext context,
  Room room,
  String eventId,
) async {
  Event? event;
  try {
    event = await room.getEventById(eventId);
  } catch (_) {
    // Offline: the chat itself can still look for it.
  }
  if (!context.mounted || !PersonalPrivacy.surfaceUnlocked) return;
  // An open chat opens the thread of a reply that has no row of its own.
  if (event != null && ConversationJumpTargets.open(context, event)) return;
  final merged = InboxProjection(PersonalClient.of(room.client)).groupFor(room);
  context.go(
    conversationLocation(
      room,
      // A merged chat draws every reply as a row; elsewhere the thread's
      // root is the row that leads to it.
      eventId: merged == null ? event?.threadOnlyRootId ?? eventId : eventId,
    ),
  );
}
