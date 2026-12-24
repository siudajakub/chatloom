// SPDX-License-Identifier: AGPL-3.0-or-later
// Golden references for Instagram story replies: the caption and 9:16 story
// thumbnail above the reply bubble (incoming with a photo stand-in, an
// expired story, an own reply). The story picture is a flat stand-in.
// Run and update through scripts/verify-notion-ui.py so fonts match.
import 'package:chatloom/pages/chat/conversation_bubble.dart';
import 'package:chatloom/ui/notion/notion.dart';
import 'package:chatloom/ui/notion/notion_theme.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _boundary = Key('golden');
void _noop() {}

Future<void> _golden(
  WidgetTester tester,
  String name, {
  Brightness brightness = Brightness.dark,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(390, 900);
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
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

class _Page extends StatelessWidget {
  const _Page();

  @override
  Widget build(BuildContext context) {
    final colors = context.notion.colors;
    final muted = context.notion.typography.captionMuted;
    Widget picture() => DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [colors.cover, colors.selected],
        ),
      ),
      child: Icon(
        Icons.landscape_outlined,
        size: NotionSize.iconLg,
        color: colors.textTertiary,
      ),
    );
    Widget reply({
      required bool outgoing,
      required String caption,
      required String text,
      Widget? image,
    }) => ConversationBubble(
      outgoing: outgoing,
      quote: NotionStoryReplyPreview(
        caption: caption,
        captionColor: colors.textSecondary,
        outgoing: outgoing,
        image: image,
        onTap: _noop,
      ),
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
            reply(
              outgoing: false,
              caption: 'Replied to your story',
              text: 'Looks great! Where was this taken?',
              image: picture(),
            ),
            const SizedBox(height: NotionSpace.md),
            reply(
              outgoing: false,
              caption: 'Replied to your story',
              text: 'Wish I was there',
            ),
            const SizedBox(height: NotionSpace.md),
            reply(
              outgoing: true,
              caption: 'You replied to their story',
              text: 'Thanks!',
              image: picture(),
            ),
          ],
        ),
      ),
    );
  }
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

  testWidgets('story replies', (tester) => _golden(tester, 'story-reply-dark'));
  testWidgets(
    'story replies light',
    (tester) =>
        _golden(tester, 'story-reply-light', brightness: Brightness.light),
  );
}
