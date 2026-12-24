// SPDX-License-Identifier: AGPL-3.0-or-later
// Draws the reply suggestion and outage surfaces. With NOTION_CAPTURE_DIR set
// each is also saved as a picture to look at (wear-os.yml). Fixtures only.
import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:chatloom/config/setting_keys.dart';
import 'package:chatloom/pages/chat/compact_composer.dart';
import 'package:chatloom/pages/chat/conversation_source.dart';
import 'package:chatloom/pages/chat/reply_suggestions.dart';
import 'package:chatloom/pages/chat_list/inbox_health_status.dart';
import 'package:chatloom/personal/inbox_health.dart';
import 'package:chatloom/personal/outage/outage_help.dart';
import 'package:chatloom/personal/personal_client.dart';
import 'package:chatloom/personal/privacy.dart';
import 'package:chatloom/personal/suggestions/suggestion_service.dart';
import 'package:chatloom/personal/suggestions/suggestion_settings_page.dart';
import 'package:chatloom/personal/ui/inbox_health_notice.dart';
import 'package:chatloom/personal/worker_readiness.dart';
import 'package:chatloom/ui/notion/notion.dart';
import 'package:chatloom/ui/notion/notion_theme.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';
import 'package:personal_core/personal_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../wear/watch_test_support.dart';
import 'suggestion_test_support.dart';

const _capture = Key('capture');

Future<void> _show(
  WidgetTester tester,
  Widget home, {
  Size size = const Size(412, 420),
  double scale = 1,
}) async {
  tester.view
    ..devicePixelRatio = 1
    ..physicalSize = size;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    RepaintBoundary(
      key: _capture,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: NotionTheme.build(Brightness.dark),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: home,
      ),
    ),
  );
}

Future<void> _save(WidgetTester tester, String name) async {
  expect(tester.takeException(), isNull, reason: name);
  final directory = Platform.environment['NOTION_CAPTURE_DIR'];
  if (directory == null) return;
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(_capture),
  );
  await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 2);
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    final file = File('$directory/$name.png');
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes!.buffer.asUint8List());
    image.dispose();
  });
}

class _Host implements ConversationComposerHost {
  _Host(this.room);
  @override
  final WatchRoom room;
  @override
  final FocusNode inputFocus = FocusNode();
  @override
  final TextEditingController sendController = TextEditingController();
  @override
  final bool composerEnabled = true;
  @override
  final Event? replyEvent = null;
  @override
  final Event? editEvent = null;
  @override
  final String? activeThreadId = null;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  setUpAll(() async {
    final loader = FontLoader('Roboto');
    for (final name in ['Regular', 'Medium', 'Bold']) {
      loader.addFont(rootBundle.load('assets/notion/fonts/Roboto-$name.ttf'));
    }
    await loader.load();
    final icons = FontLoader('MaterialIcons')
      ..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'));
    await icons.load();
  });
  setUp(() async {
    PersonalPrivacy.surfaceUnlocked = true;
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
  });

  ComposerAction action(IconData icon, String label) =>
      ComposerAction(icon: icon, label: label, onPressed: () {});

