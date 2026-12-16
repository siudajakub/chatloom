// SPDX-License-Identifier: AGPL-3.0-or-later
// Offline: synthetic events and an in-memory media store; no network.
import 'dart:typed_data';

import 'package:chatloom/personal/media/shared_media_alias.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

class _Database implements DatabaseApi {
  final files = <Uri, Uint8List>{};

  @override
  Future<Uint8List?> getFile(Uri key) async => files[key];

  @override
  Future<void> storeFile(Uri key, Uint8List bytes, int time) async =>
      files[key] = bytes;

  @override
  Future<bool> deleteFile(Uri key) async => files.remove(key) != null;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected database access');
}

const _story =
    'https://www.instagram.com/stories/fixture.user/3100000000000000001/';

Room _room(Client client, String id, {String? network = 'instagram'}) {
  final room = Room(id: id, client: client, membership: Membership.join);
  if (network != null) {
    room.setState(
      Event(
        room: room,
        type: 'm.bridge',
        stateKey: 'fixture',
        eventId: '\$bridge-$id',
        senderId: '@bot:example.invalid',
        originServerTs: DateTime.utc(2026),
        content: {
          'protocol': {'id': network},
        },
      ),
    );
  }
  return room;
}

Event _video(
  Room room,
  String eventId, {
  String mxc = 'mxc://example.invalid/first',
  String? external = _story,
  bool encrypted = true,
  String msgtype = MessageTypes.Video,
  Map<String, Object?> info = const {'mimetype': 'video/mp4', 'size': 1000},
}) => Event(
  room: room,
  eventId: eventId,
  type: EventTypes.Message,
  senderId: '@ghost:example.invalid',
  originServerTs: DateTime.utc(2026),
  content: {
    'msgtype': msgtype,
    'body': 'story.mp4',
    'info': info,
    'external_url': ?external,
    if (encrypted)
      'file': {
        'url': mxc,
        'v': 'v2',
        'iv': 'iv-$eventId',
        'key': {
          'k': 'key-$eventId',
          'kty': 'oct',
          'alg': 'A256CTR',
          'ext': true,
          'key_ops': ['encrypt', 'decrypt'],
        },
        'hashes': {'sha256': 'hash-$eventId'},
      }
    else
      'url': mxc,
  },
);

