// SPDX-License-Identifier: AGPL-3.0-or-later

/// Record validation of the diagnostics log (docs/diagnostics-upload.md).
///
/// A record holds only code-defined labels, numbers, bools and short enum
/// strings. Anything else (a Matrix ID, a long string, a nested value) makes
/// the whole record invalid: it is dropped and counted, never repaired.
library;

final _kind = RegExp(r'^[a-z][a-z0-9_.]{0,47}$');
final _key = RegExp(r'^[a-z][a-z0-9_]{0,23}$');
final _text = RegExp(r'^[A-Za-z0-9_.:+-]{0,48}$');
final _namespace = RegExp(r'^[a-z][a-z0-9-]{0,31}$');

/// Values a record may carry.
const maxDiagnosticsValues = 16;

/// Largest int a record may hold (2^53).
const maxDiagnosticsInt = 9007199254740992;

/// The record `{"t": at, "k": kind, "v": values}`, or null when it breaks
/// the contract. Null values are left out (an optional measurement that was
/// not taken), so callers can pass `'ms': maybeNull` directly.
Map<String, Object>? diagnosticsRecord(
  String kind,
  Map<String, Object?> values,
  DateTime at,
) {
  if (!_kind.hasMatch(kind)) return null;
  final checked = <String, Object>{};
  for (final entry in values.entries) {
    final value = entry.value;
    if (value == null) continue;
    if (!_key.hasMatch(entry.key) || !diagnosticsValueAllowed(value)) {
      return null;
    }
    checked[entry.key] = value;
  }
  if (checked.length > maxDiagnosticsValues) return null;
  return {
    't': at.millisecondsSinceEpoch,
    'k': kind,
    if (checked.isNotEmpty) 'v': checked,
  };
}

/// Whether [value] is an int in range, a bool or a short enum-like string.
bool diagnosticsValueAllowed(Object value) => switch (value) {
  final int v => v >= -maxDiagnosticsInt && v <= maxDiagnosticsInt,
  bool() => true,
  final String v => _text.hasMatch(v),
  _ => false,
};

/// Re-checks a decoded line (upload path): the same rules as on write.
Map<String, Object>? diagnosticsRecordFromJson(Object? json) {
  if (json is! Map) return null;
  final t = json['t'];
  final k = json['k'];
  final v = json['v'];
  if (t is! int || k is! String) return null;
  if (json.keys.any((key) => key != 't' && key != 'k' && key != 'v')) {
    return null;
  }
  if (v != null && v is! Map) return null;
  final values = <String, Object?>{};
  if (v is Map) {
    for (final entry in v.entries) {
      if (entry.key is! String || entry.value == null) return null;
      values[entry.key as String] = entry.value;
    }
  }
  final record = diagnosticsRecord(
    k,
    values,
    DateTime.fromMillisecondsSinceEpoch(t),
  );
  if (record == null || ((record['v'] as Map?)?.length ?? 0) != values.length) {
    return null;
  }
  return record;
}

/// Entity namespace for op records: the part before the first `:` when it
/// is a short lowercase label (`moved-down`, `org`, `draft`), otherwise `-`.
/// The rest of the entity (room, event or user IDs) is never recorded.
String diagnosticsNamespace(String entity) {
  final colon = entity.indexOf(':');
  final head = colon < 0 ? entity : entity.substring(0, colon);
  return _namespace.hasMatch(head) ? head : '-';
}

/// [value] as a record string, or null when it is not one (an unknown code
/// is better lost than sent).
String? diagnosticsCode(Object? value) {
  if (value is! String) return null;
  return _text.hasMatch(value) ? value : null;
}
