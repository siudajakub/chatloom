// SPDX-License-Identifier: AGPL-3.0-or-later
import 'package:chatloom/l10n/l10n.dart';
import 'package:chatloom/pages/chat/conversation_message_gestures.dart';
import 'package:chatloom/pages/chat/events/link_preview.dart';
import 'package:chatloom/pages/image_viewer/image_viewer.dart';
import 'package:chatloom/personal/story_reply.dart';
import 'package:chatloom/personal/view_once_openings.dart';
import 'package:chatloom/ui/notion/notion.dart';
import 'package:chatloom/utils/url_launcher.dart';
import 'package:chatloom/widgets/mxc_image.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';

/// The caption and story thumbnail above an Instagram story reply (see
/// `lib/personal/story_reply.dart`): the [card] event's photo or video
/// thumbnail, else a story image the reply itself carries as a link
/// preview, else the "Story unavailable" tile. A tap opens the photo in
/// the viewer, or the story on Instagram.
class StoryReplyHeader extends StatelessWidget {
  const StoryReplyHeader({
    super.key,
    required this.lead,
    required this.reply,
    required this.outgoing,
    required this.captionColor,
    this.card,
    this.captionBackdrop,
    this.timeline,
  });

  final Event lead;
  final StoryReply reply;
  final Event? card;
  final bool outgoing;
  final Color captionColor;
  final Color? captionBackdrop;
  final Timeline? timeline;

  static const double _width = NotionStory.thumbnailWidth;
  static const double _height = _width * NotionStory.thumbnailAspect;

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final card = this.card;
    final cardMedia =
        card != null &&
        storyCardHasMedia(card) &&
        !ViewOnceOpenings.isSealed(card);
    Widget? image;
    var link = card == null ? null : storyCardLink(card);
    if (cardMedia) {
      image = MxcImage(
        event: card,
        cacheKey: 'story:${card.eventId}',
        cacheName: card.room.id,
        isThumbnail: true,
        fit: BoxFit.cover,
        width: _width,
        height: _height,
        usePlaceholderOnError: true,
        placeholder: (_) => const SizedBox.shrink(),
      );
    } else {
      final storyUrl = StoryReply.linkPreviewStory(lead.content);
      if (storyUrl != null) {
        link ??= storyUrl;
        final preview = BridgedLinkPreview.fromContent(
          lead.content,
        ).where((p) => p.url == storyUrl.toString()).firstOrNull;
        final uri = preview?.image;
        if (uri != null) {
          image = MxcImage(
            uri: uri,
            encryption: preview!.imageEncryption,
            client: lead.room.client,
            cacheKey: 'story:$uri',
            cacheName: lead.room.id,
            isThumbnail: true,
            fit: BoxFit.cover,
            width: _width,
            height: _height,
            usePlaceholderOnError: true,
            placeholder: (_) => const SizedBox.shrink(),
          );
        }
      }
    }
    VoidCallback? onTap;
    if (cardMedia) {
      onTap = () => showImageViewer(
        context,
        card,
        timeline: timeline,
        mediaEvents: [card],
      );
    } else if (link case final url?) {
      onTap = () => UrlLauncher(context, url.toString()).launchUrl();
    }
    return ConversationMessageChromeTap(
      child: NotionStoryReplyPreview(
        caption: reply.snippet ?? l10n.storyReplyCaption,
        captionColor: captionColor,
        captionBackdrop: captionBackdrop,
        outgoing: outgoing,
        image: image,
        unavailableLabel: l10n.storyUnavailable,
        onTap: onTap,
        semanticLabel: onTap == null ? null : l10n.openStory,
      ),
    );
  }
}
