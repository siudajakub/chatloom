// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';
import 'dart:convert';
import 'dart:io' show HttpDate;
import 'dart:math';

import 'package:chatloom/personal/diagnostics/diagnostics_record.dart';
import 'package:chatloom/personal/diagnostics/diagnostics_recorder.dart';
import 'package:chatloom/personal/diagnostics/diagnostics_store.dart';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

/// Upload path on the push gateway.
const diagnosticsUploadPath = '/_personal/diagnostics/v1/upload';

/// The signed-in account an upload proves (OpenID, as for push setup).
class DiagnosticsAccount {
  const DiagnosticsAccount(this.userId, this.openId, {this.forget});

  final String userId;
  final Future<Map<String, Object?>> Function() openId;

  /// Drops a cached proof (the gateway answered 401/403).
  final void Function()? forget;
}

/// OpenID proofs per account, reused until 60 s before they expire
/// (`expires_in`), so an upload does not ask the homeserver every time.
class DiagnosticsOpenIdCache {
  DiagnosticsOpenIdCache({DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  final DateTime Function() _clock;
  final _proofs = <String, (Map<String, Object?>, DateTime)>{};

  /// Margin before `expires_in` after which a proof is fetched again.
  static const margin = Duration(seconds: 60);

  Future<Map<String, Object?>> get(
    String userId,
    Future<Map<String, Object?>> Function() fetch,
  ) async {
    final known = _proofs[userId];
    if (known != null && _clock().isBefore(known.$2)) return known.$1;
    final requested = _clock();
    final proof = await fetch();
    final seconds = proof['expires_in'];
    if (seconds is int && seconds > margin.inSeconds) {
      _proofs[userId] = (
        proof,
        requested.add(Duration(seconds: seconds) - margin),
      );
    } else {
      _proofs.remove(userId);
    }
    return proof;
  }

  void forget(String userId) => _proofs.remove(userId);

  void clear() => _proofs.clear();
}

/// How the last upload attempt ended.
enum DiagnosticsUploadResult {
  /// Every record up to now reached the server.
  sent,

  /// The server asked to wait (429/503): retried later, same batch.
  busy,

  /// No answer or another server error (offline, timeout, 5xx, other
  /// 4xx): retried later with backoff, same batch.
  network,

  /// The server refused a batch for good (400, 413, too large to send, or
  /// 401/403 for more than a day): it was skipped.
  rejected,

  /// No signed-in account to prove.
  noAccount,

  /// The OpenID proof could not be fetched from the homeserver, or the
  /// gateway did not accept it (401/403): retried later with backoff.
  noProof,
}

/// The last upload, as shown in Settings.
class DiagnosticsUploadStatus {
  const DiagnosticsUploadStatus({
    this.at,
    this.result,
    this.status,
    this.sentAt,
    this.retryAt,
  });

  /// Time of the last attempt and how it ended.
  final DateTime? at;
  final DiagnosticsUploadResult? result;

  /// HTTP status of the last attempt (0: no answer).
  final int? status;

  /// Last time records reached the server.
  final DateTime? sentAt;

  /// No upload before this (the server's `Retry-After`).
  final DateTime? retryAt;
}

/// Sends the log to `<gateway>/_personal/diagnostics/v1/upload` in chunks of
/// at most [maxRecords] records and [maxRecordBytes] bytes, each under a
/// random batch id that is kept until the server answered, so a retried
/// chunk is the same batch (the gateway stores it once). The upload offset
/// of every day file lives in SharedPreferences.
///
/// Answers: 2xx sent; 400 and 413 final for that batch (skipped); anything
/// else (no answer, 5xx, 429, 401/403, other 4xx) keeps the batch and its
/// id and waits: `Retry-After` when given (at most 1 h), otherwise 60 s
/// doubling per consecutive failure up to 1 h. A batch still answered
/// 401/403 more than [authGiveUp] after its first 401/403 is dropped, so a
/// lasting proof problem cannot wedge the log.
class DiagnosticsUploader {
  DiagnosticsUploader({
    required this.recorder,
    required this.preferences,
    required this.endpoint,
    required this.account,
    required this.device,
    http.Client Function()? transport,
    Random? random,
    this.maxRecords = 1000,
    this.maxRecordBytes = 240 * 1024,
    this.maxChunks = 20,
    this.timeout = const Duration(seconds: 30),
  }) : _transport = transport ?? http.Client.new,
       _random = random ?? Random.secure();

  static const installKey = 'personal_diag_install_v1';

  /// Upload offset per day file: `{"YYYY-MM-DD.jsonl": bytes}`.
  static const cursorKey = 'personal_diag_offsets_v1';
  static const failuresKey = 'personal_diag_failures_v1';
  static const batchKey = 'personal_diag_batch_v1';
  static const retryKey = 'personal_diag_retry_at_v1';
  static const lastKey = 'personal_diag_last_v1';

  /// Largest request body the gateway accepts.
  static const maxBodyBytes = 262144;

  /// Platforms the gateway accepts in `device.platform`.
  static const platforms = {
    'android',
    'macos',
    'linux',
    'ios',
    'windows',
    'web',
    'fuchsia',
  };

  /// A batch refused with 401/403 for longer than this is dropped.
  static const authGiveUp = Duration(hours: 24);

  /// `device.app` as the gateway accepts it (`^[0-9A-Za-z.+-]{1,32}$`):
  /// other characters become `.`, at most 32 characters, `0` when empty.
  static String sanitizeApp(String raw) {
    var app = raw.replaceAll(RegExp(r'[^0-9A-Za-z.+-]'), '.');
    if (app.length > 32) app = app.substring(0, 32);
    return app.isEmpty ? '0' : app;
  }

  final DiagnosticsRecorder recorder;
  final Future<SharedPreferences> Function() preferences;

  /// Upload URL, or null when there is no gateway.
  final Uri? Function() endpoint;
  final Future<DiagnosticsAccount?> Function() account;

  /// `platform` and `app` of the device block.
  final Future<Map<String, String>> Function() device;
  final http.Client Function() _transport;
  final Random _random;
  final int maxRecords;
  final int maxRecordBytes;
  final int maxChunks;
  final Duration timeout;

  DiagnosticsStore get _store => recorder.store;
  Future<DiagnosticsUploadResult?>? _running;

  /// Uploads what is new; null when there was nothing to do (no gateway,
  /// waiting for `Retry-After`, nothing new). Never throws; shares a run
  /// already in progress.
  Future<DiagnosticsUploadResult?> upload() =>
      _running ??= _upload().whenComplete(() => _running = null);

  Future<DiagnosticsUploadResult?> _upload() async {
    try {
      final url = endpoint();
      if (url == null || !recorder.enabled) return null;
      final prefs = await preferences();
      final now = recorder.now();
      final retryAt = prefs.getInt(retryKey);
      if (retryAt != null && retryAt > now.millisecondsSinceEpoch) return null;
      await recorder.flush();
      if (await _store.readFrom(_offsets(prefs)) == null &&
          prefs.getString(batchKey) == null) {
        return null;
      }
      final info = await device();
      final platform = info['platform'];
      // The gateway refuses any other platform (400): keep the records.
      if (!platforms.contains(platform)) return null;
      final owner = await account();
      if (owner == null) {
        return await _finish(prefs, DiagnosticsUploadResult.noAccount, null);
      }
      Map<String, Object?> proof;
      try {
        proof = await owner.openId().timeout(timeout);
      } catch (_) {
        return await _finish(prefs, DiagnosticsUploadResult.noProof, null);
      }
      final envelope = <String, Object?>{
        'account_sha256': sha256.convert(utf8.encode(owner.userId)).toString(),
        'openid': proof,
        'device': {
          'platform': platform,
          'app': sanitizeApp(info['app'] ?? ''),
          'install': await installId(prefs),
        },
      };
      final transport = _transport();
      try {
        DiagnosticsUploadResult? result;
        for (var i = 0; i < maxChunks; i++) {
          final step = await _chunk(prefs, url, envelope, transport, owner);
          if (step == null) break;
          result = step;
          if (step != DiagnosticsUploadResult.sent) break;
        }
        if (result == null) return null;
        return await _finish(prefs, result, _lastStatus);
      } finally {
        transport.close();
      }
    } catch (_) {
      return null;
    }
  }

  int? _lastStatus;

  /// One chunk: the pending batch again, or the next records under a new
  /// batch id. Null when nothing is left.
  Future<DiagnosticsUploadResult?> _chunk(
    SharedPreferences prefs,
    Uri url,
    Map<String, Object?> envelope,
    http.Client transport,
    DiagnosticsAccount owner,
  ) async {
    final offsets = _offsets(prefs);
    var pending = _pending(prefs);
    List<String>? lines;
    if (pending != null &&
        (offsets[pending.from.file] ?? 0) == pending.from.offset) {
      lines = await _store.readRange(pending.from, pending.to);
      if (lines == null) {
        // Deleted by retention or Clear meanwhile.
        await prefs.remove(batchKey);
        pending = null;
      }
    } else if (pending != null) {
      await prefs.remove(batchKey);
      pending = null;
    }
    if (pending == null) {
      final chunk = await _store.readFrom(
        offsets,
        maxRecords: maxRecords,
        maxBytes: maxRecordBytes,
      );
      if (chunk == null) return null;
      pending = _Batch(newBatchId(), chunk.from, chunk.to);
      lines = chunk.lines;
      await prefs.setString(batchKey, jsonEncode(pending.toJson()));
    }
    final records = <Map<String, Object>>[];
    for (final line in lines!) {
      try {
        final record = diagnosticsRecordFromJson(jsonDecode(line));
        if (record != null) records.add(record);
      } catch (_) {}
    }
    if (records.isEmpty) {
      await _advance(prefs, pending);
      return _chunk(prefs, url, envelope, transport, owner);
    }
    final body = utf8.encode(
      jsonEncode({...envelope, 'batch': pending.id, 'records': records}),
    );
    if (body.length > maxBodyBytes) {
      await _advance(prefs, pending);
      return DiagnosticsUploadResult.rejected;
    }
    final watch = Stopwatch()..start();
    var status = 0;
    http.StreamedResponse? response;
    try {
      final request = http.Request('POST', url)
        ..followRedirects = false
        ..headers['content-type'] = 'application/json'
        ..bodyBytes = body;
      response = await transport.send(request).timeout(timeout);
      status = response.statusCode;
      await response.stream
          .take(64)
          .drain<void>()
          .timeout(timeout)
          .catchError((Object _) {});
    } catch (_) {
      status = 0;
    }
    _lastStatus = status;
    recorder.add('diag.upload', {
      'n': records.length,
      'ms': watch.elapsedMilliseconds,
      'status': status,
    });
    final now = recorder.now();
    if (status >= 200 && status < 300) {
      await _advance(prefs, pending);
      await prefs.setInt('${lastKey}_sent', now.millisecondsSinceEpoch);
      return DiagnosticsUploadResult.sent;
    }
    if (status == 400 || status == 413) {
      // Final for this batch: the gateway will never take it.
      await _advance(prefs, pending);
      return DiagnosticsUploadResult.rejected;
    }
    final auth = status == 401 || status == 403;
    if (auth) {
      owner.forget?.call();
      final first = pending.authAt;
      if (first == null) {
        await prefs.setString(
          batchKey,
          jsonEncode(pending.withAuthAt(now.millisecondsSinceEpoch).toJson()),
        );
      } else if (now.millisecondsSinceEpoch - first >=
          authGiveUp.inMilliseconds) {
        await _advance(prefs, pending);
        return DiagnosticsUploadResult.rejected;
      }
    }
    // Kept: the same batch goes again after the wait.
    final failures = (prefs.getInt(failuresKey) ?? 0) + 1;
    await prefs.setInt(failuresKey, failures);
    final wait = retryAfter(
      response?.headers['retry-after'],
      now,
      fallback: backoff(failures),
    );
    await prefs.setInt(retryKey, now.add(wait).millisecondsSinceEpoch);
    if (status == 429 || status == 503) return DiagnosticsUploadResult.busy;
    if (auth) return DiagnosticsUploadResult.noProof;
    return DiagnosticsUploadResult.network;
  }

  /// Wait after [failures] consecutive failed attempts without
  /// `Retry-After`: 60 s, doubling, at most one hour.
  static Duration backoff(int failures) {
    const longest = Duration(hours: 1);
    if (failures <= 1) return const Duration(seconds: 60);
    if (failures > 7) return longest;
    final wait = Duration(seconds: 60 << (failures - 1));
    return wait > longest ? longest : wait;
  }

  Future<void> _advance(SharedPreferences prefs, _Batch batch) async {
    final offsets = _offsets(prefs);
    final present = await _store.names();
    offsets.removeWhere((name, _) => !present.contains(name));
    offsets[batch.to.file] = batch.to.offset;
    await prefs.setString(cursorKey, jsonEncode(offsets));
    await prefs.remove(batchKey);
    await prefs.remove(failuresKey);
  }

  Future<DiagnosticsUploadResult> _finish(
    SharedPreferences prefs,
    DiagnosticsUploadResult result,
    int? status,
  ) async {
    await prefs.setString(
      lastKey,
      jsonEncode({
        'at': recorder.now().millisecondsSinceEpoch,
        'result': result.name,
        'status': ?status,
      }),
    );
    return result;
  }

  /// `Retry-After` in seconds or as an HTTP date; [fallback] when missing
  /// or unreadable; at most one hour.
  static Duration retryAfter(
    String? header,
    DateTime now, {
    Duration fallback = const Duration(seconds: 60),
  }) {
    const longest = Duration(hours: 1);
    if (header == null) return fallback;
    final value = header.trim();
    Duration? wait;
    final seconds = int.tryParse(value);
    if (seconds != null) {
      wait = Duration(seconds: seconds);
    } else {
      try {
        wait = HttpDate.parse(value).difference(now);
      } catch (_) {}
    }
    if (wait == null) return fallback;
    if (wait < const Duration(seconds: 1)) return const Duration(seconds: 1);
    return wait > longest ? longest : wait;
  }

  /// A fresh idempotency key: 32 chars of `[A-Za-z0-9_-]`.
  String newBatchId() => base64Url
      .encode(List<int>.generate(24, (_) => _random.nextInt(256)))
      .replaceAll('=', '');

  /// Random per install, 32 hex chars, kept in SharedPreferences.
  Future<String> installId(SharedPreferences prefs) async {
    final known = prefs.getString(installKey);
    if (known != null && RegExp(r'^[0-9a-f]{32}$').hasMatch(known)) {
      return known;
    }
    final id = List<String>.generate(
      16,
      (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    await prefs.setString(installKey, id);
    return id;
  }

  static Map<String, int> _offsets(SharedPreferences prefs) {
    try {
      final raw = prefs.getString(cursorKey);
      final json = raw == null ? null : jsonDecode(raw);
      if (json is! Map) return {};
      return {
        for (final entry in json.entries)
          if (entry.key is String &&
              DiagnosticsStore.isLogName(entry.key as String) &&
              entry.value is int &&
              (entry.value as int) >= 0)
            entry.key as String: entry.value as int,
      };
    } catch (_) {
      return {};
    }
  }

  static _Batch? _pending(SharedPreferences prefs) {
    try {
      final raw = prefs.getString(batchKey);
      return raw == null ? null : _Batch.fromJson(jsonDecode(raw));
    } catch (_) {
      return null;
    }
  }

  /// Forgets the cursor and any pending batch (the log was cleared).
  Future<void> reset() async {
    try {
      final prefs = await preferences();
      await prefs.remove(cursorKey);
      await prefs.remove(batchKey);
      await prefs.remove(failuresKey);
      await prefs.remove(retryKey);
    } catch (_) {}
  }

  /// The last attempt, as stored.
  Future<DiagnosticsUploadStatus> status() async {
    try {
      final prefs = await preferences();
      DateTime? time(int? ms) =>
          ms == null ? null : DateTime.fromMillisecondsSinceEpoch(ms);
      final raw = prefs.getString(lastKey);
      final last = raw == null ? null : jsonDecode(raw);
      final retryAt = prefs.getInt(retryKey);
      return DiagnosticsUploadStatus(
        at: last is Map ? time(last['at'] as int?) : null,
        result: last is Map
            ? DiagnosticsUploadResult.values
                  .where((r) => r.name == last['result'])
                  .firstOrNull
            : null,
        status: last is Map ? last['status'] as int? : null,
        sentAt: time(prefs.getInt('${lastKey}_sent')),
        retryAt:
            retryAt != null && retryAt > recorder.now().millisecondsSinceEpoch
            ? time(retryAt)
            : null,
      );
    } catch (_) {
      return const DiagnosticsUploadStatus();
    }
  }
}

class _Batch {
  const _Batch(this.id, this.from, this.to, {this.authAt});

  final String id;
  final DiagnosticsCursor from;
  final DiagnosticsCursor to;

  /// First 401/403 for this batch (ms since epoch).
  final int? authAt;

  _Batch withAuthAt(int at) => _Batch(id, from, to, authAt: at);

  Map<String, Object> toJson() => {
    'id': id,
    'from': from.toJson(),
    'to': to.toJson(),
    'auth': ?authAt,
  };

  static _Batch? fromJson(Object? json) {
    if (json is! Map) return null;
    final id = json['id'];
    final from = DiagnosticsCursor.fromJson(json['from']);
    final to = DiagnosticsCursor.fromJson(json['to']);
    final auth = json['auth'];
    if (id is! String || from == null || to == null) return null;
    if (!RegExp(r'^[A-Za-z0-9_-]{22,64}$').hasMatch(id)) return null;
    return _Batch(id, from, to, authAt: auth is int ? auth : null);
  }
}
