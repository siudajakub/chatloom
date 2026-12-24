// SPDX-License-Identifier: AGPL-3.0-or-later
// The sync loop never waits minutes on one dead request (2026-12-07): the
// header timeout of non-sync requests, bounded clean-up steps, a restart
// that drops a clean-up but never processing, the per-user key query
// backoff and the foreground push wake. Synthetic offline clients; no
// network, account or storage.
import 'dart:async';

import 'package:chatloom/utils/sync_network_recovery.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';

class _Database implements DatabaseApi {
  /// While set, a sync's transaction waits for it (the processing phase).
  Completer<void>? gate;
  @override
  Future<void> transaction(Future<void> Function() action) async {
    await gate?.future;
    await action();
  }

  @override
  Future<void> deleteOldFiles(int savedAt) async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Every `/sync` waits until the test answers it; the clean-up steps wait
/// for their completers when set.
class _StallClient extends Client {
  _StallClient() : this._(_Database());
  _StallClient._(this.db) : super('synthetic-stall', database: db);
  final _Database db;
  final timeouts = <int?>[];
  final requests = <Completer<SyncUpdate>>[];
  Completer<void>? keys;
  Completer<void>? toDevice;
  var keyUpdates = 0;
  var toDeviceFlushes = 0;

  @override
  bool isLogged() => true;
  @override
  String get syncFilterId => 'synthetic-filter';
  @override
  String? get prevBatch => 'synthetic-batch';
  @override
  Future<SyncUpdate> sync({
    String? filter,
    String? since,
    bool? fullState,
    PresenceType? setPresence,
    int? timeout,
    bool? useStateAfter,
  }) {
    timeouts.add(timeout);
    final request = Completer<SyncUpdate>();
    requests.add(request);
    return request.future;
  }

  @override
  Future<void> updateUserDeviceKeys({Set<String>? additionalUsers}) async {
    keyUpdates++;
    await keys?.future;
  }

  @override
  Future<void> processToDeviceQueue() async {
    toDeviceFlushes++;
    await toDevice?.future;
  }

  void answer(int index) =>
      requests[index].complete(SyncUpdate(nextBatch: 'synthetic-batch'));

  void close(FakeAsync clock) {
    keys?.complete();
    toDevice?.complete();
    db.gate?.complete();
    backgroundSync = false;
    unawaited(dispose(closeDatabase: false));
    clock.elapse(const Duration(minutes: 2));
  }
}

/// Answers key queries with nothing, as for a user the server omits.
class _KeysClient extends Client {
  _KeysClient() : super('synthetic-keys', database: _Database());
  final queried = <List<String>>[];
  @override
  bool isLogged() => true;
  @override
  Future<QueryKeysResponse> queryKeys(
    Map<String, List<String>> deviceKeys, {
    int? timeout,
  }) async {
    queried.add(deviceKeys.keys.toList());
    return QueryKeysResponse();
  }
}

/// Holds each key query until the test answers it.
class _HeldKeysClient extends Client {
  _HeldKeysClient() : super('synthetic-held-keys', database: _KeyDatabase());
  final queried = <List<String>>[];
  final answers = <Completer<QueryKeysResponse>>[];
  @override
  bool isLogged() => true;
  @override
  Future<QueryKeysResponse> queryKeys(
    Map<String, List<String>> deviceKeys, {
    int? timeout,
  }) {
    queried.add(deviceKeys.keys.toList());
    final answer = Completer<QueryKeysResponse>();
    answers.add(answer);
    return answer.future;
  }
}

class _KeyDatabase extends _Database {
  final stored = <String, bool>{};
  @override
  Future<void> storeDeviceKeysList(DeviceKeysList list) async =>
      stored[list.userId] = list.outdated;
}

class _InnerClient extends http.BaseClient {
  final pending = <Completer<http.StreamedResponse>>[];
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    final answer = Completer<http.StreamedResponse>();
    pending.add(answer);
    return answer.future;
  }
}

List<SyncStatus> _statuses(Client client) {
  final seen = <SyncStatus>[];
  client.onSyncStatus.stream.listen((update) => seen.add(update.status));
  return seen;
}

