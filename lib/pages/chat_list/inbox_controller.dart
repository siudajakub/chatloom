// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';

import 'package:chatloom/personal/delivery_ticks.dart';
import 'package:chatloom/personal/inbox_projection.dart';
import 'package:chatloom/personal/network_chat_actions.dart';
import 'package:chatloom/personal/own_sender.dart';
import 'package:chatloom/personal/performance_probe_client.dart';
import 'package:chatloom/personal/personal_client.dart';
import 'package:chatloom/personal/presence_status.dart';
import 'package:chatloom/personal/ui/notion_network_adapter.dart';
import 'package:chatloom/personal/ui/notion_network_filter.dart';
import 'package:chatloom/utils/owned_async_wait.dart';
import 'package:flutter/foundation.dart';
import 'package:matrix/matrix.dart';

/// Holds the computed inbox of one account so builds, search keystrokes and
/// filter changes only select over cached records.
///
/// * Sync updates recompute only the rooms listed in `SyncUpdate.rooms`
///   (whole index for new/left rooms, merged persons, spaces or new bridges).
/// * Personal store changes rebuild the index (private metadata may affect
///   every record), except draft-only changes: a composer saving its draft
///   refreshes that conversation's record in place ([InboxIndex.updateDrafts]).
/// * Views re-filter and re-sort only when [selectionGeneration] moves; the
///   network list is rescanned only when a changed room's networks moved.
/// * A change to a quiet inbox (no refresh within [debounce]) is published
///   at once, so a single new message shows without delay. Changes right
///   after a refresh are coalesced: [debounce] after the last change, at
///   most [maxWait] after the first one.
/// * Sync status only notifies on error/recovered and first-sync transitions.
/// * While [active] is false (the inbox route is covered by a chat), changes
///   are only recorded; one refresh runs when the inbox is shown again.
class InboxController extends ChangeNotifier {
  final Client client;
  final PersonalClient personal;
  final Duration debounce;
  final Duration maxWait;
  InboxController(
    this.client,
    this.personal, {
    this.debounce = const Duration(milliseconds: 250),
    this.maxWait = const Duration(seconds: 1),
    Future<void>? localReady,
    this.startupCatchUp = Duration.zero,
    this.beforeFirstRows,
  }) {
    _failed = client.onSyncStatus.value?.status == SyncStatus.error;
    _loading = client.prevBatch == null;
    _subscriptions.addAll([
      client.onSync.stream.listen(_onSync, onError: (_) {}),
      client.onSyncStatus.stream.listen(_onStatus, onError: (_) {}),
      personal.changeDetails.listen(_onPersonalChange, onError: (_) {}),
      client.onRoomState.stream.listen(_onRoomState, onError: (_) {}),
      // A bridge report about a row's last own message (delivery ticks).
      BridgeDeliveryLedger.of(
        client,
      ).changes.listen((room) => _mark(rooms: [room]), onError: (_) {}),
      // A chat hidden while its network deletion runs, or restored.
      NetworkChatActions.changes(
        client,
      ).listen((_) => _mark(all: true), onError: (_) {}),
    ]);
    if (localReady != null ||
        client.roomsLoading != null ||
        client.accountDataLoading != null) {
      _hydrating = true;
      unawaited(_restore(localReady));
    }
  }

  /// How long an existing inbox waits for the network catch-up after the
  /// local restore. Zero by default (J, 2026-11-24): saved chats show at
  /// once and the catch-up moves rows into place. Encrypted local metadata
  /// must still finish before rows can be classified.
  final Duration startupCatchUp;

  /// Runs once local records are complete (hidden rows are known), right
  /// before the first rows show. Whoever passes it bounds it: the avatars of
  /// the first screen are read from disk here.
  final Future<void>? Function()? beforeFirstRows;
  bool _hydrating = false;
  bool get localLoadFailed => _localLoadFailed;
  bool _localLoadFailed = false;
  Timer? _startupTimer;
  Completer<void>? _startupDeadline;
  final _startupWait = OwnedAsyncWait();

  /// Reopen local state after a recoverable storage error. Repeated taps
  /// share the active restoration and never start extra reads.
  void retryLocal(Future<void> Function() load) {
    if (_detached || _hydrating) return;
    _localLoadFailed = false;
    _hydrating = true;
    _mark(touch: true);
    unawaited(_restore(Future<void>.sync(load)));
  }

