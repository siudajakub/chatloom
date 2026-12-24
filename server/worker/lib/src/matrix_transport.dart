// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';
import 'dart:typed_data';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';
import 'package:personal_core/personal_core.dart';
import 'ports.dart';
import 'reminder_reply.dart';

/// Streams one media download into memory, never buffering more than
/// [maxBytes]: a larger declared `Content-Length` is refused before the body
/// is read, and the stream is cancelled as soon as it passes the bound.
Future<Uint8List> boundedMediaDownload(
  http.Client httpClient,
  Uri uri, {
  required String? accessToken,
  required int maxBytes,
  required Cancellation cancel,
  Duration timeout = const Duration(minutes: 10),
}) async {
  cancel.check();
  final request = http.Request('GET', uri);
  if (accessToken != null) {
    request.headers['authorization'] = 'Bearer $accessToken';
  }
  final http.StreamedResponse response;
  try {
    response = await httpClient
        .send(request)
        .timeout(const Duration(minutes: 2));
  } on WorkerFailure {
    rethrow;
  } on Exception {
    // A reset or stale connection, a timeout: transient, retried with
    // backoff by the engine instead of failing the job for good.
    cancel.check();
    throw const WorkerFailure('source_unavailable');
  }
  final done = Completer<Uint8List>();
  final builder = BytesBuilder(copy: false);
  late final StreamSubscription<List<int>> subscription;
  void fail(String code) {
    unawaited(subscription.cancel());
    if (!done.isCompleted) done.completeError(WorkerFailure(code));
  }

  subscription = response.stream.listen(
    (chunk) {
      if (builder.length + chunk.length > maxBytes) {
        fail('source_too_large');
        return;
      }
      builder.add(chunk);
    },
    onError: (Object _) => fail('source_unavailable'),
    onDone: () {
      if (!done.isCompleted) done.complete(builder.takeBytes());
    },
    cancelOnError: true,
  );
  if (response.statusCode >= 400) {
    fail('source_unavailable');
  } else if ((response.contentLength ?? 0) > maxBytes) {
    fail('source_too_large');
  }
  cancel.listen(() => fail('cancelled'));
  try {
    return await done.future.timeout(timeout);
  } on TimeoutException {
    fail('source_unavailable');
    throw const WorkerFailure('source_unavailable');
  }
}

/// An event the SDK stored before its room key arrived stays stored as it
/// came (encrypted): the SDK re-decrypts stored events only for a live
/// `Timeline` or for to-device keys within 5 minutes, never for keys from the
/// key backup or a later forward (the worker holds no timelines). Decrypt it
/// now with the keys the store holds; still encrypted when they are missing.
Future<Event> decryptStoredEvent(Client client, Event event) async {
  if (event.type != EventTypes.Encrypted || !client.encryptionEnabled) {
    return event;
  }
  try {
    return await client.encryption?.decryptRoomEvent(event) ?? event;
  } catch (_) {
    return event;
  }
}

/// Room state the worker reads for rooms it never opened. The SDK keeps
/// other state of a not yet loaded ("partial") room only in its database, so
/// the bridge declarations (network label, own ghosts, bridge bots) and the
/// chat's disappearing-message setting used to be invisible to the live feed
/// and the transcription guard. These types are now "important" (kept in
/// memory from sync); states stored before that are read once per room from
/// the database by [ensureRoomState].
const workerRoomStateTypes = {
  'm.bridge',
  'uk.half-shot.bridge',
  'com.beeper.bridge',
  'io.element.functional_members',
  beeperDisappearingTimerKey,
};

final _roomStateLoaded = Expando<Set<String>>('worker room state');
final _roomStateGeneration = Expando<List<int>>('worker room state gen');

