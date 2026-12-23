// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:convert';

import 'package:chatloom/config/setting_keys.dart';
import 'package:chatloom/pages/chat/message_deletion.dart';
import 'package:chatloom/personal/beeper_mute.dart';
import 'package:chatloom/personal/bridge_notices.dart';
import 'package:chatloom/personal/call_summary.dart';
import 'package:chatloom/personal/capabilities.dart';
import 'package:chatloom/personal/deleted_messages.dart';
import 'package:chatloom/personal/disappearing_state.dart';
import 'package:chatloom/personal/hidden_messages.dart';
import 'package:chatloom/personal/inbox_projection.dart';
import 'package:chatloom/personal/kept_messages.dart';
import 'package:chatloom/personal/media/voice_format.dart';
import 'package:chatloom/personal/message_preview.dart';
import 'package:chatloom/personal/own_sender.dart';
import 'package:chatloom/personal/personal_client.dart';
import 'package:chatloom/personal/privacy.dart';
import 'package:chatloom/personal/private_avatar.dart';
import 'package:chatloom/personal/ui/notion_network_adapter.dart';
import 'package:chatloom/personal/wear/watch_protocol.dart';
import 'package:chatloom/utils/app_deep_link.dart';
import 'package:crypto/crypto.dart';
import 'package:matrix/matrix.dart';
import 'package:personal_core/personal_core.dart';

/// One conversation as the watch sees it: a chat, or a merged person with
/// all its chats.
class WatchChat {
  /// `p:<group id>` or `r:<room id>`; opaque to the watch.
  final String id;

  /// The inbox entity (`person:<group id>` or the room id).
  final String entity;

  /// The room that stands for the conversation (a person's default chat).
  final Room room;
  final PersonGroup? group;

  /// The chats it shows, at least one.
  final List<Room> sources;

  const WatchChat._({
    required this.id,
    required this.entity,
    required this.room,
    required this.group,
    required this.sources,
  });

  bool get merged => group != null;

  bool owns(String? roomId) => sources.any((source) => source.id == roomId);
}

/// The phone's inbox for the watch: the same records, order, names and
/// previews as the phone's own list.
class WatchChats {
  final PersonalClient personal;
  final InboxProjection projection;

  /// A snapshot for one request; never kept across an await that can change
  /// the inbox.
  WatchChats(this.personal) : projection = InboxProjection.snapshot(personal);

  Client get client => personal.client;
  late final InboxIndex _index = projection.buildIndex(client.rooms);

  /// Conversations with something unread, like the phone's "Unread" chip.
  int get unread =>
      projection.select(_index, filter: InboxFilter.unread).length;

  WatchChat of(Room room) {
    final group = projection.groupFor(room);
    final sources = group == null
        ? const <Room>[]
        : projection.activeSourcesOf(group);
    if (group == null || sources.isEmpty) {
      return WatchChat._(
        id: 'r:${room.id}',
        entity: room.id,
        room: room,
        group: null,
        sources: [room],
      );
    }
    return WatchChat._(
      id: 'p:${group.id}',
      entity: 'person:${group.id}',
      room: sources.firstWhere(
        (source) => source.id == group.defaultRoomId,
        orElse: () => sources.first,
      ),
      group: group,
      sources: sources,
    );
  }

  /// The conversation behind [id]. A chat merged into a person since the
  /// watch learned about it is that person.
  WatchChat resolve(String id) {
    Room? room;
    if (id.startsWith('p:')) {
      final group = projection.groupById(id.substring(2));
      if (group != null) {
        room = projection.activeSourcesOf(group).firstOrNull;
      }
    } else if (id.startsWith('r:')) {
      room = client.getRoomById(id.substring(2));
    } else {
      throw WatchError.badRequest;
    }
    if (room == null || room.isSpace || PersonalPrivacy.isJournal(room)) {
      throw WatchError.notFound;
    }
    return of(room);
  }

