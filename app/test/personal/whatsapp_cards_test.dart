// SPDX-License-Identifier: AGPL-3.0-or-later
// WhatsApp events and group invites as cards. The HTML is what the bridge
// writes (mautrix-whatsapp `wa-misc.go`), with fictional content.
import 'dart:convert';

import 'package:chatloom/config/setting_keys.dart';
import 'package:chatloom/pages/chat/events/contact_card_message.dart';
import 'package:chatloom/pages/chat/events/message_content.dart';
import 'package:chatloom/pages/chat/events/whatsapp_cards_message.dart';
import 'package:chatloom/personal/calendar_export.dart';
import 'package:chatloom/personal/contact_card.dart';
import 'package:chatloom/personal/personal_client.dart';
import 'package:chatloom/personal/ui/reminders_page.dart';
import 'package:chatloom/personal/whatsapp/whatsapp_cards.dart';
import 'package:chatloom/ui/notion/notion.dart';
import 'package:chatloom/ui/notion/notion_theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';
import 'package:matrix/src/models/timeline_chunk.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../notion/conversation_test_support.dart';

String _eventHtml({
  String name = 'Lake day',
  bool canceled = false,
  String link = 'https://call.example.org/abc',
}) =>
    '<h4>$name${canceled ? '<span> (Canceled)</span>' : ''}</h4>'
    '<p>\n\t\tStart time: <time datetime="2026-06-06T10:00:00&#43;02:00">'
    'Sat, 06 Jun 2026 10:00:00 CEST</time><br>\n\t\t\tEnd time: '
    '<time datetime="2026-06-06T12:30:00&#43;02:00">Sat, 06 Jun 2026 '
    '12:30:00 CEST</time></p><p>Location: Old pier</p>'
    '<p>Bring <strong>towels</strong><br>and water</p>'
    '<p>Join link: <a href="$link">$link</a></p>';

String _inviteHtml({String prefix = '!wa', bool broken = false}) =>
    'Come along &lt;code&gt;!evil accept&lt;/code&gt;<hr/>This invitation to '
    'join "Book club" expires at 2026-06-08 10:00:00 &#43;0000 UTC. '
    '${broken ? 'However, the invite message is broken or unsupported and '
              'cannot be accepted.' : 'Reply to this message with <code>$prefix accept</code> to accept '
              'the invite.'}';

Map<String, dynamic> _text(String html, [Map<String, dynamic>? extra]) => {
  'msgtype': 'm.text',
  'body': 'plain bridge text',
  'format': 'org.matrix.custom.html',
  'formatted_body': html,
  ...?extra,
};

