// SPDX-FileCopyrightText: 2019-Present Famedly GmbH
//
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:collection/collection.dart';

import '../matrix.dart';
import 'models/timeline_chunk.dart';

/// Represents the timeline of a room. The callback [onUpdate] will be triggered
/// automatically. The initial
/// event list will be retreived when created by the `room.getTimeline()` method.

class Timeline {
  final Room room;

  /// newest events will be at index 0 apparently
  List<Event> get events => chunk.events;

  /// Map of event ID to map of type to set of aggregated events
  final Map<String, Map<String, Set<Event>>> aggregatedEvents = {};

  final void Function()? onUpdate;
  final void Function(int index)? onChange;
  final void Function(int index)? onInsert;
  final void Function(int index)? onRemove;
  final void Function()? onNewEvent;

  StreamSubscription<Event>? timelineSub;
  StreamSubscription<Event>? historySub;
  StreamSubscription<SyncUpdate>? roomSub;
  StreamSubscription<String>? sessionIdReceivedSub;
  StreamSubscription<String>? cancelSendEventSub;
  bool isRequestingHistory = false;
  bool isRequestingFuture = false;
  List<Event>? _arrivalsDuringForwardPage;

  bool allowNewEvent = true;
  bool isFragmentedTimeline = false;

  final Map<String, Event> _eventCache = {};

  /// Tracks in-flight and completed relation fetches. A present key means
  /// the fetch is either in progress or already done — concurrent callers
  /// await the same future, and later callers get an already-completed
  /// future (no-op). The key is removed on failure so the fetch can be
  /// retried.
  final Map<String, Future<void>> _relationRequests = {};

  // A redaction may arrive before its response is returned by /relations.
  // Keep it for this timeline's lifetime, including while a poll is offscreen.
  final Map<String, Event> _relationRedactions = {};

  TimelineChunk chunk;

  /// Searches for the event in this timeline. If not
  /// found, requests from the server. Requested events
  /// are cached.
  Future<Event?> getEventById(String id) async {
    for (final event in events) {
      if (event.eventId == id) return event;
    }
    if (_eventCache.containsKey(id)) return _eventCache[id];
    final requestedEvent = await room.getEventById(id);
    if (requestedEvent == null) return null;
    _eventCache[id] = requestedEvent;
    return _eventCache[id];
  }

  // When fetching history, we will collect them into the `_historyUpdates` set
  // first, and then only process all events at once, once we have the full history.
  // This ensures that the entire history fetching only triggers `onUpdate` only *once*,
  // even if /sync's complete while history is being proccessed.
  bool _collectHistoryUpdates = false;

  // We confirmed, that there are no more events to load from the database.
  bool _fetchedAllDatabaseEvents = false;
  String? _lastDatabaseEventId;

  /// Fork: changes whenever the stored history changed behind this timeline's
  /// back (a limited sync replaced it, another reader stored an older page).
  /// A database read that overlaps such a change is read again.
  int _storedHistoryEpoch = 0;

  /// Fork: the next older page starts from the database again, right after
  /// the oldest event held here, so a page stored by someone else is shown
  /// in its place instead of being skipped.
  void _storedHistoryChanged() {
    _storedHistoryEpoch++;
    if (isFragmentedTimeline) return;
    _lastDatabaseEventId = null;
    _fetchedAllDatabaseEvents = false;
  }

  Future<({List<Event> events, String? lastId, bool atEnd})>
  _olderDatabaseEvents(int count) async {
    if (count <= 0) {
      return (
        events: const <Event>[],
        lastId: _lastDatabaseEventId,
        atEnd: _fetchedAllDatabaseEvents,
      );
    }
    // Event count is not an offset: SENDING is appended outside the DB limit,
    // and missing records or a concurrent sync can shift that count further.
    final ids = await room.client.database.getEventIdList(room);
    var lastId =
        _lastDatabaseEventId ??
        events.where((e) => e.status.isSynced).lastOrNull?.eventId;
    var offset = lastId == null ? 0 : ids.indexOf(lastId) + 1;
    final existing = events.map((e) => e.eventId).toSet();
    final result = <Event>[];
    // Missing stored rows still consume IDs, never imply remote EOF.
    for (var page = 0; page < 3 && offset < ids.length; page++) {
      final end = min(offset + count, ids.length);
      // Resolve the captured IDs themselves. Re-reading by numeric offset here
      // could race a sync insertion between the ID read and the event read.
      final batch = await Future.wait(
        ids
            .sublist(offset, end)
            .map((id) => room.client.database.getEventById(id, room)),
      );
      result.addAll(
        batch.whereType<Event>().where((e) => existing.add(e.eventId)),
      );
      lastId = ids[end - 1];
      offset = end;
      if (result.isNotEmpty) break;
    }
    return (events: result, lastId: lastId, atEnd: offset >= ids.length);
  }

