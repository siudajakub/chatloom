// SPDX-License-Identifier: AGPL-3.0-or-later
// Instagram story replies as one message: pairing of the bridge's story card
// with the reply text, the displayed text, previews, unread counting and
// notification lines. Fictional events only; no account or network.
import 'package:chatloom/config/setting_keys.dart';
import 'package:chatloom/l10n/l10n.dart';
import 'package:chatloom/pages/chat/chat_event_list.dart'
    show conversationUnreadCount;
import 'package:chatloom/pages/chat/events/message.dart';
import 'package:chatloom/pages/chat/matrix_conversation_grouping.dart';
import 'package:chatloom/personal/message_notification.dart';
import 'package:chatloom/personal/message_preview.dart';
import 'package:chatloom/personal/story_card_tally.dart';
import 'package:chatloom/personal/story_reply.dart';
import 'package:chatloom/ui/notion/notion.dart';
import 'package:chatloom/ui/notion/notion_theme.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart'
    as notif;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';
import 'package:matrix/src/models/timeline_chunk.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../notion/conversation_test_support.dart';

const _story = 'https://www.instagram.com/stories/fictional.user/1234567890/';
final _at = DateTime.utc(2026, 12, 1, 10, 30, 15, 123);

Event _event(
  Room room,
  String id,
  Map<String, dynamic> content, {
  DateTime? at,
  String sender = '@anna:example.invalid',
}) => Event(
  room: room,
  eventId: id,
  type: EventTypes.Message,
  senderId: sender,
  originServerTs: at ?? _at,
  content: content,
);

Map<String, dynamic> _card() => {
  'msgtype': MessageTypes.Image,
  'body': _story,
  'filename': 'story.jpg',
  'url': 'mxc://example.invalid/story',
  'info': {'w': 720, 'h': 1280, 'mimetype': 'image/jpeg'},
  'external_url': _story,
};

Map<String, dynamic> _reply({String text = 'Looks great!'}) => {
  'msgtype': MessageTypes.Text,
  'body': 'Replied to your story\n\n$text',
  'format': 'org.matrix.custom.html',
  'formatted_body': 'Replied to your story\n\n<b>$text</b>',
  'com.beeper.relation_snippet': 'Replied to your story',
  'com.beeper.raw_reply_text': text,
  'com.beeper.relation_preview_type': 'story_reply',
};