/// Puts the [workerRoomStateTypes] state of a partial [room] that the SDK
/// stored before they were important into memory (once per room and
/// process). Newer in-memory state from sync is never replaced.
Future<void> ensureRoomState(Client client, Room room) async {
  if (!room.partial) return;
  final loaded = _roomStateLoaded[client] ??= <String>{};
  if (!loaded.add(room.id)) return;
  try {
    final states = await client.database.getUnimportantRoomEventStatesForRoom(
      client.importantStateEvents.difference(workerRoomStateTypes).toList(),
      room,
    );
    var changed = false;
    for (final state in states) {
      if (!workerRoomStateTypes.contains(state.type) ||
          room.getState(state.type, state.stateKey ?? '') != null) {
        continue;
      }
      room.setState(state);
      changed = true;
    }
    // A bridge declaration counts only while its bot is a joined member
    // (personal_core own_identity); member state of a partial room is in
    // the database as well.
    for (final type in ownIdentityBridgeStateTypes) {
      for (final state in room.states[type]?.values ?? <StrippedStateEvent>[]) {
        final bot = state.content['bridgebot'];
        if (bot is! String ||
            bot.isEmpty ||
            room.getState(EventTypes.RoomMember, bot) != null) {
          continue;
        }
        final member = await client.database.getUser(bot, room);
        if (member != null) {
          room.setState(member);
          changed = true;
        }
      }
    }
    if (changed) (_roomStateGeneration[client] ??= [0])[0]++;
  } catch (_) {
    loaded.remove(room.id); // Read again next time.
  }
}

final _identityCache = Expando<({String key, OwnRemoteIdentity identity})>(
  'own remote identity',
);

/// [ownRemoteIdentity], computed again only after a sync or a change of
/// loaded room state, instead of walking every room and member for each
/// incoming message and reminder check.
OwnRemoteIdentity cachedOwnRemoteIdentity(Client client) {
  var loaded = 0;
  for (final room in client.rooms) {
    if (!room.partial) loaded++;
  }
  final key =
      '${client.prevBatch}|${client.rooms.length}|$loaded|'
      '${_roomStateGeneration[client]?[0] ?? 0}';
  final cached = _identityCache[client];
  if (cached != null && cached.key == key) return cached.identity;
  final identity = ownRemoteIdentity(client);
  _identityCache[client] = (key: key, identity: identity);
  return identity;
}

/// The chat's disappearing-message setting for the transcription guard.
/// State in memory (kept current by sync once loaded, see
/// [ensureRoomState]) decides; a room without it in memory or in the SDK
/// database is asked on the server, because missing used to read as "off".
/// Server answers are cached per room for [ttl], at most [maxRooms] rooms.
/// Fail closed: an unreadable setting throws `source_policy_unknown` (the
/// job retries later, nothing is fetched).
class DisappearingTimerLookup {
  static const ttl = Duration(seconds: 60);
  static const maxRooms = 512;
  final Client client;
  final DateTime Function() clock;

  /// Reads the state content from the server; a test seam. Null or an
  /// `M_NOT_FOUND` error mean never set.
  final Future<Object?> Function(Room room) readState;
  final _cache = <String, ({bool limits, DateTime at})>{};
  DisappearingTimerLookup(
    this.client, {
    DateTime Function()? clock,
    Future<Object?> Function(Room room)? readState,
  }) : clock = clock ?? DateTime.now,
       readState =
           readState ??
           ((room) => client
               .getRoomStateWithKey(room.id, beeperDisappearingTimerKey, '')
               .timeout(const Duration(seconds: 5)));

  /// [limits] from what is already here (memory, SDK database, a recent
  /// answer), without asking the server; false when that says nothing.
  Future<bool> knownLimits(Room room) async {
    await ensureRoomState(client, room);
    final local = room.getState(beeperDisappearingTimerKey);
    return local != null
        ? disappearingTimerLimits(local.content)
        : _cache[room.id]?.limits ?? false;
  }

  Future<bool> limits(Room room) async {
    await ensureRoomState(client, room);
    final local = room.getState(beeperDisappearingTimerKey);
    if (local != null) return disappearingTimerLimits(local.content);
    final now = clock();
    final cached = _cache[room.id];
    if (cached != null && now.difference(cached.at) < ttl) return cached.limits;
    bool limits;
    try {
      limits = disappearingTimerLimits(await readState(room));
    } on MatrixException catch (e) {
      if (e.error != MatrixError.M_NOT_FOUND) {
        throw const WorkerFailure('source_policy_unknown');
      }
      limits = false; // Never set in this room.
    } catch (_) {
      throw const WorkerFailure('source_policy_unknown');
    }
    _cache.remove(room.id);
    _cache[room.id] = (limits: limits, at: now);
    if (_cache.length > maxRooms) _cache.remove(_cache.keys.first);
    return limits;
  }
}