  /// Adds the next older stored page. True when it brought events; false
  /// when the database holds nothing older ([_fetchedAllDatabaseEvents]) or
  /// kept changing meanwhile.
  Future<bool> _addOlderDatabaseEvents(int count) async {
    for (var attempt = 0; attempt < 3; attempt++) {
      if (attempt > 0) {
        // The history is being rewritten: read it after that writer is done.
        await room.client.database.transaction(() async {});
      }
      final epoch = _storedHistoryEpoch;
      final page = await _olderDatabaseEvents(count);
      if (epoch != _storedHistoryEpoch) continue;
      await _loadSenders(page.events);
      if (epoch != _storedHistoryEpoch) continue;
      // No await from here on: nothing may land between the two halves.
      _lastDatabaseEventId = page.lastId;
      _fetchedAllDatabaseEvents = page.atEnd;
      if (page.events.isEmpty) return false;
      page.events.forEach(addAggregatedEvent);
      final startIndex = events.length;
      events.addAll(page.events);
      for (var i = startIndex; i < events.length; i++) {
        onInsert?.call(i);
      }
      return true;
    }
    return false;
  }

  /// Loads the members who sent [page] from the database, each once, so its
  /// rows have their names on the first frame.
  Future<void> _loadSenders(Iterable<Event> page) async {
    for (final senderId in page.map((event) => event.senderId).toSet()) {
      if (room.getState(EventTypes.RoomMember, senderId) != null) continue;
      final dbUser = await room.client.database.getUser(senderId, room);
      if (dbUser != null) room.setState(dbUser);
    }
  }

  /// Fork: like [requestHistory], from the local database only. Returns
  /// whether older events were added.
  Future<bool> requestStoredHistory({
    int historyCount = Room.defaultHistoryCount,
  }) async {
    if (isRequestingHistory ||
        isFragmentedTimeline ||
        _fetchedAllDatabaseEvents) {
      return false;
    }
    isRequestingHistory = true;
    var added = false;
    try {
      added = await _addOlderDatabaseEvents(historyCount);
    } finally {
      isRequestingHistory = false;
      if (added) onUpdate?.call();
    }
    return added;
  }

  bool get canRequestHistory {
    if (!{Membership.join, Membership.leave}.contains(room.membership)) {
      return false;
    }
    if (events.isEmpty) return true;
    return !_fetchedAllDatabaseEvents ||
        (room.prev_batch != null && events.last.type != EventTypes.RoomCreate);
  }

  /// Request more previous events from the server. [historyCount] defines how many events should
  /// be received maximum. [filter] allows you to specify a [StateFilter] object to filter the
  /// events, which can include various criteria such as event types (e.g., [EventTypes.Message])
  /// and other state-related filters. The [StateFilter] object will have [lazyLoadMembers] set to
  /// true by default, but this can be overridden.
  /// This method does not return a value.
  Future<void> requestHistory({
    int historyCount = Room.defaultHistoryCount,
    StateFilter? filter,
  }) async {
    if (isRequestingHistory) {
      return;
    }

    isRequestingHistory = true;
    await _requestEvents(
      direction: Direction.b,
      historyCount: historyCount,
      filter: filter,
      inMemoryOnly:
          room.membership == Membership.leave &&
          room.client.syncFilter.room?.includeLeave != true,
    );
    isRequestingHistory = false;
  }

  bool get canRequestFuture => !allowNewEvent;

