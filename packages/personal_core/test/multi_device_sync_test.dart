// SPDX-License-Identifier: AGPL-3.0-or-later
// Multi-device scenarios of synced metadata ("Move down" in particular):
// two or three replicas share one journal and a worker with the revision
// semantics of `server/worker/lib/src/engine.dart` (`_metadata`). Fictional ids.
import 'dart:convert';

import 'package:personal_core/personal_core.dart';
import 'package:test/test.dart';

class _Store {
  final data = <String, Map<String, dynamic>>{};
  Future<Map<String, dynamic>?> read(String key) async =>
      data[key] == null ? null : _copy(data[key]!);
  Future<void> write(String key, Map<String, dynamic> value) async {
    data[key] = _copy(value);
  }
}

Map<String, dynamic> _copy(Map<String, dynamic> value) =>
    Map<String, dynamic>.from(jsonDecode(jsonEncode(value)) as Map);

/// One journal entry: a device's command or the worker's result.
class _Entry {
  _Entry.command(this.device, this.op) : result = false;
  _Entry.result(this.op) : device = null, result = true;
  final String? device;
  final PersonalOperation op;
  final bool result;
}

/// The private journal room plus the worker. Commands are processed in
/// journal order while the worker runs; untrusted devices are ignored
/// without an answer (as `server/worker/lib/src/journal.dart` does).
class _Journal {
  final entries = <_Entry>[];
  final _txids = <String>{};
  final trusted = <String>{};
  var workerOnline = true;
  var _processed = 0;
  final _stored = <String, ({int revision, bool deleted, Object? value})>{};
  final ignored = <String>[];

  void send(String device, PersonalOperation op) {
    // A resend with the same transaction id returns the old event.
    if (!_txids.add('$device|${op.opId}')) return;
    entries.add(_Entry.command(device, op));
    work();
  }

  void work() {
    if (!workerOnline) return;
    while (_processed < entries.length) {
      final entry = entries[_processed++];
      if (entry.result) continue;
      if (!trusted.contains(entry.device)) {
        ignored.add(entry.op.opId);
        continue;
      }
      final op = entry.op;
      if (!op.kind.startsWith('metadata.')) continue;
      final old = _stored[op.entityId];
      final revision = old?.revision ?? 0;
      PersonalOperation answer(Map<String, dynamic> payload) =>
          PersonalOperation(
            opId: 'result:${op.opId}',
            kind: 'metadata.result',
            entityId: op.entityId,
            baseRevision: payload['revision'] as int,
            createdAt: op.createdAt,
            payload: {...payload, 'acceptedOpId': op.opId},
          );
      if (revision != op.baseRevision) {
        entries.add(
          _Entry.result(
            answer({
              'state': 'conflict',
              'revision': revision,
              'existingValue': old?.value,
              'proposedValue': op.payload['value'],
            }),
          ),
        );
        continue;
      }
      final deleted = op.kind == 'metadata.delete';
      final value = deleted ? null : op.payload['value'];
      _stored[op.entityId] = (
        revision: revision + 1,
        deleted: deleted,
        value: value,
      );
      entries.add(
        _Entry.result(
          answer({
            'state': 'done',
            'value': value,
            'deleted': deleted,
            'revision': revision + 1,
          }),
        ),
      );
    }
  }

  Object? stored(String entity) => _stored[entity]?.value;
}

var _clock = DateTime.utc(2026, 12, 13, 9);

/// One app install: its durable store survives [kill]; the journal position
/// and the published set are memory (like `PersonalClient`).
class _Device {
  _Device(this.id, this.journal) {
    _open();
  }
  final String id;
  final _Journal journal;
  final store = _Store();
  late PersonalReplica replica;
  var online = true;
  var _cursor = 0;
  final _published = <String>{};
  var _ops = 0;

  void _open() {
    replica = PersonalReplica(
      read: store.read,
      write: store.write,
      newOperationId: () => '$id-op-${_ops++}-${store.data.length}',
      clock: () => _clock,
    )..restore(store.data);
  }

  /// The app is killed: everything in memory is lost, the store stays.
  void kill() {
    _published.clear();
    _cursor = 0;
    _open();
  }

  Future<void> put(String entity, Map<String, dynamic> value) =>
      replica.queueMetadata(entity, value);

  /// Hands every pending command to the journal ([PersonalClient] drain).
  /// [crashAfterMark] stops after marking one as publishing (killed before
  /// the send left the device).
  Future<void> publish({bool crashAfterMark = false}) async {
    if (!online) return;
    for (final opId in List.of(replica.pending.keys)) {
      if (_published.contains(opId)) continue;
      final op = await replica.markPublishing(opId);
      if (op == null) continue;
      if (crashAfterMark) return;
      journal.send(id, op);
      _published.add(opId);
    }
  }

