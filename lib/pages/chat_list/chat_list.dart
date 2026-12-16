// SPDX-FileCopyrightText: 2019-Present Christian Kußowski
// SPDX-FileCopyrightText: 2019-Present Contributors to FluffyChat
//
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:async';

import 'package:chatloom/config/app_config.dart';
import 'package:chatloom/l10n/l10n.dart';
import 'package:chatloom/pages/chat/chat_timeline_preload.dart';
import 'package:chatloom/pages/chat_list/chat_actions_menu.dart';
import 'package:chatloom/pages/chat_list/chat_list_body.dart' show InboxRowMemo;
import 'package:chatloom/pages/chat_list/chat_list_item.dart'
    show notionInboxAvatar;
import 'package:chatloom/pages/chat_list/chat_list_view.dart';
import 'package:chatloom/pages/chat_list/inbox_controller.dart';
import 'package:chatloom/pages/chat_list/inbox_keyboard_navigation.dart';
import 'package:chatloom/personal/bridge_contact_search.dart'
    show BridgeDirectory;
import 'package:chatloom/personal/conversation_classification.dart';
import 'package:chatloom/personal/conversation_shortcuts.dart';
import 'package:chatloom/personal/hidden_messages.dart';
import 'package:chatloom/personal/inbox_projection.dart';
import 'package:chatloom/personal/kept_messages.dart';
import 'package:chatloom/personal/matrix_error_text.dart';
import 'package:chatloom/personal/message_notification.dart'
    show personalAppLockConfigured;
import 'package:chatloom/personal/network_chat_actions.dart';
import 'package:chatloom/personal/person_merge.dart';
import 'package:chatloom/personal/person_route.dart';
import 'package:chatloom/personal/personal_client.dart';
import 'package:chatloom/personal/personal_search_page.dart';
import 'package:chatloom/personal/privacy.dart';
import 'package:chatloom/personal/push_rule_mirror.dart';
import 'package:chatloom/personal/read_targets.dart';
import 'package:chatloom/personal/seen_positions.dart';
import 'package:chatloom/personal/share/share_intake.dart';
import 'package:chatloom/personal/ui/chat_preferences_page.dart';
import 'package:chatloom/personal/ui/forward_sheet.dart';
import 'package:chatloom/personal/ui/merge_picker_sheet.dart';
import 'package:chatloom/personal/ui/network_action_flows.dart';
import 'package:chatloom/personal/ui/notion_network_adapter.dart';
import 'package:chatloom/personal/ui/notion_network_filter.dart';
import 'package:chatloom/personal/ui/notion_search_page.dart';
import 'package:chatloom/personal/ui/person_sheets.dart'
    show showPersonNotificationsSheet;
import 'package:chatloom/personal/view_once_openings.dart';
import 'package:chatloom/ui/notion/metadata_actions.dart';
import 'package:chatloom/ui/notion/notion.dart';
import 'package:chatloom/utils/error_reporter.dart';
import 'package:chatloom/utils/localized_exception_extension.dart'
    show ExceptionContext;
import 'package:chatloom/utils/macos_desktop.dart';
import 'package:chatloom/utils/owned_async_wait.dart';
import 'package:chatloom/utils/platform_infos.dart';
import 'package:chatloom/utils/show_update_snackbar.dart';
import 'package:chatloom/widgets/future_loading_dialog.dart';
import 'package:collection/collection.dart';
import 'package:flutter/services.dart';
import 'package:flutter_shortcuts_new/flutter_shortcuts_new.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';
import 'package:personal_core/personal_core.dart'
    show ChatPlacement, PersonGroup;
import 'package:receive_sharing_intent/receive_sharing_intent.dart';

import '../../config/setting_keys.dart';
import '../../utils/url_launcher.dart';
import '../../widgets/matrix.dart';

enum ActiveFilter { allChats, unread, groups, messages }

/// The long-press menu of an inbox row, in order (Telegram, Messenger):
/// Mark as read/unread, Pin/Unpin, Move down/up (an unread chat only),
/// Mute…/Unmute, Archive/Unarchive, Merge…
/// (Unmerge on a merged person), Move to Aside/Inbox, Ignore/Restore.
/// Notification settings are the last row of the Mute menu. Disabled entries
/// explain themselves by staying visible (private sync not ready, a change awaiting
/// acknowledgement, a network group that cannot merge).
List<ChatMenuItem<ChatMenuAction>> chatMenuItems(
  PersonalClient owner,
  Room room, {
  required String pinLabel,
  required String unpinLabel,
}) {
  final projection = InboxProjection(owner);
  final entity = projection.entityFor(room);
  final group = projection.groupFor(room);
  final joined = room.membership == Membership.join;
  final metadata = projection.metadataFor(room);
  final pinned = metadata.isPinned;
  final ignored = projection.placementFor(room) == ChatPlacement.ignored;
  final aside = projection.placementFor(room) == ChatPlacement.aside;
  final unread = inboxSources(owner, room).any(personalRoomUnread);
  final canWrite = joined && canEditChatPreferences(owner, 'org:$entity');
  // Only a chat the unread rule raises (unread, unmuted, unpinned) can move
  // down; a moved one offers to move back up until its next message.
  final movable = unread && !pinned && !metadata.muted;
  final movedDown = movable && projection.recordFor(room).movedDown;
  final canMove =
      joined &&
      owner.ready &&
      !owner.conflicts.containsKey(InboxProjection.movedDownKey(entity));
  return [
    unread
        ? ChatMenuItem(
            ChatMenuAction.read,
            Icons.mark_chat_read_outlined,
            'Mark as read',
            enabled: joined,
          )
        : ChatMenuItem(
            ChatMenuAction.unread,
            Icons.mark_chat_unread_outlined,
            'Mark as unread',
            enabled: joined,
          ),
    ChatMenuItem(
      ChatMenuAction.pin,
      pinned ? Icons.push_pin : Icons.push_pin_outlined,
      pinned ? unpinLabel : pinLabel,
      enabled: joined && NotionMetadataActions.canEdit(owner, entity),
    ),
    if (movable)
      movedDown
          ? ChatMenuItem(
              ChatMenuAction.moveUp,
              Icons.vertical_align_top,
              'Move up',
              enabled: canMove,
            )
          : ChatMenuItem(
              ChatMenuAction.moveDown,
              Icons.low_priority,
              'Move down',
              enabled: canMove && projection.moveDownActivity(room) != null,
            ),
    metadata.muted
        ? ChatMenuItem(
            ChatMenuAction.unmute,
            Icons.notifications_active_outlined,
            'Unmute',
            enabled: canWrite,
          )
        : ChatMenuItem(
            ChatMenuAction.mute,
            Icons.notifications_off_outlined,
            'Mute…',
            enabled: joined,
          ),
    metadata.archived
        ? ChatMenuItem(
            ChatMenuAction.unarchive,
            Icons.unarchive_outlined,
            'Unarchive',
            enabled: canWrite,
          )
        : ChatMenuItem(
            ChatMenuAction.archive,
            Icons.archive_outlined,
            'Archive',
            enabled: canWrite && !ignored,
          ),
    if (group != null)
      ChatMenuItem(
        ChatMenuAction.unmerge,
        Icons.call_split,
        'Unmerge',
        enabled: owner.ready,
      )
    else
      ChatMenuItem(
        ChatMenuAction.merge,
        Icons.call_merge,
        'Merge…',
        enabled: owner.ready && InboxProjection.mergeable(room),
      ),
    ChatMenuItem(
      ChatMenuAction.aside,
      aside ? Icons.inbox_outlined : Icons.move_to_inbox_outlined,
      aside ? 'Move to Inbox' : 'Move to Aside',
      enabled: canWrite,
    ),
    ChatMenuItem(
      ChatMenuAction.ignore,
      ignored ? Icons.visibility_outlined : Icons.visibility_off_outlined,
      ignored ? 'Restore chat' : 'Ignore chat',
      enabled: canWrite,
    ),
    // On the network itself, only where its bridge declares it (FX-01); a
    // merged person has several chats and is deleted per source instead.
    if (group == null && joined && NetworkChatFeatures.of(room).deleteChat)
      const ChatMenuItem(
        ChatMenuAction.deleteChat,
        Icons.delete_outline,
        'Delete chat…',
        destructive: true,
      ),
  ];
}

