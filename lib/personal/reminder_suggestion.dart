// SPDX-License-Identifier: AGPL-3.0-or-later

/// Reminder suggestions: "Remind me · Fri 14:00" under a message that names
/// one certain time and asks for something.
///
/// Everything here runs on this device and nothing leaves it: only tapping
/// the chip sets a reminder, through the ordinary private-sync command.
library;

import 'dart:async';

import 'package:chatloom/config/setting_keys.dart';
import 'package:chatloom/pages/chat/conversation_source.dart';
import 'package:chatloom/personal/bridge_notices.dart';
import 'package:chatloom/personal/deleted_messages.dart';
import 'package:chatloom/personal/disappearing_state.dart';
import 'package:chatloom/personal/hidden_messages.dart';
import 'package:chatloom/personal/inbox_projection.dart';
import 'package:chatloom/personal/kept_messages.dart';
import 'package:chatloom/personal/own_sender.dart';
import 'package:chatloom/personal/personal_client.dart';
import 'package:chatloom/personal/reminder_list.dart';
import 'package:chatloom/personal/reminder_undo.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show WidgetsBinding;
import 'package:matrix/matrix.dart';
import 'package:personal_core/personal_core.dart';

/// Whether a message with [hint] earns a chip, and for when. Pure rules:
///
/// - sent less than 48 hours ago, due in 30 minutes to 60 days;
/// - a promise of the user, a request to the user, or an appointment with a
///   written clock time in a direct chat ("otwarte do 21:00" is none);
/// - in a group only the user's own promises and requests [addressed] to
///   the user (a mention, or a reply to them).
DateTime? suggestReminder(
  MessageDateHint? hint, {
  required DateTime sentAt,
  required bool own,
  required bool isDirect,
  required bool Function() addressed,
  required DateTime now,
}) {
  if (hint == null || now.difference(sentAt) > reminderSuggestionAge) {
    return null;
  }
  final date = hint.date;
  final wanted =
      own && hint.promise ||
      isDirect && date.exactTime && !date.deadline ||
      !own && hint.request && (isDirect || addressed());
  return wanted ? reminderTimeFor(date, now) : null;
}

/// Older messages never get a chip.
const reminderSuggestionAge = Duration(hours: 48);

/// Whether one of [reminders] already does the job: it is anchored to
/// [eventId], or fires in one of [roomIds] within 12 hours of [at].
bool reminderAlreadySet(
  ReminderList reminders, {
  required String eventId,
  required Set<String> roomIds,
  required DateTime at,
  bool Function(String id)? undone,
}) {
  bool counts(ReminderEntry entry) =>
      entry.status != ReminderStatus.notSaved && undone?.call(entry.id) != true;
  return reminders.past.any((e) => e.anchorEventId == eventId) ||
      reminders.upcoming.any(
        (e) =>
            counts(e) &&
            (e.anchorEventId == eventId ||
                roomIds.contains(e.roomId) &&
                    (e.dueAt?.difference(at).abs() ??
                            const Duration(days: 365)) <
                        const Duration(hours: 12)),
      );
}

