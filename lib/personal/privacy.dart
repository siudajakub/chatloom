// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';

import 'package:chatloom/config/setting_keys.dart';
import 'package:chatloom/personal/media/media_prefetcher.dart';
import 'package:chatloom/personal/media/protected_matrix_database.dart';
import 'package:matrix/matrix.dart';
import 'package:personal_core/personal_core.dart';

import 'capabilities.dart';
import 'journal_trust.dart';
import 'network_chat_actions.dart';
import 'privacy_transport.dart';
import 'round_video/messenger_round_gate.dart';
import 'round_video/round_send_route.dart';
import 'round_video/telegram_media_protocol.dart';
import 'round_video/telegram_room_binding.dart';
import 'round_video/telegram_round_service.dart';
import 'voice_playback.dart';
import 'whatsapp/whatsapp_action_policy.dart';

final _roundReadCutoffKey = Object();
final _committedRoundKey = Object();
final _sendPermissionKey = Object();

/// Whether the surface that asked for a message (the watch) may still send
/// it.
typedef SendPermission = Future<bool> Function();

/// A message stopped by its [SendPermission]. The SDK takes it for a refusal
/// by the server: a bubble that is there already stays with Retry, and
/// nothing is tried again by itself.
class SendNotPermitted extends MatrixException {
  /// An earlier request with the same message was made, and may have
  /// arrived.
  final bool requested;

  /// What its bubble on the phone says.
  static const reason =
      'The watch was no longer allowed to send this message. Retry sends it '
      'from this phone.';

  SendNotPermitted({this.requested = false})
    : super.fromJson(const {
        'errcode': 'M_FORBIDDEN',
        'error': 'No longer allowed to send',
      });
}

class _Permission {
  _Permission(this._allowed);
  final SendPermission _allowed;
  bool _requested = false;

  Future<void> check() async {
    if (!await _allowed()) throw SendNotPermitted(requested: _requested);
  }

  Future<void> request() async {
    await check();
    _requested = true;
  }
}

abstract final class PersonalPrivacy {
  static bool _surfaceUnlocked = true;
  static bool _surfaceForeground = true;
  static int surfaceGeneration = 0;
  // External pickers intentionally background the app. A lock still invalidates
  // their captured composer even when the user unlocks before returning.
  static int surfaceLockGeneration = 0;
  static bool get surfaceUnlocked => _surfaceUnlocked;
  static set surfaceUnlocked(bool value) {
    final changed = _surfaceUnlocked != value;
    if (_surfaceUnlocked != value) {
      surfaceGeneration++;
      surfaceLockGeneration++;
    }
    _surfaceUnlocked = value;
    if (changed) MediaPrefetcher.surfaceChanged();
  }

  static bool get surfaceForeground => _surfaceForeground;
  static set surfaceForeground(bool value) {
    final changed = _surfaceForeground != value;
    if (_surfaceForeground != value) surfaceGeneration++;
    _surfaceForeground = value;
    if (changed) MediaPrefetcher.surfaceChanged();
  }

  static void invalidatePlayedIntents() {
    surfaceGeneration++;
    MediaPrefetcher.surfaceChanged();
  }

  static PrivacyPolicy get policy => PrivacyPolicy(
    incognito: AppSettings.personalIncognito.value,
    typingEnabled: AppSettings.sendTypingNotifications.value,
  );
  static Future<void> markThreadRead(
    Room room,
    String threadId,
    String eventId,
  ) async {
    if (!surfaceUnlocked ||
        !surfaceForeground ||
        !policy.allowAutomaticRead ||
        !eventId.startsWith(r'$')) {
      return;
    }
    await room.client.postReceipt(
      room.id,
      AppSettings.sendPublicReadReceipts.value && !isMessageRequest(room)
          ? ReceiptType.mRead
          : ReceiptType.mReadPrivate,
      eventId,
      threadId: threadId,
    );
  }