void main() {
  late ConversationClient client;
  late ConversationRoom room;
  setUp(() {
    client = ConversationClient();
    room = ConversationRoom(client, '!story:example.invalid');
  });

  group('StoryReply', () {
    test('reads the text without the snippet', () {
      final reply = StoryReply.of(_event(room, r'$r', _reply()))!;
      expect(reply.kind, 'story_reply');
      expect(reply.snippet, 'Replied to your story');
      expect(reply.text, 'Looks great!');
      expect(reply.formattedText, '<b>Looks great!</b>');
      expect(reply.previewLabel, 'Replied to your story: Looks great!');
    });

    test('falls back to the body when the raw text is missing', () {
      final content = _reply()..remove('com.beeper.raw_reply_text');
      expect(StoryReply.of(_event(room, r'$r', content))!.text, 'Looks great!');
    });

    test('reactions show the emoji, bare mentions the snippet', () {
      final reaction = StoryReply.of(
        _event(room, r'$r', {
          'msgtype': MessageTypes.Text,
          'body': 'Reacted 🔥 to your story\n\n🔥',
          'com.beeper.relation_snippet': 'Reacted 🔥 to your story',
          'com.beeper.raw_reaction': '🔥',
          'com.beeper.relation_preview_type': 'story_reaction',
        }),
      )!;
      expect(reaction.text, '🔥');
      final mention = StoryReply.of(
        _event(room, r'$m', {
          'msgtype': MessageTypes.Text,
          'body': 'Mentioned you in their story',
          'com.beeper.relation_snippet': 'Mentioned you in their story',
          'com.beeper.relation_preview_type': 'story',
        }),
      )!;
      expect(mention.text, 'Mentioned you in their story');
      expect(mention.previewLabel, 'Mentioned you in their story');
    });

    test('ordinary messages are not story replies', () {
      expect(
        StoryReply.of(
          _event(room, r'$t', {'msgtype': MessageTypes.Text, 'body': 'Hi'}),
        ),
        isNull,
      );
      expect(StoryReply.of(_event(room, r'$c', _card())), isNull);
    });

    test('display copy keeps identity and drops the snippet', () {
      final lead = _event(room, r'$r', _reply());
      final copy = StoryReply.of(lead)!.displayCopy(lead);
      expect(copy.eventId, lead.eventId);
      expect(copy.senderId, lead.senderId);
      expect(copy.originServerTs, lead.originServerTs);
      expect(copy.body, 'Looks great!');
      expect(copy.content['formatted_body'], '<b>Looks great!</b>');
      // The original is untouched and the copy is cached.
      expect(lead.body, startsWith('Replied to your story'));
      expect(identical(StoryReply.of(lead)!.displayCopy(lead), copy), isTrue);
    });

    test('an unsplittable formatted body falls back to plain text', () {
      final content = _reply()
        ..['formatted_body'] = '<p>Something else</p>';
      final lead = _event(room, r'$r', content);
      final copy = StoryReply.of(lead)!.displayCopy(lead);
      expect(copy.content.containsKey('formatted_body'), isFalse);
      expect(copy.body, 'Looks great!');
    });
  });

  group('StoryReplies pairing', () {
    test('pairs the card sent just before with the same timestamp', () {
      final card = _event(room, r'$c', _card());
      final lead = _event(room, r'$r', _reply());
      final slots = StoryReplies.of([lead, card]);
      expect(slots[0]!.hidden, isFalse);
      expect(slots[0]!.card, same(card));
      expect(slots[0]!.olderIndexOffset, 2);
      expect(slots[1]!.hidden, isTrue);
    });

    test('never hides another message of the same person', () {
      final other = _event(room, r'$o', {
        'msgtype': MessageTypes.Text,
        'body': 'Hey',
      }, at: _at.subtract(const Duration(seconds: 2)));
      final lead = _event(room, r'$r', _reply());
      final slots = StoryReplies.of([lead, other]);
      expect(slots[0]!.card, isNull);
      expect(slots[1], isNull);
    });

    test('a different sender or a later card never pairs', () {
      final foreign = _event(
        room,
        r'$c',
        _card(),
        sender: '@bob:example.invalid',
      );
      final lead = _event(room, r'$r', _reply());
      expect(StoryReplies.pairs(lead, foreign), isFalse);
      final later = _event(
        room,
        r'$l',
        _card(),
        at: _at.add(const Duration(milliseconds: 1)),
      );
      expect(StoryReplies.pairs(lead, later), isFalse);
    });

    test('a card a few seconds older pairs only by its story link', () {
      final lead = _event(room, r'$r', _reply());
      final card = _event(
        room,
        r'$c',
        _card(),
        at: _at.subtract(const Duration(seconds: 3)),
      );
      expect(StoryReplies.pairs(lead, card), isTrue);
      final photo = _event(
        room,
        r'$p',
        _card()
          ..remove('external_url')
          ..['body'] = 'photo.jpg',
        at: _at.subtract(const Duration(seconds: 3)),
      );
      expect(StoryReplies.pairs(lead, photo), isFalse);
    });

    test('an expired story (notice stand-in) pairs at the same moment', () {
      final notice = _event(room, r'$n', {
        'msgtype': MessageTypes.Notice,
        'body': 'Failed to transfer attachment',
        'fi.mau.unsupported': true,
      });
      final lead = _event(room, r'$r', _reply());
      expect(StoryReplies.of([lead, notice])[1]!.hidden, isTrue);
    });

    test('a card with its own reactions stays visible', () {
      final card = _event(room, r'$c', _card());
      final lead = _event(room, r'$r', _reply());
      final slots = StoryReplies.of([lead, card], standalone: (_) => true);
      expect(slots[0]!.card, isNull);
      expect(slots[1], isNull);
    });

    test('a lead without its card keeps its own row', () {
      final lead = _event(room, r'$r', _reply());
      final slots = StoryReplies.of([lead]);
      expect(slots.single!.card, isNull);
      expect(slots.single!.olderIndexOffset, 1);
    });

    test('story links are recognised only on Instagram', () {
      expect(isInstagramStoryUrl(_story), isTrue);
      expect(isInstagramStoryUrl('https://example.org/stories/a/1'), isFalse);
      expect(isInstagramStoryUrl('https://www.instagram.com/p/abc/'), isFalse);
    });
  });

  group('counting and previews', () {
    test('the unread divider counts the pair once', () {
      final read = _event(room, r'$read', {
        'msgtype': MessageTypes.Text,
        'body': 'Earlier',
      }, at: _at.subtract(const Duration(minutes: 5)));
      final card = _event(room, r'$c', _card());
      final lead = _event(room, r'$r', _reply());
      expect(conversationUnreadCount([lead, card, read], 2), 1);
    });

    test('a story reply starts its own group', () {
      final lead = _event(room, r'$r', _reply());
      expect(conversationGroupingItem(lead).startsSeries, isTrue);
    });

    test('previews read as one message', () {
      final lead = _event(room, r'$r', _reply());
      expect(personalPreviewLabel(lead), 'Replied to your story: Looks great!');
    });

    test('the inbox count subtracts absorbed cards while unread', () {
      final tally = StoryCardTally.of(client);
      addTearDown(tally.dispose);
      room.notificationCount = 3;
      tally
        ..note(
          _event(room, r'$x', {
            'msgtype': MessageTypes.Text,
            'body': 'Earlier',
          }, at: _at.subtract(const Duration(minutes: 1))),
        )
        ..note(_event(room, r'$c', _card()))
        ..note(_event(room, r'$r', _reply()));
      expect(storyAdjustedUnread(room), 2);
      // Never below one while unread.
      room.notificationCount = 1;
      expect(storyAdjustedUnread(room), 1);
      // Reading forgets the record.
      room.notificationCount = 0;
      expect(storyAdjustedUnread(room), 0);
      room.notificationCount = 2;
      expect(storyAdjustedUnread(room), 2);
    });

    test('the notification line of the card is replaced', () {
      const text = MessageNotificationText('Anna', 'Photo', detailed: true);
      final first = messagingStyle(
        text: text,
        chatName: null,
        group: false,
        senderName: 'Anna',
        senderKey: 'anna',
        timestamp: _at,
        preview: 'Photo: $_story',
      );
      expect(absorbsStoryCardLine(first, 'anna', _at), isTrue);
      expect(
        absorbsStoryCardLine(
          first,
          'anna',
          _at.add(const Duration(seconds: 1)),
        ),
        isFalse,
      );
      final merged = messagingStyle(
        text: text,
        chatName: null,
        group: false,
        senderName: 'Anna',
        senderKey: 'anna',
        timestamp: _at,
        preview: 'Replied to your story: Looks great!',
        previous: first,
        storyReply: true,
      );
      expect(merged.messages!.map((m) => m.text), [
        'Replied to your story: Looks great!',
      ]);
      expect(merged.messages!.single, isA<notif.Message>());
    });
  });

  testWidgets('the reply draws one bubble with the story above its text', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
    final card = room.message(r'$card', _story, content: _card());
    final lead = room.message(r'$lead', 'reply', content: _reply());
    final timeline = Timeline(
      room: room,
      chunk: TimelineChunk(events: [lead, card]),
    );
    final scroll = ScrollController();
    addTearDown(timeline.cancelSubscriptions);
    addTearDown(scroll.dispose);
    final slots = StoryReplies.of([lead, card]);
    Widget row(Event event, StoryReplySlot? slot) => Message(
      event,
      storyReply: slot,
      bigEmojis: const {},
      onInfoTab: (_) {},
      scrollToEventId: (_) {},
      onSwipe: () {},
      timeline: timeline,
      onMention: () {},
      scrollController: scroll,
      enterThread: null,
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: NotionTheme.build(Brightness.dark),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: Scaffold(
          body: ListView(
            reverse: true,
            children: [row(lead, slots[0]), row(card, slots[1])],
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(NotionStoryReplyPreview), findsOneWidget);
    expect(find.text('Replied to your story'), findsOneWidget);
    expect(find.textContaining('Looks great!'), findsOneWidget);
    // The card's own row draws nothing; its link is not shown as text.
    expect(find.textContaining('instagram.com'), findsNothing);
    expect(find.textContaining('Replied to your story\n'), findsNothing);
  });
}