/// The source rooms of [room]'s inbox row: every room of a merged person,
/// otherwise the room itself.
List<Room> inboxSources(PersonalClient owner, Room room) {
  final group = InboxProjection(owner).groupFor(room);
  if (group == null) return [room];
  final rooms = group.members
      .map((member) => owner.client.getRoomById(member.roomId))
      .whereType<Room>()
      .toList();
  return rooms.isEmpty ? [room] : rooms;
}

/// Marks [room]'s inbox row read without opening it: each unread source
/// gets a manual read marker through the privacy filter (the same rule as
/// the chat's own "Mark as read": incognito allows an explicit action, the
/// receipt is public only when public receipts are on) and loses a manual
/// unread flag (room account data, no receipt). [privateReceipt] keeps the
/// receipt private whatever the receipt setting says (bulk "Mark all as
/// read" under incognito, FX-17).
Future<void> markInboxRowRead(
  PersonalClient owner,
  Room room, {
  bool privateReceipt = false,
}) async {
  for (final source in inboxSources(owner, room)) {
    if (source.membership != Membership.join || !personalRoomUnread(source)) {
      continue;
    }
    // A chat ChatLoom silences on the server has no count (push_rule_mirror).
    // A counted chat needs its newest event of any kind: a reaction to the
    // user's message counts but never becomes the preview.
    final id = source.notificationCount > 0
        ? await newestServerEventId(source)
        : chatLoomSilencedUnread(source)
        ? source.lastEvent?.eventId
        : null;
    if (id != null) {
      await PersonalPrivacy.markRead(
        source,
        id,
        manual: true,
        privateReceipt: privateReceipt,
      );
    }
    if (source.markedUnread) await source.markUnread(false);
  }
}

/// The cutoff of a "Move down" made now: the later of the row's newest
/// synced message and this device's clock. A device whose sync lags behind
/// the server (or a merged person whose newest source differs per device)
/// must not write a cutoff older than messages the other devices already
/// show, or the row stays raised there. Only messages the server receives
/// after the tap raise the row again.
DateTime moveDownCutoff(DateTime activity, {DateTime? now}) {
  final clock = now ?? DateTime.now();
  return clock.isAfter(activity) ? clock : activity;
}

/// "Move down" of an unread inbox row: it sorts by time among the read
/// chats until a message newer than [activity] (its cutoff, see
/// [moveDownCutoff]) arrives. Private synced metadata only: the chat stays unread and no
/// receipt or read marker is sent. `at` is when the user asked ([at],
/// default now): when two devices change the same row, the later request
/// wins everywhere (`PersonalReplica.movedDownTime`), whichever reaches the
/// background service last.
Future<void> moveInboxRowDown(
  PersonalClient owner,
  String entity,
  DateTime activity, {
  DateTime? at,
}) => owner.put(InboxProjection.movedDownKey(entity), {
  'until': activity.millisecondsSinceEpoch,
  'at': (at ?? DateTime.now()).millisecondsSinceEpoch,
});

/// Device-local marker of [repairStaleMovedDown] (once per account).
const movedDownRepairKey = 'moved-down-repair-v1';

/// One-time repair of "Move down" changes written before [moveDownCutoff]
/// existed. Those stored the newest message this device knew; when it lagged
/// behind the server, devices that had a newer message kept the row raised.
///
/// Call it right after a sync, so this device knows what the server has.
/// Each unread row that this device moved down itself and that is still
/// moved down here gets the cutoff `now`: no newer message exists, so none
/// is buried. Rows a newer message already raised are left alone. The
/// rewrite keeps the original request time, so it never outranks a later
/// change from another device. "Move down" conflicts left by older versions
/// are settled when the replica loads (the later request wins). Runs once
/// per account; returns the rows rewritten.
Future<int> repairStaleMovedDown(
  PersonalClient owner,
  Iterable<Room> rooms, {
  DateTime? now,
}) async {
  if (!owner.ready) return 0;
  if (await owner.readLocalRecord(movedDownRepairKey) != null) return 0;
  final clock = now ?? DateTime.now();
  final projection = InboxProjection(owner);
  final seen = <String>{};
  var repaired = 0;
  for (final room in rooms) {
    if (room.membership != Membership.join) continue;
    final entity = projection.entityFor(room);
    if (!seen.add(entity)) continue;
    final key = InboxProjection.movedDownKey(entity);
    final until = owner.values[key]?['until'];
    if (until is! int || until <= 0 || until >= clock.millisecondsSinceEpoch) {
      continue;
    }
    if (!owner.wroteCurrent(key) ||
        owner.pending.values.any((op) => op.entityId == key) ||
        owner.conflicts.containsKey(key) ||
        !inboxSources(owner, room).any(personalRoomUnread)) {
      continue;
    }
    final activity = projection.moveDownActivity(room);
    if (activity == null || activity.millisecondsSinceEpoch > until) continue;
    final asked = owner.values[key]?['at'];
    await moveInboxRowDown(
      owner,
      entity,
      clock,
      at: DateTime.fromMillisecondsSinceEpoch(asked is int ? asked : until),
    );
    repaired++;
  }
  await owner.writeLocalRecord(movedDownRepairKey, {
    'at': clock.millisecondsSinceEpoch,
    'repaired': repaired,
  });
  return repaired;
}

/// Takes [entity] back into the unread-on-top group ("Move up"). An
/// `until` of 0 is written instead of a delete because a staged delete
/// shows only after the worker acknowledges it; `at` as for
/// [moveInboxRowDown].
Future<void> moveInboxRowUp(PersonalClient owner, String entity) => owner.put(
  InboxProjection.movedDownKey(entity),
  {'until': 0, 'at': DateTime.now().millisecondsSinceEpoch},
);

/// Snackbar text after a "Move down" or "Move up" made on a device the
/// background service ignores: the change stays on this device until
/// another device approves it (Settings › Private sync). Null otherwise.
String? movedDownLocalOnlyNotice(PersonalClient owner, {required bool down}) =>
    owner.workerIgnoresThisDevice
    ? '${down ? 'Moved down' : 'Moved up'} on this device only. Approve it '
          'in Settings › Private sync to sync it.'
    : null;