  /// Request more future events from the server. [historyCount] defines how many events should
  /// be received maximum. [filter] allows you to specify a [StateFilter] object to filter the
  /// events, which can include various criteria such as event types (e.g., [EventTypes.Message])
  /// and other state-related filters. The [StateFilter] object will have [lazyLoadMembers] set to
  /// true by default, but this can be overridden.
  /// This method does not return a value.
  Future<void> requestFuture({
    int historyCount = Room.defaultHistoryCount,
    StateFilter? filter,
  }) async {
    if (allowNewEvent) {
      return; // we shouldn't force to add new events if they will autatically be added
    }

    if (isRequestingFuture) return;
    isRequestingFuture = true;
    _arrivalsDuringForwardPage = [];
    try {
      await _requestEvents(
        direction: Direction.f,
        historyCount: historyCount,
        filter: filter,
      );
    } finally {
      _arrivalsDuringForwardPage = null;
      isRequestingFuture = false;
    }
  }

  Future<void> _requestEvents({
    int historyCount = Room.defaultHistoryCount,
    required Direction direction,
    StateFilter? filter,
    bool inMemoryOnly = false,
  }) async {
    onUpdate?.call();

    try {
      if (direction == Direction.b && !isFragmentedTimeline) {
        await _requestOlderEvents(historyCount, filter, inMemoryOnly);
        return;
      }
      // Look up for events in the database first. With fragmented view, we should delete the database cache
      final eventsFromStore = isFragmentedTimeline
          ? null
          : await room.client.database.getEventList(
              room,
              // The database's offset addresses synced IDs only. Pending,
              // failed and accepted local echoes live in its SENDING fragment.
              start: events.where((event) => event.status.isSynced).length,
              limit: historyCount,
            );

      if (eventsFromStore != null && eventsFromStore.isNotEmpty) {
        for (final e in eventsFromStore) {
          addAggregatedEvent(e);
        }
        await _loadSenders(eventsFromStore);

        events.insertAll(0, eventsFromStore);
        final startIndex = eventsFromStore.length;
        const endIndex = 0;
        for (var i = startIndex; i > endIndex; i--) {
          onInsert?.call(i);
        }
      } else if (isFragmentedTimeline || _fetchedAllDatabaseEvents) {
        Logs().i('No more events found in the store. Request from server...');

        if (isFragmentedTimeline || inMemoryOnly) {
          await getRoomEvents(
            historyCount: historyCount,
            direction: direction,
            filter: filter,
          );
        } else {
          if (room.prev_batch == null) {
            Logs().i('No more events to request from server...');
          } else {
            await room.requestHistory(
              historyCount: historyCount,
              direction: direction,
              onHistoryReceived: () {
                _collectHistoryUpdates = true;
              },
              filter: filter,
            );
          }
        }
      }
    } finally {
      _collectHistoryUpdates = false;
      isRequestingHistory = false;
      onUpdate?.call();
    }
  }

  /// The older half of [_requestEvents] for a live timeline: the database
  /// first, then the server.
  Future<void> _requestOlderEvents(
    int historyCount,
    StateFilter? filter,
    bool inMemoryOnly,
  ) async {
    for (var attempt = 0; attempt < 3; attempt++) {
      if (await _addOlderDatabaseEvents(historyCount)) return;
      if (!_fetchedAllDatabaseEvents) return;
      Logs().i('No more events found in the store. Request from server...');
      if (inMemoryOnly) {
        await getRoomEvents(
          historyCount: historyCount,
          direction: Direction.b,
          filter: filter,
        );
        return;
      }
      if (room.prev_batch == null) {
        Logs().i('No more events to request from server...');
        return;
      }
      var superseded = false;
      await room.requestHistory(
        historyCount: historyCount,
        onHistoryReceived: () => _collectHistoryUpdates = true,
        onSuperseded: () => superseded = true,
        filter: filter,
      );
      // Superseded: a sync or another reader moved the room's cursor while
      // this page was on its way. Continue from the stored history of now.
      if (!superseded) return;
    }
  }