  /// Replays the journal from this device's position (results only).
  Future<void> replay() async {
    if (!online) return;
    while (_cursor < journal.entries.length) {
      final entry = journal.entries[_cursor++];
      if (entry.result) await replica.acceptResult(entry.op);
    }
  }

  Future<void> round() async {
    await publish();
    await replay();
    // A result can queue a rebase or the next local edit.
    await publish();
    await replay();
  }

  Map<String, dynamic>? value(String entity) => replica.values[entity];
}

const _moved = 'moved-down:person:fixture';
int _ms(DateTime time) => time.millisecondsSinceEpoch;

/// The values `chat_list.dart` writes: Move down covers messages up to
/// [until]; Move up writes `until: 0`. `at` is the tap time.
Map<String, dynamic> _down(DateTime until, {DateTime? at}) => {
  'until': _ms(until),
  'at': _ms(at ?? until),
};
Map<String, dynamic> _up(DateTime at) => {'until': 0, 'at': _ms(at)};

Future<void> _settle(List<_Device> devices) async {
  for (var i = 0; i < 4; i++) {
    for (final device in devices) {
      await device.round();
    }
  }
}

void _expectConverged(_Journal journal, List<_Device> devices, String entity) {
  for (final device in devices) {
    expect(device.replica.conflicts, isEmpty, reason: device.id);
    expect(
      device.replica.pending.values.where((op) => op.entityId == entity),
      isEmpty,
      reason: device.id,
    );
    expect(device.value(entity), journal.stored(entity), reason: device.id);
  }
}

