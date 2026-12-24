// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';

enum ImmediateSendState { accepted, unknown, failed }

class ImmediateSendResult {
  final ImmediateSendState state;
  final String actionId;
  final String transactionId;
  final String? eventId;
  final String? errorCode;
  const ImmediateSendResult({
    required this.state,
    required this.actionId,
    required this.transactionId,
    this.eventId,
    this.errorCode,
  });

  @override
  String toString() => 'ImmediateSendResult(${state.name}, redacted)';
}

/// Use only for an explicit server rejection known not to have sent a message.
/// Timeouts, connection loss and unknown upstream errors are not rejections.
class ImmediateTransportRejected implements Exception {
  final String code;
  const ImmediateTransportRejected([this.code = 'rejected']);
  @override
  String toString() => 'ImmediateTransportRejected';
}

/// The transport stopped before it handed anything to the server. What an
/// earlier attempt of the same action did stays as uncertain as it was.
class ImmediateTransportNotStarted implements Exception {
  final String code;
  const ImmediateTransportNotStarted([this.code = 'notStarted']);
  @override
  String toString() => 'ImmediateTransportNotStarted';
}

class ImmediateOutboxFailure implements Exception {
  final String code;
  const ImmediateOutboxFailure(this.code);
  @override
  String toString() => 'ImmediateOutboxFailure($code)';
}

/// A send whose record is durable in the encrypted outbox and whose network
/// transport has not started yet. Handed to [ImmediateOutbox.send]'s
/// `onDurable` so the composer can clear at once (Telegram/Messenger) while
/// the network result later updates the message's own bubble.
class ImmediateAttempt {
  final String actionId;
  final String transactionId;
  const ImmediateAttempt({required this.actionId, required this.transactionId});

  @override
  String toString() => 'ImmediateAttempt(redacted)';
}

typedef ImmediateDurable = void Function(ImmediateAttempt attempt);

typedef _Slot = ({String key, String id, bool created, bool named});

typedef ImmediateGet = Future<Map<String, dynamic>?> Function(String key);
typedef ImmediatePut =
    Future<void> Function(String key, Map<String, dynamic> value);
typedef ImmediateDelete = Future<void> Function(String key);
typedef ImmediateTransport =
    Future<String?> Function(
      Map<String, dynamic> frozenPayload,
      String stableTransactionId,
    );

/// Durable immediate sender. The adapters MUST address an encrypted local store
/// and a single Matrix device. Never share this sender's transaction ID across
/// different Matrix devices without explicitly reconciling the original send.
///
/// The indexed record is authoritative. Its reverse pointer is persisted before
/// the record, and the record before network I/O, so an interrupted first write
/// cannot leave a submitted operation undiscoverable after process restart.
///
/// Identical content is coalesced into one record until that record is
/// completed, so a draft restored after a crash resends with the same Matrix
/// transaction ID instead of duplicating. A `fresh` send is a new user intent:
/// it never joins a live record this instance created (the same "ok" typed
/// twice is two messages) and takes the next free slot of that content.
///
/// Only a record whose text may still be in a draft is resumed that way.
/// Once no draft holds it ([markConsumed]: the composer cleared and saved
/// the draft, or the text never came from one), the record is reachable
/// through its action ID alone (bubble Retry and Delete), so an identical
/// message typed later is a new message and is never swallowed by an old
/// attempt that is accepted, unknown or still in flight.
class ImmediateOutbox {
  final String deviceId;
  final ImmediateGet get;
  final ImmediatePut put;
  final ImmediateDelete delete;
  final ImmediateTransport sendToTransport;
  final String Function() _newActionId;
  final _tails = <String, Future<void>>{};
  final _submissions = <String, Future<ImmediateSendResult>>{};
  final _actions = <String, Future<ImmediateSendResult>>{};
  static final _validId = RegExp(r'^[A-Za-z0-9_-]{1,128}$');

  /// [ImmediateSendResult.errorCode] of a named action whose unsent bubble
  /// the user deleted.
  static const discardedCode = 'actionDiscarded';

