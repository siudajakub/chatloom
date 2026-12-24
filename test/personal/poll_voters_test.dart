// SPDX-License-Identifier: AGPL-3.0-or-later
// Polls of the other networks: options in full, voters by name. Fictional
// offline fixtures only.
import 'package:chatloom/config/setting_keys.dart';
import 'package:chatloom/l10n/l10n.dart';
import 'package:chatloom/pages/chat/events/poll.dart';
import 'package:chatloom/ui/notion/notion_theme.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';
import 'package:matrix/src/models/timeline_chunk.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../notion/conversation_test_support.dart';

const _long =
    'Saturday evening at the lake house, if everyone can leave work early '
    'enough and somebody brings the second car';

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
  });

  Future<void> pump(
    WidgetTester tester, {
    PollKind kind = PollKind.disclosed,
    bool votable = true,
  }) async {
    final room = ConversationRoom(
      ConversationClient(),
      '!poll:example.invalid',
      network: 'signal',
    );
    final poll = Event(
      room: room,
      eventId: r'$poll',
      type: PollEventContent.startType,
      senderId: '@anna:example.invalid',
      originServerTs: DateTime.utc(2026),
      content: PollEventContent(
        mText: 'When?',
        pollStartContent: PollStartContent(
          kind: kind,
          maxSelections: 1,
          question: PollQuestion(mText: 'When?'),
          answers: [
            PollAnswer(id: 'long', mText: _long),
            PollAnswer(id: 'other', mText: 'Sunday'),
          ],
        ),
      ).toJson(),
    );
    final vote = Event(
      room: room,
      eventId: r'$vote',
      type: PollEventContent.responseType,
      senderId: '@anna:example.invalid',
      originServerTs: DateTime.utc(2026, 1, 1, 0, 1),
      content: {
        'm.relates_to': {
          'rel_type': RelationshipTypes.reference,
          'event_id': r'$poll',
        },
        PollEventContent.responseType: {
          'answers': ['long'],
        },
      },
    );
    final timeline = Timeline(
      room: room,
      chunk: TimelineChunk(events: [vote, poll]),
    );
    addTearDown(timeline.cancelSubscriptions);
    await tester.pumpWidget(
      MaterialApp(
        theme: NotionTheme.build(Brightness.dark),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: Scaffold(
          body: SingleChildScrollView(
            child: SizedBox(
              width: 320,
              child: PollWidget(
                event: poll,
                timeline: timeline,
                textColor: Colors.white,
                linkColor: Colors.white,
                votable: votable,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('a long option is readable in full', (tester) async {
    await pump(tester);
    final option = tester.renderObject<RenderParagraph>(find.text(_long));
    expect(option.didExceedMaxLines, isFalse);
    expect(option.size.height, greaterThan(40));
    expect(tester.takeException(), isNull);
  });

  testWidgets('voters are listed by name, also where voting is off', (
    tester,
  ) async {
    await pump(tester, votable: false);
    for (final tile in tester.widgetList<CheckboxListTile>(
      find.byType(CheckboxListTile),
    )) {
      expect(tile.onChanged, isNull);
    }
    await tester.tap(find.byKey(const ValueKey('poll-voters')));
    await tester.pumpAndSettle();
    expect(find.text('Votes'), findsOneWidget);
    expect(find.text('Anna'), findsOneWidget);
    expect(find.text('Sunday'), findsNWidgets(2));
  });

  testWidgets('a hidden poll never names its voters before it ends', (
    tester,
  ) async {
    await pump(tester, kind: PollKind.undisclosed);
    expect(find.byKey(const ValueKey('poll-voters')), findsNothing);
  });
}
