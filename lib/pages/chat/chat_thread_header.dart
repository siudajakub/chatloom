// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:chatloom/l10n/l10n.dart';
import 'package:chatloom/ui/notion/notion.dart';
import 'package:material_ui/material_ui.dart';

class ChatThreadHeader extends StatelessWidget {
  const ChatThreadHeader({super.key, required this.chatName});

  final String chatName;

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(
        L10n.of(context).threadTitle,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: NotionType.callout.copyWith(
          color: context.notion.colors.text,
          fontWeight: FontWeight.w600,
        ),
      ),
      Text(
        chatName,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: context.notion.typography.footnoteMuted,
      ),
    ],
  );
}