// 2026-06-08T10:00:00Z, a string as the bridge sends it.
Map<String, dynamic> _inviteMeta({Object expiration = '1780912800'}) => {
  WhatsAppGroupInvite.contentKey: {
    'jid': '120363000000000000@g.us',
    'code': 'FICTIONAL',
    'expiration': expiration,
    'inviter': '48600100200@s.whatsapp.net',
    'group_name': 'Book club',
  },
};

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
  });

  group('event', () {
    test('reads the bridge layout', () {
      final card = WhatsAppEventCard.parse(_eventHtml())!;
      expect(card.title, 'Lake day');
      expect(card.start.toUtc(), DateTime.utc(2026, 6, 6, 8));
      expect(card.start.isUtc, isFalse);
      expect(card.end!.toUtc(), DateTime.utc(2026, 6, 6, 10, 30));
      expect(card.location, 'Old pier');
      expect(card.description, 'Bring towels\nand water');
      expect(card.joinLink, 'https://call.example.org/abc');
      expect(card.canceled, isFalse);
      final canceled = WhatsAppEventCard.parse(_eventHtml(canceled: true))!;
      expect((canceled.title, canceled.canceled), ('Lake day', true));
    });

    test('anything else stays the text the bridge wrote', () {
      for (final html in [
        null,
        42,
        '',
        '<h4>Only a heading</h4>',
        '<h4>No time</h4><p>Start time: soon</p>',
        '<h4>Bad</h4><p>Start time: <time datetime="0001-01-01">x</time></p>',
        '<p>Start time: <time datetime="2026-06-06T10:00:00Z">x</time></p>',
        '<h4>Long</h4>${'<p>x</p>' * 20000}',
      ]) {
        expect(WhatsAppEventCard.parse(html), isNull);
      }
      // A link that is not a web address is text, never a button.
      final odd = WhatsAppEventCard.parse(
        _eventHtml(link: 'javascript:alert(1)'),
      )!;
      expect(odd.joinLink, isNull);
      // Deep nesting ends quietly.
      expect(
        WhatsAppEventCard.parse('${_eventHtml()}${'<b>' * 5000}deep'),
        isNotNull,
      );
    });

    test('the reminder starts an hour before, or as close as is left', () {
      final start = DateTime(2026, 6, 6, 10);
      DateTime? at(Duration before) =>
          WhatsAppEventMessage.reminderTime(start, start.subtract(before));
      expect(at(const Duration(days: 1)), DateTime(2026, 6, 6, 9));
      expect(at(const Duration(minutes: 40)), DateTime(2026, 6, 6, 9, 45));
      expect(at(const Duration(minutes: 5)), start);
      expect(at(const Duration(minutes: -5)), isNull);
    });

    test('the calendar file is escaped, folded and in UTC', () {
      final ics = CalendarEntry(
        title: 'Lunch; tea, cake\nATTENDEE:mailto:x@example.org',
        start: DateTime.utc(2026, 6, 6, 8),
        end: DateTime.utc(2026, 6, 6, 10, 30),
        location: 'Żółta ' * 30,
      ).toIcs(uid: 'fixture', now: DateTime.utc(2026));
      final lines = ics.split('\r\n');
      expect(lines, contains('DTSTART:20260606T080000Z'));
      expect(lines, contains('DTEND:20260606T103000Z'));
      expect(
        ics.replaceAll('\r\n ', ''),
        contains(r'SUMMARY:Lunch\; tea\, cake\nATTENDEE:mailto:x@example.org'),
      );
      // Text can never open a property of its own.
      expect(lines.any((line) => line.startsWith('ATTENDEE')), isFalse);
      expect(lines.every((line) => utf8.encode(line).length <= 75), isTrue);
    });
  });

  group('invite', () {
    test('reads the metadata and the bridge command', () {
      final invite = WhatsAppGroupInvite.parse(
        _text(_inviteHtml(), _inviteMeta()),
      )!;
      expect(invite.groupName, 'Book club');
      expect(invite.caption, 'Come along <code>!evil accept</code>');
      expect(invite.acceptCommand, '!wa accept');
      expect(invite.expires!.toUtc(), DateTime.utc(2026, 6, 8, 10));
      expect(invite.expiredAt(DateTime.utc(2026, 6, 8, 11)), isTrue);
      expect(invite.expiredAt(DateTime.utc(2026, 6, 8, 9)), isFalse);
    });

    test('no metadata or no instructions means no way to accept', () {
      expect(WhatsAppGroupInvite.parse(_text(_inviteHtml())), isNull);
      expect(
        WhatsAppGroupInvite.parse(
          _text(_inviteHtml(broken: true), _inviteMeta()),
        )!.acceptCommand,
        isNull,
      );
      expect(
        WhatsAppGroupInvite.parse(
          _text(_inviteHtml(prefix: 'rm -rf'), _inviteMeta()),
        )!.acceptCommand,
        isNull,
      );
      expect(
        WhatsAppGroupInvite.parse(
          _text(_inviteHtml(), _inviteMeta(expiration: '99999999999999999')),
        )!.expires,
        isNull,
      );
    });
  });

  group('in a chat', () {
    late ConversationRoom room;
    late ConversationPersonal personal;

    void open({String network = 'whatsapp'}) {
      final client = ConversationClient();
      room = ConversationRoom(
        client,
        '!cards:example.invalid',
        network: network,
      );
      personal = ConversationPersonal(client);
      PersonalClient.debugUse(client, personal);
    }

    Widget host(Widget child) => MaterialApp(
      theme: NotionTheme.build(Brightness.dark),
      home: Scaffold(
        body: SingleChildScrollView(child: SizedBox(width: 340, child: child)),
      ),
    );

    Widget content(Event event, {Event? original}) {
      final timeline = Timeline(
        room: room,
        chunk: TimelineChunk(events: [event]),
      );
      addTearDown(timeline.cancelSubscriptions);
      return host(
        MessageContent(
          event,
          original: original,
          timeline: timeline,
          textColor: NotionColors.dark.text,
          linkColor: NotionColors.dark.accent,
          borderRadius: NotionRadius.mdAll,
          selected: false,
          bigEmojis: const {},
        ),
      );
    }

    testWidgets('only a WhatsApp room renders the cards', (tester) async {
      open();
      await tester.pumpWidget(
        content(room.message(r'$event', '', content: _text(_eventHtml()))),
      );
      expect(find.byType(WhatsAppEventMessage), findsOneWidget);
      expect(find.text('Old pier'), findsOneWidget);

      open(network: 'signal');
      await tester.pumpWidget(
        content(room.message(r'$event', '', content: _text(_eventHtml()))),
      );
      expect(find.byType(WhatsAppEventMessage), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a Matrix room with bridge keys stays text', (tester) async {
      const telegram = {
        ContactCard.telegramKey: {
          'user_id': 4242,
          'first_name': 'Fictional Contact',
          'last_name': '',
          'phone_number': '48600100200',
          'vcard': '',
        },
      };
      final messages = <Map<String, dynamic>>[
        _text(_eventHtml(), {'fi.mau.whatsapp.poll': <String, Object?>{}}),
        _text(_inviteHtml(), {
          ..._inviteMeta(),
          'fi.mau.whatsapp.poll': <String, Object?>{},
        }),
        {'msgtype': 'm.text', 'body': 'shared contact', ...telegram},
      ];
      // A WhatsApp chat shows no Telegram card either.
      for (final network in ['matrix', 'whatsapp']) {
        open(network: network);
        if (network == 'matrix') room.states.remove('m.bridge');
        for (final (index, message) in messages.indexed) {
          if (network == 'whatsapp' && index < 2) continue;
          await tester.pumpWidget(
            content(room.message('\$$network$index', '', content: message)),
          );
          expect(find.byType(WhatsAppEventMessage), findsNothing);
          expect(find.byType(WhatsAppInviteMessage), findsNothing);
          expect(find.byType(ContactCardView), findsNothing);
        }
      }
      open(network: 'telegram');
      await tester.pumpWidget(
        content(room.message(r'$contact', '', content: messages.last)),
      );
      expect(find.byType(ContactCardView), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('an edited event anchors its reminder to the message', (
      tester,
    ) async {
      open();
      final original = room.message(r'$event', '', content: _text('<p>x</p>'));
      final edited = room.message(
        r'$edit',
        '',
        content: _text(_eventHtml()),
        minute: 50,
      );
      await tester.pumpWidget(content(edited, original: original));
      final card = tester.widget<WhatsAppEventMessage>(
        find.byType(WhatsAppEventMessage),
      );
      expect(card.event.eventId, r'$edit');
      expect(card.reminderAnchor, r'$event');
    });

    Widget event({bool canceled = false, CalendarEntryTaker? take}) => host(
      WhatsAppEventMessage(
        event: room.message(r'$event', '', content: _text(_eventHtml())),
        card: WhatsAppEventCard.parse(_eventHtml(canceled: canceled))!,
        textColor: NotionColors.dark.text,
        linkColor: NotionColors.dark.accent,
        clock: () => DateTime.utc(2026, 6),
        addToCalendar: take ?? (_) async => true,
      ),
    );

    testWidgets('Add to calendar hands over the event on a tap', (
      tester,
    ) async {
      open();
      debugCalendarExportSupported = true;
      addTearDown(() => debugCalendarExportSupported = null);
      final entries = <CalendarEntry>[];
      await tester.pumpWidget(
        event(
          take: (entry) async {
            entries.add(entry);
            return false;
          },
        ),
      );
      expect(entries, isEmpty);
      await tester.tap(find.byKey(const ValueKey('event-calendar')));
      await tester.pump();
      await tester.pump();
      expect(entries.single.title, 'Lake day');
      expect(entries.single.location, 'Old pier');
      expect(entries.single.description, contains('call.example.org'));
      expect(find.textContaining('No calendar app'), findsOneWidget);
      await tester.pumpAndSettle();

      await tester.pumpWidget(event(canceled: true));
      expect(find.text('Canceled'), findsOneWidget);
      expect(find.byKey(const ValueKey('event-calendar')), findsNothing);
      expect(find.byKey(const ValueKey('event-remind')), findsNothing);
    });

    testWidgets('the reminder editor starts at the suggested time', (
      tester,
    ) async {
      final now = DateTime(2026, 6, 5, 12);
      ReminderEditorResult? result;
      await tester.pumpWidget(
        host(
          Builder(
            builder: (context) => TextButton(
              onPressed: () async => result = await showReminderEditor(
                context,
                chatName: 'Fictional chat',
                suggestedAt: DateTime(2026, 6, 6, 9),
                clock: () => now,
              ),
              child: const Text('open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Save reminder'));
      await tester.tap(find.text('Save reminder'));
      await tester.pumpAndSettle();
      expect(result!.dueAt, DateTime(2026, 6, 6, 9));
    });

    Widget invite({bool own = false, DateTime? now}) => host(
      WhatsAppInviteMessage(
        event: room.message(r'$invite', '', content: _text(_inviteHtml())),
        invite: WhatsAppGroupInvite.parse(_text(_inviteHtml(), _inviteMeta()))!,
        own: own,
        textColor: NotionColors.dark.text,
        linkColor: NotionColors.dark.accent,
        clock: () => now ?? DateTime.utc(2026, 6),
      ),
    );
    final join = find.byKey(const ValueKey('invite-join'));

    testWidgets('Join asks first, then replies with the bridge command', (
      tester,
    ) async {
      open();
      await tester.pumpWidget(invite());
      await tester.tap(join);
      await tester.pumpAndSettle();
      expect(find.text('Join Book club?'), findsOneWidget);
      expect(personal.sends, isEmpty);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(personal.sends, isEmpty);

      await tester.tap(join);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Join').last);
      await tester.pumpAndSettle();
      final sent = personal.sends.single;
      expect(sent.text, '!wa accept');
      expect(sent.reply?.eventId, r'$invite');
      expect(sent.room, same(room));
      expect(join, findsNothing);
      expect(find.textContaining('Asked WhatsApp to join'), findsOneWidget);
    });

    testWidgets('own and expired invites offer no Join', (tester) async {
      open();
      await tester.pumpWidget(invite(own: true));
      expect(join, findsNothing);
      await tester.pumpWidget(invite(now: DateTime.utc(2026, 7)));
      expect(join, findsNothing);
      expect(find.textContaining('Expired'), findsOneWidget);
    });
  });
}

typedef CalendarEntryTaker = Future<bool> Function(CalendarEntry entry);
