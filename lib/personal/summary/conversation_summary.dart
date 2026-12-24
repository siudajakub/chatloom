// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:convert';

import 'package:chatloom/personal/disappearing_state.dart';
import 'package:chatloom/personal/inbox_projection.dart';
import 'package:chatloom/personal/personal_client.dart';
import 'package:chatloom/personal/privacy.dart';
import 'package:chatloom/personal/summary/summary_history.dart';
import 'package:chatloom/personal/summary/summary_journal.dart';
import 'package:chatloom/personal/summary/ui/conversation_summary_sheet.dart';
import 'package:chatloom/widgets/app_lock.dart';
import 'package:collection/collection.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';
import 'package:personal_core/personal_core.dart';

bool canUseConversationAssistant(Room room) =>
    room.membership == Membership.join &&
    !room.isArchived &&
    !room.isSpace &&
    !PersonalPrivacy.isJournal(room);

/// Starts from a single explicit Matrix conversation.
Future<void> showConversationAssistant(
  BuildContext context, {
  required Room room,
  required bool Function() isCurrent,
  bool asking = false,
}) {
  if (!asking && room.isDirectChatForDisplay) return Future.value();
  return _showConversationAssistant(
    context,
    rooms: [room],
    chatName: InboxProjection(PersonalClient.of(room.client)).displayName(room),
    isCurrent: isCurrent,
    asking: asking,
  );
}

/// One read-only request over the active sources shown for a merged person.
Future<void> showMergedConversationAssistant(
  BuildContext context, {
  required List<Room> rooms,
  required int linkedRoomCount,
  required String chatName,
  required bool Function() isCurrent,
  required bool asking,
}) => _showConversationAssistant(
  context,
  rooms: List.unmodifiable(rooms),
  linkedRoomCount: linkedRoomCount,
  chatName: chatName,
  isCurrent: isCurrent,
  asking: asking,
);

/// What happened in the chats of [positions] after the events up to which
/// each counts as read. The result says how many chats have no such position
/// and are not included. Reading it changes no read state.
Future<void> showConversationCatchUp(
  BuildContext context, {
  required Map<Room, Set<String>> positions,
  required String chatName,
  required bool Function() isCurrent,
  required void Function(Room room, String eventId) onOpenMessage,
  VoidCallback? onOpenChat,
  VoidCallback? onMarkRead,
}) => _showConversationAssistant(
  context,
  rooms: [
    for (final MapEntry(key: room, value: ids) in positions.entries)
      if (ids.isNotEmpty) room,
  ],
  chatName: chatName,
  isCurrent: isCurrent,
  asking: false,
  catchUp: (
    positions: positions,
    onOpenMessage: onOpenMessage,
    onOpenChat: onOpenChat,
    onMarkRead: onMarkRead,
  ),
);

typedef _CatchUp = ({
  Map<Room, Set<String>> positions,
  void Function(Room room, String eventId) onOpenMessage,
  VoidCallback? onOpenChat,
  VoidCallback? onMarkRead,
});

/// The last finished catch-up, so that closing its sheet by mistake does not
/// cost a second request. Only for the same range, account and unlock.
({String key, CatchUpLinks links, SummaryResult result})? _lastCatchUp;

String _catchUpKey(
  Map<Room, Set<String>> positions,
  int lockGeneration,
  SummaryRequest request,
) => jsonEncode([
  lockGeneration,
  request.language,
  for (final MapEntry(key: room, value: ids) in positions.entries.sortedBy(
    (entry) => entry.key.id,
  ))
    [
      room.client.userID,
      room.id,
      room.lastEvent?.eventId,
      [...ids]..sort(),
    ],
]);

/// The user's own display names in [rooms], never a Matrix ID.
Future<Set<String>> _requesterNames(Iterable<Room> rooms) async {
  final names = <String>{};
  for (final room in rooms) {
    final id = room.client.userID;
    if (id == null) continue;
    try {
      final member =
          room.getState(EventTypes.RoomMember, id)?.asUser(room) ??
          await room.client.database.getUser(id, room);
      final name = member?.displayName?.trim() ?? '';
      if (name.isNotEmpty && !name.startsWith('@') && name.length <= 255) {
        names.add(name);
      }
    } catch (_) {
      // Only a hint: the user's own messages carry the name too.
    }
  }
  return names;
}

