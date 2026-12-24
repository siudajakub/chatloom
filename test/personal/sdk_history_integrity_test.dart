// SPDX-License-Identifier: AGPL-3.0-or-later
// Local SDK patches (packages/matrix, 2026-12-24): paging history never
// leaves a silent gap when a limited sync or another reader changes the
// stored history meanwhile; senders are looked up once, for the new page;
// the sync filter is renewed for existing sessions without ever stopping
// them. Real in-memory SDK database; the server is an offline fake.
import 'dart:async';

import 'package:chatloom/utils/client_manager.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:matrix/src/models/timeline_chunk.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _roomId = '!history:example.invalid';

class _Database extends MatrixSdkDatabase {
  bool failStore = false;
  final userReads = <String>[];

  _Database(Database database)
    : super.buildWithoutOpen(
        'history-integrity',
        database: database,
        sqfliteFactory: databaseFactoryFfi,
      );

  static Future<_Database> create() async {
    final database = _Database(
      await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(singleInstance: false),
      ),
    );
    await database.open();
    return database;
  }

  @override
  Future<void> storeEventUpdate(
    String roomId,
    StrippedStateEvent event,
    EventUpdateType type,
    Client client,
  ) {
    if (failStore) throw StateError('fixture storage failure');
    return super.storeEventUpdate(roomId, event, type, client);
  }

  @override
  Future<User?> getUser(String userId, Room room) {
    userReads.add(userId);
    return super.getUser(userId, room);
  }
}

/// One `/messages` request waiting for its answer.
class _Page {
  final String? from;
  final answer = Completer<GetRoomEventsResponse>();
  _Page(this.from);

  void complete(List<MatrixEvent> newestFirst, {String? end}) =>
      answer.complete(
        GetRoomEventsResponse(chunk: newestFirst, start: from ?? '', end: end),
      );
}

class _HistoryClient extends Client {
  final _Database store;
  final pages = <_Page>[];
  _HistoryClient(this.store) : super('history-integrity', database: store);

  @override
  String get userID => '@owner:example.invalid';

  @override
  Future<GetRoomEventsResponse> getRoomEvents(
    String roomId,
    Direction dir, {
    String? from,
    String? to,
    int? limit,
    String? filter,
  }) {
    final page = _Page(from);
    pages.add(page);
    return page.answer.future;
  }

  /// A sync with [oldestFirst] in the fixture room.
  Future<void> receive(
    List<MatrixEvent> oldestFirst, {
    required String prevBatch,
    bool limited = false,
  }) => database.transaction(
    () => handleSync(
      SyncUpdate(
        nextBatch: 'after-$prevBatch',
        rooms: RoomsUpdate(
          join: {
            _roomId: JoinedRoomUpdate(
              timeline: TimelineUpdate(
                events: oldestFirst,
                limited: limited,
                prevBatch: prevBatch,
              ),
            ),
          },
        ),
      ),
    ),
  );
}

MatrixEvent _message(int n, {String sender = '@anna:example.invalid'}) =>
    MatrixEvent(
      type: EventTypes.Message,
      eventId: '\$m$n',
      senderId: sender,
      originServerTs: DateTime.utc(2026, 10, 16).add(Duration(minutes: n)),
      content: {'msgtype': MessageTypes.Text, 'body': 'Fictional message $n'},
    );

List<MatrixEvent> _range(int from, int to) => [
  for (var n = from; n <= to; n++) _message(n),
];

List<String> _ids(int newest, int oldest) => [
  for (var n = newest; n >= oldest; n--) '\$m$n',
];

