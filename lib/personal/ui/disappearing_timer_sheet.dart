// SPDX-License-Identifier: AGPL-3.0-or-later
import 'package:chatloom/pages/chat/message_deletion.dart'
    show bridgedNetworkLabel;
import 'package:chatloom/personal/disappearing_label.dart';
import 'package:chatloom/personal/disappearing_timer.dart';
import 'package:chatloom/personal/matrix_error_text.dart';
import 'package:chatloom/personal/ui/notion_chat_details_page.dart'
    show NotionValueTag;
import 'package:chatloom/ui/notion/notion.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';

String _network(Room room) => bridgedNetworkLabel(room) ?? 'the network';

/// Changes the disappearing-message timer of one of [rooms] (the sources of
/// a merged person whose network takes one; a single chat has one).
Future<void> changeDisappearingTimer(
  BuildContext context,
  List<Room> rooms,
) async {
  final room = rooms.length == 1
      ? rooms.single
      : await showNotionSheet<Room>(
          context: context,
          title: 'Disappearing messages',
          builder: (context) => Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final room in rooms)
                NotionListRow(
                  key: ValueKey('timer-source-${room.id}'),
                  title: _network(room),
                  subtitle: room.getLocalizedDisplayname(),
                  trailing: NotionValueTag(
                    disappearingTimerLabel(room) ?? 'Off',
                  ),
                  onTap: () => Navigator.of(context).pop(room),
                ),
            ],
          ),
        );
  if (room == null || !context.mounted) return;
  final messenger = ScaffoldMessenger.maybeOf(context);
  final picked = await showNotionSheet<({DisappearingChoice? choice})>(
    context: context,
    title: 'Disappearing messages',
    builder: (context) => _TimerPicker(room: room),
  );
  if (picked == null) return;
  String text;
  try {
    await setDisappearingTimer(room, picked.choice);
    final choice = picked.choice;
    text = choice == null
        ? 'Disappearing messages turned off'
        : 'New messages disappear after '
              '${disappearingDurationLabel(choice.timer)}';
  } catch (error) {
    text = humanErrorText(error, network: bridgedNetworkLabel(room));
  }
  messenger?.showSnackBar(SnackBar(content: Text(text)));
}

class _TimerPicker extends StatefulWidget {
  final Room room;
  const _TimerPicker({required this.room});

  @override
  State<_TimerPicker> createState() => _TimerPickerState();
}

class _TimerPickerState extends State<_TimerPicker> {
  late final _choices = disappearingChoices(widget.room);
  late final _current = currentDisappearingChoice(widget.room);
  late final bool _off = disappearingTimerLabel(widget.room) == null;

  /// Null: "Off". Only meaningful once [_picked] or when the chat's timer
  /// is one of the choices.
  late DisappearingChoice? _selected = _current;
  bool _picked = false;

  void _pick(DisappearingChoice? choice) => setState(() {
    _selected = choice;
    _picked = true;
  });

  @override
  Widget build(BuildContext context) {
    final typography = context.notion.typography;
    final offSelected = _picked ? _selected == null : _off;
    final changed = _picked && (_selected != _current || offSelected != _off);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'This changes the chat for everyone in it, on '
          '${_network(widget.room)} too, not only for you. It applies to new '
          'messages.',
          key: const ValueKey('timer-for-everyone'),
          style: typography.callout,
        ),
        const SizedBox(height: NotionSpace.xs),
        ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(context).height * .5,
          ),
          child: ListView(
            shrinkWrap: true,
            children: [
              NotionChoiceRow(
                key: const ValueKey('timer-off'),
                title: 'Off',
                selected: offSelected,
                onTap: () => _pick(null),
              ),
              for (final choice in _choices)
                NotionChoiceRow(
                  key: ValueKey('timer-${choice.timer.inSeconds}'),
                  title:
                      disappearingDurationLabel(choice.timer) +
                      (choice.type == 'after_read' ? ' after reading' : ''),
                  selected: _selected == choice,
                  onTap: () => _pick(choice),
                ),
            ],
          ),
        ),
        const SizedBox(height: NotionSpace.sm),
        NotionButton.primary(
          key: const ValueKey('timer-save'),
          label: 'Set for everyone',
          expand: true,
          onPressed: changed
              ? () => Navigator.of(context).pop((choice: _selected))
              : null,
        ),
      ],
    );
  }
}