/// Forgets a "Move down" of [entity] when the user marks it unread or pins
/// it. Best effort: without private sync the next message raises it anyway.
Future<void> clearInboxMovedDown(PersonalClient owner, String entity) async {
  final until = owner.values[InboxProjection.movedDownKey(entity)]?['until'];
  if (until is! int || until <= 0 || !owner.ready) return;
  try {
    await moveInboxRowUp(owner, entity);
  } catch (_) {}
}

/// Marks [room]'s inbox row unread (Telegram's dot): the manual-unread flag
/// on one source (a merged person's default chat), never a receipt. A
/// "Move down" of the row is forgotten, so it rises with the unread chats.
Future<void> markInboxRowUnread(PersonalClient owner, Room room) async {
  final projection = InboxProjection(owner);
  final group = projection.groupFor(room);
  final target =
      (group == null ? null : owner.client.getRoomById(group.defaultRoomId)) ??
      room;
  await target.markUnread(true);
  await clearInboxMovedDown(owner, projection.entityFor(room));
}

/// Human end of a timed mute for the confirmation ("for 1 hour").
String muteLabel(MuteChoice choice) => switch (choice) {
  MuteChoice.hour => 'Muted for 1 hour',
  MuteChoice.eightHours => 'Muted for 8 hours',
  MuteChoice.week => 'Muted for 1 week',
  MuteChoice.always || MuteChoice.settings => 'Muted',
};

class ChatList extends StatefulWidget {
  final String? activeChat;

  /// Person group whose merged chat (or one of its source chats) is open in
  /// the side column; its inbox row is shown as selected.
  final String? activeGroup;

  const ChatList({super.key, required this.activeChat, this.activeGroup});

  @override
  ChatListController createState() => ChatListController();
}

class ChatListController extends State<ChatList> with TickerProviderStateMixin {
  static ChatListController? _shortcutOwner;
  bool _searchOpen = false;
  OwnedAsyncWait? _firstSyncWait;
  int _firstSyncGeneration = 0;

  StreamSubscription? _intentDataStreamSubscription;

  StreamSubscription? _intentFileStreamSubscription;

  late ActiveFilter activeFilter;

  Future<void> onChatTap(Room room) async {
    final group = InboxProjection(personal).groupFor(room);
    if (group != null) {
      context.go(personChatLocation(group.id));
      return;
    }

    final l10n = L10n.of(context);
    final scaffoldMessenger = ScaffoldMessenger.of(context);
    if (room.membership == Membership.invite) {
      final joinResult = await showFutureLoadingDialog(
        context: context,
        future: () async {
          final waitForRoom = room.client.waitForRoomInSync(
            room.id,
            join: true,
          );
          await room.join();
          await waitForRoom;
        },
        exceptionContext: ExceptionContext.joinRoom,
      );
      if (joinResult.error != null) return;
    }
    if (!mounted) return;

    if (room.membership == Membership.ban) {
      scaffoldMessenger.showSnackBar(
        SnackBar(content: Text(l10n.youHaveBeenBannedFromThisChat)),
      );
      return;
    }

    if (room.isSpace) {
      return; // Spaces are not part of the ChatLoom UI.
    }

    // Telegram: the chat slides in with its messages already there.
    await ChatTimelinePreload.warm(room);
    if (!mounted) return;
    context.go('/rooms/${room.id}');
  }

  bool Function(Room) getRoomFilterByActiveFilter(ActiveFilter activeFilter) {
    switch (activeFilter) {
      case ActiveFilter.allChats:
        return (room) => true;
      case ActiveFilter.messages:
        return (room) => !room.isSpace && room.isDirectChatForDisplay;
      case ActiveFilter.groups:
        return (room) => !room.isSpace && !room.isDirectChatForDisplay;
      case ActiveFilter.unread:
        return (room) => room.isUnreadOrInvited;
    }
  }

  final _personalViews = <String, (InboxFilter, String?)>{};
  InboxFilter get personalFilter =>
      _personalViews[inboxAccountKey]?.$1 ?? InboxFilter.inbox;
  set personalFilter(InboxFilter filter) =>
      _personalViews[inboxAccountKey] = (filter, personalLabel);
  String? get personalLabel => _personalViews[inboxAccountKey]?.$2;
  set personalLabel(String? label) =>
      _personalViews[inboxAccountKey] = (personalFilter, label);
  PersonalClient get personal => PersonalClient.of(Matrix.of(context).client);
  void setPersonalFilter(InboxFilter filter, String? label) => setState(() {
    personalFilter = filter;
    personalLabel = label;
    activeFilter = ActiveFilter.allChats;
  });
  final networkSelections = NotionAccountNetworkSelection();
  String get inboxAccountKey =>
      '${Matrix.of(context).client.clientName}:${Matrix.of(context).client.userID}';
  String? get selectedNetwork {
    final saved = networkSelections.forAccount(inboxAccountKey);
    if (saved == null) return null;
    final canonical =
        canonicalNetwork(saved) ?? (saved == 'other' ? saved : null);
    return availableNetworks.contains(canonical) ? canonical : null;
  }

  void setNetwork(String? network) => setState(() {
    networkSelections.select(inboxAccountKey, network);
  });

  InboxController? _inbox;
  bool _inboxVisible = true;

  /// Built inbox rows reused across publishes (see [InboxRowMemo]).
  final rowMemo = InboxRowMemo();

  /// Rows (by inbox entity) that a merge, unmerge or undo just produced:
  /// each flashes once so the eye finds where the chats went (Telegram
  /// animates such moves; the inbox does not reorder with motion).
  final Map<String, int> _rowFlashes = {};
  final Set<String> _freshFlashes = {};

  /// Flash counter of [entity]; a change replays the row highlight.
  int rowFlash(String entity) => _rowFlashes[entity] ?? 0;

  /// True once for a row created by such a change, so it flashes when it
  /// first mounts (it has no earlier state to compare with).
  bool takeFreshFlash(String entity) => _freshFlashes.remove(entity);

  void _flashRows(Iterable<String> entities) {
    for (final entity in entities) {
      _rowFlashes[entity] = rowFlash(entity) + 1;
      _freshFlashes.add(entity);
    }
  }

  static Iterable<String> _sourceEntities(PersonGroup group) =>
      group.members.map((member) => member.roomId);

  /// Cached inbox of the active account; recreated when the account changes.
  InboxController get inbox {
    final client = Matrix.of(context).client;
    final personal = PersonalClient.of(client);
    final current = _inbox;
    if (current != null &&
        identical(current.client, client) &&
        identical(current.personal, personal)) {
      return current;
    }
    if (current != null) {
      // Listeners rebuild onto the new controller first; release afterwards.
      current.detach();
      WidgetsBinding.instance.addPostFrameCallback((_) => current.dispose());
    }
    _selectionKey = null;
    rowMemo.clear();
    return _inbox =
        InboxController(client, personal, localReady: loadLocalInbox(client))
          ..active = _inboxVisible
          ..addListener(_offerShortcuts);
  }

  final _shortcuts = ConversationShortcutPublisher();
  DateTime? _shortcutsCheckedAt;