Future<void> _until(bool Function() done) async {
  for (var i = 0; i < 200 && !done(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  expect(done(), isTrue, reason: 'Timed out');
}

/// A restored session whose requests are recorded.
class _FilterClient extends Client {
  Object? defineFailure;
  int defined = 0;
  final used = <String?>[];
  Completer<SyncUpdate>? _idle;
  int syncs = 3;

  _FilterClient(DatabaseApi database, {super.syncFilter})
    : super('filter-fixture', database: database, httpClient: FakeMatrixApi());

  @override
  Future<String> defineFilter(String userId, Filter body) async {
    defined++;
    final failure = defineFailure;
    if (failure != null) throw failure;
    return 'renewed-$defined';
  }

  @override
  Future<SyncUpdate> sync({
    String? filter,
    String? since,
    bool? fullState,
    PresenceType? setPresence,
    int? timeout,
    bool? useStateAfter,
  }) async {
    used.add(filter);
    if (used.length > syncs) return (_idle ??= Completer()).future;
    await Future<void>.delayed(const Duration(milliseconds: 5));
    return SyncUpdate(nextBatch: 'batch-${used.length}');
  }

  Future<void> close() async {
    backgroundSync = false;
    _idle?.complete(SyncUpdate(nextBatch: 'last'));
    await dispose(closeDatabase: true).catchError((Object _) {});
  }
}

Future<_FilterClient> _restored({
  Filter? syncFilter,
  String? definition,
  Object? defineFailure,
  bool renew = true,
}) async {
  final database = await _Database.create();
  await database.insertClient(
    'filter-fixture',
    'https://fakeserver.notexisting',
    'fixture-token',
    null,
    null,
    '@owner:example.invalid',
    'FIXTURE',
    'Fixture',
    'stored-batch',
    null,
    null,
  );
  await database.storeSyncFilterId('old-filter');
  if (definition != null) await database.storeSyncFilterDefinition(definition);
  final client = _FilterClient(database, syncFilter: syncFilter)
    ..renewChangedSyncFilter = renew
    ..defineFailure = defineFailure;
  addTearDown(client.close);
  await client.init();
  await _until(() => client.used.length > client.syncs);
  return client;
}

void main() {
  sqfliteFfiInit();

  group('history', () {
    late _Database database;
    late _HistoryClient client;
    late Room room;

    setUp(() async {
      database = await _Database.create();
      client = _HistoryClient(database);
      await client.receive(_range(100, 102), prevBatch: 'before-100');
      room = client.getRoomById(_roomId)!;
      expect(room.prev_batch, 'before-100');
    });
    tearDown(
      () => client.dispose(closeDatabase: true).catchError((Object _) {}),
    );

    Future<List<String>> stored() => database.getEventIdList(room);

    test(
      'a page requested before a limited sync is dropped, not appended',
      () async {
        final timeline = await room.getTimeline();
        addTearDown(timeline.cancelSubscriptions);
        final paging = timeline.requestHistory();
        await _until(() => client.pages.isNotEmpty);
        expect(client.pages.single.from, 'before-100');

        // Hours of messages were skipped: 103..199 are unknown.
        await client.receive(
          _range(200, 201),
          prevBatch: 'before-200',
          limited: true,
        );
        client.pages.single.complete(
          _range(98, 99).reversed.toList(),
          end: 'before-98',
        );
        // It continues from the new cursor by itself.
        await _until(() => client.pages.length == 2);
        expect(client.pages.last.from, 'before-200');
        client.pages.last.complete(
          _range(198, 199).reversed.toList(),
          end: 'before-198',
        );
        await paging;
        expect(timeline.events.map((e) => e.eventId), _ids(201, 198));
        expect(await stored(), _ids(201, 198));
        expect(room.prev_batch, 'before-198');
        expect(timeline.isRequestingHistory, isFalse);
      },
    );

    test('a page stored by another reader waits until it is next', () async {
      await client.receive(_range(103, 160), prevBatch: 'ignored');
      final timeline = await room.getTimeline(limit: 30);
      addTearDown(timeline.cancelSubscriptions);
      expect(timeline.events.map((e) => e.eventId), _ids(160, 131));

      final refill = room.requestHistory();
      await _until(() => client.pages.isNotEmpty);
      client.pages.single.complete(
        _range(98, 99).reversed.toList(),
        end: 'before-98',
      );
      await refill;
      await pumpEventQueue();
      // 101..130 are not loaded here yet: 99 must not follow 131.
      expect(timeline.events.map((e) => e.eventId), _ids(160, 131));

      while (timeline.events.last.eventId != r'$m98') {
        final before = timeline.events.length;
        await timeline.requestHistory();
        expect(timeline.events.length, greaterThan(before));
      }
      expect(timeline.events.map((e) => e.eventId), _ids(160, 98));
      expect(client.pages, hasLength(1), reason: 'all of it was stored');
    });

    test('a page that could not be stored is asked for again', () async {
      final timeline = await room.getTimeline();
      addTearDown(timeline.cancelSubscriptions);
      database.failStore = true;
      final failed = timeline.requestHistory();
      final expectation = expectLater(failed, throwsStateError);
      await _until(() => client.pages.isNotEmpty);
      client.pages.single.complete(
        _range(98, 99).reversed.toList(),
        end: 'before-98',
      );
      await expectation;
      expect(room.prev_batch, 'before-100');
      expect(await stored(), _ids(102, 100));

      database.failStore = false;
      final retry = timeline.requestHistory();
      await _until(() => client.pages.length == 2);
      expect(client.pages.last.from, 'before-100');
      client.pages.last.complete(
        _range(98, 99).reversed.toList(),
        end: 'before-98',
      );
      await retry;
      expect(timeline.events.map((e) => e.eventId), _ids(102, 98));
    });

    test('a limited sync keeps a message that is still being sent', () async {
      Event event(String id, EventStatus status) => Event(
        room: room,
        eventId: id,
        type: EventTypes.Message,
        senderId: client.userID,
        originServerTs: DateTime.utc(2026, 10, 16, 3),
        status: status,
        content: {'msgtype': MessageTypes.Text, 'body': 'Fictional $id'},
      );
      final timeline = Timeline(
        room: room,
        chunk: TimelineChunk(
          events: [
            event('sending', EventStatus.sending),
            event('failed', EventStatus.error),
            event(r'$old', EventStatus.synced),
          ],
        ),
      );
      addTearDown(timeline.cancelSubscriptions);
      await client.receive([], prevBatch: 'before-200', limited: true);
      await pumpEventQueue();
      expect(timeline.events.map((e) => e.eventId), ['sending', 'failed']);
    });

    test('each sender of a new page is looked up once', () async {
      await client.receive([
        for (var n = 103; n <= 170; n++)
          _message(
            n,
            sender: '@${n < 141 ? 'older' : 'newer'}${n % 2}:x.invalid',
          ),
      ], prevBatch: 'ignored');
      final timeline = await room.getTimeline(limit: 30);
      addTearDown(timeline.cancelSubscriptions);
      database.userReads.clear();
      await timeline.requestHistory(historyCount: 30);
      expect(timeline.events, hasLength(60));
      expect(database.userReads..sort(), [
        '@older0:x.invalid',
        '@older1:x.invalid',
      ]);
    });

    test('stored history never asks the server', () async {
      await client.receive(_range(103, 140), prevBatch: 'ignored');
      final timeline = await room.getTimeline(limit: 30);
      addTearDown(timeline.cancelSubscriptions);
      expect(await timeline.requestStoredHistory(historyCount: 50), isTrue);
      expect(timeline.events.map((e) => e.eventId), _ids(140, 100));
      expect(await timeline.requestStoredHistory(historyCount: 50), isFalse);
      expect(client.pages, isEmpty);
      expect(timeline.canRequestHistory, isTrue);
    });
  });

  group('sync filter', () {
    test('an existing session gets the new filter once', () async {
      final client = await _restored(syncFilter: ClientManager.syncFilter);
      expect(client.used.first, 'old-filter');
      expect(client.used.last, 'renewed-1');
      expect(client.defined, 1);
      final account = await client.database.getClient('filter-fixture');
      expect(account!['sync_filter_id'], 'renewed-1');
      expect(account['sync_filter_definition'], contains('"limit":30'));
      // Only the filter changed; the position in the sync stream did not.
      expect(account['prev_batch'], startsWith('batch-'));
    });

    test('a refusal or no network keeps the old filter in use', () async {
      final client = await _restored(
        syncFilter: ClientManager.syncFilter,
        defineFailure: StateError('fixture refusal'),
      );
      expect(client.used.toSet(), {'old-filter'});
      expect(client.defined, 1, reason: 'not again with every sync');
      final account = await client.database.getClient('filter-fixture');
      // Never recorded as the current one: the next start asks again.
      expect(account!['sync_filter_definition'], isNull);
    });

    test('an unchanged, default or opted-out filter is not renewed', () async {
      final legacy = await _restored();
      expect(legacy.defined, 0);
      final optedOut = await _restored(
        syncFilter: ClientManager.syncFilter,
        renew: false,
      );
      expect(optedOut.defined, 0);
      expect(optedOut.used.toSet(), {'old-filter'});
    });
  });
}
