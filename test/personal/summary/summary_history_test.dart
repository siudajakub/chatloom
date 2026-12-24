// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';
import 'dart:convert';

import 'package:chatloom/personal/summary/summary_history.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:matrix/src/models/timeline_chunk.dart';
import 'package:personal_core/personal_core.dart';

final _now = DateTime.utc(2026, 11, 3, 12);

SummaryHistoryEntry _entry(
  int age, {
  String? id,
  String? omission,
  String? text,
  bool attachment = false,
  bool fromRequester = false,
  bool read = false,
}) {
  final timestamp = _now.subtract(Duration(hours: age));
  return SummaryHistoryEntry(
    id: id ?? 'fixture-$age',
    timestamp: timestamp,
    omission: omission,
    unreadAttachment: attachment,
    alreadyRead: read,
    message: omission == null
        ? SummaryMessage(
            timestamp: timestamp,
            sender: 'Fixture participant',
            text: text ?? 'Fixture message $age',
            fromRequester: fromRequester,
          )
        : null,
  );
}

class _Source implements SummaryHistorySource {
  _Source(this.pages, {this.stall = false, this.failure});
  final List<List<SummaryHistoryEntry>> pages;
  final bool stall;
  final Object? failure;
  var page = 0;
  var disposed = false;
  final initialized = Completer<void>();
  Completer<void>? pending;

  @override
  Future<void> initialize({required int pageSize}) async {
    initialized.complete();
  }

  @override
  List<SummaryHistoryEntry> get entries => [
    for (var i = 0; i <= page; i++) ...pages[i],
  ];
  @override
  bool get hasMore => stall || page + 1 < pages.length;
  @override
  Object get position => page;
  @override
  Future<void> loadOlder({required int pageSize}) async {
    if (failure != null) throw failure!;
    if (pending != null) await pending!.future;
    if (!stall) page++;
  }

  @override
  void dispose() => disposed = true;
}

class _Database implements DatabaseApi {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected database access');
}

class _Client extends Client {
  _Client() : super('summary fixtures', database: _Database());
  @override
  String get userID => '@owner:example.invalid';
}

Duration _plusOne(DateTime _) => const Duration(hours: 1);

