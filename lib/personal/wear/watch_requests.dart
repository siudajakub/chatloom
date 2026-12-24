// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:chatloom/config/setting_keys.dart';
import 'package:chatloom/pages/chat/conversation_message_actions.dart';
import 'package:chatloom/personal/capabilities.dart';
import 'package:chatloom/personal/deleted_messages.dart';
import 'package:chatloom/personal/disappearing_state.dart';
import 'package:chatloom/personal/hidden_messages.dart';
import 'package:chatloom/personal/idle_sync.dart';
import 'package:chatloom/personal/immediate_outbox.dart';
import 'package:chatloom/personal/inbox_row_actions.dart';
import 'package:chatloom/personal/local_inbox.dart';
import 'package:chatloom/personal/media/media_access.dart';
import 'package:chatloom/personal/media/outgoing_media.dart';
import 'package:chatloom/personal/media/voice_message_media.dart';
import 'package:chatloom/personal/notification_reply.dart'
    show replyNeedsTrustReview;
import 'package:chatloom/personal/personal_client.dart';
import 'package:chatloom/personal/privacy.dart';
import 'package:chatloom/personal/private_avatar.dart';
import 'package:chatloom/personal/push_rule_mirror.dart';
import 'package:chatloom/personal/read_targets.dart';
import 'package:chatloom/personal/seen_chat_notifications.dart';
import 'package:chatloom/personal/suggestions/suggestion_service.dart';
import 'package:chatloom/personal/text_split.dart';
import 'package:chatloom/personal/wear/watch_account.dart';
import 'package:chatloom/personal/wear/watch_actions.dart';
import 'package:chatloom/personal/wear/watch_chats.dart';
import 'package:chatloom/personal/wear/watch_clock.dart';
import 'package:chatloom/personal/wear/watch_history.dart';
import 'package:chatloom/personal/wear/watch_messages.dart';
import 'package:chatloom/personal/wear/watch_protocol.dart';
import 'package:chatloom/personal/wear/watch_transport.dart';
import 'package:chatloom/personal/whatsapp/whatsapp_action_policy.dart';
import 'package:chatloom/ui/notion/metadata_actions.dart';
import 'package:chatloom/utils/client_download_content_extension.dart';
import 'package:flutter/foundation.dart';
import 'package:matrix/matrix.dart';
import 'package:mime/mime.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:personal_core/personal_core.dart'
    show SuggestionErrors, SuggestionLimits;

/// The parts of the phone a request needs that tests replace.
class WatchPhone {
  const WatchPhone();

  PersonalClient personalOf(Client client) => PersonalClient.of(client);
  Future<void> loadInbox(Client client) => loadLocalInboxOf(client);

  /// One catch-up when no sync loop runs (the app is closed).
  Future<void> catchUp(Client client) => syncIfIdle(client);
  Future<bool> needsTrustReview(Room room) => replyNeedsTrustReview(room);
  SuggestionService suggestionsOf(Client client) =>
      SuggestionService.of(client);
  Future<Directory> temporaryDirectory() => getTemporaryDirectory();
  Future<void> clearNotifications(Iterable<Room> rooms) =>
      SeenChatNotifications.seenOnWatch(rooms);

  /// See [WatchClock]. False when it could not be written.
  Future<bool> storeTime(int time) =>
      AppSettings.store.setInt(AppSettings.personalWatchUpdatedAt.key, time);
}

/// The rules a request started under, asked again while it runs: right
/// before something is sent, and before names, text or a file leave the phone.
abstract interface class WatchGuard {
  /// Throws `disabled` when the feature was switched off meanwhile, and
  /// `signed_out` when the request's account is no longer the current one.
  void current();

  /// [current], and `content_hidden` when an app lock now hides content from
  /// this watch. Once it completes nothing has changed until the next wait.
  Future<void> allow();
}

/// One page of the phone's inbox. What only the phone's store knows is read
/// in [complete], so that a look for changes costs no disk access.
class WatchInbox {
  WatchInbox._(
    this._chats,
    this._clock, {
    required this.head,
    required this.rows,
    required this.hasMore,
  });

  final WatchChats _chats;
  final WatchClock _clock;
  final Map<String, Object?> head;
  final List<WatchRow> rows;
  final bool hasMore;

  /// The page as a protocol `Inbox`.
  Future<Map<String, Object?>> complete() async => {
    ...head,
    // Before anything is awaited: a list read later is never older.
    'updatedAt': await _clock.nextStored(),
    'chats': await Future.wait(rows.map(_chats.complete)),
    'hasMore': hasMore,
  };
}

/// Answers the content and action methods of `wear/PROTOCOL.md` for one
/// signed-in account. Whether a request may be answered at all, and the last
/// look at the rules before its answer leaves, is up to the caller.
class WatchRequests {
  WatchRequests({required this.transport, this.phone = const WatchPhone()});

  final WatchTransport transport;
  final WatchPhone phone;
  late final clock = WatchClock(phone.storeTime);

  static const _maxTextChars = 20000;
  static const _maxVoiceBytes = 16 * 1024 * 1024;
  static const _maxImageBytes = 60 * 1024;

  Future<Map<String, Object?>> answer(
    PersonalClient personal,
    String nodeId,
    WatchRequest request,
    WatchBudget budget,
    WatchGuard guard,
  ) {
    final call = _Call(personal, nodeId, request, budget, guard);
    return switch (request.method) {
      WatchMethod.inbox => _inbox(call),
      WatchMethod.messages => _messages(call),
      WatchMethod.sendText => _sendText(call),
      WatchMethod.sendVoice => _sendVoice(call),
      WatchMethod.react => _react(call),
      WatchMethod.vote => _vote(call),
      WatchMethod.markRead => _markRead(call),
      WatchMethod.markUnread => _markUnread(call),
      WatchMethod.mute => _mute(call),
      WatchMethod.pin => _pin(call),
      WatchMethod.archive => _archive(call),
      WatchMethod.remind => _remind(call),
      WatchMethod.transcribe => _transcribe(call),
      WatchMethod.suggest => _suggest(call),
      WatchMethod.image => _image(call),
      WatchMethod.media => _media(call),
      WatchMethod.hello ||
      WatchMethod.subscribe => throw WatchError.unsupported,
    };
  }

