// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';

import 'package:chatloom/personal/hidden_messages.dart';
import 'package:chatloom/personal/inbox_projection.dart';
import 'package:chatloom/personal/media/gallery_content.dart';
import 'package:chatloom/personal/network_chat_actions.dart';
import 'package:chatloom/personal/own_sender.dart';
import 'package:chatloom/personal/personal_client.dart';
import 'package:chatloom/personal/summary/summary_history.dart';
import 'package:chatloom/utils/matrix_sdk_extensions/filtered_timeline_extension.dart';
import 'package:collection/collection.dart';
import 'package:matrix/matrix.dart';
import 'package:personal_core/personal_core.dart';

/// One message with the timeline that knows its edits.
typedef SuggestionEvent = ({Event event, Timeline timeline});

/// What a request for reply suggestions says about the conversation.
class SuggestionContext {
  /// Oldest first.
  final List<SuggestionMessage> messages;

  /// The message the user chose to answer.
  final int? replyTo;
  final bool group;
  const SuggestionContext(this.messages, {this.replyTo, this.group = false});

  @override
  String toString() => 'SuggestionContext(${messages.length} messages)';
}

/// [time] on the user's clock, `2026-12-24 18:05`.
String suggestionTime(DateTime time) {
  final local = time.toLocal();
  String two(int value) => value.toString().padLeft(2, '0');
  return '${local.year.toString().padLeft(4, '0')}-${two(local.month)}-'
      '${two(local.day)} ${two(local.hour)}:${two(local.minute)}';
}

/// [text] cut to [max] characters, never inside a surrogate pair.
String suggestionClip(String text, int max) {
  if (text.length <= max) return text;
  final last = text.codeUnitAt(max - 1);
  return text.substring(0, last & 0xFC00 == 0xD800 ? max - 1 : max);
}

/// The words of one message for the request, or null when it stays on the
/// device: a deleted, hidden, undecrypted, unsent, view-once, protected or
/// disappearing one, and everything that is not a message.
///
/// The rules are the ones of the conversation summary
/// ([MatrixSummaryHistorySource.project]); only the words differ. A file
/// name is never sent.
String? suggestionText(
  SuggestionEvent source, {
  bool hidden = false,
  String? transcript,
}) {
  final (:event, :timeline) = source;
  final display = event.getDisplayEvent(timeline);
  if (isViewLimited(event) || isViewLimited(display)) return null;
  final allowed = MatrixSummaryHistorySource.project(
    event,
    timeline: timeline,
    sender: '',
    hidden: hidden,
  );
  if (allowed?.message == null) return null;
  final spoken = transcript?.trim() ?? '';
  final type = display.type == EventTypes.Sticker
      ? MessageTypes.Sticker
      : display.messageType;
  final placeholder = switch (type) {
    MessageTypes.Image => 'photo',
    MessageTypes.Video => 'video',
    MessageTypes.Audio =>
      display.content.containsKey('org.matrix.msc3245.voice')
          ? 'voice note'
          : 'audio',
    MessageTypes.File => 'file',
    MessageTypes.Sticker => 'sticker',
    MessageTypes.Location => 'location',
    GalleryContent.unstableMsgType || GalleryContent.stableMsgType => 'photos',
    _ => null,
  };
  final String text;
  if (placeholder != null) {
    final filename = display.content['filename'];
    // MSC2530: the body is a caption only beside a separate file name.
    final caption = GalleryContent.msgTypes.contains(type)
        ? GalleryContent.of(display)?.caption ?? ''
        : type != MessageTypes.Sticker &&
              filename is String &&
              filename.isNotEmpty &&
              display.body != filename
        ? _plain(display)
        : '';
    text = [
      '[$placeholder]',
      if (caption.trim().isNotEmpty) caption.trim(),
      if (spoken.isNotEmpty) spoken,
    ].join(' ');
  } else if (allowed!.message!.text.startsWith('[Poll') &&
      display.type != EventTypes.Message) {
    text = allowed.message!.text
        .replaceFirst('[Poll; contents not read]', '[poll]')
        .replaceFirst('[Poll]', '[poll]');
  } else {
    text = _plain(display);
  }
  final clipped = suggestionClip(text.trim(), SuggestionLimits.maxTextChars);
  return clipped.trim().isEmpty ? null : clipped;
}

String _plain(Event event) => event
    .calcUnlocalizedBody(
      hideReply: true,
      hideEdit: true,
      plaintextBody: true,
      removeMarkdown: true,
    )
    .trim();