/// The words of [event] the parser may read, or null when the message must
/// never get a suggestion: not an ordinary text or finished transcript,
/// deleted, hidden, disappearing or view-once, forwarded, or from a bridge.
/// [version] changes with the text (an edit, a new transcript).
({String version, String Function() text})? reminderSuggestionText(
  Event event,
  Timeline timeline,
  PersonalClient personal,
) {
  if (!event.status.isSent ||
      !event.eventId.startsWith(r'$') ||
      event.type != EventTypes.Message ||
      isDeletedForDisplay(event) ||
      HiddenMessages.hides(event) ||
      KeptMessages.of(event) != null ||
      roomMayDisappear(event.room) ||
      isBridgeBotSender(event.room, event.senderId) ||
      !RoundMediaPolicy.fromContent(event.content).canTranscribe) {
    return null;
  }
  final display = event.getDisplayEvent(timeline);
  if (isDeletedForDisplay(display) ||
      bridgeServiceNotice(display) != null ||
      !RoundMediaPolicy.fromContent(display.content).canTranscribe) {
    return null;
  }
  switch (display.messageType) {
    case MessageTypes.Text:
      if (_forwarded.hasMatch(display.body)) return null;
      return (
        version: display.eventId,
        text: () =>
            display.calcUnlocalizedBody(hideReply: true, plaintextBody: true),
      );
    case MessageTypes.Audio || MessageTypes.Video:
      final id = personal.transcriptId(event);
      final job = personal.transcripts[id];
      final text = job?.text?.trim() ?? '';
      if (job?.state != JobState.done ||
          text.isEmpty ||
          personal.isTranscriptCancellationPending(id) ||
          // A long note says more than one thing.
          text.split(_space).length > 40) {
        return null;
      }
      return (version: '${text.length}:${text.hashCode}', text: () => text);
    default:
      return null;
  }
}

final _space = RegExp(r'\s+');

/// The Telegram bridge writes "Forwarded message from …" above a forward.
final _forwarded = RegExp(r'^\s*forwarded\b', caseSensitive: false);

/// The time [event] names, for the first preset of "Remind me" on a message.
/// Unlike a chip it needs no cue, and works in any chat but a disappearing
/// one. Null when the message names no certain, coming time.
DateTime? reminderTimeInMessage(
  Event event,
  Timeline timeline,
  PersonalClient personal, {
  DateTime? now,
}) {
  final source = reminderSuggestionText(event, timeline, personal);
  if (source == null) return null;
  final hint = ReminderSuggestionMemory.of(personal).hint(event, source);
  return hint == null
      ? null
      : reminderTimeFor(hint.date, now ?? DateTime.now());
}

/// What this device remembers about suggestions: the hidden ones, the chats
/// without any, and (in memory only) what each message says.
///
/// The record is one entry of the encrypted private store. It holds event
/// and room ids, never text, and is not synced.
class ReminderSuggestionMemory extends ChangeNotifier {
  ReminderSuggestionMemory(this.personal);

  static final _instances = Expando<ReminderSuggestionMemory>(
    'reminder suggestions',
  );
  static ReminderSuggestionMemory of(PersonalClient personal) =>
      _instances[personal] ??= ReminderSuggestionMemory(personal);

  static const recordKey = 'reminderSuggestions';
  static const maxDismissed = 500;
  static const _maxChats = 200;
  static const _maxHints = 500;

  /// After this many hidden suggestions in a row a chat stays quiet for
  /// [pause].
  static const dismissalsBeforePause = 3;
  static const pause = Duration(days: 30);

  final PersonalClient personal;

  // Insertion order: the oldest entry falls out first.
  final _dismissed = <String>{};
  final _streaks = <String, int>{};
  final _pausedUntil = <String, int>{};
  final _off = <String, int>{};
  final _hints = <String, ({String version, MessageDateHint? hint})>{};
  Future<void>? _loading;
  Future<void> _saving = Future.value();

  /// Until the record is read nothing is suggested: a hidden chip must not
  /// come back for a moment.
  bool get loaded => _loaded;
  bool _loaded = false;

  /// Texts parsed so far (tests: scrolling parses nothing).
  @visibleForTesting
  int debugParsed = 0;

  Future<void> load() => _loaded
      ? Future.value()
      : _loading ??= _load().whenComplete(() => _loading = null);

  Future<void> _load() async {
    final Map<String, dynamic>? record;
    try {
      record = await personal.readLocalRecord(recordKey);
    } catch (_) {
      return; // Not open yet; the next look at the messages tries again.
    }
    void numbers(Object? value, Map<String, int> into) {
      if (value is! Map) return;
      for (final MapEntry(:key, :value) in value.entries) {
        if (key is String && value is int) into[key] = value;
      }
    }

    final dismissed = record?['dismissed'];
    if (dismissed is List) _dismissed.addAll(dismissed.whereType<String>());
    numbers(record?['off'], _off);
    numbers(record?['streaks'], _streaks);
    numbers(record?['paused'], _pausedUntil);
    _loaded = true;
    notifyListeners();
  }

