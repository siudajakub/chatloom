// SPDX-License-Identifier: AGPL-3.0-or-later

/// Instagram story replies as one message.
///
/// The Meta bridge (mautrix-meta `msgconv/from-meta.go`) turns one Instagram
/// message that answers a story into two Matrix events, sent one after the
/// other by the same ghost with the same timestamp:
///
/// 1. the story card: the story's photo/video with its link caption and a
///    top-level `external_url`, or a notice/text stand-in once the story's
///    media has expired;
/// 2. the reply text, whose body is the relation snippet ("Replied to your
///    story"), a blank line and the text, with `com.beeper.relation_snippet`,
///    `com.beeper.raw_reply_text` (or `com.beeper.raw_reaction`) and
///    `com.beeper.relation_preview_type` (`story_reply`, `story_reaction`,
///    `story`).
///
/// ChatLoom draws the pair as one bubble: the text (the lead) shows the
/// snippet as its caption and the story card as a thumbnail above it; the
/// card's own row draws nothing. It counts once in the conversation's
/// unread divider, previews as "Replied to your story: text" and replaces
/// the card's notification line.
///
/// Safety: only the lead's text is ever shown in place of the card, never
/// the reverse. A lead without its card (not loaded yet, a page boundary,
/// expired) still shows its caption and text; a card without a lead (a story
/// shared on its own) stays an ordinary message. Pairing needs the same
/// room, sender and timestamp (or a few seconds and an Instagram story
/// link), so another message of the same person is never hidden.
library;

import 'package:matrix/matrix.dart';
import 'package:personal_core/personal_core.dart' show isMetaShare;

/// Kinds of story relation the Meta bridge marks.
const storyRelationKinds = {'story_reply', 'story_reaction', 'story'};

const _previewTypeKey = 'com.beeper.relation_preview_type';
const _snippetKey = 'com.beeper.relation_snippet';
const _replyTextKey = 'com.beeper.raw_reply_text';
const _reactionKey = 'com.beeper.raw_reaction';
const _linkPreviewsKey = 'com.beeper.linkpreviews';

/// The reply half of a story reply, read from its own content.
class StoryReply {
  const StoryReply._({
    required this.kind,
    required this.snippet,
    required this.text,
    required this.formattedText,
  });

  /// `story_reply`, `story_reaction` or `story`.
  final String kind;

  /// Instagram's own words above the text ("Replied to your story"), or
  /// null when the bridge sent none.
  final String? snippet;

  /// What the person wrote (or the reaction emoji); for a bare `story`
  /// relation the snippet itself, so the bubble never goes blank.
  final String text;

  /// [text] as HTML when the formatted body could be split exactly; null
  /// means plain text.
  final String? formattedText;

  /// Whether [event] is the reply half of a story reply.
  static bool isLead(Event event) => of(event) != null;

  /// The story reply [event] carries, or null.
  static StoryReply? of(Event event) {
    if (event.redacted || event.type != EventTypes.Message) return null;
    final messageType = event.messageType;
    if (messageType != MessageTypes.Text &&
        messageType != MessageTypes.Notice &&
        messageType != MessageTypes.Emote) {
      return null;
    }
    return fromContent(event.content);
  }

  /// The story reply of a message [content], or null.
  static StoryReply? fromContent(Map<String, Object?> content) {
    final kind = content[_previewTypeKey];
    if (kind is! String || !storyRelationKinds.contains(kind)) return null;
    final snippet = _trimmed(content[_snippetKey]);
    final body = content['body'];
    final bodyText = body is String ? body : '';
    final raw = _trimmed(
      kind == 'story_reaction' ? content[_reactionKey] : content[_replyTextKey],
    );
    final stripped = _strip(bodyText, snippet);
    var text = raw ?? stripped;
    // A bare story mention has no text of its own: the snippet is the text.
    if (text.isEmpty) text = snippet ?? bodyText.trim();
    String? formatted;
    final html = content['formatted_body'];
    if (html is String &&
        content['format'] == 'org.matrix.custom.html' &&
        snippet != null) {
      final escaped = _goHtmlEscape(snippet);
      if (html.startsWith(escaped)) {
        final rest = html.substring(escaped.length).trim();
        if (rest.isNotEmpty) formatted = rest;
      }
    }
    return StoryReply._(
      kind: kind,
      snippet: snippet,
      text: text,
      formattedText: formatted,
    );
  }