  /// Live actions created by this instance (this process). Records of an
  /// earlier process are not in here and are resumed, never duplicated.
  final _created = <String>{};

  /// Live records of one content a fresh send may skip before giving up.
  static const maxSlots = 64;

  ImmediateOutbox({
    required this.deviceId,
    required this.get,
    required this.put,
    required this.delete,
    required this.sendToTransport,
    String Function()? newActionId,
  }) : _newActionId = newActionId ?? _randomId;

  /// Sends [payload] once. [onDurable] runs strictly after the record is
  /// persisted as in flight and before the transport is invoked; it never
  /// runs when storage fails (the caller keeps its text). It does not run
  /// when no transport is needed (an already accepted record is returned).
  Future<ImmediateSendResult> send(
    Map<String, dynamic> payload, {
    String? actionId,
    bool fresh = false,
    ImmediateDurable? onDurable,
  }) => _start(payload, actionId: actionId, fresh: fresh, onDurable: onDurable);

  Future<ImmediateSendResult> _start(
    Map<String, dynamic> payload, {
    String? actionId,
    bool fresh = false,
    // [actionId] names a record that does not exist yet ([sendAction]).
    bool isNew = false,
    ImmediateDurable? onDurable,
    ImmediateTransport? transport,
  }) async {
    late final Map<String, dynamic> frozen;
    late final String canonical;
    try {
      frozen = _freeze(jsonDecode(jsonEncode(payload))) as Map<String, dynamic>;
      canonical = jsonEncode(_canonical(frozen));
    } catch (_) {
      return _failure(actionId ?? '', 'invalidPayload');
    }
    final indexKey =
        'immediate:index:${sha256.convert(utf8.encode(canonical))}';
    final coalesce = actionId == null && !fresh;
    final existing = coalesce ? _submissions[indexKey] : null;
    if (existing != null) return existing;
    final operation = _send(
      indexKey,
      canonical,
      frozen,
      actionId,
      fresh && actionId == null,
      isNew,
      onDurable,
      transport ?? sendToTransport,
    );
    if (!coalesce) return operation;
    _submissions[indexKey] = operation;
    try {
      return await operation;
    } finally {
      if (identical(_submissions[indexKey], operation)) {
        _submissions.remove(indexKey);
      }
    }
  }

  /// Sends [payload] as the user action [actionId] another surface named
  /// (a watch), whose request may be repeated after a lost answer or a
  /// restart: however often it is called, one ID is one record and one
  /// Matrix transaction. An accepted action returns its result; any other
  /// one is tried again with its stored payload. The text never came from a
  /// draft, so the attempt starts consumed: it neither resumes an attempt a
  /// composer draft may still hold, nor is it resumed by one. An accepted
  /// action is completed here. [transport] stands in for [sendToTransport]
  /// in this call, for example one that asks again whether the other surface
  /// may still send.
  Future<ImmediateSendResult> sendAction(
    String actionId,
    Map<String, dynamic> payload, {
    ImmediateDurable? onDurable,
    ImmediateTransport? transport,
  }) {
    final running = _actions[actionId];
    if (running != null) return running;
    final operation = _sendAction(actionId, payload, onDurable, transport)
        .whenComplete(() {
          _actions.remove(actionId);
        });
    return _actions[actionId] = operation;
  }