void main() {
  group('TimeoutHttpClient', () {
    Uri url(String path) => Uri.parse('https://hs.invalid$path');

    test('a request without response headers fails after the timeout', () {
      fakeAsync((clock) {
        final inner = _InnerClient();
        final client = FixedTimeoutHttpClient(
          inner,
          const Duration(seconds: 60),
        );
        Object? error;
        var answered = false;
        client
            .send(http.Request('POST', url('/_matrix/client/v3/keys/query')))
            .then<void>(
              (_) => answered = true,
              onError: (Object e) => error = e,
            );
        clock.elapse(const Duration(seconds: 59));
        expect(error, isNull);
        clock.elapse(const Duration(seconds: 2));
        expect(error, isA<TimeoutException>());
        expect(answered, isFalse);
        // A late answer is discarded without an unhandled error.
        inner.pending.single.complete(
          http.StreamedResponse(Stream.value([1, 2, 3]), 200),
        );
        clock.flushMicrotasks();
        expect(answered, isFalse);
      });
    });

    test('/sync and uploads keep their own budget', () {
      fakeAsync((clock) {
        final inner = _InnerClient();
        final client = FixedTimeoutHttpClient(
          inner,
          const Duration(seconds: 60),
        );
        final errors = <Object>[];
        for (final path in [
          '/_matrix/client/v3/sync',
          '/_matrix/media/v3/upload',
        ]) {
          client
              .send(http.Request('GET', url(path)))
              .then<void>((_) {}, onError: errors.add);
        }
        clock.elapse(const Duration(minutes: 10));
        expect(errors, isEmpty);
        expect(inner.pending, hasLength(2));
      });
    });

    test('an answer in time is passed through with its body timed', () {
      fakeAsync((clock) {
        final inner = _InnerClient();
        final client = FixedTimeoutHttpClient(
          inner,
          const Duration(seconds: 60),
        );
        http.StreamedResponse? response;
        client
            .send(http.Request('GET', url('/_matrix/client/v3/account/whoami')))
            .then((r) => response = r);
        clock.elapse(const Duration(seconds: 5));
        inner.pending.single.complete(
          http.StreamedResponse(Stream.value([1]), 200),
        );
        clock.flushMicrotasks();
        expect(response?.statusCode, 200);
      });
    });
  });

  group('sync clean-up steps', () {
    test('a key query that never answers does not stop the loop', () {
      fakeAsync((clock) {
        final client = _StallClient()..keys = Completer<void>();
        final seen = _statuses(client);
        unawaited(client.oneShotSync());
        clock.flushMicrotasks();
        client.answer(0);
        clock.flushMicrotasks();
        expect(client.syncLoopPhase, 'cleaningUp');
        clock.elapse(const Duration(seconds: 4));
        expect(seen, isNot(contains(SyncStatus.finished)));
        expect(client.requests, hasLength(1));
        clock.elapse(const Duration(seconds: 2));
        expect(seen, contains(SyncStatus.finished));
        expect(client.requests, hasLength(2), reason: 'the loop goes on');
        // The next sync neither starts a second query nor waits for the one
        // still running.
        client.answer(1);
        clock.flushMicrotasks();
        expect(client.keyUpdates, 1);
        expect(seen.where((s) => s == SyncStatus.finished), hasLength(2));
        expect(client.requests, hasLength(3));
        client.close(clock);
      });
    });

    test('a to-device flush that never answers does not stop the loop', () {
      fakeAsync((clock) {
        final client = _StallClient()..toDevice = Completer<void>();
        final seen = _statuses(client);
        unawaited(client.oneShotSync());
        clock.flushMicrotasks();
        client.answer(0);
        clock.elapse(const Duration(seconds: 21));
        expect(seen, contains(SyncStatus.finished));
        expect(client.requests, hasLength(2));
        client.close(clock);
      });
    });

    test('restartSync drops a stuck clean-up and syncs at once', () {
      fakeAsync((clock) {
        final client = _StallClient()..keys = Completer<void>();
        final seen = _statuses(client);
        unawaited(client.oneShotSync());
        clock.flushMicrotasks();
        client.answer(0);
        clock.flushMicrotasks();
        expect(client.syncLoopPhase, 'cleaningUp');
        unawaited(client.restartSync(timeout: Duration.zero));
        clock.flushMicrotasks();
        expect(client.requests, hasLength(2));
        expect(client.timeouts.last, 0);
        expect(client.syncLoopPhase, 'waitingForResponse');
        client.answer(1);
        clock.elapse(const Duration(seconds: 21));
        // Only the new iteration reports its end and continues the loop;
        // the dropped one finished its key query in the background.
        expect(seen.where((s) => s == SyncStatus.finished), hasLength(1));
        expect(client.keyUpdates, 1);
        expect(client.requests, hasLength(3));
        client.close(clock);
      });
    });

    test('restartSync never drops the processing of a response', () {
      fakeAsync((clock) {
        final client = _StallClient();
        client.db.gate = Completer<void>();
        final seen = _statuses(client);
        unawaited(client.oneShotSync());
        clock.flushMicrotasks();
        client.answer(0);
        clock.flushMicrotasks();
        expect(client.syncLoopPhase, 'processing');
        unawaited(client.restartSync(timeout: Duration.zero));
        clock.flushMicrotasks();
        expect(client.requests, hasLength(1), reason: 'it waits');
        client.db.gate!.complete();
        client.db.gate = null;
        clock.flushMicrotasks();
        expect(seen, contains(SyncStatus.finished));
        expect(client.requests, hasLength(2), reason: 'one loop, not two');
        expect(client.timeouts.last, 30000);
        client.close(clock);
      });
    });
  });

  test('a user the key query omits is not asked for on every sync', () async {
    final client = _KeysClient()..setUserId('@me:hs.invalid');
    await client.updateUserDeviceKeys();
    await client.updateUserDeviceKeys();
    await client.updateUserDeviceKeys();
    expect(client.queried, [
      ['@me:hs.invalid'],
    ]);
    // An explicit request still asks.
    await client.updateUserDeviceKeys(additionalUsers: {'@other:hs.invalid'});
    expect(client.queried.last, ['@other:hs.invalid']);
    await client.dispose(closeDatabase: false);
  });

  test('a device list changed during a key query stays outdated', () async {
    const me = '@me:hs.invalid';
    const other = '@other:hs.invalid';
    final client = _HeldKeysClient()..setUserId(me);
    final db = client.database as _KeyDatabase;
    final update = client.updateUserDeviceKeys(additionalUsers: {other});
    await pumpEventQueue();
    expect(client.queried.single, containsAll([me, other]));
    // A sync reports a new device of `other` while the query is in flight.
    await client.handleSync(
      SyncUpdate(
        nextBatch: 'synthetic-batch',
        deviceLists: DeviceListsUpdate(changed: [other]),
      ),
    );
    client.answers.single.complete(
      QueryKeysResponse.fromJson({
        'device_keys': {me: <String, Object?>{}, other: <String, Object?>{}},
      }),
    );
    await update;
    expect(client.userDeviceKeys[me]!.outdated, isFalse);
    expect(client.userDeviceKeys[other]!.outdated, isTrue);
    expect(db.stored[other], isTrue, reason: 'persisted as outdated too');
    // The next sync asks for `other` again.
    final again = client.updateUserDeviceKeys();
    await pumpEventQueue();
    expect(client.queried.last, [other]);
    client.answers.last.complete(
      QueryKeysResponse.fromJson({
        'device_keys': {other: <String, Object?>{}},
      }),
    );
    await again;
    expect(client.userDeviceKeys[other]!.outdated, isFalse);
    await client.dispose(closeDatabase: false);
  });

  test('a user omitted while their list changed is not backed off', () async {
    const me = '@me:hs.invalid';
    final client = _HeldKeysClient()..setUserId(me);
    final update = client.updateUserDeviceKeys();
    await pumpEventQueue();
    await client.handleSync(
      SyncUpdate(
        nextBatch: 'synthetic-batch',
        deviceLists: DeviceListsUpdate(changed: [me]),
      ),
    );
    client.answers.single.complete(QueryKeysResponse());
    await update;
    final again = client.updateUserDeviceKeys();
    await pumpEventQueue();
    expect(client.queried, hasLength(2));
    client.answers.last.complete(QueryKeysResponse());
    await again;
    await client.dispose(closeDatabase: false);
  });

  group('foreground push', () {
    late List<String> restarts;
    late Set<String> stored;
    PushSyncWake wake(FakeAsync clock) => PushSyncWake(
      known: (_, _, eventId) async => stored.contains(eventId),
      restart: (_, reason) async => restarts.add(reason),
      now: () => DateTime.utc(2026, 12, 7).add(clock.elapsed),
    );

    setUp(() {
      restarts = [];
      stored = {};
    });

    test('an event already stored restarts nothing', () {
      fakeAsync((clock) {
        stored.add(r'$known');
        final client = _StallClient();
        unawaited(
          wake(
            clock,
          ).onPush(client, roomId: '!r:hs.invalid', eventId: r'$known'),
        );
        clock.elapse(const Duration(seconds: 10));
        expect(restarts, isEmpty);
      });
    });

    test('a new event restarts the sync once, rate-limited', () {
      fakeAsync((clock) {
        final client = _StallClient();
        final pushes = wake(clock);
        unawaited(
          pushes.onPush(client, roomId: '!r:hs.invalid', eventId: r'$a'),
        );
        clock.flushMicrotasks();
        expect(restarts, ['push']);
        // A burst of pushes within the gap adds nothing.
        clock.elapse(const Duration(milliseconds: 500));
        unawaited(
          pushes.onPush(client, roomId: '!r:hs.invalid', eventId: r'$b'),
        );
        clock.flushMicrotasks();
        expect(restarts, ['push']);
        // The sync brought both: no fallback.
        stored.addAll({r'$a', r'$b'});
        clock.elapse(const Duration(seconds: 10));
        expect(restarts, ['push']);
      });
    });

    test('an event still missing after the fallback delay restarts once '
        'more', () {
      fakeAsync((clock) {
        final client = _StallClient();
        unawaited(
          wake(clock).onPush(client, roomId: '!r:hs.invalid', eventId: r'$a'),
        );
        clock.elapse(const Duration(seconds: 2));
        expect(restarts, ['push']);
        clock.elapse(const Duration(seconds: 2));
        expect(restarts, ['push', 'stall']);
        clock.elapse(const Duration(minutes: 1));
        expect(restarts, ['push', 'stall']);
      });
    });
  });
}
