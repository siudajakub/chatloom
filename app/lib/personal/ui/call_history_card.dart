// SPDX-License-Identifier: AGPL-3.0-or-later
import 'package:chatloom/personal/bridge_notices.dart';
import 'package:chatloom/personal/call_summary.dart';
import 'package:chatloom/ui/notion/notion.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';

/// A record of a call in its chronological place in the conversation: a
/// compact centred [NotionCallRow] in [callSummary]'s words. [event] (the
/// call's message) gives the direction when the bridge reported none.
class CallHistoryCard extends StatelessWidget {
  const CallHistoryCard({
    super.key,
    required this.call,
    required this.time,
    this.source,
    this.event,
  });

  final BridgeCallNotice call;
  final String time;
  final String? source;
  final Event? event;

  @override
  Widget build(BuildContext context) {
    final summary = callSummary(call, event: event);
    return NotionCallRow(
      title: summary.title,
      detail: summary.detail,
      time: time,
      source: source,
      video: summary.video,
      missed: summary.missed,
      direction: switch (summary.direction) {
        BridgeCallDirection.incoming => NotionCallDirection.incoming,
        BridgeCallDirection.outgoing => NotionCallDirection.outgoing,
        null => null,
      },
    );
  }
}
