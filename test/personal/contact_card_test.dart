// SPDX-License-Identifier: AGPL-3.0-or-later
// Shared contacts: parsing what a stranger sent, the card, and "Message
// on …". Every name, number and bridge is fictional; nothing leaves the test.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:chatloom/pages/chat/events/contact_card_message.dart';
import 'package:chatloom/personal/bridge_contact_search.dart';
import 'package:chatloom/personal/contact_card.dart';
import 'package:chatloom/personal/copy_notice.dart';
import 'package:chatloom/personal/media/open_file.dart';
import 'package:chatloom/personal/ui/message_contact_sheet.dart';
import 'package:chatloom/ui/notion/notion.dart';
import 'package:chatloom/ui/notion/notion_theme.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../notion/conversation_test_support.dart';

const _anna =
    'BEGIN:VCARD\r\nVERSION:3.0\r\nN:Example;Anna;;;\r\n'
    'FN:Anna Example\r\nORG:Fictional Bakery;Sales\r\n'
    'item1.TEL;type=CELL;waid=48600100200:+48 600 100 200\r\n'
    'TEL;TYPE=WORK:600 100 201\r\n'
    'EMAIL:anna@example.org\r\n'
    'PHOTO;ENCODING=b;TYPE=JPEG:AAAA\r\n AAAA\r\nEND:VCARD\r\n';

class _Transport implements BridgeProvisioningTransport {
  _Transport({this.dmRoomId, this.logins = const ['login-1']});
  final String? dmRoomId;
  final List<String> logins;
  final requests = <(String, String)>[];
  final lookupLogins = <String?>[];

  Iterable<(String, String)> get lookups =>
      requests.where((r) => r.$2.contains('resolve_identifier'));

  @override
  Future<Object?> send(
    BridgeEndpoint bridge,
    BridgeProvisioningRequest request,
  ) async {
    requests.add((bridge.network, request.path));
    if (request.path.startsWith('/v3/resolve_identifier/')) {
      lookupLogins.add(request.query['login_id']);
    }
    return switch (request.path) {
      '/v3/whoami' => {
        'network': {'displayname': bridge.label},
        'bridge_bot': bridge.botId,
        'logins': [
          for (final id in logins)
            {
              'id': id,
              'name': 'Fictional $id',
              'state': {'state_event': 'CONNECTED'},
            },
        ],
      },
      '/v3/capabilities' => {
        'resolve_identifier': {
          'create_dm': true,
          // Instagram declares no phone lookup.
          'lookup_phone': bridge.network != 'instagram',
          'lookup_username': bridge.network == 'telegram',
        },
      },
      final path when path.startsWith('/v3/resolve_identifier/') => {
        'id': 'network-anna',
        'name': 'Anna Example',
        'dm_room_mxid': ?dmRoomId,
      },
      _ => throw const BridgeProvisioningException(
        404,
        errcode: 'M_UNRECOGNIZED',
      ),
    };
  }
}

ConversationRoom _bridged(ConversationClient client, String network) =>
    ConversationRoom(client, '!$network:example.invalid', network: network)
      ..state('m.bridge', {
        'bridgebot': '@sh-${network}bot:example.invalid',
        'protocol': {'id': network},
      }, key: 'fixture');

Widget _host(Widget child) => MaterialApp(
  theme: NotionTheme.build(Brightness.dark),
  home: Scaffold(
    body: SingleChildScrollView(child: SizedBox(width: 320, child: child)),
  ),
);

