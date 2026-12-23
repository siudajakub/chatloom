// SPDX-License-Identifier: AGPL-3.0-or-later
// The phone's answers to the watch (wear/PROTOCOL.md). Fictional offline
// fixtures only: nothing is sent.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:chatloom/config/setting_keys.dart';
import 'package:chatloom/personal/capabilities.dart';
import 'package:chatloom/personal/hidden_messages.dart';
import 'package:chatloom/personal/media/outgoing_media.dart';
import 'package:chatloom/personal/privacy.dart';
import 'package:chatloom/personal/wear/watch_bridge.dart';
import 'package:chatloom/personal/wear/watch_protocol.dart';
import 'package:chatloom/personal/wear/watch_settings.dart';
import 'package:chatloom/personal/wear/watch_transport.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import '../outgoing_media_support.dart';
import 'watch_test_support.dart';

const _secret = 'Fictional secret';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late WatchFixture phone;
  late WatchRoom room;
  late String chatId;

  setUp(() async {
    phone = await WatchFixture.create();
    room = WatchRoom(phone.client, '!anna:example.invalid');
    room.last(r'$one', _secret);
    chatId = 'r:${room.id}';
  });

  Map<String, Object?> text(
    int number, {
    String body = 'On my way',
    String? replyTo,
  }) => {
    'chatId': chatId,
    'text': body,
    'actionId': action(number),
    'replyTo': ?replyTo,
  };

  group('privacy', () {
    test('with the app lock set, a watch without a screen lock gets the '
        'number of unread chats and nothing else', () async {
      phone.appLock = true;
      room.notificationCount = 2;
      final inbox = await phone.ok('inbox', secure: false);
      expect(inbox.keys.toSet(), {
        'hidden',
        'unread',
        'updatedAt',
        'chats',
        'hasMore',
      });
      expect((inbox['hidden'], inbox['unread']), (true, 1));
      expect(inbox['chats'], isEmpty);
      final hello = await phone.ok('hello', secure: false);
      expect(hello['hidden'], isTrue);
      expect(hello, isNot(contains('quickReplies')));
      for (final method in WatchMethod.values) {
        if (method == WatchMethod.hello || method == WatchMethod.inbox) {
          continue;
        }
        expect(
          await phone.error(method.name, params: text(1), secure: false),
          'content_hidden',
          reason: method.name,
        );
      }
      expect(room.sent, isEmpty);
      expect(phone.phone.catchUps, 0);
    });

    test(
      'the same phone shows and sends for a watch with a screen lock',
      () async {
        phone.appLock = true;
        final inbox = await phone.ok('inbox');
        expect(inbox['hidden'], isFalse);
        expect((inbox['chats'] as List).single['preview'], _secret);
        expect(await phone.ok('sendText', params: text(1)), {'state': 'sent'});
      },
    );

    test('switched off, nothing is answered', () async {
      await AppSettings.personalWatchEnabled.setItem(false);
      for (final method in WatchMethod.values) {
        expect(await phone.error(method.name), 'disabled');
      }
    });

    test('signed out or with an unreadable store it is not ready', () async {
      phone.phone.loadFailure = StateError('Fictional storage failure');
      await phone.restart();
      expect(await phone.error('inbox'), 'not_ready');
      // A failed read is tried again, not remembered.
      phone.phone.loadFailure = null;
      expect(await phone.ok('inbox'), isNotEmpty);
      phone.client.loggedIn = false;
      expect(await phone.error('inbox'), 'not_ready');
    });

    test('malformed input is answered and never throws', () async {
      final handle = phone.transport.handler!;
      for (final (json, error) in [
        ('', 'bad_request'),
        ('nonsense', 'bad_request'),
        ('[]', 'bad_request'),
        ('{"v":1}', 'bad_request'),
        ('{"v":9,"id":"a","method":"inbox"}', 'unsupported'),
        ('"${'x' * watchMaxRequestChars}"', 'too_large'),
      ]) {
        final answer = jsonDecode(await handle('watch-1', json)) as Map;
        expect(answer['error'], error);
      }
      expect(await phone.error('messages'), 'bad_request');
      expect(
        await phone.error('messages', params: {'chatId': 'x:unknown'}),
        'bad_request',
      );
      expect(
        await phone.error('messages', params: {'chatId': 'r:!no:invalid'}),
        'not_found',
      );
      expect(
        await phone.error('inbox', params: {'filter': 'secret'}),
        'bad_request',
      );
      expect(await phone.error('inbox', params: {'limit': 500}), 'bad_request');
    });

    test('opening a chat on the watch sends no receipt in incognito, and '
        'the explicit action only a private one', () async {
      await AppSettings.personalIncognito.setItem(true);
      await AppSettings.sendPublicReadReceipts.setItem(true);
      room.notificationCount = 1;
      phone.client.homeserver = Uri.parse('https://example.invalid');
      await phone.ok(
        'markRead',
        params: {'chatId': chatId, 'messageId': r'$one'},
      );
      expect(room.readMarkers, isEmpty);
      expect(PersonalPrivacy.frozenReadCutoff(room), r'$one');
      expect(phone.phone.cleared, [room.id]);
      await phone.ok('markRead', params: {'chatId': chatId});
      expect(room.readMarkers, [(id: r'$one', public: false)]);
    });

    test('without incognito opening a chat sends the phone’s own '
        'automatic receipt', () async {
      await AppSettings.personalIncognito.setItem(false);
      await AppSettings.sendPublicReadReceipts.setItem(false);
      room.notificationCount = 1;
      phone.client.homeserver = Uri.parse('https://example.invalid');
      await phone.ok(
        'markRead',
        params: {'chatId': chatId, 'messageId': r'$one'},
      );
      expect(room.readMarkers, [(id: r'$one', public: false)]);
    });
  });

  group('inbox', () {
    test('rows carry what the watch needs, with a deep link', () async {
      final row = ((await phone.ok('inbox'))['chats'] as List).single as Map;
      expect(row['id'], chatId);
      expect(row['title'], 'Anna');
      expect(row['networks'], ['whatsapp']);
      expect(row['canSend'], isTrue);
      expect(row['voice'], 'opus');
      expect(row['link'], 'pl.personal.chat://chat/${room.id}');
      expect(row['ts'], room.lastEvent!.originServerTs.millisecondsSinceEpoch);
    });

    test('a merged person is one chat with both networks, and its messages '
        'come merged by time', () async {
      final other = WatchRoom(
        phone.client,
        '!anna-tg:example.invalid',
        network: 'telegram',
      )..last(r'$two', 'From the other network', minute: 45);
      room.last(r'$three', 'Later', minute: 50);
      phone.merge('anna', 'Anna Nowak', [room, other]);
      final rows = (await phone.ok('inbox'))['chats'] as List;
      final row = rows.single as Map;
      expect(row['id'], 'p:anna');
      expect(row['title'], 'Anna Nowak');
      expect(row['networks'], ['telegram', 'whatsapp']);
      expect(row['sendVia'], isNotNull);
      // The id of one of its chats still leads to the person.
      for (final id in ['p:anna', chatId, 'r:${other.id}']) {
        final thread = await phone.ok('messages', params: {'chatId': id});
        expect((thread['chat'] as Map)['id'], 'p:anna');
        expect(
          [for (final m in thread['messages'] as List) (m as Map)['id']],
          [r'$one', r'$two', r'$three'],
        );
      }
      final networks = [
        for (final m
            in (await phone.ok(
                  'messages',
                  params: {'chatId': chatId},
                ))['messages']
                as List)
          (m as Map)['network'],
      ];
      expect(networks, ['whatsapp', 'telegram', 'whatsapp']);
    });

    test('filters: unread, requests and the search over everything', () async {
      final quiet = WatchRoom(
        phone.client,
        '!work:example.invalid',
        title: 'Design team',
      )..last(r'$work', 'Quiet', minute: 10);
      room.notificationCount = 3;
      final request = WatchRoom(
        phone.client,
        '!request:example.invalid',
        title: 'Somebody',
      )..last(r'$request', 'Hello?', minute: 11);
      request.setState(
        StrippedStateEvent(
          type: 'm.bridge',
          senderId: bot,
          stateKey: 'fictional',
          content: {
            'bridgebot': bot,
            'protocol': {'id': 'instagram'},
            'channel': {'id': 'fictional', 'com.beeper.message_request': true},
          },
        ),
      );
      List<Object?> titles(Map<String, dynamic> inbox) => [
        for (final chat in inbox['chats'] as List) (chat as Map)['id'],
      ];
      expect(
        titles(await phone.ok('inbox', params: {'filter': 'unread'})),
        contains(chatId),
      );
      expect(
        titles(await phone.ok('inbox', params: {'filter': 'unread'})),
        isNot(contains('r:${quiet.id}')),
      );
      expect(titles(await phone.ok('inbox', params: {'filter': 'requests'})), [
        'r:${request.id}',
      ]);
      expect(
        titles(
          await phone.ok('inbox', params: {'filter': 'all', 'query': 'design'}),
        ),
        ['r:${quiet.id}'],
      );
      final first = await phone.ok(
        'inbox',
        params: {'filter': 'all', 'limit': 1},
      );
      expect(first['hasMore'], isTrue);
      final rest = await phone.ok(
        'inbox',
        params: {'filter': 'all', 'limit': 30, 'offset': 1},
      );
      expect(rest['hasMore'], isFalse);
      expect(titles(rest), isNot(contains(titles(first).single)));
    });
  });

  group('messages', () {
    test(
      'older pages load through the cursor until the history ends',
      () async {
        room.sourceEvents.clear();
        for (var i = 1; i <= 5; i++) {
          room.message('\$new-$i', 'New $i', minute: 30 + i);
        }
        final older = [
          for (var i = 5; i >= 1; i--)
            Event(
              room: room,
              eventId: '\$old-$i',
              type: EventTypes.Message,
              senderId: anna,
              originServerTs: DateTime.utc(2026, 10, 16, 15, i),
              content: {'msgtype': MessageTypes.Text, 'body': 'Old $i'},
            ),
        ];
        room.pages.add(older);
        final seen = <Object?>[];
        String? cursor;
        var rounds = 0;
        while (true) {
          final page = await phone.ok(
            'messages',
            params: {'chatId': chatId, 'limit': 4, 'before': ?cursor},
          );
          seen.insertAll(0, [
            for (final m in page['messages'] as List) (m as Map)['id'],
          ]);
          cursor = page['cursor'] as String?;
          if (page['hasMore'] != true || ++rounds > 5) break;
        }
        expect(seen, [
          for (var i = 1; i <= 5; i++) '\$old-$i',
          for (var i = 1; i <= 5; i++) '\$new-$i',
        ]);
      },
    );

    test('a message removed for me never reaches the watch', () async {
      final hidden = room.last(r'$hidden', 'Removed text', minute: 50);
      HiddenMessages.instance.hide(hidden);
      addTearDown(() => HiddenMessages.instance.debugReset(phone.client));
      final thread = await phone.ok('messages', params: {'chatId': chatId});
      expect(jsonEncode(thread), isNot(contains('Removed text')));
      expect(
        await phone.error(
          'react',
          params: {
            'chatId': chatId,
            'messageId': r'$hidden',
            'key': '👍',
            'actionId': action(1),
          },
        ),
        'not_found',
      );
    });

    test('long text is cut and marked', () async {
      room.last(r'$long', 'x' * 9000, minute: 55);
      final thread = await phone.ok('messages', params: {'chatId': chatId});
      final message = (thread['messages'] as List).last as Map;
      expect((message['text'] as String).length, watchMaxText);
      expect(message['truncated'], isTrue);
    });

    test('an answer stays below the transport limit', () async {
      for (var i = 0; i < 30; i++) {
        room.message('\$big-$i', 'ż' * 4000, minute: 50);
      }
      final thread = await phone.ok(
        'messages',
        params: {'chatId': chatId, 'limit': 30},
      );
      expect(
        utf8.encode(jsonEncode(thread)).length,
        lessThan(watchMaxResponseBytes),
      );
      expect(thread['hasMore'], isTrue);
      expect(thread['cursor'], isNotNull);
    });

    test('view-once and timed media have no picture and no file', () async {
      final photo = {
        'msgtype': MessageTypes.Image,
        'body': 'photo.jpg',
        'url': 'mxc://example.invalid/photo',
        'info': {'mimetype': 'image/jpeg', 'w': 100, 'h': 80, 'size': 1000},
      };
      room.message(r'$photo', '', minute: 51, content: photo);
      room.message(
        r'$once',
        '',
        minute: 52,
        content: {
          ...photo,
          'com.beeper.view_limited': {'count': 1},
        },
      );
      final messages =
          (await phone.ok('messages', params: {'chatId': chatId}))['messages']
              as List;
      Map media(String id) =>
          (messages.singleWhere((m) => (m as Map)['id'] == id) as Map)['media']
              as Map;
      final ref = media(r'$photo')['ref'] as String;
      expect(ref, startsWith('m.'));
      // An opaque name, never an address.
      expect(ref, isNot(contains('mxc')));
      expect(media(r'$once'), isNot(contains('ref')));
      expect(media(r'$once')['playable'], isFalse);
      // Asking anyway changes nothing.
      final forged =
          'm.${base64Url.encode(utf8.encode(jsonEncode([room.id, r'$once'])))}';
      expect(
        await phone.error('image', params: {'ref': forged, 'px': 100}),
        'not_allowed',
      );
      expect(
        await phone.error(
          'media',
          params: {'chatId': chatId, 'messageId': r'$once'},
        ),
        'not_allowed',
      );
    });

    test('the watch cannot ask for an address', () async {
      for (final ref in [
        'https://example.invalid/a.png',
        'mxc://example.invalid/a',
        'm.bm9uc2Vuc2U',
        'a.0000000000.bm9uc2Vuc2U',
        '',
      ]) {
        expect(
          await phone.error('image', params: {'ref': ref, 'px': 100}),
          'bad_request',
          reason: ref,
        );
      }
      expect(phone.transport.shrunk, isEmpty);
    });

    test('a photo is made small, a voice message arrives as a file that does '
        'not stay on the phone', () async {
      final photo = Uri.parse('mxc://example.invalid/photo');
      final voice = Uri.parse('mxc://example.invalid/voice');
      phone.client.fixtures.media[photo] = Uint8List.fromList([1, 2, 3, 4]);
      phone.client.fixtures.media[voice] = Uint8List.fromList(
        utf8.encode('OggS fictional'),
      );
      room.message(
        r'$photo',
        '',
        minute: 51,
        content: {
          'msgtype': MessageTypes.Image,
          'body': 'photo.jpg',
          'url': '$photo',
          'info': {'mimetype': 'image/jpeg', 'w': 100, 'h': 80, 'size': 4},
        },
      );
      room.message(
        r'$voice',
        '',
        minute: 52,
        content: {
          'msgtype': MessageTypes.Audio,
          'body': 'voice.ogg',
          'url': '$voice',
          'info': {'mimetype': 'audio/ogg', 'duration': 2000, 'size': 14},
          'org.matrix.msc3245.voice': <String, Object?>{},
        },
      );
      final messages =
          (await phone.ok('messages', params: {'chatId': chatId}))['messages']
              as List;
      final ref =
          ((messages.singleWhere((m) => (m as Map)['id'] == r'$photo')
                      as Map)['media']
                  as Map)['ref']
              as String;
      final image = await phone.ok('image', params: {'ref': ref, 'px': 4000});
      expect(base64Decode(image['data'] as String), [1, 2, 3]);
      expect(phone.transport.shrunk, [480]);

      final media = await phone.ok(
        'media',
        params: {'chatId': chatId, 'messageId': r'$voice'},
      );
      expect(media['mime'], 'audio/ogg');
      final file = phone.transport.files.single;
      expect(file.existed, isTrue);
      expect(File(file.path).existsSync(), isFalse);
      expect(room.readMarkers, isEmpty);
    });

    test('a transcript is only asked for where the phone offers one', () async {
      room.message(
        r'$voice',
        '',
        minute: 52,
        content: {
          'msgtype': MessageTypes.Audio,
          'body': 'voice.ogg',
          'url': 'mxc://example.invalid/voice',
          'info': {'mimetype': 'audio/ogg', 'duration': 2000, 'size': 14},
          'org.matrix.msc3245.voice': <String, Object?>{},
        },
      );
      Future<String?> ask(String id) => phone.error(
        'transcribe',
        params: {'chatId': chatId, 'messageId': id},
      );
      // A text, and a voice message while the private sync is not set up.
      expect(await ask(r'$one'), 'not_allowed');
      expect(await ask(r'$voice'), 'not_ready');
      room.state('com.beeper.disappearing_timer', {
        'type': 'after_read',
        'timer': 60000,
      });
      expect(await ask(r'$voice'), 'not_allowed');
      expect(phone.personal.transcripts, isEmpty);
    });
  });

  group('sending', () {
    test('one action is one Matrix transaction: repeated at the same time, '
        'after its answer was lost, and after a restart', () async {
      room.gate = Completer<void>();
      final first = phone.ok('sendText', params: text(1));
      final second = phone.ok('sendText', params: text(1));
      while (room.sent.isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      room.gate!.complete();
      expect(await first, {'state': 'sent'});
      expect(await second, {'state': 'sent'});
      expect(room.sent, hasLength(1));
      expect(await phone.ok('sendText', params: text(1)), {'state': 'sent'});
      await phone.restart();
      expect(await phone.ok('sendText', params: text(1)), {'state': 'sent'});
      expect(room.sent, hasLength(1));
      // The same words as another action are another message.
      await phone.ok('sendText', params: text(2));
      expect(room.sent, hasLength(2));
      expect(room.sent.first.txid, isNot(room.sent.last.txid));
      // And the first action still never sends again.
      expect(await phone.ok('sendText', params: text(1)), {'state': 'sent'});
      expect(room.sent, hasLength(2));
    });

    test('a lost connection is unconfirmed, and trying again reuses the '
        'transaction, also after a restart', () async {
      room.failures.addAll([
        TimeoutException('fictional'),
        TimeoutException('fictional'),
      ]);
      expect(await phone.ok('sendText', params: text(1)), {
        'state': 'unconfirmed',
      });
      expect(await phone.ok('sendText', params: text(1)), {
        'state': 'unconfirmed',
      });
      await phone.restart();
      expect(await phone.ok('sendText', params: text(1)), {'state': 'sent'});
      expect(room.sent, hasLength(3));
      expect(room.sent.map((s) => s.txid).toSet(), hasLength(1));
    });

    test('a refused message is `failed` and may be retried with the same '
        'transaction', () async {
      room.failures.add(
        MatrixException.fromJson({
          'errcode': 'M_FORBIDDEN',
          'error': 'fictional',
        }),
      );
      expect(await phone.ok('sendText', params: text(1)), {'state': 'failed'});
      expect(await phone.ok('sendText', params: text(1)), {'state': 'sent'});
      expect(room.sent.map((s) => s.txid).toSet(), hasLength(1));
    });

    test('the record of actions holds no text and no name', () async {
      await phone.ok('sendText', params: text(1, body: _secret));
      final record = phone.store.records.entries.singleWhere(
        (entry) => entry.key.contains('watch-actions'),
      );
      expect(jsonEncode(record.value), isNot(contains(_secret)));
      expect(jsonEncode(record.value), isNot(contains('Anna')));
    });

    test('nothing is sent when the record cannot be read', () async {
      phone.phone.loads = 0;
      await phone.ok('inbox');
      phone.store.failing = true;
      expect(await phone.error('sendText', params: text(1)), 'not_ready');
      expect(room.sent, isEmpty);
    });

    test('a retry stays in the chat of its first attempt when the person’s '
        'routing changes', () async {
      final other = WatchRoom(
        phone.client,
        '!anna-tg:example.invalid',
        network: 'telegram',
      )..last(r'$two', 'Older', minute: 10);
      phone.merge('anna', 'Anna Nowak', [room, other]);
      chatId = 'p:anna';
      room.failures.add(TimeoutException('fictional'));
      expect(await phone.ok('sendText', params: text(1)), {
        'state': 'unconfirmed',
      });
      other.last(r'$three', 'Now here', minute: 58);
      expect(await phone.ok('sendText', params: text(1)), {'state': 'sent'});
      expect(room.sent, hasLength(2));
      expect(other.sent, isEmpty);
    });

    test(
      'an encrypted chat that needs a trust review is not written to',
      () async {
        phone.phone.review = true;
        expect(await phone.error('sendText', params: text(1)), 'needs_review');
        expect(room.sent, isEmpty);
        phone.phone.review = false;
        expect(await phone.ok('sendText', params: text(1)), {'state': 'sent'});
      },
    );

    test('permission, the network’s length limit and an unknown quote stop '
        'the message', () async {
      room.sendingAllowed = false;
      expect(await phone.error('sendText', params: text(1)), 'not_allowed');
      room.sendingAllowed = true;
      room.state(bridgeFeaturesEventType, {
        'reply': 2,
        'max_text_length': 5,
      }, key: 'fixture');
      expect(
        await phone.error('sendText', params: text(2, body: 'Too long')),
        'too_large',
      );
      expect(
        await phone.error(
          'sendText',
          params: text(3, body: 'Hi', replyTo: r'$missing'),
        ),
        'not_found',
      );
      expect(
        await phone.error('sendText', params: text(4, body: ' ')),
        'bad_request',
      );
      expect(room.sent, isEmpty);
      await phone.ok(
        'sendText',
        params: text(5, body: 'Hi', replyTo: r'$one'),
      );
      expect(room.sent.single.reply, r'$one');
    });

    test('an action id used for something else is refused', () async {
      await phone.ok('sendText', params: text(1));
      expect(
        await phone.error(
          'react',
          params: {
            'chatId': chatId,
            'messageId': r'$one',
            'key': '👍',
            'actionId': action(1),
          },
        ),
        'bad_request',
      );
    });

    test('the phone’s draft of the chat is not touched', () async {
      await phone.ok('sendText', params: text(1));
      expect(
        phone.store.records.keys.where((key) => key.contains('draft')),
        isEmpty,
      );
    });
  });

  group('voice', () {
    late FakeEchoes echoes;
    setUp(() => OutgoingEcho.debugWriter = echoes = FakeEchoes());
    tearDown(() => OutgoingEcho.debugWriter = null);

    /// An Ogg/Opus recording as the native side stores it.
    File recording([String name = 'voice.ogg']) {
      final head = [
        ...ascii.encode('OggS'),
        0, 2, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, //
        19,
        ...ascii.encode('OpusHead'),
        1, 1, 0, 0, 0x80, 0xBB, 0, 0, 0, 0, 0, //
      ];
      return File(
        '${phone.temporary.path}/$name',
      )..writeAsBytesSync(Uint8List.fromList([...head, ...List.filled(64, 0)]));
    }

    Map<String, Object?> voice(int number, String? path) => {
      'chatId': chatId,
      'actionId': action(number),
      'durationMs': 4200,
      'waveform': [0, 512, 9000, -3],
      'filePath': ?path,
    };

    test('is sent once under a transaction of its action, and the recording '
        'is deleted', () async {
      final file = recording();
      expect(await phone.ok('sendVoice', params: voice(1, file.path)), {
        'state': 'sent',
      });
      expect(room.files.single.txid, 'wear-voice-${action(1)}');
      expect(room.files.single.file.mimeType, startsWith('audio/ogg'));
      expect(jsonEncode(room.files.single.extra), contains('[0,512,1024,0]'));
      expect(file.existsSync(), isFalse);
      await phone.restart();
      expect(await phone.ok('sendVoice', params: voice(1, recording().path)), {
        'state': 'sent',
      });
      expect(room.files, hasLength(1));
      // Asking again without the recording tells the same.
      expect(await phone.ok('sendVoice', params: voice(1, null)), {
        'state': 'sent',
      });
    });

    test('a failed upload is retried with the same transaction', () async {
      room.failures.add(TimeoutException('fictional'));
      final first = await phone.ok(
        'sendVoice',
        params: voice(1, recording().path),
      );
      expect(first['state'], anyOf('failed', 'unconfirmed'));
      expect(await phone.ok('sendVoice', params: voice(1, recording().path)), {
        'state': 'sent',
      });
      expect(room.files.map((f) => f.txid).toSet(), hasLength(1));
      expect(echoes.events.keys, everyElement('wear-voice-${action(1)}'));
    });

    test('a file outside the cache or without audio is refused', () async {
      final outside = Directory.systemTemp.createTempSync('elsewhere');
      addTearDown(() => outside.deleteSync(recursive: true));
      final secret = File('${outside.path}/secret.ogg')
        ..writeAsBytesSync(recording().readAsBytesSync());
      Link('${phone.temporary.path}/link.ogg').createSync(secret.path);
      final text = File('${phone.temporary.path}/note.ogg')
        ..writeAsStringSync('This is not a recording at all.');
      for (final path in [
        secret.path,
        '${phone.temporary.path}/link.ogg',
        '${phone.temporary.path}/../${outside.uri.pathSegments.reversed.skip(1).first}/secret.ogg',
        text.path,
      ]) {
        expect(
          await phone.error('sendVoice', params: voice(1, path)),
          'bad_request',
          reason: path,
        );
      }
      expect(
        await phone.error('sendVoice', params: voice(1, null)),
        'bad_request',
      );
      expect(room.files, isEmpty);
      expect(secret.existsSync(), isTrue);
    });
  });

  group('reactions', () {
    Map<String, Object?> react(int number, String key, {bool remove = false}) =>
        {
          'chatId': chatId,
          'messageId': r'$one',
          'key': key,
          'remove': remove,
          'actionId': action(number),
        };

    test('repeated, one reaction is sent once', () async {
      await phone.ok('react', params: react(1, '👍'));
      await phone.restart();
      await phone.ok('react', params: react(1, '👍'));
      expect(room.sentEmoji, ['👍']);
      expect(room.reactionTransactions, ['wear-react-${action(1)}']);
    });

    test('taking back a reaction that is not there adds none', () async {
      await phone.ok('react', params: react(1, '👍', remove: true));
      expect(room.sentEmoji, isEmpty);
    });

    test('a network with one reaction per person gets the old one '
        'replaced', () async {
      room.state(bridgeFeaturesEventType, {
        'id': 'fixture.capabilities',
        'reaction': 2,
        'reaction_count': 1,
        'reply': 2,
      }, key: 'fixture');
      Event own(String id, String key, int minute) => Event(
        room: room,
        eventId: id,
        senderId: phone.client.userID,
        originServerTs: DateTime.utc(2026, 10, 16, 17, minute),
        type: EventTypes.Reaction,
        content: {
          'm.relates_to': {
            'rel_type': RelationshipTypes.reaction,
            'event_id': r'$one',
            'key': key,
          },
        },
      );
      room.sourceEvents.insert(0, own(r'$old', '❤️', 45));
      List<Object?> shown(Map<String, dynamic> page) => [
        for (final reaction
            in ((page['messages'] as List).singleWhere(
                      (m) => (m as Map)['id'] == r'$one',
                    )
                    as Map)['reactions']
                as List)
          (reaction as Map)['key'],
      ];
      expect(
        shown(await phone.ok('messages', params: {'chatId': chatId})),
        hasLength(1),
      );
      // The bridge takes the old one back once the new one is through.
      await phone.ok('react', params: react(1, '👍'));
      expect(room.sentEmoji, ['👍']);
      // Until its echo arrives another tap waits instead of adding one.
      expect(await phone.error('react', params: react(2, '👍')), 'not_ready');
      room.sourceEvents
        ..removeWhere((event) => event.eventId == r'$old')
        ..insert(0, own(r'$new', '👍', 46));
      await phone.ok('react', params: react(2, '👍'));
      expect(room.sentEmoji, ['👍']);
    });

    test('refused by the chat it says so', () async {
      room.reactionsAllowed = false;
      expect(await phone.error('react', params: react(1, '👍')), 'not_allowed');
    });
  });

  group('published inbox', () {
    Future<void> settle() =>
        Future<void>.delayed(const Duration(milliseconds: 60));

    test('without a watch the bridge only says it is ready', () async {
      await phone.bridge.refresh();
      await phone.bridge.rulesChanged();
      expect(phone.transport.readyCalls, 1);
      expect(phone.transport.nodeCalls, 0);
      expect(phone.transport.published, isEmpty);
      expect(phone.bridge.listening, isFalse);
    });

    test(
      'follows the first request, and only a change is published again',
      () async {
        await phone.ok('hello');
        await settle();
        expect(phone.bridge.listening, isTrue);
        expect(phone.transport.published, hasLength(1));
        await phone.bridge.refresh();
        expect(phone.transport.published, hasLength(1));
        room.last(r'$new', 'Something new', minute: 55);
        await phone.bridge.refresh();
        expect(phone.transport.published, hasLength(2));
        expect(
          (phone.transport.published.last['chats'] as List).single['preview'],
          'Something new',
        );
      },
    );

    test('an ephemeral chat has no text on the watch’s disk, but the live '
        'inbox shows it', () async {
      room.state('com.beeper.disappearing_timer', {
        'type': 'after_read',
        'timer': 60000,
      });
      final live = ((await phone.ok('inbox'))['chats'] as List).single as Map;
      expect((live['ephemeral'], live['preview']), (true, _secret));
      await phone.bridge.refresh();
      final stored =
          (phone.transport.published.last['chats'] as List).single as Map;
      expect((stored['ephemeral'], stored['preview']), (true, ''));
      expect(stored, isNot(contains('previewSender')));
      expect(jsonEncode(phone.transport.published), isNot(contains(_secret)));
    });

    test(
      'setting the app lock hides it until every watch has a lock',
      () async {
        await phone.ok('inbox', secure: false);
        await settle();
        expect(phone.transport.published.last['hidden'], isFalse);
        phone.appLock = true;
        await phone.bridge.rulesChanged();
        expect(phone.transport.published.last['hidden'], isTrue);
        expect(phone.transport.published.last['chats'], isEmpty);
        await phone.ok('inbox');
        await settle();
        expect(phone.transport.published.last['hidden'], isFalse);
        // A second watch nobody has heard from.
        phone.transport.connected = const [
          WatchNode(id: 'watch-1', name: 'One'),
          WatchNode(id: 'watch-2', name: 'Two'),
        ];
        await phone.bridge.rulesChanged();
        expect(phone.transport.published.last['hidden'], isTrue);
      },
    );

    test(
      'a phone that cannot list its watches hides it under a lock',
      () async {
        await phone.ok('inbox');
        await settle();
        phone.appLock = true;
        phone.transport.nodeFailure = StateError('No Play services');
        await phone.bridge.rulesChanged();
        expect(phone.transport.published.last['hidden'], isTrue);
      },
    );

    test('previews off in notifications, switching the feature off and '
        'signing out hide it, also with no watch connected', () async {
      await phone.ok('inbox');
      await settle();
      await AppSettings.personalNotificationPreviews.setItem(false);
      await phone.bridge.rulesChanged();
      expect(phone.transport.published.last['hidden'], isTrue);
      await AppSettings.personalNotificationPreviews.setItem(true);
      await phone.bridge.rulesChanged();
      expect(phone.transport.published.last['hidden'], isFalse);

      phone.transport.connected = const [];
      await AppSettings.personalWatchEnabled.setItem(false);
      await phone.bridge.rulesChanged();
      expect(phone.transport.published.last['hidden'], isTrue);
      expect(phone.transport.published.last['unread'], 0);
      expect(phone.bridge.listening, isFalse);

      phone.transport.connected = const [WatchNode(id: 'watch-1', name: 'One')];
      await AppSettings.personalWatchEnabled.setItem(true);
      await phone.bridge.rulesChanged();
      expect(phone.transport.published.last['hidden'], isFalse);
      phone.client.loggedIn = false;
      await phone.bridge.rulesChanged();
      expect(phone.transport.published.last['hidden'], isTrue);
    });

    test('many changes at once are published once', () async {
      await phone.ok('hello');
      await settle();
      expect(phone.transport.published, hasLength(1));
      for (var i = 0; i < 5; i++) {
        room.last('\$burst-$i', 'Change $i', minute: 50 + i);
        phone.client.onSync.add(
          SyncUpdate(
            nextBatch: 'fixture-$i',
            rooms: RoomsUpdate(
              join: {
                room.id: JoinedRoomUpdate(
                  unreadNotifications: UnreadNotificationCounts(
                    notificationCount: i,
                  ),
                ),
              },
            ),
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(phone.transport.published, hasLength(1));
      await Future<void>.delayed(const Duration(milliseconds: 1800));
      expect(phone.transport.published, hasLength(2));
      expect(
        (phone.transport.published.last['chats'] as List).single['preview'],
        'Change 4',
      );
    });

    test('a push refreshes it before the process may stop', () async {
      WatchBridge.debugInstance = phone.bridge;
      await phone.ok('hello');
      await settle();
      room.last(r'$push', 'Pushed', minute: 56);
      await WatchBridge.pushHandled();
      expect(
        (phone.transport.published.last['chats'] as List).single['preview'],
        'Pushed',
      );
    });
  });

  group('live changes', () {
    SyncUpdate sync(Room room, {bool typing = false}) => SyncUpdate(
      nextBatch: 'fixture',
      rooms: RoomsUpdate(
        join: {
          room.id: JoinedRoomUpdate(
            timeline: typing
                ? null
                : TimelineUpdate(
                    events: [
                      MatrixEvent(
                        type: EventTypes.Message,
                        content: {'msgtype': 'm.text', 'body': 'New'},
                        senderId: anna,
                        eventId: r'$sync',
                        originServerTs: DateTime.utc(2026, 10, 16, 17),
                      ),
                    ],
                  ),
            ephemeral: typing
                ? [
                    BasicEvent(type: 'm.typing', content: {'user_ids': []}),
                  ]
                : null,
          ),
        },
      ),
    );

    test('go to the watches that asked, for what they show', () async {
      final other = WatchRoom(phone.client, '!other:example.invalid')
        ..last(r'$other', 'Other');
      await phone.ok('subscribe', params: {'chatId': chatId});
      await phone.ok('subscribe', node: 'watch-2');
      expect(phone.phone.catchUps, 1, reason: 'one catch-up for both');
      await Future<void>.delayed(const Duration(milliseconds: 700));
      phone.transport.events.clear();

      phone.client.onSync.add(sync(other));
      phone.client.onSync.add(sync(room, typing: true));
      await Future<void>.delayed(const Duration(milliseconds: 700));
      expect(phone.transport.events, hasLength(1));
      expect(phone.transport.events.single.event, {'v': 1, 'type': 'inbox'});
      expect(phone.transport.events.single.nodes, ['watch-2']);

      phone.transport.events.clear();
      phone.client.onSync
        ..add(sync(room))
        ..add(sync(room));
      await Future<void>.delayed(const Duration(milliseconds: 700));
      expect(phone.transport.events.map((e) => e.event['type']).toSet(), {
        'chat',
        'inbox',
      });
      expect(phone.transport.events, hasLength(2), reason: 'coalesced');
    });

    test('stop for a watch without a lock when the app lock is set', () async {
      await phone.ok('subscribe', secure: false);
      phone.appLock = true;
      await phone.bridge.rulesChanged();
      phone.transport.events.clear();
      phone.client.onSync.add(sync(room));
      await Future<void>.delayed(const Duration(milliseconds: 700));
      expect(phone.transport.events, isEmpty);
    });
  });

  test('the bridge of a push wake serves the app that opens later', () async {
    expect((await phone.ok('inbox'))['chats'], hasLength(1));
    // The app surface comes up in the same process and brings its account.
    final surface = phone.client;
    await phone.bridge.attach(clients: () => [surface], active: () => surface);
    expect(phone.transport.readyCalls, 1);
    expect(phone.bridge.listening, isTrue);
    expect((await phone.ok('inbox'))['chats'], hasLength(1));
    expect(await phone.ok('sendText', params: text(1)), {'state': 'sent'});
    expect(room.sent, hasLength(1));
  });

  test('hello carries the look, replies and reactions of the phone', () async {
    await WatchSettings.setQuickReplies(['Fictional reply']);
    final hello = await phone.ok('hello', params: {'appVersion': '1'});
    for (final key in ['accent', 'bubbleTop', 'bubbleBottom']) {
      expect(hello[key], matches(RegExp(r'^#[0-9A-F]{6}$')));
    }
    expect(hello['protocol'], watchProtocolVersion);
    expect(hello['quickReplies'], ['Fictional reply']);
    expect(hello['reactions'], isNotEmpty);
  });
}