  // ---- Reading ----

  Future<Map<String, Object?>> _inbox(_Call call) async {
    final params = call.params;
    final page = await inbox(
      call.personal,
      filter: params.optionalText('filter', max: 16) ?? 'main',
      query: params.optionalText('query', max: 200) ?? '',
      offset: params.number('offset', min: 0, max: 100000, orElse: 0),
      limit: params.number('limit', min: 1, max: 30, orElse: 20),
      budget: call.budget,
    );
    return page.complete();
  }

  /// What every inbox says about itself, with or without its chats.
  static Map<String, Object?> inboxHead({
    required String? account,
    required bool hidden,
    required int unread,
  }) => {
    'account': ?account,
    'hidden': hidden,
    // The tile is as public as a notification: without names and text there,
    // it shows a number only.
    if (!AppSettings.personalNotificationPreviews.value) 'glance': false,
    'unread': unread,
  };

  /// One page of the phone's inbox, as far as memory tells. [onDisk] is the
  /// published snapshot.
  Future<WatchInbox> inbox(
    PersonalClient personal, {
    required String filter,
    String query = '',
    int offset = 0,
    int limit = 20,
    required WatchBudget budget,
    bool onDisk = false,
  }) async {
    var chats = WatchChats(personal);
    final rooms = chats.select(filter, query: query);
    final page = rooms.skip(offset).take(limit).toList(growable: false);
    final waited = await _loadStates([
      for (final room in page) ...chats.of(room).sources,
    ], budget);
    // The inbox may have changed meanwhile.
    if (waited) chats = WatchChats(personal);
    return WatchInbox._(
      chats,
      clock,
      head: inboxHead(
        account: WatchAccount.of(personal.client),
        hidden: false,
        unread: chats.unread,
      ),
      rows: [for (final room in page) chats.quickRow(room, onDisk: onDisk)],
      hasMore: rooms.length > offset + page.length,
    );
  }

  /// Whether a chat's messages disappear is only known once its stored state
  /// is read (local database, once per process). A chat not read in time
  /// counts as ephemeral. Returns whether anything had to be read.
  Future<bool> _loadStates(Iterable<Room> rooms, WatchBudget budget) async {
    final partial = [
      for (final room in rooms)
        if (room.partial) room,
    ];
    if (partial.isEmpty) return false;
    await budget.tryWait(
      () => Future.wait(partial.map(loadRoomState)),
      atMost: const Duration(seconds: 4),
    );
    return true;
  }

  Future<Map<String, Object?>> _messages(_Call call) async {
    final params = call.params;
    final id = params.text('chatId');
    final limit = params.number('limit', min: 1, max: 30, orElse: 20);
    final before = params.optionalText('before');
    final cursor = before == null ? null : WatchCursor.decode(before);
    final chats = WatchChats(call.personal);
    final chat = chats.resolve(id);
    await _loadStates(chat.sources, call.budget);
    final history = await call.budget.wait(
      _history(chat, call.personal, fresh: cursor == null),
    );
    final page = await history.page(
      cursor,
      limit: limit,
      budget: call.budget,
      atMost: const Duration(seconds: 12),
    );
    final messages = await WatchMessages(
      chats,
      history,
    ).fit(page.rows, maxBytes: watchMaxResponseBytes - 8 * 1024);
    final oldest = messages.isEmpty ? null : page.rows[messages.length - 1];
    final hasMore = page.hasMore || messages.length < page.rows.length;
    return {
      'chat': await chats.row(chat.room),
      'messages': messages,
      if (hasMore)
        'cursor': ?(oldest == null ? before : WatchCursor.of(oldest).encode()),
      'hasMore': hasMore && (oldest != null || before != null),
      'reactions': ConversationMessageActions.quickReactions(
        chats.routed(chat) ?? chat.room,
      ),
    };
  }

  // Two open conversations: the one on screen and the one just left.
  final _open = <(Client, String), WatchHistory>{};

  /// The surroundings of an older message a reaction or vote went to.
  Timeline? _context;
  Timer? _expiry;

  Future<WatchHistory> _history(
    WatchChat chat,
    PersonalClient personal, {
    bool fresh = false,
  }) async {
    final key = (personal.client, chat.id);
    final open = _open[key];
    // A person's chats may have changed since.
    final usable =
        open != null &&
        !fresh &&
        !open.broken &&
        open.chat.sources.length == chat.sources.length &&
        open.chat.sources.every((room) => chat.owns(room.id));
    if (usable) {
      _keepOpen();
      return open;
    }
    final history = await WatchHistory.open(chat, personal);
    _open.remove(key)?.close();
    while (_open.length >= 2) {
      _open.remove(_open.keys.first)?.close();
    }
    _open[key] = history;
    _keepOpen();
    return history;
  }

  void _keepOpen() {
    _expiry?.cancel();
    _expiry = Timer(const Duration(minutes: 2), _closeHistories);
  }

  /// Another account, or nobody follows the chats any more.
  void closeHistories() {
    _closeHistories();
    _suggested.clear();
  }

  /// Ends the live timelines kept for paging and reactions.
  void _closeHistories() {
    _expiry?.cancel();
    _expiry = null;
    _context?.cancelSubscriptions();
    _context = null;
    for (final history in _open.values) {
      history.close();
    }
    _open.clear();
  }

