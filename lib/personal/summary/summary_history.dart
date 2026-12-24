// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';
import 'dart:convert';

import 'package:chatloom/personal/bridge_notices.dart';
import 'package:chatloom/personal/bridge_timeline.dart';
import 'package:chatloom/personal/deleted_messages.dart';
import 'package:chatloom/personal/disappearing_state.dart';
import 'package:chatloom/personal/hidden_messages.dart';
import 'package:chatloom/personal/media/gallery_content.dart';
import 'package:chatloom/personal/own_sender.dart';
import 'package:chatloom/personal/personal_client.dart';
import 'package:chatloom/personal/privacy.dart';
import 'package:collection/collection.dart';
import 'package:matrix/matrix.dart';
import 'package:personal_core/personal_core.dart';

/// One original message in timeline order. IDs stay on the device and are
/// used only to deduplicate pagination; they are never part of [SummarySource].
/// [SummaryMessage.fromRequester] is always decided: by sender ID, not by name.
class SummaryHistoryEntry {
  const SummaryHistoryEntry({
    required this.id,
    required this.timestamp,
    this.message,
    this.omission,
    this.unreadAttachment = false,
    this.alreadyRead = false,
  });

  final String id;
  final DateTime timestamp;
  final SummaryMessage? message;
  final String? omission;
  final bool unreadAttachment;

  /// At or before the read position of a catch-up.
  final bool alreadyRead;

  SummaryHistoryEntry copyWith({String? id, bool? alreadyRead}) =>
      SummaryHistoryEntry(
        id: id ?? this.id,
        timestamp: timestamp,
        message: message,
        omission: omission,
        unreadAttachment: unreadAttachment,
        alreadyRead: alreadyRead ?? this.alreadyRead,
      );

  @override
  String toString() => 'SummaryHistoryEntry(redacted)';
}

/// Separate from the visible conversation timeline: opening or paginating
/// this source never marks messages read, sends typing, or requests media.
abstract interface class SummaryHistorySource {
  Future<void> initialize({required int pageSize});
  Iterable<SummaryHistoryEntry> get entries;
  bool get hasMore;
  Object get position;
  Future<void> loadOlder({required int pageSize});
  void dispose();
}

/// Which event each message of a catch-up's source is. Stays on this device.
class CatchUpLinks {
  const CatchUpLinks(this._events, {this.loadFailed = false});

  /// Some history could not be loaded; asking again may bring more.
  final bool loadFailed;

  /// Null for a message of the user and for one that was already read.
  final List<SourceEventRef?> _events;

  /// The event of message [number] (counted from 1), or null when that is not
  /// a message of others that the catch-up covers.
  SourceEventRef? operator [](int number) =>
      number >= 1 && number <= _events.length ? _events[number - 1] : null;

  @override
  String toString() => 'CatchUpLinks(redacted)';
}

/// The new messages of one chat, newest first, then a few read ones.
typedef _MissedRange = ({List<SummaryHistoryEntry> entries, _Cut? cut});

/// Why a collected range ends before the boundary that the user chose.
enum _Cut {
  size('did not fit in one request'),
  unloaded('could not be loaded');

  const _Cut(this.reason);
  final String reason;
}

/// Collects an exact scope. Unavailable messages consume their place in a
/// last-N selection; older readable messages never replace them.
///
/// A question, and a summary of the whole conversation, use the newest part
/// when the rest is too large or cannot be loaded; the coverage note then says
/// where that part starts. Every other summary range is exact or an error.
class SummaryHistoryCollector {
  const SummaryHistoryCollector({
    this.maxPages = 200,
    this.maxEvents = 20000,
    this.maxSourceBytes = SummaryUpload.maxHistoryBytes,
    this.pageTimeout = const Duration(seconds: 30),
    this.utcOffsetAt = _deviceOffset,
  });

  final int maxPages;
  final int maxEvents;
  final int maxSourceBytes;
  final Duration pageTimeout;

  /// The user's offset from UTC at a moment, including daylight saving time.
  final Duration Function(DateTime time) utcOffsetAt;

  /// Two pages usually cover the 500 messages of a question. Reactions and
  /// edits take places on a page too.
  static const pageSize = 250;