class MatrixFeatureTransport
    implements
        FeatureTransport,
        MediaPreflight,
        BoundedAudioLoader,
        KnownDisappearingChats {
  final Client client;
  final bool allowConversationSends;
  final DisappearingTimerLookup disappearing;

  /// A room key is requested at most this often per session: each request
  /// asks the key backup and every participant's devices, and the SDK keeps
  /// it until a key arrives.
  static const keyRequestInterval = Duration(hours: 6);
  final _keyRequests = <String, DateTime>{};
  MatrixFeatureTransport(
    this.client, {
    this.allowConversationSends = true,
    DisappearingTimerLookup? disappearing,
  }) : disappearing = disappearing ?? DisappearingTimerLookup(client);

  void _requestRoomKey(Room room, Event event) {
    final session = event.content['session_id'];
    final sender = event.content['sender_key'];
    if (session is! String || sender is! String) return;
    final now = DateTime.now();
    final last = _keyRequests[session];
    if (last != null && now.difference(last) < keyRequestInterval) return;
    _keyRequests
      ..remove(session)
      ..[session] = now;
    if (_keyRequests.length > 512) _keyRequests.remove(_keyRequests.keys.first);
    unawaited(
      Future<void>(
        () => room.requestSessionKey(session, sender),
      ).catchError((Object _) {}),
    );
  }

  @override
  String get accountId => client.userID!;
  @override
  String get deviceId => client.deviceID!;
  @override
  bool get verified =>
      client
          .userDeviceKeys[client.userID]
          ?.deviceKeys[client.deviceID]
          ?.verified ==
      true;
  Future<Room> room(ConversationRef ref) async {
    if (ref.accountId != accountId || !ref.roomId.startsWith('!')) {
      throw const WorkerFailure('invalid_account_or_room');
    }
    await client.roomsLoading;
    final room = client.getRoomById(ref.roomId);
    if (room == null || room.membership != Membership.join) {
      throw const WorkerFailure('room_unavailable');
    }
    return room;
  }

  @override
  Future<bool> knownToDisappear(ConversationRef conversation) async {
    final known = client.getRoomById(conversation.roomId);
    return known != null && await disappearing.knownLimits(known);
  }

  @override
  Future<bool?> sourceRedacted(SourceEventRef source) async {
    try {
      final selected = await room(source.conversation);
      // Bypass the SDK's cached event, which may predate the redaction.
      final raw = await client
          .getOneRoomEvent(selected.id, source.eventId)
          .timeout(const Duration(seconds: 5));
      var event = Event.fromMatrixEvent(raw, selected);
      if (event.redacted) return true;
      if (event.type == EventTypes.Encrypted) {
        event = await client.encryption?.decryptRoomEvent(event) ?? event;
        if (event.type == EventTypes.Encrypted) return null;
      }
      return event.redacted;
    } catch (_) {
      return null; // 404, missing keys, transport failures are not deletion proof.
    }
  }

  @override
  Future<AudioSource> loadAudio(SourceEventRef source, Cancellation cancel) =>
      loadAudioBounded(
        source,
        cancel,
        maxBytes: transcriptionSourceMaxBytes,
        requireDeclaredSize: false,
      );

  @override
  Future<AudioSource> loadAudioBounded(
    SourceEventRef source,
    Cancellation cancel, {
    required int maxBytes,
    required bool requireDeclaredSize,
    bool manual = false,
  }) async {
    final selected = await room(source.conversation);
    cancel.check();
    final Event? stored;
    try {
      stored = await selected.getEventById(source.eventId);
    } on Exception {
      // Not in the store and the server could not be asked (network,
      // rate limit): transient. A missing event is null, not an error.
      cancel.check();
      throw const WorkerFailure('source_unavailable');
    }
    if (stored == null) throw const WorkerFailure('source_unavailable');
    if (stored.redacted) throw const WorkerFailure('source_redacted');
    // Keys that arrived after the event (backup, forward) decrypt it now;
    // without this a job waited for keys it already had, forever.
    final event = await decryptStoredEvent(client, stored);
    if (event.type == EventTypes.Encrypted) {
      // Deduplicated per session; no timeline (which would load the whole
      // room for good) and no new request on every retry.
      _requestRoomKey(selected, event);
      throw const WorkerFailure('waiting_keys');
    }
    final rejection = transcriptionSourceRejection(
      event,
      maxBytes: maxBytes,
      requireDeclaredSize: requireDeclaredSize,
      manual: manual,
    );
    if (rejection != null) throw WorkerFailure(rejection);
    // The chat's setting, also for a room the worker never loaded.
    if (await disappearing.limits(selected)) {
      throw const WorkerFailure('protected_media');
    }
    cancel.check();
    // The SDK would buffer any size; the bounded callback aborts the
    // transfer at maxBytes (the decrypted copy is the same size).
    final MatrixFile file;
    try {
      file = await event.downloadAndDecryptAttachment(
        downloadCallback: (uri) => boundedMediaDownload(
          client.httpClient,
          uri,
          accessToken: client.accessToken,
          maxBytes: maxBytes,
          cancel: cancel,
        ),
      );
    } on WorkerFailure {
      rethrow;
    } on Exception {
      // Network errors around the download (media endpoint discovery,
      // the media store): transient like the download itself.
      cancel.check();
      throw const WorkerFailure('source_unavailable');
    }
    cancel.check();
    // Redaction/protection may change while a download is in flight. Do not
    // send bytes to the decoder/provider after the source becomes unavailable.
    final afterDownload = transcriptionSourceRejection(
      event,
      manual: manual,
      maxBytes: maxBytes,
    );
    if (afterDownload != null) throw WorkerFailure(afterDownload);
    if (await disappearing.limits(selected)) {
      throw const WorkerFailure('protected_media');
    }
    if (file.bytes.lengthInBytes > maxBytes) {
      throw const WorkerFailure('source_too_large');
    }
    // No defensive copy: the decrypted bytes are handed over as they are.
    return AudioSource(file.bytes, file.mimeType);
  }

  @override
  Future<MediaFacts?> mediaFacts(SourceEventRef source) async {
    try {
      final selected = await room(source.conversation);
      final stored = await selected
          .getEventById(source.eventId)
          .timeout(const Duration(seconds: 5));
      final event = stored == null
          ? null
          : await decryptStoredEvent(client, stored);
      if (event == null || event.redacted || event.type != EventTypes.Message) {
        return null;
      }
      final info = event.infoMap;
      int? positive(Object? value) => value is int && value >= 0 ? value : null;
      return MediaFacts(
        kind: transcribableMediaKind(event.content),
        durationMs: positive(info['duration']),
        sizeBytes: positive(info['size']),
      );
    } catch (_) {
      return null;
    }
  }

  /// Voice notes, other audio, rounds and videos (also `m.file` media) are
  /// accepted; GIF-style silent loops, images and protected media are not.
  /// The transcriber extracts only 0:a:0 into metadata-free MP3; the
  /// provider never receives video. A declared size above [maxBytes] is
  /// refused; automatic jobs ([requireDeclaredSize]) also refuse media whose
  /// size is not declared, since nothing would bound the download upfront.
  /// The room state in memory is checked here; [loadAudioBounded] also
  /// asks [DisappearingTimerLookup] for rooms without it.
  static String? transcriptionSourceRejection(
    Event event, {
    int maxBytes = transcriptionSourceMaxBytes,
    bool requireDeclaredSize = false,
    bool manual = false,
  }) {
    if (event.redacted) return 'source_redacted';
    if (event.type != EventTypes.Message) return 'not_audio';
    if (!const {
      MessageTypes.Audio,
      MessageTypes.Video,
      MessageTypes.File,
    }.contains(event.messageType)) {
      return 'not_audio';
    }
    final round = RoundVideoDescriptor.fromContent(event.content);
    final policy = RoundMediaPolicy.fromContent(event.content);
    if (!policy.canTranscribe) return 'protected_media';
    if (transcribableMediaKind(event.content, manual: manual) == null) {
      return 'not_audio';
    }
    // The chat's disappearing-message setting (mautrix bridgev2 room state);
    // fail closed on anything but an explicit "off".
    if (disappearingTimerLimits(
      event.room.getState(beeperDisappearingTimerKey)?.content,
    )) {
      return 'protected_media';
    }
    if (round != null &&
        round.mimeType.isNotEmpty &&
        round.mimeType != 'video/mp4') {
      return 'invalid_round_format';
    }
    final size = event.infoMap['size'];
    if (size != null && (size is! int || size < 0)) {
      return 'invalid_media_metadata';
    }
    if (size is int && size > maxBytes) return 'source_too_large';
    if (size == null && requireDeclaredSize) {
      return 'auto_skipped_unknown_size';
    }
    return null;
  }

  @override
  Future<String> send(
    SendTarget target,
    Map<String, dynamic> content,
    String transactionId,
  ) async {
    if (!allowConversationSends) {
      throw const WorkerFailure('conversation_sends_disabled');
    }
    if (!verified) throw const WorkerFailure('device_verification_required');
    final selected = await room(target.conversation);
    if (selected.encrypted && !client.encryptionEnabled) {
      throw const WorkerFailure('encryption_unavailable');
    }
    try {
      final result = await selected.sendEvent(
        Map<String, dynamic>.from(content),
        txid: transactionId,
        type: EventTypes.Message,
        displayPendingEvent: false,
      );
      if (result == null) throw const WorkerFailure('send_unknown');
      return result;
    } on MatrixException catch (e) {
      if (e.errcode == 'M_FORBIDDEN') {
        throw const WorkerFailure('send_forbidden');
      }
      if (e.errcode == 'M_UNKNOWN_TOKEN') {
        throw const WorkerFailure('session_lost');
      }
      throw const WorkerFailure('send_unknown');
    }
  }

  @override
  Future<void> readAfterAcceptedReply(SendTarget target) async {
    if (!allowConversationSends) {
      throw const WorkerFailure('conversation_sends_disabled');
    }
    final bound = target.readUpToEventId;
    if (bound == null) return;
    final selected = await room(target.conversation);
    if (!bound.startsWith(r'$') || await selected.getEventById(bound) == null) {
      throw const WorkerFailure('invalid_read_bound');
    }
    await selected.setReadMarker(bound, mRead: bound, public: true);
  }

  @override
  Future<bool> hasRepliedSince(
    ConversationRef conversation,
    DateTime since,
  ) async {
    final selected = await room(conversation);
    final timeline = await selected.getTimeline();
    try {
      final identity = cachedOwnRemoteIdentity(client);
      return await receivedReplySince(
        SdkReminderReplyHistory(timeline),
        client.userID!,
        since,
        // Weak (DM-structure) evidence is scoped to this room.
        isOwnSender: (senderId) =>
            identity.isOwn(senderId, roomId: selected.id),
        isBot: reminderBotSenders(selected).contains,
      );
    } finally {
      timeline.cancelSubscriptions();
    }
  }
}