  /// The message [messageId] of [chat] with the timeline that knows its
  /// reactions, votes and edits. Only messages the phone shows are found.
  Future<_Found> _message(
    _Call call,
    WatchChat chat,
    String messageId, {
    bool withTimeline = false,
  }) async {
    // A message still being sent has nothing to act on yet.
    if (!messageId.startsWith(r'$')) throw WatchError.notAllowed;
    var history = await call.budget.wait(_history(chat, call.personal));
    var event = history.find(messageId);
    if (event == null) {
      history = await call.budget.wait(
        _history(chat, call.personal, fresh: true),
      );
      event = history.find(messageId);
    }
    var timeline = event == null ? null : history.timelineOf(event.room);
    if (event == null) {
      for (final source in chat.sources) {
        try {
          event = await call.budget.wait(
            source.getEventById(messageId),
            atMost: const Duration(seconds: 6),
          );
        } catch (_) {
          // Not in this chat, or offline.
        }
        if (event == null) continue;
        if (withTimeline) {
          final context = await call.budget.wait(
            source.getTimeline(eventContextId: messageId),
          );
          _context?.cancelSubscriptions();
          timeline = _context = context;
          event =
              context.events
                  .where((other) => other.eventId == messageId)
                  .firstOrNull ??
              event;
          _keepOpen();
        }
        break;
      }
    }
    if (event == null || HiddenMessages.hides(event)) {
      throw WatchError.notFound;
    }
    return _Found(
      event,
      timeline == null ? event : event.getDisplayEvent(timeline),
      timeline,
    );
  }

  // ---- Sending ----

  /// Checks everything the composer checks before a message leaves: the
  /// route, the permission, what the bridge takes, and that nobody in an
  /// encrypted chat needs a trust review. The room is fixed for [actionId]
  /// before the first attempt: the one of the message it answers, or else the
  /// `route` the user saw, never another one instead. It ends with a last look
  /// at the rules, so the caller sends, from the client the request is about,
  /// without waiting for anything else.
  Future<({Room room, Event? reply, String? thread})> _target(
    _Call call,
    String actionId,
  ) async {
    final actions = WatchActions.of(call.personal);
    final chatId = call.params.text('chatId');
    final replyTo = call.params.optionalText('replyTo');
    final route = call.params.optionalText('route');
    final bound = await actions.roomOf(actionId);
    // Members, devices and permissions as fresh as the composer's.
    await call.budget.tryWait(
      () => phone.catchUp(call.client),
      atMost: const Duration(seconds: 6),
    );
    final chats = WatchChats(call.personal);
    final chat = chats.resolve(chatId);
    Event? reply;
    if (replyTo != null) {
      reply = (await _message(call, chat, replyTo)).event;
      if (!ConversationMessageActions.canReply(reply, strict: chat.merged)) {
        throw WatchError.notAllowed;
      }
    }
    var room = chats.routed(chat, replyTo: reply);
    if (bound != null) {
      room = chat.owns(bound) ? call.client.getRoomById(bound) : null;
    } else if (route != null && reply == null) {
      room = WatchChats.byRoute(chat, route);
    }
    if (room == null ||
        room.membership != Membership.join ||
        !room.canSendDefaultMessages ||
        (reply != null && reply.room.id != room.id)) {
      throw WatchError.notAllowed;
    }
    if (await call.budget.wait(phone.needsTrustReview(room))) {
      throw WatchError.needsReview;
    }
    if (bound == null) {
      await actions.bindRoom(actionId, call.request.method, room.id);
    }
    await call.guard.allow();
    // Networks that only answer in threads (Slack), like the phone's Reply.
    if (reply != null && ConversationMessageActions.threadOnlyReplies(room)) {
      final root = reply.relationshipType == RelationshipTypes.thread
          ? reply.relationshipEventId
          : reply.eventId;
      return (room: room, reply: null, thread: root);
    }
    return (room: room, reply: reply, thread: null);
  }

  static bool _final(Map<String, Object?> result) =>
      const {'sent', 'cancelled'}.contains(result['state']);

  static String _textState(ImmediateSendResult result) =>
      switch (result.state) {
        ImmediateSendState.accepted => 'sent',
        ImmediateSendState.unknown => 'unconfirmed',
        ImmediateSendState.failed =>
          result.errorCode == ImmediateOutbox.discardedCode
              ? 'cancelled'
              : 'failed',
      };

  /// Time kept to write the answer after a send.
  static const _answerReserve = Duration(seconds: 2);

  Future<Map<String, Object?>> _sendText(_Call call) {
    final actionId = call.params.actionId;
    final text = call.params.text('text', max: watchMaxRequestChars);
    if (text.trim().isEmpty) throw WatchError.badRequest;
    if (text.length > _maxTextChars) throw WatchError.tooLarge;
    final actions = WatchActions.of(call.personal);
    final action = WatchActions.textAction(actionId);
    String? eventId;
    return actions.run(
      actionId,
      call.request.method,
      isFinal: _final,
      eventId: () => eventId,
      () async {
        // Sent, or deleted on the phone: true whatever the chat allows now.
        final ended = await call.personal.endedImmediateAction(action);
        if (ended != null) {
          eventId = ended.eventId;
          return {'state': _textState(ended)};
        }
        final target = await _target(call, actionId);
        final limit = maxTextLengthOf(target.room);
        if (limit != null && text.length > limit) throw WatchError.tooLarge;
        var stored = false;
        final sending = call.personal.sendImmediateAction(
          action,
          target.room,
          text,
          replyTo: target.reply,
          threadId: target.thread,
          onDurable: (_) => stored = true,
          allowed: call.allowed,
        );
        final ImmediateSendResult result;
        try {
          result = await call.budget.wait(
            sending,
            atMost: call.budget.remaining - _answerReserve,
          );
        } on WatchError {
          // Still on its way: the outbox has it and goes on by itself.
          sending.ignore();
          if (!stored) rethrow;
          actions.follow(
            actionId,
            call.request.method,
            sending.then(
              (end) => end.state == ImmediateSendState.accepted
                  ? (state: 'sent', eventId: end.eventId)
                  : null,
            ),
          );
          return {'state': 'queued'};
        }
        eventId = result.eventId;
        return {'state': _textState(result)};
      },
    );
  }