/// The newest messages of [loaded] as a request says them, whatever order
/// they come in and however many chats they are from.
///
/// [quoted] finds a message that is not among them. A quoted message follows
/// the same rules as any other: nothing excluded gets out as a quote.
SuggestionContext buildSuggestionContext(
  Iterable<SuggestionEvent> loaded, {
  required bool Function(Event event) own,
  required String Function(Event event) sender,
  bool Function(Event event)? hidden,
  String? Function(Event event)? transcript,
  SuggestionEvent? Function(String eventId)? quoted,
  SuggestionEvent? replyTo,
  bool group = false,
}) {
  final known = <String, SuggestionEvent>{
    for (final source in loaded) source.event.eventId: source,
  };
  String? words(SuggestionEvent source) => suggestionText(
    source,
    hidden: hidden?.call(source.event) ?? false,
    transcript: transcript?.call(source.event),
  );
  SuggestionMessage? message(SuggestionEvent source) {
    final event = source.event;
    final text = words(source);
    if (text == null) return null;
    final answered = event.inReplyToEventId(includingFallback: false);
    final original = answered == null
        ? null
        : known[answered] ?? quoted?.call(answered);
    final quote = original == null ? null : words(original);
    final mine = own(event);
    return SuggestionMessage(
      at: suggestionTime(event.originServerTs),
      own: mine,
      sender: mine
          ? 'Me'
          : suggestionClip(sender(event), SuggestionLimits.maxNameChars),
      text: text,
      quote: quote == null
          ? null
          : suggestionClip(quote, SuggestionLimits.maxQuoteChars),
    );
  }

  final chosen = replyTo?.event.eventId;
  final ordered = known.values.toList();
  mergeSort(
    ordered,
    compare: (a, b) => a.event.originServerTs.compareTo(b.event.originServerTs),
  );
  // From the newest on, so that a long history costs nothing.
  final newest = <(String, SuggestionMessage)>[];
  for (final source in ordered.reversed) {
    if (newest.length >= SuggestionLimits.maxMessages) break;
    if (message(source) case final said?) {
      newest.add((source.event.eventId, said));
    }
  }
  final messages = newest.reversed.toList();
  var index = chosen == null
      ? -1
      : messages.indexWhere((entry) => entry.$1 == chosen);
  if (replyTo != null && index < 0) {
    // An older message the user went back to.
    if (message(replyTo) case final said?) {
      messages.insert(0, (chosen!, said));
      index = 0;
    }
  }
  return SuggestionContext(
    [for (final (_, said) in messages) said],
    replyTo: index < 0 ? null : index,
    group: group,
  );
}

/// Names people as the app does, without ever giving out an address: a
/// contact without a name is "Participant 1".
class SuggestionNames {
  /// The other person of a direct chat; null in a group.
  final String? person;
  final _unnamed = <String>[];
  SuggestionNames({this.person});

  static final _letter = RegExp(r'\p{L}', unicode: true);

  static bool _isName(String? name) =>
      name != null && !name.startsWith('@') && _letter.hasMatch(name);

  String of(Event event) {
    // Bridged people are Matrix users whose id holds their phone number.
    final name = person ?? event.senderFromMemoryOrFallback.displayName?.trim();
    if (_isName(name)) return name!;
    if (person != null) return 'Participant';
    if (!_unnamed.contains(event.senderId)) _unnamed.add(event.senderId);
    return 'Participant ${_unnamed.indexOf(event.senderId) + 1}';
  }
}

/// Reads the newest messages of a conversation from the phone's store. Like
/// the summary's source it opens timelines of its own: nothing is marked
/// read, no typing is sent and no media is requested.
class SuggestionHistory {
  SuggestionHistory({
    required this.personal,
    required this.sources,
    this.threadId,
    this.thread = const [],
  });

  final PersonalClient personal;

  /// The chats of the conversation, more than one for a merged person.
  final List<Room> sources;
  final String? threadId;

  /// Messages of [threadId] the app already has.
  final List<SuggestionEvent> thread;

  static const _pageSize = 120;

  /// With fewer messages than this older ones are looked for.
  static const _enough = 20;
  static const _maxPages = 3;

  /// The longest wait for older messages, which may come from the server.
  static const patience = Duration(seconds: 2);