/// Automated senders whose messages never count as a reply to a reminder:
/// the bridge bots [room] declares in its bridge state (`bridgebot`).
Set<String> reminderBotSenders(Room room) => {
  for (final type in ownIdentityBridgeStateTypes)
    for (final state in room.states[type]?.values ?? <StrippedStateEvent>[])
      if (state.content['bridgebot'] case final String bot when bot.isNotEmpty)
        bot,
};

/// Owner identity incl. own bridge ghosts, from already-loaded room state
/// (same snapshot rules as the app's `app/lib/personal/own_sender.dart`): only
/// joined rooms, each declaration with its sender and the declared bot's
/// membership, so personal_core ignores declarations not sent by a joined
/// bridge bot.
OwnRemoteIdentity ownRemoteIdentity(Client client) {
  final rooms = <BridgeRoomSnapshot>[];
  for (final room in client.rooms) {
    if (room.isSpace || room.membership != Membership.join) continue;
    bool joined(String userId) =>
        room.getState(EventTypes.RoomMember, userId)?.content['membership'] ==
        'join';
    final bridges = <BridgeInfoSnapshot>[
      for (final type in ownIdentityBridgeStateTypes)
        for (final state in room.states[type]?.values ?? <StrippedStateEvent>[])
          ?BridgeInfoSnapshot.fromContent(
            state.content,
            senderId: state.senderId,
            isJoined: joined,
          ),
    ];
    if (bridges.isEmpty) continue;
    final shape = BridgeRoomSnapshot(
      roomId: room.id,
      bridges: bridges,
      ownerJoined: true,
      directPartnerId: room.directChatMatrixID,
    );
    final memberStates = room.states[EventTypes.RoomMember];
    if (!shape.dmShaped || memberStates == null || memberStates.length > 12) {
      rooms.add(shape);
      continue;
    }
    rooms.add(
      BridgeRoomSnapshot(
        roomId: room.id,
        bridges: bridges,
        ownerJoined: true,
        directPartnerId: shape.directPartnerId,
        joinedMembers: {
          for (final entry in memberStates.entries)
            if (entry.value.content['membership'] == 'join')
              entry.key: entry.value.content['displayname'] is String
                  ? entry.value.content['displayname'] as String
                  : null,
        },
      ),
    );
  }
  return OwnRemoteIdentity.resolve(
    accountUserId: client.userID,
    rooms: rooms,
    displaynameOf: (id) {
      for (final room in client.rooms) {
        if (room.membership != Membership.join) continue;
        final content = room.getState(EventTypes.RoomMember, id)?.content;
        if (content?['membership'] != 'join') continue;
        final name = content?['displayname'];
        if (name is String && name.trim().isNotEmpty) return name;
      }
      return null;
    },
  );
}