  void _changed() {
    while (_dismissed.length > maxDismissed) {
      _dismissed.remove(_dismissed.first);
    }
    _trimMap(_off, _maxChats);
    _trimMap(_streaks, _maxChats);
    _trimMap(_pausedUntil, _maxChats);
    notifyListeners();
    final record = <String, dynamic>{
      'dismissed': _dismissed.toList(),
      'off': Map<String, int>.of(_off),
      'streaks': Map<String, int>.of(_streaks),
      'paused': Map<String, int>.of(_pausedUntil),
    };
    _saving = _saving.then((_) async {
      try {
        await personal.writeLocalRecord(recordKey, record);
      } catch (_) {
        // Kept for this run of the app.
      }
    });
  }

  /// Completes when every change so far is written.
  @visibleForTesting
  Future<void> get saved => _saving;

  static void _trimMap(Map<String, Object?> map, int limit) {
    while (map.length > limit) {
      map.remove(map.keys.first);
    }
  }

  /// What the text of [event] says, read once per version of it.
  MessageDateHint? hint(
    Event event,
    ({String version, String Function() text}) source,
  ) {
    final key = '${event.room.id}\u0000${event.eventId}';
    final cached = _hints[key];
    if (cached != null && cached.version == source.version) return cached.hint;
    debugParsed++;
    final hint = readMessageDate(source.text(), sentAt: event.originServerTs);
    _hints[key] = (version: source.version, hint: hint);
    _trimMap(_hints, _maxHints);
    return hint;
  }

  bool isDismissed(String eventId) => _dismissed.contains(eventId);

  /// Whether the chat of [roomIds] (one room, or the sources of a person)
  /// takes suggestions at [now].
  bool allowedIn(Iterable<String> roomIds, DateTime now) => !roomIds.any(
    (id) =>
        // Turning the setting on again includes every chat.
        (_off[id] ?? -1) >= AppSettings.suggestRemindersSince.value ||
        (_pausedUntil[id] ?? 0) > now.millisecondsSinceEpoch,
  );

  /// Hides the suggestion of [eventId] for good.
  void dismiss(String eventId, Iterable<String> roomIds, DateTime now) {
    _dismissed.add(eventId);
    for (final id in roomIds) {
      final streak = (_streaks.remove(id) ?? 0) + 1;
      if (streak < dismissalsBeforePause) {
        _streaks[id] = streak;
      } else {
        _pausedUntil.remove(id);
        _pausedUntil[id] = now.add(pause).millisecondsSinceEpoch;
      }
    }
    _changed();
  }

  /// A suggestion was taken: the chat's dismissals no longer add up.
  void accepted(Iterable<String> roomIds) {
    var changed = false;
    for (final id in roomIds) {
      if (_streaks.remove(id) != null) changed = true;
    }
    if (changed) _changed();
  }

  /// "Don't suggest in this chat".
  void turnOff(Iterable<String> roomIds, DateTime now) {
    for (final id in roomIds) {
      _off.remove(id);
      _off[id] = now.millisecondsSinceEpoch;
    }
    _changed();
  }

  /// Takes back [turnOff].
  void turnOn(Iterable<String> roomIds) {
    roomIds.forEach(_off.remove);
    _changed();
  }
}

/// A suggested reminder for [event].
@immutable
class ReminderSuggestion {
  final Event event;
  final DateTime remindAt;
  const ReminderSuggestion(this.event, this.remindAt);

  bool same(ReminderSuggestion? other) =>
      other != null &&
      other.event.eventId == event.eventId &&
      other.remindAt == remindAt;
}

/// The one place under a message that holds a chip. [suggestion] is null
/// once the chip is gone while its space must stay (see
/// [ReminderSuggestions]).
@immutable
class ReminderChipPlace {
  final String eventId;
  final ReminderSuggestion? suggestion;

