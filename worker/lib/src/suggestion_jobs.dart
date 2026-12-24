// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'package:matrix/matrix.dart';
import 'package:personal_core/personal_core.dart';
import 'ports.dart';
import 'store.dart';
import 'suggestion_provider.dart';

/// Answers reply suggestion requests from the owner's trusted devices, beside
/// the daemon loop: the user is waiting with the chat open.
///
/// Requests and answers are encrypted device messages. Neither is stored or
/// logged; the store only learns when a request was paid and its cost. There
/// is no way to send a message from here.
class SuggestionJobs {
  /// One request runs, this many wait.
  static const maxWaiting = 2;
  static const spendCheckpoint = 'suggestion-spend';
  static const maxRememberedIds = 256;
  static const answerTimeout = Duration(seconds: 10);

  final Client client;
  final WorkerStore store;
  final ReplySuggester suggester;

  /// The journal's live set of trusted device ids.
  final Set<String> trustedDevices;
  final DateTime Function() clock;

  /// Told each provider outcome: null after a success, else its code.
  final void Function(String? failure)? onProvider;

  /// Ids already handled, oldest first.
  final _seen = <String>{};
  final _waiting = Queue<_Job>();
  StreamSubscription<ToDeviceEvent>? _requests;
  Future<void>? _active;
  bool _running = false;
  bool _closed = false;

  SuggestionJobs(
    this.client,
    this.store,
    this.suggester,
    this.trustedDevices, {
    DateTime Function()? clock,
    this.onProvider,
  }) : clock = clock ?? DateTime.now;

  bool get configured => suggester.configured;

  /// Completes when nothing runs or waits (tests).
  Future<void> get idle => _active ?? Future<void>.value();

  void start() {
    _requests ??= client.onToDeviceEvent.stream.listen(_receive);
  }

  void close() {
    _closed = true;
    _waiting.clear();
    unawaited(_requests?.cancel());
  }

  void _receive(ToDeviceEvent event) {
    if (_closed || event.type != SuggestionLimits.requestType) return;
    final asker = _asker(event);
    final id = event.content['id'];
    // Nobody to answer, or an id already handled: silence.
    if (asker == null || !SuggestionLimits.validId(id)) return;
    if (!_seen.add(id as String)) return;
    if (_seen.length > maxRememberedIds) _seen.remove(_seen.first);

    final now = clock();
    final request = SuggestionRequest.tryParse(event.content);
    final refusal = request == null
        ? SuggestionErrors.invalidRequest
        : now.difference(request.createdAt).abs() > SuggestionLimits.lifetime
        ? SuggestionErrors.expired
        : !suggester.configured
        ? SuggestionErrors.notConfigured
        : _waiting.length >= maxWaiting
        ? SuggestionErrors.busy
        : null;
    if (request == null || refusal != null) {
      unawaited(_answer(asker, SuggestionResult.failure(id, refusal!)));
      return;
    }
    _waiting.add((asker: asker, request: request, receivedAt: now));
    if (!_running) _active = _drain();
  }

  /// The trusted own device that provably sent [event]: it came encrypted
  /// and its Olm session belongs to that device's identity key.
  _Asker? _asker(ToDeviceEvent event) {
    final key = event.encryptedContent?['sender_key'];
    if (key is! String || event.sender != client.userID) return null;
    for (final device in _ownDevices) {
      if (device.curve25519Key == key && _trusted(device)) {
        return (deviceId: device.deviceId!, key: key);
      }
    }
    return null;
  }

  Iterable<DeviceKeys> get _ownDevices =>
      client.userDeviceKeys[client.userID]?.deviceKeys.values ?? const [];

  bool _trusted(DeviceKeys device) =>
      device.deviceId != client.deviceID &&
      trustedDevices.contains(device.deviceId) &&
      device.verified &&
      !device.blocked;

