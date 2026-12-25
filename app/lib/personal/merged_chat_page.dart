// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:chatloom/config/setting_keys.dart';
import 'package:chatloom/config/themes.dart';
import 'package:chatloom/l10n/l10n.dart';
import 'package:chatloom/personal/mention_suggestions.dart';
import 'package:chatloom/pages/chat/chat.dart';
import 'package:chatloom/pages/chat/chat_app_bar_list_tile.dart';
import 'package:chatloom/pages/chat/chat_emoji_picker.dart';
import 'package:chatloom/pages/chat/chat_event_list.dart';
import 'package:chatloom/pages/chat/chat_input_row.dart';
import 'package:chatloom/pages/chat/chat_message_actions.dart';
import 'package:chatloom/pages/chat/chat_timeline_preload.dart';
import 'package:chatloom/pages/chat/chat_wallpaper.dart';
import 'package:chatloom/pages/chat/compact_composer.dart';
import 'package:chatloom/pages/chat/composer_dictation.dart';
import 'package:chatloom/pages/chat/composer_keyboard.dart';
import 'package:chatloom/pages/chat/composer_notice.dart';
import 'package:chatloom/pages/chat/composer_send_later.dart';
import 'package:chatloom/pages/chat/conversation_attachment_destination.dart';
import 'package:chatloom/pages/chat/conversation_drop_target.dart';
import 'package:chatloom/pages/chat/conversation_message_actions.dart';
import 'package:chatloom/pages/chat/conversation_message_menu.dart';
import 'package:chatloom/pages/chat/conversation_motion.dart';
import 'package:chatloom/pages/chat/conversation_navigation.dart';
import 'package:chatloom/pages/chat/conversation_read_button.dart';
import 'package:chatloom/pages/chat/conversation_search.dart';
import 'package:chatloom/pages/chat/conversation_source.dart';
import 'package:chatloom/pages/chat/conversation_source_picker.dart';
import 'package:chatloom/pages/chat/event_info_dialog.dart';
import 'package:chatloom/pages/chat/events/message_delivery_status.dart';
import 'package:chatloom/pages/chat/message_deletion.dart';
import 'package:chatloom/pages/chat/message_link_actions.dart';
import 'package:chatloom/pages/chat/notion_conversation.dart';
import 'package:chatloom/pages/chat/reply_display.dart';
import 'package:chatloom/pages/chat/reply_to_latest.dart';
import 'package:chatloom/pages/chat/send_file_dialog.dart';
import 'package:chatloom/pages/chat/send_location_dialog.dart';
import 'package:chatloom/pages/chat/start_poll_bottom_sheet.dart';
import 'package:chatloom/pages/chat/trust_user_key_dialog.dart';
import 'package:chatloom/pages/chat/undecryptable_chat_hint.dart';
import 'package:chatloom/pages/chat/undecryptable_fix_sheet.dart';
import 'package:chatloom/pages/chat/voice_message_sender.dart';
import 'package:chatloom/pages/chat_list/chat_list_item.dart';
import 'package:chatloom/personal/capabilities.dart';
import 'package:chatloom/personal/conversation_inbox_actions.dart';
import 'package:chatloom/personal/conversation_mute.dart';
import 'package:chatloom/personal/developer_options.dart';
import 'package:chatloom/personal/copy_notice.dart';
import 'package:chatloom/personal/encryption/undecryptable_messages.dart';
import 'package:chatloom/personal/hidden_messages.dart';
import 'package:chatloom/personal/immediate_outbox.dart';
import 'package:chatloom/personal/inbox_projection.dart';
import 'package:chatloom/personal/inbox_row_actions.dart';
import 'package:chatloom/personal/kept_messages.dart';
import 'package:chatloom/personal/matrix_error_text.dart';
import 'package:chatloom/personal/media/gallery_content.dart';
import 'package:chatloom/personal/media/media_export_actions.dart';
import 'package:chatloom/personal/merged_chat_rows.dart';
import 'package:chatloom/personal/message_bookmarks.dart';
import 'package:chatloom/personal/native_app/native_calls.dart';
import 'package:chatloom/personal/native_app/native_chat.dart';
import 'package:chatloom/personal/network_chat_actions.dart';
import 'package:chatloom/personal/network_rejections.dart';
import 'package:chatloom/personal/performance_probe.dart';
import 'package:chatloom/personal/person_group_identity.dart';
import 'package:chatloom/personal/person_location.dart';
import 'package:chatloom/personal/personal_client.dart';
import 'package:chatloom/personal/personal_hub.dart'
    show conversationQuickActions, requestConversationReminder;
import 'package:chatloom/personal/privacy.dart';
import 'package:chatloom/personal/read_targets.dart';
import 'package:chatloom/personal/round_video/round_availability.dart';
import 'package:chatloom/personal/round_video/round_capture_controller.dart';
import 'package:chatloom/personal/round_video/telegram_room_binding.dart';
import 'package:chatloom/personal/round_video/telegram_round_service.dart';
import 'package:chatloom/personal/scheduled_composer.dart';
import 'package:chatloom/personal/seen_chat_notifications.dart';
import 'package:chatloom/personal/seen_positions.dart';
import 'package:chatloom/personal/send_warmup.dart';
import 'package:chatloom/personal/summary/catch_up.dart';
import 'package:chatloom/personal/summary/conversation_summary.dart';
import 'package:chatloom/personal/text_split.dart';
import 'package:chatloom/personal/ui/forward_sheet.dart';
import 'package:chatloom/personal/stickers/sticker_message_actions.dart';
import 'package:chatloom/personal/ui/health_status_widgets.dart';
import 'package:chatloom/personal/ui/conversation_activity_widgets.dart';
import 'package:chatloom/personal/ui/notion_network_filter.dart'
    show notionNetworkLabel;
import 'package:chatloom/personal/ui/person_page.dart';
import 'package:chatloom/personal/ui/person_sheets.dart'
    show personSourceActivity;
import 'package:chatloom/personal/ui/reminders_page.dart'
    show canRemindAbout, requestMessageReminder;
import 'package:chatloom/ui/notion/notion.dart';
import 'package:chatloom/utils/error_reporter.dart';
import 'package:chatloom/utils/file_selector.dart';
import 'package:chatloom/utils/macos_desktop.dart';
import 'package:chatloom/utils/matrix_sdk_extensions/filtered_timeline_extension.dart';
import 'package:chatloom/utils/matrix_sdk_extensions/matrix_locals.dart';
import 'package:chatloom/utils/platform_infos.dart';
import 'package:chatloom/widgets/app_lock.dart';
import 'package:chatloom/widgets/matrix.dart';
import 'package:chatloom/widgets/share_scaffold_dialog.dart';
import 'package:collection/collection.dart';
import 'package:emoji_picker_flutter/emoji_picker_flutter.dart';
import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:flutter/scheduler.dart' show SchedulerBinding;
import 'package:flutter/services.dart';
import 'package:go_router/go_router.dart';
import 'package:image_picker/image_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';
import 'package:personal_core/personal_core.dart';
import 'package:scroll_to_index/scroll_to_index.dart';

import 'merged_attachments.dart';
import 'send_later.dart' show runSendLater;