  /// One-line preview label: "Replied to your story: Nice!", or the text
  /// alone when there is no snippet or nothing beyond it.
  String get previewLabel {
    final caption = snippet;
    final line = text.replaceAll(RegExp(r'\s*\n\s*'), ' ').trim();
    if (caption == null || caption.isEmpty || line == caption) return line;
    return '$caption: $line';
  }

  /// The story link the reply's own content carries in a link preview (a
  /// bridge that folds the story into the reply), or null.
  static Uri? linkPreviewStory(Map<String, Object?> content) {
    final raw = content[_linkPreviewsKey];
    if (raw is! List) return null;
    for (final item in raw) {
      if (item is! Map) continue;
      final url = item['matched_url'] ?? item['og:url'];
      if (url is String && isInstagramStoryUrl(url)) {
        return Uri.tryParse(url.trim());
      }
    }
    return null;
  }

  /// [event] as the bubble shows it: the body is the reply text without the
  /// snippet, and a story link preview the thumbnail already shows is
  /// dropped. Same event id, sender, time and status; cached per event.
  Event displayCopy(Event event) {
    final cached = _copies[event];
    if (cached != null &&
        identical(cached.$1, event.content['body']) &&
        identical(cached.$2, event.content['formatted_body'])) {
      return cached.$3;
    }
    final content = Map<String, Object?>.of(event.content)..['body'] = text;
    final formatted = formattedText;
    if (formatted != null) {
      content['formatted_body'] = formatted;
    } else {
      content
        ..remove('formatted_body')
        ..remove('format');
    }
    final previews = content[_linkPreviewsKey];
    if (previews is List) {
      final kept = [
        for (final item in previews)
          if (!(item is Map &&
              isInstagramStoryUrl(
                (item['matched_url'] ?? item['og:url'] ?? '').toString(),
              )))
            item,
      ];
      if (kept.isEmpty) {
        content.remove(_linkPreviewsKey);
      } else {
        content[_linkPreviewsKey] = kept;
      }
    }
    final copy = Event(
      content: content,
      type: event.type,
      eventId: event.eventId,
      senderId: event.senderId,
      originServerTs: event.originServerTs,
      room: event.room,
      unsigned: event.unsigned == null
          ? null
          : Map<String, dynamic>.of(event.unsigned!),
      stateKey: event.stateKey,
      originalSource: event.originalSource,
    )..status = event.status;
    _copies[event] = (
      event.content['body'],
      event.content['formatted_body'],
      copy,
    );
    return copy;
  }

  static final _copies = Expando<(Object?, Object?, Event)>('story reply');

  static String? _trimmed(Object? value) {
    if (value is! String) return null;
    final trimmed = value.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  /// [body] without the leading [snippet] (the bridge joins them with a
  /// blank line).
  static String _strip(String body, String? snippet) {
    final trimmed = body.trim();
    if (snippet == null || !trimmed.startsWith(snippet)) return trimmed;
    return trimmed.substring(snippet.length).trim();
  }

  /// Go's `html.EscapeString`, which the bridge used on the snippet.
  static String _goHtmlEscape(String value) => value
      .replaceAll('&', '&amp;')
      .replaceAll("'", '&#39;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&#34;');
}

/// Whether [url] is an Instagram story link (`instagram.com/stories/…`).
bool isInstagramStoryUrl(String url) {
  if (url.length > 2048) return false;
  final uri = Uri.tryParse(url.trim());
  if (uri == null || (uri.scheme != 'https' && uri.scheme != 'http')) {
    return false;
  }
  final host = uri.host.toLowerCase();
  if (host != 'instagram.com' && !host.endsWith('.instagram.com')) {
    return false;
  }
  final List<String> parts;
  try {
    parts = uri.pathSegments.where((p) => p.isNotEmpty).toList();
  } on FormatException {
    return false;
  }
  return parts.isNotEmpty && parts.first == 'stories';
}

/// The story link of a story card [event] (its `external_url`, else a link
/// in its body), or null. Only an Instagram host is returned.
Uri? storyCardLink(Event event) {
  if (event.redacted) return null;
  final external = event.content['external_url'];
  if (external is String && isInstagramStoryUrl(external)) {
    return Uri.tryParse(external.trim());
  }
  final body = event.content['body'];
  if (body is! String) return null;
  for (final match in RegExp(
    r"""https?://[^\s<>"']+""",
    caseSensitive: false,
  ).allMatches(body)) {
    final url = match.group(0)!;
    if (isInstagramStoryUrl(url)) return Uri.tryParse(url);
  }
  return null;
}

/// Whether [event] shows media a story thumbnail can use.
bool storyCardHasMedia(Event event) =>
    !event.redacted &&
    event.type == EventTypes.Message &&
    (event.messageType == MessageTypes.Image ||
        (event.messageType == MessageTypes.Video && event.hasThumbnail));

/// Place of one row in a story reply pair.
class StoryReplySlot {
  const StoryReplySlot._({required this.lead, this.card, required this.hidden});