  Future<Map<String, Object?>> _sendVoice(_Call call) async {
    final params = call.params;
    final actionId = params.actionId;
    final path = params.optionalText('filePath', max: 4096);
    final duration = params.number(
      'durationMs',
      min: 1,
      max: const Duration(hours: 2).inMilliseconds,
    );
    final waveform = [
      for (final level in params.list<int>('waveform', max: 100))
        level.clamp(0, 1024),
    ];
    // Absent when a repeat only asks how an earlier attempt ended.
    final recording = path == null ? null : await _recording(path);
    final method = call.request.method;
    final actions = WatchActions.of(call.personal);
    final transactionId = WatchActions.voiceTransaction(actionId);
    String? eventId;
    final result = await actions.run(
      actionId,
      method,
      isFinal: _final,
      eventId: () => eventId,
      () async {
        final earlier = await _earlierVoice(call, actionId);
        if (earlier.state case final state?) {
          eventId = earlier.eventId;
          return {'state': state};
        }
        final target = await _target(call, actionId);
        // Deleted on the phone while the chat was brought up to date.
        if (await actions.isDeleted(actionId)) return {'state': 'cancelled'};
        var deleted = false;
        // Until it is sent the user can delete it there at any time.
        Future<bool> allowed() async {
          try {
            deleted = await actions.isDeleted(actionId);
          } on WatchError {
            return false;
          }
          return !deleted && await call.allowed();
        }

        var ticket = earlier.bubble == null
            ? null
            : await _resume(earlier.bubble!, allowed);
        if (ticket == null) {
          if (WatchChats.voiceFormat(target.room) == 'none') {
            throw WatchError.unsupported;
          }
          if (recording == null) {
            throw path == null ? WatchError.badRequest : WatchError.notFound;
          }
          final Uint8List bytes;
          try {
            bytes = await recording.readAsBytes();
          } on FileSystemException {
            throw WatchError.notFound;
          }
          if (!_isRecording(bytes)) throw WatchError.badRequest;
          final format = voiceMessageFormat(
            bytes,
            fileName: p.basename(recording.path),
          );
          // Recorded for another network of this person, and this one is
          // known to refuse it: said now instead of after an upload.
          if (!WatchChats.takesVoice(target.room, format.mimeType)) {
            throw WatchError.unsupported;
          }
          // Or while its earlier attempt and the recording were read.
          if (await actions.isDeleted(actionId)) return {'state': 'cancelled'};
          await call.guard.allow();
          ticket = await sendVoiceMessage(
            target.room,
            bytes,
            txid: transactionId,
            fileName: format.fileName,
            mimeType: format.mimeType,
            durationMs: duration,
            waveform: waveform,
            inReplyTo: target.reply,
            threadRootEventId: target.thread,
            allowed: allowed,
          );
        }
        final accepted = _orGone(
          ticket.accepted,
          target.room,
          transactionId,
          deleted: () => deleted,
        )..ignore();
        try {
          await actions.markStarted(actionId, method);
        } catch (_) {
          // It is on its way already; its bubble still tells a repeat.
        }
        try {
          eventId = await call.budget.wait(
            accepted,
            atMost: call.budget.remaining - _answerReserve,
          );
          return {'state': 'sent'};
        } on WatchError {
          actions.follow(
            actionId,
            method,
            accepted.then<({String state, String? eventId})?>(
              (id) => (state: 'sent', eventId: id),
              onError: (Object error) => OutgoingMedia.isDiscard(error)
                  ? (state: 'cancelled', eventId: null)
                  : null,
            ),
          );
          return {'state': 'queued'};
        } catch (error) {
          return {
            'state': await _voiceFailure(
              target.room,
              transactionId,
              error,
              deleted: deleted,
            ),
          };
        }
      },
    );
    if (recording != null &&
        const {'sent', 'queued', 'cancelled'}.contains(result['state'])) {
      // The encrypted cache holds the audio now, or nobody needs it.
      try {
        await recording.delete();
      } catch (_) {}
    }
    return result;
  }

  /// Ogg (Opus) or MPEG-4 (AAC), the two formats the watch records.
  static bool _isRecording(Uint8List bytes) {
    bool at(int offset, String magic) =>
        bytes.length >= offset + magic.length &&
        ascii.decode(
              bytes.sublist(offset, offset + magic.length),
              allowInvalid: true,
            ) ==
            magic;
    return at(0, 'OggS') || at(4, 'ftyp');
  }

  /// The recording the native side stored. A path outside this app's cache
  /// would send a private file, whoever asked for it. Null when it is gone.
  Future<File?> _recording(String path) async {
    try {
      final root = await (await phone.temporaryDirectory())
          .resolveSymbolicLinks();
      final file = File(await File(path).resolveSymbolicLinks());
      if (!p.isWithin(root, file.path)) throw WatchError.badRequest;
      final size = await file.length();
      if (size == 0) throw WatchError.badRequest;
      if (size > _maxVoiceBytes) throw WatchError.tooLarge;
      return file;
    } on FileSystemException {
      return null;
    }
  }