class SourceChatPage extends StatelessWidget {
  final SourceEventRef source;
  const SourceChatPage({super.key, required this.source});
  @override
  Widget build(BuildContext context) {
    final matrix = Matrix.of(context);
    final active = matrix.client;
    final correct = matrix.widget.clients
        .where((c) => c.userID == source.conversation.accountId)
        .firstOrNull;
    if (active.userID == source.conversation.accountId &&
        active.getRoomById(source.conversation.roomId) != null) {
      return ChatPage(
        roomId: source.conversation.roomId,
        eventId: source.eventId,
      );
    }
    return Scaffold(
      appBar: AppBar(title: const Text('Source message')),
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                'The source conversation is unavailable in the current account.',
              ),
              if (correct != null &&
                  correct.getRoomById(source.conversation.roomId) != null)
                TextButton(
                  onPressed: () {
                    matrix.setActiveClient(correct);
                    context.go(
                      '/rooms/${source.conversation.roomId}?event=${Uri.encodeComponent(source.eventId)}',
                    );
                  },
                  child: const Text('Open in the source account'),
                ),
              TextButton(
                onPressed: () => Navigator.maybePop(context),
                child: const Text('Back'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// One conversation with a person across their source chats (networks). It
/// renders through the ordinary chat timeline ([ChatEventList], [Message])
/// and composer ([ChatInputRow]); only the source routing differs.
class MergedChatPage extends StatelessWidget {
  final PersonalClient personal;
  final PersonGroup group;

  /// Source preselected for sending when no draft owns one (notification).
  final String? initialSourceRoomId;

  /// Source event to scroll to after loading (notification, reminder).
  final String? initialEventId;

  const MergedChatPage({
    super.key,
    required this.personal,
    required this.group,
    this.initialSourceRoomId,
    this.initialEventId,
  });
  @override
  Widget build(BuildContext context) => _MergedChatView(
    key: ValueKey((personal, group.id)),
    personal: personal,
    group: group,
    initialSourceRoomId: initialSourceRoomId,
    initialEventId: initialEventId,
  );
}

/// Whether [event] is drawn as a row of a merged conversation: the
/// ordinary timeline's "Hide deleted messages" and "Hide unknown message
/// types" apply here too.
@visibleForTesting
bool mergedChatShowsRow(Event event) => isMergedChatRow(event);

class _MergedChatView extends StatefulWidget {
  final PersonalClient personal;
  final PersonGroup group;
  final String? initialSourceRoomId;
  final String? initialEventId;
  const _MergedChatView({
    super.key,
    required this.personal,
    required this.group,
    this.initialSourceRoomId,
    this.initialEventId,
  });
  @override
  State<_MergedChatView> createState() => _MergedChatPageState();
}

class _MergedChatPageState extends State<_MergedChatView>
    with WidgetsBindingObserver
    implements
        ConversationTimelineSource,
        ConversationComposerHost,
        ComposerDictationSendReceiptHost,
        ConversationSourceHintHost,
        ComposerSendLaterHost {
  int _durableComposerSends = 0;
  @override
  int get durableComposerSends => _durableComposerSends;

  late final PersonalClient personal = widget.personal;
  PersonGroup get group => widget.group;

  final timelines = <String, Timeline>{};
  @override
  final TextEditingController sendController = TextEditingController();
  @override
  late final FocusNode inputFocus = FocusNode(
    onKeyEvent: (_, event) => conversationComposerKeyResult(
      event,
      value: sendController.value,
      sendOnEnter: AppSettings.sendOnEnter.value,
      shiftPressed: HardwareKeyboard.instance.isShiftPressed,
      metaPressed:
          !PlatformInfos.isMobile && HardwareKeyboard.instance.isMetaPressed,
      onSend: send,
      // Desktop parity with ordinary chats: ↑ edits the last own message.
      onEditLast:
          PlatformInfos.isMobile || replyEvent != null || editEvent != null
          ? null
          : _editLastOwnMessage,
    ),
  );
  @override
  final AutoScrollController scrollController = AutoScrollController();
  final GlobalKey inputBarKey = GlobalKey();
  @override
  final ValueNotifier<double?> composerInset = ValueNotifier(null);

  int _generation = 0;
  final viewed = <String, Event>{};

  // Merged rows and per-row derivatives, computed once per source change
  // (never in build, getters or row builders).
  List<Event> _rows = const [];

  /// Rows still waiting for a room key (header "couldn't be decrypted").
  List<Event> _locked = const [];
  final _boundaries = <String, bool>{};
  bool _hasMore = false;

  /// The same for the rows on screen, without the [_waiting] sources.
  bool _shownHasMore = false;
  MergedEvent<Object?>? _recentRoutable;
  final _mergedOf = Expando<MergedEvent<Event>>();
  final _keyRequests = <String, (DateTime, int)>{};
  bool _timelineChangeScheduled = false;
  bool _visibilityScanScheduled = false;
  Timer? _scrollScanTimer;
  bool _scrolledUp = false;

  /// New messages that arrived while the list was scrolled up; shown on the
  /// jump button and reset once the newest message is in view again.
  int _newBelow = 0;

  /// Bumped whenever the list must rebuild; composer-only changes keep it.
  int _listRevision = 0;
  String? _personalSignature;
  bool _liveUpdatePending = false;
  final _seenRows = <String>{};
  DateTime? _latestSeen;
  bool _readMarkerResolved = false;

  /// Each source's read position before this page marks anything read; also
  /// of a source that cannot be loaded (Catch up).
  ReadPositions? _readPositions;
  String? _pendingEvent;

  // Opening: the rows appear once, together, not source by source.

  /// Timelines the inbox tap started reading, until their source is opened.
  final _preloads = <String, ChatTimelinePreload>{};

  /// Whether the first rows (and the position to open at) are on screen.
  bool _published = false;

  /// Every source was read, or [openDeadline] is over: show what is there.
  bool _openDeadlinePassed = false;

  /// What counted as read in every source with new messages when it was
  /// opened (see [_readIdsOf]); reading moves the room's own marker.
  final _openedUnread = <String, Set<String>>{};

  /// As in the ordinary chat: the newest messages are on screen, the first
  /// unread ones above were not reached. Nothing is marked read or recorded
  /// as seen until the reader scrolls, goes there or sends.
  bool _unreadNotShown = false;

  /// "First unread" over the jump button.
  bool _firstUnreadOffered = false;

  /// Sources whose history does not reach the others' rows yet, each with
  /// the time from which its messages are shown. Without them their rows
  /// would hide everything ([MergedTimelineBuffer.coveredEvents]); older
  /// messages of theirs are held back until they fit (see [_settleWaiting]).
  final _waiting = <String, DateTime>{};

  /// Held-back messages belong between rows on screen: the reader decides.
  bool _waitingReady = false;
  bool _fillingWaiting = false;
  bool _fillScheduled = false;

  /// What became of the last fill: it could not page yet (locked, another
  /// page in flight) and goes on by itself, it failed, or it stopped after
  /// [_waitingPages].
  bool _fillPending = false, _fillFailed = false, _fillPaused = false;

  @override
  String? animateInEventId;
  @override
  String? readMarkerEventId;
  @override
  String? scrollToEventIdMarker;
  @override
  final Set<String> expandedEventIds = const {};
  @override
  bool historyLoading = false;
  @override
  String? historyError;

  ConversationRef? selectedNetwork;
  SendTarget? _draftTarget;
  MergedEvent<Object?>? _confirmedOutgoing;
  bool _needsNetworkChoice = false;
  String? _savedDraftText;
  bool _draftRestored = false;
  final unavailable = <String>{};

  /// Sources that are not part of the conversation right now (left,
  /// deleted, only invited, or shown by another person): not loaded, never
  /// routed to; the notice links to the person page.
  final _inactive = <String>{};

  /// Members that can receive the next message and the person's routing
  /// mode, cached between store changes (see [_routing]).
  (Set<ConversationRef>, bool)? _routingCache;
  @override
  Event? replyEvent;
  @override
  Event? editEvent;
  String _pendingText = '';
  @override
  bool showEmojiPicker = false;
  bool loading = true, sending = false;

  /// Over-long texts go as several messages once the user agrees (BR-05).
  final _longText = LongMessageSplitter();
  Timer? _draftTimer;

  /// Persistent state shown under the header (unavailable sources, a draft
  /// without a source). Transient failures use a snackbar instead.
  String? problem;
  bool _inputEmpty = true;
  Timer? _typingCoolDown, _typingTimeout;
  Room? _typingRoom;
  final _voiceSender = VoiceMessageSender();

  @override
  void initState() {
    super.initState();
    _personalSignature = _computePersonalSignature();
    personal.addListener(_personalChanged);
    // "Remove for you" (FX-16): refilter the rows when it changes.
    HiddenMessages.instance
      ..load(personal.client)
      ..addListener(_hiddenMessagesChanged);
    KeptMessages.instance
      ..load(personal.client)
      ..addListener(_hiddenMessagesChanged);
    scrollController.addListener(_onScroll);
    inputFocus.addListener(_inputFocusChanged);
    WidgetsBinding.instance.addObserver(this);
    _pendingEvent = widget.initialEventId;
    // A network refusing a reaction, edit or deletion is said here.
    _rejections = NetworkRejectionWatcher(
      personal.client,
      rooms: () => conversationRoomIds,
      notify: _notify,
    );
    if (PlatformInfos.isMacOS) {
      MacDesktopCommands.bindChat(
        this,
        MacChatCommands(
          searchInChat: _openSearch,
          scrollToTop: () {
            if (!scrollController.hasClients) return;
            scrollController.jumpTo(scrollController.position.maxScrollExtent);
          },
          scrollToBottom: () => unawaited(_jumpToLatest()),
          typeIntoComposer: (text) => typeIntoComposer(this, text),
          // ⌘R; an edit in progress stays. Only with the newest messages of
          // every source loaded and no page over the chat.
          replyToLatest: () {
            if (!mounted ||
                editEvent != null ||
                ModalRoute.of(context)?.isCurrent == false ||
                timelines.values.any((t) => !t.allowNewEvent)) {
              return;
            }
            replyAction(replyTo: latestMessageToReply(_rows, strict: true));
          },
          // Esc = Back: PopScope cancels a reply, edit or panel first.
          escape: () {
            if (!mounted) return false;
            unawaited(Navigator.maybePop(context));
            return true;
          },
        ),
      );
    }
    // A search hit in the person's details comes back here.
    ConversationJumpTargets.register(
      this,
      covers: (room) =>
          identical(room.client, personal.client) &&
          group.members.any((m) => m.roomId == room.id),
      jump: _jumpToHit,
    );
    // A busy source opens at its first unread message: keep the list
    // invisible until it is positioned (as the ordinary chat does).
    _hold.value = group.members.any((member) {
      final room = personal.client.getRoomById(member.roomId);
      return room != null &&
          room.hasNewMessages &&
          room.notificationCount >= _holdUnreadRows;
    });
    // Before anything can be marked read.
    _capturePositions();
    _adoptPreloads();
    _load();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _openProbe.mark('first_frame');
        NotionMotion.afterRouteSettled(context, () => _openProbe.mark('route'));
      }
      // The first send must not wait for the member list (trust check);
      // loaded once the opening slide has finished.
      final room = mounted ? _targetRoom : null;
      if (room != null) {
        warmUpSendPath(room, route: ModalRoute.of(context)?.animation);
      }
    });
  }

  @override
  void didUpdateWidget(_MergedChatView oldWidget) {
    super.didUpdateWidget(oldWidget);
    // The store hands out a new group object on every read; only a change of
    // the sources is worth re-merging the history (and rebuilding the rows).
    _routingCache = null;
    // Navigated to again while showing this person: nothing adopts a preload.
    for (final member in group.members) {
      final room = personal.client.getRoomById(member.roomId);
      if (room != null) ChatTimelinePreload.discardFor(room);
    }
    if (!samePersonMembers(oldWidget.group, widget.group)) {
      final members = {for (final m in widget.group.members) m.roomId};
      for (final roomId in timelines.keys.toList()) {
        if (!members.contains(roomId)) {
          timelines.remove(roomId)?.cancelSubscriptions();
        }
      }
      _waiting.removeWhere((roomId, _) => !members.contains(roomId));
      _dropRemovedSources();
      _recomputeMerged();
      _markSeen();
      // A source added to the person loads like the first ones.
      if (members.any((id) => !timelines.containsKey(id)) && !loading) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && !loading) unawaited(_load());
        });
      }
    }
    if (widget.initialSourceRoomId != oldWidget.initialSourceRoomId) {
      // build follows didUpdateWidget; no setState needed.
      _applyInitialSource();
    }
    if (widget.initialEventId != oldWidget.initialEventId &&
        widget.initialEventId != null) {
      _pendingEvent = widget.initialEventId;
      if (!loading) unawaited(_revealPendingEvent());
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _awaySince = null;
      _boundAbortedAt = null;
    } else {
      _awaySince ??= ChatController.debugNow();
    }
    if (state == AppLifecycleState.resumed) _scheduleVisibilityScan();
    if (state != AppLifecycleState.resumed) _stopTyping();
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused) {
      _flushDraft();
      _maybeBoundTimelines();
    }
  }

  /// Saves a draft still waiting for its typing pause at once (the app is
  /// being hidden and may be stopped before the pause ends).
  void _flushDraft() {
    if (!(_draftTimer?.isActive ?? false)) return;
    _draftTimer!.cancel();
    unawaited(_draft());
  }

  // ---------------------------------------------------------------------
  // Bounded source timelines (long-running sessions), as in the ordinary
  // chat ([ChatController.boundedTimelineEvents]): while the app is away, a
  // source timeline that grew far beyond what the screen needs is replaced
  // by a fresh load of its newest events, only when the merged rows on and
  // around the screen stay exactly the same.

  DateTime? _awaySince;
  bool _bounding = false;

  /// Events loaded in all sources when a read reload was not adopted; it is
  /// retried only after 50 more (see the ordinary chat).
  int? _boundAbortedAt;

  int get _loadedEvents =>
      timelines.values.fold(0, (sum, t) => sum + t.events.length);

  bool get _boundable =>
      mounted &&
      _awaySince != null &&
      !loading &&
      !historyLoading &&
      !_searching &&
      scrollToEventIdMarker == null &&
      _pendingEvent == null &&
      !_hold.value &&
      _waiting.isEmpty &&
      scrollController.hasClients;

  void _maybeBoundTimelines() {
    final away = _awaySince;
    if (_bounding || away == null || !_boundable) return;
    final state = WidgetsBinding.instance.lifecycleState;
    final hidden =
        state == AppLifecycleState.hidden || state == AppLifecycleState.paused;
    if (!hidden &&
        ChatController.debugNow().difference(away) <
            ChatController.boundTimelineAfter) {
      return;
    }
    const window = ChatController.boundedTimelineEvents;
    if (!timelines.values.any((t) => t.events.length > 2 * window)) return;
    final aborted = _boundAbortedAt;
    if (aborted != null && _loadedEvents < aborted + 50) return;
    final builtAt = _oldestBuiltAt();
    if (builtAt == null) return;
    final bounds = _boundLimits(builtAt);
    if (bounds.isEmpty) return;
    unawaited(_boundTimelines(bounds));
  }

  /// When the oldest row the list has built (on screen or in its cache
  /// extent) was sent, or null. Read from the built tags' row keys: while
  /// paused no frame runs, so arrivals shift the indexes of built rows.
  DateTime? _oldestBuiltAt() {
    final built = ChatController.builtRowKeys(scrollController);
    if (built.isEmpty) return null;
    DateTime? oldest;
    for (final t in timelines.values) {
      for (final e in t.events) {
        if (!built.contains(e.transactionId ?? e.eventId)) continue;
        if (oldest == null || e.originServerTs.isBefore(oldest)) {
          oldest = e.originServerTs;
        }
      }
    }
    return oldest;
  }

  /// Per source room: the newest events its timeline reloads to, and how
  /// many of them are at or after [builtAt].
  Map<String, ({int limit, int built})> _boundLimits(DateTime builtAt) {
    const window = ChatController.boundedTimelineEvents;
    final result = <String, ({int limit, int built})>{};
    for (final entry in timelines.entries) {
      final t = entry.value;
      if (t.events.length <= 2 * window ||
          !t.allowNewEvent ||
          t.isRequestingHistory ||
          t.isRequestingFuture) {
        continue;
      }
      final built = t.events.indexWhere(
        (e) => e.originServerTs.isBefore(builtAt),
      );
      if (built < 0) continue;
      final limit = ChatController.boundedTimelineLimit(
        t.events,
        oldestBuilt: built,
        readMarkerEventId: readMarkerEventId,
      );
      if (limit == null ||
          t.events
              .take(limit)
              .any((e) => !e.status.isSynced && !e.status.isError)) {
        continue;
      }
      result[entry.key] = (limit: limit, built: built);
    }
    return result;
  }

  Future<void> _boundTimelines(
    Map<String, ({int limit, int built})> bounds,
  ) async {
    _bounding = true;
    final generation = _generation;
    final fresh = <String, Timeline>{};
    void drop() {
      for (final t in fresh.values) {
        t.cancelSubscriptions();
      }
    }

    try {
      for (final entry in bounds.entries) {
        final room = timelines[entry.key]?.room;
        if (room == null) continue;
        fresh[entry.key] = await room.getTimeline(
          onNewEvent: () => _liveUpdatePending = true,
          onUpdate: _timelineChanged,
          limit: entry.value.limit,
        );
      }
    } catch (_) {
      // An optimization only: the sources keep their timelines.
      drop();
      return;
    } finally {
      _bounding = false;
    }
    final builtAt = _boundable && generation == _generation
        ? _oldestBuiltAt()
        : null;
    if (builtAt == null) {
      drop();
      return;
    }
    final now = _boundLimits(builtAt);
    final candidates = <String, Timeline>{};
    for (final entry in fresh.entries) {
      final old = timelines[entry.key];
      final bound = now[entry.key];
      if (old == null ||
          bound == null ||
          bound.limit > bounds[entry.key]!.limit ||
          !ChatController.sameNewestEvents(
            old,
            entry.value,
            bound.built + ChatController.boundCompared,
          )) {
        entry.value.cancelSubscriptions();
        continue;
      }
      candidates[entry.key] = entry.value;
    }
    if (candidates.isEmpty) {
      _boundAbortedAt = _loadedEvents;
      return;
    }
    // The merged rows on and around the screen must stay the same rows.
    _recomputeMerged();
    final before = _rows;
    final replaced = <String, Timeline>{
      for (final entry in candidates.entries) entry.key: timelines[entry.key]!,
    };
    timelines.addAll(candidates);
    _recomputeMerged();
    final onScreen = before.indexWhere(
      (row) => row.originServerTs.isBefore(builtAt),
    );
    final compared = math.min(
      before.length,
      (onScreen < 0 ? before.length : onScreen) + ChatController.boundCompared,
    );
    var same = _rows.length >= compared;
    for (var i = 0; same && i < compared; i++) {
      final a = _rows[i], b = before[i];
      same =
          _rowKey(a) == _rowKey(b) &&
          (a.transactionId ?? a.eventId) == (b.transactionId ?? b.eventId);
    }
    if (!same) {
      timelines.addAll(replaced);
      for (final t in candidates.values) {
        t.cancelSubscriptions();
      }
      _recomputeMerged();
      _boundAbortedAt = _loadedEvents;
      return;
    }
    _boundAbortedAt = null;
    for (final old in replaced.values) {
      old.cancelSubscriptions();
    }
    // Rows that left memory need no "already seen" record: if history
    // brings them back they are older than everything seen.
    final keys = {for (final row in _rows) _rowKey(row)};
    _seenRows.retainWhere(keys.contains);
    setState(() {});
  }

  // ---------------------------------------------------------------------
  // Private store and derived rows.

  /// Everything this page renders from the personal store: the person's
  /// name, photo, routing and palettes. Draft saves, heartbeats and unrelated metadata
  /// leave it unchanged and therefore do not rebuild the conversation.
  String _computePersonalSignature() {
    final projection = InboxProjection.snapshot(personal);
    final person = projection.metadataForEntity('person:${group.id}');
    final appearance = effectiveChatTheme(person.theme);
    return jsonEncode([
      projection.personName(group),
      person.avatarAsset,
      // "Send messages via" changes the composer's network.
      projection.preferencesFor(group.id).routing.name,
      appearance?.toJson(),
      if (appearance == null)
        for (final member in group.members)
          projection.metadataForEntity(member.roomId).theme?.toJson(),
    ]);
  }

  void _personalChanged() {
    if (!mounted) return;
    // A draft save (this composer's own, every typing pause, and its journal
    // echo) changes nothing the rows or the routing read: only a draft
    // synced from another device is shown.
    if (personal.lastChange.draftsOnly) {
      _refreshSyncedDraft();
      return;
    }
    _routingCache = null;
    _refreshSyncedDraft();
    final signature = _computePersonalSignature();
    if (signature == _personalSignature) return;
    _personalSignature = signature;
    setState(() => _listRevision++);
  }

  static String _rowKey(Event e) => '${e.room.id}\u0000${e.eventId}';

  /// Reuses the merged wrapper of an unchanged event object.
  MergedEvent<Event> _mergedFor(Event e, ConversationRef member) {
    final cached = _mergedOf[e];
    if (cached != null &&
        cached.source.eventId == e.eventId &&
        cached.timestamp == e.originServerTs) {
      return cached;
    }
    return _mergedOf[e] = MergedEvent(
      source: SourceEventRef(conversation: member, eventId: e.eventId),
      timestamp: e.originServerTs,
      isOutgoing: e.senderId == personal.client.userID,
      value: e,
    );
  }

  /// Source-local series breaks: a state event the ordinary chat shows
  /// (merged rows leave it out) still splits a visual series on either side.
  /// What the ordinary chat never draws does not: the bridge's delivery
  /// report after every own message (`com.beeper.message_send_status`),
  /// reactions, edits, redactions and bridge noise. One linear pass per
  /// source timeline.
  static void _sourceBoundaries(List<Event> events, Map<String, bool> into) {
    final significant = <Event>[
      for (final e in events)
        if (e.isVisibleInGui) e,
    ];
    bool separator(Event e) => !mergedChatRowTypes.contains(e.type);
    for (var i = 0; i < significant.length; i++) {
      final e = significant[i];
      if (!mergedChatRowTypes.contains(e.type)) continue;
      into[_rowKey(e)] =
          (i > 0 && separator(significant[i - 1])) ||
          (i + 1 < significant.length && separator(significant[i + 1]));
    }
  }

  /// Whether [t] can still bring older messages. A chat that never had any
  /// has nothing to page, whatever the SDK says about an empty timeline.
  static bool _pageable(Timeline t) =>
      t.canRequestHistory && !(t.events.isEmpty && t.room.prev_batch == null);

  /// How far back [t] is loaded, whatever its events draw; null when empty.
  static DateTime? _coverage(Timeline t) {
    final loaded = t.events.lastOrNull?.originServerTs;
    final row = t.events.lastWhereOrNull(isMergedChatRow)?.originServerTs;
    return loaded == null || (row != null && row.isBefore(loaded))
        ? row
        : loaded;
  }

  /// The merged history of the loaded sources. A source in [waiting] only
  /// adds its messages from that time on and does not hold the others back.
  MergedTimelineBuffer<Event> _merge(Map<String, DateTime> waiting) {
    final buffer = MergedTimelineBuffer<Event>(group.members);
    for (final member in group.members) {
      final t = timelines[member.roomId];
      if (t == null) {
        buffer.addPage(member: member, events: const [], hasMore: false);
        continue;
      }
      final from = waiting[member.roomId];
      final hasMore = from == null && _pageable(t);
      buffer.addPage(
        member: member,
        events: t.events
            .where(
              (e) =>
                  isMergedChatRow(e) &&
                  (from == null || !e.originServerTs.isBefore(from)),
            )
            .map((e) => _mergedFor(e, member)),
        hasMore: hasMore,
        cursor: hasMore ? t.events.lastOrNull?.eventId ?? 'initial' : null,
        coveredThrough: from == null ? _coverage(t) : null,
      );
    }
    return buffer;
  }

  void _recomputeMerged() {
    _boundaries.clear();
    for (final member in group.members) {
      final t = timelines[member.roomId];
      if (t != null) _sourceBoundaries(t.events, _boundaries);
    }
    final buffer = _merge(const {});
    if (_published) _updateWaiting(buffer);
    final shown = _waiting.isEmpty ? buffer : _merge(_waiting);
    _rows = [for (final merged in shown.coveredEvents.reversed) merged.value];
    _locked = [
      for (final row in _rows)
        if (isUndecryptable(row)) row,
    ];
    _hasMore = buffer.hasMore;
    _shownHasMore = shown.hasMore;
    _recentRoutable = buffer.events.lastWhereOrNull(
      (event) => !event.isOutgoing || event.value.status.isSent,
    );
    _listRevision++;
  }

  /// Marks a source that is not read yet; replaced as soon as rows show.
  static final _unknownFrom = DateTime.utc(9999);

  /// One source without a drawable message (or with a single one) proves no
  /// common history, and the whole conversation would be empty. Such sources
  /// wait: the others are shown at once and the header says what is missing.
  void _updateWaiting(MergedTimelineBuffer<Event> buffer) {
    if (buffer.events.isEmpty ||
        (_waiting.isEmpty && buffer.coveredEvents.isNotEmpty)) {
      return;
    }
    while (true) {
      final rows = _merge(_waiting).coveredEvents;
      if (rows.isNotEmpty) {
        final after = rows.last.timestamp.add(const Duration(milliseconds: 1));
        _waiting.updateAll((_, from) => from == _unknownFrom ? after : from);
        return;
      }
      Timeline? blocking;
      DateTime? from;
      for (final t in timelines.values) {
        if (_waiting.containsKey(t.room.id) || !_pageable(t)) continue;
        final coverage = _coverage(t);
        if (blocking == null ||
            (from != null && (coverage == null || coverage.isAfter(from)))) {
          blocking = t;
          from = coverage;
        }
      }
      if (blocking == null) return;
      _waiting[blocking.room.id] = from ?? _unknownFrom;
      _waitingReady = false;
      _resetFill();
      _scheduleFill();
    }
  }

  /// Pages the waiting sources after the frame that shows the others.
  void _scheduleFill() {
    if (_fillScheduled || _fillingWaiting) return;
    _fillScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _fillScheduled = false;
      if (mounted) unawaited(_fillWaiting());
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  /// Pages of the waiting sources before the reader is asked to go on.
  static const int _waitingPages = 6;

  Future<void> _fillWaiting() async {
    // While sources are still being read, the end of [_load] comes back.
    if (_fillingWaiting || loading || _waiting.isEmpty) return;
    setState(() {
      _fillingWaiting = true;
      _resetFill();
    });
    // The rows are still being positioned.
    while (_hold.value) {
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) return;
    }
    _settleWaiting();
    var pages = 0;
    while (_waiting.isNotEmpty && !_waitingReady && !loading) {
      if (pages == _waitingPages) {
        _fillPaused = true;
        break;
      }
      final page = await _requestPage(waiting: true);
      if (!mounted) return;
      if (page == _HistoryPage.skipped) {
        _fillPending = true;
        break;
      }
      if (page == _HistoryPage.failed) {
        _fillFailed = true;
        break;
      }
      if (page == _HistoryPage.none) {
        _fillPaused = true;
        break;
      }
      pages++;
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) return;
      _settleWaiting();
    }
    setState(() {
      _fillingWaiting = false;
      // The list may load older messages by itself again.
      _listRevision++;
    });
    if (_fillPending) _resumeFill();
  }

  void _resetFill() => _fillPending = _fillFailed = _fillPaused = false;

  /// Goes on with [_fillPending] once the other page is in and the app is
  /// unlocked. Both draw a frame; it is only looked at then, no frame is
  /// asked for (the lock layer has no hook, see [SeenChatNotifications]).
  void _resumeFill() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_fillPending) return;
      if (historyLoading || !PersonalPrivacy.surfaceUnlocked || !_stillHere()) {
        _resumeFill();
      } else {
        unawaited(_fillWaiting());
      }
    });
  }

  /// Takes the waiting sources in once their history reaches the topmost row
  /// on screen and none of their messages would land between visible rows;
  /// otherwise the header offers them ([_waitingReady]).
  void _settleWaiting() {
    if (_waiting.isEmpty || loading || _hold.value) return;
    final top = _visibleAnchor()?.$1;
    if (top == null) return;
    final rows = _merge(const {}).coveredEvents.reversed.toList();
    final index = rows.indexWhere((row) => _rowKey(row.value) == top);
    if (index < 0) {
      // The reader went further back than the waiting sources reach.
      if (_waitingReady) setState(() => _waitingReady = false);
      if (!_fillPending && !_fillFailed && !_fillPaused) _scheduleFill();
      return;
    }
    final shown = {for (final row in _rows) _rowKey(row)};
    // Newer than every row shown: these follow at the bottom, like arrivals.
    final between = rows
        .take(index)
        .skipWhile((row) => !shown.contains(_rowKey(row.value)));
    if (between.every((row) => shown.contains(_rowKey(row.value)))) {
      _adoptWaiting();
    } else if (!_waitingReady) {
      setState(() => _waitingReady = true);
    }
  }

  void _adoptWaiting() {
    final anchor = _scrollAnchor();
    final adopted = _waiting.keys.toSet();
    setState(() {
      _waiting.clear();
      _waitingReady = false;
      _resetFill();
      _recomputeMerged();
      _markSeen();
      if (readMarkerEventId == null) {
        _readMarkerResolved = false;
        _resolveReadMarker();
        // Its newest messages show up here, its first unread ones do not.
        if (!_scrolledUp && adopted.any(_beyondLoaded)) {
          _unreadNotShown = _firstUnreadOffered = true;
        }
      }
    });
    _keepAnchor(anchor);
    _scheduleVisibilityScan();
  }

  /// One older page for a jump the reader asked for. The list moves anyway,
  /// so waiting sources are taken in as soon as there is common history.
  Future<void> _pageForJump() async {
    bool adopt() {
      if (_waiting.isEmpty ||
          loading ||
          _merge(const {}).coveredEvents.isEmpty) {
        return false;
      }
      _adoptWaiting();
      return true;
    }

    if (adopt()) return;
    await _requestPage(waiting: _waiting.isNotEmpty);
    if (mounted) adopt();
  }

  /// Bookkeeping for live arrivals: only rows newer than everything seen
  /// before animate in.
  void _markSeen() {
    for (final row in _rows) {
      _seenRows.add(_rowKey(row));
      if (_latestSeen == null || row.originServerTs.isAfter(_latestSeen!)) {
        _latestSeen = row.originServerTs;
      }
    }
  }

  /// Ask key backup and own devices for missing room keys, as the ordinary
  /// chat does after loading. Throttled per room: an unchanged timeline is not
  /// re-scanned within 10 seconds.
  void _requestKeys(Timeline timeline) {
    final roomId = timeline.room.id;
    final now = DateTime.now();
    final length = timeline.events.length;
    final last = _keyRequests[roomId];
    if (last != null &&
        last.$2 == length &&
        now.difference(last.$1) < const Duration(seconds: 10)) {
      return;
    }
    _keyRequests[roomId] = (now, length);
    try {
      timeline.requestKeys(onlineKeyBackupOnly: false);
    } catch (_) {
      // Key requests are best effort; undecryptable rows stay visible.
    }
  }

  /// Takes each source's read position, once. A source that was not known
  /// yet is added later, unless this page already marked some of it read.
  void _capturePositions() {
    final before = _readPositions;
    final now = catchUpPositions(
      group.members
          .where((member) => !viewed.containsKey(member.roomId))
          .map((member) => personal.client.getRoomById(member.roomId))
          .nonNulls,
    );
    if (before != null && now.keys.every(before.containsKey)) return;
    final all = {...now, ...?before};
    _readPositions = Map.unmodifiable({
      for (final room in all.keys.sortedBy((room) => room.id)) room: all[room]!,
    });
    _listRevision++;
  }

  /// Where [room] was read up to: its read marker, a newer own receipt or, in
  /// incognito, what this device already showed. The newest one loaded
  /// counts. Empty when nothing is new.
  static Set<String> _readIdsOf(Room room) {
    if (!room.hasNewMessages || room.fullyRead.isEmpty) return const {};
    final marker = PersonalPrivacy.policy.allowAutomaticRead
        ? room.fullyRead
        : SeenPositions.instance.openMarker(room, room.fullyRead);
    if (marker.isEmpty) return const {};
    return {
      marker,
      room.fullyRead,
      for (final receipt in room.receiptState.ownMainTimelineReceipts)
        receipt.eventId,
    };
  }

  /// Whether the read position of this source is older than what is loaded.
  bool _beyondLoaded(String roomId) {
    final read = _openedUnread[roomId];
    final t = timelines[roomId];
    return read != null &&
        t != null &&
        !_waiting.containsKey(roomId) &&
        _pageable(t) &&
        !t.events.any((e) => read.contains(e.eventId));
  }

  /// The oldest message that follows its own source's read position.
  Event? _oldestUnread() {
    Event? oldest;
    for (final t in timelines.values) {
      final read = _openedUnread[t.room.id];
      if (read == null || _waiting.containsKey(t.room.id)) continue;
      final readIndex = t.events.indexWhere((e) => read.contains(e.eventId));
      if (readIndex <= 0) continue;
      for (var i = readIndex - 1; i >= 0; i--) {
        final e = t.events[i];
        if (!isMergedChatRow(e)) continue;
        if (oldest == null ||
            e.originServerTs.isBefore(oldest.originServerTs)) {
          oldest = e;
        }
        break;
      }
    }
    return oldest;
  }

  /// Whether older history is needed to show where the unread messages
  /// start: a read position is not loaded, or another source does not reach
  /// back that far and hides the row.
  bool get _unreadStartMissing {
    if (_openedUnread.keys.any(_beyondLoaded)) return true;
    final oldest = _oldestUnread();
    if (oldest == null || !_shownHasMore) return false;
    final key = _rowKey(oldest);
    final index = _rows.indexWhere((e) => _rowKey(e) == key);
    return index < 0 || index + 1 >= _rows.length;
  }

  /// The unread divider sits under the newest read row: just older than the
  /// oldest row that follows its own source's read marker (as the ordinary
  /// chat places it under that source's marker). Frozen once loaded.
  void _resolveReadMarker() {
    if (_readMarkerResolved) return;
    _readMarkerResolved = true;
    // Not at the start of one source while another goes further back.
    if (_unreadStartMissing) return;
    final oldestUnread = _oldestUnread();
    if (oldestUnread == null) return;
    final key = _rowKey(oldestUnread);
    final index = _rows.indexWhere((e) => _rowKey(e) == key);
    if (index < 0 || index + 1 >= _rows.length) return;
    readMarkerEventId = _rows[index + 1].eventId;
    _listRevision++;
  }

  Future<void> _load() async {
    _generation++;
    if (!loading) setState(() => loading = true);
    unavailable.clear();
    _inactive.clear();
    _routingCache = null;
    problem = null;
    try {
      // Journal network synchronization must not block source conversations.
      unawaited(personal.load().catchError((Object _) {}));
      try {
        await personal.loadLocal();
      } catch (_) {
        problem =
            'Private storage is unavailable. Conversation history remains accessible.';
      }
      try {
        await personal.client.roomsLoading?.timeout(
          const Duration(seconds: 15),
        );
      } on TimeoutException {
        // Cached rooms can still provide history; missing sources remain retryable.
      }
      if (!mounted) return;
      _capturePositions();
      final sources = InboxProjection.snapshot(personal).sourcesOf(group);
      for (final source in sources) {
        if (!source.sendable) _inactive.add(source.member.roomId);
      }
      final opened = Future.wait([
        for (final member in group.members)
          // Not one that was left, deleted or only invited, or that another
          // person shows.
          if (!_inactive.contains(member.roomId)) _openMember(member),
      ]);
      if (!_published) {
        await opened.timeout(openDeadline, onTimeout: () => const []);
        if (!mounted) return;
        _openDeadlinePassed = true;
        _publish();
      }
      await opened;
      if (!mounted) return;
      _restoreDraft();
      _draftRestored = true;
      if (unavailable.isNotEmpty) {
        problem =
            'Some sources are unavailable. History from available networks is shown.';
      } else if (_inactive.isNotEmpty && problem == null) {
        final networks = {
          for (final member in group.members)
            if (_inactive.contains(member.roomId))
              notionNetworkLabel(member.network),
        }.join(', ');
        problem = _inactive.length == 1
            ? 'The $networks chat is no longer part of this conversation. The other networks keep working.'
            : 'Some chats ($networks) are no longer part of this conversation. The other networks keep working.';
      }
    } catch (_) {
      problem =
          'A source could not be opened. The send network remains unchanged.';
    }
    if (!mounted) return;
    _applyInitialSource();
    setState(() => loading = false);
    // Nothing to show: the page says so.
    if (!_published) _publish(empty: true);
    _scheduleVisibilityScan();
    if (_waiting.isNotEmpty) _scheduleFill();
    unawaited(_revealPendingEvent());
  }

  /// How long the first rows wait for a slow source. The page shows its
  /// placeholder meanwhile; after that the others open without it.
  static const Duration openDeadline = Duration(milliseconds: 400);

  /// Takes over what the inbox tap already read. With every source there,
  /// the page's first frame has its rows.
  void _adoptPreloads() {
    final rooms = mergedChatRooms(personal, group);
    for (final preload in ChatTimelinePreload.takeAll(rooms.values)) {
      _preloads[preload.room.id] = preload;
    }
    if (rooms.isEmpty ||
        !rooms.keys.every((roomId) {
          final timeline = _preloads[roomId]?.timeline;
          return timeline != null && !_lacksRow(timeline);
        })) {
      return;
    }
    for (final preload in _preloads.values) {
      preload.adopt(
        onUpdate: _timelineChanged,
        onNewEvent: () => _liveUpdatePending = true,
      );
      _addTimeline(preload.timeline!);
    }
    _preloads.clear();
    _publish();
  }

  void _addTimeline(Timeline timeline) {
    final room = timeline.room;
    timelines[room.id] = timeline;
    final read = _readIdsOf(room);
    if (read.isNotEmpty) _openedUnread.putIfAbsent(room.id, () => read);
  }

  static bool _lacksRow(Timeline t) =>
      _pageable(t) && !t.events.any(isMergedChatRow);

  /// Stored pages read for a source without a drawable message before the
  /// first rows are shown.
  static const int _storedPages = 4;

  Future<void> _openMember(ConversationRef member) async {
    final roomId = member.roomId;
    if (timelines.containsKey(roomId)) {
      _requestKeys(timelines[roomId]!);
      return;
    }
    final preload = _preloads.remove(roomId);
    final room = personal.client.getRoomById(roomId);
    if (room == null || member.accountId != personal.client.userID) {
      preload?.discard();
      unavailable.add(roomId);
      return;
    }
    preload?.adopt(
      onUpdate: _timelineChanged,
      onNewEvent: () => _liveUpdatePending = true,
    );
    try {
      Timeline? timeline;
      try {
        timeline = await preload?.future;
      } catch (_) {
        // Read again below; that failure is the one shown.
      }
      timeline ??= await room.getTimeline(
        onNewEvent: () => _liveUpdatePending = true,
        onUpdate: _timelineChanged,
      );
      if (!mounted) {
        timeline.cancelSubscriptions();
        return;
      }
      _addTimeline(timeline);
      _requestKeys(timeline);
      try {
        for (var page = 0; page < _storedPages; page++) {
          if (!mounted ||
              !_lacksRow(timeline) ||
              !await timeline.requestStoredHistory(historyCount: 50)) {
            break;
          }
        }
      } catch (_) {
        // The source stays as far as it was read; it waits below.
      }
    } catch (_) {
      unavailable.add(roomId);
      _waiting.remove(roomId);
    }
    if (!mounted) return;
    if (!_published) {
      if (_openDeadlinePassed) _publish();
      return;
    }
    setState(() {
      _recomputeMerged();
      _markSeen();
    });
  }

  /// Shows the first rows, once, at the position they are opened at. Sources
  /// still being read wait (see [_waiting]). Without any row nothing happens
  /// until the next source is read, or all are ([empty]).
  void _publish({bool empty = false}) {
    if (!empty && _merge(const {}).events.isEmpty) return;
    _published = true;
    if (!empty) {
      final pending = [
        for (final member in group.members)
          if (!timelines.containsKey(member.roomId) &&
              !_inactive.contains(member.roomId) &&
              !unavailable.contains(member.roomId) &&
              _openDeadlinePassed &&
              loading)
            member.roomId,
      ];
      for (final roomId in pending) {
        _waiting[roomId] = _unknownFrom;
      }
    }
    _recomputeMerged();
    _markSeen();
    _resolveReadMarker();
    // A muted source counts no notifications, so the rows decide too: the
    // newest message must not pass for read before the list has moved up.
    if (_pendingEvent == null && !_hold.value) {
      final marker = readMarkerEventId;
      final row = marker == null
          ? -1
          : _rows.indexWhere((e) => e.eventId == marker);
      if (_unreadStartMissing ||
          (row >= 1 &&
              conversationUnreadCount(_rows, row) >= _holdUnreadRows)) {
        _hold.value = true;
      }
    }
    // During initState the first build follows anyway.
    if (_openDeadlinePassed || empty) setState(() {});
    _openProbe
      ..mark('timeline')
      ..markAfterFrame('rows');
    _scheduleVisibilityScan();
    if (_pendingEvent == null) {
      unawaited(_openAtUnread());
    } else {
      _hold.value = false;
      _scheduleVisibilityScan();
    }
  }

  // ---------------------------------------------------------------------
  // Opening position, mentions, dates and search (FX-03, FX-10, FX-11).

  /// Unread rows from which the list is positioned while invisible.
  static const int _holdUnreadRows = 6;

  /// True while the list is laid out but invisible (see [ChatEventList]).
  final ValueNotifier<bool> _hold = ValueNotifier(false);

  /// The longest the list stays invisible while older history is read for
  /// the start of the unread messages (as in the ordinary chat).
  static const Duration unreadSearchLimit = ChatController.markerSearchLimit;

  /// More unread messages than this are not reached within that time.
  static const int _unreadSearchReach = 150;

  /// Pages per tap on "First unread".
  static const int _firstUnreadPages = 20;

  /// Reads older history until the unread messages start in it. False when
  /// that failed, took too many [pages] or was [givenUp].
  Future<bool> _loadUnreadStart({
    required int pages,
    required Future<void> Function() page,
    bool Function()? givenUp,
  }) async {
    var left = pages;
    while (_unreadStartMissing) {
      if (givenUp?.call() ?? false) return false;
      if (historyLoading) {
        // The list pages by itself; look again when that page is in.
        await WidgetsBinding.instance.endOfFrame;
        if (!mounted) return false;
        continue;
      }
      if (left-- == 0) return false;
      await page();
      if (!mounted || historyError != null) return false;
    }
    return true;
  }

  void _resolveReadMarkerAgain() => setState(() {
    readMarkerEventId = null;
    _readMarkerResolved = false;
    _resolveReadMarker();
    _listRevision++;
  });

  Future<void> _jumpToFirstUnread() async {
    setState(() => _firstUnreadOffered = false);
    final found = await _loadUnreadStart(
      pages: _firstUnreadPages,
      page: _pageForJump,
    );
    if (!mounted) return;
    if (!found) {
      // The next tap goes on from here.
      setState(() => _firstUnreadOffered = true);
      return;
    }
    _resolveReadMarkerAgain();
    final marker = readMarkerEventId;
    if (marker != null) {
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) return;
      final row = _rows.indexWhere((e) => e.eventId == marker);
      if (row >= 1) {
        await conversationRevealRow(
          context,
          scrollController,
          row - 1,
          animate: true,
        );
      }
    }
    if (!mounted) return;
    _unreadNotShown = false;
    _scheduleVisibilityScan();
  }

  /// Telegram: a conversation with unread messages opens with the "N unread
  /// messages" divider right under the header; the jump button counts them.
  Future<void> _openAtUnread() async {
    try {
      if (_unreadStartMissing) {
        await WidgetsBinding.instance.endOfFrame;
        if (!mounted) return;
        final far = _openedUnread.keys.any(
          (id) =>
              _beyondLoaded(id) &&
              timelines[id]!.room.notificationCount > _unreadSearchReach,
        );
        var givenUp = false;
        final found =
            !far &&
            await _loadUnreadStart(
              pages: _firstUnreadPages,
              page: () => _requestPage(waiting: false),
              givenUp: () => givenUp,
            ).timeout(
              unreadSearchLimit,
              onTimeout: () {
                givenUp = true;
                return false;
              },
            );
        if (!mounted) return;
        if (!found) {
          setState(() => _unreadNotShown = _firstUnreadOffered = true);
          return;
        }
        _resolveReadMarkerAgain();
      }
      final marker = readMarkerEventId;
      if (marker == null) return;
      final markerRow = _rows.indexWhere((e) => e.eventId == marker);
      final unread = conversationUnreadCount(_rows, markerRow);
      // A short run fits on the first screen: stay at the newest message.
      if (unread <= 0 || markerRow < 1) return;
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) return;
      if (!await conversationRevealRow(
        context,
        scrollController,
        markerRow - 1,
        animate: false,
      )) {
        return;
      }
      if (!mounted || !scrollController.hasClients) return;
      if (scrollController.offset > 0) {
        setState(() {
          _scrolledUp = scrollController.offset > 120;
          _newBelow = unread;
        });
      }
    } finally {
      if (mounted) {
        _hold.value = false;
        _scheduleVisibilityScan();
      }
    }
  }

  final Set<String> _handledMentions = {};
  final ValueNotifier<int> _mentionsHandled = ValueNotifier(0);

  /// The "@" button: the oldest unread mention across the sources.
  Future<void> _jumpToMention() async {
    int markerRow() {
      final marker = readMarkerEventId;
      return marker == null ? -1 : _rows.indexWhere((e) => e.eventId == marker);
    }

    for (var page = 0; page < 3 && markerRow() < 0; page++) {
      if (readMarkerEventId == null || !_hasMore || historyError != null) {
        break;
      }
      await _pageForJump();
      if (!mounted) return;
    }
    final mentions = conversationUnreadMentions(
      _rows,
      markerRow(),
      highlighted: conversationHighlights,
      handled: _handledMentions,
    );
    if (mentions.isEmpty) {
      _mentionsHandled.value = math.max(
        _mentionsHandled.value,
        _readSources.fold<int>(0, (sum, room) => sum + room.highlightCount),
      );
      return;
    }
    final target = mentions.first;
    _handledMentions.add(target.eventId);
    _mentionsHandled.value = _handledMentions.length;
    await scrollToEventId(target.eventId);
  }

  @override
  Future<void> pickJumpDate([DateTime? around]) async {
    final day = await pickConversationDay(context, around ?? DateTime.now());
    if (day == null || !mounted) return;
    // Merged history pages per source; a day further back than ten pages
    // is said instead of loading without end.
    for (var page = 0; page <= 10; page++) {
      if (conversationRowsReachDay(_rows, day) || !_hasMore) {
        final index = conversationRowForDay(_rows, day);
        if (index < 0) {
          await _jumpToLatest();
        } else {
          await WidgetsBinding.instance.endOfFrame;
          if (!mounted) return;
          await conversationRevealRow(
            context,
            scrollController,
            index,
            animate: true,
          );
        }
        return;
      }
      if (historyError != null) break;
      await _pageForJump();
      if (!mounted) return;
    }
    _notify('Couldn’t load messages from that day.');
  }

  ConversationSearchController? _search;
  bool _searchShown = false;

  ConversationSearchController get _searchController =>
      _search ??= ConversationSearchController(
        rooms: () => [for (final t in timelines.values) t.room],
        loaded: () => [for (final t in timelines.values) ...t.events],
        jump: _jumpToHit,
      )..addListener(_searchChanged);

  bool get _searching => _search?.active ?? false;

  void _searchChanged() {
    final shown = _searching;
    if (shown == _searchShown || !mounted) return;
    _searchShown = shown;
    setState(() {});
  }

  void _openSearch() {
    if (!mounted || timelines.isEmpty) return;
    if (showEmojiPicker) hideEmojiPicker();
    inputFocus.unfocus();
    _searchController.open();
  }

  /// A search hit: scrolls to it, paging the merged history back while it
  /// is older than what is loaded; further back, its source chat offers it.
  Future<void> _jumpToHit(Event event) async {
    for (var page = 0; page < 8; page++) {
      if (_rows.any((e) => e.eventId == event.eventId)) {
        await WidgetsBinding.instance.endOfFrame;
        if (mounted) await scrollToEventId(event.eventId);
        return;
      }
      if (!_hasMore || historyError != null) break;
      await _pageForJump();
      if (!mounted) return;
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        persist: false,
        content: const Text('This message is older than the loaded history.'),
        action: SnackBarAction(
          label: 'Open',
          onPressed: () => context.go(
            personSourceChatLocation(
              group.id,
              event.room.id,
              eventId: event.eventId,
            ),
          ),
        ),
      ),
    );
  }

  /// `merged_open.*` probe points, from this page's creation (the tap).
  final _openProbe = PersonalPerformanceProbe.span('merged_open');

  void _restoreDraft() {
    final draft = personal.values['draft:person:${group.id}'];
    if (_draftRestored ||
        sendController.text.isNotEmpty ||
        draft?['text'] is! String) {
      return;
    }
    _showDraft(draft!['text'] as String, draft['target']);
  }

  void _refreshSyncedDraft() {
    final composing = sendController.value.composing;
    if (!_draftRestored ||
        loading ||
        sending ||
        _choosingSource ||
        replyEvent != null ||
        editEvent != null ||
        (_draftTimer?.isActive ?? false) ||
        sendController.text != (_savedDraftText ?? '') ||
        (composing.isValid && !composing.isCollapsed)) {
      return;
    }
    final key = 'draft:person:${group.id}';
    if (personal.conflicts.containsKey(key)) return;
    final draft = personal.values[key];
    final text = draft == null ? '' : draft['text'];
    if (text is! String || text == sendController.text) return;
    // Another device's draft only fills the idle composer: a missing or
    // foreign source is shown by the composer's "Choose source" chip (send
    // stays disabled until one is chosen), not by a header notice that
    // would shift and rebuild every message row while the user only reads.
    setState(() => _showDraft(text, draft?['target'], notice: false));
  }

  /// Shows [text] (with its saved [target]) in the composer. Without a usable
  /// source the user must choose one before sending; [notice] also explains
  /// it under the header.
  void _showDraft(String text, Object? target, {bool notice = true}) {
    if (_needsNetworkChoice) problem = null;
    _needsNetworkChoice = false;
    _draftTarget = null;
    _savedDraftText = text;
    _inputEmpty = text.isEmpty;
    sendController.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
    if (text.isEmpty) return;
    if (target is Map) {
      try {
        final restored = SendTarget.fromJson(Map<String, dynamic>.from(target));
        if (group.members.contains(restored.conversation)) {
          _draftTarget = restored;
        } else {
          _needsNetworkChoice = true;
          if (notice) {
            problem =
                'This draft belongs to a source outside this person. Choose a network before sending.';
          }
        }
      } catch (_) {
        _needsNetworkChoice = true;
        if (notice) {
          problem =
              'The draft source could not be read. Choose a network before sending.';
        }
      }
    } else {
      _needsNetworkChoice = true;
      if (notice) {
        problem =
            'This draft has no saved source. Choose a network before sending.';
      }
    }
  }

  /// A notification's source becomes the send source unless a draft, reply
  /// or edit already owns one.
  void _applyInitialSource() {
    final roomId = widget.initialSourceRoomId;
    if (roomId == null ||
        _draftTarget != null ||
        _needsNetworkChoice ||
        replyEvent != null ||
        editEvent != null) {
      return;
    }
    final member = group.members.firstWhereOrNull((m) => m.roomId == roomId);
    if (member == null || member.accountId != personal.client.userID) return;
    selectedNetwork = member;
  }

  /// Scrolls to the event a notification or reminder pointed at. An event
  /// older than the loaded history opens in its source chat instead.
  Future<void> _revealPendingEvent() async {
    final eventId = _pendingEvent;
    if (eventId == null || !mounted) return;
    _pendingEvent = null;
    for (var attempt = 0; attempt < 3; attempt++) {
      if (_rows.any((e) => e.eventId == eventId)) {
        await WidgetsBinding.instance.endOfFrame;
        if (mounted) await scrollToEventId(eventId);
        return;
      }
      if (!_hasMore || historyError != null) break;
      await _pageForJump();
      if (!mounted) return;
    }
    final source = widget.initialSourceRoomId;
    if (source == null || !mounted) return;
    context.go(personSourceChatLocation(group.id, source, eventId: eventId));
  }

  // ---------------------------------------------------------------------
  // Live updates, scroll anchor and read observation.

  /// Source timelines report many updates per sync batch; apply them once
  /// per frame (before layout, so the anchor is read from the old layout).
  void _timelineChanged() {
    // A membership change of a source arrives through its timeline.
    _routingCache = null;
    if (!mounted) return;
    // Before the coalescing: while paused no frame runs.
    if (_awaySince != null) _maybeBoundTimelines();
    if (_timelineChangeScheduled) return;
    _timelineChangeScheduled = true;
    SchedulerBinding.instance.scheduleFrameCallback((_) {
      _timelineChangeScheduled = false;
      _applyTimelineChange();
    });
  }

  /// The topmost visible row and its screen position, from the mounted
  /// scroll tags of the current rows.
  (String, double)? _visibleAnchor() {
    if (!scrollController.hasClients) return null;
    final viewport = scrollController.position.context.storageContext
        .findRenderObject();
    if (viewport is! RenderBox || !viewport.hasSize) return null;
    final visible = viewport.localToGlobal(Offset.zero) & viewport.size;
    (String, double)? result;
    for (final entry in scrollController.tagMap.entries) {
      if (entry.key < 0 || entry.key >= _rows.length) continue;
      final box = entry.value.context.findRenderObject();
      if (box is! RenderBox || !box.hasSize || !box.attached) continue;
      final rect = box.localToGlobal(Offset.zero) & box.size;
      if (!visible.overlaps(rect)) continue;
      if (result == null || rect.top < result.$2) {
        result = (_rowKey(_rows[entry.key]), rect.top);
      }
    }
    return result;
  }

  double? _rowTop(String key) {
    final index = _rows.indexWhere((e) => _rowKey(e) == key);
    if (index < 0) return null;
    final box = scrollController.tagMap[index]?.context.findRenderObject();
    if (box is! RenderBox || !box.hasSize || !box.attached) return null;
    return box.localToGlobal(Offset.zero).dy;
  }

  /// The row to keep in place while rows change; null at the bottom, where
  /// new messages push the list up.
  (String, double)? _scrollAnchor() =>
      scrollController.hasClients && scrollController.offset > 80
      ? _visibleAnchor()
      : null;

  void _applyTimelineChange() {
    // Before the first rows are shown they are collected, not drawn.
    if (!mounted || !_published) return;
    // The local echo of anything sent here.
    if (_unreadNotShown &&
        timelines.values.any(
          (t) => t.events.firstOrNull?.status.isSending ?? false,
        )) {
      _unreadNotShown = false;
    }
    final anchor = _scrollAnchor();
    _recomputeMerged();
    // Only the update that brought a message animates it; any later update
    // (status, decryption, edits) must not replay it on a rebuilt row.
    animateInEventId = null;
    if (_liveUpdatePending && !loading && !historyLoading && anchor != null) {
      final previousLatest = _latestSeen;
      _newBelow += _rows
          .where(
            (row) =>
                !_seenRows.contains(_rowKey(row)) &&
                previousLatest != null &&
                !row.originServerTs.isBefore(previousLatest),
          )
          .length;
    }
    if (_liveUpdatePending && !loading && !historyLoading && anchor == null) {
      final previousLatest = _latestSeen;
      final fresh = _rows.firstWhereOrNull(
        (row) =>
            !_seenRows.contains(_rowKey(row)) &&
            previousLatest != null &&
            !row.originServerTs.isBefore(previousLatest),
      );
      if (fresh != null) {
        animateInEventId = fresh.transactionId ?? fresh.eventId;
      }
    }
    _markSeen();
    _liveUpdatePending = false;
    for (final t in timelines.values) {
      _requestKeys(t);
    }
    setState(() {});
    _scheduleVisibilityScan();
    _keepAnchor(anchor);
  }

  void _keepAnchor((String, double)? anchor) {
    if (anchor == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !scrollController.hasClients) return;
      final after = _rowTop(anchor.$1);
      if (after == null) return;
      final restored = notionRestoredScrollOffset(
        scrollController.offset,
        anchor.$2,
        after,
        reverse: true,
      );
      scrollController.jumpTo(
        restored.clamp(
          scrollController.position.minScrollExtent,
          scrollController.position.maxScrollExtent,
        ),
      );
    });
  }

  void _onScroll() {
    if (_unreadNotShown &&
        scrollController.hasClients &&
        (scrollController.offset > 0 ||
            scrollController.position.userScrollDirection !=
                ScrollDirection.idle)) {
      _unreadNotShown = false;
    }
    final up = scrollController.hasClients && scrollController.offset > 120;
    if (mounted && up != _scrolledUp) {
      setState(() {
        _scrolledUp = up;
        if (!up) _newBelow = 0;
      });
    }
    _scrollScanTimer ??= Timer(const Duration(milliseconds: 200), () {
      _scrollScanTimer = null;
      _observeVisibleRows();
    });
  }

  /// One visibility pass after the frame in which rows were (re)built.
  void _scheduleVisibilityScan() {
    if (_visibilityScanScheduled) return;
    _visibilityScanScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _visibilityScanScheduled = false;
      _observeVisibleRows();
    });
  }

  /// Observes (and, when policy allows, marks read) the newest visible source
  /// event per room. Rows built ahead in the cache extent are not visible
  /// and are picked up by the scroll-driven pass once they appear.
  void _observeVisibleRows() {
    if (mounted) _settleWaiting();
    // Local only: clears every member's notification at the newest message.
    // A source with messages held back is open all the same.
    if (mounted) {
      SeenChatNotifications.seen(
        context,
        [for (final timeline in timelines.values) timeline.room],
        held: _waiting.keys,
        atBottom: () =>
            !_hold.value &&
            !_unreadNotShown &&
            scrollController.hasClients &&
            scrollController.offset <= 1,
      );
    }
    // Nothing is seen while the list is still being positioned, invisible.
    if (!mounted ||
        _hold.value ||
        _unreadNotShown ||
        !PersonalPrivacy.surfaceUnlocked ||
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed ||
        ModalRoute.of(context)?.isCurrent == false ||
        !scrollController.hasClients) {
      return;
    }
    final viewport = scrollController.position.context.storageContext
        .findRenderObject();
    if (viewport is! RenderBox || !viewport.hasSize) return;
    final visible = viewport.localToGlobal(Offset.zero) & viewport.size;
    final newest = <String, Event>{};
    for (final entry in scrollController.tagMap.entries) {
      if (entry.key < 0 || entry.key >= _rows.length) continue;
      final event = _rows[entry.key];
      if (!event.eventId.startsWith(r'$')) continue;
      // Reading its newest message would read the ones held back.
      if (_waiting.containsKey(event.room.id)) continue;
      final box = entry.value.context.findRenderObject();
      if (box is! RenderBox || !box.hasSize || !box.attached) continue;
      final rect = box.localToGlobal(Offset.zero) & box.size;
      if (!visible.overlaps(rect)) continue;
      final current = newest[event.room.id];
      if (current == null ||
          event.originServerTs.isAfter(current.originServerTs)) {
        newest[event.room.id] = event;
      }
    }
    final atBottom = scrollController.offset <= 1;
    for (final seen in newest.values) {
      // The newest row of a source on its live timeline: the marker goes to
      // its newest event of any type (a reaction the server counts is no
      // row), see [sourceReadTarget].
      final timeline = timelines[seen.room.id];
      final event = sourceReadTarget(
        seen,
        newestRow: _rows.firstWhereOrNull((row) => row.room.id == seen.room.id),
        loaded: timeline?.events ?? const [],
        live: timeline != null && timeline.allowNewEvent,
      );
      // Where an incognito reopen starts (device-local, never sent).
      if (atBottom && !PersonalPrivacy.policy.allowAutomaticRead) {
        SeenPositions.instance.record(
          seen.room,
          seen.eventId,
          originServerTs: seen.originServerTs,
        );
      }
      final old = viewed[event.room.id];
      if (old == null || event.originServerTs.isAfter(old.originServerTs)) {
        viewed[event.room.id] = event;
        PersonalPrivacy.observe(event.room, event.eventId);
        if (PersonalPrivacy.policy.allowAutomaticRead) {
          unawaited(PersonalPrivacy.markRead(event.room, event.eventId));
        }
      }
    }
  }

  // ---------------------------------------------------------------------
  // Send routing.

  SendTarget get target {
    final edit = editEvent;
    if (edit != null) {
      return SendTarget(
        conversation: personal.ref(edit.room),
        readUpToEventId: viewed[edit.room.id]?.eventId,
      );
    }
    if (replyEvent == null && _draftTarget != null) return _draftTarget!;
    var recent = _recentRoutable;
    final confirmed = _confirmedOutgoing;
    if (confirmed != null &&
        (recent == null || confirmed.timestamp.isAfter(recent.timestamp))) {
      recent = confirmed;
    }
    final (available, automatic) = _routing;
    final routed = MergedSendRouter.resolve(
      group: group,
      now: DateTime.now(),
      recentEvent: recent,
      override: replyEvent == null ? selectedNetwork : null,
      replyTo: replyEvent == null ? null : personal.source(replyEvent!),
      automatic: automatic,
      available: available,
    );
    return SendTarget(
      conversation: routed.conversation,
      readUpToEventId: viewed[routed.conversation.roomId]?.eventId,
    );
  }

  /// Members that can receive messages now (joined, not shown by another
  /// person) and whether the person routes automatically ("Send messages
  /// via" on the person page). Cached between store and timeline changes;
  /// a cached source that was left meanwhile recomputes it.
  (Set<ConversationRef>, bool) get _routing {
    final cached = _routingCache;
    if (cached != null &&
        cached.$1.every(
          (ref) =>
              personal.client.getRoomById(ref.roomId)?.membership ==
              Membership.join,
        )) {
      return cached;
    }
    final projection = InboxProjection.snapshot(personal);
    return _routingCache = (
      {
        for (final source in projection.sourcesOf(group))
          if (source.sendable) source.member,
      },
      projection.preferencesFor(group.id).routing == PersonRouting.automatic,
    );
  }

  /// The send target room; null when the source is unavailable here.
  Room? get _targetRoom {
    final conversation = target.conversation;
    if (conversation.accountId != personal.client.userID) return null;
    return personal.client.getRoomById(conversation.roomId);
  }

  /// Any loaded or known member room, for chrome when the target is gone.
  Room? get _anyRoom =>
      _targetRoom ??
      timelines.values.firstOrNull?.room ??
      group.members
          .map((m) => personal.client.getRoomById(m.roomId))
          .whereType<Room>()
          .firstOrNull;

  /// A source removed from the person must not stay the send target: the
  /// router refuses non-members (an exception in every build) and a saved
  /// draft target would send outside the person.
  void _dropRemovedSources() {
    final members = group.members;
    if (selectedNetwork != null && !members.contains(selectedNetwork)) {
      selectedNetwork = null;
    }
    final confirmed = _confirmedOutgoing;
    if (confirmed != null && !members.contains(confirmed.source.conversation)) {
      _confirmedOutgoing = null;
    }
    final reply = replyEvent;
    if (reply != null && !members.contains(personal.ref(reply.room))) {
      replyEvent = null;
    }
    final draft = _draftTarget;
    if (draft != null && !members.contains(draft.conversation)) {
      _draftTarget = null;
      if (sendController.text.isNotEmpty) {
        _needsNetworkChoice = true;
        problem =
            'This draft belongs to a source outside this person. Choose a network before sending.';
      }
    }
  }

  void _rememberAccepted(SendTarget target, String eventId, DateTime at) {
    if (!eventId.startsWith(r'$')) return;
    _confirmedOutgoing = MergedEvent<Object?>(
      source: SourceEventRef(
        conversation: target.conversation,
        eventId: eventId,
      ),
      timestamp: at,
      isOutgoing: true,
      value: null,
    );
  }

  void _releaseEmptyDraftSource() {
    if (sendController.text.isNotEmpty ||
        replyEvent != null ||
        editEvent != null) {
      return;
    }
    _draftTarget = null;
    selectedNetwork = null;
  }

  void _notify(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  bool _stillHere() =>
      mounted && identical(Matrix.of(context).client, personal.client);

  Future<void> _draft() async {
    if (_needsNetworkChoice || editEvent != null) return;
    final text = sendController.text;
    final frozen = text.isEmpty ? target : (_draftTarget ??= target);
    try {
      await personal.savePersonalDraft(
        'draft:person:${group.id}',
        frozen,
        text,
      );
      _savedDraftText = text;
    } catch (_) {
      _notify('The draft was not synced. Your text remains in the editor.');
    }
  }

  // ---------------------------------------------------------------------
  // ConversationTimelineSource.

  @override
  List<Event>? get conversationEvents => !_published && loading ? null : _rows;

  @override
  Timeline? timelineFor(Event event) => timelines[event.room.id];

  @override
  Room get room => _anyRoom!;

  @override
  Set<String> get conversationRoomIds => timelines.keys.toSet();

  @override
  List<Room> get typingRooms => [for (final t in timelines.values) t.room];

  @override
  ({ChatTheme? theme}) get conversationPalette {
    final projection = InboxProjection.snapshot(personal);
    final person = effectiveChatTheme(
      projection.metadataForEntity('person:${group.id}').theme,
    );
    if (person != null) return (theme: person);
    final sources = projection.activeSourcesOf(group);
    final room =
        sources.where((room) => room.id == group.defaultRoomId).firstOrNull ??
        sources.firstOrNull;
    return (
      theme: room == null
          ? null
          : effectiveChatTheme(projection.metadataForEntity(room.id).theme),
    );
  }

  @override
  String? get activeThreadId => null;

  @override
  String? get threadLastEventId => null;

  @override
  Set<String> get bigEmojis => ChatController.defaultBigEmojis;

  @override
  bool get canLoadHistory => _waiting.isEmpty ? _hasMore : _shownHasMore;

  @override
  bool get isLoadingHistory => historyLoading;

  @override
  bool get autoLoadHistory =>
      historyError == null &&
      !historyLoading &&
      // [_fillWaiting] goes first.
      (_waiting.isEmpty ||
          !(_fillingWaiting || _fillScheduled || _fillPending)) &&
      PersonalPrivacy.surfaceUnlocked;

  /// Pages only the sources that limit the merged history (the newest
  /// "oldest loaded" event), in parallel, so one long source does not hold
  /// the others back. [_waiting] sources have their own way ([_fillWaiting]).
  @override
  Future<void> requestHistory([dynamic _]) async {
    final page = await _requestPage(waiting: false);
    // The reader goes on: so do the waiting sources.
    if (mounted && _fillPaused && page == _HistoryPage.loaded) _scheduleFill();
  }

  /// One older page of the [waiting] sources, or of all the others.
  Future<_HistoryPage> _requestPage({required bool waiting}) async {
    if (historyLoading || !PersonalPrivacy.surfaceUnlocked || !_stillHere()) {
      return _HistoryPage.skipped;
    }
    if (!_hasMore) return _HistoryPage.none;
    final privacyGeneration = PersonalPrivacy.surfaceGeneration;
    final generation = _generation;
    // The merged history is complete only down to the newest "loaded back
    // to" of a source with more history; that source (or an empty one) is
    // the one to page.
    final pageable = [
      for (final t in timelines.values)
        if (_pageable(t) && _waiting.containsKey(t.room.id) == waiting) t,
    ];
    DateTime? frontier;
    for (final t in pageable) {
      final oldest = _coverage(t);
      if (oldest != null && (frontier == null || oldest.isAfter(frontier))) {
        frontier = oldest;
      }
    }
    final sources = [
      for (final t in pageable)
        if (_coverage(t) == null ||
            frontier == null ||
            !_coverage(t)!.isBefore(frontier))
          t,
    ];
    if (sources.isEmpty) return _HistoryPage.none;
    setState(() {
      historyLoading = true;
      historyError = null;
      _listRevision++;
    });
    var stalled = false, failed = false;
    await Future.wait(
      sources.map((t) async {
        final before = (
          t.events.length,
          t.room.prev_batch,
          t.events.lastOrNull?.eventId,
        );
        try {
          await t.requestHistory(historyCount: 50);
          _requestKeys(t);
          if (_pageable(t) &&
              before ==
                  (
                    t.events.length,
                    t.room.prev_batch,
                    t.events.lastOrNull?.eventId,
                  )) {
            stalled = true;
          }
        } catch (_) {
          failed = true;
        }
      }),
    );
    if (!mounted) return _HistoryPage.skipped;
    final current =
        generation == _generation &&
        PersonalPrivacy.surfaceGeneration == privacyGeneration &&
        _stillHere();
    setState(() {
      historyLoading = false;
      if (current) {
        historyError = failed
            ? 'Some older history could not load. Retry.'
            : stalled
            ? 'One source did not advance. Retry loading older messages.'
            : null;
      }
      _recomputeMerged();
      _markSeen();
    });
    if (!failed && !stalled) return _HistoryPage.loaded;
    // Behind the lock or in the background a request may simply be cut off.
    return current ? _HistoryPage.failed : _HistoryPage.skipped;
  }

  @override
  bool get canLoadFuture => false;

  @override
  bool get autoLoadFuture => false;

  @override
  bool get isLoadingFuture => false;

  @override
  Future<void> requestFuture({bool quiet = false}) async {}

  @override
  void mentionSender(Event event) {
    final target = _targetRoom;
    if (target == null) return;
    final sameSource = target.id == event.room.id;
    final sender =
        !sameSource && event.senderId == event.room.directChatMatrixIDForDisplay
        ? target.directChatMatrixIDForDisplay
        : event.senderId;
    final user = sameSource
        ? event.senderFromMemoryOrFallback
        : sender == null
        ? null
        : target.getState(EventTypes.RoomMember, sender)?.asUser(target);
    if (user == null || user.membership != Membership.join) return;
    insertUserMention(sendController, user);
    onInputBarChanged(sendController.text);
    inputFocus.requestFocus();
  }

  /// Raw message source: developer options only (CS-23), also when a
  /// deleted or unknown message row is tapped.
  @override
  void showEventInfo(Event event) {
    if (DeveloperOptions.enabled) event.showInfoDialog(context);
  }

  @override
  Future<void> scrollToEventId(
    String eventId, {
    bool highlightEvent = true,
  }) async {
    if (!mounted) return;
    final index = _rows.indexWhere((e) => e.eventId == eventId);
    if (index < 0) {
      // Only reply previews ask for unloaded events; the original lives in
      // the replying message's source, which opens at that event.
      final room = _rows
          .firstWhereOrNull(
            (e) => e.inReplyToEventId(includingFallback: false) == eventId,
          )
          ?.room;
      if (room != null) {
        context.go(
          personSourceChatLocation(group.id, room.id, eventId: eventId),
        );
      }
      return;
    }
    if (highlightEvent) {
      setState(() {
        scrollToEventIdMarker = eventId;
        _listRevision++;
      });
    }
    // Scroll tags carry the row index (the footer is not tagged).
    await scrollController.scrollToIndex(
      index,
      duration: ChatLoomThemes.animationDuration,
      preferPosition: AutoScrollPosition.middle,
    );
    // The landed-on message flashes once (its bubble finishes the flash by
    // itself); clearing the marker keeps later rebuilds from replaying it.
    if (mounted && highlightEvent && scrollToEventIdMarker == eventId) {
      setState(() {
        scrollToEventIdMarker = null;
        _listRevision++;
      });
    }
  }

  @override
  void expandEventsFrom(Event event, bool expand) {}

  @override
  int? findChildIndexCallback(Key key, Map<String, int> thisEventsKeyMap) {
    if (key is! ValueKey) return null;
    final eventId = key.value;
    if (eventId is! String) return null;
    final index = thisEventsKeyMap[eventId];
    // +1: index 0 is the typing/seen footer at the bottom.
    return index == null ? null : index + 1;
  }

  @override
  void Function(String eventId)? get threadOpener => null;

  @override
  String? sourceLabelFor(Event event) =>
      'via ${notionNetworkLabel(PersonalClient.networkOf(event.room))}';

  @override
  bool seriesBoundary(Event event) => _boundaries[_rowKey(event)] ?? false;

  @override
  bool get strictCapabilities => true;

  // ---------------------------------------------------------------------
  // Message actions (reply, edit, delete, copy, forward, retry), one message
  // at a time from its long-press menu.

  void _lockTo(Room room) {
    _draftTarget = SendTarget(
      conversation: personal.ref(room),
      readUpToEventId: viewed[room.id]?.eventId,
    );
  }

  @override
  void replyAction({Event? replyTo}) {
    final event = replyTo;
    if (event == null) return;
    final room = personal.client.getRoomById(event.room.id);
    if (room == null ||
        event.room.client != personal.client ||
        event.redacted ||
        !RoomCapabilities.forFeature(
          BridgeFeature.reply,
          room,
          event: event,
        ).allowed) {
      _notify('Replies are not available for this message in its network.');
      return;
    }
    setState(() {
      if (editEvent != null) {
        sendController.text = _pendingText;
        _pendingText = '';
        editEvent = null;
      }
      replyEvent = event;
      _lockTo(room);
    });
    inputFocus.requestFocus();
    unawaited(_draft());
  }

  bool _canEdit(Event event) =>
      event.senderId == personal.client.userID &&
      ConversationMessageActions.canEditContent(
        event,
        timelineFor(event),
        strict: true,
      );

  /// Own messages the source network can delete for everyone; a sending
  /// one is deleted as soon as it goes through (never a ghost delivery).
  bool _canRedact(Event event) =>
      !event.redacted &&
      event.senderId == personal.client.userID &&
      (event.status.isSending ||
          (event.status.isSent &&
              event.canRedact &&
              ConversationMessageActions.canDeleteForEveryone(
                event,
                strict: true,
              )));

  /// Sent media only: an unsent file is still on this device.
  bool _canSave(Event event) =>
      !event.redacted &&
      event.status.isSent &&
      {
        MessageTypes.Video,
        MessageTypes.Image,
        MessageTypes.Sticker,
        MessageTypes.Audio,
        MessageTypes.File,
      }.contains(event.messageType);

  void editEventAction(Event event) {
    if (!_canEdit(event)) return;
    final timeline = timelineFor(event);
    if (timeline == null) return;
    setState(() {
      _pendingText = sendController.text;
      editEvent = event;
      replyEvent = null;
      sendController.text = event
          .getDisplayEvent(timeline)
          .calcLocalizedBodyFallback(
            MatrixLocals(L10n.of(context)),
            withSenderNamePrefix: false,
            hideReply: true,
          );
      _inputEmpty = sendController.text.isEmpty;
    });
    inputFocus.requestFocus();
  }

  /// ↑ in the empty composer (desktop): the newest own text message that
  /// its network can still edit.
  void _editLastOwnMessage() {
    final last = _rows.firstWhereOrNull(
      (event) =>
          event.type == EventTypes.Message &&
          event.messageType == MessageTypes.Text &&
          event.status.isSent &&
          !event.redacted &&
          _canEdit(event),
    );
    if (last != null) editEventAction(last);
  }

  @override
  void cancelReplyEventAction() {
    setState(() {
      if (editEvent != null) {
        sendController.text = _pendingText;
        _pendingText = '';
        _inputEmpty = sendController.text.isEmpty;
      }
      replyEvent = null;
      editEvent = null;
      if (sendController.text.isEmpty) _draftTarget = null;
    });
    unawaited(_draft());
  }

  Event _display(Event event) {
    final timeline = timelineFor(event);
    return timeline == null ? event : event.getDisplayEvent(timeline);
  }

  void _copy(Event event) {
    Clipboard.setData(ClipboardData(text: _display(event).body));
    unawaited(showCopiedNotice(context, L10n.of(context).copiedToClipboard));
  }

  Future<void> _redact(Event event) => MessageDeletions.delete(
    context,
    event,
    timeline: timelineFor(event),
    refresh: () {
      if (mounted) setState(_recomputeMerged);
    },
  );

  /// Removes a message that failed to send.
  Future<void> deleteErrorEventAction(Event event) async {
    if (event.status != EventStatus.error) return;
    try {
      // Its outbox attempt goes too: nothing may send it later.
      await MessageDeliveryActions.discard(event);
    } catch (_) {
      _notify('The unsent message could not be removed.');
    }
    if (mounted) setState(() => _listRevision++);
  }

  Future<void> _forward(Event event) async {
    final forward = _display(event);
    if (!RoundMediaPolicy.fromContent(forward.content).canForward) {
      _notify('This message cannot be forwarded.');
      return;
    }
    if (RoundVideoDescriptor.fromContent(forward.content) != null) {
      await TelegramRoundService.of(
        forward.room.client,
      ).showForwardPicker(context, forward);
      return;
    }
    await showForwardSheet(
      context,
      items: [
        for (final content in GalleryContent.forwardContents(
          forward.content.copy(),
        ))
          ContentShareItem(content),
      ],
    );
  }

  /// Sends a failed message (and its failed edits) again.
  void sendAgainAction(Event event) {
    if (RoundVideoDescriptor.fromContent(event.content) != null) {
      final txid =
          event.unsigned?.tryGet<String>('transaction_id') ?? event.eventId;
      final match = RegExp(r'^round-([A-Za-z0-9_-]{1,128})$').firstMatch(txid);
      if (match != null) {
        unawaited(
          TelegramRoundService.of(event.room.client)
              .retry(match[1]!, stillCurrent: _stillHere)
              .then<void>((_) {}, onError: (Object _) {}),
        );
      }
      return;
    }
    if (event.status.isError) {
      // Files go through the outgoing media queue (upload shown again).
      unawaited(
        MessageDeliveryActions.sendAgain(event).catchError((Object _) {}),
      );
    }
    final timeline = timelineFor(event);
    if (timeline != null) {
      for (final edit
          in event
              .aggregatedEvents(timeline, RelationshipTypes.edit)
              .where((e) => e.status.isError)) {
        // Outbox edits retry in the outbox; the SDK rethrows only a
        // refusal. Explain it.
        unawaited(
          MessageDeliveryActions.sendAgain(edit).then<void>(
            (_) {},
            onError: (Object error, StackTrace stack) => ErrorReporter.action(
              mounted ? context : null,
              action: ErrorAction.send,
            ).onErrorCallback(error, stack),
          ),
        );
      }
    }
    setState(() => _listRevision++);
  }

  Future<void> _bookmark(Event event) =>
      MessageBookmarks.toggle(context, personal, event);

  void _openSource(Event event) => context.go(
    personSourceChatLocation(group.id, event.room.id, eventId: event.eventId),
  );

  /// The long-press menu of one merged row: the actions its own source
  /// network allows (strict capabilities), plus open-in-source and bookmark.
  @override
  List<ConversationMessageAction> messageActions(
    BuildContext context,
    Event event, {
    List<Event>? album,
  }) {
    final l10n = L10n.of(context);
    final display = _display(event);
    final failed = event.status.isError || display.status.isError;
    final sent = event.status.isSent;
    return [
      if (failed) ...[
        ConversationMessageAction(
          icon: Icons.send_outlined,
          label: l10n.tryToSendAgain,
          // Through the outbox attempt (same transaction ID), like the
          // bubble's own failure line.
          onSelected: () {
            final timeline = timelineFor(event);
            if (timeline == null) return sendAgainAction(event);
            unawaited(MessageDeliveryActions.retry(context, event, timeline));
          },
        ),
        ConversationMessageAction(
          icon: Icons.delete_forever_outlined,
          label: l10n.delete,
          destructive: true,
          onSelected: () {
            final timeline = timelineFor(event);
            if (timeline == null) {
              unawaited(deleteErrorEventAction(event));
              return;
            }
            unawaited(MessageDeliveryActions.delete(context, event, timeline));
          },
        ),
      ],
      if (ConversationMessageActions.canReply(event, strict: true))
        ConversationMessageAction(
          icon: Icons.reply_rounded,
          label: l10n.reply,
          onSelected: () => replyAction(replyTo: event),
        ),
      if (_canEdit(event))
        ConversationMessageAction(
          icon: Icons.edit_outlined,
          label: l10n.edit,
          onSelected: () => editEventAction(event),
        ),
      if (conversationMessageHasText(display))
        ConversationMessageAction(
          icon: Icons.copy_outlined,
          label: l10n.copy,
          onSelected: () => _copy(event),
        ),
      // FX-20: Telegram's link sheet "Copy link".
      ...messageLinkActions(this.context, display),
      if (conversationMessageSelectable(display))
        ConversationMessageAction(
          icon: Icons.text_fields_rounded,
          label: 'Select text',
          onSelected: () =>
              showConversationTextSelection(this.context, display.body),
        ),
      if (sent &&
          !event.redacted &&
          RoundMediaPolicy.fromContent(display.content).canForward)
        ConversationMessageAction(
          icon: Icons.forward_outlined,
          label: l10n.forward,
          onSelected: () => _forward(event),
        ),
      if (sent)
        ConversationMessageAction(
          icon: Icons.open_in_new_outlined,
          label: 'Open in source chat',
          onSelected: () => _openSource(event),
        ),
      if (MessageBookmarks.canBookmark(event))
        ConversationMessageAction(
          icon: MessageBookmarks.isBookmarked(personal, event)
              ? Icons.bookmark
              : Icons.bookmark_outline,
          label: MessageBookmarks.isBookmarked(personal, event)
              ? 'Remove bookmark'
              : 'Bookmark',
          onSelected: () => _bookmark(event),
        ),
      if (canRemindAbout(event))
        ConversationMessageAction(
          icon: Icons.alarm_outlined,
          label: 'Remind me',
          onSelected: () => unawaited(
            requestMessageReminder(
              this.context,
              personal,
              event,
              timeline: timelineFor(event),
              isCurrent: () =>
                  _stillHere() &&
                  group.members.any((m) => m.roomId == event.room.id),
            ),
          ),
        ),
      // Stickers: favourite, view pack; GIFs: save (Telegram).
      ...stickerMessageActions(context, display),
      // Save (gallery/Downloads on Android), Save as…, Copy image (macOS).
      ...mediaExportMenuActions(
        this.context,
        display,
        // View-once media is never saved from ChatLoom (BR-10).
        canSave: _canSave(display) && !isViewLimited(display),
        album: album,
      ),
      // Raw message source: developer options only (CS-23).
      if (DeveloperOptions.enabled)
        ConversationMessageAction(
          icon: Icons.info_outlined,
          label: l10n.messageInfo,
          onSelected: () => showEventInfo(event),
        ),
      // FX-16: hidden in ChatLoom only, never redacted or sent.
      if (HiddenMessages.canHide(event))
        ConversationMessageAction(
          icon: Icons.visibility_off_outlined,
          label: 'Remove for you',
          onSelected: () => HiddenMessages.hideWithUndo(this.context, event),
        ),
      if (!failed && _canRedact(event))
        ConversationMessageAction(
          icon: Icons.delete_outlined,
          label: deleteForEveryoneLabel,
          destructive: true,
          onSelected: () => _redact(event),
        ),
    ];
  }

  // ---------------------------------------------------------------------
  // ConversationComposerHost.

  @override
  Client get sendingClient => personal.client;

  @override
  bool get composerEnabled =>
      !sending && !loading && !_needsNetworkChoice && _targetRoom != null;

  @override
  bool get composerBusy => sending;

  @override
  bool get allowsAccountSwitch => false;

  @override
  List<Client?> get currentRoomBundle => [personal.client];

  @override
  void setSendingClient(Client client) {}

  @override
  Widget buildComposerSource(BuildContext context) {
    final channel = target.conversation;
    final missing = _targetRoom == null;
    final locked = replyEvent != null || editEvent != null;
    return ConversationSourceChip(
      network: channel.network,
      label: _needsNetworkChoice
          ? 'Choose source'
          : missing
          ? '${notionNetworkLabel(channel.network)} · unavailable'
          : null,
      hint: _needsNetworkChoice
          ? ConversationSourceHint.choose
          : missing
          ? ConversationSourceHint.unavailable
          : ConversationSourceHint.none,
      locked: locked,
      onPressed: group.members.length > 1 && !sending && !locked
          ? _chooseSource
          : null,
    );
  }

  /// The person's sources for "Send via", with why one cannot be chosen.
  List<ConversationSourceOption> _sourceOptions(PersonGroup frozenGroup) => [
    for (final member in frozenGroup.members)
      if (personal.client.getRoomById(member.roomId) case final room?)
        ConversationSourceOption(
          conversation: member,
          title: room.getLocalizedDisplayname(),
          // Telegram-like: what the choice means, never "Source 2".
          subtitle: [
            if (member.roomId == frozenGroup.defaultRoomId) 'Default',
            ?personSourceActivity(context, room),
          ].join(' · ').nullIfEmpty,
          available:
              member.accountId == personal.client.userID &&
              _routing.$1.contains(member) &&
              room.canSendDefaultMessages,
          unavailableReason: _routing.$1.contains(member)
              ? 'Sending is not available on this network right now'
              : 'This chat is no longer part of this conversation',
        )
      else
        ConversationSourceOption(
          conversation: member,
          title: 'Chat no longer available',
          available: false,
          unavailableReason: 'Left or deleted',
        ),
  ];

  /// One picker at a time: a second tap before the sheet is up is ignored.
  bool _choosingSource = false;

  Future<void> _chooseSource() async {
    if (_choosingSource || replyEvent != null || editEvent != null || sending) {
      return;
    }
    final frozenGroup = group;
    final frozenReply = replyEvent;
    final wasFocused = inputFocus.hasFocus;
    _choosingSource = true;
    final value = await showConversationSourcePicker(
      context,
      selected: _needsNetworkChoice ? null : target.conversation,
      sources: _sourceOptions(frozenGroup),
    ).whenComplete(() => _choosingSource = false);
    // The keyboard stays up across the switch (Telegram, Messenger).
    if (wasFocused && mounted && !inputFocus.hasFocus) {
      inputFocus.requestFocus();
    }
    // Store notifications re-read the person while the picker is open (a new
    // object for the same group); only a change of its sources voids the
    // choice. Dropping it on identity made a tap on a network do nothing.
    if (value == null ||
        !mounted ||
        widget.group.id != frozenGroup.id ||
        !samePersonMembers(widget.group, frozenGroup) ||
        !identical(widget.personal, personal) ||
        !identical(Matrix.of(context).client, personal.client) ||
        replyEvent != frozenReply ||
        replyEvent != null ||
        editEvent != null ||
        sending ||
        !group.members.contains(value) ||
        value.accountId != personal.client.userID) {
      return;
    }
    final room = personal.client.getRoomById(value.roomId);
    if (room == null ||
        room.membership != Membership.join ||
        !room.canSendDefaultMessages) {
      return;
    }
    // Choosing the network already in use changes nothing: no rebuild, no
    // private-store write, no journal publication.
    if (!_needsNetworkChoice &&
        selectedNetwork == value &&
        _draftTarget?.conversation == value) {
      return;
    }
    setState(() {
      selectedNetwork = value;
      _draftTarget = SendTarget(
        conversation: value,
        readUpToEventId: viewed[value.roomId]?.eventId,
      );
      if (_needsNetworkChoice) problem = null;
      _needsNetworkChoice = false;
    });
    // The previous network must not keep showing "typing…".
    if (_typingRoom != null && _typingRoom!.id != value.roomId) _stopTyping();
    await _draft();
  }

  /// The editor hint names the network the next message goes to, so a
  /// switch is confirmed where the user is about to type.
  @override
  String get composerHint {
    if (_needsNetworkChoice || _targetRoom == null) return 'Message…';
    return 'Message via ${notionNetworkLabel(target.conversation.network)}';
  }

  @override
  void emojiPickerAction() {
    if (showEmojiPicker) {
      inputFocus.requestFocus();
    } else {
      inputFocus.unfocus();
    }
    setState(() => showEmojiPicker = !showEmojiPicker);
  }

  @override
  void hideEmojiPicker() => setState(() => showEmojiPicker = false);

  void _inputFocusChanged() {
    if (showEmojiPicker && inputFocus.hasFocus) {
      setState(() => showEmojiPicker = false);
    }
  }

  @override
  void onEmojiSelected(Category? category, Emoji? emoji) {
    if (emoji == null) return;
    final text = sendController.text;
    final selection = sendController.selection;
    final start = selection.baseOffset == -1 ? 0 : selection.baseOffset;
    final newText = text.isEmpty
        ? emoji.emoji
        : text.replaceRange(selection.start, selection.end, emoji.emoji);
    sendController.value = TextEditingValue(
      text: newText,
      selection: TextSelection.collapsed(offset: start + emoji.emoji.length),
    );
    onInputBarChanged(sendController.text);
  }

  @override
  void emojiPickerBackspace() {
    sendController
      ..text = sendController.text.characters.skipLast(1).toString()
      ..selection = TextSelection.fromPosition(
        TextPosition(offset: sendController.text.length),
      );
    onInputBarChanged(sendController.text);
  }

  /// Typing rebuilds only the composer, and only when the field flips
  /// between empty and non-empty (send vs. record button).
  @override
  void onInputBarChanged(String text) {
    if (text.isEmpty && editEvent == null && replyEvent == null) {
      _releaseEmptyDraftSource();
      if (_needsNetworkChoice) {
        _needsNetworkChoice = false;
        problem = null;
      }
    }
    if (_inputEmpty != text.isEmpty) {
      setState(() => _inputEmpty = text.isEmpty);
    }
    if (editEvent == null) {
      if (text.isNotEmpty) _draftTarget ??= target;
      _draftTimer?.cancel();
      _draftTimer = Timer(const Duration(milliseconds: 500), _draft);
    }
    _typing(text.isNotEmpty);
  }

  /// Typing notifications follow the private policy, like ordinary chats.
  void _typing(bool typing) {
    final room = _targetRoom;
    if (!PersonalPrivacy.policy.allowTyping || room == null) return;
    if (!typing) {
      _stopTyping();
      return;
    }
    final sameRoom = identical(_typingRoom, room);
    if (!sameRoom) _stopTyping();
    _typingCoolDown?.cancel();
    _typingCoolDown = Timer(const Duration(seconds: 2), _stopTyping);
    if (sameRoom) return;
    _typingRoom = room;
    _typingTimeout = Timer(const Duration(seconds: 30), () {
      _typingTimeout = null;
      _typingRoom = null;
    });
    PersonalPrivacy.setTyping(
      room,
      true,
      timeout: const Duration(seconds: 30).inMilliseconds,
    );
  }

  void _stopTyping() {
    _typingCoolDown?.cancel();
    _typingCoolDown = null;
    _typingTimeout?.cancel();
    _typingTimeout = null;
    final room = _typingRoom;
    _typingRoom = null;
    if (room != null) PersonalPrivacy.setTyping(room, false);
  }

  @override
  void onInputBarSubmitted(String _) {
    final value = sendController.value;
    if (value.composing.isValid && !value.composing.isCollapsed) return;
    send();
    inputFocus.requestFocus();
  }

  /// Telegram/Messenger send (see `ChatController._sendPersonal`): the
  /// composer empties once the outbox persisted the message, before any
  /// network I/O, and is free for the next message; the source's local echo
  /// shows the network result with Retry. Text stays only when the outbox
  /// could not persist it.
  @override
  Future<void> send() async {
    if (!composerEnabled ||
        sendController.text.trim().isEmpty ||
        !PersonalPrivacy.surfaceUnlocked)
      return;
    final frozen = target;
    final text = sendController.text;
    final replyAtSend = replyEvent;
    final editAtSend = editEvent;
    final privacyGeneration = PersonalPrivacy.surfaceGeneration;
    final draftKey = 'draft:person:${group.id}';
    final sourceRoom = personal.client.getRoomById(frozen.conversation.roomId);
    // Longer than the source network takes: offered as several messages
    // (BR-05).
    final toSend = sourceRoom == null
        ? text
        : _longText.prepare(
            context,
            sourceRoom,
            text,
            editing: editAtSend != null,
            command: false,
            resend: () => unawaited(send()),
          );
    if (toSend == null) return;
    final sent = _MergedSent(
      target: frozen,
      draftKey: draftKey,
      text: toSend,
      reply: replyAtSend,
      edit: editAtSend,
      pendingText: _pendingText,
    );
    bool activeAccount() =>
        _stillHere() && draftKey == 'draft:person:${group.id}';
    // The text, not the whole editing value: an IME that finishes its
    // composing region on the tap does not change the message.
    bool consumeOriginal() =>
        activeAccount() &&
        PersonalPrivacy.surfaceUnlocked &&
        PersonalPrivacy.surfaceGeneration == privacyGeneration &&
        sendController.text == text &&
        identical(replyEvent, replyAtSend) &&
        identical(editEvent, editAtSend) &&
        target.conversation == frozen.conversation;
    _draftTimer?.cancel();
    final room = personal.client.getRoomById(frozen.conversation.roomId);
    if (room == null || !room.canSendDefaultMessages) {
      _notify('The selected source is unavailable. Choose a network manually.');
      return;
    }
    if (editAtSend != null && !_canEdit(editAtSend)) {
      _notify('Editing is not available for this message in its network.');
      return;
    }
    setState(() => sending = true);
    // Tap → durable → bubble → server ack (`send.*` probe points).
    final probe = PersonalPerformanceProbe.span('send');
    final durable = Completer<void>();
    var acknowledged = false;
    void acknowledge() {
      if (acknowledged) return;
      acknowledged = true;
      _durableComposerSends++;
    }

    Future<bool>? draft;
    Future<ImmediateSendResult>? outcome;
    try {
      final proceed = await showTrustUserInRoomDialog(context, room);
      if (!proceed || !consumeOriginal()) return;
      _stopTyping();
      outcome = PersonalPerformanceProbe.runInSpan<Future<ImmediateSendResult>>(
        probe,
        () => personal.sendImmediate(
          room,
          toSend,
          replyTo: replyAtSend,
          editEventId: editAtSend?.eventId,
          onDurable: (attempt) {
            acknowledge();
            probe.mark('durable');
            final saved = draft = _consumeSent(sent);
            // The draft no longer holds the text: an identical message typed
            // later is a new one, never this attempt resumed.
            unawaited(
              saved.then((stored) async {
                if (stored) {
                  await personal.markImmediateConsumed(attempt.actionId);
                }
              }),
            );
            if (!durable.isCompleted) durable.complete();
          },
        ),
      );
      unawaited(
        outcome.then((result) {
          if (result.state == ImmediateSendState.accepted) {
            probe.finish('acked');
          }
        }, onError: (Object _) {}),
      );
      // Free the composer as soon as the message is durable.
      await Future.any<void>([
        durable.future,
        outcome.then<void>((result) {
          if (result.state == ImmediateSendState.accepted) acknowledge();
        }, onError: (Object _) {}),
      ]);
    } catch (_) {
      _notify(
        'Sending was not confirmed. Your draft is preserved. Check the source before retrying.',
      );
    } finally {
      if (mounted && sending) setState(() => sending = false);
    }
    final pending = outcome;
    if (pending != null) {
      unawaited(_finishSend(sent, pending, () => draft));
    }
    // The next part of a split text, once this one is durable.
    _longText.continueWith(sendController.text, (rest) {
      if (!_stillHere() || target.conversation != frozen.conversation) return;
      setState(() {
        sendController.value = TextEditingValue(
          text: rest,
          selection: TextSelection.collapsed(offset: rest.length),
        );
        _inputEmpty = rest.isEmpty;
      });
      unawaited(send());
    });
  }

  /// Empties the composer after the outbox persisted [sent] (keeping only
  /// text typed after the tap), ends its reply/edit, frees the send button
  /// and saves the remaining draft. Returns whether the draft was saved.
  Future<bool> _consumeSent(_MergedSent sent) {
    _draftTimer?.cancel();
    if (_stillHere() && sent.draftKey == 'draft:person:${group.id}') {
      final current = sendController.text;
      final edit = sent.edit;
      final remaining = current == sent.text
          ? (edit != null ? sent.pendingText : '')
          : edit == null && current.startsWith(sent.text)
          ? current.substring(sent.text.length)
          : null;
      setState(() {
        if (remaining != null) {
          sendController.value = TextEditingValue(
            text: remaining,
            selection: TextSelection.collapsed(offset: remaining.length),
          );
        }
        if (identical(replyEvent, sent.reply)) replyEvent = null;
        if (edit != null && identical(editEvent, edit)) {
          editEvent = null;
          _pendingText = '';
        }
        _inputEmpty = sendController.text.isEmpty;
        _releaseEmptyDraftSource();
        sending = false;
      });
      // Telegram: sending brings you to your message.
      if (_scrolledUp && scrollController.hasClients) {
        unawaited(_jumpToLatest());
      }
    }
    return _persistSentDraft(sent.draftKey);
  }

  /// Saves the editor's text as the person's draft until it is stable.
  Future<bool> _persistSentDraft(String draftKey) async {
    bool here() => _stillHere() && draftKey == 'draft:person:${group.id}';
    String current() => editEvent != null ? _pendingText : sendController.text;
    try {
      while (here()) {
        final text = current();
        await personal.savePersonalDraft(
          draftKey,
          _draftTarget ?? target,
          text,
        );
        _savedDraftText = text;
        if (!here() || current() == text) break;
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _finishSend(
    _MergedSent sent,
    Future<ImmediateSendResult> outcome,
    Future<bool>? Function() draft,
  ) async {
    ImmediateSendResult? result;
    try {
      result = await outcome;
    } catch (_) {}
    var drafted = draft();
    if (drafted == null) {
      if (result?.state != ImmediateSendState.accepted) {
        // Never durable: nothing was sent and the text never left.
        _notify(
          result == null
              ? 'Sending was not confirmed. Your draft is preserved. Check the source before retrying.'
              : 'The message could not be saved for sending, so it was not sent. Your text is kept.',
        );
        return;
      }
      // An attempt of an earlier session had already delivered it.
      drafted = _consumeSent(sent);
    }
    final stored = await drafted;
    if (result == null) return;
    if (result.state == ImmediateSendState.accepted) {
      if (mounted && result.eventId != null && sent.edit == null) {
        _rememberAccepted(sent.target, result.eventId!, DateTime.now());
      }
      // The bubble already shows "Sent"; local bookkeeping the user cannot
      // act on is logged, not shown (CS-12).
      if (!stored) {
        Logs().w('[Chat] sent_draft_not_updated');
        return;
      }
      try {
        await personal.completeImmediate(result.actionId);
      } catch (error) {
        logBackgroundError('send_state_retained', error);
        // Still never resumed by an identical later message.
        await personal.markImmediateConsumed(result.actionId);
      }
      return;
    }
    // The source's bubble shows "Not sent · Tap to retry".
    if (personal.localEchoShown(result.transactionId)) return;
    // Rejected before it reached a timeline: nothing was sent.
    unawaited(
      personal.discardImmediate(result.actionId).catchError((Object _) {}),
    );
    _giveBack(sent, switch (result.errorCode) {
      'bridge_unavailable' =>
        'This network does not accept this message right now.',
      'replyUnavailable' => 'The message you replied to is unavailable.',
      'sourceUnavailable' => 'This source is unavailable.',
      _ => 'The message did not reach the server.',
    });
  }

  /// A message that failed before it had a bubble returns to an empty
  /// composer; text the user is typing is never overwritten silently.
  void _giveBack(_MergedSent sent, String reason) {
    if (!_stillHere() || sent.draftKey != 'draft:person:${group.id}') return;
    bool quiet() {
      final current = sendController.text;
      return (current.isEmpty ||
              (sent.edit != null && current == sent.pendingText)) &&
          replyEvent == null &&
          editEvent == null;
    }

    void restore() {
      if (!_stillHere()) return;
      final calm = quiet();
      final current = sendController.text;
      setState(() {
        final value = calm || current.isEmpty
            ? sent.text
            : '${sent.text}\n$current';
        if (calm) {
          replyEvent = sent.reply;
          if (sent.edit != null) {
            _pendingText = current;
            editEvent = sent.edit;
          } else if (sent.reply == null) {
            _draftTarget = sent.target;
          }
        }
        sendController.value = TextEditingValue(
          text: value,
          selection: TextSelection.collapsed(offset: value.length),
        );
        _inputEmpty = sendController.text.isEmpty;
      });
      unawaited(_persistSentDraft(sent.draftKey));
    }

    if (quiet()) {
      restore();
      _notify('Not sent: $reason It is back in the composer.');
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        persist: false,
        content: Text('Not sent: $reason'),
        action: SnackBarAction(label: 'Restore', onPressed: restore),
      ),
    );
  }

  /// Attachments use the same dialog as every other chat ([SendFileDialog]:
  /// preview, caption, editing, compression, a bubble per file), bound to
  /// the frozen source: the bridge's media limits are checked first and a
  /// reply stays with a message of the same source. [pick] runs after the
  /// draft is saved (a picker may take the app to the background).
  Future<void> _attachMedia(
    Future<List<XFile>> Function() pick, {
    bool asFiles = false,
  }) async {
    if (sending || loading || _needsNetworkChoice) return;
    final frozen = target;
    final room = personal.client.getRoomById(frozen.conversation.roomId);
    final oldText = sendController.text;
    final sourceReply = replyEvent;
    _draftTimer?.cancel();
    final key = 'draft:person:${group.id}';
    var mediaAccepted = false;
    setState(() => sending = true);
    try {
      if (room == null ||
          frozen.conversation.accountId != personal.client.userID ||
          !room.canSendDefaultMessages) {
        throw const PersonalCapabilityUnavailable(
          'The selected source is unavailable. Choose a network before attaching a file.',
        );
      }
      if (sourceReply != null &&
          (sourceReply.room.id != room.id ||
              sourceReply.room.client != personal.client ||
              sourceReply.redacted)) {
        throw const PersonalCapabilityUnavailable(
          'An attachment can only reply to a message in the selected network.',
        );
      }
      if (_savedDraftText != oldText &&
          (_savedDraftText != null || oldText.isNotEmpty)) {
        await personal.savePersonalDraft(key, frozen, oldText);
        _savedDraftText = oldText;
      }
      final current = personal.values[key];
      final baseline = current == null ? null : jsonDecode(jsonEncode(current));
      bool isCurrent() =>
          _stillHere() &&
          target.conversation == frozen.conversation &&
          identical(replyEvent, sourceReply);
      final files = await pick();
      if (!mounted || files.isEmpty || !isCurrent()) return;
      final frozenGroup = group;
      // The attachments of a merged chat may go through another of the
      // person's sources than the composer's (chosen in the preview); a
      // reply stays with its own source.
      AttachmentDestination destination(ConversationRef member, Room room) {
        final reply = member == frozen.conversation ? sourceReply : null;
        // Another source's first accepted attachment may move the automatic
        // route to it; that must not void the rest of the selection.
        bool stillCurrent() =>
            (member == frozen.conversation
                ? isCurrent()
                : _stillHere() && identical(replyEvent, sourceReply)) &&
            samePersonMembers(group, frozenGroup);
        return AttachmentDestination(
          room: room,
          replyTo: reply,
          composeContext: FrozenAttachmentContext(
            room: room,
            replyTo: reply,
            isCurrent: stillCurrent,
          ),
          preflight: (context, files, caption, compressTo) =>
              mergedAttachmentPreflight(
                context,
                room: room,
                replyTo: reply,
                files: files,
                caption: caption,
                compressTo: compressTo,
              ),
          onAccepted: (id, at) {
            if (!mounted) return;
            _rememberAccepted(
              SendTarget(
                conversation: member,
                readUpToEventId: viewed[member.roomId]?.eventId,
              ),
              id,
              at,
            );
          },
        );
      }

      final initial = destination(frozen.conversation, room);
      final result = await showSendFileDialog(
        context,
        SendFileDialog(
          files: files,
          room: initial.room,
          outerContext: context,
          threadRootEventId: null,
          threadLastEventId: null,
          replyTo: initial.replyTo,
          initialCaption: oldText,
          sendAsFiles: asFiles,
          composeContext: initial.composeContext,
          preflight: initial.preflight,
          onAccepted: initial.onAccepted,
          sourceChoice: AttachmentSourceChoice(
            chip: (context, room, onPressed) =>
                ConversationAttachmentDestination(
                  network: PersonalClient.networkOf(room),
                  recipient: room.getLocalizedDisplayname(),
                  replyLocked: sourceReply != null,
                  onPressed:
                      sourceReply == null && frozenGroup.members.length > 1
                      ? onPressed
                      : null,
                ),
            choose: (context, current) async {
              if (sourceReply != null) return null;
              final value = await showConversationSourcePicker(
                context,
                selected: personal.ref(current),
                sources: _sourceOptions(frozenGroup),
              );
              if (value == null ||
                  !mounted ||
                  !isCurrent() ||
                  !samePersonMembers(group, frozenGroup) ||
                  !group.members.contains(value) ||
                  value.accountId != personal.client.userID ||
                  !_routing.$1.contains(value)) {
                return null;
              }
              final room = personal.client.getRoomById(value.roomId);
              if (room == null ||
                  room.membership != Membership.join ||
                  !room.canSendDefaultMessages) {
                return null;
              }
              return destination(value, room);
            },
          ),
        ),
      );
      if (!mounted || result == null) return;
      mediaAccepted = true;
      // A later draft or a changed caption belongs to the user. Clear only the
      // exact captured text after all file sends were accepted.
      if (result.caption == oldText.trim() &&
          sendController.text == oldText &&
          baseline is Map &&
          baseline['text'] == oldText &&
          const DeepCollectionEquality().equals(
            personal.values[key],
            baseline,
          ) &&
          !personal.conflicts.containsKey(key)) {
        await personal.savePersonalDraft(key, frozen, '');
        if (sendController.text == oldText) {
          sendController.clear();
          _inputEmpty = true;
          _savedDraftText = '';
        } else {
          await personal.savePersonalDraft(key, frozen, sendController.text);
        }
      }
      if (replyEvent == sourceReply) replyEvent = null;
      _releaseEmptyDraftSource();
    } on PersonalCapabilityUnavailable catch (error) {
      _notify(error.reason);
    } catch (error) {
      // Accepted attachments show their own bubbles (CS-12).
      if (mediaAccepted) {
        logBackgroundError('attachment_draft_retained', error);
      } else {
        _notify('Couldn’t send the attachments. Your draft is kept.');
      }
    } finally {
      if (mounted) setState(() => sending = false);
    }
  }

  /// ⌘V (desktop): files or an image open the attachment dialog for the
  /// selected source, like an ordinary chat; text is pasted at the caret
  /// (also while a send is in flight).
  Future<void> _pasteFromClipboard() async {
    final owner = personal;
    final personId = group.id;
    final source = target.conversation;
    final sourceReply = replyEvent;
    final sourceEdit = editEvent;
    final privacyGeneration = PersonalPrivacy.surfaceLockGeneration;
    final editorValue = sendController.value;
    if (!PersonalPrivacy.surfaceUnlocked) return;
    final clipboard = await readComposerClipboard(allowMedia: composerEnabled);
    if (!mounted ||
        !identical(personal, owner) ||
        group.id != personId ||
        target.conversation != source ||
        !identical(replyEvent, sourceReply) ||
        !identical(editEvent, sourceEdit) ||
        !PersonalPrivacy.surfaceUnlocked ||
        PersonalPrivacy.surfaceLockGeneration != privacyGeneration) {
      return;
    }
    final media = clipboard.media;
    if (media != null) {
      await _attachMedia(() async => media);
      return;
    }
    final text = clipboard.text;
    if (text == null || sendController.value != editorValue) {
      return;
    }
    onInputBarChanged(insertComposerText(sendController, text));
  }

  /// Keeps the app lock from treating a system picker as leaving the app.
  Future<T> _picking<T>(Future<T> picker) =>
      AppLock.of(context).pauseWhile(picker);

  @override
  Future<void> sendImageFromClipBoard(Uint8List? image) async {
    if (image == null || !composerEnabled) return;
    await _attachMedia(
      () async => [
        XFile.fromData(
          image,
          name: 'pasted-image.png',
          path: 'pasted-image.png',
          mimeType: 'image/png',
        ),
      ],
    );
  }

  @override
  void onAddPopupMenuButtonSelected(AddPopupMenuActions choice) {
    final room = _targetRoom;
    if (room == null || !composerEnabled) return;
    switch (choice) {
      case AddPopupMenuActions.gallery:
        unawaited(
          // The system photo picker on phones, media files elsewhere.
          _attachMedia(() => selectPhotosOrVideos(context)),
        );
      case AddPopupMenuActions.file:
        unawaited(
          // "File" sends photos and videos as the original file (MD-02).
          _attachMedia(
            () => selectFiles(context, allowMultiple: true),
            asFiles: true,
          ),
        );
      case AddPopupMenuActions.poll:
        unawaited(StartPollBottomSheet.show(context, room));
      case AddPopupMenuActions.photoCamera:
        inputFocus.unfocus();
        unawaited(
          _attachMedia(() async {
            final file = await _picking(
              ImagePicker().pickImage(source: ImageSource.camera),
            );
            return [?file];
          }),
        );
      case AddPopupMenuActions.videoCamera:
        inputFocus.unfocus();
        unawaited(
          _attachMedia(() async {
            final file = await _picking(
              ImagePicker().pickVideo(
                source: ImageSource.camera,
                maxDuration: const Duration(minutes: 1),
              ),
            );
            return [?file];
          }),
        );
      case AddPopupMenuActions.location:
        showNotionCustomDialog<void>(
          context: context,
          builder: (c) => SendLocationDialog(room: room),
        );
      case AddPopupMenuActions.roundVideoSilent:
        final gesture = RoundCaptureGestureController(held: true)..lock();
        recordRound(gesture, silent: true).whenComplete(gesture.dispose);
    }
  }

  @override
  Future<bool> onVoiceMessageSend(
    String path,
    int duration,
    List<int> waveform,
    String fileName, {
    Future<bool> Function(Room)? confirmTrust,
    Future<Uint8List?> Function(String)? readRecording,
  }) {
    final frozen = target;
    final target0 = personal.client.getRoomById(frozen.conversation.roomId);
    if (target0 == null || _needsNetworkChoice || editEvent != null) {
      return Future.value(false);
    }
    final reply = replyEvent;
    return _voiceSender.send(
      context: context,
      target: target0,
      reply: reply,
      thread: null,
      lastThreadEvent: null,
      composerUnchanged: () =>
          mounted &&
          identical(Matrix.of(context).client, personal.client) &&
          target.conversation == frozen.conversation &&
          identical(replyEvent, reply) &&
          editEvent == null,
      path: path,
      duration: duration,
      waveform: waveform,
      fileName: fileName,
      confirmTrust: confirmTrust,
      readRecording: readRecording,
      onAccepted: () => setState(() {
        if (identical(replyEvent, reply)) replyEvent = null;
        _releaseEmptyDraftSource();
      }),
    );
  }

  @override
  RoundAvailability get roundAvailability {
    final room = _targetRoom;
    if (room == null || !PlatformInfos.supportsRoundCapture) {
      return RoundAvailability.fromReport(
        const RoundGateReport(RoundGateCode.notJoined),
      );
    }
    return RoundAvailability.of(room);
  }

  @override
  bool get canRecordRoundSilently {
    final room = _targetRoom;
    return room != null &&
        PlatformInfos.supportsRoundCapture &&
        roundAvailability.canRecord &&
        TelegramRoomBinding.of(
              room,
            )?.capabilities(room).extension.operation('silent_send').allowed ==
            true;
  }

  @override
  Future<void> recordRound(
    RoundCaptureGestureController gesture, {
    bool silent = false,
  }) async {
    if (sending || loading || _needsNetworkChoice || editEvent != null) return;
    final frozen = target;
    final sourceRoom = personal.client.getRoomById(frozen.conversation.roomId);
    final sourceReply = replyEvent;
    if (sourceRoom == null) return;
    final availability = RoundAvailability.of(sourceRoom);
    if (!availability.canRecord) {
      _notify(availability.message);
      return;
    }
    try {
      final result = await TelegramRoundService.of(personal.client)
          .captureAndSend(
            context,
            sourceRoom,
            reply: sourceReply,
            readUpToEventId: frozen.readUpToEventId,
            gesture: gesture,
            silent: silent,
            stillCurrent: () =>
                mounted &&
                target.conversation == frozen.conversation &&
                identical(Matrix.of(context).client, personal.client),
            onAccepted: (eventId) {
              if (mounted) _rememberAccepted(frozen, eventId, DateTime.now());
            },
          );
      if (!mounted || result == null) return;
      // The round's bubble is in the chat and shows its own delivery
      // (sending, sent, or "Not sent · Tap to retry"); no notice.
      if (identical(replyEvent, sourceReply)) {
        setState(() {
          replyEvent = null;
          if (target.conversation == frozen.conversation) {
            _releaseEmptyDraftSource();
          }
        });
      }
    } catch (error) {
      // Above the composer: a snackbar would cover it.
      if (mounted) ComposerNotice.show(context, roundFailureMessage(error));
    }
  }

  // ---------------------------------------------------------------------
  // Header actions.

  Future<void> _quickAction(String action, {BuildContext? anchor}) async {
    if (action == 'mute' || action == 'unmute') {
      await runConversationMute(
        anchor != null && anchor.mounted ? anchor : context,
        personal,
        'person:${group.id}',
        unmute: action == 'unmute',
        isCurrent: _stillHere,
      );
      return;
    }
    if (action.startsWith(NativeChat.actionPrefix)) {
      final sources = InboxProjection.snapshot(personal).activeSourcesOf(group);
      for (final chat in NativeChat.all(sources)) {
        if (chat.action == action) return openNativeChat(context, chat);
      }
      return;
    }
    if (action == 'read') {
      await _allRead();
      return;
    }
    if (action == 'unread') {
      final source = _readSources.firstOrNull;
      if (source == null) return;
      await leaveAndMarkUnread(
        context,
        () => markInboxRowUnread(personal, source),
      );
      return;
    }
    if (action == 'archive' || action == 'unarchive') {
      if (_readSources.isEmpty) return;
      await runConversationArchive(
        context,
        personal,
        'person:${group.id}',
        archive: action == 'archive',
        sources: inboxSources(personal, _readSources.first),
      );
      return;
    }
    if (action == 'source.details') {
      await showPersonPage(context, personal: personal, group: group);
      return;
    }
    if (action == 'source.search') {
      // Telegram: the conversation searches in place.
      _openSearch();
      return;
    }
    if (action == 'summary' || action == 'summary.ask') {
      await _openConversationAssistant(asking: action == 'summary.ask');
      return;
    }
    if (action == 'schedule') {
      await _schedule();
      return;
    }
    if (action == 'reminder') {
      // A reminder is source-bound; the user must choose, even for a person.
      final source = await showNotionSheet<Room>(
        context: context,
        title: 'Choose reminder source',
        builder: (context) => ListView(
          shrinkWrap: true,
          children: [
            for (final timeline in timelines.values)
              NotionListRow(
                title: timeline.room.getLocalizedDisplayname(),
                subtitle: notionNetworkLabel(
                  PersonalClient.networkOf(timeline.room),
                ),
                onTap: () => Navigator.pop(context, timeline.room),
              ),
          ],
        ),
      );
      if (source == null || !_stillHere() || !mounted) return;
      try {
        await requestConversationReminder(
          context,
          personal,
          source,
          isCurrent: () =>
              _stillHere() && group.members.any((m) => m.roomId == source.id),
        );
      } catch (_) {
        _notify('The reminder could not be saved. Retry from this source.');
      }
    }
  }

  Future<void> _openConversationAssistant({required bool asking}) async {
    if (!_stillHere()) return;
    final frozenGroup = group;
    final projection = InboxProjection.snapshot(personal);
    final rooms = projection
        .activeSourcesOf(frozenGroup)
        .where(canUseConversationAssistant)
        .toList();
    bool current() {
      if (!_stillHere() || !samePersonMembers(group, frozenGroup)) return false;
      final currentProjection = InboxProjection.snapshot(personal);
      final latest = currentProjection.groupById(frozenGroup.id);
      return latest != null &&
          samePersonMembers(latest, frozenGroup) &&
          const ListEquality<Room>().equals(
            currentProjection
                .activeSourcesOf(latest)
                .where(canUseConversationAssistant)
                .toList(),
            rooms,
          );
    }

    await showMergedConversationAssistant(
      context,
      rooms: rooms,
      linkedRoomCount: frozenGroup.members.length,
      chatName: projection.personName(frozenGroup),
      isCurrent: current,
      asking: asking,
    );
  }

  /// The person's chats a read marker can go to: joined and part of this
  /// conversation. A left or claimed chat (FT-01) is skipped, so it never
  /// turns "Mark as read" into a failure.
  List<Room> get _readSources => [
    for (final member in group.members)
      if (!_inactive.contains(member.roomId))
        if (personal.client.getRoomById(member.roomId) case final Room room
            when room.membership == Membership.join)
          room,
  ];

  Future<void> _allRead() async {
    // Same targets as the read button (never a local echo); a source with
    // nothing to mark is skipped. The receipt follows the receipt setting.
    final sources = _readSources;
    final targets = conversationReadTargets(
      sources,
      loaded: (room) => timelines[room.id]?.events ?? const [],
    );
    // The user asked for this: say so and offer the retry (CS-13).
    if (await markConversationRead(targets, clearUnreadIn: sources) > 0 &&
        mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          persist: false,
          content: const Text('Couldn’t mark every source as read.'),
          action: SnackBarAction(label: 'Retry', onPressed: _allRead),
        ),
      );
    }
  }

  /// Send later through the frozen source (the shared sheet: time presets,
  /// inline validation, then the text or an attachment).
  Future<void> _schedule() async {
    if (sending || _needsNetworkChoice || editEvent != null) return;
    final frozen = target;
    final text = sendController.text;
    final frozenReply = replyEvent;
    final privacyGeneration = PersonalPrivacy.surfaceGeneration;
    bool sameComposerContext() =>
        _stillHere() &&
        target.conversation == frozen.conversation &&
        identical(replyEvent, frozenReply);
    setState(() => sending = true);
    try {
      await runSendLater(
        context,
        personal: personal,
        text: text,
        chatName:
            InboxProjection.snapshot(
              personal,
            ).metadataForEntity('person:${group.id}').nickname ??
            group.name,
        freeze: () {
          final room = personal.client.getRoomById(frozen.conversation.roomId);
          if (room == null) {
            throw SendLaterProblem('The selected source is unavailable.');
          }
          return FrozenScheduledComposer.capture(
            room: room,
            target: frozen,
            reply: frozenReply,
            isCurrent: () =>
                _stillHere() &&
                PersonalPrivacy.surfaceUnlocked &&
                PersonalPrivacy.surfaceGeneration == privacyGeneration &&
                target.conversation == frozen.conversation &&
                identical(replyEvent, frozenReply),
          );
        },
        onTextScheduled: () async {
          if (sendController.text != text || !sameComposerContext()) return;
          await personal.savePersonalDraft(
            'draft:person:${group.id}',
            frozen,
            '',
          );
          if (sendController.text == text && sameComposerContext()) {
            sendController.clear();
            _inputEmpty = true;
            replyEvent = null;
            _releaseEmptyDraftSource();
          } else if (mounted) {
            await _draft();
          }
        },
      );
    } finally {
      if (mounted) setState(() => sending = false);
    }
  }

  @override
  Future<void> composerSendLater() => _schedule();

  @override
  Future<void> composerRemindMe() => _quickAction('reminder');

  /// Only the list's spacer and the jump button follow the composer's
  /// height; the page and the rows do not rebuild while it animates.
  void _updateInputBarHeight() {
    if (!mounted) return;
    final box = inputBarKey.currentContext?.findRenderObject();
    // Not laid out yet (loading): measure again on the next build.
    if (box is RenderBox && box.hasSize) composerInset.value = box.size.height;
  }

  /// The jump button and sending: glide when near, otherwise jump to one
  /// screen above the newest message and glide from there.
  Future<void> _jumpToLatest() async {
    if (!scrollController.hasClients) return;
    final position = scrollController.position;
    if (position.pixels <= 0 || ConversationMotion.reduced(context)) {
      scrollController.jumpTo(0);
      return;
    }
    final viewport = position.viewportDimension;
    if (position.pixels > 2 * viewport) scrollController.jumpTo(viewport);
    await scrollController.animateTo(
      0,
      duration: NotionMotion.long,
      curve: NotionMotion.emphasized,
    );
  }

  NetworkRejectionWatcher? _rejections;

  void _hiddenMessagesChanged() {
    if (mounted) setState(_recomputeMerged);
  }

  @override
  void dispose() {
    HiddenMessages.instance.removeListener(_hiddenMessagesChanged);
    KeptMessages.instance.removeListener(_hiddenMessagesChanged);
    _rejections?.dispose();
    MacDesktopCommands.unbindChat(this);
    ConversationJumpTargets.unregister(this);
    _search?.removeListener(_searchChanged);
    _search?.dispose();
    _hold.dispose();
    _mentionsHandled.dispose();
    SeenPositions.instance.flush(personal.client);
    _generation++;
    if ((_savedDraftText ?? '') != sendController.text && editEvent == null) {
      try {
        final frozen = _draftTarget ?? target;
        unawaited(
          personal
              .savePersonalDraft(
                'draft:person:${group.id}',
                frozen,
                sendController.text,
              )
              .catchError((Object _) {}),
        );
      } catch (_) {}
    }
    _stopTyping();
    for (final t in timelines.values) {
      t.cancelSubscriptions();
    }
    for (final preload in _preloads.values) {
      preload.discard();
    }
    _draftTimer?.cancel();
    _scrollScanTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    personal.removeListener(_personalChanged);
    inputFocus.removeListener(_inputFocusChanged);
    inputFocus.dispose();
    sendController.dispose();
    scrollController.dispose();
    composerInset.dispose();
    super.dispose();
  }

  // ---------------------------------------------------------------------
  // Build.

  /// Says which networks are missing from the rows below, and why.
  Widget _waitingNotice() {
    final networks = {
      for (final member in group.members)
        if (_waiting.containsKey(member.roomId))
          notionNetworkLabel(member.network),
    }.join(', ');
    final stopped = !loading && !_fillingWaiting && !_fillScheduled;
    final failed = stopped && _fillFailed;
    final paused = stopped && _fillPaused;
    final busy = !_waitingReady && !failed && !paused;
    return ChatAppBarListTile(
      key: const ValueKey('merged_waiting_sources'),
      leading: Padding(
        padding: const EdgeInsets.symmetric(horizontal: NotionSpace.md),
        child: busy
            ? const NotionDelayedSpinner(size: NotionSize.iconSm)
            : const Icon(Icons.info_outline, size: NotionSize.iconSm),
      ),
      title: _waitingReady
          ? 'Older $networks messages are ready.'
          : busy
          ? 'Loading $networks messages…'
          : failed
          ? 'Older $networks messages didn’t load.'
          : 'Older $networks messages aren’t loaded yet.',
      trailing: _waitingReady
          ? TextButton(onPressed: _adoptWaiting, child: const Text('Show'))
          : busy
          ? null
          : TextButton(
              onPressed: () => unawaited(_fillWaiting()),
              child: Text(failed ? 'Retry' : 'Load'),
            ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    // Size notifications report changes only: measure the first layout.
    if (composerInset.value == null) {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _updateInputBarHeight(),
      );
    }
    final columns = ChatLoomThemes.isColumnMode(context);
    final projection = InboxProjection.snapshot(personal);
    // One name everywhere (inbox, header, person page, People settings).
    final displayName = projection.personName(group);
    final anyRoom = _anyRoom;
    final chatTheme = conversationPalette.theme;
    final notice = problem;
    final retry = unavailable.isNotEmpty || timelines.isEmpty;
    final manage = !retry && _inactive.isNotEmpty;
    // Brand-new undecryptable rows get a moment for a key on its way, as in
    // ordinary chats; the fix sheet retries each row in its own source.
    final lockedCount = UndecryptableMessages.settledCount(_locked);
    final hintHeight = lockedCount > 0
        ? UndecryptableChatHint.heightFor(MediaQuery.textScalerOf(context))
        : 0.0;
    final bottomHeight =
        (notice == null ? 0.0 : ChatAppBarListTile.fixedHeight) +
        (_waiting.isEmpty ? 0.0 : ChatAppBarListTile.fixedHeight) +
        hintHeight;
    final searching = _searching;
    final page = PopScope(
      canPop:
          !searching &&
          !showEmojiPicker &&
          // Telegram: back cancels a reply or edit before leaving the chat.
          replyEvent == null &&
          editEvent == null,
      onPopInvokedWithResult: (pop, _) {
        if (pop) return;
        if (searching) {
          _search?.close();
        } else if (showEmojiPicker) {
          // Telegram: back closes the panel without opening the keyboard.
          hideEmojiPicker();
        } else if (replyEvent != null || editEvent != null) {
          cancelReplyEventAction();
        }
      },
      child: Scaffold(
        backgroundColor: chatSolidBackground(chatTheme),
        // Messages scroll under the glass header (DESIGN.md "Glass").
        extendBodyBehindAppBar: true,
        appBar: AppBar(
          backgroundColor: Colors.transparent,
          flexibleSpace: const NotionGlassBar(hairlineBottom: true),
          toolbarHeight: NotionTokens.headerHeight,
          elevation: 0,
          scrolledUnderElevation: 0,
          // UI-20: the glass bar draws its own translucent hairline (like
          // the dock) instead of an opaque AppBar border.
          automaticallyImplyLeading: false,
          leading: searching
              ? NotionIconButton(
                  icon: Icons.chevron_left,
                  label: 'Close search',
                  onPressed: () => _search?.close(),
                )
              : columns
              ? null
              : NotionIconButton(
                  icon: Icons.chevron_left,
                  label: 'Back',
                  onPressed: () => Navigator.maybePop(context),
                ),
          titleSpacing: columns && !searching ? NotionSpace.xl : 0,
          title: searching
              ? ConversationSearchField(search: _searchController)
              : ConversationActivityBuilder(
                  client: personal.client,
                  rooms: typingRooms,
                  headerPresence: true,
                  builder: (context, activity) => NotionCompactChatHeader(
                    avatar: ConversationActivityAvatar(
                      activity: activity,
                      child: personalConversationAvatar(
                        personal,
                        entityId: 'person:${group.id}',
                        avatar: projection.avatarForGroup(group),
                        name: displayName,
                        size: NotionSize.avatarSm,
                      ),
                    ),
                    name: displayName,
                    status: ConversationActivityStatus(
                      client: personal.client,
                      rooms: typingRooms,
                      activity: activity,
                      sourceLabels: true,
                    ),
                    onDetails: () => showPersonPage(
                      context,
                      personal: personal,
                      group: group,
                    ),
                  ),
                ),
          actions: [
            if (!searching)
              NativeCallButtons(
                rooms: projection.activeSourcesOf(group),
                name: displayName,
              ),
            if (!searching)
              Builder(
                builder: (anchor) => NotionMenuButton<String>(
                  label: 'Conversation actions',
                  icon: Icons.more_horiz,
                  alignEnd: true,
                  entries: () {
                    final sources = InboxProjection.snapshot(
                      personal,
                    ).activeSourcesOf(group);
                    final canUseAssistant = sources.any(
                      canUseConversationAssistant,
                    );
                    return conversationQuickActions(
                      merged: true,
                      editing: editEvent != null,
                      canSummarize: canUseAssistant,
                      canAsk: canUseAssistant,
                      inbox: _readSources.isEmpty
                          ? null
                          : conversationInboxState(
                              personal,
                              'person:${group.id}',
                              _readSources,
                            ),
                      mute: conversationMuteState(
                        context,
                        personal,
                        'person:${group.id}',
                      ),
                      nativeChats: NativeChat.all(sources),
                    );
                  },
                  onSelected: (action) => _quickAction(action, anchor: anchor),
                ),
              ),
          ],
          bottom: bottomHeight == 0
              ? null
              : PreferredSize(
                  preferredSize: Size.fromHeight(bottomHeight),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (notice != null)
                        ChatAppBarListTile(
                          leading: const Padding(
                            padding: EdgeInsets.symmetric(
                              horizontal: NotionSpace.md,
                            ),
                            child: Icon(
                              Icons.info_outline,
                              size: NotionSize.iconSm,
                            ),
                          ),
                          title: notice,
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (retry)
                                TextButton(
                                  onPressed: loading ? null : _load,
                                  child: const Text('Retry loading'),
                                ),
                              if (manage)
                                TextButton(
                                  onPressed: () => showPersonPage(
                                    context,
                                    personal: personal,
                                    group: group,
                                  ),
                                  child: const Text('Manage'),
                                ),
                              IconButton(
                                icon: const Icon(Icons.close),
                                tooltip: L10n.of(context).close,
                                onPressed: () => setState(() => problem = null),
                              ),
                            ],
                          ),
                        ),
                      if (_waiting.isNotEmpty) _waitingNotice(),
                      if (lockedCount > 0)
                        UndecryptableChatHint(
                          count: lockedCount,
                          onFix: () => showUndecryptableFixSheet(
                            context,
                            client: personal.client,
                            events: _locked,
                          ),
                        ),
                    ],
                  ),
                ),
        ),
        body: anyRoom == null
            ? loading
                  ? const ConversationTimelineSkeleton()
                  : _inactive.length == group.members.length
                  ? NotionEmptyState(
                      icon: Icons.link_off,
                      title: 'None of these chats is available',
                      message:
                          'They were left or deleted. Replace them with the new chats of this person, or unmerge.',
                      action: NotionButton(
                        label: 'Manage chats',
                        onPressed: () => showPersonPage(
                          context,
                          personal: personal,
                          group: group,
                        ),
                      ),
                    )
                  : NotionEmptyState(
                      icon: Icons.cloud_off_outlined,
                      title: 'No source of this conversation is available',
                      message:
                          'The source chats may still be syncing or belong to another account.',
                      action: NotionButton(
                        label: 'Retry loading',
                        onPressed: _load,
                      ),
                    )
            : NotificationListener<SizeChangedLayoutNotification>(
                onNotification: (_) {
                  WidgetsBinding.instance.addPostFrameCallback(
                    (_) => _updateInputBarHeight(),
                  );
                  return true;
                },
                child: SafeArea(
                  top: false,
                  child: ChatBackgroundStack(
                    client: personal.client,
                    theme: chatTheme,
                    children: [
                      // Composer keystrokes, notices and send state rebuild
                      // this page; the gate hands back the previous list
                      // subtree unless something the rows render changed.
                      _MergedListGate(
                        revision: (_listRevision, anyRoom.id, theme),
                        child: ChatEventList(
                          controller: this,
                          hold: _hold,
                          readPositions: _readPositions ?? const {},
                        ),
                      ),
                      // The send target's bridge (merged chats send per source).
                      ChatBridgeNotice(room: room),
                      // Always mounted: the list fades out when the search
                      // closes instead of vanishing with it.
                      Positioned.fill(
                        child: IgnorePointer(
                          ignoring: !searching,
                          child: ConversationSearchResults(
                            search: _searchController,
                            bottomInset: composerInset,
                            sourceLabel: sourceLabelFor,
                          ),
                        ),
                      ),
                      Positioned(
                        bottom: 0,
                        left: 0,
                        right: 0,
                        child: SizeChangedLayoutNotifier(
                          child: NotionGlassBar(
                            key: inputBarKey,
                            alignment: Alignment.center,
                            child: Container(
                              margin: EdgeInsets.all(
                                columns ? NotionSpace.lg : NotionSpace.md,
                              ),
                              constraints: const BoxConstraints(
                                maxWidth: ChatLoomThemes.maxTimelineWidth,
                              ),
                              child: ConversationSearchComposerSwitch(
                                searching: searching,
                                bar: (context) => ConversationSearchBar(
                                  search: _searchController,
                                  onPickDate: pickJumpDate,
                                ),
                                composer: ConversationTint(
                                  color: theme.colorScheme.surfaceContainer,
                                  borderRadius: NotionRadius.mdAll,
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      ReplyDisplay(this),
                                      ChatInputRow(this),
                                      ChatEmojiPicker(this),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                      // Above the measured composer (reply preview
                      // included), never over its close button.
                      PositionedDirectional(
                        end: 0,
                        bottom: 0,
                        child: ConversationJumpButtonSlot(
                          composerInset: composerInset,
                          endInset:
                              (columns ? NotionSpace.lg : NotionSpace.md) +
                              NotionSpace.xs,
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.end,
                            children: [
                              ConversationFirstUnreadButton(
                                visible: _firstUnreadOffered && !searching,
                                onPressed: () =>
                                    unawaited(_jumpToFirstUnread()),
                              ),
                              ConversationMentionButton(
                                rooms: _readSources,
                                handled: _mentionsHandled,
                                onPressed: () => unawaited(_jumpToMention()),
                              ),
                              ConversationJumpButton(
                                visible: _scrolledUp,
                                count: _newBelow,
                                onPressed: _jumpToLatest,
                              ),
                              if (AppSettings.personalIncognito.value) ...[
                                ConversationReadButton(
                                  rooms: _readSources,
                                  loadedEvents: (room) =>
                                      timelines[room.id]?.events ?? const [],
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
      ),
    );
    // One backdrop read for the glass header and composer (DESIGN.md "Glass").
    // Desktop parity with ordinary chats: files dropped on the conversation
    // and ⌘V media open the attachment dialog for the selected source.
    return ConversationSearchScope(
      open: _openSearch,
      child: BackdropGroup(
        child: Actions(
          actions: PlatformInfos.isWeb
              ? const {}
              : <Type, Action<Intent>>{
                  PasteTextIntent: CallbackAction<PasteTextIntent>(
                    onInvoke: (_) => _pasteFromClipboard(),
                  ),
                  // Mac: Esc in the composer, nothing left to cancel, is Back.
                  DismissIntent: ComposerBackAction(
                    composer: inputFocus,
                    enabled: PlatformInfos.isMacOS,
                    onBack: () => unawaited(Navigator.maybePop(context)),
                  ),
                },
          child: ConversationDropTarget(
            enabled: composerEnabled && anyRoom != null,
            onFiles: (files) => unawaited(_attachMedia(() async => files)),
            child: page,
          ),
        ),
      ),
    );
  }
}

/// Returns its first child until [revision] changes. Parent rebuilds that do
/// not affect the rows (composer keystrokes, send state, notices) get the
/// identical widget back, so Flutter skips the whole list subtree.
class _MergedListGate extends StatefulWidget {
  final Object revision;
  final Widget child;
  const _MergedListGate({required this.revision, required this.child});

  @override
  State<_MergedListGate> createState() => _MergedListGateState();
}

class _MergedListGateState extends State<_MergedListGate> {
  late Widget _child = widget.child;

  @override
  void didUpdateWidget(_MergedListGate oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.revision != widget.revision) _child = widget.child;
  }

  @override
  Widget build(BuildContext context) => _child;
}

/// What a request for older messages came to: not made (locked, another one in
/// flight), nothing left to ask, a page that came in, or a failure.
enum _HistoryPage { skipped, none, loaded, failed }

/// What one merged send took from the composer (see `_MergedChatPageState`).
class _MergedSent {
  final SendTarget target;
  final String draftKey;
  final String text;
  final Event? reply;
  final Event? edit;

  /// The draft an edit replaced (restored when the edit is sent).
  final String pendingText;

  const _MergedSent({
    required this.target,
    required this.draftKey,
    required this.text,
    required this.reply,
    required this.edit,
    required this.pendingText,
  });
}

extension on String {
  String? get nullIfEmpty => isEmpty ? null : this;
}