  /// Android launcher shortcuts for the newest chats (FT-21), checked at most
  /// once a minute and published at most every few minutes; none while the
  /// app lock is set or notification previews are off.
  void _offerShortcuts() {
    if (!PlatformInfos.isAndroid || !mounted) return;
    final inbox = _inbox;
    if (inbox == null || inbox.loading) return;
    final now = DateTime.now();
    final checked = _shortcutsCheckedAt;
    if (checked != null && now.difference(checked) < _shortcutCheckInterval) {
      return;
    }
    _shortcutsCheckedAt = now;
    final top = topConversationShortcuts(inbox.projection, inbox.index);
    personalAppLockConfigured().then((locked) {
      if (!mounted || !identical(_inbox, inbox)) return;
      _shortcuts.offer(
        top,
        allowed: !locked && AppSettings.personalNotificationPreviews.value,
      );
    }, onError: (Object _) {});
  }

  static const _shortcutCheckInterval = Duration(minutes: 1);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Covered by a chat (mobile) → stop recomputing; refresh once on return.
    _inboxVisible = ModalRoute.isCurrentOf(context) ?? true;
    _inbox?.active = _inboxVisible;
  }

  /// Networks of non-technical chats (computed once per inbox change).
  List<String> get availableNetworks => inbox.networks;

  Object? _selectionKey;
  List<Room> _selection = const [];

  /// View selections computed (row list and chip counts); performance tests.
  @visibleForTesting
  int debugSelections = 0;

  /// Visible rooms for the current view, search, network settings.
  /// Selection runs over cached records and is memoised until the inbox or
  /// one of the inputs changes.
  List<Room> filterRooms() {
    final inbox = this.inbox;
    final network = selectedNetwork;
    final key = (
      inbox,
      // The legacy room filters read live room state; the private views
      // only read inbox records (see [InboxController.selectionGeneration]).
      activeFilter == ActiveFilter.allChats
          ? inbox.selectionGeneration
          : inbox.generation,
      personalFilter,
      personalLabel,
      activeFilter,
      network,
    );
    if (key == _selectionKey) return _selection;
    debugSelections++;
    final index = inbox.index;
    final roomFilter = getRoomFilterByActiveFilter(activeFilter);
    _selection = inbox.projection
        .select(index, filter: personalFilter)
        .where(roomFilter)
        .where(
          (room) =>
              network == null ||
              notionMatchesNetwork(
                index.recordFor(room)?.networks ??
                    notionRoomNetworks(inbox.projection, room),
                network,
              ),
        )
        .toList(growable: false);
    _selectionKey = key;
    return _selection;
  }

  /// Opens the full-screen search: chats, people on the connected networks
  /// and recent messages. It is also where new chats start (Telegram,
  /// Messenger); the app never searches the Matrix directory.
  void openSearch() {
    if (!mounted || !PersonalPrivacy.surfaceUnlocked || _searchOpen) return;
    _searchOpen = true;
    final client = Matrix.of(context).client;
    final navigator = Navigator.of(context);
    navigator
        .push(
          MaterialPageRoute<void>(
            builder: (_) => NotionSearchPage(
              personal: personal,
              inbox: inbox,
              directory: BridgeDirectory.of(client),
              onOpenRoom: onChatTap,
              onOpenMessage: openMessage,
              onSearchHistory: (query) => navigator.push(
                MaterialPageRoute<void>(
                  builder: (_) => PersonalSearchPage(
                    personal: personal,
                    initialQuery: query,
                  ),
                ),
              ),
              onSelectView: (view) => setPersonalFilter(view, null),
            ),
          ),
        )
        .whenComplete(() => _searchOpen = false);
  }

  /// Opens [room] at [eventId] (a search hit); a merged person's source
  /// event opens in the person chat.
  void openMessage(Room room, String eventId) {
    final group = InboxProjection(personal).groupFor(room);
    if (group != null) {
      context.go(
        personChatLocation(group.id, sourceRoomId: room.id, eventId: eventId),
      );
      return;
    }
    context.go(
      Uri(
        path: '/rooms/${room.id}',
        queryParameters: {'event': eventId},
      ).toString(),
    );
  }

  final ScrollController scrollController = ScrollController();
  String? get activeChat => widget.activeChat;
  String? get activeGroup => widget.activeGroup;

  /// A share from another app: the picker opens once the saved inbox is
  /// restored (merged persons known, names loaded), also when the share
  /// itself started the app. A replayed launch share is handled once
  /// ([ShareIntentGate]); a new share is always handled.
  Future<void> _processIncomingSharedMedia(
    List<SharedMediaFile> files, {
    bool initial = false,
  }) async {
    if (!mounted || files.isEmpty) return;
    if (initial) {
      // Consumed: a rebuilt inbox must not offer the launch share again.
      unawaited(
        ReceiveSharingIntent.instance.reset().then<void>(
          (_) {},
          onError: (Object _) {},
        ),
      );
    }
    if (!ShareIntentGate.instance.admit(files, initial: initial)) return;
    final items = await shareItemsFromIntent(
      files,
      deepLinkPrefix: AppConfig.deepLinkPrefix,
    );
    if (items == null || !mounted) return;
    final client = Matrix.of(context).client;
    await _shareReady(client);
    if (!mounted || !identical(Matrix.of(context).client, client)) return;
    await showForwardSheet(context, title: 'Share', items: items);
  }

  /// Rooms, account data and the private store restored from this device
  /// (bounded: a slow disk still opens the picker).
  static Future<void> _shareReady(Client client) =>
      Future.wait<void>([
            ?client.roomsLoading,
            ?client.accountDataLoading,
            PersonalClient.of(client).loadLocal(),
          ])
          .timeout(const Duration(seconds: 8))
          .then<void>((_) {}, onError: (Object _) {});

  void _initReceiveSharingIntent() {
    if (!PlatformInfos.isMobile) return;

    // For sharing images coming from outside the app while the app is in the memory
    _intentFileStreamSubscription = ReceiveSharingIntent.instance
        .getMediaStream()
        .listen(
          (files) => unawaited(_processIncomingSharedMedia(files)),
          onError: (Object _) {},
        );

    // For sharing images coming from outside the app while the app is closed
    ReceiveSharingIntent.instance.getInitialMedia().then(
      (files) => _processIncomingSharedMedia(files, initial: true),
      onError: (Object _) {},
    );

    if (PlatformInfos.isAndroid) {
      unawaited(bindLauncherShortcuts());
    }
  }

  // The plugin stores this tear-off in a process-wide MethodChannel. It must
  // never capture a widget; dispose releases the separately held owner.
  static void _dispatchShortcut(String action) {
    final owner = _shortcutOwner;
    if (owner == null || !owner.mounted) return;
    owner.onLauncherShortcut(action);
  }

  @protected
  void onLauncherShortcut(String action) {
    final entity = conversationShortcutEntity(action);
    if (entity == null) {
      UrlLauncher(context, action).launchUrl();
      return;
    }
    // A conversation shortcut (FT-21): a merged person or one chat of the
    // current account; a shortcut of a chat that is gone does nothing.
    if (!PersonalPrivacy.surfaceUnlocked) return;
    if (entity.startsWith('person:')) {
      context.go(personChatLocation(entity.substring('person:'.length)));
      return;
    }
    final room = Matrix.of(context).client.getRoomById(entity);
    if (room != null && room.membership == Membership.join) {
      unawaited(onChatTap(room));
    }
  }

  @protected
  Future<void> bindLauncherShortcuts() async {
    if (!mounted) return;
    _shortcutOwner = this;
    final shortcuts = FlutterShortcuts();
    await shortcuts.initialize();
    if (!mounted || !identical(_shortcutOwner, this)) return;
    await shortcuts.listenAction(_dispatchShortcut);
  }

  void retryLocalInbox() {
    final client = Matrix.of(context).client;
    inbox.retryLocal(() => loadLocalInbox(client));
  }

  @protected
  Future<void> loadLocalInbox(Client client) async {
    await PersonalClient.of(client).loadLocal();
    // Local preview privacy must not wait for journal networking. Apply
    // hidden/kept records before publishing the first usable inbox.
    await Future.wait([
      HiddenMessages.instance.ensureLoaded(client, requireSuccess: true),
      KeptMessages.instance.ensureLoaded(client, requireSuccess: true),
    ]);
    SeenPositions.instance.load(client);
    ViewOnceOpenings.instance.load(client);
  }

  void _loadAccountInbox(Client client) {
    // The inbox controller owns local readiness; journal networking can
    // complete independently and reports problems through inbox health.
    PersonalClient.of(client)
        .load()
        .then((_) {
          if (mounted && Matrix.of(context).client == client) setState(() {});
        })
        .catchError((Object error, StackTrace stack) {
          if (!mounted || Matrix.of(context).client != client) return;
          ErrorReporter(
            context,
            'Unable to load personal inbox',
          ).onErrorCallback(error, stack);
        });
  }

  @override
  void initState() {
    if (PlatformInfos.isMacOS) {
      MacDesktopCommands.bindInbox(this, inboxKeyboardCommands(this));
    }
    _initReceiveSharingIntent();

    waitForInitialSync();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (mounted) {
        Matrix.of(context).backgroundPush?.setupPush(context);
        UpdateNotifier.showUpdateDialog(context);
      }

      // Workaround for system UI overlay style not applied on app start
      SystemChrome.setSystemUIOverlayStyle(
        Theme.of(context).appBarTheme.systemOverlayStyle!,
      );
    });

    // Tags are not shown in the inbox; a saved tag filter falls back to all
    // chats. Room tags themselves are never changed here.
    activeFilter =
        ActiveFilter.values.singleWhereOrNull(
          (filter) => AppSettings.chatFilter.value == filter.name,
        ) ??
        ActiveFilter.allChats;

    _processPushHelperCrashReport();

    super.initState();
    _loadAccountInbox(Matrix.of(context).client);
  }

  @override
  void dispose() {
    MacDesktopCommands.unbindSearch(this);
    _cancelFirstSyncWait();
    _movedDownRepair?.cancel();
    if (identical(_shortcutOwner, this)) _shortcutOwner = null;
    _intentDataStreamSubscription?.cancel();
    _intentFileStreamSubscription?.cancel();
    scrollController.dispose();
    _inbox?.dispose();
    _inbox = null;
    super.dispose();
  }

  void _processPushHelperCrashReport() {
    final store = Matrix.of(context).store;
    final report = store.getStringList(AppConfig.pushHelperCrashReportKey);
    if (report == null) return;
    store.remove(AppConfig.pushHelperCrashReportKey);
    if (report.length < 2) return;
    // A past background crash is not something to answer at launch.
    logBackgroundError(
      'push_helper_crash',
      report.first,
      StackTrace.fromString(report.last),
    );
  }

  /// Long-press menu of an inbox row (see [chatMenuItems]). Every change
  /// applies at once without a loader; reversible ones offer Undo, a
  /// failure is explained in a snackbar. Leave, block, tags, spaces and low
  /// priority are intentionally not offered here.
  Future<void> chatContextAction(Room room, BuildContext posContext) async {
    final owner = personal;
    final account = inboxAccountKey;
    final box = posContext.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return;
    final anchor = box.localToGlobal(Offset.zero) & box.size;
    final projection = InboxProjection(owner);
    final l10n = L10n.of(context);
    final title = projection.displayName(room);
    Widget avatar() => notionInboxAvatar(
      owner,
      InboxProjection(owner),
      room,
      size: NotionSize.avatarSm,
    );
    final action = await showChatActionsMenu(
      posContext,
      anchor: anchor,
      title: title,
      avatar: avatar(),
      items: chatMenuItems(
        owner,
        room,
        pinLabel: l10n.pin,
        unpinLabel: l10n.unpin,
      ),
    );
    if (action == null || !mounted) return;
    if (!_sameInbox(owner, account) || !identical(room.client, owner.client)) {
      return;
    }
    String entity() => InboxProjection(owner).entityFor(room);

    switch (action) {
      case ChatMenuAction.read:
      case ChatMenuAction.unread:
        applyRowAction(room, action, owner: owner, account: account);
        return;
      case ChatMenuAction.pin:
      case ChatMenuAction.moveDown:
      case ChatMenuAction.moveUp:
        applyRowAction(room, action, owner: owner, account: account);
        return;
      case ChatMenuAction.mute:
        final choice = await showChatActionsMenu<MuteChoice>(
          posContext.mounted ? posContext : context,
          anchor: anchor,
          title: title,
          avatar: avatar(),
          haptic: false,
          items: muteMenuItems(
            canMute: canEditChatPreferences(owner, 'org:${entity()}'),
          ),
        );
        if (choice == null || !mounted || !_sameInbox(owner, account)) return;
        if (choice == MuteChoice.settings) {
          await _openNotificationSettings(owner, room);
          return;
        }
        final target = entity();
        final duration = choice.duration;
        _runChange(
          owner,
          account,
          () => NotionMetadataActions.setMuted(
            owner,
            target,
            muted: true,
            until: duration == null ? null : DateTime.now().add(duration),
          ),
          failure: 'Couldn’t mute the chat. Check private sync and try again.',
          done: muteLabel(choice),
          undo: () =>
              NotionMetadataActions.setMuted(owner, target, muted: false),
        );
        return;
      case ChatMenuAction.unmute:
        _runChange(
          owner,
          account,
          () => NotionMetadataActions.setMuted(owner, entity(), muted: false),
          failure:
              'Couldn’t unmute the chat. Check private sync and try again.',
        );
        return;
      case ChatMenuAction.archive:
      case ChatMenuAction.unarchive:
        applyRowAction(room, action, owner: owner, account: account);
        return;
      case ChatMenuAction.merge:
        await mergeFrom(room);
        return;
      case ChatMenuAction.unmerge:
        final current = InboxProjection(owner).groupFor(room);
        if (current != null) await _unmerge(current);
        return;
      case ChatMenuAction.notifications:
        await _openNotificationSettings(owner, room);
        return;
      case ChatMenuAction.deleteChat:
        // The row hides itself while the network deletes the chat
        // (InboxController listens to NetworkChatActions).
        await deleteNetworkChatFlow(
          context,
          room,
          name: title,
          fromRequest: isMessageRequest(room),
        );
        return;
      case ChatMenuAction.ignore:
        final target = entity();
        if (!canEditChatPreferences(owner, 'org:$target')) return;
        final projection = InboxProjection(owner);
        final metadata = projection.metadataFor(room);
        final ignored = projection.placementFor(room) == ChatPlacement.ignored;
        final kind = projection.classifier.classify(room);
        final updated = ignored
            ? metadata.restoreIgnored(
                inheritedIgnored:
                    kind.isGroup &&
                    projection
                            .networkPreferences(kind.network)
                            .groupPlacement ==
                        ChatPlacement.ignored,
              )
            : metadata.setIgnored(true);
        final previous = owner.values['org:$target'];
        Future<void> write(Map<String, dynamic> value) =>
            owner.put('org:$target', value);
        _runChange(
          owner,
          account,
          () => write(
            {...?previous, ...updated.toJson()}.cast<String, dynamic>(),
          ),
          failure: ignored
              ? 'Couldn’t restore the chat. Check private sync and try again.'
              : 'Couldn’t ignore the chat. Check private sync and try again.',
          done: ignored ? null : 'Chat ignored',
          undo: ignored
              ? null
              : () => write(
                  {
                    ...?owner.values['org:$target'],
                    ...InboxProjection(owner)
                        .metadataForEntity(target)
                        .restoreIgnored(
                          inheritedIgnored:
                              kind.isGroup &&
                              projection
                                      .networkPreferences(kind.network)
                                      .groupPlacement ==
                                  ChatPlacement.ignored,
                        )
                        .toJson(),
                  }.cast<String, dynamic>(),
                ),
        );
        return;
      case ChatMenuAction.aside:
        final projection = InboxProjection(owner);
        final target = projection.entityFor(room);
        if (!canEditChatPreferences(owner, 'org:$target')) return;
        final before = projection.metadataForEntity(target);
        final destination = projection.placementFor(room) == ChatPlacement.aside
            ? ChatPlacement.inbox
            : ChatPlacement.aside;
        _runChange(
          owner,
          account,
          () => NotionMetadataActions.moveTo(owner, target, destination),
          failure: 'Couldn’t move the chat. Check private sync and try again.',
          done: destination == ChatPlacement.aside
              ? 'Moved to Aside · mentions only'
              : 'Moved to Inbox',
          undo: () async {
            if (!NotionMetadataActions.canWrite(owner, target)) {
              throw StateError('Private changes are awaiting synchronization');
            }
            final current = InboxProjection(owner).metadataForEntity(target);
            await owner.put(
              'org:$target',
              {
                ...?owner.values['org:$target'],
                ...current
                    .setPlacement(before.placement)
                    .setIgnored(before.ignored)
                    .setArchived(before.archived)
                    .setLowPriority(before.lowPriority)
                    .toJson(),
              }.cast<String, dynamic>(),
            );
          },
        );
        return;
    }
  }

  /// Notification settings of an inbox row: a merged person's own sheet
  /// (the person's mode for every network, as on its person page), else the
  /// chat's preferences page.
  Future<void> _openNotificationSettings(
    PersonalClient owner,
    Room room,
  ) async {
    final group = InboxProjection(owner).groupFor(room);
    if (group != null) {
      await showPersonNotificationsSheet(
        context,
        personal: owner,
        group: group,
      );
      return;
    }
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => ChatPreferencesPage(personal: owner, room: room),
      ),
    );
  }

  /// Mark read/unread and archive/unarchive of an inbox row, from its
  /// long-press menu or a swipe (UX-14): applied at once, "Chat archived"
  /// with Undo, a failure explained in a snackbar.
  void applyRowAction(
    Room room,
    ChatMenuAction action, {
    PersonalClient? owner,
    String? account,
  }) {
    final personal = owner ?? this.personal;
    final key = account ?? inboxAccountKey;
    switch (action) {
      case ChatMenuAction.read:
        _runChange(
          personal,
          key,
          () => markInboxRowRead(personal, room),
          failure: 'Couldn’t mark the chat as read. Try again.',
        );
      case ChatMenuAction.unread:
        _runChange(
          personal,
          key,
          () => markInboxRowUnread(personal, room),
          failure: 'Couldn’t mark the chat as unread. Try again.',
        );
      case ChatMenuAction.archive:
      case ChatMenuAction.unarchive:
        final archive = action == ChatMenuAction.archive;
        final target = InboxProjection(personal).entityFor(room);
        final sources = inboxSources(personal, room);
        _runChange(
          personal,
          key,
          () => NotionMetadataActions.setArchived(
            personal,
            target,
            archive,
            sources: sources,
          ),
          failure: archive
              ? 'Couldn’t archive the chat. Check private sync and try again.'
              : 'Couldn’t move the chat back. Check private sync and try again.',
          done: archive ? 'Chat archived' : null,
          undo: archive
              ? () => NotionMetadataActions.setArchived(
                  personal,
                  target,
                  false,
                  sources: sources,
                )
              : null,
        );
      case ChatMenuAction.pin:
        // Toggles; pinning also forgets a "Move down".
        final projection = InboxProjection(personal);
        final pinned = projection.metadataFor(room).isPinned;
        final target = projection.entityFor(room);
        _runChange(
          personal,
          key,
          () async {
            await NotionMetadataActions.setPinned(personal, target, !pinned);
            if (!pinned) await clearInboxMovedDown(personal, target);
          },
          failure: pinned
              ? 'Couldn’t unpin the chat. Check private sync and try again.'
              : 'Couldn’t pin the chat. Check private sync and try again.',
        );
      case ChatMenuAction.moveDown:
        // The row glides down to its place among the read chats
        // (NotionListMotion); it keeps its unread count and highlight.
        final projection = InboxProjection(personal);
        final target = projection.entityFor(room);
        final activity = projection.moveDownActivity(room);
        if (activity == null) return;
        final previous =
            personal.values[InboxProjection.movedDownKey(target)]?['until'];
        _runChange(
          personal,
          key,
          () => moveInboxRowDown(personal, target, moveDownCutoff(activity)),
          failure:
              'Couldn’t move the chat down. Check private sync and try again.',
          done:
              movedDownLocalOnlyNotice(personal, down: true) ??
              'Moved down until the next message',
          undo: () => previous is int && previous > 0
              ? moveInboxRowDown(
                  personal,
                  target,
                  DateTime.fromMillisecondsSinceEpoch(previous),
                )
              : moveInboxRowUp(personal, target),
        );
      case ChatMenuAction.moveUp:
        final target = InboxProjection(personal).entityFor(room);
        _runChange(
          personal,
          key,
          () => moveInboxRowUp(personal, target),
          failure:
              'Couldn’t move the chat up. Check private sync and try again.',
          done: movedDownLocalOnlyNotice(personal, down: false),
        );
      default:
        return;
    }
  }

  /// The swipe sides of an inbox row (UX-14, Telegram). By default a swipe
  /// towards the start moves an eligible unread chat down or up, archives a
  /// read chat (or unarchives an archived chat), and one
  /// towards the end marks read or unread; Settings → Chats chooses either
  /// side's action (archive, read/unread, pin/unpin, move down/up or
  /// nothing). Null without the setting, for invites and left chats. The
  /// menu's rules decide at release, so a swipe never does what its menu
  /// row would refuse.
  ({NotionSwipeActionSide? toStart, NotionSwipeActionSide? toEnd})?
  rowSwipeSides(Room room, InboxProjection projection) {
    if (!AppSettings.inboxSwipeActions.value ||
        room.membership != Membership.join) {
      return null;
    }
    final group = projection.groupFor(room);
    final sources = group == null
        ? [room]
        : [
            for (final member in group.members)
              ?room.client.getRoomById(member.roomId),
          ];
    final unread = sources.any(personalRoomUnread);
    final metadata = projection.metadataFor(room);
    final archived = metadata.archived;
    final pinned = metadata.isPinned;
    final ignored = projection.placementFor(room) == ChatPlacement.ignored;
    // Move down/up applies only where the unread rule raises the row; the
    // shown record says whether it is moved down (no per-row recompute).
    final activity = inbox.index.recordFor(room)?.lastActivity;
    final movable =
        unread && !ignored && !pinned && !metadata.muted && activity != null;
    final movedDown =
        movable && (inbox.index.recordFor(room)?.movedDown ?? false);
    void commit(ChatMenuAction action, String refused) {
      if (!mounted || room.client != personal.client) return;
      final moving =
          action == ChatMenuAction.moveUp || action == ChatMenuAction.moveDown;
      final item = chatMenuItems(personal, room, pinLabel: '', unpinLabel: '')
          .firstWhereOrNull(
            (item) =>
                item.action == action ||
                (moving &&
                    (item.action == ChatMenuAction.moveUp ||
                        item.action == ChatMenuAction.moveDown)),
          );
      if (item == null || !item.enabled) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(SnackBar(content: Text(refused)));
        return;
      }
      applyRowAction(room, item.action);
    }

    NotionSwipeActionSide? side(InboxSwipeChoice choice) => switch (choice) {
      InboxSwipeChoice.archive =>
        ignored
            ? null
            : NotionSwipeActionSide(
                icon: archived
                    ? Icons.unarchive_outlined
                    : Icons.archive_outlined,
                label: archived ? 'Unarchive' : 'Archive',
                // The row leaves this view: it flies off and its slot closes
                // before the change (Telegram), instead of vanishing.
                dismisses: archived
                    ? personalFilter == InboxFilter.archive
                    : _archiveLeavesView.contains(personalFilter),
                onCommit: () => commit(
                  archived ? ChatMenuAction.unarchive : ChatMenuAction.archive,
                  'Archive needs private sync. Try again in a moment.',
                ),
              ),
      InboxSwipeChoice.read => NotionSwipeActionSide(
        icon: unread
            ? Icons.mark_chat_read_outlined
            : Icons.mark_chat_unread_outlined,
        label: unread ? 'Read' : 'Unread',
        onCommit: () => commit(
          unread ? ChatMenuAction.read : ChatMenuAction.unread,
          'Couldn’t change this chat right now. Try again.',
        ),
      ),
      InboxSwipeChoice.pin =>
        ignored
            ? null
            : NotionSwipeActionSide(
                icon: pinned ? Icons.push_pin : Icons.push_pin_outlined,
                label: pinned ? 'Unpin' : 'Pin',
                onCommit: () => commit(
                  ChatMenuAction.pin,
                  'Pinning needs private sync. Try again in a moment.',
                ),
              ),
      InboxSwipeChoice.moveDown =>
        movable
            ? NotionSwipeActionSide(
                icon: movedDown ? Icons.vertical_align_top : Icons.low_priority,
                label: movedDown ? 'Move up' : 'Move down',
                onCommit: () => commit(
                  movedDown ? ChatMenuAction.moveUp : ChatMenuAction.moveDown,
                  'Moving needs private sync. Try again in a moment.',
                ),
              )
            : null,
      InboxSwipeChoice.none => null,
    };

    return (
      toStart: side(
        InboxSwipeChoice.parse(
          AppSettings.inboxSwipeLeft.value,
          InboxSwipeChoice.archive,
        ).forLeftSwipe(unread: unread, archived: archived, movable: movable),
      ),
      toEnd: side(
        InboxSwipeChoice.parse(
          AppSettings.inboxSwipeRight.value,
          InboxSwipeChoice.read,
        ),
      ),
    );
  }

  /// Views an archived chat drops out of (`inbox_filtering.dart`); in the
  /// others (All chats, a label, Low priority) the row stays where it is.
  static const _archiveLeavesView = {
    InboxFilter.inbox,
    InboxFilter.unread,
    InboxFilter.drafts,
    InboxFilter.unanswered,
    InboxFilter.direct,
    InboxFilter.groups,
    InboxFilter.requests,
  };

  Object? _unreadKey;
  int _unreadChats = 0;
  Object? _requestKey;
  int _requestChats = 0;

  /// Message requests waiting for an answer (FX-02): the "Requests" chip
  /// appears only while there are some. Memoised like [unreadViewCount].
  int requestViewCount() {
    final inbox = this.inbox;
    final key = (inbox, inbox.selectionGeneration);
    if (key == _requestKey) return _requestChats;
    debugSelections++;
    _requestChats = inbox.projection
        .select(inbox.index, filter: InboxFilter.requests)
        .length;
    _requestKey = key;
    return _requestChats;
  }

  /// Chats in the Unread view for the selected network: the "Unread" chip's
  /// count (UX-16). Memoised per inbox change, like [filterRooms].
  int unreadViewCount() {
    final inbox = this.inbox;
    final network = selectedNetwork;
    final key = (inbox, inbox.selectionGeneration, network);
    if (key == _unreadKey) return _unreadChats;
    debugSelections++;
    final index = inbox.index;
    _unreadChats = inbox.projection
        .select(index, filter: InboxFilter.unread)
        .where(
          (room) =>
              network == null ||
              notionMatchesNetwork(
                index.recordFor(room)?.networks ??
                    notionRoomNetworks(inbox.projection, room),
                network,
              ),
        )
        .length;
    _unreadKey = key;
    return _unreadChats;
  }

  /// "Mark all as read" for the current view and network (FX-17, Telegram's
  /// folder action): every unread row through [markInboxRowRead], i.e.
  /// manual read markers through the privacy filter, private receipts while
  /// incognito. Applied at once with Undo, which puts the manual unread dot
  /// back on those rows (a read marker cannot be taken back).
  void markViewRead() {
    final personal = this.personal;
    final rows = [
      for (final room in filterRooms())
        if (room.membership == Membership.join &&
            inboxSources(personal, room).any(
              (source) =>
                  source.membership == Membership.join && source.isUnread,
            ))
          room,
    ];
    if (rows.isEmpty) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          const SnackBar(content: Text('No unread chats in this view.')),
        );
      return;
    }
    final incognito = AppSettings.personalIncognito.value;
    _runChange(
      personal,
      inboxAccountKey,
      () async {
        // One failing chat does not stop the others.
        Object? error;
        for (final room in rows) {
          try {
            await markInboxRowRead(personal, room, privateReceipt: incognito);
          } catch (e) {
            error ??= e;
          }
        }
        if (error != null) throw error;
      },
      failure: 'Couldn’t mark every chat as read. Try again.',
      done: rows.length == 1
          ? '1 chat marked as read'
          : '${rows.length} chats marked as read',
      undo: () async {
        for (final room in rows) {
          await markInboxRowUnread(personal, room);
        }
      },
    );
  }

  /// Saves the order the user dragged the pinned cards into (FX-17): pin
  /// orders live in the private store (`org:<entity>.pinOrder`). The
  /// carousel already shows the new order; a failure explains itself and
  /// completes with the error, so the pins fall back to the stored order.
  Future<void> reorderPins(List<String> entities) {
    final owner = personal;
    final account = inboxAccountKey;
    final messenger = ScaffoldMessenger.of(context);
    return NotionMetadataActions.reorderPins(owner, entities).then(
      (_) {
        if (_sameInbox(owner, account)) _refreshInbox();
      },
      onError: (Object error) {
        if (_sameInbox(owner, account)) {
          _refreshInbox();
          messenger
            ..hideCurrentSnackBar()
            ..showSnackBar(
              const SnackBar(
                content: Text(
                  'Couldn’t move the pinned chat. Check private sync and try again.',
                ),
              ),
            );
        }
        throw error;
      },
    );
  }

  /// Runs a private change without blocking the UI: the inbox shows it as
  /// soon as the local replica has it. [done] confirms it in a snackbar,
  /// with Undo when [undo] is given; a failure explains itself.
  void _runChange(
    PersonalClient owner,
    String account,
    Future<void> Function() change, {
    required String failure,
    String? done,
    Future<void> Function()? undo,
  }) {
    if (!_sameInbox(owner, account)) return;
    final messenger = ScaffoldMessenger.of(context);
    void failed(Object _) {
      if (!_sameInbox(owner, account)) return;
      _refreshInbox();
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(failure)));
    }

    change().then((_) {
      if (!_sameInbox(owner, account)) return;
      _refreshInbox();
      if (done == null) return;
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            persist: false,
            content: Text(done),
            action: undo == null
                ? null
                : SnackBarAction(
                    label: 'Undo',
                    onPressed: () {
                      if (!_sameInbox(owner, account)) return;
                      undo().then((_) {
                        if (_sameInbox(owner, account)) _refreshInbox();
                      }, onError: failed);
                    },
                  ),
          ),
        );
    }, onError: failed);
  }

  bool _sameInbox(PersonalClient owner, String account) =>
      mounted && inboxAccountKey == account && identical(personal, owner);

  /// Shows a private group change at once instead of after the debounce.
  void _refreshInbox() => inbox
    ..markChanged(all: true)
    ..refresh();

  /// Runs a person group change without blocking the UI (an unmerge may
  /// wait for the acknowledgement of a merge made moments ago).
  void _runGroupChange(
    PersonalClient owner,
    String account,
    Future<void> Function() change,
  ) {
    if (!_sameInbox(owner, account) || !owner.ready) return;
    final messenger = ScaffoldMessenger.of(context);
    change().then(
      (_) {
        if (_sameInbox(owner, account)) _refreshInbox();
      },
      onError: (Object _) {
        if (!_sameInbox(owner, account)) return;
        _refreshInbox();
        messenger.showSnackBar(
          const SnackBar(
            content: Text('The change was not saved. Check private sync.'),
          ),
        );
      },
    );
    _refreshInbox();
  }

  /// Opens the merge picker for [room]; the merged person replaces the
  /// source rows at once, with Undo in a snackbar.
  Future<void> mergeFrom(Room room) async {
    final owner = personal;
    final account = inboxAccountKey;
    if (!owner.ready || !InboxProjection.mergeable(room)) return;
    final picked = await showMergePicker(
      context,
      personal: owner,
      anchor: room,
    );
    if (picked == null ||
        picked.isEmpty ||
        !_sameInbox(owner, account) ||
        !owner.ready ||
        !identical(room.client, owner.client))
      return;
    final MergePlan plan;
    try {
      plan = planMerge(owner, [
        room,
        for (final candidate in picked) ...candidate.sources,
      ], anchor: room);
      await applyMerge(owner, plan);
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('The chats could not be merged. Check private sync.'),
        ),
      );
      return;
    }
    if (!mounted || !_sameInbox(owner, account)) return;
    _flashRows(['person:${plan.group.id}']);
    _refreshInbox();
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          persist: false,
          content: Text(
            plan.createsGroup ? 'Chats merged' : 'Added to the merged chat',
          ),
          action: SnackBarAction(
            label: 'Undo',
            onPressed: () {
              _flashRows([
                ..._sourceEntities(plan.group),
                if (plan.previous != null) 'person:${plan.previous!.id}',
                for (final absorbed in plan.absorbed) 'person:${absorbed.id}',
              ]);
              _runGroupChange(owner, account, () => undoMerge(owner, plan));
            },
          ),
        ),
      );
  }

  Future<void> _unmerge(PersonGroup group) async {
    final owner = personal;
    final account = inboxAccountKey;
    final confirmed = await showNotionConfirmDialog(
      context: context,
      title: 'Unmerge conversations?',
      message:
          'The source chats and their messages are kept and return to the inbox as separate chats.',
      confirmLabel: 'Unmerge',
    );
    if (!confirmed || !mounted || !_sameInbox(owner, account)) return;
    _flashRows(_sourceEntities(group));
    _runGroupChange(owner, account, () => owner.removeGroup(group.id));
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          persist: false,
          content: const Text('Chats unmerged'),
          action: SnackBarAction(
            label: 'Undo',
            onPressed: () {
              _flashRows(['person:${group.id}']);
              _runGroupChange(owner, account, () => owner.putGroup(group));
            },
          ),
        ),
      );
  }

  bool waitForFirstSync = false;

  StreamSubscription<SyncUpdate>? _movedDownRepair;

  /// Runs [repairStaleMovedDown] after the next sync answer once private
  /// sync is ready (a cached start does not know the server's newest
  /// messages yet).
  void _scheduleMovedDownRepair(Client client) {
    _movedDownRepair?.cancel();
    var running = false;
    _movedDownRepair = client.onSync.stream.listen((_) async {
      final owner = PersonalClient.of(client);
      if (running || !mounted || !owner.ready) return;
      running = true;
      _movedDownRepair?.cancel();
      _movedDownRepair = null;
      try {
        await repairStaleMovedDown(owner, client.rooms);
      } catch (_) {
        Logs().w('Move down repair is unavailable');
      }
    });
  }

  void _cancelFirstSyncWait() {
    _firstSyncGeneration++;
    _firstSyncWait?.cancel();
    _firstSyncWait = null;
  }

  @protected
  Future<void> waitForInitialSync() async {
    if (!mounted) return;
    _cancelFirstSyncWait();
    final generation = _firstSyncGeneration;
    final wait = OwnedAsyncWait();
    _firstSyncWait = wait;
    final client = Matrix.of(context).client;
    bool current() =>
        mounted &&
        generation == _firstSyncGeneration &&
        identical(Matrix.of(context).client, client);
    try {
      if (!await wait.until(client.roomsLoading) || !current()) return;
      if (!await wait.until(client.accountDataLoading) || !current()) return;
      if (!await wait.until(client.userDeviceKeysLoading) || !current()) return;
      if (client.prevBatch == null &&
          !await wait.firstWhere(
            client.onSyncStatus.stream,
            (status) => status.status == SyncStatus.finished,
          )) {
        return;
      }
      if (!current()) return;
      // Unverified sessions, key backup and private sync health show in the
      // inbox status row (InboxHealthStatus), not as a per-launch snackbar.
      setState(() {
        waitForFirstSync = true;
      });
      _scheduleMovedDownRepair(client);
    } catch (_) {
      if (current()) Logs().w('Initial sync readiness is unavailable');
    } finally {
      wait.cancel();
      if (identical(_firstSyncWait, wait)) _firstSyncWait = null;
    }
  }

  void setActiveClient(Client client) {
    _cancelFirstSyncWait();
    context.go('/rooms');
    setState(() {
      activeFilter = ActiveFilter.allChats;
      personalFilter = InboxFilter.inbox;
      personalLabel = null;
      Matrix.of(context).setActiveClient(client);
    });
    _loadAccountInbox(client);
    waitForInitialSync();
  }

  @override
  Widget build(BuildContext context) => ChatListView(this);
}