  /// Request more previous events from the server. [historyCount] defines how much events should
  /// be received maximum. When the request is answered, [onHistoryReceived] will be triggered **before**
  /// the historical events will be published in the onEvent stream. [filter] allows you to specify a
  /// [StateFilter] object to filter the  events, which can include various criteria such as
  /// event types (e.g., [EventTypes.Message]) and other state-related filters.
  /// The [StateFilter] object will have [lazyLoadMembers] set to true by default, but this can be overridden.
  /// Returns the actual count of received timeline events.
  Future<int> getRoomEvents({
    int historyCount = Room.defaultHistoryCount,
    direction = Direction.b,
    StateFilter? filter,
  }) async {
    // Ensure stateFilter is not null and set lazyLoadMembers to true if not already set
    filter ??= StateFilter(lazyLoadMembers: true);
    filter.lazyLoadMembers ??= true;

    final from = direction == Direction.b ? chunk.prevBatch : chunk.nextBatch;
    final resp = await room.client.getRoomEvents(
      room.id,
      direction,
      from: from,
      limit: historyCount,
      filter: jsonEncode(filter.toJson()),
    );

    if (resp.end == null) {
      Logs().w('We reached the end of the timeline');
    }

    final newNextBatch = direction == Direction.b ? resp.start : resp.end;
    final newPrevBatch = direction == Direction.b ? resp.end : resp.start;

    final type = direction == Direction.b
        ? EventUpdateType.history
        : EventUpdateType.timeline;

    if ((resp.state?.length ?? 0) == 0 &&
        resp.start != resp.end &&
        newPrevBatch != null &&
        newNextBatch != null) {
      if (type == EventUpdateType.history) {
        Logs().w(
          '[nav] we can still request history prevBatch: $type $newPrevBatch',
        );
      } else {
        Logs().w(
          '[nav] we can still request timeline nextBatch: $type $newNextBatch',
        );
      }
    }

    final newEvents = resp.chunk
        .map((e) => Event.fromMatrixEvent(e, room))
        .toList();

    final reachesLive =
        !allowNewEvent &&
        direction == Direction.f &&
        (resp.start == resp.end || resp.end == null);
    if (reachesLive) {
      newEvents.addAll(
        await room.client.database.getEventList(room, onlySending: true),
      );
    }

    // Try to decrypt encrypted events but don't update the database.
    if (room.encrypted && room.client.encryptionEnabled) {
      for (var i = 0; i < newEvents.length; i++) {
        if (newEvents[i].type == EventTypes.Encrypted) {
          newEvents[i] = await room.client.encryption!.decryptRoomEvent(
            newEvents[i],
          );
        }
      }
    }

    // Fork: a limited sync replaced this timeline while the older page was on
    // its way; it does not follow the new oldest event.
    if (direction == Direction.b && chunk.prevBatch != from) return 0;

    // update chunk anchors
    if (type == EventUpdateType.history) {
      chunk.prevBatch = newPrevBatch ?? '';

      final offset = chunk.events.length;

      chunk.events.addAll(newEvents);

      for (var i = 0; i < newEvents.length; i++) {
        onInsert?.call(i + offset);
      }
    } else {
      chunk.nextBatch = newNextBatch ?? '';
      chunk.events.insertAll(0, newEvents.reversed);

      for (var i = 0; i < newEvents.length; i++) {
        onInsert?.call(i);
      }
      if (reachesLive) {
        // Keep both the old cursor and retry eligibility until the terminal
        // page and the local outbox have been read and decrypted. Replay any
        // arrivals overlapping the request through the normal ID/txid merge.
        allowNewEvent = true;
        for (final event in _arrivalsDuringForwardPage ?? const <Event>[]) {
          _handleEventUpdate(event, EventUpdateType.timeline, update: false);
        }
      }
    }

    await Future.wait(
      newEvents
          .where((event) => event.type == PollEventContent.startType)
          .map(
            (event) => fetchAggregatedEvents(
              event.eventId,
              RelationshipTypes.reference,
            ),
          ),
    );

    if (onUpdate != null) {
      onUpdate!();
    }
    return resp.chunk.length;
  }

  Timeline({
    required this.room,
    this.onUpdate,
    this.onChange,
    this.onInsert,
    this.onRemove,
    this.onNewEvent,
    required this.chunk,
  }) {
    timelineSub = room.client.onTimelineEvent.stream.listen(
      (event) => _handleEventUpdate(event, EventUpdateType.timeline),
    );
    historySub = room.client.onHistoryEvent.stream.listen(
      (event) => _handleEventUpdate(event, EventUpdateType.history),
    );

    // If the timeline is limited we want to clear our events cache
    roomSub = room.client.onSync.stream
        .where((sync) => sync.rooms?.join?[room.id]?.timeline?.limited == true)
        .listen(_removeEventsNotInThisSync);

    sessionIdReceivedSub = room.onSessionKeyReceived.stream.listen(
      _sessionKeyReceived,
    );
    cancelSendEventSub = room.client.onCancelSendEvent.stream.listen(
      _cleanUpCancelledEvent,
    );

    // we want to populate our aggregated events
    for (final e in events) {
      addAggregatedEvent(e);
    }

    // we are using a fragmented timeline
    if (chunk.nextBatch != '') {
      allowNewEvent = false;
      isFragmentedTimeline = true;
      // fragmented timelines never read from the database.
      _fetchedAllDatabaseEvents = true;
    }
  }

