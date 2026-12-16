// SPDX-License-Identifier: AGPL-3.0-or-later
// Golden references for the composer's two strips on a Pixel 8 sized phone
// (412 dp wide, 24 dp gesture navigation inset): the recording choices
// (Dictate, Round, Voice) and the attach-media strip. The composer sits in
// the glass bar exactly as in ChatView (12 dp margin, bottom safe area).
// Run and update through scripts/verify-notion-ui.py so fonts match.
import 'package:chatloom/pages/chat/compact_composer.dart';
import 'package:chatloom/pages/chat/voice_record_button.dart';
import 'package:chatloom/personal/round_video/round_record_button.dart';
import 'package:chatloom/ui/notion/notion.dart';
import 'package:chatloom/ui/notion/notion_theme.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _boundary = Key('golden');
const _gestureInset = 24.0;

class _Page extends StatefulWidget {
  const _Page();

  @override
  State<_Page> createState() => _PageState();
}

class _PageState extends State<_Page> {
  final _editor = TextEditingController();
  final _hold = VoiceRecordHold();

  @override
  void dispose() {
    _editor.dispose();
    _hold.dispose();
    super.dispose();
  }

  ComposerAction _action(IconData icon, String label) =>
      ComposerAction(icon: icon, label: label, onPressed: () {});

  @override
  Widget build(BuildContext context) => Scaffold(
    body: SafeArea(
      top: false,
      child: Stack(
        children: [
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: NotionGlassBar(
              alignment: Alignment.center,
              child: Container(
                margin: const EdgeInsets.all(NotionSpace.sm),
                child: CompactComposer(
                  input: TextField(
                    controller: _editor,
                    decoration: const InputDecoration(
                      hintText: 'Message…',
                      border: InputBorder.none,
                      filled: false,
                    ),
                  ),
                  source: ConversationSourceChip(
                    network: 'telegram',
                    onPressed: () {},
                  ),
                  attachmentRows: [
                    [
                      _action(Icons.photo_library_outlined, 'Photo or video'),
                      _action(Icons.attachment_outlined, 'Send file'),
                      _action(Icons.camera_alt_outlined, 'Take a photo'),
                      _action(Icons.videocam_outlined, 'Record a video'),
                    ],
                    [
                      _action(Icons.gps_fixed_outlined, 'Share location'),
                      _action(Icons.poll_outlined, 'Start poll'),
                    ],
                  ],
                  fieldAction: ComposerAction(
                    icon: Icons.sentiment_satisfied_alt_outlined,
                    label: 'Emoji picker',
                    onPressed: () {},
                  ),
                  useCompactActionToolbar: true,
                  primaryIsRecord: true,
                  secondaryAction: RoundRecordButton(onRecord: (_) async {}),
                  tertiaryAction: NotionIconButton(
                    icon: Icons.edit_note_outlined,
                    label: 'Dictate a message',
                    onPressed: () {},
                  ),
                  primaryAction: VoiceRecordButton(
                    key: const ValueKey('mic'),
                    hold: _hold,
                    onStart: () async => true,
                    onSend: () async {},
                    onCancel: () {},
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    ),
  );
}

Future<void> _golden(
  WidgetTester tester,
  String name, {
  required String open,
  Brightness brightness = Brightness.dark,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(412, 420);
  tester.view.padding = const FakeViewPadding(bottom: _gestureInset);
  addTearDown(tester.view.reset);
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
  await tester.pumpAndSettle();
  await tester.tap(find.byTooltip(open));
  await tester.pumpAndSettle();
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

  testWidgets(
    'recording choices',
    (tester) => _golden(
      tester,
      'composer-record-menu-dark',
      open: 'Show recording options',
    ),
  );
  testWidgets(
    'attach-media strip',
    (tester) => _golden(
      tester,
      'composer-attach-menu-dark',
      open: 'Attach media or a file',
    ),
  );
  testWidgets(
    'attach-media strip light',
    (tester) => _golden(
      tester,
      'composer-attach-menu-light',
      open: 'Attach media or a file',
      brightness: Brightness.light,
    ),
  );
}
