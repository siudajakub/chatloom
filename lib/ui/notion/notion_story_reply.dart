// SPDX-License-Identifier: AGPL-3.0-or-later
import 'package:material_ui/material_ui.dart';

import 'notion_pressable.dart';
import 'notion_tokens.dart';

/// Geometry of a story reply's preview.
abstract final class NotionStory {
  /// Width of the story thumbnail; stories are 9:16.
  static const double thumbnailWidth = 96;
  static const double thumbnailAspect = 16 / 9;

  /// Space between the thumbnail and the reply bubble below it.
  static const double bubbleGap = NotionSpace.xxs;

  /// How far a reply bubble covers the top slot (the same as a quote).
  static const double bubbleOverlap = NotionBubble.quoteOverlap;
}

/// The top of an Instagram story reply, Instagram/Messenger style: a small
/// caption ("Replied to your story") with a story glyph, then the story's
/// 9:16 thumbnail on the sender's side, above the reply bubble.
///
/// Pass it as `ConversationBubble(quote:)`: its bottom padding leaves the
/// bubble's overlap free, so the thumbnail is never covered. Without an
/// [image] (the story's media has expired or is not loaded) an opaque
/// `surface` tile with a hairline says [unavailableLabel]. Data and callbacks
/// only; it scrolls with the timeline, so it is opaque, never glass.
class NotionStoryReplyPreview extends StatelessWidget {
  const NotionStoryReplyPreview({
    super.key,
    required this.caption,
    required this.captionColor,
    required this.outgoing,
    this.image,
    this.unavailableLabel = 'Story unavailable',
    this.captionBackdrop,
    this.onTap,
    this.onLongPress,
    this.semanticLabel,
  });

  /// Instagram's words, e.g. "Replied to your story".
  final String caption;
  final Color captionColor;

  /// The page colour behind the caption over a wallpaper (a chip), or null.
  final Color? captionBackdrop;
  final bool outgoing;

  /// The story's thumbnail, laid out to fill the tile (cover).
  final Widget? image;
  final String unavailableLabel;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  /// What a screen reader says the tile does, e.g. "Open story".
  final String? semanticLabel;

  @override
  Widget build(BuildContext context) {
    final colors = context.notion.colors;
    final backdrop = captionBackdrop;
    Widget label = Row(
      mainAxisSize: MainAxisSize.min,
      spacing: NotionSpace.xxs,
      children: [
        Icon(
          Icons.amp_stories_outlined,
          size: NotionType.caption.fontSize,
          color: captionColor,
        ),
        Flexible(
          child: Text(
            caption,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: NotionType.caption.copyWith(color: captionColor),
          ),
        ),
      ],
    );
    if (backdrop != null) {
      label = DecoratedBox(
        decoration: BoxDecoration(
          color: backdrop.withValues(alpha: NotionBubble.metaChipOpacity),
          borderRadius: NotionRadius.pillAll,
        ),
        child: Padding(padding: NotionBubble.metaChipPadding, child: label),
      );
    }
    final image = this.image;
    const width = NotionStory.thumbnailWidth;
    const height = width * NotionStory.thumbnailAspect;
    final tile = ClipRRect(
      borderRadius: NotionRadius.mdAll,
      child: DecoratedBox(
        position: DecorationPosition.foreground,
        decoration: BoxDecoration(
          borderRadius: NotionRadius.mdAll,
          border: Border.all(color: colors.border, width: .5),
        ),
        child: SizedBox(
          width: width,
          height: height,
          child: image != null
              ? ColoredBox(color: colors.selected, child: image)
              : ColoredBox(
                  color: colors.surface,
                  child: Padding(
                    padding: const EdgeInsets.all(NotionSpace.xs),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      spacing: NotionSpace.xs,
                      children: [
                        Icon(
                          Icons.amp_stories_outlined,
                          size: NotionSize.iconLg,
                          color: colors.textTertiary,
                        ),
                        Text(
                          unavailableLabel,
                          textAlign: TextAlign.center,
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                          style: context.notion.typography.captionMuted,
                        ),
                      ],
                    ),
                  ),
                ),
        ),
      ),
    );
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: outgoing
          ? CrossAxisAlignment.end
          : CrossAxisAlignment.start,
      children: [
        Padding(padding: NotionBubble.captionPadding, child: label),
        Padding(
          padding: const EdgeInsets.only(
            bottom: NotionStory.bubbleOverlap + NotionStory.bubbleGap,
          ),
          child: Semantics(
            button: onTap != null,
            label: image == null ? unavailableLabel : null,
            hint: semanticLabel,
            child: NotionTapTarget(
              behavior: HitTestBehavior.opaque,
              onTap: onTap,
              onLongPress: onLongPress,
              child: tile,
            ),
          ),
        ),
      ],
    );
  }
}