  void _cleanUpCancelledEvent(String eventId) {
    final i = _findEvent(event_id: eventId);
    if (i < events.length) {
      removeAggregatedEvent(events[i]);
      events.removeAt(i);
      onRemove?.call(i);
      onUpdate?.call();
    }
  }

  /// Removes all entries from [events] which are not in this SyncUpdate.
  void _removeEventsNotInThisSync(SyncUpdate sync) {
    // A limited sync replaces the live fragment. A reader paging through
    // event context still owns that historical page and its two cursors.
    if (!allowNewEvent) return;
    final update = sync.rooms?.join?[room.id]?.timeline;
    final keepEventIds = {...?update?.events?.map((e) => e.eventId)};
    // Fork: messages not accepted yet live outside the synced history and
    // stay; the sync says nothing about them.
    events.removeWhere(
      (e) => e.status.isSent && !keepEventIds.contains(e.eventId),
    );
    // Fork: older pages continue right before this sync's events, also for a
    // page read or requested before it.
    if (isFragmentedTimeline) chunk.prevBatch = update?.prevBatch ?? '';
    _storedHistoryChanged();
  }

  /// Fork: whether an unknown history [Event] may be appended as the oldest.
  /// Pages this timeline asked for may. A page stored by another reader of
  /// the room (a second timeline, the catch-up refill) follows the oldest
  /// *stored* event: when older stored events are not loaded here yet it
  /// would leave a silent gap, so it stays in the database until this
  /// timeline pages there.
  bool _continuesHistory() {
    if (isFragmentedTimeline) return false;
    if (_collectHistoryUpdates || _fetchedAllDatabaseEvents) return true;
    if (events.isNotEmpty) {
      _storedHistoryChanged();
      return false;
    }
    // Nothing was stored: this page starts the history.
    _fetchedAllDatabaseEvents = true;
    return true;
  }

  /// Don't forget to call this before you dismiss this object!
  void cancelSubscriptions() {
    // ignore: discarded_futures
    timelineSub?.cancel();
    // ignore: discarded_futures
    historySub?.cancel();
    // ignore: discarded_futures
    roomSub?.cancel();
    // ignore: discarded_futures
    sessionIdReceivedSub?.cancel();
    // ignore: discarded_futures
    cancelSendEventSub?.cancel();
  }

  Future<void> _sessionKeyReceived(String sessionId) async {
    var decryptAtLeastOneEvent = false;
    Future<void> decryptFn() async {
      final encryption = room.client.encryption;
      if (!room.client.encryptionEnabled || encryption == null) {
        return;
      }
      for (var i = 0; i < events.length; i++) {
        if (events[i].type == EventTypes.Encrypted &&
            events[i].messageType == MessageTypes.BadEncrypted &&
            events[i].content['session_id'] == sessionId) {
          events[i] = await encryption.decryptRoomEvent(
            events[i],
            store: true,
            updateType: EventUpdateType.history,
          );
          addAggregatedEvent(events[i]);
          onChange?.call(i);
          if (events[i].type != EventTypes.Encrypted) {
            decryptAtLeastOneEvent = true;
          }
        }
      }
    }

    await room.client.database.transaction(decryptFn);
    if (decryptAtLeastOneEvent) onUpdate?.call();
  }

  /// Request the keys for undecryptable events of this timeline
  void requestKeys({
    bool tryOnlineBackup = true,
    bool onlineKeyBackupOnly = true,
  }) {
    for (final event in events) {
      if (event.type == EventTypes.Encrypted &&
          event.messageType == MessageTypes.BadEncrypted &&
          event.content['can_request_session'] == true) {
        final sessionId = event.content.tryGet<String>('session_id');
        final senderKey = event.content.tryGet<String>('sender_key');
        if (sessionId != null && senderKey != null) {
          room.client.encryption?.keyManager.maybeAutoRequest(
            room.id,
            sessionId,
            senderKey,
            tryOnlineBackup: tryOnlineBackup,
            onlineKeyBackupOnly: onlineKeyBackupOnly,
          );
        }
      }
    }
  }

