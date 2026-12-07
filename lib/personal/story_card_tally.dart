// SPDX-License-Identifier: AGPL-3.0-or-later

/// Inbox unread counts that count an Instagram story reply once.
///
/// The homeserver counts the bridge's story card and the reply text as two
/// notifications (`lib/personal/story_reply.dart`). ChatLoom watches events
/// as they arrive from sync and remembers, per chat, the cards a story reply
/// absorbed while the chat is unread; [storyAdjustedUnread] subtracts them
/// from the server count, never below one while anything is unread. Reading
/// the chat (server count zero) forgets them.
///
/// The record is in memory: a pair that arrived before the app started
/// counts twice until the chat is read. A notification count from a push
/// payload (the app icon badge in the background) is the server's.
library;

import 'dart:async';

import 'package:chatloom/personal/story_reply.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:matrix/matrix.dart';

class StoryCardTally {
  StoryCardTally._(this.client) {
    _subscriptions
      ..add(client.onTimelineEvent.stream.listen(note))
      ..add(client.onSync.stream.listen((_) => _forgetRead()));
  }

  final Client client;
  final _subscriptions = <StreamSubscription>[];

  /// Newest message event seen per room (the candidate card).
  final _previous = <String, Event>{};

  /// Absorbed card event ids per unread room.
  final _cards = <String, Set<String>>{};

  static final _tallies = Expando<StoryCardTally>('story card tally');

  /// The tally of [client], started on first use.
  static StoryCardTally of(Client client) =>
      _tallies[client] ??= StoryCardTally._(client);

  /// Records [event] (an event that arrived from sync).
  @visibleForTesting
  void note(Event event) {
    if (event.type != EventTypes.Message) return;
    final roomId = event.room.id;
    final previous = _previous[roomId];
    _previous[roomId] = event;
    if (previous == null || event.senderId == client.userID) return;
    if (StoryReply.isLead(event) && StoryReplies.pairs(event, previous)) {
      (_cards[roomId] ??= <String>{}).add(previous.eventId);
    }
  }

  /// Cards absorbed by story replies in [room] since it was last read.
  int absorbedCards(Room room) {
    final cards = _cards[room.id];
    if (cards == null) return 0;
    if (room.notificationCount <= 0) {
      _cards.remove(room.id);
      return 0;
    }
    return cards.length;
  }

  void _forgetRead() {
    if (_cards.isEmpty) return;
    _cards.removeWhere(
      (roomId, _) => (client.getRoomById(roomId)?.notificationCount ?? 0) <= 0,
    );
  }

  @visibleForTesting
  Future<void> dispose() async {
    for (final s in _subscriptions) {
      await s.cancel();
    }
    _tallies[client] = null;
  }
}

/// [room]'s server notification count with each story reply counted once.
int storyAdjustedUnread(Room room) {
  // Started by the first inbox build, before the startup catch-up.
  final tally = StoryCardTally.of(room.client);
  final count = room.notificationCount;
  // Also forgets the record of a read chat (count zero).
  final absorbed = tally.absorbedCards(room);
  if (count <= 1 || absorbed <= 0) return count;
  final adjusted = count - absorbed;
  return adjusted < 1 ? 1 : adjusted;
}