Future<void> _showConversationAssistant(
  BuildContext context, {
  required List<Room> rooms,
  required String chatName,
  required bool Function() isCurrent,
  required bool asking,
  int? linkedRoomCount,
  _CatchUp? catchUp,
}) async {
  if (rooms.isEmpty) return;
  final room = rooms.first;
  final personal = PersonalClient.of(room.client);
  final account = room.client.userID;
  final lockGeneration = PersonalPrivacy.surfaceLockGeneration;
  final sourceDescription = linkedRoomCount == null
      ? null
      : linkedRoomCount == rooms.length
      ? 'Includes all ${rooms.length} linked chats.'
      : 'Includes ${rooms.length} of $linkedRoomCount linked chats currently available.';
  bool current() =>
      context.mounted &&
      isCurrent() &&
      PersonalPrivacy.surfaceUnlocked &&
      lockGeneration == PersonalPrivacy.surfaceLockGeneration &&
      account == room.client.userID &&
      rooms.every(
        (source) =>
            identical(source.client, personal.client) &&
            identical(source.client.getRoomById(source.id), source) &&
            canUseConversationAssistant(source),
      );
  if (account == null || !current()) return;

  bool hasDisappearingMessages() => rooms.any(roomMayDisappear);
  final journal = SummaryJournal(
    personal: personal,
    isCurrent: () => current() && !hasDisappearingMessages(),
  );
  // Resolves the message numbers of a catch-up; never leaves this device.
  CatchUpLinks? links;
  await showConversationSummary(
    context,
    catchUp: catchUp == null
        ? null
        : CatchUpActions(
            onOpenMessage: (number) {
              final event = links?[number];
              final source = rooms.firstWhereOrNull(
                (room) => room.id == event?.conversation.roomId,
              );
              if (event == null || source == null) return;
              catchUp.onOpenMessage(source, event.eventId);
            },
            onOpenChat: catchUp.onOpenChat,
            onMarkRead: catchUp.onMarkRead,
          ),
    chatName: chatName,
    sourceDescription: sourceDescription,
    asking: asking,
    isCurrent: current,
    accessChanges: Listenable.merge([personal, AppLock.of(context).controller]),
    summarize: (request, onProgress, cancellation) async {
      cancellation.throwIfCancelled();
      if (!current()) throw const SummaryCancelledException();
      onProgress(const SummaryUiProgress(stage: SummaryUiStage.checkingAccess));
      await personal.load();
      cancellation.throwIfCancelled();
      await Future.wait(rooms.map(loadRoomState));
      cancellation.throwIfCancelled();
      if (hasDisappearingMessages()) {
        throw const SummaryException('disappearing_messages');
      }
      final catchUpKey = catchUp == null
          ? null
          : _catchUpKey(catchUp.positions, lockGeneration, request);
      if (_lastCatchUp case final last? when last.key == catchUpKey) {
        links = last.links;
        return last.result;
      }
      journal.validate(asking: asking, catchingUp: catchUp != null);
      onProgress(const SummaryUiProgress(stage: SummaryUiStage.loadingHistory));
      void collected(int count) {
        if (!current()) {
          cancellation.cancel();
          return;
        }
        onProgress(
          SummaryUiProgress(
            stage: SummaryUiStage.loadingHistory,
            messageCount: count,
          ),
        );
      }

      const collector = SummaryHistoryCollector();
      final SummarySource history;
      if (catchUp != null) {
        final range = await collector.collectSince(
          sources: {
            for (final source in rooms)
              personal.ref(source): MatrixSummaryHistorySource(
                room: source,
                personal: personal,
                readUpTo: catchUp.positions[source]!,
              ),
          },
          omittedChats: catchUp.positions.length - rooms.length,
          requesterNames: await _requesterNames(rooms),
          cancellation: cancellation,
          onProgress: collected,
        );
        history = range.source;
        links = range.links;
        // An older worker reads this as "the last N messages".
        request = SummaryRequest(
          purpose: SummaryPurpose.catchUp,
          amount: history.messages.length,
          language: request.language,
        );
      } else {
        history = await collector.collect(
          source: rooms.length == 1
              ? MatrixSummaryHistorySource(room: room, personal: personal)
              : MergedSummaryHistorySource({
                  for (final source in rooms)
                    personal.ref(source): MatrixSummaryHistorySource(
                      room: source,
                      personal: personal,
                    ),
                }),
          request: request,
          cancellation: cancellation,
          onProgress: collected,
        );
      }
      cancellation.throwIfCancelled();
      final source = sourceDescription == null
          ? history
          : history.withCoverage(
              complete: history.complete && linkedRoomCount == rooms.length,
              coverageNote: [
                sourceDescription,
                ?history.coverageNote,
              ].join(' '),
            );
      onProgress(
        SummaryUiProgress(
          stage: SummaryUiStage.syncing,
          messageCount: source.messages.length,
        ),
      );
      final result = await journal.generate(
        // Only an account-bound anchor for the journal's existing manifest.
        // The context already contains the validated source projection.
        conversation: personal.ref(room),
        request: request,
        source: source,
        cancellation: cancellation,
        onState: (processing) => onProgress(
          SummaryUiProgress(
            stage: processing
                ? SummaryUiStage.summarizing
                : SummaryUiStage.waitingWorker,
            messageCount: source.messages.length,
          ),
        ),
      );
      final known = links;
      if (known == null || catchUpKey == null) return result;
      final items = result.items;
      final checked = items == null
          ? result
          : result.withItems([
              for (final item in items)
                CatchUpItem(
                  section: item.section,
                  text: item.text,
                  // A number that names no missed message is no link.
                  refs: item.refs.where((ref) => known[ref] != null),
                ),
            ]);
      if (!known.loadFailed) {
        _lastCatchUp = (key: catchUpKey, links: known, result: checked);
      }
      return checked;
    },
  );
}
