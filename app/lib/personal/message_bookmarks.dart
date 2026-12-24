// SPDX-License-Identifier: AGPL-3.0-or-later
import 'package:chatloom/personal/personal_client.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';

/// Private bookmarks of single messages (synced through the private
/// journal, listed under Settings › Bookmarks). Ordinary and merged chats
/// share them.
abstract final class MessageBookmarks {
  static String keyOf(PersonalClient personal, Event event) =>
      'bookmark:${personal.transcriptId(event)}';

  static bool isBookmarked(PersonalClient personal, Event event) =>
      personal.values.containsKey(keyOf(personal, event));

  /// Whether [event] can be bookmarked: a sent, readable message.
  static bool canBookmark(Event event) =>
      event.status.isSent && !event.redacted && event.eventId.startsWith(r'$');

  /// Bookmarks [event], or removes its bookmark; confirms with a snackbar
  /// that opens the list, or takes the removal back.
  static Future<void> toggle(
    BuildContext context,
    PersonalClient personal,
    Event event,
  ) async {
    final key = keyOf(personal, event);
    if (personal.values.containsKey(key)) {
      return remove(context, personal, key);
    }
    final messenger = ScaffoldMessenger.maybeOf(context);
    final router = GoRouter.maybeOf(context);
    try {
      await personal.put(key, {
        'source': personal.source(event).toJson(),
        'network': PersonalClient.networkOf(event.room),
        'createdAt': DateTime.now().toUtc().toIso8601String(),
      });
      messenger?.showSnackBar(
        SnackBar(
          persist: false,
          content: const Text('Saved to Bookmarks'),
          action: router == null
              ? null
              : SnackBarAction(
                  label: 'View',
                  onPressed: () => router.push('/rooms/settings/bookmarks'),
                ),
        ),
      );
    } catch (_) {
      messenger?.showSnackBar(
        const SnackBar(
          content: Text(
            'The bookmark was not saved. Check private sync and try again.',
          ),
        ),
      );
    }
  }

  /// Removes the bookmark [key] (chats and Settings › Bookmarks). Undo puts
  /// the same bookmark back, with the time it was saved, also after the page
  /// it was removed on has closed.
  static Future<void> remove(
    BuildContext context,
    PersonalClient personal,
    String key,
  ) async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    final saved = personal.values[key];
    try {
      await personal.delete(key);
    } catch (_) {
      messenger?.showSnackBar(
        const SnackBar(
          content: Text(
            'The bookmark was not removed. Check private sync and try again.',
          ),
        ),
      );
      return;
    }
    messenger?.showSnackBar(
      SnackBar(
        persist: false,
        content: const Text('Removed from Bookmarks'),
        action: saved == null
            ? null
            : SnackBarAction(
                label: 'Undo',
                onPressed: () async {
                  try {
                    await personal.put(key, saved);
                  } catch (_) {
                    messenger.showSnackBar(
                      const SnackBar(
                        content: Text(
                          'The bookmark was not restored. Check private sync '
                          'and try again.',
                        ),
                      ),
                    );
                  }
                },
              ),
      ),
    );
  }
}