  Future<SuggestionContext> load({Event? replyTo}) async {
    await personal.loadLocal();
    // Fails when it cannot be read: a message removed here must not leave.
    final record = await personal.readLocalRecord(
      PersonalHiddenMessagesStorage.key,
    );
    final keys = record?['keys'];
    final stored = {if (keys is List) ...keys.whereType<String>()};
    bool hidden(Event event) =>
        stored.contains('${event.room.id}\u0000${event.eventId}') ||
        HiddenMessages.hides(event);

    final timelines = await Future.wait([
      for (final source in sources) source.getTimeline(limit: _pageSize),
    ], cleanUp: (timeline) => timeline.cancelSubscriptions());
    try {
      List<SuggestionEvent> loaded() => [
        for (final timeline in timelines)
          for (final event in timeline.events.filterByVisibleInGui(
            threadId: threadId,
          ))
            (event: event, timeline: timeline),
        ...thread,
      ];
      // A thread may simply be short.
      if (threadId == null) await _fill(timelines, loaded, hidden);

      final events = loaded();
      SuggestionEvent? chosen;
      if (replyTo != null) {
        final timeline = timelines.firstWhereOrNull(
          (timeline) => timeline.room.id == replyTo.room.id,
        );
        if (timeline != null) chosen = (event: replyTo, timeline: timeline);
      }
      final room = sources.first;
      final direct = sources.length > 1 || room.isDirectChatForDisplay;
      final names = SuggestionNames(
        person: direct ? InboxProjection(personal).displayName(room) : null,
      );
      final own = OwnSenderResolver.of(room.client);
      final quotes = await _quotes(events, chosen, timelines);
      final context = buildSuggestionContext(
        events,
        own: own.isOwnEvent,
        sender: names.of,
        hidden: hidden,
        transcript: _transcript,
        quoted: (id) => quotes[id],
        replyTo: chosen,
        group: !direct,
      );
      // The message to answer may not leave the device: suggestions for some
      // other message would only mislead.
      return replyTo != null && context.replyTo == null
          ? const SuggestionContext([])
          : context;
    } finally {
      for (final timeline in timelines) {
        timeline.cancelSubscriptions();
      }
    }
  }

  Future<void> _fill(
    List<Timeline> timelines,
    List<SuggestionEvent> Function() loaded,
    bool Function(Event event) hidden,
  ) async {
    final clock = Stopwatch()..start();
    for (var page = 0; page < _maxPages; page++) {
      final usable = loaded()
          .where(
            (source) =>
                suggestionText(source, hidden: hidden(source.event)) != null,
          )
          .take(_enough)
          .length;
      final left = patience - clock.elapsed;
      final more = [
        for (final timeline in timelines)
          if (timeline.canRequestHistory) timeline,
      ];
      if (usable >= _enough ||
          more.isEmpty ||
          left <= const Duration(milliseconds: 100)) {
        return;
      }
      try {
        await Future.wait([
          for (final timeline in more)
            timeline.requestHistory(historyCount: 50),
        ]).timeout(left);
      } catch (_) {
        // Offline or slow: what is on the phone has to do.
        return;
      }
    }
  }

  /// Quoted messages older than the loaded ones, from the phone's store only.
  Future<Map<String, SuggestionEvent>> _quotes(
    List<SuggestionEvent> events,
    SuggestionEvent? chosen,
    List<Timeline> timelines,
  ) async {
    final known = {for (final source in events) source.event.eventId};
    final wanted = <String, Timeline>{};
    for (final source in [...events, ?chosen]) {
      final id = source.event.inReplyToEventId(includingFallback: false);
      if (id != null && !known.contains(id)) wanted[id] = source.timeline;
    }
    final quotes = <String, SuggestionEvent>{};
    for (final MapEntry(key: id, value: timeline) in wanted.entries) {
      try {
        var event = await timeline.room.client.database.getEventById(
          id,
          timeline.room,
        );
        if (event != null && event.type == EventTypes.Encrypted) {
          event = await timeline.room.client.encryption?.decryptRoomEvent(
            event,
          );
        }
        if (event != null) quotes[id] = (event: event, timeline: timeline);
      } catch (_) {
        // The reply is sent without its quote.
      }
    }
    return quotes;
  }

  /// A finished transcript the user can read here; never asks for one.
  String? _transcript(Event event) {
    if (!personal.ready) return null;
    final id = personal.transcriptId(event);
    if (personal.isTranscriptCancellationPending(id)) return null;
    final job = personal.transcripts[id];
    return job?.state == JobState.done ? job?.text : null;
  }
}