  Future<void> _restore(Future<void>? localReady) async {
    // Observe a failed initial request immediately, even while disk reads
    // are still pending. The SDK continues its own retry loop.
    final catchUp = client.firstSyncReceived?.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    try {
      final restored = await _startupWait.until(
        Future.wait<dynamic>([
          if (client.roomsLoading != null) client.roomsLoading!,
          if (client.accountDataLoading != null) client.accountDataLoading!,
          ?localReady,
        ]),
      );
      if (!restored || _detached) return;
      if (catchUp != null &&
          client.rooms.isNotEmpty &&
          startupCatchUp > Duration.zero) {
        final deadline = _startupDeadline = Completer<void>();
        _startupTimer = Timer(startupCatchUp, deadline.complete);
        await Future.any<void>([catchUp, deadline.future]);
      }
      try {
        if (!_detached) await _startupWait.until(beforeFirstRows?.call());
      } catch (_) {
        // Only a head start: the rows load their avatars themselves.
      }
    } catch (_) {
      _localLoadFailed = true;
      // Connection/storage health owns actionable errors. A failed catch-up
      // must not strand saved conversations behind an endless skeleton.
    } finally {
      _startupTimer?.cancel();
      _startupTimer = null;
      _startupDeadline = null;
      if (!_detached) {
        _hydrating = false;
        _mark(all: true, touch: true);
      }
    }
  }

  /// A worker heartbeat or diagnostic changes no inbox row: skip it. A
  /// draft save (every composer pause while typing, and its journal echo)
  /// refreshes only its conversation's row; anything else may affect every
  /// record and rebuilds the index.
  void _onPersonalChange(PersonalChange change) {
    if (!change.content) return;
    if (change.draftsOnly) {
      _markDrafts(change.entities!);
    } else {
      _mark(all: true);
    }
  }

  // Draft entities (`draft:<room>`, `draft:person:<id>`) changed since the
  // last refresh.
  final _drafts = <String>{};

  void _markDrafts(Iterable<String> entities) {
    if (_detached) return;
    _drafts.addAll(entities);
    _mark();
  }

  /// A DM's name and avatar come from the partner's member event, which is
  /// often loaded lazily from the database after start (not via sync).
  void _onRoomState(({String roomId, StrippedStateEvent state}) update) {
    if (update.state.type != EventTypes.RoomMember) return;
    final partner = client
        .getRoomById(update.roomId)
        ?.directChatMatrixIDForDisplay;
    if (partner == null || partner != update.state.stateKey) return;
    _mark(rooms: [update.roomId]);
  }

  final _subscriptions = <StreamSubscription>[];
  final _changed = <String>{};
  final _unreadStates = <String, (int, int, bool, Membership)>{};

  static (int, int, bool, Membership) _unreadState(Room room) => (
    room.notificationCount,
    room.highlightCount,
    room.markedUnread,
    room.membership,
  );
  bool _all = false, _touched = false, _detached = false;
  Timer? _timer;
  // Runs for [debounce] after each refresh: changes inside it are coalesced.
  Timer? _cooldown;
  // A refresh is already due at once (leading edge of a quiet inbox).
  bool _leading = false;
  DateTime? _firstPending;
  InboxIndex? _index;
  List<String> _networks = const [];
  bool _failed = false, _loading = true;

  /// Increments on every published change (rows read live room data).
  int generation = 0;

  /// Increments only when a published change may alter which rows a view
  /// selects or their order: a new index, or an incremental update that
  /// changed a record's selection fields ([InboxIndex.sameSelection]).
  /// Selection memo keys use it, so a receipt, a delivery tick, an edit or
  /// a status flip republishes without filtering and sorting the inbox.
  int selectionGeneration = 0;

  /// Index (re)builds, incremental updates, network list scans, in-place
  /// draft updates; performance tests.
  int debugFullBuilds = 0,
      debugIncrementalUpdates = 0,
      debugNetworkScans = 0,
      debugDraftUpdates = 0;

  bool _visible = true;
  int _holds = 0;

  /// The inbox route is visible ([active] set by the inbox) or a page that
  /// shows inbox data holds it ([holdActive], e.g. the full-screen search).
  bool get active => _visible || _holds > 0;
  set active(bool value) {
    final was = active;
    _visible = value;
    _activeChanged(was);
  }

  /// Keeps publishing while the inbox route itself is covered; call the
  /// returned function to release (idempotent).
  VoidCallback holdActive() {
    final was = active;
    _holds++;
    _activeChanged(was);
    var released = false;
    return () {
      if (released) return;
      released = true;
      final was = active;
      _holds--;
      _activeChanged(was);
    };
  }

  void _activeChanged(bool was) {
    final now = active;
    if (was == now || _detached) return;
    if (now && _pending) {
      _leading = true;
      _schedule(Duration.zero);
    }
    if (!now) {
      _timer?.cancel();
      _timer = null;
      _leading = false;
    }
  }

  /// True once [detach] or [dispose] ran (no more subscriptions).
  bool get detached => _detached;

