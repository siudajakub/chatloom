// SPDX-License-Identifier: AGPL-3.0-or-later
import 'package:chatloom/personal/inbox_health.dart';
import 'package:chatloom/personal/personal_client.dart';
import 'package:chatloom/personal/worker_readiness.dart';
import 'package:chatloom/ui/notion/notion.dart';
import 'package:material_ui/material_ui.dart';

/// What to do about a problem the background service reports, in order.
/// General on purpose: no addresses or names of a particular server.
List<String> outageSteps(String code) => switch (code) {
  WorkerIssueCodes.bridgeServerSignedOut => const [
    'Log in to the computer that runs your bridges.',
    'Sign the bridge server in to your account again.',
    'Confirm it with your recovery key.',
    'Restart the bridge server and the background worker.',
    'This notice goes away within a few minutes. Voice messages that came '
        'meanwhile may stay without a transcript.',
  ],
  WorkerIssueCodes.bridgeServerUnreachable => const [
    'Check that the computer with your bridges is on and online.',
    'Restart the bridge server there.',
  ],
  WorkerIssueCodes.matrixSyncStalled => const [
    'Wait a few minutes: it retries on its own.',
    'If nothing changes, restart the background worker.',
  ],
  WorkerIssueCodes.transcriptsStuck => const [
    'Check that the bridge server is running and signed in.',
    'Restart the background worker.',
  ],
  WorkerIssueCodes.aiKeyRejected => const [
    'Create a new key at your AI provider.',
    'Put it in the worker’s settings and restart the worker.',
  ],
  WorkerIssueCodes.aiCreditEmpty => const [
    'Add credit to your account at the AI provider.',
    'This notice goes away after the next request that works.',
  ],
  WorkerIssueCodes.remindersStuck => const [
    'Check that the push server is running.',
    'Restart the background worker.',
  ],
  _ => const [],
};

/// Settings › Private sync: the problems the background service reports now,
/// each with short steps. Empty while all is well.
class OutageHelp extends StatelessWidget {
  final PersonalClient personal;
  final DateTime Function() clock;

  const OutageHelp({
    super.key,
    required this.personal,
    this.clock = DateTime.now,
  });

  @override
  Widget build(BuildContext context) {
    final heartbeat = personal.workerReadiness;
    final codes = heartbeat != null && heartbeat.freshAt(clock())
        ? [
            for (final code in heartbeat.issues)
              if (outageSteps(code).isNotEmpty) code,
          ]
        : const <String>[];
    return NotionSizeReveal(
      visible: codes.isNotEmpty,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final code in codes)
            Padding(
              key: ValueKey('outage-$code'),
              padding: const EdgeInsets.symmetric(vertical: NotionSpace.xs),
              child: NotionCallout(
                icon: Icons.dns_outlined,
                tone: NotionCalloutTone.warning,
                title: reportedIssue(code)!.title,
                message: [
                  for (final (i, step) in outageSteps(code).indexed)
                    '${i + 1}. $step',
                ].join('\n'),
              ),
            ),
        ],
      ),
    );
  }
}