  /// The reply text (newer event).
  final Event lead;

  /// The story card (older event), or null when it is not loaded or not
  /// recognised; the lead then shows its caption alone.
  final Event? card;

  /// This row is the card a lead draws: it draws nothing but keeps its row,
  /// so list indexes and scroll targets stay.
  final bool hidden;

  /// Index offset (from this row) of the message older than the pair.
  int get olderIndexOffset => card == null ? 1 : 2;
}

/// Pairs story replies with their cards in a conversation list.
abstract final class StoryReplies {
  /// Largest timestamp gap for a card recognised by its story link alone.
  static const maxGap = Duration(seconds: 5);

  /// Whether [card] is the story card of the story reply [lead].
  static bool pairs(Event lead, Event card) {
    if (!identical(lead.room.client, card.room.client) ||
        lead.room.id != card.room.id ||
        lead.senderId != card.senderId ||
        card.redacted ||
        card.type != EventTypes.Message ||
        card.status.isError ||
        StoryReply.isLead(card) ||
        lead.originServerTs.toLocal().day !=
            card.originServerTs.toLocal().day) {
      return false;
    }
    final gap = lead.originServerTs.difference(card.originServerTs);
    // The card comes first; the bridge stamps both with one timestamp.
    if (gap.isNegative) return false;
    if (gap == Duration.zero) {
      return storyCardLink(card) != null ||
          storyCardHasMedia(card) ||
          card.messageType == MessageTypes.Notice ||
          card.messageType == MessageTypes.Text && _short(card);
    }
    return gap <= maxGap && storyCardLink(card) != null;
  }

  /// A stand-in for expired media ("Story unavailable" style title).
  static bool _short(Event card) {
    final body = card.content['body'];
    return body is String && body.length <= 120 && !body.contains('\n');
  }

  /// Slots for [events] (newest first, as the reversed timeline).
  /// [standalone] keeps a card visible (it has reactions or replies of its
  /// own).
  static List<StoryReplySlot?> of(
    List<Event> events, {
    bool Function(Event event)? standalone,
  }) {
    final slots = List<StoryReplySlot?>.filled(events.length, null);
    for (var i = 0; i < events.length; i++) {
      if (slots[i] != null) continue;
      final lead = events[i];
      if (!StoryReply.isLead(lead)) continue;
      final older = i + 1 < events.length ? events[i + 1] : null;
      final card =
          older != null &&
              slots[i + 1] == null &&
              pairs(lead, older) &&
              !(standalone?.call(older) ?? false)
          ? older
          : null;
      slots[i] = StoryReplySlot._(lead: lead, card: card, hidden: false);
      if (card != null) {
        slots[i + 1] = StoryReplySlot._(lead: lead, card: card, hidden: true);
      }
    }
    return slots;
  }

  /// Whether [card] directly precedes a story reply that absorbs it in
  /// [newestFirst] (a room's events, newest first). For counting and
  /// previews outside the conversation list.
  static bool absorbed(List<Event> newestFirst, int index) {
    if (index <= 0 || index >= newestFirst.length) return false;
    final lead = newestFirst[index - 1];
    return StoryReply.isLead(lead) && pairs(lead, newestFirst[index]);
  }

  /// Whether [content] (a pushed event) looks like a story card: a story
  /// link or Meta share. Used to merge notification lines.
  static bool looksLikeCard(Map<String, Object?> content) {
    final external = content['external_url'];
    if (external is String && isInstagramStoryUrl(external)) return true;
    final body = content['body'];
    if (body is String &&
        RegExp(
          r'https?://(www\.)?instagram\.com/stories/',
          caseSensitive: false,
        ).hasMatch(body)) {
      return true;
    }
    return isMetaShare(content.cast<String, dynamic>());
  }
}