/// Separate from conversation source loading: dictation cannot read a contact
/// room and never depends on that room's bridge/disappearing policy.
class MatrixDictationSource implements PrivateDictationSource {
  final Client client;
  final String journalRoomId;
  MatrixDictationSource(this.client, this.journalRoomId);

  Future<Room> _journal() async {
    final room = client.getRoomById(journalRoomId);
    if (room == null ||
        !room.encrypted ||
        room.membership != Membership.join ||
        !client.encryptionEnabled ||
        room.getState(personalRoomMarker)?.content['schema'] !=
            personalSchemaVersion) {
      throw const WorkerFailure('journal_unavailable');
    }
    final members = await room.requestParticipants([
      Membership.join,
      Membership.invite,
    ]);
    if (members.isEmpty ||
        members.any((member) => member.id != client.userID)) {
      throw const WorkerFailure('journal_membership_changed');
    }
    return room;
  }

  @override
  Future<bool?> dictationRedacted(String eventId) async {
    try {
      final room = await _journal();
      final raw = await client
          .getOneRoomEvent(room.id, eventId)
          .timeout(const Duration(seconds: 10));
      final event = await decryptStoredEvent(
        client,
        Event.fromMatrixEvent(raw, room),
      );
      if (event.type == EventTypes.Encrypted) return null;
      return event.redacted;
    } catch (_) {
      return null;
    }
  }

