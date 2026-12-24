// SPDX-License-Identifier: AGPL-3.0-or-later

/// What an inbox row does without opening its chat: read, unread and "Move
/// down". Shared by the phone's inbox and the watch, so both send exactly
/// the same receipts.
library;

import 'package:chatloom/personal/inbox_projection.dart';
import 'package:chatloom/personal/personal_client.dart';
import 'package:chatloom/personal/privacy.dart';
import 'package:chatloom/personal/push_rule_mirror.dart';
import 'package:chatloom/personal/read_targets.dart';
import 'package:matrix/matrix.dart';

/// The source rooms of [room]'s inbox row: every room of a merged person,
/// otherwise the room itself.
List<Room> inboxSources(PersonalClient owner, Room room) {
  final group = InboxProjection(owner).groupFor(room);
  if (group == null) return [room];
  final rooms = group.members
      .map((member) => owner.client.getRoomById(member.roomId))
      .whereType<Room>()
      .toList();
  return rooms.isEmpty ? [room] : rooms;
}

/// Marks [room]'s inbox row read without opening it: every source of the
/// row through [markSourceRead].
Future<void> markInboxRowRead(
  PersonalClient owner,
  Room room, {
  bool privateReceipt = false,
}) async {
  for (final source in inboxSources(owner, room)) {
    await markSourceRead(source, privateReceipt: privateReceipt);
  }
}

/// Marks one unread chat read on the user's request: it gets a manual read
/// marker through the privacy filter (incognito allows an explicit action,
/// the receipt is public only when public receipts are on) and loses a
/// manual unread flag (room account data, no receipt). [privateReceipt]
/// keeps the receipt private whatever the receipt setting says (bulk "Mark
/// all as read" under incognito, FX-17).
Future<void> markSourceRead(Room source, {bool privateReceipt = false}) async {
  if (source.membership != Membership.join || !personalRoomUnread(source)) {
    return;
  }
  // A chat ChatLoom silences on the server has no count (push_rule_mirror).
  // A counted chat needs its newest event of any kind: a reaction to the
  // user's message counts but never becomes the preview.
  final id = source.notificationCount > 0
      ? await newestServerEventId(source)
      : chatLoomSilencedUnread(source)
      ? source.lastEvent?.eventId
      : null;
  if (id != null) {
    await PersonalPrivacy.markRead(
      source,
      id,
      manual: true,
      privateReceipt: privateReceipt,
    );
  }
  if (source.markedUnread) await source.markUnread(false);
}

/// The cutoff of a "Move down" made now: the later of the row's newest
/// synced message and this device's clock. A device whose sync lags behind
/// the server (or a merged person whose newest source differs per device)
/// must not write a cutoff older than messages the other devices already
/// show, or the row stays raised there. Only messages the server receives
/// after the tap raise the row again.
DateTime moveDownCutoff(DateTime activity, {DateTime? now}) {
  final clock = now ?? DateTime.now();
  return clock.isAfter(activity) ? clock : activity;
}

/// "Move down" of an unread inbox row: it sorts by time among the read
/// chats until a message newer than [activity] (its cutoff, see
/// [moveDownCutoff]) arrives. Private synced metadata only: the chat stays unread and no
/// receipt or read marker is sent. `at` is when the user asked ([at],
/// default now): when two devices change the same row, the later request
/// wins everywhere (`PersonalReplica.movedDownTime`), whichever reaches the
/// background service last.
Future<void> moveInboxRowDown(
  PersonalClient owner,
  String entity,
  DateTime activity, {
  DateTime? at,
}) => owner.put(InboxProjection.movedDownKey(entity), {
  'until': activity.millisecondsSinceEpoch,
  'at': (at ?? DateTime.now()).millisecondsSinceEpoch,
});

/// Device-local marker of [repairStaleMovedDown] (once per account).
const movedDownRepairKey = 'moved-down-repair-v1';