  /// There on the first look at the chat: shown without an animation.
  final bool instant;
  const ReminderChipPlace(
    this.eventId,
    this.suggestion, {
    this.instant = false,
  });
}

/// Finds the suggestion of one open chat (ordinary or merged) and decides
/// when its chip may take or give back space.
///
/// Cost: a pass runs after a frame in which the list was rebuilt or the
/// private store changed, never while building or scrolling. It looks at the
/// newest [scanned] messages and parses each version of a text once.
///
/// No jump: the timeline is a reversed list, so space under a message moves
/// only what is older, and only while the list rests at its bottom edge is
/// that what a new message does too. Anywhere else a chip never appears, and
/// one that goes leaves its space empty until the list is at the bottom.
class ReminderSuggestions extends ValueNotifier<ReminderChipPlace?> {
  ReminderSuggestions(this._source, {bool Function()? held})
    : _held = held ?? _never,
      clock = debugClock ?? DateTime.now,
      super(null);

  static const scanned = 30;

  /// The time in the chats a test opens.
  @visibleForTesting
  static DateTime Function()? debugClock;

  static bool _never() => false;

  final ConversationTimelineSource Function() _source;

  /// The list is still being positioned out of sight.
  final bool Function() _held;
  final DateTime Function() clock;

  PersonalClient? _personal;
  StreamSubscription<PersonalChange>? _changes;
  ReminderSuggestionMemory? _memory;
  bool _scheduled = false, _waiting = false, _looked = false;
  bool _disposed = false;

  Set<String> get roomIds => _source().conversationRoomIds;

  /// Whether the row of [event], [index] rows from the newest, needs a slot.
  bool covers(int index, Event event) =>
      index < scanned || value?.eventId == event.eventId;

  /// The memory of the open chat's account, for the chip's own actions.
  ReminderSuggestionMemory? get memory => _memory;