  /// What an earlier attempt of [actionId] left: how it ended, or its
  /// [bubble], which is sent again with the same transaction id. Both null:
  /// it never started. One the user deleted is never sent, also when the
  /// phone no longer knows where it went or stopped before its bubble was
  /// gone.
  static Future<({String? state, String? eventId, Event? bubble})>
  _earlierVoice(_Call call, String actionId) async {
    const none = (state: null, eventId: null, bubble: null);
    final actions = WatchActions.of(call.personal);
    const cancelled = (state: 'cancelled', eventId: null, bubble: null);
    final deleted = await actions.isDeleted(actionId);
    final roomId = await actions.roomOf(actionId);
    final room = roomId == null ? null : call.client.getRoomById(roomId);
    if (room == null) return deleted ? cancelled : none;
    final transactionId = WatchActions.voiceTransaction(actionId);
    final echo = await OutgoingEcho.stored(room, transactionId);
    if (echo != null && !echo.status.isSent) {
      return deleted ? cancelled : (state: null, eventId: null, bubble: echo);
    }
    final sent = echo ?? await _sentAs(room, transactionId);
    if (sent != null) {
      return (state: 'sent', eventId: sent.eventId, bubble: null);
    }
    // Its bubble was there and is gone: deleted on the phone.
    return deleted || await actions.hasStarted(actionId) ? cancelled : none;
  }

  /// Sends the unsent [bubble] again. Null when its audio is gone; the
  /// recording that came with the request then replaces it under the same
  /// transaction id.
  static Future<OutgoingMediaTicket?> _resume(
    Event bubble,
    SendPermission allowed,
  ) async {
    try {
      return await OutgoingMedia.retry(bubble, allowed: allowed);
    } on OutgoingMediaUnavailable {
      return null;
    }
  }

  /// [accepted] of a voice message. When it ends because the user [deleted]
  /// it, the bubble goes as well: one that was being written at that moment
  /// came after the deletion.
  static Future<String> _orGone(
    Future<String> accepted,
    Room room,
    String transactionId, {
    required bool Function() deleted,
  }) async {
    try {
      return await accepted;
    } catch (error) {
      if (deleted() || OutgoingMedia.isDiscard(error)) {
        try {
          await OutgoingMedia.discardSend(room, transactionId);
          final bubble = await OutgoingEcho.stored(room, transactionId);
          if (bubble != null && !bubble.status.isSent) {
            await bubble.cancelSend();
          }
        } catch (_) {
          // It stays as not sent. A repeat still hears that it was deleted.
        }
      }
      rethrow;
    }
  }

  /// The recent message of [room] that came from [transactionId]: an
  /// accepted echo is stored under its server id.
  static Future<Event?> _sentAs(Room room, String transactionId) async {
    final recent = await room.client.database.getEventList(room, limit: 200);
    return recent
        .where(
          (event) =>
              event.transactionId == transactionId && event.status.isSent,
        )
        .firstOrNull;
  }

  static Future<String> _voiceFailure(
    Room room,
    String transactionId,
    Object error, {
    required bool deleted,
  }) async {
    if (OutgoingMedia.isDiscard(error)) return 'cancelled';
    if (error is PersonalCapabilityUnavailable) return 'failed';
    if (error is SendNotPermitted) {
      if (error.requested) return 'unconfirmed';
      return deleted ? 'cancelled' : 'failed';
    }
    if (error is MatrixException && error.errcode == 'M_FORBIDDEN') {
      return 'failed';
    }
    try {
      final echo = await OutgoingEcho.stored(room, transactionId);
      if (echo == null) {
        final sent = await _sentAs(room, transactionId);
        return sent == null ? 'unconfirmed' : 'sent';
      }
      // Without an uploaded file no message can have left the phone. After
      // the upload the answer to the message itself may be what got lost.
      final uploaded = echo.attachmentMxcUrl?.isScheme('mxc') ?? false;
      return uploaded ? 'unconfirmed' : 'failed';
    } catch (_) {
      return 'unconfirmed';
    }
  }

  // ---- Message actions ----

  Future<Map<String, Object?>> _react(_Call call) {
    final params = call.params;
    final actionId = params.actionId;
    final chatId = params.text('chatId');
    final messageId = params.text('messageId');
    final emoji = params.text('key', max: 64);
    final remove = params.flag('remove', orElse: false);
    if (emoji.startsWith('mxc://')) throw WatchError.badRequest;
    return WatchActions.of(
      call.personal,
    ).run(actionId, call.request.method, () async {
      Future<ConversationReactionResult> attempt() async {
        final chat = WatchChats(call.personal).resolve(chatId);
        final found = await _message(call, chat, messageId, withTimeline: true);
        final timeline = found.timeline;
        if (timeline == null || isDeletedForDisplay(found.event)) {
          throw WatchError.notAllowed;
        }
        await call.guard.allow();
        return call.budget.wait(
          ConversationMessageActions.performReaction(
            found.event,
            timeline,
            emoji,
            remove: remove,
            strict: chat.merged,
            canAct: () => call.stands,
            txid: 'wear-react-$actionId',
          ),
        );
      }

      var result = await attempt();
      if (result == ConversationReactionResult.pending) {
        // An earlier reaction waits for its echo, which comes with sync.
        await call.budget.tryWait(
          () => phone.catchUp(call.client),
          atMost: const Duration(seconds: 6),
        );
        _closeHistories();
        result = await attempt();
      }
      return switch (result) {
        ConversationReactionResult.added ||
        ConversationReactionResult.existing ||
        ConversationReactionResult.removed => const {},
        ConversationReactionResult.pending => throw WatchError.notReady,
        ConversationReactionResult.denied ||
        ConversationReactionResult.failed => throw WatchError.notAllowed,
        ConversationReactionResult.unknown => throw WatchError.timeout,
      };
    });
  }

