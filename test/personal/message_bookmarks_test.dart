// SPDX-License-Identifier: AGPL-3.0-or-later
// Removing a bookmark, from a chat and from the Bookmarks page, can be
// undone. Fictional offline fixtures only.
import 'package:chatloom/personal/message_bookmarks.dart';
import 'package:chatloom/ui/notion/notion_theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../notion/conversation_test_support.dart';

/// Private metadata in memory.
class _Private extends ConversationPersonal {
  _Private(super.client);
  bool fail = false;

  @override
  bool get ready => true;

  @override
  Future<void> put(String key, Map<String, dynamic> value) async {
    if (fail) throw StateError('Offline fixture');
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    if (fail) throw StateError('Offline fixture');
    values.remove(key);
  }
}

void main() {
  late _Private personal;
  late ConversationRoom room;

  setUp(() {
    final client = ConversationClient();
    room = ConversationRoom(client, '!bookmarks:example.invalid');
    personal = _Private(client);
  });
  tearDown(() => personal.dispose());

  Future<void> pump(
    WidgetTester tester,
    Future<void> Function(BuildContext context) action,
  ) => tester.pumpWidget(
    MaterialApp(
      theme: NotionTheme.build(Brightness.dark),
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => action(context),
            child: const Text('Remove'),
          ),
        ),
      ),
    ),
  );

  for (final fromPage in [false, true]) {
    testWidgets('Undo restores the same bookmark (from the page: $fromPage)', (
      tester,
    ) async {
      final event = room.message(r'$saved', 'Fictional saved message');
      final key = MessageBookmarks.keyOf(personal, event);
      final saved = <String, dynamic>{
        'source': personal.source(event).toJson(),
        'network': 'whatsapp',
        'createdAt': '2026-10-16T16:40:00.000Z',
      };
      personal.values[key] = saved;
      await pump(
        tester,
        (context) => fromPage
            ? MessageBookmarks.remove(context, personal, key)
            : MessageBookmarks.toggle(context, personal, event),
      );
      await tester.tap(find.text('Remove'));
      await tester.pumpAndSettle();
      expect(MessageBookmarks.isBookmarked(personal, event), isFalse);
      expect(find.text('Removed from Bookmarks'), findsOneWidget);
      await tester.tap(find.text('Undo'));
      await tester.pumpAndSettle();
      expect(personal.values[key], saved);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('a failed removal keeps the bookmark and says so', (
    tester,
  ) async {
    final event = room.message(r'$saved', 'Fictional saved message');
    final key = MessageBookmarks.keyOf(personal, event);
    personal
      ..values[key] = {'network': 'whatsapp'}
      ..fail = true;
    await pump(
      tester,
      (context) => MessageBookmarks.toggle(context, personal, event),
    );
    await tester.tap(find.text('Remove'));
    await tester.pumpAndSettle();
    expect(MessageBookmarks.isBookmarked(personal, event), isTrue);
    expect(find.text('Undo'), findsNothing);
    expect(find.textContaining('was not removed'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
