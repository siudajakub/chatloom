// SPDX-License-Identifier: AGPL-3.0-or-later
// ImmediateOutbox.sendAction: an action named by another surface (the watch)
// is one record and one transaction, however often it is asked for. Offline.
import 'dart:async';

import 'package:chatloom/personal/immediate_outbox.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Map<String, Map<String, dynamic>> store;
  late List<String> transactions;
  late List<Object> failures;
  late bool storageFails;
  var ids = 0;

  ImmediateOutbox outbox() => ImmediateOutbox(
    deviceId: 'FIXTUREDEVICE',
    get: (key) async => storageFails ? throw StateError('storage') : store[key],
    put: (key, value) async =>
        storageFails ? throw StateError('storage') : store[key] = value,
    delete: (key) async => store.remove(key),
    sendToTransport: (payload, transactionId) async {
      transactions.add(transactionId);
      if (failures.isNotEmpty) throw failures.removeAt(0);
      return '\$event-${transactions.length}';
    },
    newActionId: () => 'generated-${++ids}',
  );
  const payload = {'roomId': '!fixture:example.invalid', 'text': 'ok'};

  setUp(() {
    store = {};
    transactions = [];
    failures = [];
    storageFails = false;
  });

  test('concurrent, later and after a restart it is sent once', () async {
    final first = outbox();
    final results = await Future.wait([
      first.sendAction('wear-one', payload),
      first.sendAction('wear-one', payload),
    ]);
    expect(results.map((r) => r.state).toSet(), {ImmediateSendState.accepted});
    await first.sendAction('wear-one', payload);
    final again = await outbox().sendAction('wear-one', payload);
    expect(again.state, ImmediateSendState.accepted);
    expect(again.eventId, r'$event-1');
    expect(transactions, ['immediate-wear-one']);
  });

  test('a finished action stays finished when the same words are sent '
      'later and take its place in the store', () async {
    await outbox().sendAction('wear-one', payload);
    final typed = await outbox().send(payload, fresh: true);
    await outbox().complete(typed.actionId);
    await outbox().sendAction('wear-two', payload);
    expect(transactions, hasLength(3));
    final again = await outbox().sendAction('wear-one', payload);
    expect(again.state, ImmediateSendState.accepted);
    expect(transactions, hasLength(3));
  });

  test('two actions with the same words are two messages', () async {
    failures.add(TimeoutException('fictional'));
    final first = await outbox().sendAction('wear-one', payload);
    expect(first.state, ImmediateSendState.unknown);
    await outbox().sendAction('wear-two', payload);
    // And neither is resumed by the same words typed on the phone.
    await outbox().send(payload);
    expect(transactions.toSet(), hasLength(3));
  });

  test(
    'unknown and refused actions go again under their transaction',
    () async {
      failures.addAll([
        TimeoutException('fictional'),
        const ImmediateTransportRejected(),
      ]);
      expect(
        (await outbox().sendAction('wear-one', payload)).state,
        ImmediateSendState.unknown,
      );
      expect(
        (await outbox().sendAction('wear-one', payload)).state,
        ImmediateSendState.failed,
      );
      expect(
        (await outbox().sendAction('wear-one', payload)).state,
        ImmediateSendState.accepted,
      );
      expect(transactions, List.filled(3, 'immediate-wear-one'));
    },
  );

  test('a message deleted on the phone is not sent by a late retry', () async {
    failures.add(TimeoutException('fictional'));
    await outbox().sendAction('wear-one', payload);
    await outbox().discard('wear-one');
    final again = await outbox().sendAction('wear-one', payload);
    expect(again.state, ImmediateSendState.failed);
    expect(transactions, hasLength(1));
  });

  test('how an action ended is known before it is repeated', () async {
    final sender = outbox();
    expect(await sender.endedAction('wear-one'), isNull);
    failures.add(TimeoutException('fictional'));
    await sender.sendAction('wear-one', payload);
    expect(await sender.endedAction('wear-one'), isNull, reason: 'may go on');
    await sender.discard('wear-one');
    final deleted = await outbox().endedAction('wear-one');
    expect(deleted?.state, ImmediateSendState.failed);
    expect(deleted?.errorCode, ImmediateOutbox.discardedCode);
    await sender.sendAction('wear-two', payload);
    final sent = await outbox().endedAction('wear-two');
    expect(sent?.state, ImmediateSendState.accepted);
    expect(sent?.eventId, r'$event-2');
    storageFails = true;
    expect(
      (await sender.endedAction('wear-two'))?.errorCode,
      'storageUnavailable',
    );
  });

  test('how it ended is final, also while its record is still open', () async {
    // The process or the storage failed between the two writes that end it.
    for (final (index, (ended, state)) in [
      ('discarded', ImmediateSendState.failed),
      ('completed', ImmediateSendState.accepted),
    ].indexed) {
      final id = 'wear-$index';
      failures.add(TimeoutException('fictional'));
      await outbox().sendAction(id, payload);
      final key = 'immediate:action:$id';
      final record = store[key]!['indexKey'] as String;
      store[key] = {...store[key]!, 'ended': ended};
      expect(store[record]!['state'], 'unknown');
      expect((await outbox().sendAction(id, payload)).state, state);
      expect((await outbox().retry(id)).state, state);
      expect(transactions, hasLength(index + 1));
    }
  });

  test('deleted while a retry waits for its turn, it is not sent', () async {
    failures.add(TimeoutException('fictional'));
    await outbox().sendAction('wear-one', payload);
    const key = 'immediate:action:wear-one';
    for (final retry in [
      (ImmediateOutbox outbox) => outbox.sendAction('wear-one', payload),
      (ImmediateOutbox outbox) => outbox.retry('wear-one'),
    ]) {
      final open = {...store[key]!};
      final record = {...store[open['indexKey']]!};
      var readings = 0;
      final racing = ImmediateOutbox(
        deviceId: 'FIXTUREDEVICE',
        get: (asked) async {
          final value = store[asked];
          // Before the last look, which is under the lock of the send.
          if (asked == key && ++readings == 2) {
            store[key] = {...open, 'ended': 'discarded'};
          }
          return value;
        },
        put: (key, value) async => store[key] = value,
        delete: (key) async => store.remove(key),
        sendToTransport: (_, transactionId) async {
          transactions.add(transactionId);
          return r'$late';
        },
      );
      final result = await retry(racing);
      expect(result.state, ImmediateSendState.failed);
      expect(result.errorCode, ImmediateOutbox.discardedCode);
      expect(transactions, hasLength(1));
      expect(store[open['indexKey']]!['state'], 'discarded');
      store[key] = open;
      store[open['indexKey'] as String] = record;
    }
  });

  test('a retry of a deleted message says so when its record already holds '
      'the same words again', () async {
    failures.add(TimeoutException('fictional'));
    await outbox().sendAction('wear-one', payload);
    await outbox().discard('wear-one');
    await outbox().sendAction('wear-two', payload);
    // Any other answer sends the caller to the SDK's own retry.
    final again = await outbox().retry('wear-one');
    expect(again.errorCode, ImmediateOutbox.discardedCode);
    expect(transactions, hasLength(2));
  });

  test('a transport that did not start changes nothing about what an earlier '
      'attempt did', () async {
    Future<String?> refuse(Map<String, dynamic> payload, String id) async =>
        throw const ImmediateTransportNotStarted('notPermitted');
    final first = await outbox().sendAction(
      'wear-one',
      payload,
      transport: refuse,
    );
    expect(first.state, ImmediateSendState.failed);
    expect(first.errorCode, 'notPermitted');

    failures.add(TimeoutException('fictional'));
    await outbox().sendAction('wear-one', payload);
    Future<ImmediateSendResult> refused() =>
        outbox().sendAction('wear-one', payload, transport: refuse);
    expect((await refused()).state, ImmediateSendState.unknown);
    // The process ended during the attempt before.
    final record = store['immediate:action:wear-one']!['indexKey'] as String;
    store[record] = {...store[record]!, 'state': 'inFlight'};
    expect((await refused()).state, ImmediateSendState.unknown);
    expect(transactions, hasLength(1));
    // Its own retry on the phone asks nobody.
    expect(
      (await outbox().retry('wear-one')).state,
      ImmediateSendState.accepted,
    );
    expect(transactions, List.filled(2, 'immediate-wear-one'));
  });

  test('without storage nothing is sent', () async {
    storageFails = true;
    final result = await outbox().sendAction('wear-one', payload);
    expect(result.state, ImmediateSendState.failed);
    expect(transactions, isEmpty);
  });

  test('a process that ended between the two records starts again', () async {
    store['immediate:action:wear-one'] = {
      'indexKey': 'immediate:index:missing',
      'consumed': true,
      'named': true,
    };
    final result = await outbox().sendAction('wear-one', payload);
    expect(result.state, ImmediateSendState.accepted);
    expect(transactions, ['immediate-wear-one']);
  });
}