  List<Room> select(String filter, {String query = ''}) {
    final view = switch (filter) {
      'main' => InboxFilter.inbox,
      'aside' => InboxFilter.aside,
      'requests' => InboxFilter.requests,
      'unread' => InboxFilter.unread,
      'all' => null,
      _ => throw WatchError.badRequest,
    };
    if (view != null) {
      return projection.select(_index, filter: view, query: query);
    }
    // Everything but ignored and technical chats, wherever it is filed: the
    // watch searches here and has no other way to an archived chat.
    final terms = query.toLowerCase().trim().split(RegExp(r'\s+'))
      ..removeWhere((term) => term.isEmpty);
    final records =
        _index.records.where((record) {
          if (record.technical ||
              record.metadata.ignored ||
              (record.metadata.placement ?? record.placement) ==
                  ChatPlacement.ignored) {
            return false;
          }
          final text = '${record.displayName} ${record.networks.join(' ')}'
              .toLowerCase();
          return terms.every(text.contains);
        }).toList()..sort((a, b) {
          final byTime = (b.lastActivity?.millisecondsSinceEpoch ?? 0)
              .compareTo(a.lastActivity?.millisecondsSinceEpoch ?? 0);
          return byTime != 0 ? byTime : a.entityId.compareTo(b.entityId);
        });
    return [
      for (final record in records)
        ?client.getRoomById(record.representativeRoomId),
    ];
  }

  /// [room]'s row as a protocol `Chat`. [onDisk] leaves the preview of an
  /// ephemeral chat out: the published inbox is stored on the watch.
  Future<Map<String, Object?>> row(Room room, {bool onDisk = false}) async {
    final chat = of(room);
    final record = projection.recordFor(room);
    final metadata = projection.metadataFor(room);
    final sources = chat.sources;
    final target = routed(chat);
    final canSend = target != null;
    final ephemeral = sources.any(roomMayDisappear);
    final (text, sender) = onDisk && ephemeral
        ? ('', null)
        : await preview(chat);
    final networks = notionRoomNetworks(projection, room).toList()..sort();
    return {
      'id': chat.id,
      'title': watchClip(record.displayName, 200),
      'avatar': ?avatarRef(chat),
      'networks': networks,
      'group': record.isGroup,
      'preview': text,
      'previewSender': ?sender,
      'ts': record.lastActivity?.millisecondsSinceEpoch ?? 0,
      'unread': record.unreadCount,
      // A manual flag, or messages the server does not count (a muted chat).
      'markedUnread':
          sources.any((source) => source.markedUnread) ||
          (record.unread && record.unreadCount == 0),
      'muted':
          metadata.muted ||
          sources.any(
            (source) => accountPushRuleState(source) != PushRuleState.notify,
          ),
      'pinned': metadata.isPinned,
      'canSend': canSend,
      if (canSend && chat.merged)
        'sendVia': projection.classifier.classify(target).network,
      'voice': voiceFormat(target),
      'ephemeral': ephemeral,
      'link': AppDeepLink.chat(chat.room.id),
    };
  }

  /// The inbox preview, by the phone row's rules, and who wrote it (groups
  /// and own messages). A draft is not shown: it can only be finished on the
  /// phone.
  Future<(String, String?)> preview(WatchChat chat) async {
    final room = chat.room;
    if (room.membership == Membership.invite) {
      final reason = room
          .getState(EventTypes.RoomMember, client.userID!)
          ?.content['reason'];
      return (
        reason is String && reason.trim().isNotEmpty
            ? watchClip(reason.trim(), 200)
            : room.isDirectChatForDisplay
            ? englishL10n.newChatRequest
            : englishL10n.inviteGroupChat,
        null,
      );
    }
    final last = chat.sources
        .map((source) => source.lastEvent)
        .whereType<Event>()
        .fold<Event?>(
          null,
          (best, event) =>
              best == null || event.originServerTs.isAfter(best.originServerTs)
              ? event
              : best,
        );
    if (last == null) return (englishL10n.noMessagesYet, null);
    if (HiddenMessages.hides(last)) return ('Removed for you', null);
    var event = last;
    if (isDeletedForDisplay(last) &&
        KeptMessages.of(last) == null &&
        (AppSettings.hideRedactedEvents.value ||
            MessageDeletions.isCleanup(last))) {
      Event? previous;
      try {
        previous = previousPreviewEvent(
          await client.database.getEventList(last.room, limit: 30),
          deletedId: last.eventId,
          previewTypes: client.roomPreviewLastEvents,
        );
      } catch (_) {
        // The stored timeline cannot be read: neutral words below.
      }
      if (previous == null) return (englishL10n.noRecentMessages, null);
      event = previous;
    }
    return (watchClip(personalPreviewLabel(event), 200), _previewSender(event));
  }

