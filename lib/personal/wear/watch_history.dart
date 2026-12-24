// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';
import 'dart:convert';

import 'package:chatloom/personal/merged_chat_rows.dart';
import 'package:chatloom/personal/personal_client.dart';
import 'package:chatloom/personal/wear/watch_chats.dart';
import 'package:chatloom/personal/wear/watch_protocol.dart';
import 'package:chatloom/utils/matrix_sdk_extensions/filtered_timeline_extension.dart';
import 'package:matrix/matrix.dart';
import 'package:personal_core/personal_core.dart';

/// The open messages of one conversation: a live timeline per source chat,
/// merged by time like the phone's merged conversation.
class WatchHistory {
  WatchHistory._(this.chat, this._personal, this._timelines);

  final WatchChat chat;
  final PersonalClient _personal;
  final Map<String, Timeline> _timelines;

  /// A failed page leaves an SDK timeline unable to page again; the next
  /// request then opens a new window.
  bool broken = false;

  static const _pageSize = 50;
  static const _maxPages = 8;

  static Future<WatchHistory> open(
    WatchChat chat,
    PersonalClient personal,
  ) async {
    final sources = [
      for (final source in chat.sources)
        // An invitation has no history to show yet.
        if (source.membership == Membership.join) source,
    ];
    final opened = await Future.wait([
      for (final source in sources) source.getTimeline(limit: _pageSize),
    ], cleanUp: (timeline) => timeline.cancelSubscriptions());
    return WatchHistory._(chat, personal, {
      for (final (index, source) in sources.indexed) source.id: opened[index],
    });
  }

  void close() {
    for (final timeline in _timelines.values) {
      timeline.cancelSubscriptions();
    }
  }

  Timeline? timelineOf(Room room) => _timelines[room.id];

  bool get hasMore =>
      _timelines.values.any((timeline) => timeline.canRequestHistory);

  Event? find(String eventId) {
    for (final timeline in _timelines.values) {
      for (final event in timeline.events) {
        if (event.eventId == eventId) return event;
      }
    }
    return null;
  }

  static const _singleTypes = {
    EventTypes.Message,
    EventTypes.Sticker,
    EventTypes.Encrypted,
    EventTypes.CallInvite,
    PollEventContent.startType,
  };

  /// The rows shown, newest first, by the phone's visibility rules. State
  /// changes ("Anna joined"), folded on the phone, have no row here.
  List<Event> get rows {
    if (!chat.merged) {
      final events = _timelines[chat.room.id]?.events ?? const <Event>[];
      return [
        for (final event in events.filterByVisibleInGui())
          if (_singleTypes.contains(event.type)) event,
      ];
    }
    final members = [for (final source in chat.sources) _personal.ref(source)];
    final buffer = MergedTimelineBuffer<Event>(members);
    for (final (index, source) in chat.sources.indexed) {
      final timeline = _timelines[source.id];
      final more = timeline?.canRequestHistory ?? false;
      buffer.addPage(
        member: members[index],
        events: [
          for (final event in timeline?.events ?? const <Event>[])
            if (isMergedChatRow(event))
              MergedEvent(
                source: _personal.source(event),
                timestamp: event.originServerTs,
                isOutgoing: event.senderId == source.client.userID,
                value: event,
              ),
        ],
        hasMore: more,
        cursor: more ? timeline!.events.lastOrNull?.eventId ?? 'initial' : null,
      );
    }
    return [for (final merged in buffer.coveredEvents.reversed) merged.value];
  }

  /// Up to [limit] rows older than [cursor] (newest first), loading older
  /// history while [budget] allows. A page may come back short or empty with
  /// [WatchPage.hasMore] set; asking again continues.
  Future<WatchPage> page(
    WatchCursor? cursor, {
    required int limit,
    required WatchBudget budget,
    required Duration atMost,
  }) async {
    final clock = Stopwatch()..start();
    var idle = 0;
    for (var round = 0; round < _maxPages; round++) {
      final left = atMost - clock.elapsed;
      final older = cursor?.after(rows) ?? rows;
      if (older.length >= limit || !hasMore || broken || idle > 1) break;
      if (left <= const Duration(milliseconds: 200)) break;
      final before = _loaded;
      try {
        await budget.wait(
          Future.wait([
            for (final timeline in _timelines.values)
              if (timeline.canRequestHistory)
                timeline.requestHistory(historyCount: _pageSize),
          ]),
          atMost: left,
        );
      } catch (_) {
        // Offline or slow: what is on the phone is shown, more later.
        broken = true;
      }
      if (_loaded == before) idle++;
    }
    final older = cursor?.after(rows) ?? rows;
    return WatchPage(
      older.take(limit).toList(growable: false),
      hasMore: older.length > limit || hasMore,
    );
  }

  int get _loaded => _timelines.values.fold(
    0,
    (count, timeline) => count + timeline.events.length,
  );
}

class WatchPage {
  /// Newest first.
  final List<Event> rows;
  final bool hasMore;
  const WatchPage(this.rows, {required this.hasMore});
}

/// The oldest row a watch has; opaque to it.
class WatchCursor {
  final int ts;
  final String eventId;
  const WatchCursor(this.ts, this.eventId);

  WatchCursor.of(Event event)
    : this(event.originServerTs.millisecondsSinceEpoch, event.eventId);

  factory WatchCursor.decode(String value) {
    try {
      final parts = utf8
          .decode(base64Url.decode(base64Url.normalize(value)))
          .split('|');
      return WatchCursor(int.parse(parts.first), parts.skip(1).join('|'));
    } on FormatException {
      throw WatchError.badRequest;
    }
  }

  String encode() =>
      base64Url.encode(utf8.encode('$ts|$eventId')).replaceAll('=', '');

  /// The rows of [newestFirst] older than this one.
  List<Event> after(List<Event> newestFirst) {
    final index = newestFirst.indexWhere((event) => event.eventId == eventId);
    if (index >= 0) return newestFirst.sublist(index + 1);
    // Not loaded (yet), deleted, or a sent echo that got its server id.
    return [
      for (final event in newestFirst)
        if (event.originServerTs.millisecondsSinceEpoch < ts) event,
    ];
  }
}
