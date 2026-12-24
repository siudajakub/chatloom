// SPDX-License-Identifier: AGPL-3.0-or-later

/// Archive, Mark as read and Mark as unread in a conversation's ⋯ menu: the
/// same changes as the inbox row's long-press menu, made where the chat is
/// open. Ordinary and merged conversations share them.
library;

import 'package:chatloom/personal/inbox_projection.dart';
import 'package:chatloom/personal/personal_client.dart';
import 'package:chatloom/personal/push_rule_mirror.dart';
import 'package:chatloom/personal/ui/chat_preferences_page.dart'
    show canEditChatPreferences;
import 'package:chatloom/ui/notion/metadata_actions.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';

/// What the ⋯ menu shows of the conversation's inbox row: whether anything
/// is unread, whether it is archived and whether that can be changed now
/// (private sync ready, no conflict).
typedef ConversationInboxState = ({bool unread, bool archived, bool canChange});

ConversationInboxState conversationInboxState(
  PersonalClient personal,
  String entity,
  Iterable<Room> sources,
) => (
  // The inbox's own rule, so the menu never contradicts the row.
  unread: sources.any(personalRoomUnread),
  archived: InboxProjection(personal).metadataForEntity(entity).archived,
  canChange: canEditChatPreferences(personal, 'org:$entity'),
);

/// Archives or unarchives [entity] like the inbox: at once, "Chat archived"
/// with Undo, a failure explained in a snackbar. The conversation stays
/// open. Undo works after it is closed, but only for the same account.
Future<void> runConversationArchive(
  BuildContext context,
  PersonalClient personal,
  String entity, {
  required bool archive,
  required List<Room> sources,
}) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  final account = personal.client.userID;
  void say(String text, {VoidCallback? undo}) => messenger
    ?..hideCurrentSnackBar()
    ..showSnackBar(
      SnackBar(
        persist: false,
        content: Text(text),
        action: undo == null
            ? null
            : SnackBarAction(label: 'Undo', onPressed: undo),
      ),
    );
  Future<void> write(bool archived) => NotionMetadataActions.setArchived(
    personal,
    entity,
    archived,
    sources: sources,
  );

  try {
    await write(archive);
  } catch (_) {
    say(
      archive
          ? 'Couldn’t archive the chat. Check private sync and try again.'
          : 'Couldn’t move the chat back. Check private sync and try again.',
    );
    return;
  }
  say(
    archive ? 'Chat archived' : 'Chat unarchived',
    undo: () {
      if (personal.client.userID != account) return;
      write(!archive).catchError(
        (Object _) => say('Couldn’t undo. Check private sync and try again.'),
      );
    },
  );
}

/// "Mark as unread" from an open conversation (Telegram, WhatsApp): closes
/// it first and only then runs [mark]. An open chat clears the manual
/// unread flag whenever it (re)loads its live timeline, so a flag set while
/// it stays open would not last.
Future<void> leaveAndMarkUnread(
  BuildContext context,
  Future<void> Function() mark,
) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  returnToInbox(context);
  try {
    await mark();
  } catch (_) {
    messenger
      ?..hideCurrentSnackBar()
      ..showSnackBar(
        const SnackBar(
          content: Text('Couldn’t mark the chat as unread. Try again.'),
        ),
      );
  }
}

/// Closes the conversation of [context]. One that was pushed over another
/// page (a search hit, a bookmark) is popped as well: the inbox route alone
/// would leave it on top.
void returnToInbox(BuildContext context) {
  final router = GoRouter.maybeOf(context);
  Navigator.maybeOf(
    context,
  )?.popUntil((route) => route.isFirst || route.settings is Page);
  router?.go('/rooms');
}