  Future<void> _drain() async {
    _running = true;
    try {
      while (_waiting.isNotEmpty && !_closed) {
        final job = _waiting.removeFirst();
        await _answer(job.asker, await _run(job));
      }
    } finally {
      _running = false;
    }
  }

  Future<SuggestionResult> _run(_Job job) async {
    final id = job.request.id;
    // The app stopped waiting: pay for nothing.
    if (clock().difference(job.receivedAt) >= SuggestionLimits.timeout) {
      return SuggestionResult.failure(id, SuggestionErrors.expired);
    }
    try {
      final texts = await suggester
          .suggest(job.request, _reserve, onCost: _settle)
          .timeout(SuggestionLimits.timeout);
      onProvider?.call(null);
      if (texts.isEmpty) {
        return SuggestionResult.failure(id, SuggestionErrors.failed);
      }
      return SuggestionResult.of(id, texts);
    } on WorkerFailure catch (e) {
      onProvider?.call(e.code);
      return SuggestionResult.failure(
        id,
        SuggestionErrors.all.contains(e.code)
            ? e.code
            : SuggestionErrors.failed,
      );
    } on TimeoutException {
      return SuggestionResult.failure(id, SuggestionErrors.unavailable);
    } catch (_) {
      return SuggestionResult.failure(id, SuggestionErrors.failed);
    }
  }

  /// Books the highest possible cost before the request leaves, within the
  /// rolling 24 hours. Only times and costs are kept.
  void _reserve(double cost) {
    if (_closed || !cost.isFinite || cost < 0) {
      throw const WorkerFailure(SuggestionErrors.failed);
    }
    final now = clock().millisecondsSinceEpoch;
    final from = now - const Duration(hours: 24).inMilliseconds;
    final stored = store.checkpoint(spendCheckpoint);
    final recent = [
      for (final entry in jsonDecode(stored ?? '[]') as List)
        if (((entry as List)[0] as int) > from) entry,
    ];
    final spent = recent.fold(0.0, (sum, entry) => sum + (entry[1] as num));
    if (spent + cost > SuggestionLimits.dailyBudgetUsd) {
      throw const WorkerFailure(SuggestionErrors.dailyBudget);
    }
    store.setCheckpoint(
      spendCheckpoint,
      jsonEncode([
        ...recent,
        [now, cost],
      ]),
    );
  }

  /// Puts the real cost in place of the reservation, which is far higher and
  /// would use up the day after some twenty requests. Requests run one after
  /// another, so the last entry is this one's.
  void _settle(double cost) {
    if (_closed || !cost.isFinite || cost < 0) return;
    final entries = jsonDecode(store.checkpoint(spendCheckpoint) ?? '[]');
    if (entries is! List || entries.isEmpty) return;
    final last = entries.last as List;
    if (cost > (last[1] as num)) return;
    store.setCheckpoint(
      spendCheckpoint,
      jsonEncode([
        ...entries.take(entries.length - 1),
        [last[0], cost],
      ]),
    );
  }

  /// Sends [result] to the asking device only, if it is still trusted.
  Future<void> _answer(_Asker asker, SuggestionResult result) async {
    if (_closed) return;
    try {
      final device = _ownDevices
          .where(
            (device) =>
                device.deviceId == asker.deviceId &&
                device.curve25519Key == asker.key &&
                _trusted(device),
          )
          .firstOrNull;
      if (device == null) return;
      await client
          .sendToDeviceEncrypted(
            [device],
            SuggestionLimits.resultType,
            result.toJson(),
            onlyVerified: true,
          )
          .timeout(answerTimeout);
      stderr.writeln('Reply suggestions: ${result.error ?? 'done'}');
    } catch (_) {
      // The app shows its own timeout; the user can ask again.
      stderr.writeln('Reply suggestions: answer_not_sent');
    }
  }
}

typedef _Asker = ({String deviceId, String key});
typedef _Job = ({_Asker asker, SuggestionRequest request, DateTime receivedAt});