  /// Set the read marker to the last synced event in this timeline.
  Future<void> setReadMarker({String? eventId, bool? public}) async {
    eventId ??= events
        .firstWhereOrNull((event) => event.status.isSynced)
        ?.eventId;
    if (eventId == null) return;
    return room.setReadMarker(eventId, mRead: eventId, public: public);
  }

  int _findEvent({String? event_id, String? unsigned_txid}) {
    // we want to find any existing event where either the passed event_id or the passed unsigned_txid
    // matches either the event_id or transaction_id of the existing event.
    // For that we create two sets, searchNeedle, what we search, and searchHaystack, where we check if there is a match.
    // Now, after having these two sets, if the intersect between them is non-empty, we know that we have at least one match in one pair,
    // thus meaning we found our element.
    final searchNeedle = <String>{};
    if (event_id != null) {
      searchNeedle.add(event_id);
    }
    if (unsigned_txid != null) {
      searchNeedle.add(unsigned_txid);
    }
    int i;
    for (i = 0; i < events.length; i++) {
      final searchHaystack = <String>{events[i].eventId};

      final txnid = events[i].transactionId;
      if (txnid != null) {
        searchHaystack.add(txnid);
      }
      if (searchNeedle.intersection(searchHaystack).isNotEmpty) {
        break;
      }
    }
    return i;
  }

  void _removeEventFromSet(Set<Event> eventSet, Event event) {
    eventSet.removeWhere(
      (e) =>
          e.matchesEventOrTransactionId(event.eventId) ||
          event.unsigned != null &&
              e.matchesEventOrTransactionId(event.transactionId),
    );
  }

  void addAggregatedEvent(Event event) {
    if (event.type == EventTypes.Redaction && event.redacts != null) {
      _relationRedactions[event.redacts!] = event;
      for (final entry in aggregatedEvents.entries) {
        final references = entry.value[RelationshipTypes.reference];
        if (references == null) continue;
        var changed = false;
        for (final response in references) {
          if (response.type == PollEventContent.responseType &&
              response.eventId == event.redacts) {
            // Keep the reference bucket, but strip the response contents.
            // A tombstone prevents an older vote from becoming current.
            response.setRedactionEvent(event);
            changed = true;
          }
        }
        if (changed && onChange != null) {
          final index = _findEvent(event_id: entry.key);
          if (index < events.length) onChange?.call(index);
        }
      }
    }
    // we want to add an event to the aggregation tree
    final relationshipType = event.relationshipType;
    final relationshipEventId = event.relationshipEventId;
    if (relationshipType == null || relationshipEventId == null) {
      return; // nothing to do
    }
    if (event.type == PollEventContent.responseType) {
      final redaction = _relationRedactions[event.eventId];
      if (redaction != null) event.setRedactionEvent(redaction);
    }
    final e =
        (aggregatedEvents[relationshipEventId] ??=
                <String, Set<Event>>{})[relationshipType] ??=
            <Event>{};
    // remove a potential old event
    _removeEventFromSet(e, event);
    // add the new one
    e.add(event);
    if (onChange != null) {
      final index = _findEvent(event_id: relationshipEventId);
      onChange?.call(index);
    }
  }

  void removeAggregatedEvent(Event event) {
    aggregatedEvents.remove(event.eventId);
    if (event.transactionId != null) {
      aggregatedEvents.remove(event.transactionId);
    }
    for (final types in aggregatedEvents.values) {
      for (final e in types.values) {
        _removeEventFromSet(e, event);
      }
    }
  }

  /// Fetches related events from the server using the `/relations` API and
  /// injects them into [aggregatedEvents]. Useful for fragmented timelines
  /// where aggregated events (e.g. poll responses) may not be in the
  /// current timeline chunk.
  ///
  /// Paginates through all results and deduplicates via [addAggregatedEvent].
  /// Skips if this relation has already been fetched. Concurrent calls for the
  /// same relation are coalesced into a single request.
  /// [throwOnError] lets an explicit result presenter show a partial/error
  /// state. Background callers keep the existing best-effort behavior.
  Future<void> fetchAggregatedEvents(
    String eventId,
    String relType, {
    String? eventType,
    bool throwOnError = false,
  }) async {
    final key = eventType != null
        ? '$eventId:$relType:$eventType'
        : '$eventId:$relType';

    final future = _relationRequests[key] ??= _doFetchAggregatedEvents(
      eventId,
      relType,
      eventType: eventType,
    );
    try {
      await future;
    } catch (_) {
      if (identical(_relationRequests[key], future)) {
        _relationRequests.remove(key);
      }
      if (throwOnError) rethrow;
    }
  }

