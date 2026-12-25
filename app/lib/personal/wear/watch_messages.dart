// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:convert';

import 'package:chatloom/pages/chat/conversation_message_actions.dart';
import 'package:chatloom/personal/bridge_notices.dart';
import 'package:chatloom/personal/call_summary.dart';
import 'package:chatloom/personal/deleted_messages.dart';
import 'package:chatloom/personal/delivery_ticks.dart';
import 'package:chatloom/personal/disappearing_state.dart';
import 'package:chatloom/personal/encryption/undecryptable_messages.dart';
import 'package:chatloom/personal/hidden_messages.dart';
import 'package:chatloom/personal/immediate_outbox.dart';
import 'package:chatloom/personal/kept_messages.dart';
import 'package:chatloom/personal/media/gallery_content.dart';
import 'package:chatloom/personal/media_transcript.dart';
import 'package:chatloom/personal/message_delivery.dart';
import 'package:chatloom/personal/message_preview.dart';
import 'package:chatloom/personal/network_chat_actions.dart';
import 'package:chatloom/personal/own_sender.dart';
import 'package:chatloom/personal/personal_client.dart';
import 'package:chatloom/personal/story_reply.dart';
import 'package:chatloom/personal/wear/watch_actions.dart';
import 'package:chatloom/personal/wear/watch_chats.dart';
import 'package:chatloom/personal/wear/watch_history.dart';
import 'package:chatloom/personal/wear/watch_protocol.dart';
import 'package:matrix/matrix.dart';
import 'package:personal_core/bridge_capabilities.dart'
    show normalizeReactionKey;
import 'package:personal_core/personal_core.dart';

/// Turns events into protocol `Message`s, by the phone's own rules for
/// labels, deletions, limited media, reactions, ticks and transcripts.
class WatchMessages {
  final PersonalClient personal;
  final WatchChats chats;
  final WatchHistory history;
  WatchMessages(this.chats, this.history) : personal = chats.personal;

  Client get _client => personal.client;
  WatchChat get _chat => history.chat;

  /// Files above this size are not played on the watch: they would take
  /// minutes over Bluetooth.
  static const maxPlayableBytes = 12 * 1024 * 1024;

  Future<Map<String, Object?>> message(Event event) async {
    final timeline = history.timelineOf(event.room)!;
    final display = event.getDisplayEvent(timeline);
    final own = OwnSenderResolver.of(_client).isOwnEvent(event);
    final deleted = isDeletedForDisplay(event);
    final kind = kindOf(event, display);
    final text = deleted ? personalPreviewLabel(event) : _text(kind, display);
    final strict = _chat.merged;
    final canReply = ConversationMessageActions.canReply(event, strict: strict);
    return {
      'id': event.eventId,
      'sender': own ? 'You' : _sender(event),
      'own': own,
      'ts': event.originServerTs.millisecondsSinceEpoch,
      'kind': kind,
      'text': watchClip(text),
      if (text.length > watchMaxText) 'truncated': true,
      'edited':
          !deleted &&
          event.hasAggregatedEvents(timeline, RelationshipTypes.edit),
      if (strict)
        'network': chats.projection.classifier.classify(event.room).network,
      if (!deleted) 'replyTo': ?await _quote(event),
      if (!deleted) 'reactions': _reactions(event, timeline),
      if (own) 'actionId': ?await _action(event),
      if (own) 'status': await _status(event, timeline),
      'canReact': ConversationMessageActions.canReactAtAll(
        event,
        strict: strict,
      ),
      'canReply': canReply,
      if (strict && canReply) 'voice': ?_replyVoice(event),
      if (!deleted) 'media': ?_media(event, display, kind),
      if (!deleted) 'transcript': ?transcript(event),
      if (kind == 'poll') 'poll': ?_poll(event, timeline),
    };
  }

  /// How the chat itself says a voice message is recorded (`Chat.voice`).
  late final String _voice = WatchChats.voiceFormat(chats.routed(_chat));

  /// How a voice reply to [event] is recorded, when its network takes
  /// another format than the one the next message goes to. The phone cannot
  /// convert a recording.
  String? _replyVoice(Event event) {
    final voice = WatchChats.voiceFormat(chats.routed(_chat, replyTo: event));
    return voice == _voice ? null : voice;
  }

