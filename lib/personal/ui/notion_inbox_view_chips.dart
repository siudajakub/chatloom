// SPDX-License-Identifier: AGPL-3.0-or-later
import 'package:chatloom/personal/ui/notion_network_filter.dart';
import 'package:chatloom/ui/notion/notion.dart';
import 'package:material_ui/material_ui.dart';
import 'package:personal_core/personal_core.dart';

/// The one-tap views above the inbox list (UX-16): the main list, Aside and
/// message requests. Unread and Groups were dropped on J's request
/// (2026-11-24); networks are chosen from the dock.
const notionInboxChipViews = [
  InboxFilter.inbox,
  InboxFilter.aside,
  InboxFilter.requests,
];

String notionInboxChipLabel(InboxFilter view) =>
    view == InboxFilter.inbox ? 'Main' : inboxViewLabel(view);

/// A row of in-content pills (opaque, never glass: they scroll with the
/// list). They select the same view as the dock's "Show chats" menu, through
/// [onViewSelected]; the page keeps no view state of its own. A view chosen
/// elsewhere (Ignored, Archive, …) shows as one more selected chip so the
/// list stays labelled. The counts roll when they change; a badge that
/// appears after the first frame pops in (the first screen stays calm).
class NotionInboxViewChips extends StatefulWidget {
  const NotionInboxViewChips({
    super.key,
    required this.selected,
    required this.onViewSelected,
    this.onReselected,
    this.unreadCount = 0,
    this.requestCount = 0,
  });

  final InboxFilter selected;
  final ValueChanged<InboxFilter>? onViewSelected;

  /// A tap on the chip that is already selected (the list goes to its top).
  final VoidCallback? onReselected;

  /// Unread chats of the current network selection; shown on "Unread".
  final int unreadCount;

  /// Message requests waiting for an answer (Instagram, Messenger): the
  /// "Requests" chip is always shown and carries this count while it is
  /// above zero.
  final int requestCount;

  @override
  State<NotionInboxViewChips> createState() => _NotionInboxViewChipsState();
}

class _NotionInboxViewChipsState extends State<NotionInboxViewChips> {
  /// False during the first frame: badges present from the start appear as
  /// they are, later ones pop in.
  bool _settled = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _settled = true);
  }

  @override
  Widget build(BuildContext context) {
    final selected = widget.selected;
    final onViewSelected = widget.onViewSelected;
    final unreadCount = widget.unreadCount;
    final requestCount = widget.requestCount;
    final palette = context.notion.palette;
    const chips = notionInboxChipViews;
    final views = [...chips, if (!chips.contains(selected)) selected];
    return Semantics(
      container: true,
      label: 'Views',
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            for (final (index, view) in views.indexed) ...[
              if (index > 0) const SizedBox(width: NotionSpace.xs),
              NotionGlassPill(
                key: ValueKey('notion_inbox_chip_${view.name}'),
                label: notionInboxChipLabel(view),
                selected: view == selected,
                trailing: view == InboxFilter.requests && requestCount > 0
                    ? Semantics(
                        label: '$requestCount waiting',
                        child: ExcludeSemantics(
                          child: NotionAnimatedCount(
                            count: requestCount,
                            style: context.notion.typography.captionMuted,
                          ),
                        ),
                      )
                    : view == InboxFilter.unread && unreadCount > 0
                    ? NotionPop(
                        trigger: unreadCount,
                        playOnMount: _settled,
                        child: Container(
                          constraints: const BoxConstraints(
                            minWidth: 20,
                            minHeight: 20,
                          ),
                          padding: const EdgeInsets.symmetric(
                            horizontal: NotionSpace.xxs,
                          ),
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                            color: palette.accentFill,
                            borderRadius: NotionRadius.pillAll,
                          ),
                          child: Semantics(
                            label: '$unreadCount unread',
                            child: ExcludeSemantics(
                              child: NotionAnimatedCount(
                                count: unreadCount,
                                format: (n) => n > 99 ? '99+' : '$n',
                                style: NotionType.caption.copyWith(
                                  color: palette.onAccentFill,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ),
                        ),
                      )
                    : null,
                onPressed: onViewSelected == null
                    ? null
                    : () {
                        if (view != selected) {
                          onViewSelected(view);
                        } else {
                          widget.onReselected?.call();
                        }
                      },
              ),
            ],
          ],
        ),
      ),
    );
  }
}
