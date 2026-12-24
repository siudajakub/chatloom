// SPDX-License-Identifier: AGPL-3.0-or-later
import 'package:chatloom/personal/media/avatar_resolver.dart';
import 'package:chatloom/ui/notion/notion.dart';
import 'package:chatloom/widgets/avatar.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';

/// One option of a poll with the people who chose it (Matrix user ids).
typedef PollOptionVoters = ({String label, List<String> voters});

/// "See who voted" under a poll whose votes are visible. It shows what this
/// device already has; nothing is asked of the network.
class PollVotersButton extends StatelessWidget {
  final Room room;
  final String question;
  final List<PollOptionVoters> options;

  /// The bubble's own text colour.
  final Color foreground;

  const PollVotersButton({
    super.key,
    required this.room,
    required this.question,
    required this.options,
    required this.foreground,
  });

  @override
  Widget build(BuildContext context) => NotionButton.ghost(
    key: const ValueKey('poll-voters'),
    label: 'See who voted',
    icon: Icons.group_outlined,
    foreground: foreground,
    onPressed: () => showPollVoters(
      context,
      room: room,
      question: question,
      options: options,
    ),
  );
}

/// Who chose what in a poll (Telegram's "View results"): every option in
/// full, then its voters by name.
Future<void> showPollVoters(
  BuildContext context, {
  required Room room,
  required String question,
  required List<PollOptionVoters> options,
}) => showNotionSheet<void>(
  context: context,
  title: 'Votes',
  builder: (context) =>
      _PollVoters(room: room, question: question, options: options),
);

class _PollVoters extends StatelessWidget {
  final Room room;
  final String question;
  final List<PollOptionVoters> options;
  const _PollVoters({
    required this.room,
    required this.question,
    required this.options,
  });

  @override
  Widget build(BuildContext context) {
    final typography = context.notion.typography;
    final rows = <Widget Function()>[
      () => Text(question, style: NotionType.bodyStrong),
      for (final option in options) ...[
        () => Padding(
          padding: const EdgeInsets.only(
            top: NotionSpace.lg,
            bottom: NotionSpace.xxs,
          ),
          child: Semantics(
            header: true,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Text(option.label, style: typography.calloutMuted),
                ),
                const SizedBox(width: NotionSpace.sm),
                Text('${option.voters.length}', style: typography.calloutMuted),
              ],
            ),
          ),
        ),
        for (final voter in option.voters) () => _voter(voter),
      ],
    ];
    return ConstrainedBox(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(context).height * .6,
      ),
      child: ListView.builder(
        shrinkWrap: true,
        itemCount: rows.length,
        itemBuilder: (_, index) => rows[index](),
      ),
    );
  }

  Widget _voter(String id) {
    final user = room.unsafeGetUserFromMemoryOrFallback(id);
    final name = user.calcDisplayname();
    return NotionListRow(
      leadingWidth: NotionSize.avatar,
      leading: Avatar(
        client: room.client,
        mxContent: userAvatarUri(user),
        name: name,
        size: NotionSize.avatar,
      ),
      title: name,
      subtitle: id == room.client.userID && name != 'You' ? 'You' : null,
    );
  }
}