  Widget composer(_Host host, ReplySuggestionController controller) => Scaffold(
    body: Align(
      alignment: Alignment.bottomCenter,
      child: NotionGlassBar(
        alignment: Alignment.center,
        child: Padding(
          padding: const EdgeInsets.all(NotionSpace.sm),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ReplySuggestionStrip(controller: controller),
              CompactComposer(
                input: TextField(
                  controller: host.sendController,
                  focusNode: host.inputFocus,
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
                    action(Icons.photo_library_outlined, 'Photo or video'),
                    action(Icons.attachment_outlined, 'Send file'),
                    action(Icons.camera_alt_outlined, 'Take a photo'),
                    action(Icons.videocam_outlined, 'Record a video'),
                  ],
                  [
                    action(Icons.gps_fixed_outlined, 'Share location'),
                    action(Icons.poll_outlined, 'Start poll'),
                    action(Icons.auto_awesome_outlined, 'Suggest replies'),
                    action(
                      Icons.notifications_off_outlined,
                      'Record a round video silently',
                    ),
                  ],
                ],
                fieldAction: action(
                  Icons.sentiment_satisfied_alt_outlined,
                  'Emoji picker',
                ),
                useCompactActionToolbar: true,
                primaryAction: NotionIconButton(
                  icon: Icons.mic_none,
                  label: 'Record',
                  onPressed: () {},
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );

  testWidgets('reply suggestions above the composer', (tester) async {
    final client = WatchClient(name: 'offline capture fixture');
    final personal = SuggestionPersonal(client, MemoryStore());
    PersonalClient.debugUse(client, personal);
    addTearDown(personal.dispose);
    final service = FakeSuggestions(client);
    SuggestionService.debugUse(client, service);
    final host = _Host(WatchRoom(client, '!chat:example.invalid'));
    final controller = ReplySuggestionController(host);
    addTearDown(controller.dispose);

    await _show(tester, composer(host, controller));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Attach media or a file'));
    await tester.pumpAndSettle();
    await _save(tester, 'suggest-menu');
    await tester.tap(find.byTooltip('Hide attachments'));
    await tester.pumpAndSettle();

    service.gate = Completer<void>();
    controller.start();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    await _save(tester, 'suggest-loading');
    service.texts = const [
      'Sure, see you at six!',
      'I can’t make it today, maybe tomorrow?',
      'Let me check with the others first and I will get back to you before '
          'the evening, is that all right?',
    ];
    service.gate!.complete();
    service.gate = null;
    await tester.pumpAndSettle();
    await _save(tester, 'suggest-ready');
    await _show(
      tester,
      composer(host, controller),
      size: const Size(360, 640),
      scale: 2,
    );
    await tester.pumpAndSettle();
    await _save(tester, 'suggest-ready-large-text');
    controller.close();
    await tester.pumpAndSettle();
    service.failure = const SuggestionException(SuggestionErrors.unavailable);
    await _show(tester, composer(host, controller));
    controller.start();
    await tester.pumpAndSettle();
    await _save(tester, 'suggest-failed');
    controller.close();
    await tester.pumpAndSettle();
  });

  testWidgets('reply suggestion settings', (tester) async {
    final client = SuggestionClient();
    final personal = SuggestionPersonal(client, MemoryStore());
    PersonalClient.debugUse(client, personal);
    addTearDown(personal.dispose);
    personal.workerReadiness = heartbeat();
    WatchRoom(client, '!anna:example.invalid', network: 'facebookgo');
    WatchRoom(client, '!ben:example.invalid', network: 'whatsapp');
    await _show(
      tester,
      SuggestionSettingsPage(personal: personal),
      size: const Size(412, 1100),
    );
    await tester.pumpAndSettle();
    await _save(tester, 'suggest-settings');
  });

  testWidgets('outages in the inbox and in Private sync', (tester) async {
    final client = SuggestionClient();
    final personal = SuggestionPersonal(client, MemoryStore());
    PersonalClient.debugUse(client, personal);
    addTearDown(personal.dispose);
    const codes = [
      'bridge_server_signed_out',
      'network_signed_out:whatsapp',
      'ai_credit_empty',
    ];
    personal.workerReadiness = WorkerReadiness(
      receivedAt: DateTime.now(),
      healthy: true,
      verified: true,
      issues: codes,
    );
    final items = [
      for (final code in codes)
        InboxHealthStatus.itemForIssue(reportedIssue(code)!),
    ];
    await _show(
      tester,
      Scaffold(
        body: ListView(
          padding: const EdgeInsets.all(NotionSpace.sm),
          children: [
            InboxHealthNotice(
              items: items,
              onFix: (_) {},
              onDismiss: () {},
              onDetails: () {},
            ),
            const SizedBox(height: NotionSpace.lg),
            InboxHealthDetails(items: items, onFix: (_) {}),
            const SizedBox(height: NotionSpace.lg),
            OutageHelp(personal: personal),
          ],
        ),
      ),
      size: const Size(412, 1100),
    );
    await tester.pumpAndSettle();
    await _save(tester, 'outages');
  });
}
