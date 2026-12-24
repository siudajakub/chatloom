// SPDX-License-Identifier: AGPL-3.0-or-later
// Offline: avatars of the first inbox screen come from a private temp folder
// into memory before the rows are built. The transport must stay silent.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:chatloom/personal/media/avatar_cache.dart';
import 'package:chatloom/personal/privacy.dart';
import 'package:chatloom/personal/stickers/sticker_media_cache.dart';
import 'package:chatloom/ui/notion/notion.dart';
import 'package:chatloom/ui/notion/notion_theme.dart';
import 'package:chatloom/widgets/avatar.dart';
import 'package:chatloom/widgets/mxc_image.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';

final _pixel = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEElEQVR4nGP4z8DwHwohFABFzAf5Zsv/OQAAAABJRU5ErkJggg==',
);

class _NoDatabase implements DatabaseApi {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('No database access');
}

/// A disk that answers only when told to.
class _GatedCache implements StickerMediaCache {
  final gate = Completer<Uint8List?>();
  int reads = 0;

  @override
  Future<Uint8List?> read(String key) {
    reads++;
    return gate.future;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Only reads are expected');
}

const _account = '@fixture:example.invalid';
final _uri = Uri.parse('mxc://example.invalid/avatar');

void main() {
  late Client client;
  var requests = 0;

  setUp(() {
    requests = 0;
    MxcImage.trimMemory();
    client = Client(
      'avatar warm fixture',
      database: _NoDatabase(),
      httpClient: MockClient((_) async {
        requests++;
        return http.Response('{}', 404);
      }),
    )..setUserId(_account);
  });

  tearDown(() {
    PersonalPrivacy.surfaceUnlocked = true;
    AvatarCache.debugResetShared();
    MxcImage.trimMemory();
  });

  Future<void>? warm(
    WidgetTester tester, {
    Duration limit = Avatar.firstScreenLimit,
  }) => Avatar.warm(
    client,
    [_uri],
    size: NotionSize.avatarLg,
    devicePixelRatio: tester.view.devicePixelRatio,
    limit: limit,
  );

  testWidgets('a warmed avatar is on the first frame, without initials', (
    tester,
  ) async {
    late Directory temp;
    await tester.runAsync(() async {
      temp = await Directory.systemTemp.createTemp('avatar-warm');
      final cache = await StickerMediaCache.open(
        Directory('${await temp.resolveSymbolicLinks()}/cache'),
        key: List.filled(32, 1),
      );
      final bucket = AvatarCache.bucketFor(
        NotionSize.avatarLg * tester.view.devicePixelRatio,
      );
      await cache.write(
        StickerMediaCache.keyFor(_account, _uri, 'avatar:$bucket'),
        _pixel,
      );
      AvatarCache.debugSetShared(cache);
      await warm(tester, limit: const Duration(seconds: 20));
    });

    await tester.pumpWidget(
      MaterialApp(
        theme: NotionTheme.build(Brightness.dark),
        home: Center(
          child: Avatar(
            client: client,
            mxContent: _uri,
            name: 'Fictional Person',
            size: NotionSize.avatarLg,
          ),
        ),
      ),
    );
    // No further pump: this is the first frame.
    expect(find.byType(NotionInitialAvatar), findsNothing);
    expect(tester.widget<RawImage>(find.byType(RawImage)).image, isNotNull);
    expect(requests, 0);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() => temp.delete(recursive: true));
  });

  testWidgets('a slow disk holds the first rows for a moment only', (
    tester,
  ) async {
    final cache = _GatedCache();
    AvatarCache.debugSetShared(cache);
    var done = false;
    unawaited(warm(tester)!.then((_) => done = true));
    await tester.pump(const Duration(milliseconds: 99));
    expect(done, isFalse);
    await tester.pump(const Duration(milliseconds: 1));
    expect(done, isTrue);
    // Late bytes are left to the rows, which load for themselves by now.
    cache.gate.complete(_pixel);
    await tester.pump();
    expect(MxcImage.debugRetainedEntries, 0);
  });

  for (final change in ['account', 'lock', 'clear']) {
    testWidgets('nothing reaches memory after a change of $change', (
      tester,
    ) async {
      final cache = _GatedCache();
      AvatarCache.debugSetShared(cache);
      var done = false;
      unawaited(warm(tester)!.then((_) => done = true));
      expect(cache.reads, 1);
      switch (change) {
        case 'account':
          client.setUserId('@other:example.invalid');
        case 'lock':
          PersonalPrivacy.surfaceUnlocked = false;
        case 'clear':
          AvatarCache.cancelPending();
      }
      cache.gate.complete(_pixel);
      await tester.pump();
      expect(done, isTrue);
      expect(MxcImage.debugRetainedEntries, 0);
    });
  }

  testWidgets('there is nothing to wait for without a cache or when locked', (
    tester,
  ) async {
    expect(warm(tester), isNull, reason: 'the cache is not open yet');
    final cache = _GatedCache();
    AvatarCache.debugSetShared(cache);
    PersonalPrivacy.surfaceUnlocked = false;
    expect(warm(tester), isNull);
    PersonalPrivacy.surfaceUnlocked = true;
    expect(
      Avatar.warm(client, const [], size: 56, devicePixelRatio: 2),
      isNull,
    );
    expect(cache.reads, 0);
  });
}