  Future<Map<String, Object?>> _vote(_Call call) {
    final params = call.params;
    final actionId = params.actionId;
    final chatId = params.text('chatId');
    final messageId = params.text('messageId');
    final chosen = params.list<String>('optionIds', max: 50).toSet();
    return WatchActions.of(
      call.personal,
    ).run(actionId, call.request.method, () async {
      await call.budget.tryWait(
        () => phone.catchUp(call.client),
        atMost: const Duration(seconds: 6),
      );
      final chat = WatchChats(call.personal).resolve(chatId);
      final found = await _message(call, chat, messageId, withTimeline: true);
      final event = found.event;
      final timeline = found.timeline;
      if (event.type != PollEventContent.startType) throw WatchError.badRequest;
      final poll = WatchMessages.pollOf(event);
      final room = event.room;
      if (poll == null ||
          timeline == null ||
          isDeletedForDisplay(event) ||
          room.membership != Membership.join ||
          !WhatsAppActionPolicy.allows(room, WhatsAppAction.vote) ||
          !room.canSendEvent(PollEventContent.responseType) ||
          event.getPollHasBeenEnded(timeline)) {
        throw WatchError.notAllowed;
      }
      if (chosen.length > poll.maxSelections ||
          !WatchMessages.optionsOf(
            poll,
          ).map((answer) => answer.id).toSet().containsAll(chosen)) {
        throw WatchError.badRequest;
      }
      await call.guard.allow();
      final String? id;
      try {
        id = await call.budget.wait(
          event.answerPoll(chosen.toList(), txid: 'wear-vote-$actionId'),
        );
      } on MatrixException {
        throw WatchError.notAllowed;
      } on PersonalCapabilityUnavailable {
        throw WatchError.notAllowed;
      }
      // No server id: the vote may or may not have arrived.
      if (id == null || !id.startsWith(r'$')) throw WatchError.timeout;
      return const {};
    });
  }

  Future<Map<String, Object?>> _transcribe(_Call call) async {
    final chats = WatchChats(call.personal);
    final chat = chats.resolve(call.params.text('chatId'));
    final event = (await _message(
      call,
      chat,
      call.params.text('messageId'),
    )).event;
    await _loadStates([event.room], call.budget);
    final messages = WatchMessages(
      chats,
      await call.budget.wait(_history(chat, call.personal)),
    );
    final known = isDeletedForDisplay(event)
        ? null
        : messages.transcript(event);
    // A finished or running job is never paid for twice.
    if (known != null && known['canRequest'] != true) {
      return {'transcript': known};
    }
    if (!messages.canTranscribe(event)) throw WatchError.notAllowed;
    if (!call.personal.ready) throw WatchError.notReady;
    await call.guard.allow();
    try {
      await call.budget.wait(
        call.personal.transcribe(
          event,
          language: call.personal.transcriptionDefaultLanguage,
        ),
      );
    } on StateError {
      // The phone's own refusals (expired or unavailable audio).
      throw WatchError.notAllowed;
    }
    return {
      'transcript':
          messages.transcript(event) ??
          const {'state': 'pending', 'canRequest': false},
    };
  }

  // ---- Reply suggestions ----

  /// Answers by watch, chat and request id. This is the one method that looks
  /// at the id: the same request, sent again because its answer got lost, is
  /// never paid for twice.
  final _suggested = <(String, String, String), _Suggested>{};
  static const _suggestedFor = Duration(minutes: 2);

  Future<Map<String, Object?>> _suggest(_Call call) {
    final now = DateTime.now();
    _suggested.removeWhere(
      (_, known) => now.difference(known.at).abs() > _suggestedFor,
    );
    final key = (call.nodeId, call.params.text('chatId'), call.request.id);
    final known = _suggested[key];
    if (known != null) return call.budget.wait(known.answer);
    final entry = _suggested[key] = _Suggested(now);
    final answer = entry.answer = _suggestions(call, entry);
    unawaited(
      answer.then<void>(
        (_) {},
        onError: (Object _) {
          // Nothing was paid for: the same request may try again.
          if (!entry.sent && identical(_suggested[key], entry)) {
            _suggested.remove(key);
          }
        },
      ),
    );
    while (_suggested.length > 8) {
      _suggested.remove(_suggested.keys.first);
    }
    return call.budget.wait(answer);
  }

  Future<Map<String, Object?>> _suggestions(
    _Call call,
    _Suggested entry,
  ) async {
    final personal = call.personal;
    final avoid = call.params.optionalTexts(
      'avoid',
      max: 4 * SuggestionLimits.suggestions,
      maxChars: SuggestionLimits.maxSuggestionChars,
    );
    final replyTo = call.params.optionalText('replyTo');
    final chats = WatchChats(personal);
    final chat = chats.resolve(call.params.text('chatId'));
    await _loadStates(chat.sources, call.budget);
    final reply = replyTo == null
        ? null
        : (await _message(call, chat, replyTo)).event;
    final target = chats.routed(chat, replyTo: reply);
    if (target == null || !suggestionsAllowed(personal, target, chat.sources)) {
      throw WatchError.notAllowed;
    }
    final service = phone.suggestionsOf(call.client);
    // A phone that just woke up has not heard from the worker yet.
    for (final wake in [personal.load, () => phone.catchUp(call.client)]) {
      if (service.available) break;
      await call.budget.tryWait(wake, atMost: const Duration(seconds: 4));
    }
    if (!service.available) throw WatchError.notReady;
    try {
      return {
        'suggestions': await service.suggest(
          SuggestionAsk(
            target: target,
            sources: chat.sources,
            replyTo: reply,
            avoid: avoid,
            surface: false,
            beforeSend: call.guard.allow,
            catchUp: () => phone.catchUp(call.client),
          ),
        ),
      };
    } on SuggestionException catch (failure) {
      entry.sent = failure.sent;
      throw _suggestError(failure.code);
    }
  }

  static WatchError _suggestError(String code) => switch (code) {
    SuggestionProblems.notAllowed ||
    SuggestionProblems.noMessages => WatchError.notAllowed,
    // Passing states: the watch shows a short reason and "Try again".
    SuggestionProblems.notReady ||
    SuggestionProblems.offline ||
    SuggestionProblems.cancelled ||
    SuggestionErrors.busy ||
    SuggestionErrors.notConfigured ||
    SuggestionErrors.rateLimited ||
    SuggestionErrors.unavailable => WatchError.notReady,
    SuggestionProblems.timeout ||
    SuggestionErrors.expired => WatchError.timeout,
    _ => WatchError.internal,
  };