  static Future<void> markRead(
    Room room,
    String eventId, {
    bool manual = false,
    bool acceptedReply = false,
    // Only an explicit manual action can override the automatic receipt
    // preference. It still uses the exact room/event transport grant.
    bool publicReceipt = false,
    // A private read (incognito notification "Mark as read", CS-32): the
    // read marker and an `m.read.private` receipt only, whatever the public
    // receipt setting says. Bridges act on `m.read` alone, so the network
    // never learns about it; the homeserver clears the unread count.
    bool privateReceipt = false,
  }) async {
    if (!policy.allowRead(manual: manual, acceptedReply: acceptedReply)) return;
    if (!eventId.startsWith(r'$')) return;
    final server = room.client.baseUri;
    if (server == null) return;
    await withReadGrant(
      room.id,
      eventId,
      server,
      () => room.setReadMarker(
        eventId,
        mRead: eventId,
        // An unaccepted message request never gets a public receipt: the
        // bridge would tell the requester "Seen" (FX-02). Replying accepts
        // it, so the read after an accepted reply may be public again.
        public:
            !privateReceipt &&
            (acceptedReply || !isMessageRequest(room)) &&
            ((manual && publicReceipt) ||
                AppSettings.sendPublicReadReceipts.value),
      ),
    );
    _readCutoffs[room] = eventId;
    _readChanges.add(room);
  }

  // Per Room object, weakly: a room this account left or deleted is dropped
  // from the client (a rejoin makes a new Room), and must not stay in memory
  // with its whole state for the rest of the session.
  static final _readCutoffs = Expando<String>('read cutoffs');
  static final _readChanges = StreamController<Room>.broadcast();
  static Stream<Room> get readChanges => _readChanges.stream;

  /// The event this device last marked [room] read up to, if any.
  static String? readCutoff(Room room) => _readCutoffs[room];

  static bool hasUnread(Room room) {
    final latest = room.lastEvent;
    if (latest == null ||
        latest.senderId == room.client.userID ||
        latest.eventId == room.fullyRead ||
        latest.eventId == _readCutoffs[room]) {
      return false;
    }
    return room.hasNewMessages;
  }

  /// Runs [send] only if it is [allowed], which is asked first and again
  /// right before every request with the message: in the SDK's queue of the
  /// chat it may wait for minutes. Without [allowed] this is just [send].
  static Future<T> withSendPermission<T>(
    SendPermission? allowed,
    Future<T> Function() send,
  ) {
    if (allowed == null) return send();
    final permission = _Permission(allowed);
    return permission.check().then(
      (_) => runZoned(send, zoneValues: {_sendPermissionKey: permission}),
    );
  }

  static final _observed = Expando<String>('observed read positions');
  static String? frozenReadCutoff(Room room) => _observed[room];

  /// [committedRound]: [action] sends the final event of a round video the
  /// user committed (the round outbox), which may complete while the app is
  /// hidden or locked; see [committedRoundSend].
  static Future<T> withFrozenRoundReadCutoff<T>(
    Room room,
    String? cutoff,
    Future<T> Function() action, {
    bool Function()? stillCurrent,
    bool committedRound = false,
  }) => runZoned(
    action,
    zoneValues: {
      _roundReadCutoffKey: (room, cutoff, stillCurrent),
      if (committedRound) _committedRoundKey: room,
    },
  );

  /// Inside the round outbox's own send of a committed round to [room].
  static bool committedRoundSend(Room room) =>
      identical(Zone.current[_committedRoundKey], room);
  static bool frozenRoundTargetCurrent(Room room) {
    final frozen = Zone.current[_roundReadCutoffKey];
    return frozen is! (Room, String?, bool Function()?) ||
        !identical(frozen.$1, room) ||
        frozen.$3?.call() != false;
  }

  static void observe(Room room, String eventId) {
    if (!surfaceUnlocked) return;
    if (eventId.startsWith(r'$')) _observed[room] = eventId;
  }

  static void forgetObservedControl(Event event) {
    if (isTelegramMediaControl(event.type) &&
        _observed[event.room] == event.eventId) {
      _observed[event.room] = null;
    }
  }

  static void forget(Client client) {
    MediaPrefetcher.closeFor(client);
    unawaited(TelegramRoundService.closeFor(client));
    TelegramRoomBinding.forget(client);
    MessengerRoundGate.forget(client);
    for (final room in client.rooms) {
      _observed[room] = null;
      _readCutoffs[room] = null;
    }
    _typingRooms.removeWhere((room) => identical(room.client, client));
  }

