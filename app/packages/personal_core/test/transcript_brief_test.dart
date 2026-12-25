// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:convert';

import 'package:personal_core/personal_core.dart';
import 'package:test/test.dart';

const _text =
    'Cześć, przekładam dostawę do garażu. Wyślij kierowcy kod do bramy. '
    'Dostawa będzie we wtorek około dziesiątej.';

const _source = SourceEventRef(
  conversation: ConversationRef(
    accountId: '@self:example.invalid',
    roomId: '!room:example.invalid',
  ),
  eventId: r'$voice',
);
const _entity = 'transcript:synthetic';
final _at = DateTime.utc(2026, 12, 24);

BriefPoint _point(
  String quote, {
  BriefPointKind kind = BriefPointKind.ask,
  String text = 'Wysłać kierowcy kod do bramy',
  String? when,
}) {
  final start = _text.indexOf(quote);
  return BriefPoint(
    kind: kind,
    text: text,
    start: start,
    end: start + quote.length,
    when: when,
  );
}

Map<String, Object?> _record(List<Object?> points, {int? length}) => {
  'v': 1,
  'length': length ?? _text.length,
  'points': points,
};

PersonalOperation _op(String id, String kind, Map<String, dynamic> payload) =>
    PersonalOperation(
      opId: id,
      kind: kind,
      entityId: _entity,
      baseRevision: payload['revision'] as int? ?? 0,
      createdAt: _at,
      payload: payload,
    );

Map<String, dynamic> _done(int revision, {String text = _text}) => {
  'id': _entity,
  'source': _source.toJson(),
  'state': 'done',
  'text': text,
  'kind': 'transcript',
  'revision': revision,
  'acceptedOpId': 'request',
};

PersonalReplica _replica() {
  final data = <String, Map<String, dynamic>>{};
  var ids = 0;
  return PersonalReplica(
    read: (key) async => data[key],
    write: (key, value) async => data[key] = value,
    newOperationId: () => 'local-${ids++}',
    clock: () => _at,
  )..restore(data);
}

