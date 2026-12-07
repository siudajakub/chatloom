// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';

import 'package:chatloom/personal/diagnostics_log.dart';
import 'package:chatloom/personal/performance_probe.dart';
import 'package:chatloom/personal/push_diagnostics.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';

/// Account-level timing points of [PersonalPerformanceProbe]:
///
/// * `sync.process`: sync response handed to the SDK → processed;
/// * `sync.wait.poll` / `sync.wait.catchup` / `sync.wait.initial`: request
///   sent → answer (a long-poll waits up to 30 s by design when nothing
///   happens; a catch-up should answer at once);
/// * `sync.db`: answer → stored (one database transaction, including the
///   wait for another transaction to finish);
/// * `sync.after`: stored → loop free again (device keys, to-device queue);
/// * `sync.idle`: loop free or failed → next request (retry backoff shows
///   here; a stopped loop shows as one long gap);
/// * `sync.fail`: request sent → error;
/// * `push.to_sync`: message push arrived → the same message stored by a
///   sync (`push.after_sync` when the sync had it first);
/// * `receive.row`: processing of a sync with a new incoming message → the
///   frame after the inbox published it (only while the inbox is shown);
/// * `inbox.publish`: one inbox refresh (selection over changed rooms).
///
/// Only durations, counts and code words are kept, plus a short ordered
/// [PersonalPerformanceProbe.timeline]; never room, event or user
/// identifiers (event IDs are held in memory only to pair a push with its
/// sync, and dropped after that or after [_pairHorizon]).
///
/// The same moments also go to [DiagnosticsLog] as structured records
/// (`sync.ok`, `sync.fail`, `sync.stall`, `push.*`; see
/// docs/diagnostics-upload.md), in every build: only durations, counts and
/// flags, never an event ID (only the push→sync delay is recorded).
abstract final class ClientPerformanceProbe {
  static final _watches = Expando<_SyncWatch>('performance sync watch');

  /// Starts watching [client]'s sync (idempotent; lives as long as it).
  /// The client is also offered to [DiagnosticsLog] for uploads.
  static void watch(Client client) {
    _watches[client] ??= _SyncWatch(client);
    DiagnosticsLog.attachClient(client);
  }

  /// The inbox of [client] published a refresh that took [elapsed].
  static void inboxPublished(Client client, Duration elapsed) {
    PersonalPerformanceProbe.record('inbox.publish', elapsed);
    _watches[client]?.published();
  }

  /// A message push for [eventId] reached this process ([onScreen]: the app
  /// was in front, so its sync loop should deliver the same message).
  static void pushArrived(Client client, String eventId, {bool? onScreen}) =>
      _watches[client]?.pushArrived(eventId, onScreen: onScreen);

  /// The app's lifecycle changed: a line in the timeline.
  static void lifecycle(String state) =>
      PersonalPerformanceProbe.note('app $state');
}

/// A receive older than this when the inbox publishes was waiting for a
/// covered inbox (phone layout, chat open), not for the app: not a sample.
const _receiveHorizon = Duration(seconds: 5);

/// A push and a sync of the same message further apart are not paired.
const _pairHorizon = Duration(minutes: 15);

/// Event IDs remembered per side for pairing.
const _pairCapacity = 200;

/// A sync phase still running this long is recorded once as `sync.stall`
/// (a long-poll's wait counts from the end of its server timeout).
const syncStallAfter = Duration(seconds: 20);

String _errorType(Object? error) => error == null
    ? 'unknown'
    : PushDiagnostics.errorType(
        error,
      ).replaceAll(RegExp(r'[^A-Za-z0-9_.:+-]'), '_');

String _ms(Duration d) => d.inMilliseconds < 1000
    ? '${d.inMilliseconds}ms'
    : '${(d.inMilliseconds / 1000).toStringAsFixed(1)}s';

class _SyncWatch {
  _SyncWatch(this.client) {
    client.onSyncStatus.stream.listen(_onStatus, onError: (_) {});
    client.onSync.stream.listen(_onSync, onError: (_) {});
    client.onTimelineEvent.stream.listen(_onTimelineEvent, onError: (_) {});
  }

  final Client client;
  Stopwatch? _processing;
  Stopwatch? _receive;

  // One cycle: request → answer → stored → free.
  Stopwatch? _wait;
  Stopwatch? _db;
  Stopwatch? _after;
  Stopwatch? _idle;
  String _kind = 'poll';
  int _rooms = 0;
  int _events = 0;
  Duration? _waited;
  Duration? _stored;
  Duration? _idled;

  // One stall record per sync at most.
  Timer? _stallTimer;
  bool _stalled = false;

  final _pushes = <String, (DateTime, bool?)>{};
  final _synced = <String, DateTime>{};

  String get _loop =>
      '${client.backgroundSync ? '' : ' loop=off'}'
      '${client.syncRetryPending ? ' retry-pending' : ''}';