  /// Validates decrypted metadata before the first media byte is fetched.
  static String? sourceRejection(
    Event event, {
    required String? owner,
    required String dictationId,
    required DateTime now,
  }) {
    if (event.type == EventTypes.Encrypted) return 'waiting_keys';
    if (event.redacted) return 'source_redacted';
    if (!RoundMediaPolicy.fromContent(event.content).canTranscribe ||
        disappearingTimerLimits(
          event.room.getState(beeperDisappearingTimerKey)?.content,
        )) {
      return 'protected_media';
    }
    final info = event.infoMap;
    final size = info['size'];
    final duration = info['duration'];
    if (owner == null ||
        event.senderId != owner ||
        event.type != EventTypes.Message ||
        event.messageType != MessageTypes.Audio ||
        event.content[DictationLimits.sourceMarker] != dictationId ||
        event.content['file'] is! Map ||
        size is! int ||
        size < 1 ||
        size > DictationLimits.maxBytes ||
        duration is! int ||
        duration < 1 ||
        duration > DictationLimits.maxDuration.inMilliseconds) {
      return 'invalid_dictation_source';
    }
    final age = now.difference(event.originServerTs);
    if (age > DictationLimits.sourceLifetime ||
        age < const Duration(minutes: -1)) {
      return 'dictation_source_timeout';
    }
    return null;
  }

  @override
  Future<AudioSource> loadDictation(
    String eventId,
    String dictationId,
    Cancellation cancel,
  ) async {
    final room = await _journal();
    cancel.check();
    final raw = await client
        .getOneRoomEvent(room.id, eventId)
        .timeout(const Duration(seconds: 10));
    if (raw.type != EventTypes.Encrypted) {
      throw const WorkerFailure('dictation_source_unencrypted');
    }
    final event = await decryptStoredEvent(
      client,
      Event.fromMatrixEvent(raw, room),
    );
    if (event.type == EventTypes.Encrypted) {
      throw const WorkerFailure('waiting_keys');
    }
    final rejection = sourceRejection(
      event,
      owner: client.userID,
      dictationId: dictationId,
      now: DateTime.now(),
    );
    if (rejection != null) throw WorkerFailure(rejection);
    cancel.check();
    final file = await event.downloadAndDecryptAttachment(
      downloadCallback: (uri) => boundedMediaDownload(
        client.httpClient,
        uri,
        accessToken: client.accessToken,
        maxBytes: DictationLimits.maxBytes,
        cancel: cancel,
      ),
    );
    cancel.check();
    if (file.bytes.length > DictationLimits.maxBytes) {
      throw const WorkerFailure('source_too_large');
    }
    return AudioSource(file.bytes, file.mimeType);
  }
}
