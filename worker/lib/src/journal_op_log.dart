// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

/// Where content-free diagnostic lines go (journald via stderr by default).
typedef WorkerLog = void Function(String line);

void _stderrLog(String line) => stderr.writeln(line);

/// One content-free line per journal operation the worker handles:
///
/// `Journal op <outcome> kind=<kind> ns=<namespace> dev=<8 hex> age=<ms>`
///
/// The namespace is the entity id up to its first `:` and only when it is a
/// short lowercase token (`moved-down`, `org`); the rest of the id is never
/// written. `dev` is the first 8 hex characters of sha256(device id), never
/// the id itself. Room, event and user ids, payloads and tokens never appear.
/// Outcomes caused by other parties' events (untrusted, undecryptable,
/// unknown_kind, bad_schema) are rate limited per (outcome, dev): at most one
/// line per [window]; the next line carries `suppressed=<n>`.
class JournalOpLog {
  JournalOpLog({WorkerLog? log, DateTime Function()? clock})
    : _log = log ?? _stderrLog,
      _clock = clock ?? DateTime.now;

  static const window = Duration(minutes: 1);
  static const maxKeys = 256;
  static const rateLimited = {
    'untrusted',
    'undecryptable',
    'unknown_kind',
    'bad_schema',
  };

  final WorkerLog _log;
  final DateTime Function() _clock;
  final _lastAt = <String, DateTime>{};
  final _suppressed = <String, int>{};

  static final _kindPattern = RegExp(r'^[a-z][a-zA-Z0-9._-]{0,63}$');
  static final _nsPattern = RegExp(r'^[a-z][a-z0-9-]{0,31}$');
  static final _codePattern = RegExp(r'^[a-z][a-z0-9_]{0,47}$');

  /// The `<code>` of `rejected:<code>` / `parked:<code>`, or `other`.
  static String code(String? value) =>
      value != null && _codePattern.hasMatch(value) ? value : 'other';

  static String kindOf(Object? kind) =>
      kind is String && _kindPattern.hasMatch(kind) ? kind : '-';

  static String namespaceOf(Object? entityId) {
    if (entityId is! String) return '-';
    final at = entityId.indexOf(':');
    final ns = at < 0 ? entityId : entityId.substring(0, at);
    return _nsPattern.hasMatch(ns) ? ns : '-';
  }

  static String deviceOf(String? deviceId) =>
      deviceId == null || deviceId.isEmpty
      ? '-'
      : sha256.convert(utf8.encode(deviceId)).toString().substring(0, 8);

  /// Writes (or rate limits) the line for one operation.
  void op(
    String outcome, {
    Object? kind,
    Object? entityId,
    String? deviceId,
    DateTime? createdAt,
  }) {
    final now = _clock();
    final dev = deviceOf(deviceId);
    var suffix = '';
    if (rateLimited.contains(outcome)) {
      final key = '$outcome|$dev';
      final last = _lastAt[key];
      if (last != null && now.difference(last) < window) {
        _suppressed[key] = (_suppressed[key] ?? 0) + 1;
        return;
      }
      if (_lastAt.length >= maxKeys && !_lastAt.containsKey(key)) {
        final oldest = _lastAt.keys.first;
        _lastAt.remove(oldest);
        _suppressed.remove(oldest);
      }
      _lastAt.remove(key);
      _lastAt[key] = now;
      final skipped = _suppressed.remove(key);
      if (skipped != null && skipped > 0) suffix = ' suppressed=$skipped';
    }
    final age = createdAt == null
        ? '-'
        : '${now.difference(createdAt).inMilliseconds}';
    _log(
      'Journal op $outcome kind=${kindOf(kind)} ns=${namespaceOf(entityId)} '
      'dev=$dev age=$age$suffix',
    );
  }
}