  /// The most new messages of one chat that a catch-up reads.
  static const maxMissed = 2000;

  /// Messages before the read position that explain the first new ones.
  static const maxContext = 10;

  static Duration _deviceOffset(DateTime time) => time.toLocal().timeZoneOffset;

  Future<SummarySource> collect({
    required SummaryHistorySource source,
    required SummaryRequest request,
    SummaryCancellation? cancellation,
    void Function(int loadedMessages)? onProgress,
    DateTime? now,
  }) async {
    final cancel = cancellation ?? SummaryCancellation();
    try {
      if (!request.isValid) throw const SummaryException('invalid_request');
      final mayCut =
          request.question != null || request.scope == SummaryScopeKind.all;
      final upperBound = (now ?? DateTime.now()).toUtc();
      final lowerBound = switch (request.scope) {
        SummaryScopeKind.hours => upperBound.subtract(
          Duration(hours: request.amount),
        ),
        SummaryScopeKind.days => upperBound.subtract(
          Duration(days: request.amount),
        ),
        _ => null,
      };
      cancel.throwIfCancelled();
      await _bounded(source.initialize(pageSize: pageSize), cancel);
      var pages = 0;
      var lastProgress = -1;
      final positions = <Object>{};
      while (true) {
        cancel.throwIfCancelled();
        final seen = <String>{};
        final inScope = <SummaryHistoryEntry>[];
        var textLength = 0;
        var readableCount = 0;
        var oversized = false;
        DateTime? oldestLoadedTimestamp;
        // The source's order is the order shown by the conversation, newest
        // first. Server timestamps decide time windows, not the last-N order.
        for (final entry in source.entries) {
          if (!seen.add(entry.id) || entry.timestamp.isAfter(upperBound)) {
            continue;
          }
          oldestLoadedTimestamp = entry.timestamp;
          if (lowerBound != null && entry.timestamp.isBefore(lowerBound)) {
            continue;
          }
          if (entry.message case final message?) {
            textLength += message.text.length;
            readableCount++;
          }
          // The final check measures actual UTF-8 JSON. Stop an obviously
          // oversized range before loading the rest of its history.
          if (textLength > maxSourceBytes || readableCount > 10000) {
            oversized = true;
            break;
          }
          inScope.add(entry);
          if (request.scope == SummaryScopeKind.messages &&
              inScope.length == request.amount) {
            break;
          }
        }
        if (inScope.length != lastProgress) {
          lastProgress = inScope.length;
          onProgress?.call(lastProgress);
        }

        SummarySource finish({required bool exhausted, _Cut? cut}) => _finish(
          inScope,
          request: request,
          requestedAt: upperBound,
          exhausted: exhausted,
          mayCut: mayCut,
          cut: cut,
        ).source;
        // The newest part, or [code] when that would hide an exact range.
        SummarySource newestPart(_Cut cut, String code) {
          cancel.throwIfCancelled();
          if (!mayCut || !inScope.any((entry) => entry.message != null)) {
            throw SummaryException(code);
          }
          return finish(exhausted: false, cut: cut);
        }

        if (oversized) return newestPart(_Cut.size, 'source_too_large');
        final requestedCountReached =
            request.scope == SummaryScopeKind.messages &&
            inScope.length >= request.amount;
        // An old backfilled message can sit among recent messages. Only the
        // older edge of the loaded timeline may close a time window.
        final reachedTimeBoundary =
            lowerBound != null &&
            oldestLoadedTimestamp != null &&
            oldestLoadedTimestamp.isBefore(lowerBound);
        final exhausted = !source.hasMore;
        if (requestedCountReached || reachedTimeBoundary || exhausted) {
          cancel.throwIfCancelled();
          return finish(exhausted: exhausted);
        }
        final failure = await _loadOlder(
          source,
          pages: pages,
          events: seen.length,
          positions: positions,
          cancel: cancel,
        );
        if (failure != null) return newestPart(_Cut.unloaded, failure);
        pages++;
      }
    } on SummaryException {
      rethrow;
    } on TimeoutException {
      throw const SummaryException('history_timeout');
    } catch (_) {
      // Never propagate SDK errors: they can contain room IDs or payloads.
      throw const SummaryException('summary_history_incomplete');
    } finally {
      source.dispose();
    }
  }

