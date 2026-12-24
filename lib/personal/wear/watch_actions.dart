// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';

import 'package:chatloom/personal/personal_client.dart';
import 'package:chatloom/personal/wear/watch_protocol.dart';
import 'package:matrix/matrix.dart';

/// Makes one tap on the watch one action, however often its request is
/// repeated: after a lost answer, at the same time, or after a restart.
///
/// The record lives in the account's encrypted store, one per account, and
/// holds only action ids, method names, the room and event id of a message
/// and times: no text, no names. It is bounded in number and age. Deleted
/// voice messages have a record of their own, which other actions never
/// push out.
///
/// Only a confirmed outcome is final: sent, or deleted on the phone before
/// it was sent. Anything else may be tried again with the same action id,
/// and the sender then reuses the same Matrix transaction id, so the server
/// never gets a second message.
class WatchActions {
  WatchActions._(this._personal);

  static final _instances = Expando<WatchActions>('watch actions');
  static WatchActions of(PersonalClient personal) =>
      _instances[personal] ??= WatchActions._(personal);

  /// The outbox action of a text sent by [actionId]; its transaction is
  /// `immediate-` and this.
  static String textAction(String actionId) => 'wear-$actionId';
  static String voiceTransaction(String actionId) => '$_voice$actionId';
  static const _voice = 'wear-voice-';
  static final _transaction = RegExp(
    '^(?:immediate-wear-|$_voice)([A-Za-z0-9_-]{8,64})\$',
  );

  /// The action behind a message this phone sent for a watch. The local echo
  /// carries the transaction id, and the server returns it to this device.
  static String? actionOfTransaction(String transactionId) =>
      _transaction.firstMatch(transactionId)?[1];

  static const recordKey = 'watch-actions-v1';
  static const maxRecords = 200;
  static const deletedKey = 'watch-deleted-v1';
  static const maxDeleted = 1000;

  /// Longer than a watch keeps a message it could not send (three days).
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
  /// stored result of a finished one. [isFinal] tells a confirmed result;
  /// [eventId] then names the message it became, for [actionOf].
  Future<Map<String, Object?>> run(
    String actionId,
    WatchMethod method,
    Future<Map<String, Object?>> Function() action, {
    bool Function(Map<String, Object?> result)? isFinal,
    String? Function()? eventId,
  }) {
    // Before the first await: of two requests that arrive together, the
    // second always finds the first.
    final key = '${method.name}:$actionId';
    return _running[key] ??= _run(actionId, method, action, isFinal, eventId)
        .whenComplete(() {
          _running.remove(key);
        });
  }

  Future<Map<String, Object?>> _run(
    String actionId,
    WatchMethod method,
    Future<Map<String, Object?>> Function() action,
    bool Function(Map<String, Object?> result)? isFinal,
    String? Function()? eventId,
  ) async {
    final known = (await _load())[actionId];
    // The id belongs to another action: a broken client, never a retry.
    if (known != null && known['m'] != method.name) throw WatchError.badRequest;
    final done = known?['r'];
    if (done is Map) return Map<String, Object?>.from(done);
    final result = await action();
    if (isFinal?.call(result) ?? true) {
      try {
        await _put(actionId, method, {'r': result, 'e': ?eventId?.call()});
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

  /// A send whose request was answered while it was still on its way: how it
  /// ends is recorded when it does. [ending] is null for nothing final.
  void follow(
    String actionId,
    WatchMethod method,
    Future<({String state, String? eventId})?> ending,
  ) => unawaited(() async {
    try {
      final end = await ending;
      if (end == null || (await _load())[actionId]?['r'] is Map) return;
      await _put(actionId, method, {
        'r': {'state': end.state},
        'e': ?end.eventId,
      });
    } catch (_) {
      // The next request finds the message, or its bubble, in the chat.
    }
  }());

  /// The action the sent message [eventId] came from. For messages whose
  /// transaction id the server no longer returns.
  Future<String?> actionOf(String eventId) async {
    try {
      for (final MapEntry(:key, :value) in (await _load()).entries) {
        if (value['e'] == eventId) return key;
      }
    } on WatchError {
      // Reading a chat does not depend on the record.
    }
    return null;
  }

  /// The bubble of [actionId] is in the chat. When it is gone later without
  /// a sent message, the user deleted it; without this mark the action never
  /// started and may still.
  Future<void> markStarted(String actionId, WatchMethod method) async {
    if (!await hasStarted(actionId)) await _put(actionId, method, {'s': true});
  }

  Future<bool> hasStarted(String actionId) async =>
      (await _load())[actionId]?['s'] == true;

  /// The user deletes the unsent bubble [event]. Recorded before it goes, so
  /// that a watch asking again does not send the recording after all (the
  /// outbox keeps the same record of a text). Throws when it cannot be
  /// stored; the bubble then stays.
  static Future<void> deleting(Event event) async {
    final id = event.transactionId ?? event.eventId;
    final actionId = id.startsWith(_voice) ? actionOfTransaction(id) : null;
    if (actionId == null) return;
    await of(PersonalClient.of(event.room.client))._markDeleted(actionId);
  }

  /// Whether the user deleted the unsent voice message of [actionId].
  Future<bool> isDeleted(String actionId) async =>
      (await _deleted()).containsKey(actionId);

  /// Action id → when, oldest first. Rarely needed, so never kept in memory.
  Future<Map<String, int>> _deleted() async {
    try {
      final stored = (await _personal.readLocalRecord(deletedKey))?['actions'];
      return {
        if (stored is Map)
          for (final MapEntry(:key, :value) in stored.entries)
            if (key is String && value is int) key: value,
      };
    } catch (_) {
      // It could be one of them: not sending is the safe answer.
      throw WatchError.notReady;
    }
  }

  Future<void> _markDeleted(String actionId) =>
      _writes = _writes.catchError((Object _) {}).then((_) async {
        final now = DateTime.now();
        final oldest = now.subtract(keepFor).millisecondsSinceEpoch;
        final deleted = await _deleted()
          ..removeWhere((_, at) => at < oldest)
          ..remove(actionId)
          ..[actionId] = now.millisecondsSinceEpoch;
        while (deleted.length > maxDeleted) {
          deleted.remove(deleted.keys.first);
        }
        await _personal.writeLocalRecord(deletedKey, {
          'v': 1,
          'actions': deleted,
        });
      });
}
