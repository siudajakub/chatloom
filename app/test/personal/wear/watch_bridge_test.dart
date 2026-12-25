// SPDX-License-Identifier: AGPL-3.0-or-later
// The phone's answers to the watch (wear/PROTOCOL.md). Fictional offline
// fixtures only: nothing is sent.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:chatloom/config/setting_keys.dart';
import 'package:chatloom/pages/chat/events/message_delivery_status.dart';
import 'package:chatloom/pages/chat/message_deletion.dart';
import 'package:chatloom/personal/capabilities.dart';
import 'package:chatloom/personal/hidden_messages.dart';
import 'package:chatloom/personal/immediate_outbox.dart';
import 'package:chatloom/personal/media/outgoing_media.dart';
import 'package:chatloom/personal/privacy.dart';
import 'package:chatloom/personal/wear/watch_actions.dart';
import 'package:chatloom/personal/wear/watch_bridge.dart';
import 'package:chatloom/personal/wear/watch_protocol.dart';
import 'package:chatloom/personal/wear/watch_settings.dart';
import 'package:chatloom/personal/wear/watch_transport.dart';
import 'package:chatloom/utils/client_manager.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:personal_core/personal_core.dart';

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

  /// Waits for something that happens by itself, for less than ten seconds.
  Future<void> until(bool Function() happened) async {
    final clock = Stopwatch()..start();
    while (!happened()) {
      if (clock.elapsed > const Duration(seconds: 10)) {
        fail('Nothing happened');
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  group('privacy', () {
    test('with the app lock set, a watch without a screen lock gets the '
        'number of unread chats and nothing else', () async {
      phone.appLock = true;
      room.notificationCount = 2;
      final inbox = await phone.ok('inbox', secure: false);
      expect(inbox.keys.toSet(), {
        'account',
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
      expect(hello['account'], phone.account);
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

    test('with an unreadable store it is not ready', () async {
      phone.phone.loadFailure = StateError('Fictional storage failure');
      await phone.restart();
      expect(await phone.error('inbox'), 'not_ready');
      // A failed read is tried again, not remembered.
      phone.phone.loadFailure = null;
      expect(await phone.ok('inbox'), isNotEmpty);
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

  group('a rule that changes while a request runs', () {
    late String ref;
    final picture = Uri.parse('mxc://example.invalid/photo');
    final voice = Uri.parse('mxc://example.invalid/voice');

    // A watch without a screen lock that the phone already knows, so that
    // from here on the lock is only read by the request itself.
    setUp(() async {
      phone.client.fixtures.media[picture] = Uint8List.fromList([1, 2, 3, 4]);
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
          'url': '$picture',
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
      final thread = await phone.ok(
        'messages',
        params: {'chatId': chatId},
        secure: false,
      );
      final shown = (thread['messages'] as List).singleWhere(
        (message) => (message as Map)['id'] == r'$photo',
      );
      ref = ((shown as Map)['media'] as Map)['ref'] as String;
      await Future<void>.delayed(const Duration(milliseconds: 60));
    });

    Map<String, Map<String, Object?>> requests() => {
      'messages': {'chatId': chatId},
      'image': {'ref': ref, 'px': 100},
      'media': {'chatId': chatId, 'messageId': r'$voice'},
      'transcribe': {'chatId': chatId, 'messageId': r'$voice'},
      'sendText': text(1),
      'react': {
        'chatId': chatId,
        'messageId': r'$one',
        'key': '👍',
        'actionId': action(2),
      },
    };

    List<FileSystemEntity> copies() {
      final folder = Directory('${phone.temporary.path}/personal_wear');
      return folder.existsSync() ? folder.listSync() : const [];
    }

    test('an app lock hides the answer, whatever was asked', () async {
      for (final MapEntry(key: method, value: params) in requests().entries) {
        phone
          ..appLock = false
          ..lockBeforeReading(2);
        expect(
          await phone.error(method, params: params, secure: false),
          'content_hidden',
          reason: method,
        );
      }
      expect(room.sent, isEmpty);
      expect(room.sentEmoji, isEmpty);
      expect(phone.transport.files, isEmpty);
      expect(copies(), isEmpty);
    });

    test('`inbox` and `hello` then answer without content', () async {
      for (final method in ['inbox', 'hello']) {
        phone
          ..appLock = false
          ..lockBeforeReading(2);
        final answer = await phone.ok(method, secure: false);
        expect(answer['hidden'], isTrue, reason: method);
        expect(jsonEncode(answer), isNot(contains(_secret)));
        expect(answer, isNot(contains('quickReplies')));
      }
    });

    test('a file already copied for the watch is not sent, and the copy is '
        'deleted', () async {
      phone.lockBeforeReading(3);
      expect(
        await phone.error('media', params: requests()['media']!, secure: false),
        'content_hidden',
      );
      expect(phone.transport.files, isEmpty);
      expect(copies(), isEmpty);
    });

    test('a picture made small meanwhile stays on the phone', () async {
      phone.transport.onShrink = () => phone.appLock = true;
      expect(
        await phone.error('image', params: requests()['image']!, secure: false),
        'content_hidden',
      );
      expect(phone.transport.shrunk, hasLength(1));
    });

    test('switched off, nothing leaves the phone any more', () async {
      void off() => AppSettings.personalWatchEnabled.setItem(false);
      phone.client.fixtures.onDownload = off;
      expect(
        await phone.error('media', params: requests()['media']!),
        'disabled',
      );
      expect(phone.transport.files, isEmpty);
      expect(copies(), isEmpty);
      await AppSettings.personalWatchEnabled.setItem(true);
      phone.client.fixtures.onDownload = null;

      phone.transport.onShrink = off;
      expect(
        await phone.error('image', params: requests()['image']!),
        'disabled',
      );
      await AppSettings.personalWatchEnabled.setItem(true);

      phone.phone.beforeSending = off;
      expect(await phone.error('sendText', params: text(1)), 'disabled');
      expect(room.sent, isEmpty);
      // Nothing was started: the same tap may still be sent.
      await AppSettings.personalWatchEnabled.setItem(true);
      expect(await phone.ok('sendText', params: text(1)), {'state': 'sent'});
    });

    test('a message already on its way is sent once, and its answer waits '
        'until the watch may have it', () async {
      room.gate = Completer<void>();
      final answer = phone.error('sendText', params: text(1), secure: false);
      while (room.sent.isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      phone.appLock = true;
      room.gate!.complete();
      expect(await answer, 'content_hidden');
      expect(await phone.ok('sendText', params: text(1)), {'state': 'sent'});
      expect(room.sent, hasLength(1));
    });

    test('a watch that lost its screen lock meanwhile gets nothing', () async {
      phone.appLock = true;
      await phone.ok('messages', params: {'chatId': chatId});
      phone.client.fixtures.onDownload = () {
        phone.client.fixtures.onDownload = null;
        unawaited(phone.request('hello', secure: false));
      };
      expect(
        await phone.error('media', params: requests()['media']!),
        'content_hidden',
      );
      expect(phone.transport.files, isEmpty);
    });
  });

  group('account', () {
    test('has an opaque name that stays the same', () async {
      final hello = await phone.ok('hello');
      final name = hello['account'] as String;
      expect(name, matches(RegExp(r'^[0-9a-f]{32}$')));
      expect(jsonEncode(hello), isNot(contains('owner')));
      expect((await phone.ok('inbox'))['account'], name);
      await phone.restart();
      expect((await phone.ok('hello'))['account'], name);
      // Another phone gives the same account another name.
      await AppSettings.personalWatchAccountKey.setItem('');
      expect((await phone.ok('hello'))['account'], isNot(name));
    });

    test('without it, or with another one, nothing is done', () async {
      room.notificationCount = 1;
      for (final method in WatchMethod.values) {
        if (method == WatchMethod.hello || method == WatchMethod.subscribe) {
          continue;
        }
        phone.sendsAccount = false;
        for (final other in [
          <String, Object?>{},
          {'account': 'other'},
        ]) {
          expect(
            await phone.error(method.name, params: {...text(1), ...other}),
            'signed_out',
            reason: method.name,
          );
        }
      }
      expect(room.sent, isEmpty);
      expect(room.readMarkers, isEmpty);
      expect(phone.phone.catchUps, 0);
    });

    test('an account that is still opening is `not_ready`; only a certain '
        'sign-out is `signed_out`', () async {
      final everything = ['hello', 'inbox', 'subscribe'];
      phone.client.loggedIn = false;
      for (final method in everything) {
        expect(await phone.error(method), 'not_ready', reason: method);
      }
      // Registered on this phone, but it could not be opened.
      phone.client.signOut();
      await AppSettings.store.setStringList(ClientManager.clientNamespace, [
        phone.client.clientName,
        'closed',
      ]);
      expect(await phone.error('inbox'), 'not_ready');
      await AppSettings.store.setStringList(ClientManager.clientNamespace, [
        phone.client.clientName,
      ]);
      for (final method in everything) {
        expect(await phone.error(method), 'signed_out', reason: method);
      }
      // The app removed the account after its sign-out.
      phone.clients.clear();
      expect(await phone.error('inbox'), 'not_ready');
      await AppSettings.store.setStringList(ClientManager.clientNamespace, []);
      expect(await phone.error('inbox'), 'signed_out');
    });

    test('without the app open the watch keeps the account it has', () async {
      final other = await phone.signIn('second');
      phone.active = other;
      await phone.bridge.rulesChanged();
      final name = (await phone.ok('hello'))['account'];
      expect(name, phone.account);
      // The app is closed; the first account would come first.
      phone.active = null;
      await phone.bridge.rulesChanged();
      expect((await phone.ok('hello'))['account'], name);
      // After a restart that account opens last.
      phone.clients.remove(other);
      expect(await phone.error('hello'), 'not_ready');
      phone.clients.add(other);
      expect((await phone.ok('hello'))['account'], name);
    });

    test('a retry after a change of account sends from neither', () async {
      room.failures.add(TimeoutException('fictional'));
      expect(await phone.ok('sendText', params: text(1)), {
        'state': 'unconfirmed',
      });
      final before = phone.account;
      final other = await phone.signIn('second');
      final there = WatchRoom(other, room.id)..last(r'$there', 'Other');
      phone.active = other;
      WatchBridge.debugInstance = phone.bridge;
      WatchBridge.accountChanged();
      expect(phone.account, isNot(before));
      expect(
        await phone.error('sendText', params: {...text(1), 'account': before}),
        'signed_out',
      );
      expect((room.sent.length, there.sent.length), (1, 0));
      // The record of one account says nothing about another one.
      expect(await phone.ok('sendText', params: text(1)), {'state': 'sent'});
      expect((room.sent.length, there.sent.length), (1, 1));
      phone.active = phone.client;
      await phone.bridge.rulesChanged();
      expect(phone.account, before);
      expect(await phone.ok('sendText', params: text(1)), {'state': 'sent'});
      expect((room.sent.length, there.sent.length), (2, 1));
      expect(room.sent.map((s) => s.txid).toSet(), hasLength(1));
    });

    test('changed while a message is checked, it is not sent', () async {
      final other = await phone.signIn('second');
      final there = WatchRoom(other, room.id)..last(r'$there', 'Other');
      phone.phone.beforeSending = () => phone.active = other;
      expect(await phone.error('sendText', params: text(1)), 'signed_out');
      expect(room.sent, isEmpty);
      expect(there.sent, isEmpty);
      phone
        ..active = null
        ..phone.beforeSending = phone.client.signOut;
      await phone.bridge.rulesChanged();
      expect(
        await phone.error('sendText', params: text(2)),
        anyOf('signed_out', 'not_ready'),
      );
      expect(room.sent, isEmpty);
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

    test('a longer voice note carries its whole summary', () async {
      final voice = room.message(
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
      final personal = phone.personal;
      final id = personal.transcriptId(voice);
      const words = 'Please send the gate code to the driver today';
      Future<Object?> shown(TranscriptBrief? brief) async {
        personal.transcripts[id] = TranscriptionJob(
          id: id,
          source: SourceEventRef(
            conversation: personal.ref(room),
            eventId: voice.eventId,
          ),
          state: JobState.done,
          text: words,
          gist: 'Gate code',
          brief: brief?.encode(),
        );
        final page = await phone.ok('messages', params: {'chatId': chatId});
        final sent = (page['messages']! as List).cast<Map>().singleWhere(
          (m) => m['id'] == voice.eventId,
        );
        return (sent['transcript'] as Map)['gist'];
      }

      expect(await shown(null), 'Gate code');
      expect(
        await shown(
          TranscriptBrief.of(words, const [
            BriefPoint(kind: BriefPointKind.info, text: 'Asks for the code'),
            BriefPoint(kind: BriefPointKind.info, text: 'It is for today.'),
          ], prose: true),
        ),
        'Asks for the code. It is for today.',
      );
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

    test('deleted unsent on the phone it is `cancelled` and never sent '
        'again', () async {
      room.failures.add(TimeoutException('fictional'));
      expect(await phone.ok('sendText', params: text(1)), {
        'state': 'unconfirmed',
      });
      final transaction = room.sent.single.txid;
      final bubble = Event(
        room: room,
        eventId: transaction,
        type: EventTypes.Message,
        senderId: owner,
        originServerTs: DateTime.utc(2026, 10, 16, 17),
        status: EventStatus.error,
        content: {'msgtype': MessageTypes.Text, 'body': 'On my way'},
        unsigned: {'transaction_id': transaction},
      );
      // The bubble goes only once the end of the action is stored: without
      // that a retry from the watch would send what was deleted.
      final removed = <String>[];
      phone.client.fixtures.onRemove = (id) {
        removed.add(id);
        expect(
          phone.store.records.values,
          contains(containsPair('ended', 'discarded')),
        );
      };
      phone.store.failing = true;
      await expectLater(
        MessageDeliveryActions.discard(bubble),
        throwsA(isA<ImmediateOutboxFailure>()),
      );
      expect(removed, isEmpty);
      phone.store.failing = false;
      await MessageDeliveryActions.discard(bubble);
      expect(removed, [transaction]);
      // Also when the chat would no longer take a message.
      phone.phone.review = true;
      expect(await phone.ok('sendText', params: text(1)), {
        'state': 'cancelled',
      });
      await phone.restart();
      expect(await phone.ok('sendText', params: text(1)), {
        'state': 'cancelled',
      });
      expect(room.sent, hasLength(1));
      // The same words again are another message.
      phone.phone.review = false;
      expect(await phone.ok('sendText', params: text(2)), {'state': 'sent'});
    });

    test('a send that ends after its answer is still recorded', () async {
      final actions = WatchActions.of(phone.personal);
      final ending = Completer<({String state, String? eventId})?>();
      actions.follow(action(1), WatchMethod.sendText, ending.future);
      expect(await actions.actionOf(r'$late'), isNull);
      ending.complete((state: 'sent', eventId: r'$late'));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(await actions.actionOf(r'$late'), action(1));
      await phone.restart();
      expect(await phone.ok('sendText', params: text(1)), {'state': 'sent'});
      expect(room.sent, isEmpty);
    });

    test('own messages from a watch name their action', () async {
      Future<Map<Object?, Object?>> actionIds() async {
        final thread = await phone.ok('messages', params: {'chatId': chatId});
        return {
          for (final message in thread['messages'] as List)
            (message as Map)['id']: message['actionId'],
        };
      }

      void add(
        String id, {
        String sender = owner,
        String? transaction,
        EventStatus status = EventStatus.synced,
      }) => room.sourceEvents.insert(
        0,
        Event(
          room: room,
          eventId: id,
          type: EventTypes.Message,
          senderId: sender,
          // The SDK stores a send that has been waiting for too long as
          // failed as soon as it reads it.
          originServerTs: status.isSending
              ? DateTime.now()
              : DateTime.utc(2026, 10, 16, 17),
          status: status,
          content: {'msgtype': MessageTypes.Text, 'body': 'On my way'},
          unsigned: {'transaction_id': ?transaction},
        ),
      );

      await phone.ok('sendText', params: text(1));
      // The server's copy, from another device's point of view: no
      // transaction id, only the event the send became.
      add(r'$event-1');
      add(r'$synced', transaction: 'immediate-wear-${action(2)}');
      add(r'$spoken', transaction: 'wear-voice-${action(3)}');
      add('immediate-wear-${action(4)}', status: EventStatus.sending);
      add(r'$typed', transaction: 'immediate-typed-on-the-phone');
      add(
        r'$claimed',
        sender: anna,
        transaction: 'immediate-wear-${action(5)}',
      );
      final expected = {
        r'$one': null,
        r'$event-1': action(1),
        r'$synced': action(2),
        r'$spoken': action(3),
        'immediate-wear-${action(4)}': action(4),
        r'$typed': null,
        r'$claimed': null,
      };
      expect(await actionIds(), expected);
      await phone.restart();
      expect(await actionIds(), expected);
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

    test('goes through the network that was on the screen, or not at '
        'all', () async {
      Future<Map<Object?, Object?>> row() async =>
          ((await phone.ok('inbox'))['chats'] as List).single as Map;
      // A chat that is not merged has one way only.
      expect(await row(), isNot(contains('route')));
      final other = WatchRoom(
        phone.client,
        '!anna-tg:example.invalid',
        network: 'telegram',
      )..last(r'$two', 'Older', minute: 10);
      phone.merge('anna', 'Anna Nowak', [room, other]);
      chatId = 'p:anna';
      final shown = await row();
      // She writes elsewhere before the user confirms.
      other.last(r'$three', 'Now here', minute: 58);
      final now = await row();
      expect(now['sendVia'], isNot(shown['sendVia']));
      expect(now['route'], isNot(shown['route']));
      Map<String, Object?> through(
        Map<Object?, Object?> seen,
        int number, {
        String? replyTo,
      }) => {...text(number, replyTo: replyTo), 'route': seen['route']};
      List<int> sent() => [room.sent.length, other.sent.length];

      expect(await phone.ok('sendText', params: through(shown, 1)), {
        'state': 'sent',
      });
      expect(sent(), [1, 0]);
      expect(await phone.ok('sendText', params: through(now, 2)), {
        'state': 'sent',
      });
      expect(sent(), [1, 1]);
      // The message it answers decides, and without a route the phone.
      await phone.ok('sendText', params: through(shown, 3, replyTo: r'$two'));
      await phone.ok('sendText', params: text(4));
      expect(sent(), [1, 3]);

      // A first attempt decides for good.
      room.failures.add(TimeoutException('fictional'));
      expect(await phone.ok('sendText', params: through(shown, 5)), {
        'state': 'unconfirmed',
      });
      expect(await phone.ok('sendText', params: through(now, 5)), {
        'state': 'sent',
      });
      expect(sent(), [3, 3]);

      // Never another network instead.
      room.sendingAllowed = false;
      expect(
        await phone.error('sendText', params: through(shown, 6)),
        'not_allowed',
      );
      final stranger = WatchRoom(phone.client, '!ben:example.invalid')
        ..last(r'$ben', 'Someone else');
      expect(
        await phone.error(
          'sendText',
          params: {...text(7), 'route': 'r:${stranger.id}'},
        ),
        'not_allowed',
      );
      expect(sent(), [3, 3]);
      expect(stranger.sent, isEmpty);
      other.sendingAllowed = false;
      final silent = await phone.ok('messages', params: {'chatId': chatId});
      expect((silent['chat'] as Map)['canSend'], isFalse);
      expect(silent['chat'], isNot(contains('route')));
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

    test('an app lock set while it waits for its turn in the chat stops '
        'it', () async {
      await phone.ok('inbox', secure: false);
      await Future<void>.delayed(const Duration(milliseconds: 60));
      room.gate = Completer<void>();
      final typed = phone.personal.sendImmediate(room, 'Typed on the phone');
      await until(() => room.sent.isNotEmpty);
      final answer = phone.error('sendText', params: text(1), secure: false);
      await until(
        () => phone.store.records.keys.any(
          (key) => key.contains('immediate:action:wear-${action(1)}'),
        ),
      );
      phone.appLock = true;
      room.gate!.complete();
      expect((await typed).state, ImmediateSendState.accepted);
      expect(await answer, 'content_hidden');
      expect(room.sent, hasLength(1));
      // Nothing of it was sent: a watch that may send it does, once.
      expect(await phone.ok('sendText', params: text(1)), {'state': 'sent'});
      expect(room.sent.map((sent) => sent.text), [
        'Typed on the phone',
        'On my way',
      ]);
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

    test('deleted unsent on the phone it is `cancelled`; one that never '
        'started is sent', () async {
      phone.client.fixtures.onRemove = echoes.events.remove;
      // Refused before anything started.
      phone.phone.review = true;
      expect(
        await phone.error('sendVoice', params: voice(1, recording().path)),
        'needs_review',
      );
      phone.phone.review = false;
      room.failures.add(TimeoutException('fictional'));
      expect(
        (await phone.ok(
          'sendVoice',
          params: voice(1, recording().path),
        ))['state'],
        anyOf('failed', 'unconfirmed'),
      );
      expect(room.files, hasLength(1));
      final bubble = await echoes.read(room, 'wear-voice-${action(1)}');
      await MessageDeliveryActions.discard(bubble!);
      final again = recording();
      expect(await phone.ok('sendVoice', params: voice(1, again.path)), {
        'state': 'cancelled',
      });
      expect(again.existsSync(), isFalse);
      await phone.restart();
      expect(await phone.ok('sendVoice', params: voice(1, recording().path)), {
        'state': 'cancelled',
      });
      expect(room.files, hasLength(1));
    });

    test('deleted before the phone could note that it had started, it is '
        'not sent again either', () async {
      phone.client.fixtures.onRemove = echoes.events.remove;
      room.failures.add(TimeoutException('fictional'));
      await phone.ok('sendVoice', params: voice(1, recording().path));
      // The process ended right after the bubble was stored.
      final record = phone.store.records.entries.singleWhere(
        (entry) => entry.key.contains('watch-actions'),
      );
      final stored = (record.value['actions'] as Map)[action(1)] as Map;
      expect(stored.remove('s'), isTrue);
      await phone.restart();
      final bubble = await echoes.read(room, 'wear-voice-${action(1)}');
      await MessageDeliveryActions.discard(bubble!);
      expect(await phone.ok('sendVoice', params: voice(1, recording().path)), {
        'state': 'cancelled',
      });
      expect(room.files, hasLength(1));
    });

    test(
      'its upload stopped on the phone, a waiting request hears it',
      () async {
        phone.client.fixtures.onRemove = echoes.events.remove;
        room
          ..gate = Completer<void>()
          ..failures.add(StateError('Fictional abort'));
        final answer = phone.ok(
          'sendVoice',
          params: voice(1, recording().path),
        );
        while (room.files.isEmpty) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        final bubble = await echoes.read(room, 'wear-voice-${action(1)}');
        await MessageDeliveryActions.discard(bubble!);
        room.gate!.complete();
        expect(await answer, {'state': 'cancelled'});
        expect(await phone.ok('sendVoice', params: voice(1, null)), {
          'state': 'cancelled',
        });
        expect(room.files, hasLength(1));
      },
    );

    test('an app lock set before the upload keeps it on the watch', () async {
      await phone.ok('inbox', secure: false);
      await Future<void>.delayed(const Duration(milliseconds: 60));
      final file = recording();
      phone.lockBeforeReading(3);
      expect(
        await phone.error(
          'sendVoice',
          params: voice(1, file.path),
          secure: false,
        ),
        'content_hidden',
      );
      expect(room.files, isEmpty);
      expect(file.existsSync(), isTrue);
      expect(await phone.ok('sendVoice', params: voice(1, file.path)), {
        'state': 'sent',
      });
    });

    test('an app lock set while it waits for its turn in the chat stops '
        'it', () async {
      await phone.ok('inbox', secure: false);
      await Future<void>.delayed(const Duration(milliseconds: 60));
      room.gate = Completer<void>();
      final first = await OutgoingMedia.send(
        room,
        MatrixAudioFile(
          bytes: recording('phone.ogg').readAsBytesSync(),
          name: 'phone.ogg',
        ),
      );
      await until(() => room.files.isNotEmpty);
      final answer = phone.error(
        'sendVoice',
        params: voice(1, recording().path),
        secure: false,
      );
      // Its bubble is there; the upload waits for the one before.
      await until(() => echoes.statusOf('wear-voice-${action(1)}') != null);
      phone.appLock = true;
      room.gate!.complete();
      await first.accepted;
      expect(await answer, 'content_hidden');
      expect(room.files, hasLength(1));
      expect(
        echoes.statusOf('wear-voice-${action(1)}'),
        EventStatus.error.intValue,
      );
      expect(await phone.ok('sendVoice', params: voice(1, recording().path)), {
        'state': 'sent',
      });
      expect(room.files, hasLength(2));
      expect(room.files.last.txid, 'wear-voice-${action(1)}');
    });

    test('deleted, it stays deleted however many actions follow', () async {
      phone.client.fixtures.onRemove = echoes.events.remove;
      room.failures.add(TimeoutException('fictional'));
      await phone.ok('sendVoice', params: voice(1, recording().path));
      final bubble = await echoes.read(room, 'wear-voice-${action(1)}');
      // What cannot be noted is not deleted either.
      phone.store.failing = true;
      await expectLater(
        MessageDeliveryActions.discard(bubble!),
        throwsA(isA<WatchError>()),
      );
      phone.store.failing = false;
      expect(echoes.events, isNotEmpty);
      await MessageDeliveryActions.discard(bubble);
      expect(echoes.events, isEmpty);

      final actions = WatchActions.of(phone.personal);
      for (var i = 0; i <= WatchActions.maxRecords; i++) {
        await actions.markStarted(action(100 + i), WatchMethod.sendVoice);
      }
      expect(await actions.roomOf(action(1)), isNull, reason: 'pushed out');
      for (var process = 0; process < 2; process++) {
        expect(
          await phone.ok('sendVoice', params: voice(1, recording().path)),
          {'state': 'cancelled'},
        );
        await phone.restart();
      }
      expect(room.files, hasLength(1));
      final record = phone.store.records.entries.singleWhere(
        (entry) => entry.key.contains(WatchActions.deletedKey),
      );
      expect((record.value['actions'] as Map).keys, [action(1)]);
    });

    test('deleted on the phone while a retry is read or put into the chat, it '
        'does not come back', () async {
      phone.client.fixtures.onRemove = echoes.events.remove;
      for (final (number, whileStoring) in [(1, false), (2, true)]) {
        room.failures.add(TimeoutException('fictional'));
        await phone.ok('sendVoice', params: voice(number, recording().path));
        final transaction = 'wear-voice-${action(number)}';
        final bubble = await echoes.read(room, transaction);
        // The phone lost its copy: the recording of the retry replaces it.
        echoes.files.clear();
        var deletions = 0;
        Future<void> delete() async {
          deletions++;
          await MessageDeliveryActions.discard(bubble!);
          expect(echoes.events, isEmpty);
        }

        if (whileStoring) {
          echoes.onStoreFile = delete;
        } else {
          echoes.onGetFile = delete;
        }
        final again = recording();
        expect(await phone.ok('sendVoice', params: voice(number, again.path)), {
          'state': 'cancelled',
        });
        expect(deletions, 1);
        expect(echoes.events, isEmpty);
        expect(echoes.files, isEmpty);
        expect(again.existsSync(), isFalse);
        expect(room.files, hasLength(number), reason: 'the first attempts');
      }
      await phone.restart();
      expect(await phone.ok('sendVoice', params: voice(2, recording().path)), {
        'state': 'cancelled',
      });
      expect(room.files, hasLength(2));
    });

    test('as a reply it goes to the chat and the thread of that '
        'message', () async {
      final other = WatchRoom(
        phone.client,
        '!anna-tg:example.invalid',
        network: 'telegram',
      )..last(r'$two', 'There', minute: 10);
      phone.merge('anna', 'Anna Nowak', [room, other]);
      chatId = 'p:anna';
      expect(
        await phone.ok(
          'sendVoice',
          params: {...voice(1, recording().path), 'replyTo': r'$two'},
        ),
        {'state': 'sent'},
      );
      expect(room.files, isEmpty);
      expect(
        (other.files.single.reply, other.files.single.thread),
        (r'$two', null),
      );
      // Never to another chat because the message is not found.
      expect(
        await phone.error(
          'sendVoice',
          params: {...voice(2, recording().path), 'replyTo': r'$missing'},
        ),
        'not_found',
      );
      expect(room.files, isEmpty);
      expect(other.files, hasLength(1));

      final threads = WatchRoom(
        phone.client,
        '!threads:example.invalid',
        network: 'slack',
      )..last(r'$root', 'Question', minute: 20);
      threads.state(bridgeFeaturesEventType, {
        'reply': -2,
        'thread': 2,
      }, key: 'fixture');
      chatId = 'r:${threads.id}';
      await phone.ok(
        'sendVoice',
        params: {...voice(3, recording().path), 'replyTo': r'$root'},
      );
      expect(
        (threads.files.single.reply, threads.files.single.thread),
        (null, r'$root'),
      );
    });

    test('a reply through another network is recorded for that '
        'network', () async {
      final other = WatchRoom(
        phone.client,
        '!anna-ig:example.invalid',
        network: 'instagram',
      )..last(r'$two', 'There', minute: 10);
      phone.merge('anna', 'Anna Nowak', [room, other]);
      other.state(bridgeFeaturesEventType, {
        'reply': 2,
        'file': {
          'org.matrix.msc3245.voice': {
            'mime_types': {'audio/mp4': 2, 'audio/ogg': -2},
          },
        },
      }, key: 'fixture');
      chatId = 'p:anna';
      final thread = await phone.ok('messages', params: {'chatId': chatId});
      expect((thread['chat'] as Map)['voice'], 'opus');
      expect(
        {
          for (final message in thread['messages'] as List)
            (message as Map)['id']: message['voice'],
        },
        {r'$one': null, r'$two': 'aac'},
      );
      // A watch that records Opus all the same hears it before anything is
      // in the chat.
      expect(
        await phone.error(
          'sendVoice',
          params: {...voice(1, recording().path), 'replyTo': r'$two'},
        ),
        'unsupported',
      );
      expect(echoes.events, isEmpty);
      expect(room.files, isEmpty);
      expect(other.files, isEmpty);
    });

    test('its format is checked against the network that was on the '
        'screen', () async {
      final other = WatchRoom(
        phone.client,
        '!anna-ig:example.invalid',
        network: 'instagram',
      )..last(r'$two', 'There', minute: 58);
      other.state(bridgeFeaturesEventType, {
        'file': {
          'org.matrix.msc3245.voice': {
            'mime_types': {'audio/mp4': 2, 'audio/ogg': -2},
          },
        },
      }, key: 'fixture');
      phone.merge('anna', 'Anna Nowak', [room, other]);
      chatId = 'p:anna';
      Future<Map<Object?, Object?>> row() async =>
          ((await phone.ok('inbox'))['chats'] as List).single as Map;
      final there = await row();
      expect(there['voice'], 'aac');
      room.last(r'$three', 'Here again', minute: 59);
      final here = await row();
      expect(here['voice'], 'opus');
      // The network of the next message would take it.
      expect(
        await phone.error(
          'sendVoice',
          params: {...voice(1, recording().path), 'route': there['route']},
        ),
        'unsupported',
      );
      expect(echoes.events, isEmpty);
      other.last(r'$four', 'And there', minute: 60);
      expect(
        await phone.ok(
          'sendVoice',
          params: {...voice(2, recording().path), 'route': here['route']},
        ),
        {'state': 'sent'},
      );
      expect((room.files.length, other.files.length), (1, 0));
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

  test('a poll with a repeated option shows it once, and a vote knows the '
      'same options', () async {
    final group = WatchRoom(
      phone.client,
      '!poll:example.invalid',
      network: 'telegram',
    );
    group.sourceEvents.add(
      Event(
        room: group,
        eventId: r'$poll',
        senderId: anna,
        type: PollEventContent.startType,
        originServerTs: DateTime.utc(2026, 10, 16, 17),
        content: PollEventContent(
          mText: 'Which day?',
          pollStartContent: PollStartContent(
            kind: PollKind.disclosed,
            maxSelections: 1,
            question: PollQuestion(mText: 'Which day?'),
            answers: [
              PollAnswer(id: 'one', mText: 'Monday'),
              PollAnswer(id: 'one', mText: 'Monday again'),
              for (var i = 0; i < 25; i++)
                PollAnswer(id: 'more-$i', mText: 'Day $i'),
            ],
          ),
        ).toJson(),
      ),
    );
    chatId = 'r:${group.id}';
    final thread = await phone.ok('messages', params: {'chatId': chatId});
    final options =
        (((thread['messages'] as List).single as Map)['poll'] as Map)['options']
            as List;
    expect(options.map((option) => (option as Map)['text']).take(2), [
      'Monday',
      'Day 0',
    ]);
    expect(options, hasLength(20));

    Map<String, Object?> vote(int number, String option) => {
      'chatId': chatId,
      'messageId': r'$poll',
      'optionIds': [option],
      'actionId': action(number),
    };
    // Not among those the watch was given.
    expect(
      await phone.error('vote', params: vote(1, 'more-24')),
      'bad_request',
    );
    await phone.ok('vote', params: vote(2, 'one'));
    expect(group.votes, [
      ['one'],
    ]);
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

    /// A phone that publishes as rarely as [interval] says.
    Future<void> publishEvery(Duration interval) async {
      phone = await WatchFixture.create(publishEvery: interval);
      WatchBridge.debugInstance = phone.bridge;
      room = WatchRoom(phone.client, '!anna:example.invalid')
        ..last(r'$one', _secret);
    }

    Object? preview() =>
        ((phone.transport.published.last['chats'] as List).first
            as Map)['preview'];

    test('without a watch the bridge says that it is ready and does nothing '
        'else', () async {
      WatchBridge.debugInstance = phone.bridge;
      await phone.bridge.refresh();
      await phone.bridge.rulesChanged();
      WatchBridge.lockChanged(set: true);
      WatchBridge.settingsChanged();
      WatchBridge.accountChanged();
      WatchBridge.appLeft();
      await WatchBridge.pushHandled();
      phone.client.onSync.add(sync(room));
      await settle();
      expect(phone.transport.readyCalls, 1);
      expect(phone.transport.revoked, 0);
      expect(phone.transport.nodeCalls, 0);
      expect(phone.transport.published, isEmpty);
      expect(phone.transport.events, isEmpty);
      expect(phone.phone.loads, 0);
      expect(phone.phone.catchUps, 0);
      expect(phone.lockReadings, 0);
      expect(phone.bridge.idle, isTrue);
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

    test('without previews in notifications the tile shows a number only, '
        'at once', () async {
      expect(await phone.ok('inbox'), isNot(contains('glance')));
      await settle();
      expect(phone.transport.published.last, isNot(contains('glance')));
      final before = phone.transport.published.length;
      await AppSettings.personalNotificationPreviews.setItem(false);
      await phone.bridge.rulesChanged();
      expect(phone.transport.published, hasLength(before + 1));
      final without = phone.transport.published.last;
      expect((without['glance'], without['hidden']), (false, false));
      // The app on the watch still shows its chats.
      expect(without['chats'], hasLength(1));
      expect((await phone.ok('inbox'))['glance'], isFalse);
      await AppSettings.personalNotificationPreviews.setItem(true);
      await phone.bridge.rulesChanged();
      expect(phone.transport.published, hasLength(before + 2));
      expect(phone.transport.published.last, isNot(contains('glance')));
    });

    test('a sign-out and another account always change it, also when it '
        'showed nothing before', () async {
      phone.appLock = true;
      await phone.ok('hello', secure: false);
      await settle();
      final before = phone.transport.published.single;
      expect((before['hidden'], before['unread']), (true, 0));
      expect(before['account'], phone.account);

      final other = await phone.signIn('second');
      phone.active = other;
      await phone.bridge.rulesChanged();
      expect(phone.transport.published, hasLength(2));
      final switched = phone.transport.published.last;
      expect((switched['hidden'], switched['unread']), (true, 0));
      expect(switched['account'], phone.account);
      expect(switched['account'], isNot(before['account']));
      expect(switched, isNot(contains('signedOut')));

      phone.active = null;
      await phone.bridge.rulesChanged();
      phone.transport.published.clear();
      phone.client.signOut();
      other.signOut();
      await settle();
      expect(phone.transport.published.last, {
        'hidden': true,
        'signedOut': true,
        'updatedAt': isA<int>(),
      });
      expect(phone.bridge.listening, isFalse);

      // Told once, also by the next process.
      final count = phone.transport.published.length;
      await phone.restart();
      await phone.bridge.refresh();
      expect(phone.transport.published, hasLength(count));
    });

    test('its time never goes back, whatever the clock does', () async {
      // The clock was an hour ahead when the process before published.
      final ahead = DateTime.now().add(const Duration(hours: 1));
      await AppSettings.personalWatchUpdatedAt.setItem(
        ahead.millisecondsSinceEpoch,
      );
      await phone.ok('hello', secure: false);
      await settle();
      var last = ahead.millisecondsSinceEpoch;
      void later(Map<String, dynamic> inbox) {
        expect(inbox['updatedAt'], greaterThan(last));
        last = inbox['updatedAt'] as int;
      }

      later(phone.transport.published.single);
      later(await phone.ok('inbox', secure: false));
      room.last(r'$new', 'Something new', minute: 55);
      await phone.bridge.refresh();
      later(phone.transport.published.last);
      await phone.restart();
      later(await phone.ok('inbox', secure: false));
      phone.appLock = true;
      await phone.bridge.rulesChanged();
      expect(phone.transport.published.last['hidden'], isTrue);
      later(phone.transport.published.last);
      later(await phone.ok('inbox', secure: false));
    });

    test('the time of a list with chats is stored before a watch sees it; '
        'hiding waits for no store', () async {
      phone.phone.timeGate = Completer<void>();
      var answered = false;
      final answer = phone.ok('inbox', secure: false).whenComplete(() {
        answered = true;
      });
      await until(() => phone.phone.timesStored > 0);
      await settle();
      expect(answered, isFalse);
      expect(phone.transport.published, isEmpty);
      phone.appLock = true;
      await phone.bridge.rulesChanged();
      expect(phone.transport.published.single['hidden'], isTrue);
      phone.phone.timeGate!.complete();
      expect((await answer)['hidden'], isTrue);
    });

    test('while that time cannot be stored the chats stay on the phone, but '
        'they are hidden all the same', () async {
      phone.phone.timeFails = true;
      expect(await phone.error('inbox', secure: false), 'not_ready');
      await settle();
      expect(phone.transport.published, isEmpty);
      phone.appLock = true;
      await phone.bridge.rulesChanged();
      final hidden = phone.transport.published.single;
      expect(hidden['hidden'], isTrue);
      phone.phone.timeFails = false;
      phone.appLock = false;
      await phone.bridge.rulesChanged();
      final shown = phone.transport.published.last;
      expect(jsonEncode(shown), contains(_secret));
      expect(shown['updatedAt'], greaterThan(hidden['updatedAt'] as int));
    });

    test('most lists need no write for their time, and it does not run ahead '
        'however often a process starts', () async {
      await phone.ok('inbox');
      await settle();
      room.last(r'$new', 'Something new', minute: 55);
      await phone.bridge.refresh();
      await phone.ok('inbox');
      expect(phone.transport.published, hasLength(2));
      expect(phone.phone.timesStored, 1);
      for (var process = 0; process < 5; process++) {
        final before = AppSettings.personalWatchUpdatedAt.value;
        await phone.restart();
        final time = (await phone.ok('inbox'))['updatedAt'] as int;
        expect(time, greaterThan(before));
        final ahead = time - DateTime.now().millisecondsSinceEpoch;
        expect(ahead, lessThan(const Duration(minutes: 6).inMilliseconds));
      }
    });

    test('the chats of an account that was left go before those of the other '
        'one are read, also when that fails', () async {
      await phone.ok('hello');
      await settle();
      expect(jsonEncode(phone.transport.published.single), contains(_secret));
      final second = await phone.signIn('second');
      WatchRoom(second, room.id).last(r'$there', 'Other chat');
      final reading = phone.phone.loadGate = Completer<void>();
      phone.phone.loadFailure = StateError('Fictional storage failure');
      phone.active = second;
      final changing = phone.bridge.rulesChanged();
      await until(() => phone.transport.published.length > 1);
      void empty() {
        final left = phone.transport.published.last;
        expect(left['account'], phone.account);
        expect((left['hidden'], left['unread']), (true, 0));
        expect(left['chats'], isEmpty);
        expect(phone.transport.urgent.last, isTrue);
      }

      empty();
      reading.complete();
      await changing;
      await settle();
      expect(phone.transport.published, hasLength(2));
      empty();
      phone.phone.loadFailure = null;
      await phone.bridge.rulesChanged();
      expect(phone.transport.published, hasLength(3));
      expect(preview(), 'Other chat');
      expect(phone.transport.urgent.last, isTrue);
    });

    test('the chats of an account that was left do not stay, even with no '
        'watch connected', () async {
      await phone.ok('hello');
      await settle();
      expect(jsonEncode(phone.transport.published.last), contains(_secret));
      phone.active = await phone.signIn('second');
      phone.transport.connected = const [];
      await phone.bridge.rulesChanged();
      final left = phone.transport.published.last;
      expect(left['hidden'], isTrue);
      expect(left['chats'], isEmpty);
      expect(left['account'], phone.account);
      final count = phone.transport.published.length;
      await phone.bridge.rulesChanged();
      expect(phone.transport.published, hasLength(count));
    });

    test('while the accounts open, what is there stays; an app lock hides '
        'it all the same', () async {
      await phone.ok('hello', secure: false);
      await settle();
      final before = phone.transport.published.length;
      phone.client.loggedIn = false;
      await phone.bridge.rulesChanged();
      expect(phone.transport.published, hasLength(before));
      phone.appLock = true;
      await phone.bridge.rulesChanged();
      final hidden = phone.transport.published.last;
      expect(hidden['hidden'], isTrue);
      expect(hidden['chats'], isEmpty);
      // Not a sign-out: the watch must not delete anything.
      expect(hidden['account'], phone.account);
      expect(hidden, isNot(contains('signedOut')));
    });

    test('switching the feature off and signing out hide it, also with no '
        'watch connected', () async {
      await phone.ok('inbox');
      await settle();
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
      phone.client.signOut();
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

    test('activity status alone tells the watch nothing', () async {
      await phone.ok('hello');
      await settle();
      expect(phone.transport.published, hasLength(1));
      SyncUpdate accountData(String type) => SyncUpdate(
        nextBatch: type,
        rooms: RoomsUpdate(
          join: {
            room.id: JoinedRoomUpdate(
              accountData: [BasicEvent(type: type, content: const {})],
            ),
          },
        ),
      );
      room.last(r'$quiet', 'Seen with the next real change', minute: 52);
      phone.client.onSync.add(accountData('com.chatloom.presence'));
      await Future<void>.delayed(const Duration(milliseconds: 2500));
      expect(phone.transport.published, hasLength(1));
      phone.client.onSync.add(accountData('m.tag'));
      await Future<void>.delayed(const Duration(milliseconds: 2500));
      expect(phone.transport.published, hasLength(2));
    });

    test('a push refreshes it before the process may stop', () async {
      WatchBridge.debugInstance = phone.bridge;
      await phone.ok('hello');
      await settle();
      room.last(r'$push', 'Pushed', minute: 56);
      await WatchBridge.pushHandled();
      expect(preview(), 'Pushed');
    });

    test('a change of what may be seen goes out at once and wakes the '
        'watch', () async {
      await publishEvery(const Duration(minutes: 1));
      await phone.ok('hello', secure: false);
      await settle();
      expect(phone.transport.published, hasLength(1));

      Future<Map<String, dynamic>> after(
        Future<Object?> Function() change, {
        int lists = 1,
      }) async {
        final before = phone.transport.published.length;
        await change();
        await phone.bridge.rulesChanged();
        expect(phone.transport.published, hasLength(before + lists));
        return phone.transport.published.last;
      }

      final locked = await after(() async => phone.appLock = true);
      expect(locked['hidden'], isTrue);
      final open = await after(() async => phone.appLock = false);
      expect(open['hidden'], isFalse);
      final number = await after(
        () => AppSettings.personalNotificationPreviews.setItem(false),
      );
      expect(number['glance'], isFalse);
      final second = await phone.signIn('second');
      // The old chats go first, then those of the other account come.
      final other = await after(() async => phone.active = second, lists: 2);
      expect(other['hidden'], isFalse);
      expect(other['account'], phone.account);
      expect(other['account'], isNot(number['account']));
      final off = await after(
        () => AppSettings.personalWatchEnabled.setItem(false),
      );
      expect((off['hidden'], off['unread']), (true, 0));
      final nobody = await after(() async {
        phone.client.signOut();
        second.signOut();
        return null;
      });
      expect(nobody, isNot(contains('account')));
      expect(phone.transport.urgent, everyElement(isTrue));
    });

    test('a sign-out with the feature off takes the account away', () async {
      WatchBridge.debugInstance = phone.bridge;
      await phone.ok('hello');
      await settle();
      await AppSettings.personalWatchEnabled.setItem(false);
      await phone.bridge.rulesChanged();
      expect(phone.transport.published.last['account'], phone.account);
      expect(phone.transport.published.last, isNot(contains('signedOut')));
      // As the app does: the client goes first, then its registered name.
      phone.client.loggedIn = false;
      phone.clients.clear();
      await AppSettings.store.setStringList(ClientManager.clientNamespace, []);
      WatchBridge.accountChanged();
      await settle();
      expect(phone.transport.published.last, isNot(contains('account')));
      expect(phone.transport.published.last['signedOut'], isTrue);
      expect(phone.transport.urgent.last, isTrue);
    });

    test('changes within a minute are kept, and the last one goes out when it '
        'ends; a hide does not wait and nothing older follows it', () async {
      await publishEvery(const Duration(seconds: 2));
      await phone.ok('hello', secure: false);
      await settle();
      for (var i = 0; i < 3; i++) {
        room.last('\$minute-$i', 'Change $i', minute: 50 + i);
        phone.client.onSync.add(sync(room));
        await phone.bridge.refresh();
      }
      expect(phone.transport.published, hasLength(1));
      await Future<void>.delayed(const Duration(milliseconds: 2600));
      expect(phone.transport.published, hasLength(2));
      expect(preview(), 'Change 2');

      room.last(r'$late', 'Too late', minute: 57);
      await phone.bridge.refresh();
      expect(phone.transport.published, hasLength(2));
      phone.appLock = true;
      await phone.bridge.rulesChanged();
      expect(phone.transport.published, hasLength(3));
      expect(phone.transport.published.last['hidden'], isTrue);

      // Another number may wait, but still wakes the watch: sent the slow
      // way it could take the place of the one that hides.
      room.notificationCount = 1;
      await phone.bridge.refresh();
      expect(phone.transport.published, hasLength(3));
      await Future<void>.delayed(const Duration(milliseconds: 2600));
      expect(phone.transport.published, hasLength(4));
      expect(
        (
          phone.transport.published.last['hidden'],
          phone.transport.published.last['unread'],
        ),
        (true, 1),
      );
      expect(phone.transport.urgent, everyElement(isTrue));
      expect(
        jsonEncode(phone.transport.published),
        isNot(contains('Too late')),
      );
    });

    test('what was computed before a hide is never sent after it', () async {
      await phone.ok('hello', secure: false);
      await settle();
      await AppSettings.hideRedactedEvents.setItem(true);
      final gone = room.last(r'$gone', 'Deleted', minute: 55);
      MessageDeletions.debugMarkDeleting(gone);
      addTearDown(() => MessageDeletions.debugReset(phone.client));
      phone.client.fixtures.events.add(room.message(r'$old', 'Before'));
      // The preview is the message before it, which the store has to give.
      final reading = Completer<void>(), read = Completer<void>();
      var readings = 0;
      phone.client.fixtures.onRead = () {
        readings++;
        if (!reading.isCompleted) reading.complete();
        return read.future;
      };
      final publishing = phone.bridge.refresh();
      await reading.future;
      phone.appLock = true;
      // Ahead of what is still being read, however long that takes.
      await phone.bridge.rulesChanged();
      expect(phone.transport.published, hasLength(2));
      expect(phone.transport.published.last['hidden'], isTrue);
      expect(phone.transport.urgent.last, isTrue);
      read.complete();
      await publishing;
      await settle();
      expect(phone.transport.published, hasLength(2));

      phone.appLock = false;
      await phone.bridge.rulesChanged();
      expect(preview(), 'Before');
      // A look that finds nothing new leaves the store alone.
      readings = 0;
      await phone.bridge.refresh();
      expect(readings, 0);
      expect(phone.transport.published, hasLength(3));
    });

    test('before the process may stop the next turn is used, then the slow '
        'way; the watch still hears the last state later', () async {
      await publishEvery(const Duration(seconds: 2));
      await phone.ok('hello');
      await settle();
      // The first one replaces something unknown and is never followed by a
      // slow one.
      await Future<void>.delayed(const Duration(milliseconds: 2100));
      for (var i = 0; i < 3; i++) {
        room.last('\$push-$i', 'Push $i', minute: 50 + i);
        await WatchBridge.pushHandled();
      }
      expect(phone.transport.urgent, [true, true, true, false]);
      expect(preview(), 'Push 2');
      await WatchBridge.pushHandled();
      expect(phone.transport.published, hasLength(4));
      await Future<void>.delayed(const Duration(milliseconds: 4400));
      expect(phone.transport.urgent, [true, true, true, false, true]);
      expect(preview(), 'Push 2');
    });

    test('leaving the app sends what was waiting', () async {
      await publishEvery(const Duration(minutes: 1));
      await phone.ok('hello');
      await settle();
      WatchBridge.appLeft();
      await settle();
      room.last(r'$read', 'While reading', minute: 55);
      await phone.bridge.refresh();
      expect(phone.transport.published, hasLength(1));
      WatchBridge.appLeft();
      await settle();
      expect(phone.transport.published, hasLength(2));
      expect(preview(), 'While reading');
    });

    test('a change that no glance shows does not wake the watch', () async {
      WatchRoom other(String name, int minute) =>
          WatchRoom(phone.client, '!$name:example.invalid', title: name)
            ..last('\$$name', name, minute: minute);
      final quiet = other('quiet', 58), timed = other('timed', 57);
      phone.personal.values['org:${quiet.id}'] = {'muted': true};
      timed.state('com.beeper.disappearing_timer', {
        'type': 'after_read',
        'timer': 60000,
      });
      for (final (index, name) in ['ada', 'ben'].indexed) {
        other(name, 50 + index);
      }
      await phone.ok('hello');
      await settle();
      expect(phone.transport.urgent, [true]);

      Future<bool> wakes(void Function() change) async {
        final before = phone.transport.published.length;
        change();
        await phone.bridge.refresh();
        expect(phone.transport.published, hasLength(before + 1));
        return phone.transport.urgent.last;
      }

      expect(await wakes(() => quiet.last(r'$q', 'q', minute: 59)), isFalse);
      expect(await wakes(() => timed.last(r'$t', 't', minute: 58)), isFalse);
      // The third chat of a tile with two.
      expect(await wakes(() => room.last(r'$f', 'f', minute: 41)), isFalse);
      expect(await wakes(() => room.last(r'$g', 'g', minute: 56)), isTrue);
      expect(await wakes(() => quiet.notificationCount = 1), isTrue);
    });

    test('a new process publishes a change, not the same again', () async {
      await phone.ok('hello', secure: false);
      await settle();
      expect(phone.transport.published, hasLength(1));
      final record = AppSettings.personalWatchPublished.value;
      expect(record, isNotEmpty);
      expect(record, isNot(contains(_secret)));
      expect(record, isNot(contains('Anna')));
      await phone.restart();
      await phone.bridge.refresh();
      expect(phone.transport.published, hasLength(1));
      room.last(r'$new', 'Something new', minute: 55);
      await phone.restart();
      await phone.bridge.refresh();
      expect(phone.transport.published, hasLength(2));
      phone.appLock = true;
      await phone.restart();
      await phone.bridge.refresh();
      expect(phone.transport.published.last['hidden'], isTrue);
      expect(phone.transport.urgent, everyElement(isTrue));
    });

    test('a hide that could not be sent is tried again', () async {
      await publishEvery(const Duration(milliseconds: 800));
      await phone.ok('hello', secure: false);
      await settle();
      phone.transport.publishFailure = StateError('No Play services');
      phone.appLock = true;
      await phone.bridge.rulesChanged();
      expect(phone.transport.published, hasLength(1));
      // Not even the next process may take it for done.
      expect(AppSettings.personalWatchPublished.value, isEmpty);
      phone.transport.publishFailure = null;
      await Future<void>.delayed(const Duration(milliseconds: 700));
      expect(phone.transport.published, hasLength(2));
      expect(phone.transport.published.last['hidden'], isTrue);
      expect(phone.transport.urgent.last, isTrue);
    });

    test('a hide does not wait for a list on its way, nor for the question '
        'which watches there are', () async {
      await phone.ok('hello', secure: false);
      await settle();
      phone.transport.publishGate = Completer<void>();
      room.last(r'$new', 'Something new', minute: 55);
      unawaited(phone.bridge.refresh());
      await until(() => phone.transport.publishGate == null);
      expect(phone.transport.published, hasLength(1));

      phone.transport.nodeGate = Completer<void>();
      final asked = phone.transport.nodeCalls;
      phone.appLock = true;
      await phone.bridge.rulesChanged();
      expect(phone.transport.published, hasLength(2));
      expect(phone.transport.published.last['hidden'], isTrue);
      expect(phone.transport.nodeCalls, asked);
    });

    test('an ordinary list is given up after five retries, a hide '
        'never', () async {
      await phone.ok('hello', secure: false);
      await settle();
      phone.transport.publishFailure = StateError('No Play services');
      var before = phone.transport.publishCalls;
      room.last(r'$new', 'Something new', minute: 55);
      await phone.bridge.refresh();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(phone.transport.publishCalls, before + 6);

      phone.appLock = true;
      before = phone.transport.publishCalls;
      await phone.bridge.rulesChanged();
      await until(() => phone.transport.publishCalls == before + 6);
      phone.transport.publishFailure = null;
      await until(() => phone.transport.published.length > 1);
      expect(phone.transport.publishCalls, before + 7);
      expect(phone.transport.published.last['hidden'], isTrue);
      await settle();
      expect(phone.transport.publishCalls, before + 7);
    });

    test('the next process begins with a hide that is owed, before any chat '
        'is read', () async {
      room.notificationCount = 1;
      await phone.ok('hello', secure: false);
      await settle();
      phone.transport.publishFailure = StateError('No Play services');
      phone.appLock = true;
      await phone.bridge.rulesChanged();
      phone.transport.publishFailure = null;
      expect(phone.transport.published, hasLength(1));

      final gate = phone.phone.loadGate = Completer<void>();
      final starting = phone.restart();
      await until(() => phone.transport.published.length > 1);
      expect(phone.transport.published.last['hidden'], isTrue);
      expect(phone.transport.published.last['account'], phone.account);
      expect(phone.transport.readyCalls, 1, reason: 'still starting');
      // The number follows once it is known.
      gate.complete();
      await starting;
      await until(() => phone.transport.published.last['unread'] == 1);
      expect(phone.transport.published.last['hidden'], isTrue);
      expect(phone.transport.published, hasLength(3));
    });

    test('files on their way are refused at once when they may not leave any '
        'more', () async {
      WatchBridge.debugInstance = phone.bridge;
      // Neither a slow nor an old native side holds anything up.
      phone.transport.revokeFailure = StateError('Unknown method');
      await phone.ok('hello');
      await settle();
      expect(phone.transport.revoked, 0);

      phone.appLock = true;
      WatchBridge.lockChanged(set: true);
      expect(phone.transport.revoked, 1, reason: 'before anything is read');
      // One that lost its screen lock.
      await phone.ok('hello', secure: false);
      expect(phone.transport.revoked, 2);
      phone.appLock = false;
      WatchBridge.lockChanged(set: false);
      // Quick replies, or previews in notifications.
      WatchBridge.settingsChanged();
      expect(phone.transport.revoked, 2);

      final second = phone.active = await phone.signIn('second');
      WatchBridge.accountChanged();
      expect(phone.transport.revoked, 3);
      // Every new app surface names the account it shows.
      WatchBridge.accountChanged();
      expect(phone.transport.revoked, 3);

      await AppSettings.personalWatchEnabled.setItem(false);
      WatchBridge.settingsChanged();
      expect(phone.transport.revoked, 4);
      await AppSettings.personalWatchEnabled.setItem(true);
      WatchBridge.settingsChanged();
      expect(phone.transport.revoked, 4);

      second.signOut();
      await settle();
      expect(phone.transport.revoked, greaterThan(4));
    });
  });

  group('live changes', () {
    /// Past what a subscription sets off itself and past the pause between
    /// two inbox events.
    Future<void> quiet() async {
      await Future<void>.delayed(const Duration(milliseconds: 700));
      if (phone.transport.events.any((e) => e.event['type'] == 'inbox')) {
        await Future<void>.delayed(const Duration(seconds: 2));
      }
      phone.transport.events.clear();
    }

    Iterable<Object?> types() =>
        phone.transport.events.map((e) => e.event['type']);

    test('go to the watches that asked, for what they show', () async {
      final other = WatchRoom(phone.client, '!other:example.invalid')
        ..last(r'$other', 'Other');
      await phone.ok('subscribe', params: {'chatId': chatId});
      await phone.ok('subscribe', node: 'watch-2');
      expect(phone.phone.catchUps, 1, reason: 'one catch-up for both');
      await quiet();

      phone.client.onSync.add(sync(other));
      phone.client.onSync.add(sync(room, typing: true));
      await Future<void>.delayed(const Duration(milliseconds: 700));
      expect(phone.transport.events, hasLength(1));
      expect(phone.transport.events.single.event, {'v': 1, 'type': 'inbox'});
      expect(phone.transport.events.single.nodes, ['watch-2']);

      await quiet();
      phone.client.onSync
        ..add(sync(room))
        ..add(sync(room));
      await Future<void>.delayed(const Duration(milliseconds: 700));
      expect(types().toSet(), {'chat', 'inbox'});
      expect(phone.transport.events, hasLength(2), reason: 'coalesced');
    });

    test('the inbox at most every two seconds, always with the last change; '
        'an open chat without a pause', () async {
      await phone.ok('subscribe', params: {'chatId': chatId});
      await phone.ok('subscribe', node: 'watch-2');
      await quiet();
      int inbox() => types().where((type) => type == 'inbox').length;

      phone.client.onSync.add(sync(room));
      await Future<void>.delayed(const Duration(milliseconds: 700));
      expect(inbox(), 1);
      // About 1.2 s of changes, all before the pause is over.
      for (var i = 0; i < 6; i++) {
        phone.client.onSync.add(sync(room));
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      expect(inbox(), 1);
      expect(
        types().where((type) => type == 'chat').length,
        greaterThanOrEqualTo(2),
      );
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      expect(inbox(), 2);
      await Future<void>.delayed(const Duration(milliseconds: 2200));
      expect(inbox(), 2, reason: 'nothing changed since');
    });

    test('a revision tells a watch what it missed', () async {
      final other = WatchRoom(phone.client, '!other:example.invalid')
        ..last(r'$other', 'Other');
      Future<Map<String, dynamic>> thread([String? before]) => phone.ok(
        'messages',
        params: {'chatId': chatId, 'limit': 1, 'before': ?before},
      );
      Future<Object?> revision([String? chat]) async =>
          (await phone.ok('subscribe', params: {'chatId': ?chat}))['rev'];
      Future<void> receive(SyncUpdate update) {
        phone.client.onSync.add(update);
        return Future<void>.delayed(const Duration(milliseconds: 5));
      }

      room.last(r'$newer', 'Newer', minute: 55);
      await phone.ok('hello');
      await Future<void>.delayed(const Duration(milliseconds: 60));
      final opened = await thread();
      final chat = opened['rev'], list = (await phone.ok('inbox'))['rev'];
      expect([chat, list], everyElement(isA<String>()));
      expect((await revision(chatId), await revision()), (chat, list));
      // An older page says nothing about the newest messages.
      final cursor = opened['cursor'] as String;
      expect(await thread(cursor), isNot(contains('rev')));

      await receive(sync(room, typing: true));
      expect((await revision(chatId), await revision()), (chat, list));
      await receive(sync(other));
      expect(await revision(chatId), chat);
      expect(await revision(), isNot(list));
      await receive(sync(room));
      expect(await revision(chatId), isNot(chat));

      // What changes while the messages are read may be missing in them.
      room.onTimeline = () => receive(sync(room));
      final during = (await thread())['rev'];
      expect(await revision(chatId), isNot(during));
      final after = (await thread())['rev'];
      expect(await revision(chatId), after);

      // Nobody has counted while no process ran.
      await phone.restart();
      expect((await thread())['rev'], isNot(after));

      phone.appLock = true;
      expect(await phone.ok('inbox', secure: false), isNot(contains('rev')));
    });

    test('are held back from the moment the app lock is set', () async {
      await phone.ok('subscribe', secure: false);
      await phone.ok('subscribe', node: 'watch-2');
      await quiet();
      phone.client.onSync.add(sync(room));
      // Nobody has told the bridge yet.
      phone.appLock = true;
      await Future<void>.delayed(const Duration(milliseconds: 700));
      expect(phone.transport.events.single.nodes, ['watch-2']);
    });

    test('stop with the account they belong to', () async {
      await phone.ok('subscribe', params: {'chatId': chatId});
      await Future<void>.delayed(const Duration(milliseconds: 700));
      phone.active = await phone.signIn('second');
      await phone.bridge.rulesChanged();
      phone.transport.events.clear();
      phone.client.onSync.add(sync(room));
      phone.active!.onSync.add(sync(room));
      await Future<void>.delayed(const Duration(milliseconds: 700));
      expect(phone.transport.events, isEmpty);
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
