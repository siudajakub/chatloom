// SPDX-License-Identifier: AGPL-3.0-or-later
// Getting back in the inbox: to the top of the list, out of a network
// filter, and Android Back. Fictional offline fixtures only.
import 'dart:async';

import 'package:chatloom/pages/chat_list/chat_list.dart';
import 'package:chatloom/personal/ui/notion_inbox_page.dart';
import 'package:chatloom/ui/notion/notion.dart';
import 'package:chatloom/ui/notion/notion_theme.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:personal_core/personal_core.dart' show InboxFilter;

import '../perf/perf_fixtures.dart';
import '../perf/perf_scenarios.dart';

const _networkChip = ValueKey('notion_inbox_network_chip');

Widget _page({
  String? network,
  List<Widget> rows = const [Text('Fictional chat')],
  VoidCallback? onScrollToTop,
  VoidCallback? onRetryLoading,
  ValueChanged<String?>? onNetworkSelected,
}) => MaterialApp(
  theme: NotionTheme.build(Brightness.dark),
  home: Scaffold(
    body: NotionInboxPage(
      rows: rows,
      pins: const [],
      onSettings: () {},
      onSearch: () {},
      onScrollToTop: onScrollToTop,
      onRetryLoading: onRetryLoading,
      onViewSelected: (_) {},
      networks: const ['telegram', 'whatsapp'],
      selectedNetwork: network,
      onNetworkSelected: onNetworkSelected ?? (_) {},
    ),
  ),
);

/// The production inbox on a phone.
Future<ChatListController> _inbox(WidgetTester tester) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final fixture = perfInbox(rooms: 60);
  await tester.pumpWidget(perfApp(fixture.client, const PerfInbox()));
  await perfInboxRows(tester);
  await perfFrames(tester, const Duration(seconds: 1));
  return tester.state<ChatListController>(find.byType(PerfInbox));
}

Future<void> _close(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  // Inbox debounce and status timers.
  await tester.pump(const Duration(seconds: 10));
}

void main() {
  setUpAll(initPerfSettings);

  testWidgets('the title and the selected chip ask for the top', (
    tester,
  ) async {
    var tops = 0;
    await tester.pumpWidget(_page(onScrollToTop: () => tops++));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Chats'));
    expect(tops, 1);
    await tester.tap(find.byKey(const ValueKey('notion_inbox_chip_inbox')));
    await tester.pumpAndSettle();
    expect(tops, 2);
    // Another view is a choice, not a way up.
    await tester.tap(find.byKey(const ValueKey('notion_inbox_chip_aside')));
    await tester.pumpAndSettle();
    expect(tops, 2);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a filtered inbox names its network and clears it', (
    tester,
  ) async {
    final chosen = <String?>[];
    await tester.pumpWidget(_page(onNetworkSelected: chosen.add));
    await tester.pumpAndSettle();
    expect(find.byKey(_networkChip), findsNothing);
    await tester.pumpWidget(
      _page(network: 'whatsapp', onNetworkSelected: chosen.add),
    );
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: find.byKey(_networkChip),
        matching: find.text('WhatsApp'),
      ),
      findsOneWidget,
    );
    await tester.tap(find.byKey(_networkChip));
    expect(chosen, [null]);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('an empty filtered inbox offers every network', (tester) async {
    final chosen = <String?>[];
    await tester.pumpWidget(_page(rows: const []));
    await tester.pumpAndSettle();
    expect(find.text('Show all networks'), findsNothing);
    await tester.pumpWidget(
      _page(rows: const [], network: 'telegram', onNetworkSelected: chosen.add),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Show all networks'));
    expect(chosen, [null]);
    // A failed load keeps its Retry.
    await tester.pumpWidget(
      _page(rows: const [], network: 'telegram', onRetryLoading: () {}),
    );
    await tester.pumpAndSettle();
    expect(find.text('Retry'), findsOneWidget);
    expect(find.text('Show all networks'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('tapping the title glides up; a new view or network starts at '
      'the top', (tester) async {
    final controller = await _inbox(tester);
    final scroll = controller.scrollController;
    scroll.jumpTo(1500);
    await tester.pump();
    await tester.tap(find.text('Chats'));
    await tester.pump();
    await perfFrames(tester, NotionMotion.long * 2);
    expect(scroll.offset, 0);

    scroll.jumpTo(600);
    await tester.pump();
    controller.setNetwork('whatsapp');
    await tester.pump();
    expect(scroll.offset, 0);

    // The same choice again keeps the reader's place.
    scroll.jumpTo(600);
    controller.setNetwork('whatsapp');
    await tester.pump();
    expect(scroll.offset, 600);

    controller.setPersonalFilter(InboxFilter.unread, 'Unread');
    await tester.pump();
    expect(scroll.offset, 0);
    await _close(tester);
  });

  testWidgets('Back clears the network, then returns to Main, then leaves', (
    tester,
  ) async {
    final platform = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        platform.add(call.method);
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    Future<void> back() async {
      unawaited(tester.binding.handlePopRoute());
      await perfFrames(tester, const Duration(seconds: 1));
    }

    bool left() => platform.contains('SystemNavigator.pop');

    final controller = await _inbox(tester);
    controller
      ..setPersonalFilter(InboxFilter.aside, 'Aside')
      ..setNetwork('whatsapp');
    await perfFrames(tester, const Duration(seconds: 1));

    await back();
    expect(controller.selectedNetwork, isNull);
    expect(controller.personalFilter, InboxFilter.aside);
    await back();
    expect(controller.personalFilter, InboxFilter.inbox);
    expect(left(), isFalse);
    await back();
    expect(left(), isTrue);
    await _close(tester);
  });
}
