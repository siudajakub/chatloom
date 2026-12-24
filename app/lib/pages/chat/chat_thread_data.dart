// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:chatloom/personal/delivery_ticks.dart';
import 'package:chatloom/personal/own_sender.dart';
import 'package:chatloom/utils/matrix_sdk_extensions/filtered_timeline_extension.dart';
import 'package:matrix/matrix.dart';

int compareThreadEvents(Event a, Event b) {
  final time = a.originServerTs.compareTo(b.originServerTs);
  return time == 0 ? a.eventId.compareTo(b.eventId) : time;
}

List<Event> orderedThreadReplies(Iterable<Event> events, String rootId) {
  final unique = <String, Event>{};
  for (final event in events) {
    if (event.relationshipType == RelationshipTypes.thread &&
        event.relationshipEventId == rootId &&
        event.isVisibleInGui) {
      unique.putIfAbsent(event.eventId, () => event);
    }
  }
  return unique.values.toList()..sort(compareThreadEvents);
}

/// The production list is reversed. Keep the root at its oldest end even
/// when imported event timestamps are out of sequence.
List<Event> threadTimelineRows(
  List<Event> events,
  String rootId,
  Event? root,
) => [...orderedThreadReplies(events, rootId).reversed, if (root != null) root];

class ChatThreadData {
  const ChatThreadData({
    required this.count,
    required this.repliers,
    this.lastReplyAt,
    this.unreadCount = 0,
    this.firstUnreadId,
  });

  static Object? _bundleField(Event root, String field) {
    final relations = root.unsigned?['m.relations'];
    final bundle = relations is Map
        ? relations[RelationshipTypes.thread]
        : null;
    return bundle is Map ? bundle[field] : null;
  }

  static bool hasBundledReplies(Event root) {
    final count = _bundleField(root, 'count');
    return count is int && count > 0;
  }

  factory ChatThreadData.fromTimeline(Event root, Timeline timeline) {
    final replies = orderedThreadReplies(
      root.aggregatedEvents(timeline, RelationshipTypes.thread),
      root.eventId,
    );
    return ChatThreadData.fromReplies(
      root,
      replies,
      ownReceiptId: RoomReadReceipts.ownThreadReceipt(
        root.room,
        root.eventId,
      )?.eventId,
      live: timeline.allowNewEvent && !timeline.isFragmentedTimeline,
    );
  }

  /// [replies] are unique, visible replies in chronological order.
  factory ChatThreadData.fromReplies(
    Event root,
    List<Event> replies, {
    String? ownReceiptId,
    required bool live,
  }) {
    final bundledCount = _bundleField(root, 'count');
    final count = bundledCount is int && bundledCount > replies.length
        ? bundledCount
        : replies.length;
    final bundledLatest = _bundleField(root, 'latest_event');
    final bundledTime = bundledLatest is Map
        ? bundledLatest['origin_server_ts']
        : null;
    final loadedTime = replies.lastOrNull?.originServerTs;
    final lastReplyAt =
        bundledTime is int &&
            (loadedTime == null ||
                bundledTime > loadedTime.millisecondsSinceEpoch)
        ? DateTime.fromMillisecondsSinceEpoch(bundledTime)
        : loadedTime;

    final people = <String, Event>{};
    for (final reply in replies.reversed) {
      people.putIfAbsent(reply.senderId, () => reply);
      if (people.length == 3) break;
    }

    var unreadCount = 0;
    String? firstUnreadId;
    // A live window with a loaded receipt target proves the interval after
    // the receipt. A larger server count means some replies are missing.
    if (live && count == replies.length && ownReceiptId != null) {
      final receiptIndex = replies.indexWhere((e) => e.eventId == ownReceiptId);
      if (receiptIndex >= 0 || ownReceiptId == root.eventId) {
        final own = OwnSenderResolver.of(root.room.client);
        for (final reply in replies.skip(receiptIndex + 1)) {
          if (!own.isOwnEvent(reply)) {
            unreadCount++;
            firstUnreadId ??= reply.eventId;
          }
        }
      }
    }

    return ChatThreadData(
      count: count,
      repliers: people.values.toList(growable: false),
      lastReplyAt: lastReplyAt,
      unreadCount: unreadCount,
      firstUnreadId: firstUnreadId,
    );
  }

  final int count;
  final List<Event> repliers;
  final DateTime? lastReplyAt;
  final int unreadCount;
  final String? firstUnreadId;
}