  /// The tap on a watch this message came from. The local echo and the
  /// server's copy carry its transaction id; a copy without one is found in
  /// the record of finished actions.
  Future<String?> _action(Event event) async {
    if (event.senderId != _client.userID) return null;
    return WatchActions.actionOfTransaction(
          event.transactionId ?? event.eventId,
        ) ??
        await WatchActions.of(personal).actionOf(event.eventId);
  }

  static String kindOf(Event event, Event display) {
    if (isDeletedForDisplay(event)) return 'deleted';
    if (isUndecryptable(display)) return 'other';
    if (matrixCallNotice(display) != null ||
        bridgeCallNotice(display) != null) {
      return 'call';
    }
    if (bridgeServiceNotice(display) != null) return 'notice';
    if (event.type == PollEventContent.startType) return 'poll';
    if (event.type == EventTypes.Sticker) return 'sticker';
    if (event.type != EventTypes.Message) return 'other';
    if (GalleryContent.isGallery(display)) return 'image';
    return switch (display.messageType) {
      MessageTypes.Text || MessageTypes.Emote || MessageTypes.Notice => 'text',
      MessageTypes.Image => 'image',
      MessageTypes.Sticker => 'sticker',
      MessageTypes.Video
          when RoundVideoDescriptor.fromContent(display.content) != null =>
        'round',
      MessageTypes.Video when _isVideoSticker(display) => 'sticker',
      MessageTypes.Video => 'video',
      MessageTypes.Audio => 'voice',
      MessageTypes.File => 'file',
      MessageTypes.Location => 'location',
      _ => 'other',
    };
  }

  static bool _isVideoSticker(Event event) {
    final info = event.content['info'];
    return info is Map && info['fi.mau.telegram.animated_sticker'] != null;
  }

  static String _text(String kind, Event display) {
    if (kind != 'text') return personalPreviewLabel(display);
    final story = StoryReply.of(display)?.previewLabel;
    if (story != null) return story;
    // The whole text with its line breaks; previews are one line.
    final body = display.calcUnlocalizedBody(
      hideReply: true,
      hideEdit: true,
      plaintextBody: true,
    );
    return display.messageType == MessageTypes.Emote ? '* $body' : body;
  }

  /// In a one-to-one chat the person carries the name the phone shows.
  String _sender(Event event) => personalPreviewShowsSender(event)
      ? WatchChats.senderName(event)
      : watchClip(chats.projection.displayName(_chat.room), 80);

  /// The quoted message, from what is on the phone; nothing is requested.
  Future<Map<String, Object?>?> _quote(Event event) async {
    final id = event.inReplyToEventId(includingFallback: false);
    if (id == null) return null;
    var quoted = history.find(id);
    try {
      quoted ??= await _client.database.getEventById(id, event.room);
    } catch (_) {
      return null;
    }
    if (quoted == null ||
        quoted.room.id != event.room.id ||
        HiddenMessages.hides(quoted)) {
      return null;
    }
    final timeline = history.timelineOf(quoted.room);
    final display = timeline == null
        ? quoted
        : quoted.getDisplayEvent(timeline);
    return {
      'sender': OwnSenderResolver.of(_client).isOwnEvent(quoted)
          ? 'You'
          : _sender(quoted),
      'text': watchClip(
        personalPreviewLabel(isDeletedForDisplay(quoted) ? quoted : display),
        160,
      ),
    };
  }

  static List<Map<String, Object?>> _reactions(Event event, Timeline timeline) {
    final manager = ConversationMessageActions.coordinator(event);
    final own = event.room.client.userID;
    final chips = <String, ({String key, Set<String> senders})>{};
    final events =
        event.aggregatedEvents(timeline, RelationshipTypes.reaction).toList()
          ..sort((a, b) => a.originServerTs.compareTo(b.originServerTs));
    for (final reaction in events) {
      final key = reaction.content
          .tryGetMap<String, Object?>('m.relates_to')
          ?.tryGet<String>('key');
      if (key == null ||
          key.isEmpty ||
          reaction.redacted ||
          reaction.status.isError ||
          // Replaced by a newer one; the bridge is removing it.
          manager.isReplaced(reaction.eventId) ||
          // Image reactions have no text form.
          key.startsWith('mxc://')) {
        continue;
      }
      chips
          .putIfAbsent(
            normalizeReactionKey(key),
            () => (key: watchClip(key, 32), senders: {}),
          )
          .senders
          .add(reaction.senderId);
    }
    final sorted = chips.values.toList();
    // A stable order: most used first, then as they were given.
    final order = {for (final (index, chip) in sorted.indexed) chip: index};
    sorted.sort((a, b) {
      final byCount = b.senders.length.compareTo(a.senders.length);
      return byCount != 0 ? byCount : order[a]!.compareTo(order[b]!);
    });
    return [
      for (final chip in sorted.take(12))
        {
          'key': chip.key,
          'count': chip.senders.length,
          'own': chip.senders.contains(own),
        },
    ];
  }