  // ---- Chat actions ----

  /// Without a message this is the explicit "Mark as read" of a phone row.
  /// With one the watch only showed the chat up to there, and a receipt
  /// leaves the phone only where opening the chat on the phone sends one.
  Future<Map<String, Object?>> _markRead(_Call call) async {
    final chats = WatchChats(call.personal);
    final chat = chats.resolve(call.params.text('chatId'));
    final messageId = call.params.optionalText('messageId');
    if (messageId == null) {
      await call.budget.wait(
        markInboxRowRead(
          call.personal,
          chat.room,
          privateReceipt: PersonalPrivacy.policy.incognito,
        ),
      );
      unawaited(phone.clearNotifications(chat.sources));
      return const {};
    }
    final history = await call.budget.wait(_history(chat, call.personal));
    final rows = history.rows;
    final index = rows.indexWhere((event) => event.eventId == messageId);
    if (index < 0) throw WatchError.notFound;
    // The newest row of each chat at or before the message shown.
    final seen = <String, Event>{};
    for (final event in rows.skip(index)) {
      if (event.eventId.startsWith(r'$') && event.status.isSent) {
        seen.putIfAbsent(event.room.id, () => event);
      }
    }
    call.guard.current();
    final automatic = PersonalPrivacy.policy.allowAutomaticRead;
    for (final event in seen.values) {
      final room = event.room;
      // What a later reply may mark as read, as on the phone.
      PersonalPrivacy.observe(room, event.eventId);
      if (!automatic || !personalRoomUnread(room)) continue;
      final loaded = history.timelineOf(room)?.events ?? const <Event>[];
      final target = sourceReadTarget(
        event,
        newestRow: rows
            .where((row) => row.room.id == room.id && row.status.isSent)
            .firstOrNull,
        loaded: loaded,
      );
      await call.budget.wait(PersonalPrivacy.markRead(room, target.eventId));
      if (room.markedUnread) await call.budget.wait(room.markUnread(false));
    }
    final newest = rows.where((row) => row.status.isSent).firstOrNull;
    if (newest?.eventId == messageId) {
      unawaited(phone.clearNotifications(chat.sources));
    }
    return const {};
  }

  Future<Map<String, Object?>> _markUnread(_Call call) async {
    final chat = _chat(call);
    await call.budget.wait(markInboxRowUnread(call.personal, chat.room));
    return const {};
  }

  WatchChat _chat(_Call call) =>
      WatchChats(call.personal).resolve(call.params.text('chatId'));

  /// Private, synced chat settings. They need the private sync the phone
  /// needs for the same change.
  static Future<Map<String, Object?>> _organize(
    _Call call,
    Future<void> Function() change,
  ) async {
    try {
      await call.budget.wait(change());
    } on StateError {
      throw WatchError.notReady;
    }
    return const {};
  }

  Future<Map<String, Object?>> _mute(_Call call) {
    final chat = _chat(call);
    final muted = call.params.flag('muted');
    final until = call.params.optionalTime('until');
    if (until != null && (!muted || !until.isAfter(DateTime.now()))) {
      throw WatchError.badRequest;
    }
    return _organize(
      call,
      () => NotionMetadataActions.setMuted(
        call.personal,
        chat.entity,
        muted: muted,
        until: until,
      ),
    );
  }

  Future<Map<String, Object?>> _pin(_Call call) {
    final chat = _chat(call);
    final pinned = call.params.flag('value');
    return _organize(call, () async {
      final current = WatchChats(
        call.personal,
      ).projection.metadataFor(chat.room).isPinned;
      // Pinning again would move the chat to the end of the pins.
      if (current == pinned) return;
      await NotionMetadataActions.setPinned(call.personal, chat.entity, pinned);
      if (pinned) await clearInboxMovedDown(call.personal, chat.entity);
    });
  }

  Future<Map<String, Object?>> _archive(_Call call) {
    final chat = _chat(call);
    final archived = call.params.flag('value');
    return _organize(
      call,
      () => NotionMetadataActions.setArchived(
        call.personal,
        chat.entity,
        archived,
        sources: chat.sources,
      ),
    );
  }

  Future<Map<String, Object?>> _remind(_Call call) {
    final actionId = call.params.actionId;
    final due = call.params.time('dueAt');
    final now = DateTime.now();
    if (!due.isAfter(now) ||
        due.isAfter(now.add(const Duration(days: 366 * 2)))) {
      throw WatchError.badRequest;
    }
    final chat = _chat(call);
    return WatchActions.of(call.personal).run(
      actionId,
      call.request.method,
      () => _organize(call, () async {
        if (!call.personal.ready) throw WatchError.notReady;
        // The id comes from the action: a repeat after a restart is the
        // same reminder.
        final id = 'watch-$actionId';
        if (call.personal.reminders.containsKey(id)) return;
        await call.personal.command('reminder.create', id, {
          'id': id,
          'conversation': call.personal.ref(chat.room).toJson(),
          'dueAt': due.toUtc().toIso8601String(),
          'untilReply': false,
        });
      }),
    );
  }

  // ---- Pictures and files ----

  /// Pictures are decoded one after another: a watch asks for a whole
  /// screen of them at once.
  Future<void> _pictures = Future.value();

  Future<Map<String, Object?>> _image(_Call call) async {
    final ref = call.params.text('ref', max: 1024);
    final px = call.params.number('px', min: 1, max: 4096).clamp(24, 480);
    final bytes = await _picture(call, ref);
    final turn = _pictures;
    final done = Completer<void>();
    _pictures = done.future;
    final Uint8List small;
    try {
      await call.budget.wait(turn);
      small = await call.budget.wait(
        transport.shrinkImage(bytes, maxPx: px, maxBytes: _maxImageBytes),
      );
    } on WatchError {
      rethrow;
    } catch (_) {
      // A format Android cannot decode (an animated sticker).
      throw WatchError.unsupported;
    } finally {
      done.complete();
    }
    await call.guard.allow();
    if (small.isEmpty) throw WatchError.unsupported;
    if (small.length > _maxImageBytes) throw WatchError.tooLarge;
    return {'data': base64Encode(small)};
  }

