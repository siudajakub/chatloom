// SPDX-License-Identifier: AGPL-3.0-or-later
// After a catch-up a few likely chats get one older page, in the foreground
// only and one at a time. Fictional offline fixtures; no account or network.
import 'dart:async';

import 'package:chatloom/config/setting_keys.dart';
import 'package:chatloom/personal/catch_up_refill.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Database implements DatabaseApi {
  final stored = <String, List<Event>>{};
  @override
  Future<List<Event>> getEventList(
    Room room, {
    int start = 0,
    bool onlySending = false,
    int? limit,
  }) async => stored[room.id] ?? const [];
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Client extends Client {
  final _Database store;
  String? position = 'position';
  bool looping = true;
  _Client._(this.store) : super('catch-up fixture', database: store);
  factory _Client() => _Client._(_Database());
  @override
  String? get prevBatch => position;
  @override
  bool get backgroundSync => looping;
}

class _Room extends Room {
  final List<String> log;
  Completer<int>? gate;
  Object? failure;
  _Room(String name, Client client, this.log)
    : super(
        id: '!$name:example.invalid',
        client: client,
        membership: Membership.join,
        prev_batch: 'older',
      );

  @override
  Future<int> requestHistory({
    int historyCount = Room.defaultHistoryCount,
    void Function()? onHistoryReceived,
    void Function()? onSuperseded,
    direction = Direction.b,
    StateFilter? filter,
  }) async {
    log.add(id);
    final failure = this.failure;
    if (failure != null) throw failure;
    return gate == null ? historyCount : await gate!.future;
  }
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
  });

  late _Client client;
  late List<String> log;
  late _Room a, b, c;
  late bool allowed;
  late CatchUpRefill refill;

  setUp(() {
    client = _Client();
    log = [];
    allowed = true;
    a = _Room('a', client, log);
    b = _Room('b', client, log);
    c = _Room('c', client, log);
  });

  void start({Set<String>? offered}) {
    refill = CatchUpRefill(
      client,
      allowed: () => allowed,
      select: (limited) {
        offered?.addAll(limited);
        return [
          for (final room in [a, b, c])
            if (limited.contains(room.id)) room,
        ];
      },
    );
  }

  void sync(Iterable<Room> limited, {Iterable<Room> plain = const []}) {
    client.onSync.add(
      SyncUpdate(
        nextBatch: 'next',
        rooms: RoomsUpdate(
          join: {
            for (final room in limited)
              room.id: JoinedRoomUpdate(
                timeline: TimelineUpdate(limited: true),
              ),
            for (final room in plain)
              room.id: JoinedRoomUpdate(
                timeline: TimelineUpdate(limited: false),
              ),
          },
        ),
      ),
    );
  }

  void finished() =>
      client.onSyncStatus.add(const SyncStatusUpdate(SyncStatus.finished));

  void run(void Function(FakeAsync clock) body) => fakeAsync((clock) {
    body(clock);
    refill.dispose();
    clock.flushTimers();
  });

  test('refills limited chats one after another, once they settled', () {
    run((clock) {
      a.gate = Completer<int>();
      start();
      sync([a, b], plain: [c]);
      finished();
      clock.elapse(const Duration(seconds: 1));
      expect(log, isEmpty);
      clock.elapse(const Duration(seconds: 2));
      expect(log, [a.id]);
      a.gate!.complete(50);
      clock.elapse(const Duration(seconds: 1));
      expect(log, [a.id, b.id]);
      // Nothing is left over for the next sync.
      finished();
      clock.elapse(const Duration(seconds: 5));
      expect(log, hasLength(2));
    });
  });

  test('stops as soon as the app may not page any more', () {
    run((clock) {
      a.gate = Completer<int>();
      start();
      sync([a, b]);
      finished();
      clock.elapse(const Duration(seconds: 3));
      expect(log, [a.id]);
      allowed = false;
      a.gate!.complete(50);
      clock.elapse(const Duration(seconds: 5));
      expect(log, [a.id]);
    });
  });

  test('never in a background or initial sync, nor against the policy', () {
    run((clock) {
      start();
      client.looping = false;
      sync([a]);
      finished();
      clock.elapse(const Duration(seconds: 5));
      client
        ..looping = true
        ..position = null;
      sync([a]);
      finished();
      clock.elapse(const Duration(seconds: 5));
      client.position = 'position';
      allowed = false;
      sync([a]);
      finished();
      clock.elapse(const Duration(seconds: 5));
      expect(log, isEmpty);
    });
  });

  test('a filled chat and one without older history are left alone', () {
    run((clock) {
      client.store.stored[a.id] = [
        for (var i = 0; i < CatchUpRefill.enoughRows; i++)
          Event(
            room: a,
            eventId: '\$row-$i',
            type: EventTypes.Message,
            senderId: '@anna:example.invalid',
            originServerTs: DateTime.utc(2026, 10, 16, 16, i),
            content: {'msgtype': MessageTypes.Text, 'body': 'Fictional $i'},
          ),
      ];
      b.prev_batch = null;
      start();
      sync([a, b, c]);
      finished();
      clock.elapse(const Duration(seconds: 5));
      expect(log, [c.id]);
    });
  });

  test('a failed page ends the run without an error', () {
    run((clock) {
      a.failure = StateError('fixture offline');
      start();
      sync([a, b]);
      finished();
      clock.elapse(const Duration(seconds: 5));
      expect(log, [a.id]);
      // The next catch-up tries again.
      a.failure = null;
      sync([a]);
      finished();
      clock.elapse(const Duration(seconds: 5));
      expect(log, [a.id, a.id]);
    });
  });
}