  /// Every message after the read position of each of [sources] (entries that
  /// are not [SummaryHistoryEntry.alreadyRead]), with a few before it as
  /// context. Each chat is read back to its own position. When one of them is
  /// too long or cannot be loaded that far, all start where that one does,
  /// and the coverage note says so. It also counts the chats that could not
  /// be loaded at all, together with [omittedChats] of the caller.
  Future<({SummarySource source, CatchUpLinks links})> collectSince({
    required Map<ConversationRef, SummaryHistorySource> sources,
    int omittedChats = 0,
    Iterable<String> requesterNames = const [],
    SummaryCancellation? cancellation,
    void Function(int loadedMessages)? onProgress,
    DateTime? now,
  }) async {
    final cancel = cancellation ?? SummaryCancellation();
    final requestedAt = (now ?? DateTime.now()).toUtc();
    try {
      cancel.throwIfCancelled();
      final loaded = <ConversationRef, int>{};
      SummaryException? failure;
      Future<_MissedRange?> read(
        ConversationRef conversation,
        SummaryHistorySource source,
      ) async {
        try {
          return await _since(source, cancel, (count) {
            loaded[conversation] = count;
            onProgress?.call(loaded.values.sum);
          });
        } on SummaryException catch (error) {
          // Anything else (cancelled, locked, disappearing) ends all of it.
          if (!const {
            'summary_history_incomplete',
            'history_timeout',
          }.contains(error.code)) {
            rethrow;
          }
          failure = error;
        } on TimeoutException {
          failure = const SummaryException('history_timeout');
        } catch (_) {
          failure = const SummaryException('summary_history_incomplete');
        }
        return null;
      }

      final results = await Future.wait([
        for (final MapEntry(key: conversation, value: source)
            in sources.entries)
          read(conversation, source),
      ]);
      cancel.throwIfCancelled();
      final ranges = results.nonNulls;
      _Cut? cut;
      DateTime? from;
      for (final range in ranges) {
        if (range.cut == null) continue;
        cut = range.cut;
        final start = range.entries.last.timestamp;
        if (from == null || start.isAfter(from)) from = start;
      }
      final events = <String, SourceEventRef>{};
      final selected = <SummaryHistoryEntry>[];
      for (final (index, conversation) in sources.keys.indexed) {
        for (final entry in results[index]?.entries ?? const []) {
          if (from != null && entry.timestamp.isBefore(from)) continue;
          final event = SourceEventRef(
            conversation: conversation,
            eventId: entry.id,
          );
          events[event.key] = event;
          selected.add(entry.copyWith(id: event.key));
        }
      }
      mergeSort(
        selected,
        compare: (a, b) => b.timestamp.compareTo(a.timestamp),
      );
      if (!selected.any(
        (entry) => !entry.alreadyRead && (entry.message?.missed ?? false),
      )) {
        throw failure ?? const SummaryException('catch_up_empty');
      }
      final result = _finish(
        selected,
        request: const SummaryRequest(purpose: SummaryPurpose.catchUp),
        requestedAt: requestedAt,
        exhausted: false,
        mayCut: true,
        cut: cut,
        requesterNames: requesterNames,
        omittedChats: omittedChats + results.length - ranges.length,
      );
      return (
        source: result.source,
        links: CatchUpLinks([
          for (final (index, id) in result.ids.indexed)
            result.source.messages[index].missed ? events[id] : null,
        ], loadFailed: failure != null || cut == _Cut.unloaded),
      );
    } on SummaryException {
      rethrow;
    } on TimeoutException {
      throw const SummaryException('history_timeout');
    } catch (_) {
      throw const SummaryException('summary_history_incomplete');
    } finally {
      for (final source in sources.values) {
        source.dispose();
      }
    }
  }