  String? _previewSender(Event event) {
    // These say who by themselves.
    if (isDeletedForDisplay(event) ||
        matrixCallNotice(event) != null ||
        bridgeServiceNotice(event) != null) {
      return null;
    }
    if (OwnSenderResolver.of(client).isOwnEvent(event)) return 'You';
    return personalPreviewShowsSender(event) ? senderName(event) : null;
  }

  static String senderName(Event event) =>
      watchClip(event.senderFromMemoryOrFallback.calcDisplayname(), 80);

  /// Where the next message of [chat] goes, or null when it cannot be sent:
  /// the merged composer's routing. A reply stays with the message it
  /// answers.
  Room? routed(WatchChat chat, {Event? replyTo}) {
    bool sendable(Room? room) =>
        room != null &&
        room.membership == Membership.join &&
        room.canSendDefaultMessages;
    final group = chat.group;
    if (replyTo != null) return sendable(replyTo.room) ? replyTo.room : null;
    if (group == null) return sendable(chat.room) ? chat.room : null;
    Event? recent;
    for (final source in chat.sources) {
      final event = source.lastEvent;
      if (event == null) continue;
      // An unsent own message says nothing about where the person is.
      if (event.senderId == client.userID && !event.status.isSent) continue;
      if (recent == null ||
          event.originServerTs.isAfter(recent.originServerTs)) {
        recent = event;
      }
    }
    try {
      final target = MergedSendRouter.resolve(
        group: group,
        now: DateTime.now(),
        recentEvent: recent == null
            ? null
            : MergedEvent<Object?>(
                source: personal.source(recent),
                timestamp: recent.originServerTs,
                isOutgoing: OwnSenderResolver.of(client).isOwnEvent(recent),
                value: null,
              ),
        automatic:
            projection.preferencesFor(group.id).routing ==
            PersonRouting.automatic,
        available: {
          for (final source in projection.sourcesOf(group))
            if (source.sendable) source.member,
        },
      );
      final room = client.getRoomById(target.conversation.roomId);
      if (sendable(room)) return room;
    } catch (_) {
      // No usable route: the default chat, if it takes messages.
    }
    return sendable(chat.room) ? chat.room : null;
  }

  /// How a voice message to [target] is recorded.
  static String voiceFormat(Room? target) {
    if (target == null ||
        RoomCapabilities.forFeature(BridgeFeature.voice, target).status ==
            CapabilityStatus.unavailable) {
      return 'none';
    }
    return preferOpusVoice(RoomCapabilities.declared(target)) ? 'opus' : 'aac';
  }

  /// The avatar as an opaque reference. It names the conversation, never an
  /// address; the hash makes a changed photo a new reference.
  String? avatarRef(WatchChat chat) {
    final Object source;
    if (privateAvatarShown(personal, chat.entity)) {
      source =
          personal.values[privateAvatarKey(chat.entity)]?['sha256'] ??
          'private';
    } else {
      final uri = projection.avatarFor(chat.room);
      if (uri == null || !uri.isScheme('mxc')) return null;
      source = uri;
    }
    final hash = sha256.convert(utf8.encode('$source')).toString();
    return 'a.${hash.substring(0, 10)}.'
        '${base64Url.encode(utf8.encode(chat.id)).replaceAll('=', '')}';
  }
}
