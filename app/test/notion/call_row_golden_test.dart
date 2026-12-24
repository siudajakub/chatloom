// SPDX-License-Identifier: AGPL-3.0-or-later
// Golden references for call entries in a conversation: missed, declined,
// answered with a duration, unanswered outgoing, an in-progress call and a
// merged chat's source label, between two fictional message bubbles.
// Run and update through scripts/verify-notion-ui.py so fonts match.
import 'package:chatloom/pages/chat/conversation_bubble.dart';
import 'package:chatloom/personal/bridge_notices.dart';
import 'package:chatloom/personal/ui/call_history_card.dart';
import 'package:chatloom/ui/notion/notion.dart';
import 'package:chatloom/ui/notion/notion_theme.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _boundary = Key('golden');

BridgeCallNotice _call(
  BridgeCallKind kind,
  BridgeCallOutcome outcome, {
  BridgeCallDirection? direction,
  Duration? duration,
  String text = 'Call',
}) => BridgeCallNotice(
  text,
  network: 'WhatsApp',
  kind: kind,
  outcome: outcome,
  direction: direction,
  duration: duration,
);

class _Page extends StatelessWidget {
  const _Page();

  @override
  Widget build(BuildContext context) {
    final muted = context.notion.typography.captionMuted;
    Widget bubble(String text, {required bool outgoing}) => ConversationBubble(
      outgoing: outgoing,
      body: Padding(
        padding: NotionBubble.padding,
        child: Text(text, style: NotionType.body),
      ),
      footer: Text('10:30', style: muted),
    );
    return Scaffold(
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.symmetric(
            horizontal: NotionSpace.sm,
            vertical: NotionSpace.md,
          ),
          children: [
            bubble('Are you free now?', outgoing: false),
            CallHistoryCard(
              call: _call(
                BridgeCallKind.voice,
                BridgeCallOutcome.missed,
                direction: BridgeCallDirection.incoming,
              ),
              time: '10:31',
            ),
            CallHistoryCard(
              call: _call(
                BridgeCallKind.voice,
                BridgeCallOutcome.missed,
                direction: BridgeCallDirection.outgoing,
              ),
              time: '10:33',
            ),
            CallHistoryCard(
              call: _call(
                BridgeCallKind.video,
                BridgeCallOutcome.answered,
                direction: BridgeCallDirection.incoming,
                duration: const Duration(minutes: 3, seconds: 7),
              ),
              time: '10:35',
            ),
            CallHistoryCard(
              call: _call(
                BridgeCallKind.voice,
                BridgeCallOutcome.ended,
                direction: BridgeCallDirection.outgoing,
                duration: const Duration(seconds: 47),
              ),
              time: '10:41',
              source: 'WhatsApp',
            ),
            CallHistoryCard(
              call: _call(
                BridgeCallKind.video,
                BridgeCallOutcome.rejected,
                direction: BridgeCallDirection.incoming,
              ),
              time: '11:02',
            ),
            CallHistoryCard(
              call: _call(
                BridgeCallKind.video,
                BridgeCallOutcome.ended,
                duration: const Duration(hours: 1, minutes: 2, seconds: 3),
              ),
              time: '12:15',
            ),
            CallHistoryCard(
              call: _call(BridgeCallKind.unknown, BridgeCallOutcome.started),
              time: '12:40',
            ),
            bubble('Sorry, call you later', outgoing: true),
          ],
        ),
      ),
    );
  }
}

Future<void> _golden(
  WidgetTester tester,
  String name, {
  Brightness brightness = Brightness.dark,
  double width = 390,
  double scale = 1,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = Size(width, 760);
  tester.platformDispatcher.textScaleFactorTestValue = scale;
  addTearDown(tester.view.reset);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  await tester.pumpWidget(
    RepaintBoundary(
      key: _boundary,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        locale: const Locale('en'),
        theme: NotionTheme.build(brightness),
        home: const _Page(),
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  expect(tester.takeException(), isNull, reason: name);
  await expectLater(
    find.byKey(_boundary),
    matchesGoldenFile('goldens/primitives/$name.png'),
  );
}

void main() {
  setUpAll(() async {
    final loader = FontLoader('Roboto');
    for (final name in ['Regular', 'Medium', 'Bold']) {
      loader.addFont(rootBundle.load('assets/notion/fonts/Roboto-$name.ttf'));
    }
    await loader.load();
    final icons = FontLoader('MaterialIcons');
    icons.addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'));
    await icons.load();
  });

  testWidgets('call entries', (tester) => _golden(tester, 'call-row-dark'));
  testWidgets(
    'call entries light',
    (tester) => _golden(tester, 'call-row-light', brightness: Brightness.light),
  );
  testWidgets(
    'call entries at 320 dp and 200 % text',
    (tester) => _golden(tester, 'call-row-320-200', width: 320, scale: 2),
  );
}