  /// The new entries of one chat and its context, newest first. There is no
  /// upper time limit: a message can be dated after this device's clock.
  Future<_MissedRange> _since(
    SummaryHistorySource source,
    SummaryCancellation cancel,
    void Function(int count) onProgress,
  ) async {
    await _bounded(source.initialize(pageSize: pageSize), cancel);
    var pages = 0;
    final positions = <Object>{};
    while (true) {
      cancel.throwIfCancelled();
      final seen = <String>{};
      final unread = <SummaryHistoryEntry>[];
      final context = <SummaryHistoryEntry>[];
      var reached = false;
      var textLength = 0;
      _Cut? cut;
      for (final entry in source.entries) {
        if (!seen.add(entry.id)) continue;
        if (entry.alreadyRead) {
          reached = true;
          if (context.length == maxContext) break;
          if (entry.message != null) context.add(entry);
          continue;
        }
        textLength += entry.message?.text.length ?? 0;
        if (unread.isNotEmpty &&
            (unread.length == maxMissed || textLength > maxSourceBytes)) {
          cut = _Cut.size;
          break;
        }
        unread.add(entry);
      }
      onProgress(unread.length);
      if (reached || cut != null) {
        return (entries: [...unread, if (cut == null) ...context], cut: cut);
      }
      final failure = source.hasMore
          ? await _loadOlder(
              source,
              pages: pages,
              events: seen.length,
              positions: positions,
              cancel: cancel,
            )
          // The read position is not part of the available history.
          : 'summary_history_incomplete';
      if (failure != null) {
        if (!unread.any((entry) => entry.message != null)) {
          throw SummaryException(failure);
        }
        return (entries: unread, cut: _Cut.unloaded);
      }
      pages++;
    }
  }

  /// Loads one older page, or returns the error code that says why not.
  Future<String?> _loadOlder(
    SummaryHistorySource source, {
    required int pages,
    required int events,
    required Set<Object> positions,
    required SummaryCancellation cancel,
  }) async {
    final before = source.position;
    if (pages >= maxPages || events >= maxEvents || !positions.add(before)) {
      return 'summary_history_incomplete';
    }
    try {
      await _bounded(source.loadOlder(pageSize: pageSize), cancel);
    } on SummaryException {
      // Cancelled, locked or a different account: never a partial result.
      rethrow;
    } on TimeoutException {
      return 'history_timeout';
    } catch (_) {
      return 'summary_history_incomplete';
    }
    cancel.throwIfCancelled();
    return source.hasMore && before == source.position
        ? 'summary_history_incomplete'
        : null;
  }

  Future<void> _bounded(Future<void> operation, SummaryCancellation cancel) =>
      Future.any<void>([
        operation.timeout(pageTimeout),
        cancel.whenCancelled.then<void>((_) {
          throw const SummaryCancelledException();
        }),
      ]);

  /// Bounds the actual UTF-8 upload (including names and quotes). Only whole
  /// messages are left out, the oldest first, and only when [mayCut]. The ids
  /// name the entry of each message of the result.
  ({SummarySource source, List<String> ids}) _finish(
    List<SummaryHistoryEntry> selected, {
    required SummaryRequest request,
    required DateTime requestedAt,
    required bool exhausted,
    required bool mayCut,
    _Cut? cut,
    Iterable<String> requesterNames = const [],
    int omittedChats = 0,
  }) {
    var kept = selected;
    var reason = cut;
    while (true) {
      final result = _describe(
        kept,
        request: request,
        requestedAt: requestedAt,
        exhausted: exhausted,
        cut: reason,
        requesterNames: requesterNames,
        omittedChats: omittedChats,
      );
      final excess = _jsonBytes(result.source.toJson()) - maxSourceBytes;
      if (excess <= 0) return result;
      if (!mayCut) throw const SummaryException('source_too_large');
      reason = _Cut.size;
      var freed = 0;
      var end = kept.length;
      while (end > 0 && freed < excess) {
        end--;
        if (kept[end].message case final message?) {
          freed += _jsonBytes(message.toJson());
        }
      }
      kept = kept.sublist(0, end);
      if (!kept.any((entry) => entry.message != null)) {
        throw const SummaryException('source_too_large');
      }
    }
  }

  static int _jsonBytes(Map<String, dynamic> value) =>
      utf8.encode(jsonEncode(value)).length;

