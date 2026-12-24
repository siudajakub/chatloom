// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';

import 'package:matrix/matrix.dart';

/// Telegram opens a chat with its messages already in place: the tap starts
/// reading the room's timeline from the local store, and the chat route is
/// pushed once it is ready (or after [maxWait]), so the page slides in with
/// its rows instead of a placeholder.
///
/// The SDK binds a timeline's callbacks when the timeline is created; a
/// preload forwards them to the chat page that adopts it. Only the chat being
/// opened is preloaded: one room, or every source of a merged person. A newer
/// tap, or a chat that opens other rooms, cancels it. Nothing is sent: opening
/// a timeline only reads.
class ChatTimelinePreload {
  ChatTimelinePreload._(this.room) {
    future = Future.sync(
      () => room.getTimeline(
        onUpdate: () => _onUpdate?.call(),
        onInsert: (index) => _onInsert?.call(index),
        onNewEvent: () => _onNewEvent?.call(),
      ),
    );
    future.then<void>((loaded) {
      if (_discarded) {
        loaded.cancelSubscriptions();
      } else {
        timeline = loaded;
      }
    }, onError: (Object _) {});
  }

  /// The longest a tap waits for the timeline before the route is pushed
  /// anyway (the chat then shows the timeline as soon as it arrives).
  static const Duration maxWait = Duration(milliseconds: 100);

  final Room room;
  late final Future<Timeline> future;

  /// The loaded timeline, once [future] completed.
  Timeline? timeline;

  void Function()? _onUpdate;
  void Function(int index)? _onInsert;
  void Function()? _onNewEvent;
  bool _adopted = false;
  bool _discarded = false;

  static List<ChatTimelinePreload> _pending = const [];

  bool _isOf(Room other) =>
      room.id == other.id && identical(room.client, other.client);

  /// Starts loading [room]'s timeline and completes when it is ready, after
  /// [wait] at the latest, or at once on an error (the chat then loads it
  /// itself and shows its own retry).
  static Future<void> warm(Room room, {Duration wait = maxWait}) =>
      warmAll([room], wait: wait);

  /// [warm] for every source of a merged person, together within one [wait]:
  /// the tap waits for all of them, but for a slow one no longer than for an
  /// ordinary chat.
  static Future<void> warmAll(
    Iterable<Room> rooms, {
    Duration wait = maxWait,
  }) async {
    _discardPending();
    final preloads = _pending = [
      for (final room in rooms) ChatTimelinePreload._(room),
    ];
    try {
      await Future.wait([
        for (final preload in preloads)
          preload.future.then<void>((_) {}, onError: (Object _) {}),
      ]).timeout(wait);
    } catch (_) {
      // Too slow: navigate anyway.
    }
  }

  /// The preload of [room], handed over to exactly one chat page.
  static ChatTimelinePreload? take(Room room) => takeAll([room]).firstOrNull;

  /// The preloads of [rooms], handed over to exactly one page. Any other
  /// pending preload is dropped.
  static List<ChatTimelinePreload> takeAll(Iterable<Room> rooms) {
    final pending = _pending;
    _pending = const [];
    final taken = <ChatTimelinePreload>[];
    for (final preload in pending) {
      if (rooms.any(preload._isOf)) {
        taken.add(preload);
      } else {
        preload.discard();
      }
    }
    return taken;
  }

  static void _discardPending() {
    for (final preload in _pending) {
      preload.discard();
    }
    _pending = const [];
  }

  /// Drops a pending preload of [room] that no page will adopt: the chat
  /// already showing [room] was navigated to again (a second tap on its
  /// inbox row keeps the page), so the preloaded timeline would otherwise
  /// stay subscribed, collecting that room's events, until the next tap.
  static void discardFor(Room room) {
    if (_pending.any((preload) => preload._isOf(room))) _discardPending();
  }

  /// Routes the timeline's SDK callbacks to the adopting chat.
  void adopt({
    required void Function() onUpdate,
    void Function(int index)? onInsert,
    void Function()? onNewEvent,
  }) {
    _adopted = true;
    _onUpdate = onUpdate;
    _onInsert = onInsert;
    _onNewEvent = onNewEvent;
  }

  /// Cancels a preload that no chat adopts (it opened at an event).
  void discard() {
    if (_adopted) return;
    _discarded = true;
    timeline?.cancelSubscriptions();
    timeline = null;
  }
}