  bool get _pending =>
      _all || _touched || _changed.isNotEmpty || _drafts.isNotEmpty;

  /// True until the first sync finished.
  bool get loading => _hydrating || (client.prevBatch == null && !_failed);

  InboxIndex get index {
    final index = _index;
    if (index != null) return index;
    _rebuild();
    return _index!;
  }

  InboxProjection get projection => index.projection;

  /// Networks of non-technical chats, sorted by label.
  List<String> get networks {
    index;
    return _networks;
  }

  /// Typing is owned by each visible row's ConversationActivityBuilder.
  /// Other users' read receipts change nothing an inbox row shows: unread
  /// counts move only with new events or the account's own receipts (some
  /// servers repeat `unread_notifications` in every room entry, so it is no
  /// signal by itself). The exception is a receipt on the room's last own
  /// message: it turns the row's ticks into "read". Another is an update in
  /// which the SDK replaced the room's last event (a preview placeholder).
  /// A contact's activity status shows only in the header of an open chat.
  bool _irrelevantOnly(String roomId, JoinedRoomUpdate update) {
    final ephemeral = update.ephemeral ?? const [];
    final accountData = update.accountData ?? const [];
    final own = client.userID;
    if (own == null ||
        (ephemeral.isEmpty && accountData.isEmpty) ||
        !ephemeral.every(
          (event) =>
              event.type == 'm.typing' ||
              (event.type == 'm.receipt' && !_mentions(event.content, own)),
        ) ||
        !(update.timeline?.events?.isEmpty ?? true) ||
        !(update.state?.isEmpty ?? true) ||
        accountDataBeyondPresence(accountData) ||
        update.summary != null) {
      return false;
    }
    final room = client.getRoomById(roomId);
    final index = _index;
    if (room == null ||
        index == null ||
        !index.isCurrent(room) ||
        _unreadStates[roomId] != _unreadState(room)) {
      return false;
    }
    final receipts = ephemeral.where((event) => event.type == 'm.receipt');
    if (receipts.isEmpty) return true;
    final last = room.lastEvent;
    if (last == null || !OwnSenderResolver.of(client).isOwnEvent(last)) {
      return true;
    }
    return !receipts.any((event) => event.content.containsKey(last.eventId));
  }

  /// Whether a receipt content (`{event: {type: {user: …}}}`) names [user].
  static bool _mentions(Map<String, Object?> content, String user) {
    for (final types in content.values) {
      if (types is! Map) return true;
      for (final users in types.values) {
        if (users is! Map || users.containsKey(user)) return true;
      }
    }
    return false;
  }

  void _onSync(SyncUpdate sync) {
    final rooms = sync.rooms;
    final ids = <String>{
      for (final entry
          in rooms?.join?.entries ?? <MapEntry<String, JoinedRoomUpdate>>[])
        if (!_irrelevantOnly(entry.key, entry.value)) entry.key,
      ...?rooms?.invite?.keys,
      ...?rooms?.leave?.keys,
      ...?rooms?.knock?.keys,
    };
    final direct = sync.accountData?.any((e) => e.type == 'm.direct') == true;
    final firstSync = _loading && client.prevBatch != null;
    if (ids.isEmpty && !direct && !firstSync) {
      // Push rules and other account data are read live by visible rows.
      if (sync.accountData?.isNotEmpty == true) _mark(touch: true);
      return;
    }
    _mark(rooms: ids, all: direct, touch: firstSync);
  }

  void _onStatus(SyncStatusUpdate status) {
    final processed = status.processedRoomId;
    if (processed != null && !_hydrating && !_localLoadFailed) {
      _mark(rooms: [processed]);
    }
    final failed = status.status == SyncStatus.error;
    final loading = client.prevBatch == null;
    if (failed == _failed && loading == _loading) return;
    _failed = failed;
    _loading = loading;
    _mark(touch: true);
  }

  /// Records a change; [rooms] are refreshed individually, [all] rebuilds,
  /// [touch] only republishes (rows read live room data).
  void markChanged({
    Iterable<String> rooms = const [],
    bool all = false,
    bool touch = false,
  }) => _mark(rooms: rooms, all: all, touch: touch);

  void _mark({
    Iterable<String> rooms = const [],
    bool all = false,
    bool touch = false,
  }) {
    if (_detached) return;
    _changed.addAll(rooms);
    _all |= all;
    _touched |= touch;
    if (!_pending || !active || _leading) return;
    if (_timer == null && _cooldown == null) {
      // Quiet inbox: publish this change in the next event-loop turn (which
      // still merges updates of the same sync) instead of after [debounce].
      _leading = true;
      _schedule(Duration.zero);
      return;
    }
    final now = DateTime.now();
    final first = _firstPending ??= now;
    final latest = first.add(maxWait);
    final due = now.add(debounce);
    _schedule((due.isAfter(latest) ? latest : due).difference(now));
  }