  ({SummarySource source, List<String> ids}) _describe(
    List<SummaryHistoryEntry> selected, {
    required SummaryRequest request,
    required DateTime requestedAt,
    required bool exhausted,
    required _Cut? cut,
    required Iterable<String> requesterNames,
    required int omittedChats,
  }) {
    final readable = [
      for (final entry in selected.reversed)
        if (entry.message != null) entry,
    ];
    mergeSort(
      readable,
      compare: (a, b) => a.message!.timestamp.compareTo(b.message!.timestamp),
    );
    final messages = [
      for (final entry in readable)
        if (entry.message case final message?)
          SummaryMessage(
            timestamp: message.timestamp,
            utcOffset: utcOffsetAt(message.timestamp),
            sender: message.sender,
            text: message.text,
            fromRequester: message.fromRequester,
            replyTo: message.replyTo,
            context: entry.alreadyRead,
          ),
    ];
    if (messages.isEmpty) throw const SummaryException('no_messages');
    final omitted = selected.length - messages.length;
    final unreadAttachments = selected
        .where((e) => e.unreadAttachment && !e.alreadyRead)
        .length;
    final notes = <String>[];
    if (cut != null) {
      final first = messages.firstWhere(
        (message) => !message.context,
        orElse: () => messages.first,
      );
      final start = first.timestamp
          .toUtc()
          .add(first.utcOffset!)
          .toIso8601String()
          .substring(0, 16)
          .replaceFirst('T', ' ');
      notes.add(
        'Reads only the newest part of this range, from $start. Older '
        'messages ${cut.reason}.',
      );
    }
    if (omitted > 0) {
      final reasons = <String, int>{};
      for (final entry in selected.where((e) => e.message == null)) {
        final reason = entry.omission ?? 'unavailable';
        reasons[reason] = (reasons[reason] ?? 0) + 1;
      }
      notes.add(
        '$omitted selected messages were excluded '
        '(${reasons.entries.map((e) => '${e.value} ${e.key}').join(', ')}).',
      );
    }
    if (unreadAttachments > 0) {
      notes.add(
        '$unreadAttachments attachments are represented by their type and '
        'explicit caption only; their contents were not read.',
      );
    }
    if (omittedChats > 0) {
      notes.add(
        '$omittedChats linked ${omittedChats == 1 ? 'chat' : 'chats'} '
        'not included.',
      );
    }
    if (exhausted &&
        request.scope == SummaryScopeKind.messages &&
        request.purpose == SummaryPurpose.summary &&
        selected.length < request.amount &&
        cut == null) {
      notes.add(
        'Only ${selected.length} of the requested ${request.amount} messages '
        'are available to this account.',
      );
    }
    if (cut == null &&
        (request.scope == SummaryScopeKind.all ||
            (exhausted && request.scope != SummaryScopeKind.messages))) {
      notes.add(
        'Covers history available to this account. Earlier messages not '
        'provided by the network cannot be included.',
      );
    }
    final source = SummarySource(
      messages: messages,
      complete:
          cut == null &&
          omitted == 0 &&
          unreadAttachments == 0 &&
          omittedChats == 0,
      omittedMessages: omitted,
      coverageNote: notes.isEmpty ? null : notes.join(' '),
      marksRequester: true,
      requesterNames: requesterNames,
      requestedAt: requestedAt,
      requestedUtcOffset: utcOffsetAt(requestedAt),
    );
    return (source: source, ids: [for (final entry in readable) entry.id]);
  }
}

/// Shares the merged conversation's chronology and coverage boundary. A
/// recent-N request can finish only when every source covers its cutoff.
class MergedSummaryHistorySource implements SummaryHistorySource {
  MergedSummaryHistorySource(Map<ConversationRef, SummaryHistorySource> sources)
    : _sources = Map.unmodifiable(sources);

  final Map<ConversationRef, SummaryHistorySource> _sources;
  List<SummaryHistorySource>? _sourcesToPage;

  @override
  Future<void> initialize({required int pageSize}) async {
    await Future.wait(
      _sources.values.map((source) => source.initialize(pageSize: pageSize)),
    );
  }

