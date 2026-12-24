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
import 'package:chatloom/personal/suggestions/suggestion_service.dart';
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

typedef _Preview = ({String text, String? sender, Event? deleted});

/// A row of the watch's list as far as the phone's memory tells.
class WatchRow {
  const WatchRow(this.json, {this.deleted});

  /// A protocol `Chat`.
  final Map<String, Object?> json;

  /// The last message, when it was deleted and the preview is the one before
  /// it: only the phone's store knows that one (see [WatchChats.complete]).
  final Event? deleted;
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

  /// [room]'s row as a protocol `Chat`.
  Future<Map<String, Object?>> row(Room room) => complete(quickRow(room));

  /// [room]'s row without waiting for anything. [onDisk] leaves the preview
  /// of an ephemeral chat out: the published inbox is stored on the watch.
  WatchRow quickRow(Room room, {bool onDisk = false}) {
    final chat = of(room);
    final record = projection.recordFor(room);
    final metadata = projection.metadataFor(room);
    final sources = chat.sources;
    final target = routed(chat);
    final canSend = target != null;
    final ephemeral = sources.any(roomMayDisappear);
    final preview = onDisk && ephemeral
        ? const (text: '', sender: null, deleted: null)
        : _preview(chat);
    final networks = notionRoomNetworks(projection, room).toList()..sort();
    return WatchRow({
      'id': chat.id,
      'title': watchClip(record.displayName, 200),
      'avatar': ?avatarRef(chat),
      'networks': networks,
      'group': record.isGroup,
      'preview': preview.text,
      'previewSender': ?preview.sender,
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
      if (canSend && chat.merged) ...{
        'sendVia': projection.classifier.classify(target).network,
        'route': _routeOf(target),
      },
      'voice': voiceFormat(target),
      'ephemeral': ephemeral,
      // Only when they are off here; `hello` tells whether they exist.
      if (!suggestionsAllowed(personal, target ?? chat.room, sources))
        'suggest': false,
      'link': AppDeepLink.chat(chat.room.id),
    }, deleted: preview.deleted);
  }

  /// [row] with its preview, which may have to be read from the phone's
  /// store.
  Future<Map<String, Object?>> complete(WatchRow row) async {
    final deleted = row.deleted;
    if (deleted == null) return row.json;
    Event? previous;
    try {
      previous = previousPreviewEvent(
        await client.database.getEventList(deleted.room, limit: 30),
        deletedId: deleted.eventId,
        previewTypes: client.roomPreviewLastEvents,
      );
    } catch (_) {
      // The stored timeline cannot be read: neutral words below.
    }
    return {
      ...row.json,
      'preview': previous == null
          ? englishL10n.noRecentMessages
          : watchClip(personalPreviewLabel(previous), 200),
      'previewSender': ?(previous == null ? null : _previewSender(previous)),
    };
  }

  /// The inbox preview, by the phone row's rules, and who wrote it (groups
  /// and own messages). A draft is not shown: it can only be finished on the
  /// phone.
  _Preview _preview(WatchChat chat) {
    _Preview words(String text) => (text: text, sender: null, deleted: null);
    final room = chat.room;
    if (room.membership == Membership.invite) {
      final reason = room
          .getState(EventTypes.RoomMember, client.userID!)
          ?.content['reason'];
      return words(
        reason is String && reason.trim().isNotEmpty
            ? watchClip(reason.trim(), 200)
            : room.isDirectChatForDisplay
            ? englishL10n.newChatRequest
            : englishL10n.inviteGroupChat,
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
    if (last == null) return words(englishL10n.noMessagesYet);
    if (HiddenMessages.hides(last)) return words('Removed for you');
    if (isDeletedForDisplay(last) &&
        KeptMessages.of(last) == null &&
        (AppSettings.hideRedactedEvents.value ||
            MessageDeletions.isCleanup(last))) {
      return (text: '', sender: null, deleted: last);
    }
    return (
      text: watchClip(personalPreviewLabel(last), 200),
      sender: _previewSender(last),
      deleted: null,
    );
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

  /// The name a watch gives back to have its message go to [room]; opaque to
  /// it, like the id of a chat.
  static String _routeOf(Room room) => 'r:${room.id}';

  /// The chat of [chat] that [route] names, or null when it has none by that
  /// name (any more).
  static Room? byRoute(WatchChat chat, String route) =>
      chat.sources.where((source) => _routeOf(source) == route).firstOrNull;

  /// How a voice message to [target] is recorded.
  static String voiceFormat(Room? target) {
    if (target == null ||
        RoomCapabilities.forFeature(BridgeFeature.voice, target).status ==
            CapabilityStatus.unavailable) {
      return 'none';
    }
    return preferOpusVoice(RoomCapabilities.declared(target)) ? 'opus' : 'aac';
  }

  /// Whether the network of [target] may take a recording of [mimeType];
  /// false only when it is known to refuse it.
  static bool takesVoice(Room target, String mimeType) =>
      RoomCapabilities.forFeature(
        BridgeFeature.voice,
        target,
        media: BridgeMediaRequest(
          mimeType: mimeType,
          sizeBytes: 0,
          durationSeconds: 0,
          width: 0,
          height: 0,
        ),
      ).status !=
      CapabilityStatus.unavailable;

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