  Future<ImmediateSendResult> _sendAction(
    String actionId,
    Map<String, dynamic> payload,
    ImmediateDurable? onDurable,
    ImmediateTransport? transport,
  ) async {
    if (!_validId.hasMatch(actionId)) return _failure('', 'invalidActionId');
    Map<String, dynamic>? record;
    try {
      final pointer = await get('immediate:action:$actionId');
      final ended = _endOf(actionId, pointer);
      if (ended != null) return ended;
      final key = pointer?['indexKey'];
      final stored = key is String ? await get(key) : null;
      // A pointer without its record: the process ended between the two
      // writes, so nothing was sent and the action starts again.
      if (stored?['actionId'] == actionId) record = stored;
    } catch (_) {
      return _failure(actionId, 'storageUnavailable');
    }
    final ImmediateSendResult result;
    if (record == null) {
      result = await _start(
        payload,
        actionId: actionId,
        isNew: true,
        onDurable: onDurable,
        transport: transport,
      );
    } else if (record['state'] == 'accepted') {
      result = _result(record);
    } else {
      final stored = record['payload'];
      if (stored is! Map) return _failure(actionId, 'actionUnavailable');
      result = await _start(
        Map<String, dynamic>.from(stored),
        actionId: actionId,
        onDurable: onDurable,
        transport: transport,
      );
      // Sent or deleted from its bubble while this was starting.
      if (result.errorCode == 'actionCompleted') {
        return await endedAction(actionId) ?? result;
      }
    }
    if (result.state == ImmediateSendState.accepted) {
      try {
        // No draft waits for this text: free its slot right away.
        await complete(actionId);
      } catch (_) {
        // Stays accepted; a repeat still finds the record.
      }
    }
    return result;
  }

  /// How the named action [actionId] ended: accepted, or deleted by the user
  /// ([discardedCode]). Null when it never started or may be tried again.
  Future<ImmediateSendResult?> endedAction(String actionId) async {
    try {
      return _endOf(actionId, await get('immediate:action:$actionId'));
    } catch (_) {
      return _failure(actionId, 'storageUnavailable');
    }
  }

  /// A finished record's slot is reused by the next identical text, so the
  /// outcome of a named action also lives in its pointer.
  static ImmediateSendResult? _endOf(
    String actionId,
    Map<String, dynamic>? pointer,
  ) => switch (pointer?['ended']) {
    null => null,
    'completed' => ImmediateSendResult(
      state: ImmediateSendState.accepted,
      actionId: actionId,
      transactionId: 'immediate-$actionId',
      eventId: pointer?['eventId'] as String?,
    ),
    // Deleted by the user from its bubble: never sent behind their back.
    _ => _failure(actionId, discardedCode),
  };

  /// Records in the pointer of a named action ([sendAction]) how it ended,
  /// before its record becomes free for another message of the same text.
  Future<void> _endNamed(
    String actionId,
    String ended,
    Map<String, dynamic> record,
  ) async {
    final key = 'immediate:action:$actionId';
    final pointer = await get(key);
    if (pointer?['named'] != true || pointer!['ended'] != null) return;
    await put(key, {...pointer, 'ended': ended, 'eventId': ?record['eventId']});
  }

  /// Explicit same-device retry of [actionId] with its stored payload and
  /// the same Matrix transaction ID (a retry button, never a loop).
  Future<ImmediateSendResult> retry(
    String actionId, {
    ImmediateDurable? onDurable,
  }) async {
    Object? payload;
    try {
      final pointer = await get('immediate:action:$actionId');
      // Before the record: one that is gone sends the caller elsewhere.
      final ended = _endOf(actionId, pointer);
      if (ended != null) return ended;
      final key = pointer?['indexKey'];
      final record = key is String ? await get(key) : null;
      if (record?['actionId'] == actionId) payload = record!['payload'];
    } catch (_) {
      return _failure(actionId, 'storageUnavailable');
    }
    if (payload is! Map) return _failure(actionId, 'actionUnavailable');
    return send(
      Map<String, dynamic>.from(payload),
      actionId: actionId,
      onDurable: onDurable,
    );
  }

  /// The stored state of [actionId] (null when unknown), for status UI.
  Future<ImmediateSendResult?> lookup(String actionId) async {
    try {
      final pointer = await get('immediate:action:$actionId');
      final key = pointer?['indexKey'];
      final record = key is String ? await get(key) : null;
      if (record == null || record['actionId'] != actionId) return null;
      return ImmediateSendResult(
        state: switch (record['state']) {
          'accepted' || 'completed' => ImmediateSendState.accepted,
          'failed' || 'discarded' => ImmediateSendState.failed,
          _ => ImmediateSendState.unknown,
        },
        actionId: actionId,
        transactionId: record['transactionId'] as String,
        eventId: record['eventId'] as String?,
        errorCode: record['errorCode'] as String?,
      );
    } catch (_) {
      return null;
    }
  }

