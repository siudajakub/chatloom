// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:chatloom/l10n/l10n.dart';
import 'package:chatloom/pages/chat/chat_thread_data.dart';
import 'package:chatloom/personal/media/avatar_resolver.dart';
import 'package:chatloom/ui/notion/notion.dart';
import 'package:chatloom/utils/date_time_extension.dart';
import 'package:chatloom/widgets/avatar.dart';
import 'package:material_ui/material_ui.dart';

class ChatThreadCard extends StatelessWidget {
  const ChatThreadCard({super.key, required this.data, required this.onOpen});

  final ChatThreadData data;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final notion = context.notion;
    final count = l10n.threadReplies(data.count);
    final unread = data.unreadCount > 0
        ? l10n.threadNew(data.unreadCount)
        : null;
    final time = data.lastReplyAt;
    final last = time == null
        ? null
        : l10n.threadLastReply(time.localizedTimeShort(context));
    return Semantics(
      button: true,
      label: [count, ?unread, ?last].join(', '),
      onTap: onOpen,
      excludeSemantics: true,
      child: Padding(
        padding: const EdgeInsets.only(top: NotionSpace.xs),
        child: NotionPressable(
          scale: NotionMotion.pressRow,
          child: Material(
            color: notion.colors.surface,
            shape: RoundedRectangleBorder(
              borderRadius: NotionRadius.mdAll,
              side: BorderSide(color: notion.colors.border),
            ),
            child: InkWell(
              borderRadius: NotionRadius.mdAll,
              onTap: onOpen,
              hoverColor: notion.colors.selected,
              highlightColor: notion.colors.selected,
              child: ConstrainedBox(
                constraints: const BoxConstraints(
                  minHeight: NotionSize.touchTarget,
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: NotionSpace.sm,
                    vertical: NotionSpace.xs,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Flexible(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Wrap(
                              crossAxisAlignment: WrapCrossAlignment.center,
                              spacing: NotionSpace.xs,
                              runSpacing: NotionSpace.xxs,
                              children: [
                                if (data.repliers.isNotEmpty)
                                  _ThreadAvatars(data: data),
                                Text(
                                  count,
                                  style: NotionType.callout.copyWith(
                                    color: notion.colors.accent,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                if (unread != null)
                                  DecoratedBox(
                                    decoration: BoxDecoration(
                                      color: notion.palette.accentFill,
                                      borderRadius: NotionRadius.pillAll,
                                    ),
                                    child: Padding(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: NotionSpace.xs,
                                        vertical: NotionSpace.xxs,
                                      ),
                                      child: Text(
                                        unread,
                                        style: NotionType.caption.copyWith(
                                          color: notion.palette.onAccentFill,
                                        ),
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                            if (last != null)
                              Text(
                                last,
                                style: notion.typography.footnoteMuted,
                              ),
                          ],
                        ),
                      ),
                      const SizedBox(width: NotionSpace.xs),
                      Icon(
                        Icons.chevron_right,
                        size: NotionSize.iconSm,
                        color: notion.colors.textSecondary,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _ThreadAvatars extends StatelessWidget {
  const _ThreadAvatars({required this.data});

  final ChatThreadData data;

  @override
  Widget build(BuildContext context) {
    const size = NotionSize.avatarSm;
    const stride = size - NotionSpace.xs;
    return SizedBox(
      width: size + stride * (data.repliers.length - 1),
      height: size,
      child: Stack(
        children: [
          for (var index = data.repliers.length - 1; index >= 0; index--)
            PositionedDirectional(
              start: stride * index,
              child: Builder(
                builder: (context) {
                  final reply = data.repliers[index];
                  final sender = reply.senderFromMemoryOrFallback;
                  return Avatar(
                    client: reply.room.client,
                    mxContent: userAvatarUri(sender),
                    name: sender.calcDisplayname(),
                    size: size,
                  );
                },
              ),
            ),
        ],
      ),
    );
  }
}
