// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';

import 'package:chatloom/personal/personal_client.dart';

/// Takes back a reminder that was only just set.
///
/// The worker cancels a reminder only at the revision it confirmed, and the
/// private-sync outbox refuses a second command while the first one waits
/// ("Wait for the job acknowledgement"). An Undo tapped in those seconds is
/// therefore remembered on this device and staged as soon as the worker has
/// answered, also after a restart. Were the reminder due before that, it
/// still fires: nothing on this device can stop it then.
class ReminderUndo {
  ReminderUndo(this.personal);

  static final _instances = Expando<ReminderUndo>('reminder undo');
  static ReminderUndo of(PersonalClient personal) =>
      _instances[personal] ??= ReminderUndo(personal);

  static const recordKey = 'reminderUndo';
  static const _cancellable = {'queued', 'waitingKeys', 'waitingSync'};

  final PersonalClient personal;
  final _ids = <String>{};
  StreamSubscription<int>? _changes;
  Future<void>? _loading;
  bool _loaded = false, _running = false, _again = false;

  /// Reminders the user took back; lists may already leave them out.
  bool contains(String id) => _ids.contains(id);

  /// Continues an Undo from an earlier run of the app.
  void resume() {
    _listen();
    unawaited(_settle());
  }

  Future<void> request(String id) async {
    await _load();
    _ids.add(id);
    _listen();
    await _save();
    await _settle();
  }

  void _listen() =>
      _changes ??= personal.changes.listen((_) => unawaited(_settle()));

  Future<void> _load() => _loaded
      ? Future.value()
      : _loading ??= _read().whenComplete(() => _loading = null);

  Future<void> _read() async {
    try {
      final record = await personal.readLocalRecord(recordKey);
      final ids = record?['ids'];
      if (ids is List) _ids.addAll(ids.whereType<String>());
      _loaded = true;
    } catch (_) {
      // The private store is not open yet: the next change tries again.
    }
  }

  Future<void> _save() async {
    try {
      if (_ids.isEmpty) {
        await personal.deleteLocalRecord(recordKey);
      } else {
        await personal.writeLocalRecord(recordKey, {'ids': _ids.toList()});
      }
    } catch (_) {
      // Still undone in this run of the app.
    }
  }

  Future<void> _settle() async {
    if (_running) {
      _again = true;
      return;
    }
    _running = true;
    try {
      do {
        _again = false;
        await _load();
        for (final id in _ids.toList()) {
          if (!await _finished(id)) continue;
          _ids.remove(id);
          await _save();
        }
      } while (_again);
    } finally {
      _running = false;
    }
    if (_loaded && _ids.isEmpty) {
      unawaited(_changes?.cancel());
      _changes = null;
    }
  }

  /// Stages the cancel once it can be accepted; true when nothing is left to
  /// take back (cancelled, refused or already fired).
  Future<bool> _finished(String id) async {
    if (!personal.ready ||
        personal.pending.values.any((op) => op.entityId == id)) {
      return false;
    }
    final job = personal.reminders[id];
    final state = job?['state'] == 'conflict'
        ? job!['actualState']
        : job?['state'];
    if (!_cancellable.contains(state)) return true;
    try {
      final revision = job!['revision'];
      await personal.command('reminder.cancel', id, {
        'id': id,
      }, baseRevision: revision is int ? revision : 0);
    } catch (_) {
      // Not staged: the next change tries again.
    }
    return false;
  }
}