void main() {
  group('source of a share link', () {
    test('a story is its media id, whoever posted the link', () {
      expect(SharedMediaAlias.sourceOfUrl(_story), 'story|3100000000000000001');
      expect(
        SharedMediaAlias.sourceOfUrl(
          'https://instagram.com/stories/other.name/3100000000000000001?reel_id=9&utm=x',
        ),
        'story|3100000000000000001',
      );
    });

    test('reel, post and IGTV links of one shortcode are one source', () {
      final sources = {
        for (final url in [
          'https://www.instagram.com/reel/AbC_d-1/',
          'https://www.instagram.com/reels/AbC_d-1',
          'https://www.instagram.com/p/AbC_d-1/?igsh=xyz',
          'https://m.instagram.com/fixture.user/reel/AbC_d-1/',
          'https://www.instagram.com/tv/AbC_d-1/',
        ])
          SharedMediaAlias.sourceOfUrl(url),
      };
      expect(sources, {'post|AbC_d-1'});
    });

    test('carousel items stay apart', () {
      expect(
        SharedMediaAlias.sourceOfUrl(
          'https://www.instagram.com/p/AbC/?carousel_share_child_media_id=12_34',
        ),
        'post|AbC|12_34',
      );
      expect(
        SharedMediaAlias.sourceOfUrl(
          'https://www.instagram.com/p/AbC/?img_index=2',
        ),
        'post|AbC|2',
      );
    });

    test('Facebook videos by id', () {
      expect(
        SharedMediaAlias.sourceOfUrl('https://www.facebook.com/reel/123456'),
        'fb-video|123456',
      );
      expect(
        SharedMediaAlias.sourceOfUrl('https://www.facebook.com/watch/?v=42'),
        'fb-video|42',
      );
      expect(
        SharedMediaAlias.sourceOfUrl(
          'https://www.facebook.com/somepage/videos/77/',
        ),
        'fb-video|77',
      );
    });

    test('links without a stable media id have no source', () {
      for (final url in [
        'https://www.instagram.com/fixture.user/',
        'https://www.instagram.com/stories/fixture.user/',
        'https://www.instagram.com/stories/fixture.user/notanid/',
        'https://instagram.com.evil.invalid/reel/AbC/',
        'https://user@www.instagram.com/reel/AbC/',
        'ftp://www.instagram.com/reel/AbC/',
        'https://t.me/channel/5',
        'https://www.facebook.com/fixture.page',
        'not a url',
      ]) {
        expect(SharedMediaAlias.sourceOfUrl(url), isNull, reason: url);
      }
    });
  });

  group('source of an event', () {
    final client = Client('shared media alias fixture', database: _Database());

    test('encrypted video shares in Meta portals have one', () {
      final instagram = _room(client, '!ig:example.invalid');
      final messenger = _room(
        client,
        '!fb:example.invalid',
        network: 'facebook',
      );
      expect(
        SharedMediaAlias.sourceOf(_video(instagram, r'$a')),
        'instagram|story|3100000000000000001',
      );
      expect(
        SharedMediaAlias.sourceOf(_video(messenger, r'$b')),
        'messenger|story|3100000000000000001',
        reason: 'the network is part of the source',
      );
    });

    test(
      'other rooms, plain files, photos and links-free videos have none',
      () {
        final instagram = _room(client, '!ig2:example.invalid');
        expect(
          SharedMediaAlias.sourceOf(
            _video(
              _room(client, '!native:example.invalid', network: null),
              r'$n',
            ),
          ),
          isNull,
        );
        expect(
          SharedMediaAlias.sourceOf(
            _video(
              _room(client, '!tg:example.invalid', network: 'telegram'),
              r'$t',
            ),
          ),
          isNull,
        );
        expect(
          SharedMediaAlias.sourceOf(_video(instagram, r'$p', encrypted: false)),
          isNull,
        );
        expect(
          SharedMediaAlias.sourceOf(
            _video(instagram, r'$i', msgtype: MessageTypes.Image)
              ..content['info'] = {'mimetype': 'image/jpeg'},
          ),
          isNull,
        );
        expect(
          SharedMediaAlias.sourceOf(_video(instagram, r'$x', external: null)),
          isNull,
        );
      },
    );

    test('index key is per account, not per room or message, and opaque', () {
      final key = SharedMediaAlias.keyFor(
        '@owner:example.invalid',
        'instagram|story|1',
      );
      expect(
        SharedMediaAlias.keyFor('@owner:example.invalid', 'instagram|story|1'),
        key,
      );
      expect(
        SharedMediaAlias.keyFor('@other:example.invalid', 'instagram|story|1'),
        isNot(key),
      );
      expect(key.scheme, 'chatloom-media');
      expect(key.host, 'instagram', reason: 'one-day Instagram lifetime');
      expect(key.toString(), isNot(contains('owner')));
      expect(key.toString(), isNot(contains('story')));
    });
  });

  group('reuse', () {
    late _Database db;
    late Client client;
    late Event first;
    late Event second;
    late Uri key;

    setUp(() {
      db = _Database();
      client = Client('shared media reuse fixture', database: db);
      first = _video(_room(client, '!anna:example.invalid'), r'$anna');
      second = _video(
        _room(client, '!ben:example.invalid'),
        r'$ben',
        mxc: 'mxc://example.invalid/second',
      );
      key = SharedMediaAlias.keyFor(
        '@owner:example.invalid',
        SharedMediaAlias.sourceOf(first)!,
      );
      expect(
        SharedMediaAlias.sourceOf(second),
        SharedMediaAlias.sourceOf(first),
      );
    });

    test('the second reply plays the first copy without a download', () async {
      await SharedMediaAlias.write(db, key, first);
      final copy = await SharedMediaAlias.read(db, key);
      expect(copy?.mxc, Uri.parse('mxc://example.invalid/first'));
      final reads = <Uri>[];
      Event? decrypted;
      final file = await SharedMediaAlias.reuse(
        database: db,
        key: key,
        event: second,
        copy: copy!,
        read: (mxc) async {
          reads.add(mxc);
          return Uint8List.fromList([1, 2, 3]);
        },
        drop: (_) async => fail('nothing to drop'),
        decrypt: (shadow, ciphertext) async {
          decrypted = shadow;
          expect(ciphertext, [1, 2, 3]);
          return MatrixFile(bytes: ciphertext, name: shadow.body);
        },
        check: () {},
      );
      expect(file?.bytes, [1, 2, 3]);
      expect(reads, [Uri.parse('mxc://example.invalid/first')]);
      // The second message's own identity, the first upload's key.
      expect(decrypted!.eventId, r'$ben');
      expect(decrypted!.room.id, '!ben:example.invalid');
      expect(decrypted!.attachmentMxcUrl, copy.mxc);
      expect((decrypted!.content['file'] as Map)['key'], {
        'k': r'key-$anna',
        'kty': 'oct',
        'alg': 'A256CTR',
        'ext': true,
        'key_ops': ['encrypt', 'decrypt'],
      });
    });

    test('an uncached copy falls back to the own download', () async {
      await SharedMediaAlias.write(db, key, first);
      final file = await SharedMediaAlias.reuse(
        database: db,
        key: key,
        event: second,
        copy: (await SharedMediaAlias.read(db, key))!,
        read: (_) async => null,
        drop: (_) async => fail('nothing to drop'),
        decrypt: (_, _) async => fail('nothing to decrypt'),
        check: () {},
      );
      expect(file, isNull);
      expect(db.files, contains(key), reason: 'a later play may refill it');
    });

    test('the message that owns the copy uses its own cache path', () async {
      await SharedMediaAlias.write(db, key, first);
      final file = await SharedMediaAlias.reuse(
        database: db,
        key: key,
        event: first,
        copy: (await SharedMediaAlias.read(db, key))!,
        read: (_) async => fail('no alias read for the same upload'),
        drop: (_) async {},
        decrypt: (_, _) async => fail('no decrypt'),
        check: () {},
      );
      expect(file, isNull);
    });

    test('a failed hash check drops the entry and the damaged copy', () async {
      await SharedMediaAlias.write(db, key, first);
      final dropped = <Uri>[];
      final file = await SharedMediaAlias.reuse(
        database: db,
        key: key,
        event: second,
        copy: (await SharedMediaAlias.read(db, key))!,
        read: (_) async => Uint8List.fromList([9]),
        drop: (mxc) async => dropped.add(mxc),
        decrypt: (_, _) async => throw StateError('hash mismatch'),
        check: () {},
      );
      expect(file, isNull);
      expect(db.files, isNot(contains(key)));
      expect(dropped, [Uri.parse('mxc://example.invalid/first')]);
    });

    test('cancellation wins over the fallback', () async {
      await SharedMediaAlias.write(db, key, first);
      var cancelled = false;
      final future = SharedMediaAlias.reuse(
        database: db,
        key: key,
        event: second,
        copy: (await SharedMediaAlias.read(db, key))!,
        read: (_) async => Uint8List.fromList([1]),
        drop: (_) async => fail('a cancelled play keeps the copy'),
        decrypt: (_, _) async {
          cancelled = true;
          throw StateError('aborted');
        },
        check: () {
          if (cancelled) throw const _Cancelled();
        },
      );
      await expectLater(future, throwsA(isA<_Cancelled>()));
      expect(db.files, contains(key));
    });

    test('a planted video under the same link is never reused', () async {
      // Same link, different announced plaintext: another rendition or a
      // video a modified client paired with the link. Download as before.
      for (final info in <Map<String, Object?>>[
        {'mimetype': 'video/mp4', 'size': 999},
        {'mimetype': 'video/webm', 'size': 1000},
        {'mimetype': 'video/mp4', 'size': 1000, 'duration': 15000},
      ]) {
        db.files.clear();
        final planted = _video(
          _room(client, '!mallory:example.invalid'),
          r'$planted',
          mxc: 'mxc://example.invalid/planted',
          info: info,
        );
        await SharedMediaAlias.write(db, key, planted);
        final copy = (await SharedMediaAlias.read(db, key))!;
        expect(copy.matches(second), isFalse, reason: '$info');
        final file = await SharedMediaAlias.reuse(
          database: db,
          key: key,
          event: second,
          copy: copy,
          read: (_) async => fail('no read of a mismatched copy'),
          drop: (_) async => fail('nothing to drop'),
          decrypt: (_, _) async => fail('no decrypt'),
          check: () {},
        );
        expect(file, isNull);
      }
    });

    test('size and type compare case-insensitively; duration when given', () {
      final copy = SharedMediaCopy.of(
        _video(
          _room(client, '!d:example.invalid'),
          r'$d',
          info: {'mimetype': 'Video/MP4', 'size': 1000, 'duration': 15000},
        ),
      )!;
      expect(
        copy.matches(
          _video(
            _room(client, '!e:example.invalid'),
            r'$e',
            mxc: 'mxc://example.invalid/e',
            info: {'mimetype': 'video/mp4', 'size': 1000, 'duration': 15000},
          ),
        ),
        isTrue,
      );
      expect(copy.matches(second), isFalse, reason: 'duration missing');
    });

    test('a copy without announced size or type is not indexed', () async {
      await SharedMediaAlias.write(
        db,
        key,
        _video(
          _room(client, '!n:example.invalid'),
          r'$n',
          info: {'mimetype': 'video/mp4'},
        ),
      );
      expect(db.files, isNot(contains(key)));
    });

    test('damaged and plain entries are never used', () async {
      db.files[key] = Uint8List.fromList(
        '{"file":{"url":"https://x"}}'.codeUnits,
      );
      expect(await SharedMediaAlias.read(db, key), isNull);
      expect(db.files, isNot(contains(key)));
      await SharedMediaAlias.write(
        db,
        key,
        _video(
          _room(client, '!plain:example.invalid'),
          r'$plain',
          encrypted: false,
        ),
      );
      expect(db.files, isNot(contains(key)), reason: 'no file, no entry');
    });
  });
}

class _Cancelled implements Exception {
  const _Cancelled();
}
