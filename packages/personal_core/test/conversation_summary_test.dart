// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:convert';

import 'package:personal_core/personal_core.dart';
import 'package:test/test.dart';

const conversation = ConversationRef(
  accountId: '@fixture:example.invalid',
  roomId: '!group:example.invalid',
);
final at = DateTime.utc(2026, 11, 3, 10);
SummarySource source(String text) => SummarySource(
  complete: true,
  messages: [
    SummaryMessage(timestamp: at, sender: 'Participant 1', text: text),
  ],
);

void main() {
  test(
    'Unicode source chunks round-trip below journal limits with a digest',
    () {
      final original = source(List.filled(5000, 'Zażółć 👋 „cytat”').join());
      final upload = SummaryUpload.create(
        id: 'summary:fixture01',
        conversation: conversation,
        request: const SummaryRequest(),
        source: original,
      );
      expect(upload.parts.length, greaterThan(1));
      final joined = upload.parts.map((p) => p['text'] as String).join();
      expect(
        SummarySource.fromJson(
          jsonDecode(joined) as Map<String, dynamic>,
        ).messages.single.text,
        original.messages.single.text,
      );
      expect(sha256Hex(utf8.encode(joined)), upload.manifest['sourceDigest']);
      for (final part in upload.parts) {
        expect(utf8.encode(jsonEncode(part)).length, lessThan(24500));
        expect(
          utf8.encode(part['text'] as String).length,
          lessThanOrEqualTo(SummaryUpload.partBytes),
        );
      }
    },
  );

  test('oversized whole history fails explicitly rather than trimming it', () {
    expect(
      () => SummaryUpload.create(
        id: 'summary:fixture02',
        conversation: conversation,
        request: const SummaryRequest(scope: SummaryScopeKind.all),
        source: source('x' * (SummaryUpload.maxSourceBytes + 1)),
      ),
      throwsA(
        isA<SummaryException>().having(
          (e) => e.code,
          'code',
          'source_too_large',
        ),
      ),
    );
  });

  test('questions live in the digest-checked source outside the manifest', () {
    final question = SummaryQuestion(
      'When was the meeting?',
      previousQuestions: ['Where did they meet?'],
    );
    final upload = SummaryUpload.create(
      id: 'summary:fixtureqa',
      conversation: conversation,
      request: SummaryRequest(scope: SummaryScopeKind.all, question: question),
      source: source('A fictional meeting'),
    );
    expect(upload.manifest['question'], true);
    expect(jsonEncode(upload.manifest), isNot(contains(question.text)));
    final payload = SummarySource.fromJson(
      jsonDecode(upload.parts.map((part) => part['text']).join())
          as Map<String, dynamic>,
    );
    expect(payload.question?.text, question.text);
    expect(payload.question?.previousQuestions, question.previousQuestions);
    expect(SummaryQuestion(' ').isValid, isFalse);
    expect(SummaryQuestion('x' * 1001).isValid, isFalse);
  });

  group('requester context', () {
    SummarySource described() => SummarySource(
      complete: true,
      marksRequester: true,
      requestedAt: at.add(const Duration(hours: 1)),
      requestedUtcOffset: const Duration(hours: 1),
      messages: [
        SummaryMessage(
          timestamp: DateTime.utc(2026, 10, 24, 10),
          utcOffset: const Duration(hours: 2),
          sender: 'Participant 1',
          text: 'Shall we meet on Friday?',
        ),
        SummaryMessage(
          timestamp: at,
          utcOffset: const Duration(hours: 1),
          sender: 'Fixture owner',
          text: 'Yes',
          fromRequester: true,
          replyTo: SummaryReply(
            sender: 'Participant 1',
            text: 'Shall we meet on Friday?',
          ),
        ),
      ],
    );

    test('survives the wire with local offsets across a clock change', () {
      final json = described().toJson();
      expect((json['messages'] as List).map((m) => (m as Map)['timestamp']), [
        '2026-10-24T12:00:00.000+02:00',
        '2026-11-03T11:00:00.000+01:00',
      ]);
      final read = SummarySource.fromJson(
        jsonDecode(jsonEncode(json)) as Map<String, dynamic>,
      );
      expect(read.marksRequester, isTrue);
      expect(
        read.requestedAt!.isAtSameMomentAs(described().requestedAt!),
        true,
      );
      expect(read.requestedUtcOffset, const Duration(hours: 1));
      expect(read.messages.first.timestamp, DateTime.utc(2026, 10, 24, 10));
      expect(read.messages.first.utcOffset, const Duration(hours: 2));
      expect(read.messages.first.fromRequester, isFalse);
      expect(read.messages.last.fromRequester, isTrue);
      expect(read.messages.last.replyTo!.sender, 'Participant 1');
      expect(read.messages.last.replyTo!.text, 'Shall we meet on Friday?');
      expect(jsonEncode(read.toJson()), jsonEncode(json));
    });

    test('negative and half-hour offsets keep the same instant', () {
      for (final offset in const [
        Duration(hours: -3, minutes: -30),
        Duration(hours: 5, minutes: 30),
        Duration.zero,
      ]) {
        final message = SummaryMessage(
          timestamp: at,
          utcOffset: offset,
          sender: 'Participant',
          text: 'Text',
        );
        final read = SummaryMessage.fromJson(message.toJson());
        expect(read.timestamp, at);
        expect(read.utcOffset, offset);
      }
    });

    test('an older worker reads the same instants and known fields', () {
      // What the worker did before these fields existed: it parsed the time,
      // sender and text of each message and ignored every other key.
      for (final value in described().toJson()['messages'] as List) {
        final message = value as Map;
        final time = DateTime.parse(message['timestamp'] as String);
        expect(time.isUtc, isTrue);
        expect(message['sender'], isA<String>());
        expect(message['text'], isA<String>());
      }
      expect(
        (described().toJson()['messages'] as List).map(
          (m) => DateTime.parse((m as Map)['timestamp'] as String),
        ),
        [DateTime.utc(2026, 10, 24, 10), at],
      );
    });

    test('source of an older app stays unmarked and unchanged', () {
      final old = {
        'messages': [
          {
            'timestamp': '2026-11-03T10:00:00.000Z',
            'sender': 'Participant 1',
            'text': 'Fixture',
          },
        ],
        'complete': true,
        'omittedMessages': 0,
      };
      final read = SummarySource.fromJson(old);
      expect(read.marksRequester, isFalse);
      expect(read.requestedAt, isNull);
      expect(read.messages.single.utcOffset, isNull);
      expect(read.toJson(), old);
    });

    test('a quote is short and never splits an emoji', () {
      final reply = SummaryReply(
        sender: 'Participant',
        text: '${'a' * 198}👋👋👋',
      );
      expect(reply.text, '${'a' * 198}…');
      expect(reply.text.length, lessThanOrEqualTo(SummaryReply.maxLength));
      expect(
        SummaryReply(sender: 'Participant', text: ' Short ').text,
        'Short',
      );
    });

    test('an unreadable quote or offset is rejected', () {
      for (final extra in [
        {
          'replyTo': {'sender': 'Participant', 'text': ' '},
        },
        {'replyTo': 'text'},
        {'fromRequester': 'yes'},
        {'timestamp': '2026-11-03T10:00:00.000+99:00'},
      ]) {
        final json = described().toJson();
        json['messages'] = [
          {...(json['messages'] as List).last as Map, ...extra},
        ];
        expect(
          () => SummarySource.fromJson(json),
          throwsA(isA<SummaryException>()),
        );
      }
    });

    test('a changed coverage note keeps everything else', () {
      final changed = described().withCoverage(
        complete: false,
        coverageNote: 'Includes 1 of 2 linked chats.',
      );
      final expected = described().toJson()
        ..['complete'] = false
        ..['coverageNote'] = 'Includes 1 of 2 linked chats.';
      expect(changed.toJson(), expected);
    });
  });

  group('catch up', () {
    const request = SummaryRequest(purpose: SummaryPurpose.catchUp);
    SummaryResult result(List<CatchUpItem>? items) => SummaryResult(
      text: 'Fictional text',
      model: 'fixture/model',
      messageCount: 2,
      startedAt: at,
      endedAt: at,
      complete: true,
      items: items,
    );

    test('the purpose survives the wire and is absent from a summary', () {
      expect(request.isValid, isTrue);
      expect(
        SummaryRequest.fromJson(request.toJson()).purpose,
        SummaryPurpose.catchUp,
      );
      expect(const SummaryRequest().toJson(), isNot(contains('purpose')));
      expect(
        SummaryRequest(
          purpose: SummaryPurpose.catchUp,
          question: SummaryQuestion('Who decided?'),
        ).isValid,
        isFalse,
      );
    });

    test('read and own messages are not missed', () {
      SummaryMessage message({bool context = false, bool own = false}) =>
          SummaryMessage.fromJson(
            SummaryMessage(
              timestamp: at,
              sender: 'Participant 1',
              text: 'Hello',
              context: context,
              fromRequester: own,
            ).toJson(),
          );
      expect(message().missed, isTrue);
      expect(message(context: true).missed, isFalse);
      expect(message(own: true).missed, isFalse);
      expect(
        source('Hello').messages.single.toJson(),
        isNot(contains('context')),
      );
    });

    test('requester names survive the wire and a changed note', () {
      final named = SummarySource(
        messages: source('Hello').messages,
        complete: true,
        marksRequester: true,
        requesterNames: const ['Fixture Owner'],
      );
      expect(
        SummarySource.fromJson(
          named.withCoverage(complete: false, coverageNote: 'Note').toJson(),
        ).requesterNames,
        ['Fixture Owner'],
      );
      expect(source('Hello').toJson(), isNot(contains('requesterNames')));
    });

    test('lines survive the wire', () {
      final read = SummaryResult.fromJson(
        result([
          CatchUpItem(
            section: CatchUpSection.forYou,
            text: 'Participant 1 asks for the address',
            refs: const [3, 3, 1],
          ),
        ]).toJson(),
      );
      expect(read.items!.single.section, CatchUpSection.forYou);
      expect(read.items!.single.refs, [3, 1]);
      expect(SummaryResult.fromJson(result([]).toJson()).items, isEmpty);
      expect(SummaryResult.fromJson(result(null).toJson()).items, isNull);
    });

    test('malformed lines fall back to the text', () {
      for (final items in [
        'text',
        [1],
        [
          {'section': 'invented', 'text': 'A', 'refs': <int>[]},
        ],
        [
          {'section': 'forYou', 'text': ' ', 'refs': <int>[]},
        ],
      ]) {
        final read = SummaryResult.fromJson({
          ...result(null).toJson(),
          'items': items,
        });
        expect(read.items, isNull, reason: '$items');
        expect(read.text, 'Fictional text');
      }
    });

    test('text lists what others want from the user first', () {
      expect(catchUpText(const []), catchUpNothingImportant);
      expect(
        catchUpText([
          CatchUpItem(section: CatchUpSection.also, text: 'New photos'),
          CatchUpItem(section: CatchUpSection.forYou, text: 'Send the file'),
        ]),
        '## For you\n- Send the file\n\n## Also\n- New photos',
      );
    });
  });

  test('earlier answers travel with their questions and are bounded', () {
    final question = SummaryQuestion(
      'And where?',
      previousQuestions: ['When is the meeting?'],
      previousAnswers: ['Friday. ${'x' * 5000}'],
    );
    expect(question.isValid, isTrue);
    expect(
      question.previousAnswers.single.length,
      SummaryQuestion.maxAnswerLength,
    );
    final read = SummaryQuestion.fromJson(question.toJson());
    expect(read.previousAnswers, question.previousAnswers);
    expect(
      SummaryQuestion.fromJson({
        'text': 'And where?',
        'previousQuestions': ['When is the meeting?'],
      }).previousAnswers,
      isEmpty,
    );
    expect(
      SummaryQuestion(
        'And where?',
        previousQuestions: ['One?', 'Two?'],
        previousAnswers: ['Only one answer'],
      ).isValid,
      isFalse,
    );
  });

  test('full history leaves room for the longest thread and note', () {
    final empty = SummarySource(
      complete: false,
      coverageNote: 'ą' * 2000,
      messages: [SummaryMessage(timestamp: at, sender: 'P', text: '')],
    );
    int bytes(SummarySource value) =>
        utf8.encode(jsonEncode(value.toJson())).length;
    // The app measures the history together with its own note.
    final room = SummaryUpload.maxHistoryBytes - bytes(empty);
    final history = SummarySource(
      complete: false,
      coverageNote: empty.coverageNote,
      messages: [SummaryMessage(timestamp: at, sender: 'P', text: 'x' * room)],
    );
    expect(bytes(history), SummaryUpload.maxHistoryBytes);
    final upload = SummaryUpload.create(
      id: 'summary:fixturefull',
      conversation: conversation,
      request: SummaryRequest(
        amount: 500,
        question: SummaryQuestion(
          '語' * SummaryQuestion.maxLength,
          previousQuestions: List.filled(
            SummaryQuestion.maxPrevious,
            '語' * SummaryQuestion.maxLength,
          ),
          previousAnswers: List.filled(
            SummaryQuestion.maxPrevious,
            '語' * SummaryQuestion.maxAnswerLength,
          ),
        ),
      ),
      source: history,
    );
    expect(
      upload.manifest['sourceBytes'],
      lessThanOrEqualTo(SummaryUpload.maxSourceBytes),
    );
  });

  test(
    'invalid amounts, language, input order and empty source are rejected',
    () {
      expect(const SummaryRequest(amount: 0).isValid, isFalse);
      expect(const SummaryRequest(language: 'xx').isValid, isFalse);
      expect(
        const SummaryRequest(
          scope: SummaryScopeKind.days,
          amount: 3651,
        ).isValid,
        isFalse,
      );
      final unordered = SummarySource(
        complete: true,
        messages: [
          SummaryMessage(timestamp: at, sender: 'Participant', text: 'Later'),
          SummaryMessage(
            timestamp: at.subtract(const Duration(hours: 1)),
            sender: 'Participant',
            text: 'Earlier',
          ),
        ],
      );
      expect(
        () => SummarySource.fromJson(unordered.toJson()),
        throwsA(isA<SummaryException>()),
      );
      expect(
        () => SummaryUpload.create(
          id: 'summary:fixture03',
          conversation: conversation,
          request: const SummaryRequest(),
          source: SummarySource(messages: [], complete: true),
        ),
        throwsA(
          isA<SummaryException>().having((e) => e.code, 'code', 'no_messages'),
        ),
      );
    },
  );

  test(
    'cancellation wakes every waiter once and throws a safe typed error',
    () async {
      final cancellation = SummaryCancellation();
      final wait = cancellation.whenCancelled;
      cancellation.cancel();
      cancellation.cancel();
      await wait;
      expect(cancellation.isCancelled, isTrue);
      expect(
        cancellation.throwIfCancelled,
        throwsA(isA<SummaryCancelledException>()),
      );
    },
  );

  group('durable summary cancellation', () {
    late Map<String, Map<String, dynamic>> records;
    var sequence = 0;
    late PersonalReplica replica;
    PersonalReplica restore() => PersonalReplica(
      read: (key) async => records[key],
      write: (key, value) async {
        records[key] = Map<String, dynamic>.from(
          jsonDecode(jsonEncode(value)) as Map,
        );
      },
      newOperationId: () => 'fixture-${sequence++}',
      clock: () => at,
    )..restore(records);
    Future<PersonalOperation> stage({String kind = 'summary.request'}) =>
        replica.stageCommand(
          kind,
          'summary:fixture04',
          {'id': 'summary:fixture04'},
          optimisticJob: {'id': 'summary:fixture04', 'state': 'waitingSync'},
        );
    PersonalOperation ack(
      PersonalOperation op,
      String state,
      int revision, {
      String? errorCode,
    }) => PersonalOperation(
      opId: 'ack-${sequence++}',
      kind: 'summary.result',
      entityId: op.entityId,
      baseRevision: revision,
      createdAt: at,
      payload: {
        'state': state,
        'revision': revision,
        'acceptedOpId': op.opId,
        if (errorCode != null) 'errorCode': errorCode,
      },
    );
    setUp(() {
      records = {};
      sequence = 0;
      replica = restore();
    });

    for (final kind in ['summary.request', 'summary.question']) {
      test('unpublished $kind is withdrawn before reconnect spend', () async {
        await stage(kind: kind);
        expect(
          await replica.cancelSummary('summary:fixture04'),
          TranscriptCancellation.cancelledLocally,
        );
        final restarted = restore();
        expect(restarted.pending, isEmpty);
        expect(restarted.summaries['summary:fixture04']?['state'], 'cancelled');
      });
    }

    test(
      'published request cancellation survives restart and waits for ACK',
      () async {
        final request = await stage();
        await replica.markPublishing(request.opId);
        expect(
          await replica.cancelSummary(request.entityId),
          TranscriptCancellation.waitingAcknowledgement,
        );
        replica = restore();
        expect(replica.summaryCancellations, contains(request.entityId));
        await replica.acceptResult(ack(request, 'processing', 1));
        final cancellation = replica.pending.values.single;
        expect(cancellation.kind, 'summary.cancel');
        expect(cancellation.baseRevision, 1);
        await replica.acceptResult(ack(cancellation, 'cancelled', 2));
        expect(restore().summaryCancellations, isEmpty);
        expect(restore().pending, isEmpty);
      },
    );

    test(
      'late progress cannot displace an acknowledged summary result',
      () async {
        final request = await stage();
        await replica.acceptResult(ack(request, 'done', 1));
        await replica.acceptResult(ack(request, 'queued', 1));
        await replica.acceptResult(ack(request, 'processing', 1));
        expect(restore().summaries[request.entityId]?['state'], 'done');
      },
    );

    test(
      'refused cancellation ends instead of generating endless commands',
      () async {
        final request = await stage();
        await replica.markPublishing(request.opId);
        await replica.cancelSummary(request.entityId);
        await replica.acceptResult(ack(request, 'processing', 1));
        final cancellation = replica.pending.values.single;
        await replica.acceptResult(
          ack(cancellation, 'conflict', 1, errorCode: 'not_found'),
        );
        expect(replica.pending, isEmpty);
        expect(replica.summaryCancellations, isEmpty);
      },
    );
  });
}
