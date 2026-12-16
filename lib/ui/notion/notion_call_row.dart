// SPDX-License-Identifier: AGPL-3.0-or-later
import 'package:material_ui/material_ui.dart';

import 'notion_tokens.dart';

/// Who placed a call, from the user's point of view.
enum NotionCallDirection { incoming, outgoing }

/// A call in its chronological place in a conversation: a compact centred
/// pill like the day chip and service lines (Signal's call entries), never
/// a bubble that reads as if somebody wrote it. A voice or video glyph on a
/// disc, the call's title ("Missed voice call") and one muted line: a
/// direction arrow (Telegram's ↙ incoming / ↗ outgoing), the detail
/// ("3 min", "No answer"), the source of a merged chat and the time.
///
/// A missed call takes `danger` on its glyph, disc and arrow only; the title
/// stays in the text colour (red text on `surface` misses 4.5:1). Opaque,
/// so it can scroll. Data only: the words come from the caller.
class NotionCallRow extends StatelessWidget {
  const NotionCallRow({
    super.key,
    required this.title,
    required this.time,
    this.video = false,
    this.direction,
    this.detail,
    this.source,
    this.missed = false,
  });

  /// "Missed voice call", "Outgoing video call", "Call".
  final String title;

  /// Local time of the call ("14:32").
  final String time;
  final bool video;
  final NotionCallDirection? direction;

  /// Duration or result ("3 min", "No answer", "In progress").
  final String? detail;

  /// The network of a merged chat's entry ("WhatsApp").
  final String? source;

  /// Missed, declined or failed: the glyphs take the danger colour.
  final bool missed;

  /// Diameter of the glyph disc.
  static const double disc = NotionSize.iconSm + 2 * NotionSpace.xs;

  /// The muted line, as read by screen readers too.
  String get _meta => [?detail, ?source, time].join(' · ');

  @override
  Widget build(BuildContext context) {
    final notion = context.notion;
    final colors = notion.colors;
    final accent = missed ? colors.danger : colors.text;
    final meta = notion.typography.captionMuted;
    final arrow = switch (direction) {
      NotionCallDirection.incoming => Icons.call_received_rounded,
      NotionCallDirection.outgoing => Icons.call_made_rounded,
      null => null,
    };
    return Semantics(
      container: true,
      label: '$title, $_meta',
      excludeSemantics: true,
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: NotionSpace.xl,
          vertical: NotionSpace.xxs,
        ),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(
              maxWidth: NotionSize.dialogMaxWidth,
            ),
            child: DecoratedBox(
              key: const ValueKey('notion-call-row'),
              decoration: BoxDecoration(
                color: colors.surface,
                borderRadius: NotionRadius.lgAll,
                border: Border.all(
                  color: colors.border,
                  width: NotionSize.border / 2,
                ),
              ),
              child: Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(
                  NotionSpace.xs,
                  NotionSpace.xs,
                  NotionSpace.md,
                  NotionSpace.xs,
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox.square(
                      dimension: disc,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: missed
                              ? colors.danger.withValues(alpha: .16)
                              : colors.selected,
                        ),
                        child: Icon(
                          video ? Icons.videocam_rounded : Icons.call_rounded,
                          size: NotionSize.iconSm,
                          color: accent,
                        ),
                      ),
                    ),
                    const SizedBox(width: NotionSpace.sm),
                    Flexible(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            title,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: notion.typography.callout.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          Text.rich(
                            TextSpan(
                              children: [
                                if (arrow != null) ...[
                                  WidgetSpan(
                                    alignment: PlaceholderAlignment.middle,
                                    child: Icon(
                                      arrow,
                                      size: meta.fontSize,
                                      color: missed
                                          ? colors.danger
                                          : colors.textSecondary,
                                    ),
                                  ),
                                  const TextSpan(text: ' '),
                                ],
                                TextSpan(text: _meta),
                              ],
                            ),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: meta,
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