void main() {
  test('only transcripts above forty words want a brief', () {
    expect(transcriptWantsBrief(List.filled(40, 'tak').join(' ')), isFalse);
    expect(transcriptWantsBrief(List.filled(41, 'tak').join(' ')), isTrue);
  });

  test('the summary grows with the note, to four sentences at most', () {
    int sentences(int words) =>
        transcriptSummarySentences(List.filled(words, 'tak').join(' '));
    expect([41, 100, 101, 280, 281, 560, 561, 5000].map(sentences), [
      1, 1, 2, 2, 3, 3, 4, 4, //
    ]);
  });

  test('a prose summary is its sentences, without the gist', () {
    final brief = TranscriptBrief.of(_text, [
      _point('Wyślij kierowcy kod', text: 'Prosi o kod do bramy'),
    ], prose: true)!;
    final read = TranscriptBrief.tryParse(
      jsonDecode(jsonEncode(brief.asReused().encode())),
      text: _text,
    )!;
    expect(read.prose, isTrue);
    expect(read.reused, isTrue);
    expect(
      transcriptSummaryText(read.summary(_text, 'Kod do bramy')),
      'Prosi o kod do bramy.',
    );
  });

  test('an older record is cut to the same length, its gist first', () {
    final brief = TranscriptBrief.of(_text, [
      _point('Wyślij kierowcy kod', text: 'Wyślij kod!'),
      _point('do bramy', text: 'Brama'),
    ])!;
    expect(brief.prose, isFalse);
    expect(brief.encode().containsKey('prose'), isFalse);
    expect(transcriptSummaryText(brief.summary(_text, 'Dostawa')), 'Dostawa.');
    final long = List.filled(150, 'tak').join(' ');
    expect(
      transcriptSummaryText(brief.summary(long, 'Dostawa')),
      'Dostawa. Wyślij kod!',
    );
    expect(
      transcriptSummaryText(brief.summary(long, null)),
      'Wyślij kod! Brama.',
    );
  });

  test('a brief survives its record', () {
    final brief = TranscriptBrief.of(_text, [
      _point('Wyślij kierowcy kod'),
      _point(
        'Dostawa będzie we wtorek',
        kind: BriefPointKind.date,
        text: 'Dostawa we wtorek',
        when: 'we wtorek',
      ),
    ])!;
    final json = jsonDecode(jsonEncode(brief.encode()));
    final read = TranscriptBrief.tryParse(json, text: _text)!;
    expect(read.located, isTrue);
    expect(read.reused, isFalse);
    expect(read.points.map((p) => p.kind), [
      BriefPointKind.ask,
      BriefPointKind.date,
    ]);
    expect(read.points.first.when, isNull);
    expect(read.points.last.when, 'we wtorek');
    expect(
      _text.substring(read.points.first.start!, read.points.first.end),
      'Wyślij kierowcy kod',
    );
    final copy = TranscriptBrief.tryParse(
      read.asReused().encode(),
      text: _text,
    )!;
    expect(copy.reused, isTrue);
    expect(copy.points, hasLength(2));
  });

  test('broken points are left out, an unknown kind is information', () {
    Map<String, Object?> point(Object? text, Object? start, Object? end) => {
      'kind': 'ask',
      'text': text,
      'start': start,
      'end': end,
    };
    final brief = TranscriptBrief.tryParse(
      _record([
        point('Beyond the text', 0, _text.length + 1),
        point('Backwards', 9, 4),
        point('Negative', -1, 4),
        point('x' * (transcriptBriefPointMaxChars + 1), 0, 4),
        point('  ', 0, 4),
        point(7, 0, 4),
        'not a point',
        {...point('A newer kind', 0, 4), 'kind': 'joke', 'when': 'wtorek'},
      ]),
      text: _text,
    )!;
    expect(brief.points, hasLength(1));
    expect(brief.points.single.kind, BriefPointKind.info);
    expect(brief.points.single.when, isNull);
    expect(
      TranscriptBrief.tryParse(
        _record([for (var i = 0; i < 9; i++) point('Point $i', i, i + 1)]),
        text: _text,
      )!.points,
      hasLength(transcriptBriefMaxPoints),
    );
    for (final bad in [
      null,
      'text',
      _record([]),
      {
        ..._record([point('Ok', 0, 4)]),
        'v': 2,
      },
      _record([point('Another text', 0, 4)], length: _text.length + 5),
    ]) {
      expect(TranscriptBrief.tryParse(bad, text: _text), isNull);
    }
  });

  test('a preview shows its points without places in the text', () {
    const preview = 'Cześć, przekładam$transcriptPreviewSuffix';
    final brief = TranscriptBrief.tryParse(
      TranscriptBrief.of(_text, [_point('Wyślij kierowcy kod')])!.encode(),
      text: preview,
    )!;
    expect(brief.points, hasLength(1));
    expect(brief.located, isFalse);
  });

  test('a point may have no place, but never half of one', () {
    final brief = TranscriptBrief.of(_text, const [
      BriefPoint(kind: BriefPointKind.ask, text: 'Wysłać kod'),
      BriefPoint(kind: BriefPointKind.ask, text: 'Zadzwonić'),
      BriefPoint(kind: BriefPointKind.ask, text: 'Pół miejsca', start: 3),
    ])!;
    expect(brief.points.map((p) => p.text), ['Wysłać kod', 'Zadzwonić']);
    final record = brief.encode();
    expect((record['points'] as List).first, {
      'kind': 'ask',
      'text': 'Wysłać kod',
    });
    final read = TranscriptBrief.tryParse(record, text: _text)!;
    expect(read.located, isTrue);
    expect(read.points, hasLength(2));
    expect(read.points.first.start, isNull);
  });

  test('repeats go, and so do the last points beyond the byte limit', () {
    final brief = TranscriptBrief.of(_text, [
      _point('Wyślij kierowcy kod'),
      _point('Wyślij kierowcy kod', text: 'Podać kod'),
      _point('do bramy'),
      // The same words may prove a request and its date.
      _point('Wyślij kierowcy kod', kind: BriefPointKind.date, text: 'Wtorek'),
    ])!;
    expect(brief.points.map((p) => p.text), [
      'Wysłać kierowcy kod do bramy',
      'Wtorek',
    ]);
    final full = TranscriptBrief.of(_text, [
      for (var i = 0; i < 5; i++)
        BriefPoint(
          kind: BriefPointKind.date,
          text: '$i${'ż' * (transcriptBriefPointMaxChars - 1)}',
          start: i,
          end: i + 4,
          when: 'ż' * transcriptBriefWhenMaxChars,
        ),
    ])!;
    expect(full.points, hasLength(3));
    expect(full.points.first.text, startsWith('0'));
    expect(
      utf8.encode(jsonEncode(full.asReused().encode())).length,
      lessThanOrEqualTo(transcriptBriefMaxBytes),
    );
    expect(TranscriptBrief.of(_text, const []), isNull);
  });

  test('a job carries the brief and keeps the old shape without one', () {
    final record = TranscriptBrief.of(_text, [
      _point('Wyślij kierowcy kod'),
    ])!.encode();
    final json = TranscriptionJob(
      id: 't',
      source: _source,
      state: JobState.done,
      text: _text,
      brief: record,
    ).toJson();
    expect(TranscriptionJob.fromJson(json).brief, record);
    expect(TranscriptionJob.fromJson({...json, 'text': null}).brief, isNull);
    expect(
      const TranscriptionJob(
        id: 't',
        source: _source,
        state: JobState.done,
        text: _text,
      ).toJson().containsKey('brief'),
      isFalse,
    );
  });

  test('playback starts where the quoted words are spoken', () {
    const text = 'Jedno zdanie na początek. Drugie zdanie jest dalej.';
    final second = text.indexOf('Drugie');
    final exact = TranscriptTiming.tryParse(
      TranscriptTiming.encode(
        segments: [
          TranscriptSpan(
            start: Duration.zero,
            end: const Duration(seconds: 4),
            textStart: 0,
            textEnd: second - 1,
          ),
          TranscriptSpan(
            start: const Duration(seconds: 10),
            end: const Duration(seconds: 14),
            textStart: second,
            textEnd: text.length,
          ),
        ],
      ),
      text,
    )!;
    expect(transcriptPositionAt(exact, text, 3), Duration.zero);
    expect(
      transcriptPositionAt(exact, text, second),
      const Duration(seconds: 10),
    );
    // Estimated lines drift: a little early, never before the start.
    final estimated = TranscriptTiming.approximate(
      text,
      const Duration(seconds: 20),
    );
    final line = estimated.lines.firstWhere((l) => l.text.contains('Drugie'));
    expect(
      transcriptPositionAt(estimated, text, second),
      line.start - transcriptBriefApproximateLead,
    );
    expect(transcriptPositionAt(estimated, text, 0), Duration.zero);
  });

  group('replica', () {
    final record = TranscriptBrief.of(_text, [
      _point('Wyślij kierowcy kod'),
    ])!.encode();

    test('a new text without a brief removes the old one', () async {
      final r = _replica();
      await r.acceptResult(
        _op('a', 'transcript.result', {..._done(3), 'brief': record}),
      );
      expect(
        TranscriptBrief.tryParse(r.transcripts[_entity]!.brief, text: _text),
        isNotNull,
      );
      // A refusal carries no text and changes nothing about it.
      await r.acceptResult(
        _op('b', 'transcript.result', {
          'id': _entity,
          'state': 'conflict',
          'actualState': 'done',
          'errorCode': 'brief_failed',
          'revision': 3,
        }),
      );
      expect(r.transcripts[_entity]!.state, JobState.done);
      expect(r.transcripts[_entity]!.text, _text);
      expect(r.transcripts[_entity]!.brief, isNotNull);
      await r.acceptResult(
        _op('c', 'transcript.result', _done(5, text: 'Inaczej.')),
      );
      expect(r.transcripts[_entity]!.brief, isNull);
    });

    test('an unanswered brief request never blocks another command', () async {
      final r = _replica();
      await r.acceptResult(_op('a', 'transcript.result', _done(3)));
      final first = await r.stageCommand('transcript.brief', _entity, {
        'id': _entity,
      });
      final second = await r.stageCommand('transcript.brief', _entity, {
        'id': _entity,
      });
      expect(second.opId, isNot(first.opId));
      expect(r.pending.keys, [second.opId]);
      await r.stageCommand('transcript.request', _entity, {'id': _entity});
      expect(r.pending.values.single.kind, 'transcript.request');
    });
  });
}
