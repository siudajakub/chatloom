// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';

import 'package:chatloom/personal/inbox_projection.dart';
import 'package:chatloom/personal/personal_client.dart';
import 'package:chatloom/personal/privacy.dart';
import 'package:chatloom/personal/reminder_list.dart';
import 'package:chatloom/personal/reminder_suggestion.dart';
import 'package:chatloom/personal/reminder_undo.dart';
import 'package:chatloom/personal/ui/reminders_page.dart';
import 'package:chatloom/ui/notion/notion.dart';
import 'package:material_ui/material_ui.dart';

/// The space under the message [eventId] where its reminder chip appears.
///
/// Costs nothing until then. [ReminderSuggestions] opens and closes it only
/// where that moves nothing the user reads, so the reveal may animate; a
/// chip that must go elsewhere turns blank and keeps its height.
class ReminderSuggestionSlot extends StatefulWidget {
  final ReminderSuggestions suggestions;
  final String eventId;
  const ReminderSuggestionSlot({
    super.key,
    required this.suggestions,
    required this.eventId,
  });

  @override
  State<ReminderSuggestionSlot> createState() => _ReminderSuggestionSlotState();
}

class _ReminderSuggestionSlotState extends State<ReminderSuggestionSlot> {
  /// The place as last shown here; stays while the chip collapses.
  ReminderChipPlace? _place;
  ReminderSuggestion? _suggestion;
  bool _open = false, _instant = true;

  @override
  void initState() {
    super.initState();
    widget.suggestions.addListener(_changed);
    // A row built again while scrolling shows its chip as it was.
    _take();
  }

  @override
  void didUpdateWidget(ReminderSuggestionSlot oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.suggestions, widget.suggestions)) {
      oldWidget.suggestions.removeListener(_changed);
      widget.suggestions.addListener(_changed);
    }
    if (oldWidget.eventId != widget.eventId) {
      // A sent message got its real id: another message's chip never moves in.
      _place = null;
      _suggestion = null;
      _open = false;
    }
    _take();
  }

  @override
  void dispose() {
    widget.suggestions.removeListener(_changed);
    super.dispose();
  }

  bool _take() {
    final place = widget.suggestions.value;
    final open = place?.eventId == widget.eventId;
    if (open == _open && (!open || identical(place, _place))) return false;
    _open = open;
    if (open) {
      _place = place;
      _suggestion = place!.suggestion ?? _suggestion;
    }
    return true;
  }

  void _changed() {
    final first = _place == null;
    if (!_take()) return;
    if (first) _instant = _place?.instant ?? true;
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final place = _place;
    final suggestion = _suggestion;
    if (place == null) return const SizedBox.shrink();
    return NotionSizeReveal(
      visible: _open,
      revealOnMount: !_instant,
      child: suggestion == null
          // Built again after it went blank: the same height, empty.
          ? const SizedBox(height: NotionSize.touchTarget)
          : Visibility(
              visible: place.suggestion != null,
              maintainSize: true,
              maintainAnimation: true,
              maintainState: true,
              child: IgnorePointer(
                ignoring: !_open,
                child: ReminderSuggestionChip(
                  suggestion: suggestion,
                  suggestions: widget.suggestions,
                ),
              ),
            ),
    );
  }
}

enum _Hide { suggestion, chat }

/// "Remind me · Fri 14:00 ×". A tap sets the reminder; × opens the two ways
/// to be rid of it.
class ReminderSuggestionChip extends StatefulWidget {
  final ReminderSuggestion suggestion;
  final ReminderSuggestions suggestions;
  const ReminderSuggestionChip({
    super.key,
    required this.suggestion,
    required this.suggestions,
  });

  @override
  State<ReminderSuggestionChip> createState() => _ReminderSuggestionChipState();
}

class _ReminderSuggestionChipState extends State<ReminderSuggestionChip> {
  bool _saving = false;

  Future<void> _set() async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      await setSuggestedReminder(
        context,
        widget.suggestion,
        widget.suggestions,
      );
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _hide(BuildContext anchor) async {
    final suggestions = widget.suggestions;
    final memory = suggestions.memory;
    if (memory == null) return;
    final rooms = suggestions.roomIds;
    final eventId = widget.suggestion.event.eventId;
    final messenger = ScaffoldMessenger.maybeOf(context);
    final choice = await showNotionMenu<_Hide>(
      anchor,
      semanticLabel: 'Suggested reminder',
      keyPrefix: 'reminder-suggestion',
      entries: const [
        NotionMenuEntry(
          value: _Hide.suggestion,
          label: 'Hide suggestion',
          icon: Icons.close,
        ),
        NotionMenuEntry(
          value: _Hide.chat,
          label: 'Don’t suggest in this chat',
          icon: Icons.alarm_off_outlined,
        ),
      ],
    );
    switch (choice) {
      case _Hide.suggestion:
        memory.dismiss(eventId, rooms, suggestions.clock());
      case _Hide.chat:
        memory.turnOff(rooms, suggestions.clock());
        _say(
          messenger,
          const Text('No more suggestions in this chat'),
          SnackBarAction(label: 'Undo', onPressed: () => memory.turnOn(rooms)),
        );
      case null:
    }
  }

