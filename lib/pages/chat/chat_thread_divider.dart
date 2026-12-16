// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:chatloom/l10n/l10n.dart';
import 'package:chatloom/ui/notion/notion.dart';
import 'package:material_ui/material_ui.dart';

class ChatThreadDivider extends StatelessWidget {
  const ChatThreadDivider.replies(this.count, {super.key});
  const ChatThreadDivider.unread({super.key}) : count = null;

  final int? count;

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final colors = context.notion.colors;
    final count = this.count;
    final color = count == null ? colors.accent : colors.border;
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: NotionSpace.md,
        vertical: NotionSpace.sm,
      ),
      child: Row(
        children: [
          Text(
            count == null
                ? l10n.threadUnreadDivider
                : l10n.threadReplies(count),
            style: NotionType.footnote.copyWith(
              color: count == null ? colors.accent : colors.textSecondary,
            ),
          ),
          const SizedBox(width: NotionSpace.sm),
          Expanded(child: Divider(color: color)),
        ],
      ),
    );
  }
}