void main() {
  const collector = SummaryHistoryCollector();
  Future<SummarySource> collect(_Source source, SummaryRequest request) =>
      collector.collect(source: source, request: request, now: _now);

  test('last N consumes unreadable slots instead of replacing them', () async {
    final source = _Source([
      [_entry(0), _entry(1, omission: 'encrypted')],
      [_entry(2), _entry(3), _entry(4)],
    ]);
    final result = await collect(source, const SummaryRequest(amount: 3));
    expect(result.messages.map((m) => m.text), [
      'Fixture message 2',
      'Fixture message 0',
    ]);
    expect(result.omittedMessages, 1);
    expect(result.complete, false);
    expect(result.coverageNote, contains('1 encrypted'));
    expect(source.disposed, true);
  });

  test('pagination deduplicates overlapping pages and sorts output', () async {
    final source = _Source([
      [_entry(0), _entry(1)],
      [_entry(1), _entry(2), _entry(3)],
    ]);
    final result = await collect(source, const SummaryRequest(amount: 4));
    expect(result.messages.map((m) => m.text), [
      'Fixture message 3',
      'Fixture message 2',
      'Fixture message 1',
      'Fixture message 0',
    ]);
    expect(result.complete, true);
  });

  group('since the read position', () {
    const firstRef = ConversationRef(
      accountId: '@fixture:example.invalid',
      roomId: '!first:example.invalid',
    );
    const secondRef = ConversationRef(
      accountId: '@fixture:example.invalid',
      roomId: '!second:example.invalid',
    );
    Future<({SummarySource source, CatchUpLinks links})> since(
      Map<ConversationRef, _Source> sources,
    ) => collector.collectSince(
      sources: sources,
      requesterNames: const ['Fixture Owner'],
      now: _now,
    );

    test('pages back to it and links only what was missed', () async {
      final source = _Source([
        [_entry(0), _entry(1, fromRequester: true)],
        [_entry(2), _entry(3, read: true), _entry(4, read: true)],
      ]);
      final (source: result, :links) = await since({firstRef: source});
      expect(result.messages.map((m) => (m.text, m.context, m.missed)), [
        ('Fixture message 4', true, false),
        ('Fixture message 3', true, false),
        ('Fixture message 2', false, true),
        ('Fixture message 1', false, false),
        ('Fixture message 0', false, true),
      ]);
      expect(
        [for (var n = 0; n <= 6; n++) links[n]?.eventId],
        [null, null, null, 'fixture-2', null, 'fixture-0', null],
      );
      expect(result.complete, true);
      expect(result.coverageNote, isNull);
      expect(result.requesterNames, ['Fixture Owner']);
      expect(jsonEncode(result.toJson()), isNot(contains('fixture-')));
      expect(source.disposed, true);
    });

    test('takes only a little context', () async {
      final (source: result, links: _) = await since({
        firstRef: _Source([
          [_entry(0), for (var i = 1; i < 40; i++) _entry(i, read: true)],
        ]),
      });
      expect(
        result.messages.where((m) => m.context),
        hasLength(SummaryHistoryCollector.maxContext),
      );
    });

    test('linked chats each start at their own position', () async {
      final (source: result, :links) = await since({
        firstRef: _Source([
          [_entry(0, id: 'same-id'), _entry(1, read: true)],
        ]),
        secondRef: _Source([
          [_entry(2, id: 'same-id')],
          [_entry(5), _entry(6, read: true)],
        ]),
      });
      expect(result.messages.map((m) => (m.text, m.context)), [
        ('Fixture message 6', true),
        ('Fixture message 5', false),
        ('Fixture message 2', false),
        ('Fixture message 1', true),
        ('Fixture message 0', false),
      ]);
      expect(links[3]?.conversation, secondRef);
      expect(links[5]?.conversation, firstRef);
    });

    test('a position that cannot be loaded gives a partial result', () async {
      for (final source in [
        // The end of the available history, and a failed page.
        _Source([
          [_entry(0), _entry(1)],
        ]),
        _Source(
          [
            [_entry(0), _entry(1)],
          ],
          stall: true,
          failure: StateError('offline'),
        ),
      ]) {
        final (source: result, links: _) = await since({
          firstRef: source,
          secondRef: _Source([
            [_entry(0), _entry(3), _entry(4, read: true)],
          ]),
        });
        // Older messages of the other chat would hide the gap.
        expect(result.messages.map((m) => m.text), [
          'Fixture message 1',
          'Fixture message 0',
          'Fixture message 0',
        ]);
        expect(result.complete, false);
        expect(result.coverageNote, isNotNull);
      }
    });

    test('a linked chat that cannot be read is counted', () async {
      final (source: result, :links) = await collector.collectSince(
        sources: {
          firstRef: _Source([
            [_entry(0), _entry(1, read: true)],
          ]),
          secondRef: _Source(
            [
              [_entry(2, omission: 'encrypted')],
            ],
            stall: true,
            failure: StateError('offline'),
          ),
        },
        omittedChats: 1,
        now: _now,
      );
      expect(result.messages.last.text, 'Fixture message 0');
      expect(links[result.messages.length]?.conversation, firstRef);
      expect(result.complete, false);
      expect(result.coverageNote, contains('2 linked chats not included'));
    });

    test('a message dated after the device clock is included', () async {
      final (source: result, links: _) = await since({
        firstRef: _Source([
          [_entry(-2), _entry(0), _entry(1, read: true)],
        ]),
      });
      expect(result.messages.last.text, 'Fixture message -2');
      expect(result.complete, true);
    });

    test('a very long absence reads the newest messages and says so', () async {
      final (source: result, :links) = await since({
        firstRef: _Source([
          [
            for (var i = 0; i < SummaryHistoryCollector.maxMissed + 5; i++)
              SummaryHistoryEntry(
                id: 'fixture-$i',
                timestamp: _now.subtract(Duration(minutes: i)),
                message: SummaryMessage(
                  timestamp: _now.subtract(Duration(minutes: i)),
                  sender: 'A',
                  text: 'x',
                ),
              ),
          ],
        ]),
      });
      expect(
        result.messages.length,
        lessThanOrEqualTo(SummaryHistoryCollector.maxMissed),
      );
      expect(result.complete, false);
      // Links still match after the oldest messages were left out.
      expect(links[result.messages.length]?.eventId, 'fixture-0');
      expect(links[1]?.eventId, 'fixture-${result.messages.length - 1}');
    });

    test('own and unreadable messages are nothing to catch up on', () async {
      await expectLater(
        since({
          firstRef: _Source([
            [
              _entry(0, fromRequester: true),
              _entry(1, omission: 'encrypted'),
              _entry(2, read: true),
            ],
          ]),
        }),
        throwsA(
          isA<SummaryException>().having(
            (e) => e.code,
            'code',
            'catch_up_empty',
          ),
        ),
      );
    });
  });

  test(
    'merged last N pages the limiting source before choosing messages',
    () async {
      const firstRef = ConversationRef(
        accountId: '@fixture:example.invalid',
        roomId: '!first:example.invalid',
      );
      const secondRef = ConversationRef(
        accountId: '@fixture:example.invalid',
        roomId: '!second:example.invalid',
      );
      final first = _Source([
        [_entry(0, id: 'same-fixture-id', fromRequester: true), _entry(3)],
        [_entry(6)],
      ]);
      final second = _Source([
        [_entry(1, id: 'same-fixture-id'), _entry(2, omission: 'encrypted')],
        [_entry(4), _entry(5)],
      ]);
      final result = await collector.collect(
        source: MergedSummaryHistorySource({
          firstRef: first,
          secondRef: second,
        }),
        request: const SummaryRequest(amount: 3),
        now: _now,
      );
      expect(result.messages.map((m) => m.text), [
        'Fixture message 1',
        'Fixture message 0',
      ]);
      expect(result.omittedMessages, 1);
      expect(result.messages.map((m) => m.fromRequester), [false, true]);
      expect(first.page, 0);
      expect(second.page, 1);
      expect(first.disposed && second.disposed, isTrue);
    },
  );

  test(
    'hour window includes boundary and excludes future sync events',
    () async {
      final source = _Source([
        [_entry(-1), _entry(0), _entry(1)],
        [_entry(2), _entry(3)],
        [_entry(5)],
      ]);
      final result = await collect(
        source,
        const SummaryRequest(scope: SummaryScopeKind.hours, amount: 2),
      );
      expect(result.messages.length, 3);
      expect(
        result.messages.first.timestamp,
        _now.subtract(const Duration(hours: 2)),
      );
      expect(source.page, 1);
    },
  );

  test('day window uses the fixed request clock', () async {
    final source = _Source([
      [_entry(0), _entry(23), _entry(24), _entry(25)],
      [_entry(48)],
    ]);
    final result = await collect(
      source,
      const SummaryRequest(scope: SummaryScopeKind.days, amount: 1),
    );
    expect(result.messages.length, 3);
    expect(source.page, 0);
  });

  test(
    'an old backfill among recent messages does not close the time window',
    () async {
      final source = _Source([
        [_entry(0), _entry(48), _entry(1)],
        [_entry(2), _entry(3), _entry(49)],
        [_entry(72)],
      ]);
      final result = await collect(
        source,
        const SummaryRequest(scope: SummaryScopeKind.hours, amount: 3),
      );
      expect(result.messages.length, 4);
      expect(source.page, 1);
    },
  );

  test(
    'whole conversation loads until available history is exhausted',
    () async {
      final source = _Source([
        [_entry(0)],
        [_entry(1)],
        [_entry(2)],
      ]);
      final result = await collect(
        source,
        const SummaryRequest(scope: SummaryScopeKind.all),
      );
      expect(result.messages.length, 3);
      expect(source.page, 2);
      expect(result.coverageNote, contains('available to this account'));
    },
  );

  test('fewer available messages carries an explicit count', () async {
    final result = await collect(
      _Source([
        [_entry(0), _entry(1)],
      ]),
      const SummaryRequest(amount: 10),
    );
    expect(result.complete, true);
    expect(result.coverageNote, contains('Only 2 of the requested 10'));
  });

  const everything = SummaryRequest(scope: SummaryScopeKind.all);
  // Reaches past every fixture, so only an exact range can fail.
  const exactDays = SummaryRequest(scope: SummaryScopeKind.days, amount: 30);
  final asking = SummaryRequest(
    amount: 500,
    question: SummaryQuestion('When do we meet?'),
  );
  Matcher fails(String code) => throwsA(
    isA<SummaryException>()
        .having((e) => e.code, 'code', code)
        .having(
          (e) => e.toString(),
          'safe error',
          isNot(contains('sensitive')),
        ),
  );

  group('older history that cannot be loaded', () {
    final cases =
        <String, (_Source Function(), SummaryHistoryCollector, String)>{
          'stalled pagination': (
            () => _Source([
              [_entry(0), _entry(1)],
            ], stall: true),
            const SummaryHistoryCollector(utcOffsetAt: _plusOne),
            'summary_history_incomplete',
          ),
          'page bound': (
            () => _Source([
              [_entry(0)],
              [_entry(1)],
              [_entry(2)],
            ]),
            const SummaryHistoryCollector(maxPages: 1, utcOffsetAt: _plusOne),
            'summary_history_incomplete',
          ),
          'SDK failure': (
            () => _Source([
              [_entry(0), _entry(1)],
              [_entry(2)],
            ], failure: StateError('sensitive SDK response fixture')),
            const SummaryHistoryCollector(utcOffsetAt: _plusOne),
            'summary_history_incomplete',
          ),
          'timeout': (
            () => _Source([
              [_entry(0), _entry(1)],
              [_entry(2)],
            ])..pending = Completer<void>(),
            const SummaryHistoryCollector(
              pageTimeout: Duration(milliseconds: 10),
              utcOffsetAt: _plusOne,
            ),
            'history_timeout',
          ),
        };
    for (final MapEntry(key: name, value: (create, collector, code))
        in cases.entries) {
      test('$name keeps the newest part and says from when', () async {
        for (final request in [everything, asking]) {
          final source = create();
          final result = await collector.collect(
            source: source,
            request: request,
            now: _now,
          );
          expect(result.messages.map((m) => m.text), [
            'Fixture message 1',
            'Fixture message 0',
          ]);
          expect(result.complete, false);
          // 11:00 UTC, in the user's time.
          expect(result.coverageNote, contains('from 2026-11-03 12:00'));
          expect(result.coverageNote, contains('could not be loaded'));
          expect(result.coverageNote, isNot(contains('sensitive')));
          expect(source.disposed, true);
        }
      });

      test('$name is an error for an exact summary range', () async {
        for (final request in [exactDays, const SummaryRequest(amount: 50)]) {
          final source = create();
          await expectLater(
            collector.collect(source: source, request: request, now: _now),
            fails(code),
          );
          expect(source.disposed, true);
        }
      });
    }

    test('nothing readable keeps the original error', () async {
      final source = _Source([
        [_entry(0, omission: 'encrypted')],
      ], stall: true);
      await expectLater(
        collect(source, everything),
        fails('summary_history_incomplete'),
      );
    });

    test('a lost lock or account is never a partial result', () async {
      final source = _Source([
        [_entry(0)],
        [_entry(1)],
      ], failure: const SummaryException('summary_locked'));
      await expectLater(collect(source, everything), fails('summary_locked'));
      expect(source.disposed, true);
    });
  });

  group('range over the size limit', () {
    int bytes(SummarySource value) =>
        utf8.encode(jsonEncode(value.toJson())).length;
    _Source large() => _Source([
      [for (var i = 0; i < 20; i++) _entry(i, text: 'ą' * 100)],
      [for (var i = 20; i < 40; i++) _entry(i, text: 'ą' * 100)],
    ]);
    const small = SummaryHistoryCollector(
      maxSourceBytes: 3000,
      utcOffsetAt: _plusOne,
    );

    test('a question and a whole summary keep the newest that fits', () async {
      for (final request in [everything, asking]) {
        final result = await small.collect(
          source: large(),
          request: request,
          now: _now,
        );
        expect(bytes(result), lessThanOrEqualTo(3000));
        // Another message of about 280 bytes would not fit.
        expect(bytes(result), greaterThan(2400));
        expect(result.messages.last.timestamp, _now);
        final from = result.messages.first.timestamp
            .add(const Duration(hours: 1))
            .toIso8601String()
            .substring(0, 16)
            .replaceFirst('T', ' ');
        expect(result.complete, false);
        expect(result.coverageNote, contains('from $from'));
        expect(result.coverageNote, contains('did not fit in one request'));
        expect(
          result.coverageNote,
          isNot(contains('Covers history available')),
        );
      }
    });

    test('counts only the omissions inside the part that is read', () async {
      final result = await small.collect(
        source: _Source([
          [
            _entry(0),
            _entry(1, omission: 'encrypted'),
            for (var i = 2; i < 20; i++) _entry(i, text: 'ą' * 100),
            _entry(20, omission: 'deleted'),
          ],
        ]),
        request: everything,
        now: _now,
      );
      expect(result.omittedMessages, 1);
      expect(result.coverageNote, isNot(contains('deleted')));
    });

    test('an exact summary range is refused, not shortened', () async {
      for (final request in [const SummaryRequest(amount: 40), exactDays]) {
        await expectLater(
          small.collect(source: large(), request: request, now: _now),
          fails('source_too_large'),
        );
      }
    });

    test('one message over the limit is an error in every range', () async {
      for (final request in [everything, asking]) {
        await expectLater(
          small.collect(
            source: _Source([
              [_entry(0, text: 'x' * 4000)],
            ]),
            request: request,
            now: _now,
          ),
          fails('source_too_large'),
        );
      }
    });
  });

  test('marks the requester and local time at each message', () async {
    final summer = DateTime.utc(2026, 10, 24, 12);
    final result =
        await SummaryHistoryCollector(
          utcOffsetAt: (time) => Duration(
            hours: time.isBefore(DateTime.utc(2026, 10, 25, 1)) ? 2 : 1,
          ),
        ).collect(
          source: _Source([
            [
              SummaryHistoryEntry(
                id: 'own',
                timestamp: _now,
                message: SummaryMessage(
                  timestamp: _now,
                  sender: 'Fixture owner',
                  text: 'Yes',
                  fromRequester: true,
                  replyTo: SummaryReply(sender: 'Contact', text: 'Friday?'),
                ),
              ),
              SummaryHistoryEntry(
                id: 'other',
                timestamp: summer,
                message: SummaryMessage(
                  timestamp: summer,
                  sender: 'Contact',
                  text: 'Friday?',
                ),
              ),
            ],
          ]),
          request: asking,
          now: _now,
        );
    expect(result.marksRequester, true);
    expect(result.requestedAt, _now);
    expect(result.requestedUtcOffset, const Duration(hours: 1));
    expect(result.messages.map((m) => m.utcOffset?.inHours), [2, 1]);
    expect(result.messages.map((m) => m.fromRequester), [false, true]);
    expect(result.messages.last.replyTo?.text, 'Friday?');
  });

  test('cancel stops a pending page immediately and disposes source', () async {
    final source = _Source([
      [_entry(0)],
      [_entry(1)],
    ])..pending = Completer<void>();
    final cancellation = SummaryCancellation();
    final operation = collector.collect(
      source: source,
      request: const SummaryRequest(scope: SummaryScopeKind.all),
      cancellation: cancellation,
      now: _now,
      onProgress: (_) => cancellation.cancel(),
    );
    await expectLater(operation, throwsA(isA<SummaryCancelledException>()));
    expect(source.disposed, true);
    source.pending!.complete();
  });

  test('cancel before reading performs no initialization', () async {
    final source = _Source([
      [_entry(0)],
    ]);
    final cancellation = SummaryCancellation()..cancel();
    await expectLater(
      collector.collect(
        source: source,
        request: const SummaryRequest(),
        cancellation: cancellation,
        now: _now,
      ),
      throwsA(isA<SummaryCancelledException>()),
    );
    expect(source.initialized.isCompleted, false);
    expect(source.disposed, true);
  });

  test(
    'invalid time amounts fail before date arithmetic or source access',
    () async {
      final source = _Source([
        [_entry(0)],
      ]);
      await expectLater(
        collect(
          source,
          const SummaryRequest(
            scope: SummaryScopeKind.hours,
            amount: 9223372036854775807,
          ),
        ),
        throwsA(
          isA<SummaryException>().having(
            (e) => e.code,
            'code',
            'invalid_request',
          ),
        ),
      );
      expect(source.initialized.isCompleted, false);
      expect(source.disposed, true);
    },
  );

  test(
    'UTF-8 upload bound refuses a large message without truncating it',
    () async {
      final source = _Source([
        [_entry(0, text: 'ą' * 200)],
      ]);
      await expectLater(
        const SummaryHistoryCollector(maxSourceBytes: 300).collect(
          source: source,
          request: const SummaryRequest(amount: 1),
          now: _now,
        ),
        throwsA(
          isA<SummaryException>().having(
            (e) => e.code,
            'code',
            'source_too_large',
          ),
        ),
      );
    },
  );

  test(
    'attachments retain placeholders with an honest coverage note',
    () async {
      final result = await collect(
        _Source([
          [_entry(0, text: '[Image; contents not read]', attachment: true)],
        ]),
        const SummaryRequest(amount: 1),
      );
      expect(result.messages.length, 1);
      expect(result.omittedMessages, 0);
      expect(result.complete, false);
      expect(result.coverageNote, contains('contents were not read'));
    },
  );

  test('no readable messages fails before an upload can be created', () async {
    await expectLater(
      collect(
        _Source([
          [_entry(0, omission: 'encrypted')],
        ]),
        const SummaryRequest(amount: 1),
      ),
      throwsA(
        isA<SummaryException>().having((e) => e.code, 'code', 'no_messages'),
      ),
    );
  });

  group('Matrix projection', () {
    late Room room;
    late Timeline timeline;

    setUp(() {
      room = Room(id: '!fixture:example.invalid', client: _Client());
      timeline = Timeline(
        room: room,
        chunk: TimelineChunk(events: []),
      );
    });
    tearDown(() => timeline.cancelSubscriptions());

    Event event(
      Map<String, dynamic> content, {
      String type = EventTypes.Message,
      String id = r'$fixture',
      Map<String, dynamic>? unsigned,
    }) => Event(
      room: room,
      type: type,
      content: content,
      eventId: id,
      senderId: '@contact:example.invalid',
      originServerTs: _now,
      unsigned: unsigned,
    );
    SummaryHistoryEntry? project(
      Event source, {
      String? transcript,
      bool hidden = false,
      SummaryReply? replyTo,
    }) => MatrixSummaryHistorySource.project(
      source,
      timeline: timeline,
      sender: 'Fixture participant',
      transcript: transcript,
      hidden: hidden,
      replyTo: replyTo,
    );

    test('edited content replaces original without counting edit events', () {
      final original = event({'msgtype': 'm.text', 'body': 'Old fixture text'});
      final edit = event({
        'msgtype': 'm.text',
        'body': '* New fixture text',
        'm.new_content': {'msgtype': 'm.text', 'body': 'New fixture text'},
        'm.relates_to': {'rel_type': 'm.replace', 'event_id': original.eventId},
      }, id: r'$edit');
      timeline.addAggregatedEvent(edit);
      expect(project(original)?.message?.text, 'New fixture text');
      expect(project(edit), null);
    });

    test('reply fallback is excluded from the model input', () {
      final source = event({
        'msgtype': 'm.text',
        'body':
            '> <@fixture:example.invalid> Quoted old content\n\nActual new reply',
        'm.relates_to': {
          'm.in_reply_to': {'event_id': r'$quoted'},
        },
      });
      expect(project(source)?.message?.text, 'Actual new reply');
    });

    group('quote of the answered message', () {
      Event replyTo(String id) => event({
        'msgtype': 'm.text',
        'body': '> <@contact:example.invalid> Network quote\n\nYes',
        'm.relates_to': {
          'm.in_reply_to': {'event_id': id},
        },
      }, id: r'$reply');
      SummaryReply? quote(Event? quoted, {bool hidden = false}) =>
          MatrixSummaryHistorySource.quote(
            replyTo(r'$quoted'),
            loaded: {if (quoted != null) quoted.eventId: quoted},
            read: (event) => project(event, hidden: hidden)?.message,
          );
      Event text(Map<String, dynamic> extra) => event({
        'msgtype': 'm.text',
        'body': 'Shall we meet? ${'x' * 500}',
        ...extra,
      }, id: r'$quoted');

      test('is short and names its sender', () {
        final reply = quote(text({}))!;
        expect(reply.sender, 'Fixture participant');
        expect(reply.text, startsWith('Shall we meet?'));
        expect(reply.text.length, SummaryReply.maxLength);
        expect(
          project(replyTo(r'$quoted'), replyTo: reply)!.message!.replyTo,
          same(reply),
        );
      });

      test('never comes from content that may not be sent', () {
        expect(quote(null), null, reason: 'not loaded');
        expect(quote(text({}), hidden: true), null, reason: 'hidden');
        for (final protection in [
          {
            'com.beeper.disappearing_timer': {
              'type': 'after_send',
              'timer': 60000,
            },
          },
          {'com.beeper.view_once': true},
          {'protected_content': true},
        ]) {
          expect(quote(text(protection)), null, reason: '$protection');
        }
        expect(
          quote(
            event(
              {},
              id: r'$quoted',
              unsigned: {
                'redacted_because': {
                  'type': EventTypes.Redaction,
                  'event_id': r'$redaction',
                  'sender': '@contact:example.invalid',
                  'origin_server_ts': _now.millisecondsSinceEpoch,
                  'content': {'redacts': r'$quoted'},
                },
              },
            ),
          ),
          null,
          reason: 'deleted',
        );
      });

      test('a thread fallback is not a reply', () {
        final inThread = event({
          'msgtype': 'm.text',
          'body': 'Yes',
          'm.relates_to': {
            'rel_type': 'm.thread',
            'event_id': r'$root',
            'is_falling_back': true,
            'm.in_reply_to': {'event_id': r'$quoted'},
          },
        });
        expect(
          MatrixSummaryHistorySource.quote(
            inThread,
            loaded: {r'$quoted': text({})},
            read: (event) => project(event)?.message,
          ),
          null,
        );
      });
    });

    test('a media filename is a placeholder rather than invented content', () {
      final source = event({
        'msgtype': 'm.image',
        'body': 'private-fixture.jpg',
      });
      final projected = project(source)!;
      expect(projected.message!.text, '[Image attachment; contents not read]');
      expect(projected.message!.text, isNot(contains('private-fixture.jpg')));
      expect(projected.unreadAttachment, true);
    });

    test('explicit media caption and existing transcript are retained', () {
      final source = event({
        'msgtype': 'm.audio',
        'body': 'A useful caption',
        'filename': 'fixture.ogg',
      });
      final projected = project(
        source,
        transcript: 'An existing fictional transcript',
      )!;
      expect(projected.message!.text, contains('existing transcript'));
      expect(
        projected.message!.text,
        contains('An existing fictional transcript'),
      );
      expect(projected.message!.text, contains('Caption: A useful caption'));
      expect(projected.unreadAttachment, false);
    });

    test(
      'disappearing and protected content cannot leak through transcripts',
      () {
        for (final protection in [
          {
            'com.beeper.disappearing_timer': {
              'type': 'after_send',
              'timer': 60000,
            },
          },
          {'com.beeper.view_once': true},
          {'protected_content': true},
        ]) {
          final source = event({
            'msgtype': 'm.audio',
            'body': 'fixture',
            ...protection,
          });
          final projected = project(
            source,
            transcript: 'Must never be uploaded',
          )!;
          expect(projected.message, null);
          expect(projected.omission, 'protected or disappearing');
        }
      },
    );

    test('hidden messages and non-message state cannot be included', () {
      expect(
        project(event({'msgtype': 'm.text', 'body': 'hidden'}), hidden: true),
        null,
      );
      expect(
        project(event({'name': 'Group'}, type: EventTypes.RoomName)),
        null,
      );
    });

    test('an edit cannot remove the original protective metadata', () {
      final original = event({
        'msgtype': 'm.audio',
        'body': 'fixture',
        'com.beeper.view_once': true,
      });
      timeline.addAggregatedEvent(
        event({
          'msgtype': 'm.audio',
          'body': '* fixture',
          'm.new_content': {'msgtype': 'm.audio', 'body': 'fixture'},
          'm.relates_to': {
            'rel_type': 'm.replace',
            'event_id': original.eventId,
          },
        }, id: r'$unprotected-edit'),
      );
      expect(
        project(original, transcript: 'Must not be included')?.message,
        null,
      );
      expect(project(original)?.omission, 'protected or disappearing');
    });

    test('unavailable bridge messages retain their last-N slot', () {
      final source = event({
        'msgtype': 'm.notice',
        'body': 'Waiting for this message',
        'fi.mau.whatsapp.undecryptable': true,
      });
      expect(project(source)?.omission, 'unavailable');
    });

    test('encrypted or deleted messages remain omitted slots', () {
      expect(
        project(
          event({'ciphertext': 'fixture'}, type: EventTypes.Encrypted),
        )!.omission,
        'encrypted',
      );
      final deleted = event(
        {},
        unsigned: {
          'redacted_because': {
            'type': EventTypes.Redaction,
            'event_id': r'$redaction',
            'sender': '@contact:example.invalid',
            'origin_server_ts': _now.millisecondsSinceEpoch,
            'content': {'redacts': r'$fixture'},
          },
        },
      );
      expect(project(deleted)!.omission, 'deleted');
    });

    test('poll questions are represented without inferring results', () {
      final source = event({
        'org.matrix.msc3381.poll.start': {
          'question': {'org.matrix.msc1767.text': 'Fictional decision?'},
          'answers': [
            {'id': 'yes', 'org.matrix.msc1767.text': 'Yes'},
          ],
        },
      }, type: PollEventContent.startType);
      expect(project(source)?.message?.text, '[Poll] Fictional decision?');
    });
  });
}