  static bool _terminal(Object? state) =>
      state == 'completed' || state == 'discarded';

  static bool _belongs(String key, String indexKey) =>
      key == indexKey || key.startsWith('$indexKey#');

  Future<ImmediateSendResult> _send(
    String indexKey,
    String canonical,
    Map<String, dynamic> frozen,
    String? requestedId,
    bool fresh,
    bool isNew,
    ImmediateDurable? onDurable,
    ImmediateTransport transport,
  ) async {
    // Choosing (and creating) the record is serialized per content, so two
    // fresh sends of the same text never take the same slot. The transport
    // runs under the record's own key: different slots send concurrently.
    final slot = await _serialize(
      'alloc:$indexKey',
      () => _allocate(indexKey, canonical, frozen, requestedId, fresh, isNew),
    );
    if (slot is ImmediateSendResult) return slot;
    final (:key, :id, :created, :named) = slot as _Slot;
    return _serialize(
      key,
      () => _transmit(
        key,
        id,
        frozen,
        onDurable,
        transport,
        created: created,
        named: named,
      ),
    );
  }

  Future<Object> _allocate(
    String indexKey,
    String canonical,
    Map<String, dynamic> frozen,
    String? requestedId,
    bool fresh,
    bool isNew,
  ) async {
    var id = requestedId ?? '';
    try {
      if (requestedId != null && !isNew) {
        final pointer = await get('immediate:action:$requestedId');
        final key = pointer?['indexKey'];
        if (key is! String || !_belongs(key, indexKey)) {
          return _failure(id, 'requestMismatch');
        }
        final record = await get(key);
        if (record?['actionId'] != requestedId) {
          return _failure(id, 'actionUnavailable');
        }
        if (record!['canonical'] != canonical) {
          return _failure(id, 'requestMismatch');
        }
        if (_terminal(record['state'])) return _failure(id, 'actionCompleted');
        if (record['deviceId'] != deviceId) {
          return _failure(id, 'differentDeviceNeedsReconciliation');
        }
        return (
          key: key,
          id: requestedId,
          created: false,
          named: pointer!['named'] == true,
        );
      }
      for (var slot = 0; slot < maxSlots; slot++) {
        final key = slot == 0 ? indexKey : '$indexKey#$slot';
        final record = await get(key);
        if (record != null && record['canonical'] != canonical) {
          return _failure(id, 'requestMismatch');
        }
        if (record != null && !_terminal(record['state'])) {
          final existing = record['actionId'] as String;
          // A named action is its own message, whatever else says the same.
          if (isNew) continue;
          // The same text sent again in this process is another message.
          if (fresh && _created.contains(existing)) continue;
          // No draft holds that attempt's text any more: this is a new
          // message, never a resume of the old attempt.
          if ((await get('immediate:action:$existing'))?['consumed'] == true) {
            continue;
          }
          if (record['deviceId'] != deviceId) {
            return _failure(existing, 'differentDeviceNeedsReconciliation');
          }
          return (key: key, id: existing, created: false, named: false);
        }
        if (!isNew) {
          id = _newActionId();
          if (!_validId.hasMatch(id)) return _failure('', 'invalidActionId');
          if (await get('immediate:action:$id') != null) {
            return _failure(id, 'actionIdAlreadyUsed');
          }
        }
        await put('immediate:action:$id', {
          'indexKey': key,
          if (isNew) ...{'consumed': true, 'named': true},
        });
        // Created in its pre-transport state: [_transmit] then needs no
        // second write before the bubble and the network (one durable
        // commit fewer per message; same crash and retry semantics, since
        // a resumed record is re-sent with its own transaction ID either
        // way).
        await put(key, {
          'schema': 1,
          'actionId': id,
          'transactionId': 'immediate-$id',
          'deviceId': deviceId,
          'canonical': canonical,
          'payload': frozen,
          'state': 'inFlight',
        });
        _created.add(id);
        return (key: key, id: id, created: true, named: isNew);
      }
      return _failure('', 'tooManyPending');
    } catch (_) {
      return _failure(id, 'storageUnavailable');
    }
  }