  @override
  Iterable<SummaryHistoryEntry> get entries {
    final buffer = MergedTimelineBuffer<SummaryHistoryEntry>(_sources.keys);
    final pageable = <(SummaryHistorySource, DateTime?)>[];
    DateTime? frontier;
    for (final MapEntry(key: member, value: source) in _sources.entries) {
      DateTime? oldest;
      final more = source.hasMore;
      buffer.addPage(
        member: member,
        hasMore: more,
        // Only the underlying timeline uses the pagination cursor.
        cursor: more ? 'more' : null,
        events: source.entries.map((entry) {
          if (oldest == null || entry.timestamp.isBefore(oldest!)) {
            oldest = entry.timestamp;
          }
          return MergedEvent(
            source: SourceEventRef(conversation: member, eventId: entry.id),
            timestamp: entry.timestamp,
            isOutgoing: false,
            value: entry,
          );
        }),
      );
      if (more) {
        pageable.add((source, oldest));
        if (oldest != null && (frontier == null || oldest!.isAfter(frontier))) {
          frontier = oldest;
        }
      }
    }
    _sourcesToPage = [
      for (final (source, oldest) in pageable)
        if (oldest == null || oldest == frontier) source,
    ];
    return buffer.coveredEvents.reversed.map((event) {
      final entry = event.value;
      return entry.copyWith(id: event.key);
    });
  }

  @override
  bool get hasMore => _sources.values.any((source) => source.hasMore);

  @override
  Object get position => _SummaryPositions([
    for (final source in _sources.values) source.position,
  ]);

  @override
  Future<void> loadOlder({required int pageSize}) async {
    await Future.wait(
      (_sourcesToPage ?? _sources.values.where((source) => source.hasMore)).map(
        (source) => source.loadOlder(pageSize: pageSize),
      ),
    );
    _sourcesToPage = null;
  }

  @override
  void dispose() {
    for (final source in _sources.values) {
      source.dispose();
    }
  }
}

class _SummaryPositions {
  const _SummaryPositions(this.positions);
  final List<Object> positions;
  static const _equality = ListEquality<Object>();

  @override
  bool operator ==(Object other) =>
      other is _SummaryPositions &&
      _equality.equals(positions, other.positions);

  @override
  int get hashCode => _equality.hash(positions);
}

/// Uses existing Matrix decryption and the existing encrypted private store.
/// No keys, media, transcript jobs, receipts or outgoing messages are created.
class MatrixSummaryHistorySource implements SummaryHistorySource {
  MatrixSummaryHistorySource({
    required this.room,
    PersonalClient? personal,
    this.readUpTo = const {},
  }) : _personal = personal ?? PersonalClient.of(room.client),
       _account = room.client.userID,
       _lockGeneration = PersonalPrivacy.surfaceLockGeneration;

  final Room room;

  /// Read positions of a catch-up. The newest one in the timeline counts, on
  /// an event of any type (a marker can sit on a reaction).
  final Set<String> readUpTo;
  final PersonalClient _personal;
  final String? _account;
  final int _lockGeneration;
  final _storedHidden = <String>{};
  final _fallbackNames = <String, String>{};
  Timeline? _timeline;
  bool _disposed = false;

  void _checkAccess() {
    if (_disposed) throw const SummaryCancelledException();
    if (_account == null || room.client.userID != _account) {
      throw const SummaryException('summary_account_unavailable');
    }
    if (!PersonalPrivacy.surfaceUnlocked ||
        _lockGeneration != PersonalPrivacy.surfaceLockGeneration) {
      throw const SummaryException('summary_locked');
    }
    if (roomMayDisappear(room)) {
      throw const SummaryException('summary_disappearing_room');
    }
  }

  @override
  Future<void> initialize({required int pageSize}) async {
    await loadRoomState(room);
    _checkAccess();
    try {
      await _personal.loadLocal();
      final record = await _personal.readLocalRecord(
        PersonalHiddenMessagesStorage.key,
      );
      final keys = record?['keys'];
      if (keys is List) _storedHidden.addAll(keys.whereType<String>());
    } catch (_) {
      throw const SummaryException('summary_storage_unavailable');
    }
    _checkAccess();
    final timeline = await room.getTimeline(limit: pageSize);
    if (_disposed) {
      timeline.cancelSubscriptions();
      throw const SummaryCancelledException();
    }
    _timeline = timeline;
    _checkAccess();
  }