  Future<void> _doFetchAggregatedEvents(
    String eventId,
    String relType, {
    String? eventType,
  }) async {
    try {
      String? nextBatch;
      do {
        final GetRelatingEventsWithRelTypeResponse resp;
        if (eventType != null) {
          final r = await room.client.getRelatingEventsWithRelTypeAndEventType(
            room.id,
            eventId,
            relType,
            eventType,
            from: nextBatch,
            limit: 50,
          );
          // Both response types share the same shape
          resp = GetRelatingEventsWithRelTypeResponse(
            chunk: r.chunk,
            nextBatch: r.nextBatch,
            prevBatch: r.prevBatch,
          );
        } else {
          resp = await room.client.getRelatingEventsWithRelType(
            room.id,
            eventId,
            relType,
            from: nextBatch,
            limit: 50,
          );
        }

        final newEvents = resp.chunk
            .map((e) => Event.fromMatrixEvent(e, room))
            .toList();

        // Decrypt if needed
        if (room.encrypted && room.client.encryptionEnabled) {
          for (var i = 0; i < newEvents.length; i++) {
            if (newEvents[i].type == EventTypes.Encrypted) {
              newEvents[i] = await room.client.encryption!.decryptRoomEvent(
                newEvents[i],
              );
            }
          }
        }

        for (final event in newEvents) {
          addAggregatedEvent(event);
        }

        nextBatch = resp.nextBatch;
      } while (nextBatch != null);

      onUpdate?.call();
    } catch (e, s) {
      Logs().w('Failed to fetch aggregated events for $eventId', e, s);
      rethrow;
    }
  }

  void _handleEventUpdate(
    Event event,
    EventUpdateType type, {
    bool update = true,
  }) {
    try {
      if (event.roomId != room.id) return;

      if (type != EventUpdateType.timeline && type != EventUpdateType.history) {
        return;
      }

      if (type == EventUpdateType.timeline) {
        if (update) onNewEvent?.call();
        if (!allowNewEvent) _arrivalsDuringForwardPage?.add(event);
      }

      if (!allowNewEvent) return;

      final status = event.status;

      final i = _findEvent(
        event_id: event.eventId,
        unsigned_txid: event.transactionId,
      );

      if (i < events.length) {
        // if the old status is larger than the new one, we also want to preserve the old status
        final oldStatus = events[i].status;
        events[i] = event;
        // do we preserve the status? we should allow 0 -> -1 updates and status increases
        if ((latestEventStatus(status, oldStatus) == oldStatus) &&
            !(status.isError && oldStatus.isSending)) {
          events[i].status = oldStatus;
        }
        addAggregatedEvent(events[i]);
        onChange?.call(i);
      } else {
        if (type == EventUpdateType.history &&
            events.indexWhere((e) => e.eventId == event.eventId) != -1) {
          return;
        }
        if (type == EventUpdateType.history && !_continuesHistory()) return;
        var index = events.length;
        if (type == EventUpdateType.history) {
          events.add(event);
        } else {
          index = events.firstIndexWhereNotError;
          events.insert(index, event);
        }
        onInsert?.call(index);

        addAggregatedEvent(event);
      }

      // Handle redaction events
      if (event.type == EventTypes.Redaction) {
        final index = _findEvent(event_id: event.redacts);
        if (index < events.length) {
          // Poll response tombstones remain in their reference bucket so
          // results stay correct across row disposal and cached re-mounts.
          if (events[index].type != PollEventContent.responseType) {
            removeAggregatedEvent(events[index]);
          }

          // Is the redacted event a reaction or an edit? Then update the
          // event this belongs to. Fork (ChatLoom): only those; a thread
          // message or any other related message is a message of its own and
          // loses its content below like every other redacted event.
          if (onChange != null) {
            final redacted = events[index];
            final relationshipEventId = redacted.relationshipEventId;
            if (relationshipEventId != null) {
              onChange?.call(_findEvent(event_id: relationshipEventId));
              if (const {
                RelationshipTypes.reaction,
                RelationshipTypes.edit,
              }.contains(redacted.relationshipType)) {
                return;
              }
            }
          }

          events[index].setRedactionEvent(event);
          onChange?.call(index);
        }
      }

      if (update && !_collectHistoryUpdates) {
        onUpdate?.call();
      }
    } catch (e, s) {
      Logs().w('Handle event update failed', e, s);
    }
  }