/// One-time repair of "Move down" changes written before [moveDownCutoff]
/// existed. Those stored the newest message this device knew; when it lagged
/// behind the server, devices that had a newer message kept the row raised.
///
/// Call it right after a sync, so this device knows what the server has.
/// Each unread row that this device moved down itself and that is still
/// moved down here gets the cutoff `now`: no newer message exists, so none
/// is buried. Rows a newer message already raised are left alone. The
/// rewrite keeps the original request time, so it never outranks a later
/// change from another device. "Move down" conflicts left by older versions
/// are settled when the replica loads (the later request wins). Runs once
/// per account; returns the rows rewritten.
Future<int> repairStaleMovedDown(
  PersonalClient owner,
  Iterable<Room> rooms, {
  DateTime? now,
}) async {
  if (!owner.ready) return 0;
  if (await owner.readLocalRecord(movedDownRepairKey) != null) return 0;
  final clock = now ?? DateTime.now();
  final projection = InboxProjection(owner);
  final seen = <String>{};
  var repaired = 0;
  for (final room in rooms) {
    if (room.membership != Membership.join) continue;
    final entity = projection.entityFor(room);
    if (!seen.add(entity)) continue;
    final key = InboxProjection.movedDownKey(entity);
    final until = owner.values[key]?['until'];
    if (until is! int || until <= 0 || until >= clock.millisecondsSinceEpoch) {
      continue;
    }
    if (!owner.wroteCurrent(key) ||
        owner.pending.values.any((op) => op.entityId == key) ||
        owner.conflicts.containsKey(key) ||
        !inboxSources(owner, room).any(personalRoomUnread)) {
      continue;
    }
    final activity = projection.moveDownActivity(room);
    if (activity == null || activity.millisecondsSinceEpoch > until) continue;
    final asked = owner.values[key]?['at'];
    await moveInboxRowDown(
      owner,
      entity,
      clock,
      at: DateTime.fromMillisecondsSinceEpoch(asked is int ? asked : until),
    );
    repaired++;
  }
  await owner.writeLocalRecord(movedDownRepairKey, {
    'at': clock.millisecondsSinceEpoch,
    'repaired': repaired,
  });
  return repaired;
}

/// Takes [entity] back into the unread-on-top group ("Move up"). An
/// `until` of 0 is written instead of a delete because a staged delete
/// shows only after the worker acknowledges it; `at` as for
/// [moveInboxRowDown].
Future<void> moveInboxRowUp(PersonalClient owner, String entity) => owner.put(
  InboxProjection.movedDownKey(entity),
  {'until': 0, 'at': DateTime.now().millisecondsSinceEpoch},
);

/// Snackbar text after a "Move down" or "Move up" made on a device the
/// background service ignores: the change stays on this device until
/// another device approves it (Settings › Private sync). Null otherwise.
String? movedDownLocalOnlyNotice(PersonalClient owner, {required bool down}) =>
    owner.workerIgnoresThisDevice
    ? '${down ? 'Moved down' : 'Moved up'} on this device only. Approve it '
          'in Settings › Private sync to sync it.'
    : null;

/// Forgets a "Move down" of [entity] when the user marks it unread or pins
/// it. Best effort: without private sync the next message raises it anyway.
Future<void> clearInboxMovedDown(PersonalClient owner, String entity) async {
  final until = owner.values[InboxProjection.movedDownKey(entity)]?['until'];
  if (until is! int || until <= 0 || !owner.ready) return;
  try {
    await moveInboxRowUp(owner, entity);
  } catch (_) {}
}

/// Marks [room]'s inbox row unread (Telegram's dot): the manual-unread flag
/// on one source (a merged person's default chat), never a receipt. A
/// "Move down" of the row is forgotten, so it rises with the unread chats.
Future<void> markInboxRowUnread(PersonalClient owner, Room room) async {
  final projection = InboxProjection(owner);
  final group = projection.groupFor(room);
  final preferred = group == null
      ? null
      : owner.client.getRoomById(group.defaultRoomId);
  // A left default chat takes no flag; the row's own chat does.
  await markSourceUnread(
    owner,
    preferred?.membership == Membership.join ? preferred! : room,
  );
}

/// Sets the manual-unread flag on exactly [source] (its own menu) and
/// forgets a "Move down" of its row.
Future<void> markSourceUnread(PersonalClient owner, Room source) async {
  await source.markUnread(true);
  await clearInboxMovedDown(owner, InboxProjection(owner).entityFor(source));
}