  @override
  Iterable<SummaryHistoryEntry> get entries sync* {
    _checkAccess();
    final timeline = _timeline;
    if (timeline == null) return;
    final loaded = {for (final event in timeline.events) event.eventId: event};
    var alreadyRead = false;
    for (final original in timeline.events) {
      alreadyRead = alreadyRead || readUpTo.contains(original.eventId);
      final entry = _read(
        original,
        timeline,
        replyTo: quote(
          original,
          loaded: loaded,
          read: (quoted) => _read(quoted, timeline)?.message,
        ),
      );
      if (entry != null) {
        yield alreadyRead ? entry.copyWith(alreadyRead: true) : entry;
      }
    }
  }

  SummaryHistoryEntry? _read(
    Event original,
    Timeline timeline, {
    SummaryReply? replyTo,
  }) => project(
    original,
    timeline: timeline,
    hidden:
        _storedHidden.contains('${room.id}\u0000${original.eventId}') ||
        HiddenMessages.hides(original),
    sender: _sender(original),
    // The account or its proven bridge ghost, by ID. A person who only has
    // the same display name is never taken for the user.
    fromRequester: OwnSenderResolver.of(
      room.client,
    ).isStronglyOwnEvent(original),
    transcript: _transcript(original),
    replyTo: replyTo,
  );

  /// The start of the message that [original] answers. [read] applies the
  /// rules of a message of its own, so a hidden, deleted, protected or
  /// disappearing message is not quoted. Neither is one that is not [loaded]:
  /// nothing proves that it may be. The network's own quote is never used.
  static SummaryReply? quote(
    Event original, {
    required Map<String, Event> loaded,
    required SummaryMessage? Function(Event quoted) read,
  }) {
    final quoted = loaded[original.inReplyToEventId(includingFallback: false)];
    final message = quoted == null ? null : read(quoted);
    return message == null
        ? null
        : SummaryReply(
            sender: message.sender,
            text: message.text,
            fromRequester: message.fromRequester,
          );
  }

  String _sender(Event event) {
    final name = event.senderFromMemoryOrFallback.calcDisplayname().trim();
    if (name.isNotEmpty && !name.startsWith('@')) {
      return name.length > 255 ? name.substring(0, 255) : name;
    }
    return _fallbackNames.putIfAbsent(
      event.senderId,
      () => 'Participant ${_fallbackNames.length + 1}',
    );
  }

  String? _transcript(Event original) {
    // Only readable, completed private-sync results. Reading never requests a
    // transcription or publishes a command, including when the worker is off.
    if (!_personal.ready) return null;
    final id = _personal.transcriptId(original);
    if (_personal.isTranscriptCancellationPending(id)) return null;
    final job = _personal.transcripts[id];
    final text = job?.text;
    return job?.state == JobState.done && text != null && text.trim().isNotEmpty
        ? text.trim()
        : null;
  }

