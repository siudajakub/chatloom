// SPDX-License-Identifier: AGPL-3.0-or-later
import 'package:chatloom/personal/diagnostics/diagnostics_uploader.dart';
import 'package:chatloom/personal/diagnostics_log.dart';
import 'package:chatloom/personal/ui/notion_settings_body.dart';
import 'package:chatloom/ui/notion/notion.dart';
import 'package:material_ui/material_ui.dart';

/// Settings → Advanced → Performance → Diagnostics: the switch, what is kept
/// and when it was last sent, Send now and Clear.
class DiagnosticsSection extends StatefulWidget {
  const DiagnosticsSection({super.key, this.load, this.now});

  /// Tests: the overview to show instead of [DiagnosticsLog.overview].
  final Future<DiagnosticsOverview> Function()? load;
  final DateTime Function()? now;

  @override
  State<DiagnosticsSection> createState() => _DiagnosticsSectionState();
}

class _DiagnosticsSectionState extends State<DiagnosticsSection> {
  DiagnosticsOverview? _overview;
  bool _sending = false;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    DiagnosticsOverview overview;
    try {
      overview = await (widget.load ?? DiagnosticsLog.overview)();
    } catch (_) {
      overview = const DiagnosticsOverview();
    }
    if (mounted) setState(() => _overview = overview);
  }

  Future<void> _send() async {
    setState(() => _sending = true);
    await DiagnosticsLog.sendNow();
    if (!mounted) return;
    setState(() => _sending = false);
    await _reload();
  }

  Future<void> _clear() async {
    await DiagnosticsLog.clear();
    await _reload();
  }

  Future<void> _toggle(bool on) async {
    await DiagnosticsLog.setEnabled(on);
    await _reload();
  }

  @override
  Widget build(BuildContext context) {
    final overview = _overview;
    final available = overview?.available ?? false;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const NotionSettingsSection('Diagnostics'),
        NotionSettingsToggle(
          title: 'Send diagnostics to your server',
          subtitle: available
              ? 'Timings only, no messages or IDs. Kept 30 days on your '
                    'server.'
              : 'This build has no server to send them to.',
          value: overview?.enabled ?? false,
          onChanged: overview == null || !available ? null : _toggle,
        ),
        if (overview != null) ...[
          NotionListRow(
            title: overview.records == 1
                ? '1 record on this device'
                : '${overview.records} records on this device',
            subtitle: describeDiagnosticsUpload(
              overview.upload,
              (widget.now ?? DateTime.now)(),
            ),
          ),
          if (overview.enabled && available) ...[
            NotionButton(
              label: 'Send now',
              busy: _sending,
              onPressed: _sending ? null : _send,
            ),
            const SizedBox(height: NotionSpace.xs),
          ],
          NotionButton(label: 'Clear diagnostics', onPressed: _clear),
        ],
      ],
    );
  }
}

/// "Last sent 3 min ago", "Not sent yet" or why the last attempt failed.
String describeDiagnosticsUpload(DiagnosticsUploadStatus status, DateTime now) {
  final sent = status.sentAt == null
      ? 'Not sent yet'
      : 'Last sent ${_ago(status.sentAt!, now)}';
  final retry = status.retryAt;
  final failure = switch (status.result) {
    null || DiagnosticsUploadResult.sent => null,
    DiagnosticsUploadResult.busy =>
      retry == null
          ? 'Your server was busy'
          : 'Your server is busy, trying again after ${_clock(retry)}',
    DiagnosticsUploadResult.network => 'Your server could not be reached',
    DiagnosticsUploadResult.rejected =>
      'Your server refused the last batch'
          '${status.status == null ? '' : ' (error ${status.status})'}',
    DiagnosticsUploadResult.noAccount => 'Waiting for a signed-in account',
    DiagnosticsUploadResult.noProof =>
      'Your homeserver did not confirm the account',
  };
  return failure == null ? sent : '$sent · $failure';
}

String _ago(DateTime at, DateTime now) {
  final elapsed = now.difference(at);
  if (elapsed < const Duration(minutes: 1)) return 'just now';
  if (elapsed < const Duration(hours: 1)) {
    return '${elapsed.inMinutes} min ago';
  }
  if (elapsed < const Duration(days: 1)) return '${elapsed.inHours} h ago';
  final days = elapsed.inDays;
  return days == 1 ? 'yesterday' : '$days days ago';
}

String _clock(DateTime at) =>
    '${at.hour.toString().padLeft(2, '0')}:'
    '${at.minute.toString().padLeft(2, '0')}';