  Future<String> _status(Event event, Timeline timeline) async {
    final delivery = messageDeliveryOf(event, timeline);
    if (event.status.isError || delivery.failed) {
      final action = event.status.isError
          ? PersonalClient.immediateActionOf(event)
          : null;
      if (action != null) {
        try {
          final stored = await personal.immediateState(action);
          if (stored?.state == ImmediateSendState.unknown) return 'unconfirmed';
        } catch (_) {}
      }
      return 'failed';
    }
    if (event.status.isSending) return 'sending';
    final receipts = _receipts[event.room.id] ??= ReceiptSnapshot.of(
      timeline.events,
      ReceiptTargets.of(event.room),
      ownUserId: _client.userID,
    );
    return receipts.isRead(event) ? 'read' : 'sent';
  }

  final _receipts = <String, ReceiptSnapshot>{};

  // ---- Media ----

  /// Media whose sender allowed it to be opened only once, or for a limited
  /// time, never leaves the phone: no picture, no file.
  static bool limited(Event event) {
    final policy = RoundMediaPolicy.fromContent(event.content);
    return isViewLimited(event) ||
        instagramRavenOf(event.content).present ||
        !policy.canPlay ||
        policy.disappearing;
  }

  /// The media event whose picture [event] shows: itself, or the first
  /// photo or video of a gallery.
  static Event? _pictured(Event display) {
    if (!GalleryContent.isGallery(display)) return display;
    for (final item in GalleryContent.itemEvents(display)) {
      if (item.messageType == MessageTypes.Image ||
          item.messageType == MessageTypes.Video) {
        return item;
      }
    }
    return null;
  }

  static Map? _info(Event event) {
    final info = event.content['info'];
    return info is Map ? info : null;
  }

  static int _size(Object? value) =>
      value is num && value.isFinite ? value.toInt().clamp(0, 1 << 31) : 0;

  static bool playable(Event event, Event display, String kind) {
    if ((kind != 'voice' && kind != 'round') ||
        limited(event) ||
        limited(display) ||
        !event.status.isSent ||
        !display.hasAttachment) {
      return false;
    }
    return _size(_info(display)?['size']) <= maxPlayableBytes;
  }

  static Map<String, Object?>? _media(Event event, Event display, String kind) {
    if (!const {
      'voice',
      'image',
      'video',
      'round',
      'sticker',
      'file',
    }.contains(kind)) {
      return null;
    }
    final duration = declaredMediaDuration(display)?.inMilliseconds;
    if (limited(event) || limited(display)) {
      return {'durationMs': ?duration, 'playable': false};
    }
    final pictured = _pictured(display);
    final info = pictured == null ? null : _info(pictured);
    return {
      'ref': ?pictureRef(event, display, kind),
      'w': _size(info?['w']),
      'h': _size(info?['h']),
      'durationMs': duration ?? 0,
      'playable': playable(event, display, kind),
    };
  }

  /// An opaque reference to [event]'s picture: it names the message, never
  /// an address, and everything is checked again when it is resolved.
  static String? pictureRef(Event event, Event display, String kind) {
    if (!event.eventId.startsWith(r'$') ||
        picture(event, display, kind) == null) {
      return null;
    }
    final id = jsonEncode([event.room.id, event.eventId]);
    return 'm.${base64Url.encode(utf8.encode(id)).replaceAll('=', '')}';
  }

  /// What [pictureRef] loads: a photo or sticker, or a video's thumbnail.
  static ({Event event, bool thumbnail})? picture(
    Event root,
    Event display,
    String kind,
  ) {
    if (limited(root) || limited(display)) return null;
    final event = _pictured(display);
    if (event == null || limited(event)) return null;
    if (event.hasThumbnail) return (event: event, thumbnail: true);
    final isImage =
        event.type == EventTypes.Sticker ||
        event.messageType == MessageTypes.Image ||
        event.messageType == MessageTypes.Sticker;
    final mime = event.attachmentMimetype;
    if ((kind != 'image' && kind != 'sticker') ||
        !isImage ||
        !event.hasAttachment ||
        !(mime.isEmpty || mime.startsWith('image/')) ||
        _size(_info(event)?['size']) > maxPictureBytes) {
      return null;
    }
    return (event: event, thumbnail: false);
  }