  @Deprecated('Use [Room.searchEvent] instead.')
  Stream<List<Event>> searchEvent({
    String? searchTerm,
    int requestHistoryCount = 100,
    int maxHistoryRequests = 10,
    String? sinceEventId,
    int? limit,
    bool Function(Event)? searchFunc,
  }) => startSearch(
    searchTerm: searchTerm,
    requestHistoryCount: requestHistoryCount,
    maxHistoryRequests: maxHistoryRequests,
    // ignore: deprecated_member_use_from_same_package
    sinceEventId: sinceEventId,
    limit: limit,
    searchFunc: searchFunc,
  ).map((result) => result.$1);

  /// Searches [searchTerm] in this timeline. It first searches in the
  /// cache, then in the database and then on the server. The search can
  /// take a while, which is why this returns a stream so the already found
  /// events can already be displayed.
  /// Override the [searchFunc] if you need another search. This will then
  /// ignore [searchTerm].
  /// Returns the List of Events and the next prevBatch at the end of the
  /// search.
  @Deprecated('Use [Room.searchEvent] instead.')
  Stream<(List<Event>, String?)> startSearch({
    String? searchTerm,
    int requestHistoryCount = 100,
    int maxHistoryRequests = 10,
    String? prevBatch,
    @Deprecated('Use [prevBatch] instead.') String? sinceEventId,
    int? limit,
    bool Function(Event)? searchFunc,
  }) async* {
    assert(searchTerm != null || searchFunc != null);
    searchFunc ??= (event) =>
        event.body.toLowerCase().contains(searchTerm?.toLowerCase() ?? '');
    final found = <Event>[];

    if (sinceEventId == null) {
      // Search locally
      for (final event in events) {
        if (searchFunc(event)) {
          yield (found..add(event), null);
        }
      }

      // Search in database
      var start = events.length;
      while (true) {
        final eventsFromStore = await room.client.database.getEventList(
          room,
          start: start,
          limit: requestHistoryCount,
        );
        if (eventsFromStore.isEmpty) break;
        start += eventsFromStore.length;
        for (final event in eventsFromStore) {
          if (searchFunc(event)) {
            yield (found..add(event), null);
          }
        }
      }
    }

    // Search on the server
    prevBatch ??= room.prev_batch;
    if (sinceEventId != null) {
      prevBatch = (await room.client.getEventContext(
        room.id,
        sinceEventId,
      )).end;
    }
    final encryption = room.client.encryption;
    for (var i = 0; i < maxHistoryRequests; i++) {
      if (prevBatch == null) break;
      if (limit != null && found.length >= limit) break;
      try {
        final resp = await room.client.getRoomEvents(
          room.id,
          Direction.b,
          from: prevBatch,
          limit: requestHistoryCount,
          filter: jsonEncode(StateFilter(lazyLoadMembers: true).toJson()),
        );
        for (final matrixEvent in resp.chunk) {
          var event = Event.fromMatrixEvent(matrixEvent, room);
          if (event.type == EventTypes.Encrypted && encryption != null) {
            event = await encryption.decryptRoomEvent(event);
            if (event.type == EventTypes.Encrypted &&
                event.messageType == MessageTypes.BadEncrypted &&
                event.content['can_request_session'] == true) {
              // Await requestKey() here to ensure decrypted message bodies
              await event.requestKey();
            }
          }
          if (searchFunc(event)) {
            yield (found..add(event), resp.end);
            if (limit != null && found.length >= limit) break;
          }
        }
        prevBatch = resp.end;
        // We are at the beginning of the room
        if (resp.chunk.length < requestHistoryCount) break;
      } on MatrixException catch (e) {
        // We have no permission anymore to request the history
        if (e.error == MatrixError.M_FORBIDDEN) {
          break;
        }
        rethrow;
      }
    }
    return;
  }
}

extension on List<Event> {
  int get firstIndexWhereNotError {
    if (isEmpty) return 0;
    final index = indexWhere((event) => !event.status.isError);
    if (index == -1) return length;
    return index;
  }
}