  void _watchStall(String phase, Stopwatch watch, Duration after) {
    _stallTimer?.cancel();
    _stallTimer = null;
    if (_stalled) return;
    _stallTimer = Timer(after, () {
      _stallTimer = null;
      _stalled = true;
      DiagnosticsLog.add('sync.stall', {
        'phase': phase,
        'ms': watch.elapsedMilliseconds,
        'kind': _kind,
      });
      PersonalPerformanceProbe.note(
        'sync $_kind still $phase after ${_ms(watch.elapsed)}',
      );
    });
  }

  void _stopStall() {
    _stallTimer?.cancel();
    _stallTimer = null;
  }

  void _onStatus(SyncStatusUpdate update) {
    switch (update.status) {
      case SyncStatus.waitingForResponse:
        if (_wait != null) {
          PersonalPerformanceProbe.note(
            'sync $_kind replaced after ${_ms(_wait!.elapsed)}',
          );
        }
        final idle = _idle;
        _idle = null;
        _idled = idle?.elapsed;
        if (idle != null) {
          PersonalPerformanceProbe.record('sync.idle', idle.elapsed);
        }
        final timeout = client.syncRequestTimeout;
        _kind = client.prevBatch == null
            ? 'initial'
            : timeout == Duration.zero
            ? 'catchup'
            : 'poll';
        _wait = Stopwatch()..start();
        _stalled = false;
        _watchStall(
          'waiting',
          _wait!,
          _kind == 'poll' && timeout != null
              ? timeout + syncStallAfter
              : syncStallAfter,
        );
        _rooms = 0;
        _events = 0;
        _waited = _stored = null;
      case SyncStatus.processing:
        _rooms++;
        final wait = _wait;
        if (wait != null) {
          _wait = null;
          _waited = wait.elapsed;
          PersonalPerformanceProbe.record('sync.wait.$_kind', wait.elapsed);
          _db = Stopwatch()..start();
          _watchStall('processing', _db!, syncStallAfter);
        }
        _processing ??= Stopwatch()..start();
      case SyncStatus.cleaningUp:
        final db = _db;
        _db = null;
        if (db != null) {
          _stored = db.elapsed;
          PersonalPerformanceProbe.record('sync.db', db.elapsed);
        }
        _after = Stopwatch()..start();
        _watchStall('cleaningup', _after!, syncStallAfter);
      case SyncStatus.finished:
        _stopStall();
        final processing = _processing;
        _processing = null;
        if (processing != null) {
          PersonalPerformanceProbe.record('sync.process', processing.elapsed);
        }
        final after = _after;
        _after = null;
        if (after != null) {
          PersonalPerformanceProbe.record('sync.after', after.elapsed);
        }
        DiagnosticsLog.add('sync.ok', {
          'kind': _kind,
          'idle': _idled?.inMilliseconds,
          'wait': _waited?.inMilliseconds,
          'db': _stored?.inMilliseconds,
          'after': after?.elapsedMilliseconds,
          'rooms': _rooms > 0 ? _rooms - 1 : 0,
          'events': _events,
          if (!client.backgroundSync) 'loop_off': true,
          if (client.syncRetryPending) 'retry': true,
        });
        // A push whose sync never came is noticed at the next sync.
        if (_pushes.isNotEmpty) _expirePushes(DateTime.now());
        // Quiet long-polls that brought nothing are not worth a line.
        if (_events > 0 || _kind != 'poll' || _slow(after)) {
          PersonalPerformanceProbe.note(
            'sync $_kind ok'
            '${_idled == null ? '' : ' idle=${_ms(_idled!)}'}'
            '${_waited == null ? '' : ' wait=${_ms(_waited!)}'}'
            '${_stored == null ? '' : ' db=${_ms(_stored!)}'}'
            '${after == null ? '' : ' after=${_ms(after.elapsed)}'}'
            ' rooms=${_rooms > 0 ? _rooms - 1 : 0} events=$_events$_loop',
          );
        }
        _idle = Stopwatch()..start();
      case SyncStatus.error:
        _stopStall();
        _processing = null;
        final failed = _wait ?? _db ?? _after;
        _wait = _db = _after = null;
        if (failed != null) {
          PersonalPerformanceProbe.record('sync.fail', failed.elapsed);
        }
        DiagnosticsLog.add('sync.fail', {
          'kind': _kind,
          'ms': failed?.elapsedMilliseconds,
          'err': _errorType(update.error?.exception),
        });
        PersonalPerformanceProbe.note(
          'sync $_kind FAILED'
          '${failed == null ? '' : ' after ${_ms(failed.elapsed)}'}'
          ' ${update.error?.exception.runtimeType ?? 'unknown'}$_loop',
        );
        _idle = Stopwatch()..start();
    }
  }

  bool _slow(Stopwatch? after) =>
      (_stored != null && _stored! > const Duration(seconds: 1)) ||
      (after != null && after.elapsed > const Duration(seconds: 1)) ||
      (_idled != null && _idled! > const Duration(seconds: 2));

