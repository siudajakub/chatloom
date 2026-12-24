// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:chatloom/utils/url_launcher.dart';
import 'package:chatloom/widgets/chatloom_app.dart';
import 'package:chatloom/widgets/lottie_sticker_data.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

/// What strangers, web pages and other apps can hand to the app.
void main() {
  test('only the app\'s own chat links lead anywhere from outside', () {
    for (final link in [
      'matrix://x/rooms/!room:example.org?body=hello',
      'https://matrix.to/rooms/!room:example.org?body=hello',
      'pl.personal.chat://other/rooms/!room:example.org?body=hello',
      'matrix://x/backup?reset=true',
      '//x/rooms/!room:example.org',
      'content://media/1',
      'sharemedia-im.fluffychat.app://x',
    ]) {
      expect(ChatLoomApp.externalRedirect(Uri.parse(link)), '/', reason: link);
    }
    expect(
      ChatLoomApp.externalRedirect(Uri.parse('pl.personal.chat://chat/@a:b.c')),
      '/rooms/newprivatechat#pl.personal.chat://chat/@a:b.c',
    );
    for (final route in [
      '/',
      '/rooms/!room:example.org?event=\$1',
      '/rooms/settings/chat',
    ]) {
      expect(ChatLoomApp.externalRedirect(Uri.parse(route)), isNull);
    }
  });

  testWidgets('a link from outside never reaches a chat route', (tester) async {
    final opened = <Uri>[];
    final router = GoRouter(
      redirect: (_, state) => ChatLoomApp.externalRedirect(state.uri),
      routes: [
        GoRoute(path: '/', builder: (_, _) => const SizedBox()),
        GoRoute(
          path: '/rooms/:roomid',
          builder: (_, state) {
            opened.add(state.uri);
            return const SizedBox();
          },
        ),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(MaterialApp.router(routerConfig: router));
    Future<void> system(String link) async {
      await tester.binding.handlePushRoute(link);
      await router.routeInformationProvider.didPushRouteInformation(
        RouteInformation(uri: Uri.parse(link)),
      );
      await tester.pumpAndSettle();
    }

    await system('matrix://x/rooms/!room:example.org?body=hello');
    expect(opened, isEmpty);
    router.go('/rooms/!room:example.org');
    await tester.pumpAndSettle();
    expect(opened, hasLength(1));
  });

  test('chat routes take no text from the address', () {
    final routes = File('lib/config/routes.dart').readAsStringSync();
    expect(routes, isNot(contains("queryParameters['body']")));
  });

  test('a sticker cannot unpack to more than its limit', () {
    Uint8List packed(int zeros) => Uint8List.fromList(
      gzip.encode([...utf8.encode('{"layers":[]'), ...Uint8List(zeros)]),
    );
    expect(LottieStickerData.jsonBytes(packed(1000)), hasLength(1012));
    final bomb = packed(64 * 1024 * 1024);
    expect(bomb.length, lessThan(100 * 1024));
    expect(LottieStickerData.jsonBytes(bomb), isNull);
    expect(
      LottieStickerData.jsonBytes(Uint8List.fromList([0x1f, 0x8b, 8, 0, 1])),
      isNull,
    );
  });

  test('links open web, mail, phone and map apps only', () {
    for (final scheme in ['file', 'smb', 'intent', 'javascript', 'ssh', '']) {
      expect(UrlLauncher.openableSchemes, isNot(contains(scheme)));
    }
  });
}