void main() {
  group('vCard', () {
    test('reads name, organization, numbers and addresses only', () {
      final card = ContactCard.parseText(_anna).single;
      expect(card.name, 'Anna Example');
      expect(card.organization, 'Fictional Bakery, Sales');
      expect(card.phones.map((p) => (p.number, p.label, p.international)), [
        ('+48 600 100 200', 'Mobile', '+48600100200'),
        // Without a country code it is shown, never looked up.
        ('600 100 201', 'Work', null),
      ]);
      expect(card.emails, ['anna@example.org']);
    });

    test('several people in one file, a missing END and vCard 2.1', () {
      final cards = ContactCard.parseText(
        '${_anna.trim()}\nBEGIN:VCARD\nVERSION:2.1\n'
        'FN;CHARSET=UTF-8;ENCODING=QUOTED-PRINTABLE:Zo=C4=99 =\nFikcyjna\n'
        'TEL;CELL:0048 600 100 202',
      );
      expect(cards.map((c) => c.name), ['Anna Example', 'Zoę Fikcyjna']);
      expect(cards.last.phones.single.label, 'Mobile');
      expect(cards.last.phones.single.international, '+48600100202');
    });

    test('hidden characters, markup and links cannot disguise a card', () {
      final card = ContactCard.parseText(
        'BEGIN:VCARD\nFN:Bank\u202E\u0000 <b>Example</b>\\n Ltd\n'
        'TEL:tel:+48 600\u202E 100 203\nTEL:javascript:alert\n'
        'URL:https://example.org/phish\nEMAIL:not an address\nEND:VCARD',
      ).single;
      expect(card.name, 'Bank <b>Example</b> Ltd');
      expect(card.phones.single.number, '+48 600 100 203');
      expect(card.emails, isEmpty);
    });

    test('size, people, numbers and lengths are bounded', () {
      expect(ContactCard.parse(Uint8List(ContactCard.maxBytes + 1)), isEmpty);
      expect(
        ContactCard.parseText('BEGIN:VCARD\nFN:A\nEND:VCARD\n' * 200).length,
        ContactCard.maxContacts,
      );
      final card = ContactCard.parseText(
        'BEGIN:VCARD\nFN:${'x' * 5000}\n'
        '${[for (var i = 0; i < 99; i++) 'TEL:+4860010${1000 + i}'].join('\n')}'
        '\nEND:VCARD',
      ).single;
      expect(card.name.length, lessThanOrEqualTo(201));
      expect(card.phones, hasLength(ContactCard.maxPhones));
      for (final junk in ['', 'hello', 'BEGIN:VCARD\nEND:VCARD', ':::;;;']) {
        expect(ContactCard.parseText(junk), isEmpty);
      }
    });

    test('only a small declared vCard counts as a contact file', () {
      Map<String, Object?> file(Object? size, String mime, String name) => {
        'msgtype': 'm.file',
        'body': name,
        'info': {'size': ?size, 'mimetype': mime},
      };
      expect(ContactCard.isFile(file(900, 'text/vcard', 'a')), isTrue);
      expect(
        ContactCard.isFile(file(900, 'application/octet-stream', 'A.VCF')),
        isTrue,
      );
      expect(ContactCard.isFile(file(null, 'text/vcard', 'a.vcf')), isFalse);
      expect(ContactCard.isFile(file(9000000, 'text/vcard', 'a.vcf')), isFalse);
      expect(ContactCard.isFile(file(900, 'text/plain', 'a.vcf')), isFalse);
    });

    test('a Telegram contact message', () {
      final card = ContactCard.fromTelegram({
        ContactCard.telegramKey: {
          'user_id': 4242,
          'first_name': 'Anna',
          'last_name': 'Example',
          'phone_number': '48600100200',
          'vcard': _anna,
        },
      })!;
      expect(card.name, 'Anna Example');
      expect(card.telegramUserId, '4242');
      expect(card.phones.map((p) => p.number), ['+48600100200', '600 100 201']);
      expect(ContactCard.fromTelegram({ContactCard.telegramKey: 'x'}), isNull);
      expect(ContactCard.fromTelegram({'body': 'hi'}), isNull);
    });

    test('a Telegram number never gets a country code it did not have', () {
      ContactCard shared(String phone, {int userId = 0, String vcard = ''}) =>
          ContactCard.fromTelegram({
            ContactCard.telegramKey: {
              'user_id': userId,
              'first_name': 'Anna',
              'last_name': '',
              'phone_number': phone,
              'vcard': vcard,
            },
          })!;
      for (final phone in ['600100200', '0048600100200']) {
        final card = shared(phone);
        expect(card.phones.single.number, phone);
        expect(card.phones.single.international, isNull);
        expect(canMessageContact(card), isFalse);
      }
      expect(shared('+48600100200').phones.single.international, isNotNull);
      expect(
        shared('48600100200', userId: 4242).phones.single.number,
        '+48600100200',
      );
      // The vCard next to it may say what the bare number does not.
      final both = shared(
        '48600100200',
        vcard: 'BEGIN:VCARD\nFN:Anna\nTEL:+48 600 100 200\nEND:VCARD',
      );
      expect(both.phones.single.international, '+48600100200');
    });

    test('the number on the card wins over a different waid', () {
      ContactPhone phone(String line) => ContactCard.parseText(
        'BEGIN:VCARD\nFN:Anna\n$line\nEND:VCARD',
      ).single.phones.single;
      expect(
        phone('TEL;waid=15550100999:+48 600 100 200').international,
        '+48600100200',
      );
      // It only completes a number without a country code.
      expect(
        phone('TEL;waid=48600100200:600 100 200').international,
        '+48600100200',
      );
      expect(phone('TEL:+44 (0)20 7946 0000').international, '+442079460000');
    });

    test(
      'a file with another name shows it and is never opened as is',
      () async {
        Map<String, Object?> file(String name) => {
          'msgtype': 'm.file',
          'body': name,
          'info': {'size': 900, 'mimetype': 'text/vcard'},
        };
        expect(ContactCard.isFile(file('invoice.html')), isTrue);
        expect(
          ContactCard.unexpectedFileName(file('invoice.html')),
          'invoice.html',
        );
        expect(ContactCard.unexpectedFileName(file('Anna.VCF')), isNull);

        final cards = ContactCard.parseText(
          '<script>fictional()</script>\n${_anna}between\n'
          'BEGIN:VCARD\nFN:Second\nEND:VCARD\n<b>after</b>',
        );
        expect(cards, hasLength(2));
        expect(cards.first.source, _anna);
        final temp = await Directory.systemTemp.createTemp('contact_copy');
        addTearDown(() => temp.delete(recursive: true));
        final copy = await createContactCopy(
          cards.last,
          await OpenedFileCopies.open(
            Directory('${temp.path}/${OpenedFileCopies.folderName}'),
            scheduleCleanup: false,
          ),
        );
        expect(copy.file.uri.pathSegments.last, 'contact.vcf');
        expect(
          await copy.file.readAsString(),
          'BEGIN:VCARD\r\nFN:Second\r\nEND:VCARD\r\n',
        );
      },
    );
  });

  testWidgets('a contact file becomes a card; a bad one stays a file', (
    tester,
  ) async {
    final room = _bridged(ConversationClient(), 'whatsapp');
    Widget file(
      String id,
      String content, {
      String name = 'Anna Example.vcf',
    }) => _host(
      ContactFileMessage(
        key: ValueKey(id),
        event: room.message(
          id,
          name,
          content: {
            'msgtype': 'm.file',
            'body': name,
            'url': 'mxc://example.invalid/fictional',
          },
        ),
        textColor: NotionColors.dark.text,
        fallback: const Text('file bubble'),
        load: (_) async => utf8.encode(content),
      ),
    );
    await tester.pumpWidget(file(r'$good', _anna));
    await tester.pumpAndSettle();
    expect(find.text('Anna Example'), findsOneWidget);
    expect(find.text('+48 600 100 200'), findsOneWidget);
    expect(find.text('file bubble'), findsNothing);
    expect(find.byKey(const ValueKey('contact-file-name')), findsNothing);

    await tester.pumpWidget(file(r'$html', _anna, name: 'invoice.html'));
    await tester.pumpAndSettle();
    expect(find.text('Anna Example'), findsOneWidget);
    expect(find.text('File: invoice.html'), findsOneWidget);

    await tester.pumpWidget(file(r'$bad', 'not a contact'));
    await tester.pumpAndSettle();
    expect(find.text('file bubble'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a number is copied as shown', (tester) async {
    debugSystemShowsClipboardOverlay = false;
    addTearDown(() => debugSystemShowsClipboardOverlay = null);
    String? copied;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = (call.arguments as Map)['text'] as String;
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await tester.pumpWidget(
      _host(
        ContactCardView(
          cards: ContactCard.parseText(_anna),
          room: _bridged(ConversationClient(), 'whatsapp'),
          textColor: NotionColors.dark.text,
        ),
      ),
    );
    await tester.tap(find.byTooltip('Copy number').first);
    await tester.pump();
    expect(copied, '+48 600 100 200');
    expect(find.text('Phone number copied'), findsOneWidget);
    await tester.pumpAndSettle();
  });

  group('Message on …', () {
    Finder row(String network, [String number = '+48600100200']) => find.byKey(
      ValueKey('message-on @sh-${network}bot:example.invalid $number'),
    );

    Future<_Transport> open(
      WidgetTester tester, {
      String? dmRoomId,
      String card = _anna,
      List<String> logins = const ['login-1'],
      String? receiver,
    }) async {
      final client = ConversationClient();
      for (final network in ['whatsapp', 'telegram', 'instagram']) {
        _bridged(client, network);
      }
      final room =
          client.getRoomById('!whatsapp:example.invalid')! as ConversationRoom;
      room.state('m.bridge', {
        'bridgebot': '@sh-whatsappbot:example.invalid',
        'protocol': {'id': 'whatsapp'},
        'channel': {'id': 'fixture', 'fi.mau.receiver': ?receiver},
      }, key: 'fixture');
      final transport = _Transport(dmRoomId: dmRoomId, logins: logins);
      final directory = BridgeDirectory(BridgeProvisioningApi(transport));
      await tester.pumpWidget(
        _host(
          Builder(
            builder: (context) => TextButton(
              onPressed: () => showMessageContact(
                context,
                room: room,
                card: ContactCard.parseText(card).single,
                directory: directory,
              ),
              child: const Text('open'),
            ),
          ),
        ),
      );
      expect(transport.requests, isEmpty);
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      return transport;
    }

    testWidgets('the contact goes only to the network that was tapped', (
      tester,
    ) async {
      final transport = await open(tester);
      // Opening asks what each bridge can do, never about the contact.
      expect(transport.lookups, isEmpty);
      expect(row('whatsapp'), findsOne);
      expect(row('telegram'), findsOne);
      expect(row('instagram'), findsNothing);

      await tester.tap(row('whatsapp'));
      await tester.pumpAndSettle();
      expect(transport.lookups.single.$1, 'whatsapp');
      expect(
        Uri.decodeComponent(transport.lookups.single.$2),
        endsWith('/+48600100200'),
      );
      // A new chat is confirmed first; Cancel creates nothing.
      expect(find.text('Start a WhatsApp chat with Anna Example?'), findsOne);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(
        transport.requests.where((r) => r.$2.contains('create_dm')),
        isEmpty,
      );
    });

    testWidgets('an existing chat opens without asking', (tester) async {
      final transport = await open(
        tester,
        dmRoomId: '!whatsapp:example.invalid',
      );
      await tester.tap(row('whatsapp'));
      await tester.pumpAndSettle();
      expect(row('whatsapp'), findsNothing);
      expect(
        transport.requests.where((r) => r.$2.contains('create_dm')),
        isEmpty,
      );
    });

    testWidgets('the number behind the card is shown before it is used', (
      tester,
    ) async {
      final transport = await open(
        tester,
        // Reads as one number, points at another; and a second number.
        card:
            'BEGIN:VCARD\nFN:Anna Example\nTEL;waid=15550100999:600 100 200\n'
            'TEL:+48 600 100 201\nEND:VCARD',
      );
      expect(row('whatsapp', '+48600100201'), findsOne);
      expect(find.text('+15550100999'), findsNWidgets(2));
      await tester.tap(row('whatsapp', '+15550100999'));
      await tester.pumpAndSettle();
      expect(
        Uri.decodeComponent(transport.lookups.single.$2),
        endsWith('/+15550100999'),
      );
      expect(find.textContaining('with +15550100999'), findsOne);
      // One account: nothing to tell apart.
      expect(find.textContaining('from your account'), findsNothing);
    });

    testWidgets('the account of the chat is used and named', (tester) async {
      final transport = await open(
        tester,
        logins: ['login-1', 'login-2'],
        receiver: 'login-2',
      );
      await tester.tap(row('whatsapp'));
      await tester.pumpAndSettle();
      expect(transport.lookupLogins, ['login-2']);
      expect(
        find.textContaining('from your account Fictional login-2'),
        findsOne,
      );
    });

    testWidgets('a chat of no single account uses and names the default', (
      tester,
    ) async {
      final transport = await open(tester, logins: ['login-1', 'login-2']);
      await tester.tap(row('whatsapp'));
      await tester.pumpAndSettle();
      expect(transport.lookupLogins, ['login-1']);
      expect(
        find.textContaining('from your account Fictional login-1'),
        findsOne,
      );
    });
  });
}