  /// The largest original fetched to make a preview.
  static const maxPictureBytes = 10 * 1024 * 1024;

  // ---- Transcripts ----

  static const _busy = {
    JobState.waitingSync,
    JobState.waitingKeys,
    JobState.queued,
    JobState.processing,
  };
  static const _failed = {JobState.failed, JobState.unknown, JobState.conflict};

  /// The stored transcript of [event] and whether a tap may ask for one, by
  /// the phone panel's rules. Reading never requests anything (an automatic
  /// request belongs to the phone's own panel).
  Map<String, Object?>? transcript(Event event) {
    final job = personal.transcripts[personal.transcriptId(event)];
    // A silent clip shows nothing on the phone either.
    if (job != null &&
        job.automatic &&
        job.state == JobState.cancelled &&
        job.errorCode == 'no_audio_track') {
      return null;
    }
    final offered = canTranscribe(event);
    final text = job?.text?.trim() ?? '';
    if (job?.state == JobState.done && text.isNotEmpty) {
      // The watch has no transcript card: its line is the whole summary.
      final brief = TranscriptBrief.tryParse(job!.brief, text: job.text!);
      final gist = brief == null
          ? job.gist?.trim() ?? ''
          : transcriptSummaryText(brief.summary(job.text!, job.gist));
      return {
        'state': 'done',
        'text': watchClip(text),
        if (gist.isNotEmpty) 'gist': watchClip(gist, 400),
        'canRequest': false,
      };
    }
    if (job != null && _busy.contains(job.state)) {
      return {'state': 'pending', 'canRequest': false};
    }
    if (job != null && _failed.contains(job.state)) {
      return {'state': 'failed', 'canRequest': offered};
    }
    return offered ? {'state': 'none', 'canRequest': true} : null;
  }

  bool canTranscribe(Event event) =>
      !isDeletedForDisplay(event) &&
      KeptMessages.of(event) == null &&
      event.eventId.startsWith(r'$') &&
      !roomMayDisappear(event.room) &&
      !limited(event) &&
      personal.transcribableKind(event) != null;

  // ---- Polls ----

  static PollStartContent? pollOf(Event event) {
    try {
      return event.parsedPollEventContent.pollStartContent;
    } catch (_) {
      return null;
    }
  }

  /// The options of [poll] the watch shows and may vote for, each id once:
  /// neither the watch nor a vote can tell two with the same id apart.
  static List<PollAnswer> optionsOf(PollStartContent poll) {
    final ids = <String>{};
    return [
      for (final answer in poll.answers)
        if (ids.length < 20 && ids.add(answer.id)) answer,
    ];
  }

  static Map<String, Object?>? _poll(Event event, Timeline timeline) {
    final poll = pollOf(event);
    if (poll == null) return null;
    final responses = event.getPollResponses(timeline);
    final ended = event.getPollHasBeenEnded(timeline);
    // Like the phone: a poll with hidden results shows no counts until it
    // ends.
    final visible = poll.kind == PollKind.disclosed || ended;
    final own = responses[event.room.client.userID] ?? const <String>{};
    return {
      'question': watchClip(poll.question.mText, 500),
      'closed': ended,
      'multi': poll.maxSelections > 1,
      'options': [
        for (final answer in optionsOf(poll))
          {
            'id': answer.id,
            'text': watchClip(answer.mText, 200),
            'votes': visible
                ? responses.values
                      .where((answers) => answers.contains(answer.id))
                      .length
                : 0,
            'own': own.contains(answer.id),
          },
      ],
    };
  }

  /// [newestFirst] as messages, oldest first, cut from the old end so that
  /// they take at most [maxBytes].
  Future<List<Map<String, Object?>>> fit(
    List<Event> newestFirst, {
    required int maxBytes,
  }) async {
    final result = <Map<String, Object?>>[];
    var bytes = 0;
    // Together: a quote or a finished action may have to be read from disk.
    for (final json in await Future.wait(newestFirst.map(message))) {
      bytes += utf8.encode(jsonEncode(json)).length + 1;
      if (bytes > maxBytes && result.isNotEmpty) break;
      result.add(json);
    }
    return result.reversed.toList(growable: false);
  }
}