  Future<ImmediateSendResult> _transmit(
    String key,
    String id,
    Map<String, dynamic> frozen,
    ImmediateDurable? onDurable,
    ImmediateTransport transport, {
    required bool created,
    required bool named,
  }) async {
    Map<String, dynamic>? record, before;
    var invokedTransport = false;
    try {
      record = await get(key);
      if (record == null || record['actionId'] != id) {
        return _failure(id, 'actionUnavailable');
      }
      if (_terminal(record['state'])) return _failure(id, 'actionCompleted');
      if (named && !created) {
        // Ended, with the record still open: the process or the storage
        // failed between the two writes of [discard] or [complete].
        final pointer = await get('immediate:action:$id');
        final ended = _endOf(id, pointer);
        if (ended != null) {
          try {
            await put(key, {...record, 'state': pointer!['ended']});
          } catch (_) {
            // The pointer alone decides.
          }
          return ended;
        }
      }
      if (record['state'] == 'accepted') return _result(record);
      before = record;
      // Explicit same-device retry of unknown/in-flight uses the exact same
      // Matrix transaction ID. Never retry automatically in a background loop.
      if (record['state'] != 'inFlight') {
        record = {...record, 'state': 'inFlight'};
        await put(key, record);
      }
      final transactionId = record['transactionId'] as String;
      if (onDurable != null) {
        try {
          onDurable(
            ImmediateAttempt(actionId: id, transactionId: transactionId),
          );
        } catch (_) {
          // A UI callback never decides whether a durable message is sent.
        }
      }
      invokedTransport = true;
      final eventId = await transport(frozen, transactionId);
      if (eventId == null || !eventId.startsWith(r'$')) {
        record = {
          ...record,
          'state': 'unknown',
          'errorCode': 'noAcceptedEvent',
        };
      } else {
        record = {...record, 'state': 'accepted', 'eventId': eventId};
        record.remove('errorCode');
      }
      await put(key, record);
      return _result(record);
    } on ImmediateTransportNotStarted catch (error) {
      if (record == null || before == null) return _failure(id, error.code);
      record = switch (before['state']) {
        // An interrupted attempt may have reached the server.
        'inFlight' when !created => {
          ...before,
          'state': 'unknown',
          'errorCode': 'unconfirmed',
        },
        'inFlight' => {...before, 'state': 'failed', 'errorCode': error.code},
        _ => before,
      };
      try {
        await put(key, record);
      } catch (_) {}
      return _result(record);
    } on ImmediateTransportRejected catch (error) {
      if (record == null) return _failure(id, 'rejected');
      record = {...record, 'state': 'failed', 'errorCode': error.code};
      try {
        await put(key, record);
      } catch (_) {}
      return _result(record);
    } catch (_) {
      if (invokedTransport && record != null) {
        // A successful response may have been received but not persisted. Keep
        // inFlight/unknown until an explicit same-ID retry reconciles it.
        record = {...record, 'state': 'unknown', 'errorCode': 'unconfirmed'};
        try {
          await put(key, record);
        } catch (_) {}
        return _result(record);
      }
      return _failure(id, 'storageUnavailable');
    }
  }

  /// Call only after the encrypted composer clear has completed successfully.
  /// Persist completion before any cleanup so a crash cannot resurrect a send.
  Future<void> complete(String actionId) async {
    try {
      final pointer = await get('immediate:action:$actionId');
      final indexKey = pointer?['indexKey'];
      if (indexKey is! String) return;
      await _serialize(indexKey, () async {
        final record = await get(indexKey);
        if (record == null || record['actionId'] != actionId) return;
        if (record['deviceId'] != deviceId) {
          throw const ImmediateOutboxFailure(
            'differentDeviceNeedsReconciliation',
          );
        }
        if (_terminal(record['state'])) return;
        if (record['state'] != 'accepted') {
          throw const ImmediateOutboxFailure('notAccepted');
        }
        await _endNamed(actionId, 'completed', record);
        await put(indexKey, {...record, 'state': 'completed'});
      });
      _created.remove(actionId);
    } on ImmediateOutboxFailure {
      rethrow;
    } catch (_) {
      throw const ImmediateOutboxFailure('storageUnavailable');
    }
  }