  static void bind(Client client) {
    client.attachmentCacheGeneration = () {
      final database = client.database;
      return database is ProtectedMatrixDatabase
          ? database.mediaCacheGeneration
          : 0;
    };
    TelegramRoundService.of(client);
    client.wrapOutgoingRequest = (room, type, content, txid, send) async {
      WhatsAppActionPolicy.authorizeOutgoing(room, type, content);
      final server = client.baseUri;
      if (server == null) throw const PrivacySuppressed();
      final permission = Zone.current[_sendPermissionKey];
      if (permission is _Permission) await permission.request();
      if (isTelegramMediaControl(type) ||
          RoundVideoDescriptor.fromContent(content) != null) {
        await client.authorizeOutgoingEvent?.call(room, type, content);
      }
      return withOutgoingPrivacyContext(
        roomId: room.id,
        type: type,
        transactionId: txid,
        server: server,
        content: content,
        isCurrent: () => frozenRoundTargetCurrent(room),
        requireEncrypted:
            isTelegramMediaControl(type) ||
            RoundVideoDescriptor.fromContent(content) != null,
        action: send,
      );
    };
    client.authorizeAttachmentAccess = (event, thumbnail) async {
      if (!RoundMediaPolicy.fromContent(event.content).canPlay) {
        throw const PersonalCapabilityUnavailable(
          'This media can only be opened in the app it was sent from.',
        );
      }
      if (RoundVideoDescriptor.fromContent(event.content) != null &&
          (await TelegramRoundService.of(
                client,
              ).mediaState(event))?['expired'] ==
              true) {
        throw const PersonalCapabilityUnavailable(
          'This video message has expired.',
        );
      }
    };
    client.authorizeOutgoingEvent = (room, type, content) async {
      if (isJournal(room)) return;
      WhatsAppActionPolicy.authorizeOutgoing(room, type, content);
      if (content['msgtype'] is String &&
          isTelegramMediaControl(content['msgtype'] as String)) {
        throw const PrivacySuppressed();
      }
      if (type == telegramMediaStateType) throw const PrivacySuppressed();
      if (type == telegramMediaPlayedType || type == telegramMediaForwardType) {
        if (!surfaceUnlocked ||
            !surfaceForeground ||
            !room.encrypted ||
            !client.encryptionEnabled) {
          throw const PrivacySuppressed();
        }
        final destination = TelegramRoomBinding.of(room);
        final source = content['source'];
        if (destination == null ||
            source is! Map ||
            content['version'] != 1 ||
            source['account_id'] != destination.identity.accountId ||
            source['room_id'] is! String ||
            source['event_id'] is! String) {
          throw const PrivacySuppressed();
        }
        final sourceRoom = client.getRoomById(source['room_id'] as String);
        final binding = sourceRoom == null
            ? null
            : TelegramRoomBinding.of(sourceRoom);
        final sourceEvent = sourceRoom == null
            ? null
            : await sourceRoom.getEventById(source['event_id'] as String);
        if (binding == null ||
            sourceEvent == null ||
            sourceEvent.redacted ||
            (RoundVideoDescriptor.fromContent(sourceEvent.content) == null &&
                !(type == telegramMediaPlayedType &&
                    VoicePlayback.isVoice(sourceEvent))) ||
            binding.identity.accountId != destination.identity.accountId) {
          throw const PrivacySuppressed();
        }
        final extension = destination.capabilities(room).extension;
        if (type == telegramMediaPlayedType) {
          final mediaPolicy = RoundMediaPolicy.fromContent(sourceEvent.content);
          // Marking a voice note listened transfers nothing: only limited
          // (view-once) or malformed media stays excluded.
          final playable = VoicePlayback.isVoice(sourceEvent)
              ? !mediaPolicy.isTimeLimited &&
                    !mediaPolicy.disappearing &&
                    !mediaPolicy.malformed
              : mediaPolicy.canPlay;
          if (sourceRoom != room ||
              !extension.operation('playback_receipts').allowed ||
              !playable) {
            throw const PrivacySuppressed();
          }
          authorizeMediaPlayed(content, policy.incognito);
        } else {
          final target = content['destination'];
          if (!extension.operation('native_forward').allowed ||
              target is! Map ||
              target['room_id'] != room.id ||
              target['account_id'] != destination.identity.accountId ||
              !RoundMediaPolicy.fromContent(sourceEvent.content).canForward ||
              (content['silent'] == true &&
                  !extension.operation('silent_send').allowed) ||
              ((content['schedule_date'] as num? ?? 0) != 0 &&
                  !extension.operation('scheduled_send').allowed)) {
            throw const PrivacySuppressed();
          }
        }
        return;
      }
      final round = RoundVideoDescriptor.fromContent(content);
      final options = content[telegramSendOptionsKey];
      if (options != null &&
          (round == null ||
              options is! Map ||
              options.length != 3 ||
              options['version'] != 1 ||
              options['silent'] != true ||
              options['schedule_date'] != 0 ||
              TelegramRoomBinding.of(room)
                      ?.capabilities(room)
                      .extension
                      .operation('silent_send')
                      .allowed !=
                  true)) {
        throw const PrivacySuppressed();
      }
      if (round != null) {
        // The route the round was prepared for: the Telegram fork marker,
        // or the Messenger display marker (an ordinary video there).
        final preflight = await RoundSendRoute.forContent(
          content,
        ).preflight(room);
        final profile = preflight?.profile;
        // A committed round may finish sending after the app locked (J,
        // 2026-10-27); every other round event still needs it unlocked.
        if ((!surfaceUnlocked && !committedRoundSend(room)) ||
            !room.encrypted ||
            !client.encryptionEnabled ||
            !client.fileEncryptionEnabled ||
            !frozenRoundTargetCurrent(room) ||
            preflight?.allowed != true ||
            profile == null ||
            !RoundMediaPolicy.fromContent(content).canPersist ||
            round.width == null ||
            round.width != round.height ||
            round.width! <= 0 ||
            round.width! > profile.maxSide ||
            round.durationMs == null ||
            round.durationMs! <= 0 ||
            round.durationMs! > profile.maxDurationMs ||
            round.sizeBytes == null ||
            round.sizeBytes! <= 0 ||
            round.sizeBytes! > profile.maxSizeBytes ||
            content['file'] is! Map ||
            content.containsKey('url')) {
          throw const PersonalCapabilityUnavailable(
            'The bridge, permissions or round video format are unverified. The recording remains in the queue.',
          );
        }
      }
      final relation = content['m.relates_to'];
      final reply = relation is Map ? relation['m.in_reply_to'] : null;
      final sourceId =
          content['redacts'] ??
          (relation is Map ? relation['event_id'] : null) ??
          (reply is Map ? reply['event_id'] : null);
      final event = sourceId is String
          ? await room.getEventById(sourceId)
          : null;
      if (relation is Map &&
          relation['rel_type'] == RelationshipTypes.edit &&
          (round != null ||
              (event != null &&
                  RoundVideoDescriptor.fromContent(event.content) != null))) {
        throw const PersonalCapabilityUnavailable(
          "Round videos can't be edited after they are sent.",
        );
      }
      final fileInfo = content['info'];
      final mime = fileInfo is Map ? fileInfo['mimetype'] as String? : null;
      final features = <BridgeFeature>{
        if (type == EventTypes.Redaction)
          event?.type == EventTypes.Reaction
              ? BridgeFeature.reaction
              : BridgeFeature.delete,
        if (type == EventTypes.Reaction) BridgeFeature.reaction,
        if (type == EventTypes.Sticker) BridgeFeature.sticker,
        if (type.contains('poll')) BridgeFeature.poll,
        if (relation is Map && relation['rel_type'] == RelationshipTypes.edit)
          BridgeFeature.edit,
        // A thread message's `m.in_reply_to` is the thread's own fallback
        // (bridgev2 reads it as a reply only when the network has threads).
        if (reply is Map &&
            !(relation['rel_type'] == RelationshipTypes.thread &&
                relation['is_falling_back'] == true))
          BridgeFeature.reply,
        if (relation is Map && relation['rel_type'] == RelationshipTypes.thread)
          BridgeFeature.thread,
        ...switch (content['msgtype']) {
          'm.image' => {BridgeFeature.image},
          // bridgev2 checks a GIF-style loop against `fi.mau.gif`, not
          // `m.video` (mautrix-go `GetCapMsgType`).
          'm.video' => {
            round != null
                ? BridgeFeature.roundVideo
                : fileInfo is Map && fileInfo['fi.mau.gif'] == true
                ? BridgeFeature.gif
                : BridgeFeature.video,
          },
          'm.audio' => {
            content.containsKey('org.matrix.msc3245.voice')
                ? BridgeFeature.voice
                : BridgeFeature.audio,
          },
          'm.file' => {BridgeFeature.upload},
          'm.location' => {BridgeFeature.location},
          _ => <BridgeFeature>{},
        },
      };
      // A poll's option count and longest option, for `poll_max_options`
      // and `poll_option_max_length` (WhatsApp: 12 options of 100).
      final poll = type == PollEventContent.startType
          ? content[PollEventContent.startType]
          : null;
      final answers = poll is Map ? poll['answers'] : null;
      final optionTexts = answers is List
          ? [
              for (final answer in answers)
                if (answer is Map &&
                    answer[PollEventContent.mTextJsonKey] is String)
                  answer[PollEventContent.mTextJsonKey] as String,
            ]
          : null;
      for (final feature in features) {
        final capability = RoomCapabilities.forFeature(
          feature,
          room,
          event: event,
          pollOptions: feature == BridgeFeature.poll && optionTexts != null
              ? optionTexts.length
              : null,
          longestPollOption:
              feature == BridgeFeature.poll &&
                  optionTexts != null &&
                  optionTexts.isNotEmpty
              ? optionTexts
                    .map((text) => text.runes.length)
                    .reduce((a, b) => a > b ? a : b)
              : null,
          media: mime == null
              ? null
              : BridgeMediaRequest(
                  mimeType: mime,
                  sizeBytes: fileInfo['size'] as int?,
                  width: fileInfo['w'] as int?,
                  height: fileInfo['h'] as int?,
                  durationSeconds: fileInfo['duration'] is num
                      ? (fileInfo['duration'] as num).toDouble() / 1000
                      : null,
                ),
        );
        if (capability.status == CapabilityStatus.unavailable ||
            (round != null &&
                capability.status != CapabilityStatus.available)) {
          throw PersonalCapabilityUnavailable(capability.reason);
        }
      }
    };

    client.captureOutgoingContext = (room, type) {
      if (!policy.incognito ||
          isJournal(room) ||
          !{
            EventTypes.Message,
            EventTypes.Sticker,
            EventTypes.Reaction,
          }.contains(type)) {
        return null;
      }
      final frozen = Zone.current[_roundReadCutoffKey];
      if (frozen is (Room, String?, bool Function()?) &&
          identical(frozen.$1, room)) {
        return frozen.$2;
      }
      return _observed[room];
    };
    client.onOutgoingAccepted = (room, eventId, context) async {
      if (context is String) await markRead(room, context, acceptedReply: true);
    };
  }

