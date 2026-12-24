// SPDX-License-Identifier: AGPL-3.0-or-later
// Archive, Mark as read and Mark as unread in an open conversation's menu.
// Fictional offline fixtures only.
import 'package:chatloom/personal/conversation_inbox_actions.dart';
import 'package:chatloom/personal/inbox_projection.dart';
import 'package:chatloom/personal/personal_hub.dart';
import 'package:chatloom/ui/notion/notion_theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../notion/conversation_test_support.dart';

/// Private metadata in memory.
class _Private extends ConversationPersonal {
  _Private(super.client);
  bool available = true;
  bool fail = false;
  final writes = <String>[];

  @override
  bool get ready => available;

  @override
  Future<void> put(String key, Map<String, dynamic> value) async {
    if (fail) throw StateError('Offline fixture');
    writes.add(key);
    values[key] = value;
  }
}

class _Room extends ConversationRoom {
  _Room(super.client, super.id);
  int unread = 0;
  @override
  int get notificationCount => unread;
}

Set<Key?> _keys(ConversationInboxState? inbox, {bool merged = false}) => {
  for (final entry in conversationQuickActions(inbox: inbox, merged: merged))
    entry.key,
};

const _read = ValueKey('menu-read');
const _unread = ValueKey('menu-unread');
const _archive = ValueKey('menu-archive');
const _unarchive = ValueKey('menu-unarchive');

void main() {
  late ConversationClient client;
  late _Room room;
  late _Private personal;

  setUp(() {
    client = ConversationClient();
    room = _Room(client, '!inbox-actions:example.invalid');
    personal = _Private(client);
  });
  tearDown(() => personal.dispose());

  test('Mark as read is offered only while something is unread', () {
    for (final merged in [false, true]) {
      final unread = _keys((
        unread: true,
        archived: false,
        canChange: true,
      ), merged: merged);
      expect(unread, containsAll([_read, _archive]));
      expect(unread, isNot(contains(_unread)));
      final read = _keys((
        unread: false,
        archived: true,
        canChange: true,
      ), merged: merged);
      expect(read, containsAll([_unread, _unarchive]));
      expect(read, isNot(contains(_read)));
      expect(read, isNot(contains(_archive)));
    }
    // Not a joined chat: none of them.
    final none = _keys(null);
    for (final key in [_read, _unread, _archive, _unarchive]) {
      expect(none, isNot(contains(key)));
    }
  });

  test('the state follows the inbox row and private sync', () {
    final entity = InboxProjection(personal).entityFor(room);
    var state = conversationInboxState(personal, entity, [room]);
    expect(state, (unread: false, archived: false, canChange: true));
    room.unread = 2;
    personal.values['org:$entity'] = {'archived': true};
    personal.available = false;
    state = conversationInboxState(personal, entity, [room]);
    expect(state, (unread: true, archived: true, canChange: false));
  });

  testWidgets('Archive keeps the chat open and Undo brings it back', (
    tester,
  ) async {
    final entity = InboxProjection(personal).entityFor(room);
    await tester.pumpWidget(
      MaterialApp(
        theme: NotionTheme.build(Brightness.dark),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => runConversationArchive(
                context,
                personal,
                entity,
                archive: true,
                sources: [room],
              ),
              child: const Text('Open fictional chat'),
            ),
          ),
        ),
      ),
    );
    bool archived() =>
        InboxProjection(personal).metadataForEntity(entity).archived;

    await tester.tap(find.text('Open fictional chat'));
    await tester.pumpAndSettle();
    expect(archived(), isTrue);
    expect(find.text('Chat archived'), findsOneWidget);
    expect(find.text('Open fictional chat'), findsOneWidget);
    await tester.tap(find.text('Undo'));
    await tester.pumpAndSettle();
    expect(archived(), isFalse);
    expect(personal.writes, ['org:$entity', 'org:$entity']);

    personal.fail = true;
    await tester.tap(find.text('Open fictional chat'));
    await tester.pumpAndSettle();
    expect(archived(), isFalse);
    expect(find.text('Chat archived'), findsNothing);
    expect(find.textContaining('Couldn’t archive the chat'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final pushed in [false, true]) {
    testWidgets(
      'Mark as unread closes the chat first (pushed over a page: $pushed)',
      (tester) async {
        final marks = <bool>[];
        // Whether the chat was still the visible page when it was marked.
        var chatOpen = true;
        Widget chat() => Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => leaveAndMarkUnread(context, () async {
                chatOpen = ModalRoute.of(context)?.isCurrent ?? false;
                marks.add(true);
              }),
              child: const Text('Mark'),
            ),
          ),
        );
        final router = GoRouter(
          initialLocation: '/rooms/fixture',
          routes: [
            GoRoute(
              path: '/rooms',
              builder: (_, _) => const Scaffold(body: Text('Inbox')),
              routes: [
                GoRoute(
                  path: 'fixture',
                  builder: (_, _) => pushed
                      ? Scaffold(
                          body: Builder(
                            builder: (context) => TextButton(
                              onPressed: () => Navigator.of(context).push(
                                MaterialPageRoute<void>(builder: (_) => chat()),
                              ),
                              child: const Text('Results'),
                            ),
                          ),
                        )
                      : chat(),
                ),
              ],
            ),
          ],
        );
        addTearDown(router.dispose);
        await tester.pumpWidget(
          MaterialApp.router(
            theme: NotionTheme.build(Brightness.dark),
            routerConfig: router,
          ),
        );
        await tester.pumpAndSettle();
        if (pushed) {
          await tester.tap(find.text('Results'));
          await tester.pumpAndSettle();
        }
        await tester.tap(find.text('Mark'));
        await tester.pumpAndSettle();
        expect(marks, [true]);
        if (pushed) expect(chatOpen, isFalse);
        expect(find.text('Inbox'), findsOneWidget);
        expect(find.text('Mark'), findsNothing);
        expect(find.text('Results'), findsNothing);
      },
    );
  }

  testWidgets('a failed Mark as unread is explained on the inbox', (
    tester,
  ) async {
    final router = GoRouter(
      initialLocation: '/rooms/fixture',
      routes: [
        GoRoute(
          path: '/rooms',
          builder: (_, _) => const Scaffold(body: Text('Inbox')),
          routes: [
            GoRoute(
              path: 'fixture',
              builder: (_, _) => Scaffold(
                body: Builder(
                  builder: (context) => TextButton(
                    onPressed: () => leaveAndMarkUnread(
                      context,
                      () async => throw StateError('Offline fixture'),
                    ),
                    child: const Text('Mark'),
                  ),
                ),
              ),
            ),
          ],
        ),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(
      MaterialApp.router(
        theme: NotionTheme.build(Brightness.dark),
        routerConfig: router,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Mark'));
    await tester.pumpAndSettle();
    expect(find.text('Inbox'), findsOneWidget);
    expect(find.textContaining('Couldn’t mark the chat'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