void main() {
  late _Journal journal;
  late _Device phone, mac;
  setUp(() {
    _clock = DateTime.utc(2026, 12, 13, 9);
    journal = _Journal()..trusted.addAll(['phone', 'mac']);
    phone = _Device('phone', journal);
    mac = _Device('mac', journal);
  });

  test('Move down on one device reaches the other (online)', () async {
    await phone.put(_moved, _down(_clock));
    await _settle([phone, mac]);
    expect(mac.value(_moved), _down(_clock));
    _expectConverged(journal, [phone, mac], _moved);
  });

  test(
    'a device that was offline gets the Move down when it resumes',
    () async {
      mac.online = false;
      await phone.put(_moved, _down(_clock));
      await _settle([phone, mac]);
      expect(mac.value(_moved), isNull);
      mac.online = true;
      await _settle([phone, mac]);
      _expectConverged(journal, [phone, mac], _moved);
      expect(mac.value(_moved), _down(_clock));
    },
  );

  test('Move down while the worker is down arrives when it is back', () async {
    journal.workerOnline = false;
    await phone.put(_moved, _down(_clock));
    await _settle([phone, mac]);
    expect(mac.value(_moved), isNull);
    expect(phone.value(_moved), _down(_clock), reason: 'shown at once');
    journal
      ..workerOnline = true
      ..work();
    await _settle([phone, mac]);
    _expectConverged(journal, [phone, mac], _moved);
  });

  test('two devices moving the same chat converge on the later tap', () async {
    final first = _clock;
    final second = _clock.add(const Duration(seconds: 30));
    // Both tap before either sees the other's change.
    await phone.put(_moved, _down(first));
    await mac.put(_moved, _down(second));
    await phone.publish();
    await mac.publish();
    await _settle([phone, mac]);
    _expectConverged(journal, [phone, mac], _moved);
    expect(journal.stored(_moved), _down(second));
  });

  test('an older change from a device that was offline never overrides a newer '
      'one', () async {
    // The Mac moved the chat up while offline; an hour later the phone
    // moved it down. The Mac's stale change reaches the worker last.
    mac.online = false;
    final early = _clock;
    await mac.put(_moved, _up(early));
    _clock = _clock.add(const Duration(hours: 1));
    await phone.put(_moved, _down(_clock));
    await _settle([phone]);
    expect(journal.stored(_moved), _down(_clock));
    mac.online = true;
    await _settle([phone, mac]);
    _expectConverged(journal, [phone, mac], _moved);
    expect(journal.stored(_moved), _down(_clock));
    expect(mac.value(_moved), _down(_clock));
  });

  test('a newer change from a device that was offline wins', () async {
    await phone.put(_moved, _down(_clock));
    await _settle([phone, mac]);
    mac.online = false;
    _clock = _clock.add(const Duration(minutes: 5));
    await mac.put(_moved, _up(_clock));
    _clock = _clock.add(const Duration(minutes: 5));
    // The phone did not change it meanwhile; a second phone change happened
    // before the Mac's move up.
    mac.online = true;
    await _settle([phone, mac]);
    _expectConverged(journal, [phone, mac], _moved);
    expect(journal.stored(_moved)! as Map, containsPair('until', 0));
  });

  test('Move down then Move up on another device', () async {
    await phone.put(_moved, _down(_clock));
    await _settle([phone, mac]);
    _clock = _clock.add(const Duration(minutes: 1));
    await mac.put(_moved, _up(_clock));
    await _settle([phone, mac]);
    _expectConverged(journal, [phone, mac], _moved);
    expect(phone.value(_moved), _up(_clock));
  });

  test('legacy values without a tap time still converge', () async {
    // Values written by older app versions carry only `until`.
    await phone.put(_moved, {'until': _ms(_clock)});
    await mac.put(_moved, {
      'until': _ms(_clock.add(const Duration(minutes: 1))),
    });
    await phone.publish();
    await mac.publish();
    await _settle([phone, mac]);
    _expectConverged(journal, [phone, mac], _moved);
  });

  test('app killed after staging, after marking, and after sending', () async {
    // Killed right after the tap: the change is durable and goes out.
    await phone.put(_moved, _down(_clock));
    phone.kill();
    await _settle([phone, mac]);
    _expectConverged(journal, [phone, mac], _moved);

    // Killed after marking it publishing, before the send left.
    _clock = _clock.add(const Duration(minutes: 1));
    await phone.put(_moved, _up(_clock));
    await phone.publish(crashAfterMark: true);
    phone.kill();
    await _settle([phone, mac]);
    _expectConverged(journal, [phone, mac], _moved);
    expect(mac.value(_moved), _up(_clock));

    // Killed after sending, before the result: the resend is a duplicate.
    _clock = _clock.add(const Duration(minutes: 1));
    await phone.put(_moved, _down(_clock));
    await phone.publish();
    phone.kill();
    await _settle([phone, mac]);
    _expectConverged(journal, [phone, mac], _moved);
    expect(mac.value(_moved), _down(_clock));
  });

  test('an untrusted device\'s change stays pending, never silently '
      'confirmed', () async {
    journal.trusted.remove('mac');
    await mac.put(_moved, _down(_clock));
    await _settle([phone, mac]);
    expect(journal.ignored, isNotEmpty);
    expect(phone.value(_moved), isNull);
    // Still pending on the Mac: the client shows it as unconfirmed and
    // re-sends it once the worker trusts the device.
    expect(mac.replica.pending.values.single.entityId, _moved);
    journal.trusted.add('mac');
    final stuck = mac.replica.pending.values.single;
    await mac.replica.reissue(stuck.opId);
    await _settle([phone, mac]);
    _expectConverged(journal, [phone, mac], _moved);
    expect(phone.value(_moved), _down(_clock));
  });

  test('M2: an automatic reissue of a change the worker could not read '
      'never overrides a newer change made elsewhere', () async {
    // The Mac's Move down (t=100) is not read by the worker; the phone's
    // later Move up (t=200) is accepted and the Mac applies its result.
    journal.trusted.remove('mac');
    await mac.put(_moved, _down(_clock));
    await _settle([phone, mac]);
    _clock = _clock.add(const Duration(minutes: 2));
    await phone.put(_moved, _up(_clock));
    await _settle([phone, mac]);
    expect(journal.stored(_moved), _up(_clock));
    // The worker reads the Mac again; its retry goes out on its own.
    journal.trusted.add('mac');
    final stuck = mac.replica.pending.values.single;
    expect(await mac.replica.reissue(stuck.opId, automatic: true), isNotNull);
    await _settle([phone, mac]);
    _expectConverged(journal, [phone, mac], _moved);
    expect(journal.stored(_moved), _up(_clock), reason: 'later tap wins');
  });

  test('M2: the same holds for any synced setting: the stale retry comes '
      'back as a conflict instead of overwriting', () async {
    const entity = 'nickname:fixture';
    journal.trusted.remove('mac');
    await mac.put(entity, {'name': 'From the Mac'});
    await _settle([phone, mac]);
    await phone.put(entity, {'name': 'From the phone'});
    await _settle([phone, mac]);
    journal.trusted.add('mac');
    final stuck = mac.replica.pending.values.single;
    await mac.replica.reissue(stuck.opId, automatic: true);
    await _settle([phone, mac]);
    expect(journal.stored(entity), {'name': 'From the phone'});
    expect(phone.value(entity), {'name': 'From the phone'});
    expect(
      mac.replica.pending.values.where((op) => op.entityId == entity),
      isEmpty,
    );
    // The Mac's version waits for the user's choice, not silently applied.
    expect(mac.replica.conflicts.keys, contains(entity));
  });

  test('three devices, repeated taps, one offline: all converge', () async {
    final tablet = _Device('tablet', journal);
    journal.trusted.add('tablet');
    tablet.online = false;
    for (var i = 0; i < 6; i++) {
      _clock = _clock.add(const Duration(minutes: 1));
      final device = [phone, mac, tablet][i % 3];
      await device.put(_moved, i.isEven ? _down(_clock) : _up(_clock));
      await _settle([phone, mac]);
    }
    tablet.online = true;
    await _settle([phone, mac, tablet]);
    _expectConverged(journal, [phone, mac, tablet], _moved);
    // The newest tap wins, although the offline tablet made it.
    expect(journal.stored(_moved), _up(_clock));
  });
}
