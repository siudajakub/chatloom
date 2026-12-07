// SPDX-License-Identifier: AGPL-3.0-or-later
import 'package:chatloom/personal/diagnostics/diagnostics_record.dart';
import 'package:chatloom/personal/diagnostics_log.dart';

/// [PersonalReplica.onOpEvent] → `op.<event>` / `meta.remote` records. Only
/// the operation kind and the entity's namespace (the label before its
/// first `:`) are kept; the rest of the entity ID never leaves this
/// function.
void recordOpDiagnostics(
  String event,
  String opKind,
  String entityId, {
  int? ageMs,
  String? code,
}) {
  final ns = diagnosticsNamespace(entityId);
  if (event == 'remote') {
    DiagnosticsLog.add('meta.remote', {'ns': ns});
    return;
  }
  DiagnosticsLog.add('op.$event', {
    'op': diagnosticsCode(opKind) ?? 'other',
    'ns': ns,
    'ms': ageMs,
    'code': code == null ? null : diagnosticsCode(code) ?? 'other',
  });
}