  /// Records that no draft holds [actionId]'s text any more (the composer
  /// was cleared and its draft saved, or the text never came from a draft).
  /// From then on only its action ID reaches the attempt; an identical send
  /// is a new message. Idempotent; writes only the attempt's pointer, so it
  /// never waits for a transport that is still running.
  Future<void> markConsumed(String actionId) async {
    final pointerKey = 'immediate:action:$actionId';
    try {
      await _serialize(pointerKey, () async {
        final pointer = await get(pointerKey);
        final indexKey = pointer?['indexKey'];
        if (indexKey is! String || pointer!['consumed'] == true) return;
        await put(pointerKey, {...pointer, 'consumed': true});
      });
    } catch (_) {
      throw const ImmediateOutboxFailure('storageUnavailable');
    }
  }

  /// Retires an unsent attempt the user deleted from its bubble. Its content
  /// can then be sent again as a new message. An accepted attempt is
  /// completed instead: deleting a local echo never unsends a message.
  Future<void> discard(String actionId) async {
    try {
      final pointer = await get('immediate:action:$actionId');
      final indexKey = pointer?['indexKey'];
      if (indexKey is! String) return;
      await _serialize(indexKey, () async {
        final record = await get(indexKey);
        if (record == null || record['actionId'] != actionId) return;
        if (record['deviceId'] != deviceId) {
          throw const ImmediateOutboxFailure(
            'differentDeviceNeedsReconciliation',
          );
        }
        if (_terminal(record['state'])) return;
        final ended = record['state'] == 'accepted' ? 'completed' : 'discarded';
        await _endNamed(actionId, ended, record);
        await put(indexKey, {...record, 'state': ended});
      });
      _created.remove(actionId);
    } on ImmediateOutboxFailure {
      rethrow;
    } catch (_) {
      throw const ImmediateOutboxFailure('storageUnavailable');
    }
  }

  Future<T> _serialize<T>(String key, Future<T> Function() action) async {
    final previous = _tails[key] ?? Future<void>.value();
    final operation = previous.then((_) => action());
    final tail = operation.then<void>((_) {}, onError: (Object _) {});
    _tails[key] = tail;
    try {
      return await operation;
    } finally {
      if (identical(_tails[key], tail)) _tails.remove(key);
    }
  }

  static ImmediateSendResult _result(Map<String, dynamic> record) =>
      ImmediateSendResult(
        state: switch (record['state']) {
          'accepted' => ImmediateSendState.accepted,
          'failed' => ImmediateSendState.failed,
          _ => ImmediateSendState.unknown,
        },
        actionId: record['actionId'] as String,
        transactionId: record['transactionId'] as String,
        eventId: record['eventId'] as String?,
        errorCode: record['errorCode'] as String?,
      );

  static ImmediateSendResult _failure(String id, String code) =>
      ImmediateSendResult(
        state: ImmediateSendState.failed,
        actionId: id,
        transactionId: id.isEmpty ? '' : 'immediate-$id',
        errorCode: code,
      );

  static String _randomId() {
    final random = Random.secure();
    return base64UrlEncode(List<int>.generate(24, (_) => random.nextInt(256)));
  }

  static Object? _freeze(Object? value) {
    if (value is Map) {
      return Map<String, dynamic>.unmodifiable(
        value.map((key, item) => MapEntry(key as String, _freeze(item))),
      );
    }
    if (value is List) return List<dynamic>.unmodifiable(value.map(_freeze));
    return value;
  }

  static Object? _canonical(Object? value) {
    if (value is Map<String, dynamic>) {
      final keys = value.keys.toList()..sort();
      return {for (final key in keys) key: _canonical(value[key])};
    }
    if (value is List) return value.map(_canonical).toList();
    return value;
  }
}