  @override
  Widget build(BuildContext context) {
    final notion = context.notion;
    final now = widget.suggestions.clock();
    final localizations = MaterialLocalizations.of(context);
    final use24h = MediaQuery.alwaysUse24HourFormatOf(context);
    final at = widget.suggestion.remindAt;
    final when = reminderShortWhen(at, now, localizations, use24h: use24h);
    final spoken = reminderShortWhen(
      at,
      now,
      localizations,
      use24h: use24h,
      spoken: true,
    );
    // The targets are 48 high; the pill drawn between them is smaller.
    return SelectionContainer.disabled(
      child: Stack(
        children: [
          Positioned.fill(
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: NotionSpace.xs),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: notion.colors.surface,
                  borderRadius: NotionRadius.pillAll,
                ),
              ),
            ),
          ),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: Semantics(
                  button: true,
                  enabled: !_saving,
                  label: 'Suggested reminder, $spoken',
                  excludeSemantics: true,
                  onTap: _saving ? null : _set,
                  child: NotionTapTarget(
                    key: const Key('reminder_suggestion'),
                    behavior: HitTestBehavior.opaque,
                    onTap: _saving ? null : _set,
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(
                        minHeight: NotionSize.touchTarget,
                      ),
                      child: Padding(
                        padding: const EdgeInsetsDirectional.only(
                          start: NotionSpace.sm,
                          top: NotionSpace.sm,
                          bottom: NotionSpace.sm,
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          spacing: NotionSpace.xs,
                          children: [
                            Icon(
                              Icons.alarm_outlined,
                              size: NotionSize.iconSm,
                              color: notion.colors.accent,
                            ),
                            Flexible(
                              child: Text(
                                'Remind me · $when',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: NotionType.caption.copyWith(
                                  color: notion.colors.text,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              Builder(
                builder: (anchor) => Semantics(
                  button: true,
                  label: 'Hide suggested reminder',
                  excludeSemantics: true,
                  onTap: () => _hide(anchor),
                  child: NotionTapTarget(
                    key: const Key('reminder_suggestion_hide'),
                    behavior: HitTestBehavior.opaque,
                    onTap: () => _hide(anchor),
                    child: SizedBox.square(
                      dimension: NotionSize.touchTarget,
                      child: Icon(
                        Icons.close,
                        size: NotionSize.iconSm,
                        color: notion.colors.textSecondary,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

void _say(
  ScaffoldMessengerState? messenger,
  Widget content, [
  SnackBarAction? action,
]) => messenger
  ?..hideCurrentSnackBar()
  ..showSnackBar(SnackBar(content: content, action: action, persist: false));

const _failed = Text(
  'The reminder could not be saved. Check private sync and try again.',
);

/// Sets the reminder of [suggestion] for its message, and offers Undo and
/// Change. Both work at once, before the worker has confirmed the reminder
/// ([ReminderUndo]), and after the chat was closed.
Future<void> setSuggestedReminder(
  BuildContext context,
  ReminderSuggestion suggestion,
  ReminderSuggestions suggestions,
) async {
  final event = suggestion.event;
  final personal = PersonalClient.of(event.room.client);
  final memory = suggestions.memory;
  final rooms = suggestions.roomIds;
  final clock = suggestions.clock;
  final messenger = ScaffoldMessenger.maybeOf(context);
  final navigator = Navigator.of(context);
  final localizations = MaterialLocalizations.of(context);
  final use24h = MediaQuery.alwaysUse24HourFormatOf(context);

  Future<String> create(DateTime at, {bool untilReply = false}) =>
      createReminder(
        personal.command,
        conversation: personal.ref(event.room).toJson(),
        dueAt: at,
        untilReply: untilReply,
        anchorEventId: event.eventId,
      );

  Future<void> undo(String id) async {
    await ReminderUndo.of(personal).request(id);
    suggestions.refresh();
  }

  late final void Function(String id, DateTime at) confirm;

  // The new reminder first: a failure leaves the old one.
  Future<void> change(String id, DateTime at) async {
    final generation = PersonalPrivacy.surfaceGeneration;
    if (!navigator.mounted || !PersonalPrivacy.surfaceUnlocked) return;
    final result = await showReminderEditor(
      navigator.context,
      chatName: InboxProjection(personal).displayName(event.room),
      suggestedAt: at,
      clock: clock,
    );
    final due = result?.dueAt;
    if (due == null || PersonalPrivacy.surfaceGeneration != generation) return;
    try {
      final next = await create(due, untilReply: result!.untilReply);
      await undo(id);
      confirm(next, due);
    } catch (_) {
      _say(messenger, _failed);
    }
  }

  confirm = (id, at) => _say(
    messenger,
    Row(
      children: [
        Expanded(
          child: Text(
            'Reminder set · ${reminderWhen(at, clock(), localizations, use24h: use24h)}',
          ),
        ),
        Builder(
          builder: (context) => TextButton(
            onPressed: () {
              messenger?.hideCurrentSnackBar();
              unawaited(change(id, at));
            },
            style: TextButton.styleFrom(
              foregroundColor: Theme.of(context).snackBarTheme.actionTextColor,
            ),
            child: const Text('Change'),
          ),
        ),
      ],
    ),
    SnackBarAction(label: 'Undo', onPressed: () => unawaited(undo(id))),
  );

  final at = suggestion.remindAt;
  if (!reminderTimeValid(at, clock())) {
    // The chat stayed open past the suggested time.
    suggestions.refresh();
    return;
  }
  try {
    final id = await create(at);
    memory?.accepted(rooms);
    suggestions.refresh();
    confirm(id, at);
  } catch (_) {
    _say(messenger, _failed);
  }
}
