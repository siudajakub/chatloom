// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';

import 'package:chatloom/config/setting_keys.dart';
import 'package:chatloom/personal/inbox_projection.dart';
import 'package:chatloom/personal/media/unmetered_network.dart';
import 'package:chatloom/personal/personal_client.dart';
import 'package:chatloom/utils/matrix_sdk_extensions/filtered_timeline_extension.dart';
import 'package:chatloom/utils/mobile_sync_policy.dart';
import 'package:chatloom/utils/power_saving.dart';
import 'package:flutter/widgets.dart' show WidgetsBinding;
import 'package:matrix/matrix.dart';

/// Fills the chats the user is likely to open next after a catch-up.
///
/// After hours away a busy chat comes back "limited": the server skipped the
/// middle, and the SDK replaces the stored history by the newest events. Many
/// of those are reactions or delivery reports, so the chat would open with a
/// few messages and load the rest in front of the user. This stores one older
/// page for the first pinned or unread chats of the inbox, one after another.
///
/// Only while the app is on screen and its sync loop runs: never for a push,
/// never with Battery Saver on, and with Data saver only on Wi-Fi. An open
/// chat pages its own history. The page is ordinary room history
/// ([Room.requestHistory]): it continues at the room's cursor and is dropped
/// when a sync moved that cursor meanwhile. Nothing is sent or marked read.
class CatchUpRefill {
  CatchUpRefill(
    this.client, {
    bool Function()? allowed,
    List<Room> Function(Set<String> limited)? select,
    this.settle = const Duration(seconds: 2),
  }) : _allowed = allowed ?? (() => allowedNow(client)),
       _select = select ?? ((limited) => candidates(client, limited)) {
    _syncs = client.onSync.stream.listen(_note);
    _status = client.onSyncStatus.stream.listen((status) {
      if (status.status == SyncStatus.finished) _schedule();
    });
  }

  /// At most this many chats per catch-up.
  static const int maxChats = 5;

  /// How far down the inbox a chat may be to count as "opened next".
  static const int inboxRows = 12;

  /// A chat with this many drawable messages stored fills the screen.
  static const int enoughRows = 20;
  static const int pageSize = 50;

  final Client client;

  /// Lets the chat being opened and the inbox go first.
  final Duration settle;
  final bool Function() _allowed;
  final List<Room> Function(Set<String> limited) _select;
  final Set<String> _limited = {};
  late final StreamSubscription<SyncUpdate> _syncs;
  late final StreamSubscription<SyncStatusUpdate> _status;
  Timer? _timer;
  bool _running = false;
  bool _disposed = false;

  static final _attached = Expando<CatchUpRefill>('catch-up refill');

  static void attach(Client client) =>
      _attached[client] ??= CatchUpRefill(client);

  static bool allowedNow(Client client) =>
      client.isLogged() &&
      client.backgroundSync &&
      mobileSyncRunsIn(WidgetsBinding.instance.lifecycleState) &&
      !PowerSaving.active.value &&
      (!AppSettings.personalDataSaver.value ||
          UnmeteredNetwork.available.value);

  /// The chats of [limited] behind the first pinned or unread inbox rows.
  static List<Room> candidates(Client client, Set<String> limited) {
    final projection = InboxProjection.snapshot(PersonalClient.of(client));
    final result = <Room>[];
    for (final row
        in projection
            .select(projection.buildIndex(client.rooms))
            .take(inboxRows)) {
      if (!projection.metadataFor(row).isPinned &&
          projection.unreadCount(row) == 0) {
        continue;
      }
      final group = projection.groupFor(row);
      for (final room
          in group == null ? [row] : projection.activeSourcesOf(group)) {
        if (limited.contains(room.id)) result.add(room);
        if (result.length == maxChats) return result;
      }
    }
    return result;
  }

  void _note(SyncUpdate sync) {
    // The initial sync is "limited" everywhere and has nothing to catch up.
    if (!client.backgroundSync || client.prevBatch == null) return;
    sync.rooms?.join?.forEach((roomId, update) {
      if (update.timeline?.limited == true) _limited.add(roomId);
    });
  }

  void _schedule() {
    if (_disposed || _running || _limited.isEmpty) return;
    _timer ??= Timer(settle, () {
      _timer = null;
      unawaited(_run());
    });
  }

  Future<void> _run() async {
    if (_disposed || _running) return;
    _running = true;
    final limited = {..._limited};
    _limited.clear();
    try {
      if (!_allowed()) return;
      for (final room in _select(limited)) {
        if (_disposed || !_allowed()) return;
        await _refill(room);
      }
    } catch (error) {
      // Offline or refused: an opened chat loads its own history as before.
      Logs().d('Catch-up refill stopped', error.runtimeType);
    } finally {
      _running = false;
    }
  }

  Future<void> _refill(Room room) async {
    if (room.membership != Membership.join || room.prev_batch == null) return;
    final stored = await client.database.getEventList(room, limit: pageSize);
    if (stored.filterByVisibleInGui().length >= enoughRows) return;
    if (_disposed || !_allowed()) return;
    await room.requestHistory(historyCount: pageSize);
  }

  void dispose() {
    _disposed = true;
    _timer?.cancel();
    unawaited(_syncs.cancel());
    unawaited(_status.cancel());
  }
}
