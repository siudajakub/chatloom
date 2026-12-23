// SPDX-License-Identifier: AGPL-3.0-or-later
import 'package:chatloom/personal/personal_client.dart';
import 'package:chatloom/personal/wear/watch_protocol.dart';

/// Makes one tap on the watch one action, however often its request is
/// repeated: after a lost answer, at the same time, or after a restart.
///
/// The record lives in the account's encrypted store and holds only action
/// ids, method names, the room a message goes to and times: no text, no
/// names. It is bounded in number and age.
///
/// Only a confirmed outcome is final. Anything else may be tried again with
/// the same action id, and the sender then reuses the same Matrix
/// transaction id, so the server never gets a second message.
class WatchActions {
  WatchActions._(this._personal);

  static final _instances = Expando<WatchActions>('watch actions');
  static WatchActions of(PersonalClient personal) =>
      _instances[personal] ??= WatchActions._(personal);

  static const recordKey = 'watch-actions-v1';
  static const maxRecords = 200;
  static const keepFor = Duration(days: 14);

  final PersonalClient _personal;
  final _running = <String, Future<Map<String, Object?>>>{};
  Map<String, Map<String, dynamic>>? _records;
  Future<Map<String, Map<String, dynamic>>>? _loading;
  Future<void> _writes = Future.value();

  Future<Map<String, Map<String, dynamic>>> _load() async {
    final loaded = _records;
    if (loaded != null) return loaded;
    try {
      return await (_loading ??= () async {
        final stored = await _personal.readLocalRecord(recordKey);
        final actions = stored?['actions'];
        return _records = {
          if (actions is Map)
            for (final MapEntry(:key, :value) in actions.entries)
              if (key is String && value is Map)
                key: Map<String, dynamic>.from(value),
        };
      }());
    } catch (_) {
      // Without the record a repeat could not be told from a new action.
      throw WatchError.notReady;
    } finally {
      _loading = null;
    }
  }

  Future<void> _save() {
    final records = _records!;
    final oldest = DateTime.now().subtract(keepFor).millisecondsSinceEpoch;
    records.removeWhere((_, value) => (value['t'] as int? ?? 0) < oldest);
    while (records.length > maxRecords) {
      records.remove(records.keys.first);
    }
    // One writer at a time, each with everything known when it runs.
    return _writes = _writes
        .catchError((Object _) {})
        .then(
          (_) => _personal.writeLocalRecord(recordKey, {
            'v': 1,
            'actions': {
              for (final MapEntry(:key, :value) in records.entries)
                key: Map<String, dynamic>.of(value),
            },
          }),
        );
  }

  /// Runs [action] for [actionId], or joins it while it runs, or returns the
  /// stored result of a finished one. [isFinal] tells a confirmed result.
  Future<Map<String, Object?>> run(
    String actionId,
    WatchMethod method,
    Future<Map<String, Object?>> Function() action, {
    bool Function(Map<String, Object?> result)? isFinal,
  }) {
    // Before the first await: of two requests that arrive together, the
    // second always finds the first.
    final key = '${method.name}:$actionId';
    return _running[key] ??= _run(actionId, method, action, isFinal)
        .whenComplete(() {
          _running.remove(key);
        });
  }

  Future<Map<String, Object?>> _run(
    String actionId,
    WatchMethod method,
    Future<Map<String, Object?>> Function() action,
    bool Function(Map<String, Object?> result)? isFinal,
  ) async {
    final known = (await _load())[actionId];
    // The id belongs to another action: a broken client, never a retry.
    if (known != null && known['m'] != method.name) throw WatchError.badRequest;
    final done = known?['r'];
    if (done is Map) return Map<String, Object?>.from(done);
    final result = await action();
    if (isFinal?.call(result) ?? true) {
      try {
        await _put(actionId, method, {'r': result});
      } catch (_) {
        // The sender's own transaction id still prevents a duplicate.
      }
    }
    return result;
  }

  Future<void> _put(
    String actionId,
    WatchMethod method,
    Map<String, Object?> values,
  ) async {
    final records = await _load();
    records[actionId] = {
      ...?records[actionId],
      'm': method.name,
      't': DateTime.now().millisecondsSinceEpoch,
      ...values,
    };
    await _save();
  }

  /// The room an earlier attempt of [actionId] was sent to. A transaction id
  /// only identifies a message within its room, so a retry must never follow
  /// a merged person's routing to another network.
  Future<String?> roomOf(String actionId) async {
    final room = (await _load())[actionId]?['room'];
    return room is String ? room : null;
  }

  /// Fixes the room of [actionId] before its first attempt. Throws when that
  /// cannot be stored; nothing is sent then.
  Future<void> bindRoom(
    String actionId,
    WatchMethod method,
    String roomId,
  ) async {
    try {
      await _put(actionId, method, {'room': roomId});
    } catch (_) {
      _records?.remove(actionId);
      throw WatchError.notReady;
    }
  }
}
