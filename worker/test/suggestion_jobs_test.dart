// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';
import 'dart:convert';
import 'package:matrix/matrix.dart';
// ignore: implementation_imports
import 'package:matrix/src/utils/cached_stream_controller.dart';
import 'package:personal_core/personal_core.dart';
import 'package:personal_worker/src/ports.dart';
import 'package:personal_worker/src/store.dart';
import 'package:personal_worker/src/suggestion_jobs.dart';
import 'package:personal_worker/src/suggestion_provider.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

const _owner = '@synthetic:example.invalid';

class _Device implements DeviceKeys {
  _Device(this.deviceId, {this.verified = true, this.blocked = false});
  @override
  final String deviceId;
  @override
  String get curve25519Key => 'curve-$deviceId';
  @override
  bool verified;
  @override
  bool blocked;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Keys implements DeviceKeysList {
  @override
  Map<String, DeviceKeys> deviceKeys = {};
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Client implements Client {
  @override
  String? get userID => _owner;
  @override
  String? get deviceID => 'WORKER';
  @override
  final Map<String, DeviceKeysList> userDeviceKeys = {_owner: _Keys()};
  @override
  final CachedStreamController<ToDeviceEvent> onToDeviceEvent =
      CachedStreamController();
  final sent = <(String?, String, Map<String, dynamic>)>[];
  bool failSend = false;

  _Device device(String id) =>
      (userDeviceKeys[_owner]!.deviceKeys[id] ??= _Device(id)) as _Device;

  @override
  Future<void> sendToDeviceEncrypted(
    List<DeviceKeys> deviceKeys,
    String eventType,
    Map<String, dynamic> message, {
    String? messageId,
    bool onlyVerified = false,
  }) async {
    if (failSend) throw StateError('offline');
    expect(onlyVerified, isTrue);
    sent.add((deviceKeys.single.deviceId, eventType, message));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Suggester implements ReplySuggester {
  @override
  bool configured = true;
  double cost = 0.001;
  double? realCost;
  Object? failure;
  Completer<void>? hold;
  int paid = 0;
  int running = 0;
  int maxRunning = 0;
  @override
  Future<List<String>> suggest(
    SuggestionRequest request,
    void Function(double estimatedUsd) onAttempt, {
    void Function(double usd)? onCost,
  }) async {
    onAttempt(cost);
    paid++;
    if (++running > maxRunning) maxRunning = running;
    try {
      await hold?.future;
      if (failure != null) throw failure!;
      if (realCost case final cost?) onCost?.call(cost);
      return ['yes', 'no', 'when?'];
    } finally {
      running--;
    }
  }
}

void main() {
  late DateTime now;
  late WorkerStore store;
  late _Client client;
  late _Suggester suggester;
  late SuggestionJobs jobs;
  late Set<String> trusted;
  late List<String?> outcomes;

  SuggestionJobs build() => SuggestionJobs(
    client,
    store,
    suggester,
    trusted,
    clock: () => now,
    onProvider: outcomes.add,
  )..start();

  Map<String, dynamic> request(String id, {DateTime? createdAt}) =>
      SuggestionRequest(
        id: 'suggest-$id',
        createdAt: createdAt ?? now,
        now: '2026-12-24 18:05',
        group: false,
        style: '',
        messages: const [
          SuggestionMessage(
            at: '2026-12-24 18:04',
            own: false,
            sender: 'private-name',
            text: 'private-text',
          ),
        ],
      ).toJson();

  Future<void> settle() async {
    await pumpEventQueue();
    await jobs.idle;
    await pumpEventQueue();
  }

  void receive(
    Map<String, dynamic> content, {
    String device = 'PHONE',
    String sender = _owner,
    bool encrypted = true,
    String type = SuggestionLimits.requestType,
  }) => client.onToDeviceEvent.add(
    ToDeviceEvent(
      sender: sender,
      type: type,
      content: content,
      encryptedContent: encrypted ? {'sender_key': 'curve-$device'} : null,
    ),
  );

  List<Object?> answers() => [
    for (final (_, _, message) in client.sent)
      message['error'] ?? message['suggestions'],
  ];

  setUp(() {
    now = DateTime.utc(2026, 12, 24, 17, 5);
    store = WorkerStore(sqlite3.openInMemory());
    client = _Client()
      ..device('PHONE')
      ..device('TABLET')
      ..device('WORKER');
    suggester = _Suggester();
    trusted = {'PHONE', 'WORKER'};
    outcomes = [];
    jobs = build();
  });
  tearDown(() {
    jobs.close();
    store.close();
  });

  test('answers the asking device only, and stores only the cost', () async {
    receive(request('00000001'));
    await settle();
    final (device, type, message) = client.sent.single;
    expect(device, 'PHONE');
    expect(type, SuggestionLimits.resultType);
    expect(message, {
      'version': 1,
      'id': 'suggest-00000001',
      'suggestions': ['yes', 'no', 'when?'],
    });
    expect(outcomes, [null]);
    expect(jsonDecode(store.checkpoint(SuggestionJobs.spendCheckpoint)!), [
      [now.millisecondsSinceEpoch, 0.001],
    ]);
    expect(store.outboxIds, isEmpty);
    expect(store.jobs(), isEmpty);
  });

  test('who is not a trusted own device gets silence', () async {
    receive(request('00000001'), encrypted: false);
    receive(request('00000002'), device: 'TABLET'); // Verified, not pinned.
    receive(request('00000003'), device: 'UNKNOWN');
    receive(request('00000004'), device: 'WORKER');
    receive(request('00000005'), sender: '@other:example.invalid');
    receive(request('00000006'), type: 'm.other');
    await settle();
    client.device('PHONE').verified = false;
    receive(request('00000007'));
    await settle();
    client.device('PHONE')
      ..verified = true
      ..blocked = true;
    receive(request('00000008'));
    await settle();
    expect(suggester.paid, 0);
    expect(client.sent, isEmpty);
  });

  test('a device that lost its trust meanwhile gets no answer', () async {
    suggester.hold = Completer();
    receive(request('00000001'));
    await pumpEventQueue();
    trusted.remove('PHONE');
    suggester.hold!.complete();
    await settle();
    expect(client.sent, isEmpty);
  });

  test('a repeated id is handled once, invalid requests are refused', () async {
    final first = request('00000001');
    receive(first);
    receive(first);
    receive({'version': 1, 'id': 'suggest-00000002'});
    receive({'version': 1, 'id': '../private'});
    await settle();
    expect(suggester.paid, 1);
    expect(client.sent, hasLength(2));
    expect(answers(), contains('suggest_invalid_request'));
  });

  test('old and future requests cost nothing', () async {
    receive(
      request('00000001', createdAt: now.subtract(const Duration(seconds: 46))),
    );
    receive(
      request('00000002', createdAt: now.add(const Duration(seconds: 46))),
    );
    await settle();
    expect(answers(), ['suggest_expired', 'suggest_expired']);
    expect(suggester.paid, 0);
  });

  test('one runs, two wait, the next is refused at once', () async {
    final hold = suggester.hold = Completer();
    for (var i = 1; i <= 4; i++) {
      receive(request('0000000$i'));
    }
    await pumpEventQueue();
    expect(answers(), ['suggest_busy']);
    expect(suggester.paid, 1);
    hold.complete();
    await settle();
    expect(client.sent, hasLength(4));
    expect(suggester.maxRunning, 1);
    // Idle again: a new request starts.
    receive(request('00000005'));
    await settle();
    expect(client.sent, hasLength(5));
  });

  test('a request that waited too long is not paid for', () async {
    final hold = suggester.hold = Completer();
    receive(request('00000001'));
    receive(request('00000002'));
    await pumpEventQueue();
    now = now.add(SuggestionLimits.timeout);
    hold.complete();
    await settle();
    expect(answers().last, 'suggest_expired');
    expect(suggester.paid, 1);
  });

  test('the daily budget rolls over 24 hours and survives a restart', () async {
    suggester.cost = SuggestionLimits.dailyBudgetUsd * 0.6;
    receive(request('00000001'));
    await settle();
    jobs.close();
    jobs = build();
    receive(request('00000002'));
    await settle();
    expect(answers().last, 'suggest_daily_budget');
    expect(suggester.paid, 1);
    now = now.add(const Duration(hours: 24));
    receive(request('00000003'));
    await settle();
    expect(answers().last, ['yes', 'no', 'when?']);
    expect(
      jsonDecode(store.checkpoint(SuggestionJobs.spendCheckpoint)!),
      hasLength(1),
    );
  });

  test('the real cost takes the place of the reservation', () async {
    suggester
      ..cost = SuggestionLimits.dailyBudgetUsd * 0.6
      ..realCost = 0.0003;
    for (var i = 1; i <= 5; i++) {
      receive(request('0000000$i'));
      await settle();
      expect(answers().last, ['yes', 'no', 'when?']);
    }
    final booked =
        jsonDecode(store.checkpoint(SuggestionJobs.spendCheckpoint)!) as List;
    expect([for (final entry in booked) entry[1]], List.filled(5, 0.0003));
  });

  test('failures answer with a known code only', () async {
    suggester.failure = const WorkerFailure(SuggestionErrors.creditEmpty);
    receive(request('00000001'));
    await settle();
    suggester.failure = const WorkerFailure('private-detail');
    receive(request('00000002'));
    await settle();
    suggester.failure = StateError('private-detail');
    receive(request('00000003'));
    await settle();
    suggester.configured = false;
    receive(request('00000004'));
    await settle();
    expect(answers(), [
      'suggest_credit_empty',
      'suggest_failed',
      'suggest_failed',
      'suggest_not_configured',
    ]);
    expect(outcomes, ['suggest_credit_empty', 'private-detail']);
  });

  test('a lost answer does not stop the next request', () async {
    client.failSend = true;
    receive(request('00000001'));
    await settle();
    client.failSend = false;
    receive(request('00000002'));
    await settle();
    expect(client.sent, hasLength(1));
  });

  test('nothing is taken after close', () async {
    jobs.close();
    receive(request('00000001'));
    await settle();
    expect(suggester.paid, 0);
  });
}