  /// The bytes behind an image reference. References name a conversation or
  /// a message, never an address; what may be shown is checked here again.
  Future<Uint8List> _picture(_Call call, String ref) async {
    final parts = ref.split('.');
    final String name;
    try {
      name = utf8.decode(base64Url.decode(base64Url.normalize(parts.last)));
    } on FormatException {
      throw WatchError.badRequest;
    }
    final chats = WatchChats(call.personal);
    if (parts.length == 3 && parts.first == 'a') {
      return _avatar(call, chats, chats.resolve(name));
    }
    if (parts.length != 2 || parts.first != 'm') throw WatchError.badRequest;
    final Object? names;
    try {
      names = jsonDecode(name);
    } on FormatException {
      throw WatchError.badRequest;
    }
    if (names is! List || names.length != 2 || names.any((e) => e is! String)) {
      throw WatchError.badRequest;
    }
    final chat = chats.resolve('r:${names.first}');
    final found = await _message(call, chat, names.last as String);
    if (isDeletedForDisplay(found.event)) throw WatchError.notFound;
    final picture = WatchMessages.picture(
      found.event,
      found.display,
      WatchMessages.kindOf(found.event, found.display),
    );
    if (picture == null) throw WatchError.notAllowed;
    return (await _download(
      call,
      picture.event,
      thumbnail: picture.thumbnail,
    )).bytes;
  }

  Future<Uint8List> _avatar(
    _Call call,
    WatchChats chats,
    WatchChat chat,
  ) async {
    if (privateAvatarShown(call.personal, chat.entity)) {
      final bytes = await call.budget.wait(
        downloadPrivateAvatar(call.personal, chat.entity),
      );
      if (bytes != null) return bytes;
    }
    final uri = chats.projection.avatarFor(chat.room);
    if (uri == null || !uri.isScheme('mxc')) throw WatchError.notFound;
    try {
      return await call.budget.wait(
        call.client.downloadMxcCached(
          uri,
          width: 256,
          height: 256,
          isThumbnail: true,
          maxBytes: 4 * 1024 * 1024,
          timeout: const Duration(seconds: 15),
        ),
      );
    } on WatchError {
      rethrow;
    } catch (_) {
      throw WatchError.notFound;
    }
  }

  /// Downloads and decrypts through the phone's own media policy
  /// (`Client.authorizeAttachmentAccess`) and cache.
  static Future<MatrixFile> _download(
    _Call call,
    Event event, {
    bool thumbnail = false,
  }) async {
    try {
      return await call.budget.wait(
        event.downloadAndDecryptAttachment(getThumbnail: thumbnail),
        atMost: const Duration(seconds: 18),
      );
    } on WatchError {
      rethrow;
    } on PersonalCapabilityUnavailable {
      throw WatchError.notAllowed;
    } catch (_) {
      throw WatchError.notFound;
    }
  }

  static const mediaFolder = 'personal_wear';

  Future<Map<String, Object?>> _media(_Call call) async {
    final chat = _chat(call);
    final found = await _message(call, chat, call.params.text('messageId'));
    final kind = WatchMessages.kindOf(found.event, found.display);
    if (!WatchMessages.playable(found.event, found.display, kind)) {
      throw WatchError.notAllowed;
    }
    // Playing on the watch never tells anyone the message was played.
    final file = await _download(call, found.display);
    if (file.bytes.length > WatchMessages.maxPlayableBytes) {
      throw WatchError.tooLarge;
    }
    final mime = file.mimeType;
    final extension = extensionFromMime(mime.split(';').first) ?? 'bin';
    final access = await MediaAccess.open(
      directory: Directory(
        p.join((await phone.temporaryDirectory()).path, mediaFolder),
      ),
    );
    // The decrypted copy exists only while the native side reads it, and not
    // at all when the rules changed while the file was loaded.
    await call.guard.allow();
    WatchError? refused;
    final transfer = access.withFile(
      file.bytes,
      extension: '.$extension',
      action: (copy) async {
        try {
          await call.guard.allow();
        } on WatchError catch (error) {
          // [MediaAccess.withFile] reports every failure as a storage one.
          refused = error;
          return;
        }
        await transport.sendFile(call.nodeId, call.request.id, copy.path);
      },
    );
    try {
      await call.budget.wait(
        transfer,
        atMost: call.budget.remaining - _answerReserve,
      );
    } on WatchError {
      // A long file over Bluetooth: the transfer goes on after the answer.
      transfer.ignore();
    }
    if (refused case final error?) throw error;
    return {'mime': mime};
  }
}

class _Call {
  final PersonalClient personal;
  final String nodeId;
  final WatchRequest request;
  final WatchBudget budget;
  final WatchGuard guard;
  const _Call(
    this.personal,
    this.nodeId,
    this.request,
    this.budget,
    this.guard,
  );

  Client get client => personal.client;
  WatchParams get params => request.params;

  /// [WatchGuard.current] as a question.
  bool get stands {
    try {
      guard.current();
      return true;
    } on WatchError {
      return false;
    }
  }

  /// [WatchGuard.allow] as a question, for a message whose turn has come.
  Future<bool> allowed() async {
    try {
      await guard.allow();
      return true;
    } on WatchError {
      return false;
    }
  }
}

class _Suggested {
  _Suggested(this.at);
  final DateTime at;
  late final Future<Map<String, Object?>> answer;

  /// It failed after the worker may have got it.
  bool sent = false;
}

class _Found {
  final Event event;

  /// [event] with its latest edit.
  final Event display;
  final Timeline? timeline;
  const _Found(this.event, this.display, this.timeline);
}