  static final _typingRooms = Set<Room>.identity();
  static Future<void> setTyping(Room room, bool typing, {int? timeout}) async {
    if (typing && !policy.allowTyping) return;
    if (typing) {
      _typingRooms.add(room);
    } else {
      _typingRooms.remove(room);
    }
    await room.setTyping(typing, timeout: timeout);
  }

  static Future<void> setIncognito(bool enabled, List<Client> clients) async {
    await AppSettings.personalIncognito.setItem(enabled);
    if (enabled) {
      for (final room in List<Room>.from(_typingRooms)) {
        await setTyping(room, false);
      }
    }
    // Own presence stays offline in both modes
    // (`PrivacyPolicy.allowOnlinePresence`).
    for (final client in clients) {
      client.syncPresence = PresenceType.offline;
    }
  }

  static bool isJournal(Room room) =>
      room.getState(personalRoomMarker)?.content['schema'] ==
      personalSchemaVersion;

  /// Decryption/authentication precede interpreting the public wake hint.
  static Future<Room?> reminderTarget(Event event) async {
    if (!isJournal(event.room) ||
        event.redacted ||
        event.type != personalEventType ||
        event.senderId != event.room.client.userID ||
        event.originalSource?.type != EventTypes.Encrypted) {
      return null;
    }
    final client = event.room.client;
    // Authenticated by the megolm session that decrypted it, not by the
    // unauthenticated envelope sender_key.
    if (!await MegolmTrustSnapshot.verify(event)) return null;
    final members = await event.room.requestParticipants([
      Membership.join,
      Membership.invite,
    ]);
    if (members.isEmpty || members.any((u) => u.id != client.userID)) {
      return null;
    }
    final op = PersonalOperation.fromJson(event.content);
    if (op.kind != 'reminder.result' ||
        op.payload['state'] != 'done' ||
        op.payload['due'] != true) {
      return null;
    }
    final conversation = op.payload['conversation'];
    if (conversation is! Map || conversation['accountId'] != client.userID) {
      return null;
    }
    return client.getRoomById(conversation['roomId'] as String? ?? '');
  }

  static void installLogging() {
    Logs().sanitize = (event) => LogEvent(
      'diagnostic: ${event.level.name}',
      exception: event.exception?.runtimeType.toString(),
      level: event.level,
    );
    Logs().level = Level.warning;
  }
}
