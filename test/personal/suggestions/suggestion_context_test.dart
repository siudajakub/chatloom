// SPDX-License-Identifier: AGPL-3.0-or-later
// What a request for reply suggestions says about a chat. Fictional offline
// fixtures only.
import 'package:chatloom/personal/hidden_messages.dart';
import 'package:chatloom/personal/suggestions/suggestion_context.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:personal_core/personal_core.dart';

import '../wear/watch_test_support.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late WatchFixture phone;
  late WatchRoom room;

  setUp(() async {
    phone = await WatchFixture.create();
    room = WatchRoom(phone.client, '!anna:example.invalid');
  });

  Future<SuggestionContext> load({
    List<Room>? sources,
    Event? replyTo,
    String? threadId,
  }) => SuggestionHistory(
    personal: phone.personal,
    sources: sources ?? [room],
    threadId: threadId,
  ).load(replyTo: replyTo);

  List<String> texts(SuggestionContext context) => [
    for (final message in context.messages) message.text,
  ];

  Event media(String id, String type, {Map<String, dynamic>? more, int? at}) =>
      room.message(
        id,
        '',
        minute: at ?? 40,
        content: {
          'msgtype': type,
          'body': 'fictional-file-name.bin',
          'url': 'mxc://example.invalid/$id',
          ...?more,
        },
      );

  test('oldest first, own messages marked, in local time', () async {
    room
      ..message(r'$one', 'Coming tonight?', minute: 1)
      ..message(r'$two', 'Not sure yet', minute: 2, outgoing: true);
    final context = await load();
    expect(texts(context), ['Coming tonight?', 'Not sure yet']);
    expect([for (final m in context.messages) m.own], [false, true]);
    expect([for (final m in context.messages) m.sender], ['Anna', 'Me']);
    expect(
      context.messages.first.at,
      suggestionTime(DateTime.utc(2026, 10, 16, 16, 1)),
    );
    expect(context.group, isFalse);
    expect(context.replyTo, isNull);
    expect(context.messages.every((m) => m.isValid), isTrue);
  });

  test('media are placeholders, never a file name', () async {
    media(r'$photo', MessageTypes.Image, at: 1);
    media(
      r'$caption',
      MessageTypes.Video,
      at: 2,
      more: {'filename': 'fictional.mp4', 'body': 'Look at this'},
    );
    media(r'$file', MessageTypes.File, at: 3);
    media(
      r'$voice',
      MessageTypes.Audio,
      at: 4,
      more: {'org.matrix.msc3245.voice': <String, dynamic>{}},
    );
    expect(texts(await load()), [
      '[photo]',
      '[video] Look at this',
      '[file]',
      '[voice note]',
    ]);
  });

  test('a transcript stands for the voice note', () {
    final event = media(
      r'$voice',
      MessageTypes.Audio,
      more: {'org.matrix.msc3245.voice': <String, dynamic>{}},
    );
    expect(
      suggestionText((
        event: event,
        timeline: WatchTimeline(room, [event], []),
      ), transcript: ' Call me later '),
      '[voice note] Call me later',
    );
  });

  test('view-once, protected, deleted, hidden, undecrypted and unsent '
      'messages stay on the phone, also as a quote', () async {
    final secret = media(
      r'$once',
      MessageTypes.Image,
      at: 1,
      more: {
        instagramRavenKey: {'version': 1, 'view_mode': 0},
      },
    );
    media(
      r'$limited',
      MessageTypes.Image,
      at: 2,
      more: {
        beeperViewLimitedKey: {'type': 'view_once'},
      },
    );
    room.message(
      r'$timed',
      '',
      minute: 3,
      content: {
        'msgtype': 'm.text',
        'body': 'Gone soon',
        beeperDisappearingTimerKey: {'type': 'after_send', 'timer': 5000},
      },
    );
    room.sourceEvents.insert(
      0,
      Event(
        room: room,
        eventId: r'$encrypted',
        type: EventTypes.Encrypted,
        senderId: anna,
        originServerTs: DateTime.utc(2026, 10, 16, 16, 4),
        content: {'algorithm': 'm.megolm.v1.aes-sha2'},
      ),
    );
    room.message(
      r'$unsent',
      'Still on its way',
      minute: 5,
      outgoing: true,
      status: EventStatus.sending,
    );
    room.message(r'$hidden', 'Removed for me', minute: 6);
    await phone.personal.writeLocalRecord(PersonalHiddenMessagesStorage.key, {
      'keys': ['${room.id}\u0000\$hidden'],
    });
    room.message(
      r'$answer',
      '',
      minute: 7,
      content: {
        'msgtype': 'm.text',
        'body': 'Nice one',
        'm.relates_to': {
          'm.in_reply_to': {'event_id': secret.eventId},
        },
      },
    );
    final context = await load();
    expect(texts(context), ['Nice one']);
    expect(context.messages.single.quote, isNull);
  });

  test('a reply says what it answers, also when that is only stored', () async {
    room.message(r'$near', 'Eight or nine?', minute: 1);
    Map<String, dynamic> reply(String to, String body) => {
      'msgtype': 'm.text',
      'body': body,
      'm.relates_to': {
        'm.in_reply_to': {'event_id': to},
      },
    };
    room.message(r'$a', '', minute: 2, content: reply(r'$near', 'Nine'));
    room.message(r'$b', '', minute: 3, content: reply(r'$old', 'Yes'));
    final old = room.message(r'$old', 'Shall we go? ${'x' * 300}');
    room.sourceEvents.remove(old);
    phone.client.fixtures.events.add(old);
    final context = await load();
    expect(texts(context), ['Eight or nine?', 'Nine', 'Yes']);
    expect(context.messages[1].quote, 'Eight or nine?');
    expect(context.messages[2].quote, startsWith('Shall we go?'));
    expect(context.messages[2].quote!.length, SuggestionLimits.maxQuoteChars);
  });

  test('the chosen message is marked, an older one is added', () async {
    final first = room.message(r'$one', 'First', minute: 1);
    room.message(r'$two', 'Second', minute: 2);
    expect((await load(replyTo: first)).replyTo, 0);
    room.sourceEvents.remove(first);
    final context = await load(replyTo: first);
    expect(texts(context), ['First', 'Second']);
    expect(context.replyTo, 0);
  });

  test('a chosen message that may not leave ends the request', () async {
    room.message(r'$one', 'First', minute: 1);
    final once = media(
      r'$once',
      MessageTypes.Image,
      more: {
        instagramRavenKey: {'version': 1, 'view_mode': 0},
      },
    );
    expect((await load(replyTo: once)).messages, isEmpty);
  });

  test('a short stored history is filled up; the newest are kept', () async {
    room.message(r'$new', 'New', minute: 59);
    final older = [
      for (var i = 0; i < 70; i++)
        Event(
          room: room,
          eventId: '\$older-$i',
          type: EventTypes.Message,
          senderId: anna,
          originServerTs: DateTime.utc(
            2026,
            10,
            15,
          ).subtract(Duration(minutes: i)),
          content: {'msgtype': 'm.text', 'body': 'Older $i'},
        ),
    ];
    room.pages.add(older);
    final context = await load();
    expect(context.messages, hasLength(SuggestionLimits.maxMessages));
    expect(context.messages.last.text, 'New');
    expect(context.messages.first.text, 'Older 58');
  });

  test('a merged person is one conversation by time', () async {
    final other = WatchRoom(
      phone.client,
      '!anna-telegram:example.invalid',
      network: 'telegram',
    );
    room.message(r'$one', 'On WhatsApp', minute: 1);
    other.message(r'$two', 'On Telegram', minute: 2);
    room.message(r'$three', 'WhatsApp again', minute: 3);
    phone.merge('anna', 'Anna Fictional', [room, other]);
    final context = await load(sources: [room, other]);
    expect(texts(context), ['On WhatsApp', 'On Telegram', 'WhatsApp again']);
    expect({for (final m in context.messages) m.sender}, {'Anna Fictional'});
    expect(context.group, isFalse);
  });

  test('a contact without a name never gives out an address', () {
    final names = SuggestionNames();
    Event from(String sender) => Event(
      room: room,
      eventId: r'$x',
      type: EventTypes.Message,
      senderId: sender,
      originServerTs: DateTime.utc(2026),
      content: {'msgtype': 'm.text', 'body': 'Hi'},
    );
    expect(names.of(from('@whatsapp_100200:example.invalid')), 'Participant 1');
    expect(names.of(from('@whatsapp_300400:example.invalid')), 'Participant 2');
    expect(names.of(from('@whatsapp_100200:example.invalid')), 'Participant 1');
    expect(names.of(from(anna)), 'Anna');
    expect(
      SuggestionNames(person: '+00 100 200').of(from(anna)),
      'Participant',
    );
  });

  test('a clip never splits an emoji', () {
    expect(suggestionClip('ab😀', 3), 'ab');
    expect(suggestionClip('ab😀', 4), 'ab😀');
  });
}