  /// Projection kept separate so privacy and media handling can be verified
  /// with fictional SDK events without opening a database or a network.
  static SummaryHistoryEntry? project(
    Event original, {
    required Timeline timeline,
    required String sender,
    bool hidden = false,
    bool fromRequester = false,
    String? transcript,
    SummaryReply? replyTo,
  }) {
    if (hidden ||
        !original.status.isSent ||
        !original.eventId.startsWith(r'$') ||
        original.stateKey != null ||
        isBridgeTimelineNoise(original) ||
        original.relationshipType == RelationshipTypes.edit ||
        original.relationshipType == RelationshipTypes.reaction ||
        !const {
          EventTypes.Message,
          EventTypes.Encrypted,
          EventTypes.Sticker,
          PollEventContent.startType,
          'm.poll.start',
        }.contains(original.type)) {
      return null;
    }
    SummaryHistoryEntry excluded(String reason) => SummaryHistoryEntry(
      id: original.eventId,
      timestamp: original.originServerTs,
      omission: reason,
    );
    if (isDeletedForDisplay(original)) return excluded('deleted');
    if (original.type == EventTypes.Encrypted) return excluded('encrypted');
    if (!RoundMediaPolicy.fromContent(original.content).canTranscribe) {
      return excluded('protected or disappearing');
    }
    final display = original.getDisplayEvent(timeline);
    if (isDeletedForDisplay(display)) return excluded('deleted');
    if (display.content['fi.mau.whatsapp.undecryptable'] == true ||
        display.content.containsKey('fi.mau.bridge.internal_error') ||
        display.content.containsKey('fi.mau.whatsapp.failed_media')) {
      return excluded('unavailable');
    }
    if (bridgeServiceNotice(display) != null ||
        isBridgeBotSender(original.room, original.senderId)) {
      return null;
    }
    if (!RoundMediaPolicy.fromContent(display.content).canTranscribe) {
      return excluded('protected or disappearing');
    }
    final type = display.type == EventTypes.Sticker
        ? MessageTypes.Sticker
        : display.messageType;
    final attachment = switch (type) {
      MessageTypes.Image => 'Image',
      MessageTypes.Video => 'Video',
      MessageTypes.Audio => 'Audio',
      MessageTypes.File => 'File',
      MessageTypes.Sticker => 'Sticker',
      MessageTypes.Location => 'Location',
      GalleryContent.unstableMsgType || GalleryContent.stableMsgType => 'Album',
      _ => null,
    };
    var unreadAttachment = false;
    String text;
    if (attachment != null) {
      final filename = display.content['filename'];
      // MSC2530 distinguishes captions from filenames. A media body's
      // fallback filename is never presented as the contents of the media.
      final caption = GalleryContent.msgTypes.contains(type)
          ? GalleryContent.of(display)?.caption ?? ''
          : filename is String &&
                filename.isNotEmpty &&
                display.body != filename
          ? _plain(display)
          : '';
      final storedTranscript = transcript?.trim();
      if (storedTranscript != null && storedTranscript.isNotEmpty) {
        text = '[$attachment; existing transcript]\n$storedTranscript';
      } else {
        unreadAttachment = true;
        text = '[$attachment attachment; contents not read]';
      }
      if (caption.isNotEmpty) text += '\nCaption: $caption';
    } else if (const {
      PollEventContent.startType,
      'm.poll.start',
    }.contains(display.type)) {
      final poll = display.content[display.type];
      final question = poll is Map ? poll['question'] : null;
      final value = question is Map
          ? question['m.text'] ?? question['org.matrix.msc1767.text']
          : null;
      text = value is String ? '[Poll] $value' : '[Poll; contents not read]';
      unreadAttachment = value is! String;
    } else if (const {
      MessageTypes.Text,
      MessageTypes.Notice,
      MessageTypes.Emote,
    }.contains(type)) {
      text = _plain(display);
      if (type == MessageTypes.Emote && text.isNotEmpty) {
        text = '[Action] $text';
      }
    } else {
      return excluded('unsupported');
    }
    if (text.trim().isEmpty) return excluded('empty');
    return SummaryHistoryEntry(
      id: original.eventId,
      timestamp: original.originServerTs,
      message: SummaryMessage(
        timestamp: original.originServerTs,
        sender: sender,
        text: text.trim(),
        fromRequester: fromRequester,
        replyTo: replyTo,
      ),
      unreadAttachment: unreadAttachment,
    );
  }

  static String _plain(Event event) => event
      .calcUnlocalizedBody(
        hideReply: true,
        hideEdit: true,
        plaintextBody: true,
        removeMarkdown: true,
      )
      .trim();

  @override
  bool get hasMore {
    _checkAccess();
    return _timeline?.canRequestHistory ?? false;
  }

  @override
  Object get position {
    _checkAccess();
    final timeline = _timeline;
    return (
      timeline?.events.length ?? 0,
      room.prev_batch,
      timeline?.events.lastOrNull?.eventId,
    );
  }

  @override
  Future<void> loadOlder({required int pageSize}) async {
    _checkAccess();
    await _timeline?.requestHistory(historyCount: pageSize);
    _checkAccess();
  }

  @override
  void dispose() {
    _disposed = true;
    _timeline?.cancelSubscriptions();
    _timeline = null;
    _storedHidden.clear();
    _fallbackNames.clear();
  }
}