  void _onSync(SyncUpdate sync) {
    final own = client.userID;
    var incoming = false;
    for (final room in sync.rooms?.join?.values ?? const <JoinedRoomUpdate>[]) {
      for (final event in room.timeline?.events ?? const <MatrixEvent>[]) {
        _events++;
        if (event.senderId != own &&
            (event.type == EventTypes.Message ||
                event.type == EventTypes.Encrypted ||
                event.type == EventTypes.Sticker)) {
          incoming = true;
        }
      }
    }
    if (incoming) _receive ??= _processing ?? (Stopwatch()..start());
  }

  void _onTimelineEvent(Event event) {
    final now = DateTime.now();
    final pushed = _pushes.remove(event.eventId);
    if (pushed != null) {
      final (at, onScreen) = pushed;
      final delay = now.difference(at);
      PersonalPerformanceProbe.record('push.to_sync', delay);
      DiagnosticsLog.add('push.to_sync', {
        'ms': delay.inMilliseconds,
        'on_screen': onScreen,
      });
      PersonalPerformanceProbe.note(
        'push→sync ${_ms(delay)}${_where(onScreen)}',
      );
      return;
    }
    _synced[event.eventId] = now;
    _trim(_synced, now, (at) => at);
  }

  void pushArrived(String eventId, {bool? onScreen}) {
    final now = DateTime.now();
    final synced = _synced.remove(eventId);
    DiagnosticsLog.add('push.recv', {
      'on_screen': onScreen,
      'local': synced != null,
    });
    if (synced != null) {
      final lead = now.difference(synced);
      PersonalPerformanceProbe.record('push.after_sync', lead);
      DiagnosticsLog.add('push.after_sync', {'ms': lead.inMilliseconds});
      PersonalPerformanceProbe.note(
        'push arrived ${_ms(lead)} after sync had it${_where(onScreen)}',
      );
      return;
    }
    PersonalPerformanceProbe.note(
      'push arrived, not synced yet${_where(onScreen)}$_loop',
    );
    _pushes[eventId] = (now, onScreen);
    _expirePushes(now);
  }

  void _expirePushes(DateTime now) => _trim(
    _pushes,
    now,
    (entry) => entry.$1,
    expired: (entry) {
      DiagnosticsLog.add('push.never', {'on_screen': entry.$2});
      PersonalPerformanceProbe.note(
        'push never synced within ${_pairHorizon.inMinutes} min'
        '${_where(entry.$2)}',
      );
    },
  );

  static String _where(bool? onScreen) => onScreen == null
      ? ''
      : onScreen
      ? ' (on screen)'
      : ' (background)';

  static void _trim<V>(
    Map<String, V> map,
    DateTime now,
    DateTime Function(V) at, {
    void Function(V)? expired,
  }) {
    final stale = [
      for (final entry in map.entries)
        if (now.difference(at(entry.value)) > _pairHorizon) entry.key,
    ];
    for (final key in stale) {
      final value = map.remove(key);
      if (value != null) expired?.call(value);
    }
    while (map.length > _pairCapacity) {
      map.remove(map.keys.first);
    }
  }

  void published() {
    final receive = _receive;
    if (receive == null) return;
    _receive = null;
    if (receive.elapsed > _receiveHorizon) return;
    PersonalPerformanceProbe.afterFrame(
      () => PersonalPerformanceProbe.record('receive.row', receive.elapsed),
    );
  }
}

/// Times the Matrix requests whose latency the probe needs, after the
/// privacy guard decided to send them:
///
/// * `members.fetch`: `GET …/rooms/{room}/members` until the body is read
///   (how often the trust check and encryption hit the network);
/// * `send.http`: `PUT …/rooms/{room}/send/…` until the server answered.
///
/// Every other request passes through untouched.
class PerformanceTimingClient extends http.BaseClient {
  PerformanceTimingClient(this.inner);

  final http.Client inner;

  static String? operationOf(http.BaseRequest request) {
    final segments = request.url.pathSegments;
    if (segments.length < 6 ||
        segments[0] != '_matrix' ||
        segments[1] != 'client' ||
        segments[3] != 'rooms') {
      return null;
    }
    final operation = segments[5];
    if (operation == 'members' && request.method == 'GET') {
      return 'members.fetch';
    }
    if (operation == 'send' && request.method == 'PUT') return 'send.http';
    return null;
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final operation = operationOf(request);
    if (operation == null) return inner.send(request);
    final watch = Stopwatch()..start();
    final response = await inner.send(request);
    if (operation == 'send.http') {
      PersonalPerformanceProbe.record(operation, watch.elapsed);
      return response;
    }
    var recorded = false;
    void done() {
      if (recorded) return;
      recorded = true;
      PersonalPerformanceProbe.record(operation, watch.elapsed);
    }

    return http.StreamedResponse(
      response.stream.transform(
        StreamTransformer.fromHandlers(
          handleDone: (sink) {
            done();
            sink.close();
          },
        ),
      ),
      response.statusCode,
      contentLength: response.contentLength,
      request: response.request,
      headers: response.headers,
      isRedirect: response.isRedirect,
      persistentConnection: response.persistentConnection,
      reasonPhrase: response.reasonPhrase,
    );
  }

  @override
  void close() => inner.close();
}