  /// Looks at the messages again after this frame.
  void schedule() {
    if (_scheduled || _disposed) return;
    _scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      if (!_disposed) _look();
    });
  }

  /// The list reached its bottom edge: a change that waited may happen now.
  void atBottomEdge() {
    if (_waiting) refresh();
  }

  void _attach(PersonalClient personal) {
    if (identical(_personal, personal)) return;
    unawaited(_changes?.cancel());
    _memory?.removeListener(refresh);
    _personal = personal;
    _memory = ReminderSuggestionMemory.of(personal)..addListener(refresh);
    _changes = personal.changeDetails.listen((change) {
      // Drafts change with every keystroke and say nothing about messages.
      final entities = change.entities;
      if (entities == null || entities.any((id) => !id.startsWith('draft:'))) {
        refresh();
      }
    });
  }

  /// Something outside the message list changed.
  void refresh() {
    if (_disposed) return;
    schedule();
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  bool get _atBottom {
    final scroll = _source().scrollController;
    return scroll.hasClients &&
        scroll.positions.length == 1 &&
        scroll.position.hasContentDimensions &&
        scroll.position.extentBefore <= 1;
  }

  void _look() {
    final source = _source();
    // A thread shares the page; its own list keeps the chat's chip as it is.
    if (source.activeThreadId != null || source.conversationEvents == null) {
      return;
    }
    _attach(PersonalClient.of(source.room.client));
    final wanted = _find(source);
    final shown = value;
    final suggestion = shown?.suggestion;
    _waiting = false;
    if (wanted != null && wanted.event.eventId == shown?.eventId) {
      // The same place: nothing moves, at most the time in it changes.
      if (!wanted.same(suggestion)) {
        value = ReminderChipPlace(wanted.event.eventId, wanted);
      }
    } else if (wanted == null && shown == null) {
      // Nothing to show, nothing shown.
    } else if (!_held() && _atBottom) {
      value = wanted == null
          ? null
          : ReminderChipPlace(wanted.event.eventId, wanted, instant: !_looked);
    } else {
      _waiting = true;
      if (suggestion != null && _stillThere(source, suggestion) == null) {
        value = ReminderChipPlace(shown!.eventId, null);
      }
    }
    // Reading the record takes a moment: a chip that waited for it still
    // comes with the chat.
    if (_memory!.loaded || !_personal!.ready) _looked = true;
  }

  /// The newest message that qualifies. An answered one (hidden, reminder
  /// already set) ends the search: an older chip must not take its place.
  ReminderSuggestion? _find(ConversationTimelineSource source) {
    if (!_active(source)) return null;
    for (final event in source.conversationEvents!.take(scanned)) {
      final at = _qualifies(source, event);
      if (at != null) return _open(source, event, at);
    }
    return null;
  }

  ReminderSuggestion? _stillThere(
    ConversationTimelineSource source,
    ReminderSuggestion shown,
  ) {
    if (!_active(source)) return null;
    for (final event in source.conversationEvents!) {
      if (event.eventId != shown.event.eventId) continue;
      final at = _qualifies(source, event);
      return at == null ? null : _open(source, event, at);
    }
    return null;
  }

  bool _active(ConversationTimelineSource source) {
    final personal = _personal!;
    final memory = _memory!;
    if (!AppSettings.suggestReminders.value ||
        !personal.ready ||
        source.canLoadFuture) {
      return false;
    }
    if (!memory.loaded) {
      unawaited(memory.load());
      return false;
    }
    return memory.allowedIn(source.conversationRoomIds, clock());
  }

  DateTime? _qualifies(ConversationTimelineSource source, Event event) {
    final now = clock();
    if (now.difference(event.originServerTs) > reminderSuggestionAge) {
      return null;
    }
    final timeline = source.timelineFor(event);
    if (timeline == null) return null;
    final text = reminderSuggestionText(event, timeline, _personal!);
    if (text == null) return null;
    final hint = _memory!.hint(event, text);
    if (hint == null) return null;
    final senders = OwnSenderResolver.of(event.room.client);
    return suggestReminder(
      hint,
      sentAt: event.originServerTs,
      own: senders.isOwnEvent(event),
      isDirect: event.room.isDirectChatForDisplay,
      addressed: () => _addressed(event, timeline, senders),
      now: now,
    );
  }

  static bool _addressed(
    Event event,
    Timeline timeline,
    OwnSenderResolver senders,
  ) {
    if (event.mentions.userIds.any(
      (id) => senders.isOwnSender(id, roomId: event.room.id),
    )) {
      return true;
    }
    final replyTo = event.inReplyToEventId(includingFallback: false);
    if (replyTo == null) return false;
    for (final original in timeline.events) {
      if (original.eventId == replyTo) return senders.isOwnEvent(original);
    }
    return false;
  }

  ReminderSuggestion? _open(
    ConversationTimelineSource source,
    Event event,
    DateTime at,
  ) {
    final personal = _personal!;
    if (_memory!.isDismissed(event.eventId) || !_welcome(event.room)) {
      return null;
    }
    final list = ReminderList.from(
      reminders: personal.reminders,
      pending: personal.pending.values,
      now: clock(),
    );
    final set = reminderAlreadySet(
      list,
      eventId: event.eventId,
      roomIds: source.conversationRoomIds,
      at: at,
      undone: ReminderUndo.of(personal).contains,
    );
    return set ? null : ReminderSuggestion(event, at);
  }

  /// Not in a muted, Aside or ignored chat, a message request or the chat of
  /// a service.
  bool _welcome(Room room) {
    final projection = InboxProjection(_personal!);
    final kind = projection.classifier.classify(room);
    return !kind.technical &&
        !kind.messageRequest &&
        projection.placementFor(room) != ChatPlacement.aside &&
        projection.placementFor(room) != ChatPlacement.ignored &&
        !projection.metadataFor(room).muted &&
        !projection.metadataForEntity(room.id).muted &&
        projection.notificationModeFor(room) != PersonalNotificationMode.muted;
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_changes?.cancel());
    _memory?.removeListener(refresh);
    super.dispose();
  }
}