  void _schedule(Duration delay) {
    _timer?.cancel();
    _timer = Timer(delay.isNegative ? Duration.zero : delay, refresh);
  }

  /// Applies pending changes now (also used when the inbox becomes visible).
  void refresh() {
    _timer?.cancel();
    _timer = null;
    _firstPending = null;
    _leading = false;
    if (_detached || !_pending) return;
    final probe = Stopwatch()..start();
    _cooldown?.cancel();
    _cooldown = Timer(debounce, () => _cooldown = null);
    final changed = _changed.toList();
    final drafts = _drafts.toList();
    final all = _all;
    _changed.clear();
    _drafts.clear();
    _all = _touched = false;
    var index = _index;
    if (index != null && !all && drafts.isNotEmpty) {
      final selection = index.selectionRevision;
      if (index.updateDrafts(drafts)) {
        debugDraftUpdates++;
        if (index.selectionRevision != selection) selectionGeneration++;
      } else {
        _rebuild();
        // The new index already holds the changed rooms.
        changed.clear();
        index = null;
      }
    }
    if (index != null && !all && changed.isNotEmpty) {
      final selection = index.selectionRevision;
      final networks = index.networkRevision;
      if (index.updateRooms(changed, client.rooms)) {
        debugIncrementalUpdates++;
        for (final id in changed) {
          final room = client.getRoomById(id);
          if (room != null) _unreadStates[id] = _unreadState(room);
        }
        if (index.selectionRevision != selection) selectionGeneration++;
        // Classifying every room hashes each room's member states: only a
        // changed room whose networks or technical flag moved can change
        // the list (an incremental update never touches merged persons).
        if (index.networkRevision != networks) {
          _networks = _computeNetworks(index);
        }
      } else {
        _rebuild();
      }
    } else if (index != null && all) {
      _rebuild();
    }
    generation++;
    ClientPerformanceProbe.inboxPublished(client, probe.elapsed);
    notifyListeners();
  }

  void _rebuild() {
    debugFullBuilds++;
    selectionGeneration++;
    final index = InboxProjection.snapshot(
      personal,
    ).buildIndex(client.rooms, previous: _index);
    _index = index;
    _unreadStates
      ..clear()
      ..addEntries(
        client.rooms.map((room) => MapEntry(room.id, _unreadState(room))),
      );
    _networks = _computeNetworks(index);
    _scheduleMuteExpiry();
  }

  // A timed mute ends without any sync: rebuild once at the earliest end so
  // the bell and badge colour follow (no timer while nothing is muted).
  Timer? _muteExpiry;

  void _scheduleMuteExpiry() {
    _muteExpiry?.cancel();
    _muteExpiry = null;
    if (_detached) return;
    final now = DateTime.now();
    DateTime? next;
    for (final entry in personal.values.entries) {
      if (!entry.key.startsWith('org:') || entry.value['muted'] != true) {
        continue;
      }
      final raw = entry.value['mutedUntil'];
      final until = raw is String ? DateTime.tryParse(raw) : null;
      if (until == null || !until.isAfter(now)) continue;
      if (next == null || until.isBefore(next)) next = until;
    }
    if (next == null) return;
    _muteExpiry = Timer(next.difference(now) + const Duration(seconds: 1), () {
      _muteExpiry = null;
      _mark(all: true);
    });
  }

  List<String> _computeNetworks(InboxIndex index) {
    debugNetworkScans++;
    final projection = index.projection;
    final networks = <String>{};
    for (final room in index.rooms) {
      if (projection.classifier.classify(room).technical) continue;
      networks.addAll(notionRoomNetworks(projection, room));
    }
    return networks.toList()
      ..sort((a, b) => notionNetworkLabel(a).compareTo(notionNetworkLabel(b)));
  }

  /// Stops listening immediately; [dispose] may follow later (after the
  /// widgets that listen to it have been rebuilt).
  void detach() {
    if (_detached) return;
    _detached = true;
    _startupWait.cancel();
    _startupTimer?.cancel();
    _startupTimer = null;
    final deadline = _startupDeadline;
    if (deadline != null && !deadline.isCompleted) deadline.complete();
    _timer?.cancel();
    _timer = null;
    _cooldown?.cancel();
    _cooldown = null;
    _muteExpiry?.cancel();
    _muteExpiry = null;
    for (final subscription in _subscriptions) {
      subscription.cancel();
    }
    _subscriptions.clear();
  }

  @override
  void dispose() {
    detach();
    super.dispose();
  }
}
