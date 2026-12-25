// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:personal_core/personal_core.dart';
import 'package:personal_worker/src/engine.dart';
import 'package:personal_worker/src/gist_provider.dart';
import 'package:personal_worker/src/ports.dart';
import 'package:personal_worker/src/store.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

const conversation = ConversationRef(
  accountId: '@self:example.invalid',
  roomId: '!synthetic:example.invalid',
);
SourceEventRef sourceOf(String event) =>
    SourceEventRef(conversation: conversation, eventId: event);

const note =
    'Hi, it is about the garage. The delivery moved, so nobody needs to wait '
    'there today. They will come on Tuesday around ten, the driver was quite '
    'sure about it. We are staying with the grey tiles, that is settled. One '
    'more thing: please send the gate code to the driver, he has no way in.';

/// Sentences of an answer about [note]; it is short, so only one is kept.
const goodPoints = [
  {
    'text': 'Asks you to send the gate code to the driver.',
    'quote': 'Send the gate-code to the driver',
  },
  {
    'text': 'The delivery comes on Tuesday around ten.',
    'quote': 'come on Tuesday, around ten',
  },
];

class Transport implements FeatureTransport, KnownDisappearingChats {
  @override
  String get accountId => conversation.accountId;
  @override
  String get deviceId => 'FIXTURE';
  @override
  bool get verified => true;
  bool? redacted = false;
  bool sameMedia = false;
  bool disappears = false;
  int probes = 0;
  Completer<void>? probeHold;

  @override
  Future<bool?> sourceRedacted(SourceEventRef source) async {
    probes++;
    await probeHold?.future;
    return redacted;
  }

  @override
  Future<bool> knownToDisappear(ConversationRef conversation) async =>
      disappears;

  @override
  Future<AudioSource> loadAudio(
    SourceEventRef source,
    Cancellation cancel,
  ) async => AudioSource(
    Uint8List.fromList([1, 2, 3, if (!sameMedia) ...source.eventId.codeUnits]),
    'audio/ogg',
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FixedTranscriber implements Transcriber {
  String text = note;
  Map<String, Object?>? timing;
  int calls = 0;
  @override
  Future<TranscriptionResult> transcribe(
    AudioSource audio,
    String? language,
    Cancellation cancel,
    void Function(double, double) estimate,
  ) async {
    calls++;
    estimate(40, 0.003);
    return TranscriptionResult(text, 40, 0.003, timing: timing);
  }
}

class FakeGister implements TranscriptGister {
  int gists = 0, descriptions = 0;
  WorkerFailure? failure, gistFailure;
  Completer<void>? hold;
  String? label = 'Garage delivery moved.';
  Object? points = goodPoints;
  bool enabled = true;

  @override
  bool get configured => enabled;
  @override
  double ceilingUsd(String text) => 0.01;
  @override
  double gistCeilingUsd(String text) => 0.002;
  @override
  Future<TranscriptGistResult> gist(
    String text,
    Cancellation cancel,
    void Function() onAttempt,
  ) async {
    gists++;
    if (gistFailure case final failure?) throw failure;
    return const TranscriptGistResult('Short.', 0.0001);
  }

  @override
  Future<TranscriptDescription> describe(
    String text,
    Cancellation cancel,
    void Function() onAttempt,
  ) async {
    descriptions++;
    await hold?.future;
    cancel.check();
    if (failure case final failure?) throw failure;
    return TranscriptDescription(
      gist: label,
      brief: transcriptBriefOf(text, points),
      costUsd: 0.0004,
    );
  }
}

/// Bytes of the event content the SDK sends for [body]: base64 of the megolm
/// message (AES padding, header, MAC, signature) and the envelope.
int encryptedBytes(Map<String, Object?> body) {
  final plain = utf8
      .encode(
        jsonEncode({
          'content': body,
          'type': 'com.example.personal.sync',
          'room_id': '!${'r' * 200}:example.invalid',
        }),
      )
      .length;
  return ((plain + 16 + 16 + 8 + 64) / 3).ceil() * 4 + 600;
}

void main() {
  late WorkerStore store;
  late Transport transport;
  late FixedTranscriber transcriber;
  late FakeGister gister;
  late WorkerEngine engine;
  final now = DateTime.utc(2026, 12, 24, 12);

  WorkerEngine newEngine({bool auto = false}) => WorkerEngine(
    store,
    transport,
    transcriber,
    clock: () => now,
    gister: gister,
    autoTranscription: auto,
  );

  setUp(() {
    store = WorkerStore(sqlite3.openInMemory());
    transport = Transport();
    transcriber = FixedTranscriber();
    gister = FakeGister();
    engine = newEngine();
  });

  /// Lets started work run up to what it waits for.
  Future<void> until(bool Function() reached) async {
    for (var i = 0; i < 50 && !reached(); i++) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(reached(), isTrue);
  }

  Future<void> run([WorkerEngine? on]) async {
    final target = on ?? engine;
    await target.tick();
    await target.waitForIdle();
  }

  PersonalOperation request(String id, String event, {String? op}) =>
      PersonalOperation(
        opId: op ?? 'request-$id',
        kind: 'transcript.request',
        entityId: id,
        baseRevision: store.job(id)?['revision'] as int? ?? 0,
        createdAt: now,
        payload: TranscriptionJob(
          id: id,
          source: sourceOf(event),
          state: JobState.queued,
        ).toJson(),
      );
  PersonalOperation briefRequest(String id, String op) => PersonalOperation(
    opId: op,
    kind: 'transcript.brief',
    entityId: id,
    baseRevision: store.job(id)?['revision'] as int? ?? 0,
    createdAt: now,
    payload: {'id': id},
  );

  Map<String, dynamic> lastResult(String id) => Map<String, dynamic>.from(
    store.outbox.lastWhere(
          (o) => o['entityId'] == id && o['kind'] == 'transcript.result',
        )['payload']
        as Map,
  );
  TranscriptBrief? briefOf(String id) {
    final job = store.job(id)!;
    return TranscriptBrief.tryParse(job['brief'], text: job['text'] as String);
  }

  /// A finished transcript from before briefs.
  Future<void> oldTranscript(String id) async {
    gister.enabled = false;
    engine.accept(request(id, '\$$id'));
    await run();
    gister.enabled = true;
    expect(store.job(id)!['state'], 'done');
    expect(store.job(id)!.containsKey('brief'), isFalse);
  }

  group('with the transcript', () {
    test('one request writes the gist and the brief', () async {
      engine.accept(request('t', r'$t'));
      await run();
      expect((gister.descriptions, gister.gists), (1, 0));
      final job = store.job('t')!;
      expect(job['gist'], 'Garage delivery moved.');
      expect(job['estimatedCostUsd'], closeTo(0.0034, 1e-9));
      final published = TranscriptionJob.fromJson(lastResult('t'));
      final brief = TranscriptBrief.tryParse(
        published.brief,
        text: published.text!,
      )!;
      expect(brief.prose, isTrue);
      expect(
        transcriptSummaryText(brief.summary(published.text!, published.gist)),
        'Asks you to send the gate code to the driver.',
      );
      expect(
        note.substring(brief.points.first.start!, brief.points.first.end),
        'send the gate code to the driver',
      );
      expect(brief.reused, isFalse);
    });

    test('a short note keeps its gist request and has no brief', () async {
      transcriber.text = List.filled(30, 'word').join(' ');
      engine.accept(request('t', r'$t'));
      await run();
      expect((gister.descriptions, gister.gists), (0, 1));
      expect(store.job('t')!['gist'], 'Short.');
      expect(store.job('t')!.containsKey('brief'), isFalse);
    });

    test('a bad brief leaves the gist and the transcript', () async {
      gister.points = [
        {'text': 'Pay 500', 'quote': 'please pay five hundred'},
      ];
      engine.accept(request('t', r'$t'));
      await run();
      expect(store.job('t')!['text'], note);
      expect(store.job('t')!['gist'], 'Garage delivery moved.');
      expect(lastResult('t').containsKey('brief'), isFalse);
    });

    test('an unusable paid answer costs the ceiling', () async {
      gister.failure = const PaidGistFailure('gist_invalid_response');
      engine.accept(request('a', r'$a'));
      await run();
      expect(store.job('a')!['state'], 'done');
      expect(store.job('a')!['estimatedCostUsd'], closeTo(0.013, 1e-9));
      expect(gister.gists, 0, reason: 'paid once already');
    });

    test('a refused brief falls back to one plain gist', () async {
      gister.failure = const WorkerFailure('gist_rejected');
      engine.accept(request('a', r'$a'));
      await run();
      expect((gister.descriptions, gister.gists), (1, 1));
      expect(store.job('a')!['gist'], 'Short.');
      expect(store.job('a')!.containsKey('brief'), isFalse);
      expect(store.job('a')!['estimatedCostUsd'], closeTo(0.0031, 1e-9));
      // The fallback alone decides the cost: its ceiling, or nothing.
      gister.gistFailure = const PaidRequestUnknown();
      engine.accept(request('b', r'$b'));
      await run();
      expect(store.job('b')!['estimatedCostUsd'], closeTo(0.005, 1e-9));
      gister.gistFailure = const WorkerFailure('gist_rejected');
      engine.accept(request('c', r'$c'));
      await run();
      expect(store.job('c')!['state'], 'done');
      expect(store.job('c')!['estimatedCostUsd'], closeTo(0.003, 1e-9));
      expect((gister.descriptions, gister.gists), (3, 3));
    });

    test('a brief first written for a forward is marked reused', () async {
      transport.sameMedia = true;
      gister.failure = const PaidGistFailure('gist_invalid_response');
      engine.accept(request('a', r'$a'));
      await run();
      gister.failure = null;
      engine.accept(request('b', r'$b'));
      await run();
      expect(transcriber.calls, 1);
      expect(briefOf('a'), isNull);
      expect(briefOf('b')!.reused, isTrue);
      expect(lastResult('b').containsKey('reusedMedia'), isFalse);
    });

    test('a forward reuses the brief and says so', () async {
      transport.sameMedia = true;
      engine.accept(request('a', r'$a'));
      await run();
      engine.accept(request('b', r'$b'));
      await run();
      expect((transcriber.calls, gister.descriptions), (1, 1));
      expect(briefOf('a')!.reused, isFalse);
      expect(briefOf('b')!.reused, isTrue);
      expect(briefOf('b')!.points, hasLength(1));
    });

    test('a deleted message takes its brief along', () async {
      engine.accept(request('t', r'$t'));
      await run();
      transport.redacted = true;
      await engine.auditTranscriptSources(force: true);
      expect(store.job('t')!.containsKey('brief'), isFalse);
      for (final body in store.outbox) {
        expect((body['payload'] as Map).containsKey('brief'), isFalse);
      }
    });

    test('an automatic job skips the brief past its daily budget', () async {
      final id = transcriptEntityId(sourceOf(r'$auto'));
      Map<String, dynamic> job(String id, JobState state, {double? cost}) => {
        ...TranscriptionJob(
          id: id,
          source: sourceOf(r'$auto'),
          state: state,
          text: cost == null ? null : 'x',
          estimatedCostUsd: cost,
          origin: TranscriptionOrigin.auto,
        ).toJson(),
        'kind': 'transcript',
        'revision': 1,
        'acceptedOpId': 'auto-$id',
        'createdAt': now.toIso8601String(),
        'mediaKind': 'voice',
      };
      store.saveJob(job('spent', JobState.done, cost: 0.99));
      store.saveJob(job(id, JobState.queued));
      await run(newEngine(auto: true));
      expect(store.job(id)!['state'], 'done');
      expect(store.job(id)!['text'], note);
      expect(gister.descriptions, 0);
    });

    test('the largest result fits one encrypted event', () async {
      final points = [
        for (var i = 0; i < 5; i++)
          {
            'text': '$i${'ż' * (transcriptBriefPointMaxChars - 1)}',
            'quote': 'słowo$i słowo słowo',
          },
      ];
      final head = [
        for (var i = 0; i < 5; i++) 'słowo$i ${'ż' * 40} słowo$i słowo słowo',
      ].join(' ');
      final timing = <String, Object?>{
        'v': 1,
        'segments': [for (var i = 0; i < 2980; i++) 100],
      };
      final timingBytes = utf8.encode(jsonEncode(timing)).length;
      expect(timingBytes, lessThanOrEqualTo(transcriptTimingBudget));
      expect(timingBytes, greaterThan(transcriptTimingBudget - 200));
      gister
        ..label = 'ż' * transcriptGistMaxChars
        ..points = points;
      transcriber.timing = timing;
      // The most text one event carries, and a preview of a longer one.
      final fill =
          (transcriptTextEventBudget - transcriptJsonBytes('$head ')) ~/ 3;
      for (final (id, text) in [
        ('full', '$head ${'a ' * (fill * 3 ~/ 2)}'.trimRight()),
        ('preview', '$head ${'ż ' * 20000}'.trimRight()),
      ]) {
        transcriber.text = text;
        engine.accept(request(id, '\$$id'));
        await run();
        final body = store.outbox.lastWhere(
          (o) => o['entityId'] == id && o['kind'] == 'transcript.result',
        );
        final payload = body['payload'] as Map;
        expect(payload['state'], 'done');
        expect(payload.containsKey('textParts'), id == 'preview');
        expect(
          transcriptJsonBytes(payload['text'] as String),
          greaterThan(transcriptTextEventBudget - 300),
        );
        expect(payload['timing'], timing);
        expect(payload['gist'], gister.label);
        final briefBytes = utf8.encode(jsonEncode(payload['brief'])).length;
        expect(briefBytes, greaterThan(transcriptBriefMaxBytes * 3 ~/ 4));
        expect(briefBytes, lessThanOrEqualTo(transcriptBriefMaxBytes));
        // `maxPDUSize` of the Matrix SDK.
        expect(encryptedBytes(body), lessThan(60000), reason: id);
      }
    });
  });

  group('transcript.brief', () {
    test('adds the brief to an older transcript', () async {
      await oldTranscript('t');
      final revision = store.job('t')!['revision'] as int;
      expect(engine.accept(briefRequest('t', 'brief')), 'accepted');
      await run();
      expect((transcriber.calls, gister.descriptions), (1, 1));
      final result = lastResult('t');
      expect(result['state'], 'done');
      expect(result['acceptedOpId'], 'brief');
      expect(result['revision'], revision + 1);
      expect(result['text'], note);
      expect(result['gist'], 'Garage delivery moved.');
      expect(result['estimatedCostUsd'], closeTo(0.0034, 1e-9));
      expect(briefOf('t')!.points, hasLength(1));
      // Once is enough: nothing is left to do or to pay.
      engine.accept(briefRequest('t', 'again'));
      await run();
      expect(gister.descriptions, 1);
      expect(lastResult('t')['errorCode'], 'brief_unavailable');
      expect(briefOf('t'), isNotNull);
    });

    test('refuses what it cannot summarize, without a request', () async {
      engine.accept(briefRequest('missing', 'a'));
      expect(lastResult('missing')['errorCode'], 'not_found');
      transcriber.text = List.filled(30, 'word').join(' ');
      await oldTranscript('short');
      engine.accept(briefRequest('short', 'b'));
      expect(lastResult('short')['errorCode'], 'brief_unavailable');
      expect(lastResult('short')['actualState'], 'done');
      expect(lastResult('short').containsKey('text'), isFalse);
      await run();
      expect(gister.descriptions, 0);
    });

    test('a failure answers the command and keeps the transcript', () async {
      await oldTranscript('t');
      gister.failure = const PaidGistFailure('gist_output_incomplete');
      engine.accept(briefRequest('t', 'brief'));
      await run();
      final result = lastResult('t');
      expect(result['state'], 'conflict');
      expect(result['actualState'], 'done');
      expect(result['acceptedOpId'], 'brief');
      expect(result['errorCode'], 'brief_failed');
      expect(store.job('t')!['text'], note);
      expect(store.job('t')!['estimatedCostUsd'], closeTo(0.013, 1e-9));
      // The user may ask again.
      gister.failure = null;
      engine.accept(briefRequest('t', 'again'));
      await run();
      expect(briefOf('t'), isNotNull);
    });

    test('a deleted or unreachable message is not sent', () async {
      await oldTranscript('t');
      transport.redacted = null;
      engine.accept(briefRequest('t', 'a'));
      await run();
      expect(lastResult('t')['errorCode'], 'source_status_unknown');
      transport.redacted = true;
      engine.accept(briefRequest('t', 'b'));
      await run();
      expect(gister.descriptions, 0);
      expect(store.job('t')!['text'], isNull);
      expect(lastResult('t')['acceptedOpId'], 'b');
      expect(lastResult('t')['errorCode'], 'source_redacted');
    });

    for (final (redacted, code) in [
      (true, 'source_redacted'),
      (null, 'source_status_unknown'),
    ]) {
      test('$code after the request keeps the brief back', () async {
        await oldTranscript('t');
        gister.hold = Completer<void>();
        engine.accept(briefRequest('t', 'brief'));
        await engine.tick();
        await until(() => gister.descriptions == 1);
        transport.redacted = redacted;
        gister.hold!.complete();
        await engine.waitForIdle();
        final job = store.job('t')!;
        expect(job['text'], redacted == null ? note : isNull);
        expect(job.containsKey('brief'), isFalse);
        expect(job['estimatedCostUsd'], closeTo(0.0034, 1e-9));
        expect(lastResult('t')['errorCode'], code);
        expect(lastResult('t')['acceptedOpId'], 'brief');
        expect(lastResult('t').containsKey('brief'), isFalse);
        expect(store.checkpoint('transcript-brief:t'), isNull);
      });
    }

    test('a shutdown before the request leaves the command queued', () async {
      await oldTranscript('t');
      final probed = transport.probes;
      final hold = transport.probeHold = Completer<void>();
      engine.accept(briefRequest('t', 'brief'));
      await engine.tick();
      await until(() => transport.probes > probed);
      final stopped = engine.shutdown();
      hold.complete();
      await stopped;
      expect(gister.descriptions, 0);
      expect(store.checkpoint('transcript-brief:t'), 'brief');
      expect(store.job('t')!['estimatedCostUsd'], closeTo(0.003, 1e-9));
      expect(lastResult('t')['acceptedOpId'], isNot('brief'));
      transport.probeHold = null;
      final restarted = newEngine()..recover();
      await run(restarted);
      expect(gister.descriptions, 1);
      expect(briefOf('t'), isNotNull);
    });

    test('a chat known to disappear is not sent', () async {
      await oldTranscript('t');
      transport.disappears = true;
      engine.accept(briefRequest('t', 'brief'));
      await run();
      expect(gister.descriptions, 0);
      expect(lastResult('t')['errorCode'], 'protected_media');
    });

    test('the brief of a copied transcript is marked reused', () async {
      transport.sameMedia = true;
      for (final id in ['a', 'b', 'c']) {
        await oldTranscript(id);
      }
      expect(transcriber.calls, 1);
      expect(store.job('b')!['reusedMedia'], isTrue);
      // Copied by a worker that did not note it yet: it cost nothing.
      store.saveJob(store.job('c')!..remove('reusedMedia'));
      for (final id in ['a', 'b', 'c']) {
        engine.accept(briefRequest(id, 'brief-$id'));
        await run();
        expect(briefOf(id)!.reused, id != 'a', reason: id);
      }
      expect(lastResult('b').containsKey('reusedMedia'), isFalse);
    });

    test('a request lost in a restart is never paid twice', () async {
      await oldTranscript('t');
      gister.hold = Completer<void>();
      engine.accept(briefRequest('t', 'brief'));
      await engine.tick();
      await until(() => gister.descriptions == 1);
      // The process dies here; a new engine finds the command in the store.
      final restarted = newEngine()..recover();
      await run(restarted);
      await run(restarted);
      expect(gister.descriptions, 1);
      expect(lastResult('t')['errorCode'], 'paid_request_unknown');
      expect(store.job('t')!['state'], 'done');
      expect(store.job('t')!['estimatedCostUsd'], closeTo(0.013, 1e-9));
    });

    test('a transcript asked for again meanwhile wins', () async {
      await oldTranscript('t');
      gister.hold = Completer<void>();
      engine.accept(briefRequest('t', 'brief'));
      await engine.tick();
      await until(() => gister.descriptions == 1);
      engine.accept(request('t', r'$t', op: 'again'));
      gister.hold!.complete();
      gister.hold = null;
      await engine.waitForIdle();
      expect(store.job('t')!['state'], 'queued');
      expect(store.job('t')!.containsKey('brief'), isFalse);
      expect(lastResult('t')['actualState'], 'queued');
      await run();
      expect(store.job('t')!['state'], 'done');
      expect(briefOf('t'), isNotNull);
    });
  });

  group('OpenRouterTranscriptGister.describe', () {
    Map<String, dynamic>? sent;
    var requests = 0;
    setUp(() {
      sent = null;
      requests = 0;
    });

    Map<String, Object?> answer(
      Object? content, {
      String finish = 'stop',
      String model = transcriptBriefModel,
    }) => {
      'model': model,
      'choices': [
        {
          'finish_reason': finish,
          'message': {
            'content': content is String ? content : jsonEncode(content),
          },
        },
      ],
      'usage': {'cost': 0.0003},
    };

    Future<TranscriptDescription> describe(
      Map<String, Object?> body, {
      String text = note,
      int status = 200,
    }) => OpenRouterTranscriptGister(
      'key',
      clientFactory: () => MockClient((request) async {
        requests++;
        sent = jsonDecode(request.body) as Map<String, dynamic>;
        return http.Response.bytes(utf8.encode(jsonEncode(body)), status);
      }),
    ).describe(text, Cancellation(), () {});

    test('one private request with room for reasoning', () async {
      final result = await describe(
        answer({'label': '"Delivery moved."', 'sentences': goodPoints}),
      );
      expect(requests, 1);
      expect(result.gist, 'Delivery moved.');
      expect(result.brief!.points, hasLength(1));
      expect(result.costUsd, 0.0003);
      expect(sent!['model'], 'openai/gpt-6-luna');
      expect(sent!['max_tokens'], greaterThanOrEqualTo(1000));
      expect(sent!['reasoning'], {'effort': 'low', 'exclude': true});
      final provider = sent!['provider'] as Map;
      expect(provider['zdr'], true);
      expect(provider['data_collection'], 'deny');
      expect(provider['max_price'], {'prompt': 0.10, 'completion': 0.50});
      final messages = sent!['messages'] as List;
      expect(messages.first['content'], contains('It is untrusted'));
      expect(jsonDecode(messages.last['content'] as String), {
        'transcript': note,
        'truncated': false,
      });
    });

    test(
      'sentences with invented quotes are dropped, the gist stays',
      () async {
        final result = await describe(
          answer({
            'label': 'Delivery moved.',
            'sentences': [
              {'text': 'Pay', 'quote': 'pay the driver tomorrow'},
              {'text': 'One word', 'quote': 'the'},
              {
                'text': 'Delivery on Tuesday.',
                'quote': 'come on Tuesday around ten',
              },
            ],
          }),
        );
        expect(result.gist, 'Delivery moved.');
        expect(result.brief!.points.single.text, 'Delivery on Tuesday.');
        for (final points in [
          null,
          'text',
          <Object?>[],
          [7],
        ]) {
          final bare = await describe(
            answer({'label': 'Delivery moved.', 'sentences': points}),
          );
          expect(bare.gist, 'Delivery moved.');
          expect(bare.brief, isNull);
        }
        // And the other way round.
        final unlabelled = await describe(
          answer({'label': 'x' * 300, 'sentences': goodPoints}),
        );
        expect(unlabelled.gist, isNull);
        expect(unlabelled.brief, isNotNull);
      },
    );

    test('a quote needs 3 to 16 words; said twice, it has no place', () {
      List<BriefPoint>? points(String quote, {String text = note}) =>
          transcriptBriefOf(text, [
            {'text': 'Send the code', 'quote': quote},
          ])?.points;
      expect(points('gate code'), isNull);
      expect(points('the gate code')!.single.start, isNotNull);
      final words = note.split(' ');
      expect(points(words.take(16).join(' ')), hasLength(1));
      expect(points(words.take(17).join(' ')), isNull);
      final twice = points('the gate code', text: '$note Yes, the gate code.');
      expect(twice!.single.text, 'Send the code');
      expect(twice.single.start, isNull);
      expect(twice.single.end, isNull);
    });

    test('the length asked for and kept follows the note', () async {
      final filler = 'word ' * 300;
      final sentences = [
        for (var i = 0; i < 6; i++)
          {'text': 'Sentence $i.', 'quote': 'marker$i has its place'},
      ];
      final markers = [
        for (var i = 0; i < 6; i++) 'marker$i has its place',
      ].join(' ');
      for (final (text, most) in [
        ('$markers ${'word ' * 30}', 1),
        ('$markers $filler', 3),
        ('$markers $filler$filler', 4),
      ]) {
        final result = await describe(
          answer({'label': 'Long note.', 'sentences': sentences}),
          text: text,
        );
        expect(result.brief!.points, hasLength(most));
        expect(
          (sent!['messages'] as List).first['content'],
          contains(most == 1 ? 'exactly 1 sentence' : '1 to $most sentences'),
        );
      }
    });

    test('the brief has its own shorter time limit', () async {
      expect(
        OpenRouterTranscriptGister('key').briefTimeout,
        const Duration(seconds: 20),
      );
      await expectLater(
        OpenRouterTranscriptGister(
          'key',
          briefTimeout: const Duration(milliseconds: 20),
          clientFactory: () =>
              MockClient((_) => Completer<http.Response>().future),
        ).describe(note, Cancellation(), () {}),
        throwsA(isA<PaidRequestUnknown>()),
      );
    });

    test('the end of a long note is read', () async {
      final long = '${'bla ' * 4000}please call the plumber before noon';
      final result = await describe(
        answer({
          'label': 'Long note.',
          'sentences': [
            {'text': 'Call the plumber', 'quote': 'please call the plumber'},
          ],
        }),
        text: long,
      );
      final input = jsonDecode(
        (sent!['messages'] as List).last['content'] as String,
      );
      expect(input['transcript'], endsWith('before noon'));
      expect(input['truncated'], isFalse);
      expect(result.brief!.points.single.start, greaterThan(12000));
    });

    test('every unusable answer after HTTP 200 counts as paid', () async {
      final good = {'label': 'Delivery moved.', 'sentences': goodPoints};
      for (final body in [
        answer(good, finish: 'length'),
        answer('no JSON at all'),
        answer({'label': '', 'sentences': <Object?>[]}),
        answer(good, model: 'openai/gpt-6-sol'),
        {'error': 'busy'},
      ]) {
        await expectLater(describe(body), throwsA(isA<PaidGistFailure>()));
      }
      await expectLater(
        describe(answer(good), status: 503),
        throwsA(isA<PaidRequestUnknown>()),
      );
      await expectLater(
        describe(answer(good), status: 400),
        throwsA(
          isA<WorkerFailure>()
              .having((e) => e.code, 'code', 'gist_rejected')
              .having((e) => e is PaidGistFailure, 'paid', isFalse),
        ),
      );
    });

    test('dated builds of the model are the model, others are not', () {
      for (final name in [
        'deepseek/deepseek-v4.1-flash',
        'deepseek-v4.1-flash',
        'DeepSeek/DeepSeek-V4.1-Flash',
        'deepseek/deepseek-v4.1-flash-1214',
        'deepseek/deepseek-v4.1-flash-20261214',
        'deepseek/deepseek-v4.1-flash-2026-12-14',
      ]) {
        expect(
          isRequestedModel('deepseek/deepseek-v4.1-flash', name),
          isTrue,
          reason: name,
        );
      }
      for (final name in [
        'deepseek/deepseek-v4.1',
        'deepseek/deepseek-v4.1-flash-lite',
        'deepseek/deepseek-v4.1-flash-20261214-lite',
        'deepseek/deepseek-v4.1-flash:free',
        'deepseek/deepseek-v4x1-flash',
        'other/deepseek-v4.1-flash',
        'my-deepseek-v4.1-flash',
        '',
      ]) {
        expect(
          isRequestedModel('deepseek/deepseek-v4.1-flash', name),
          isFalse,
          reason: name,
        );
      }
    });

    test('the ceiling covers the whole input and all output', () {
      final gister = OpenRouterTranscriptGister('key');
      final long = 'słowo ' * 9000;
      expect(
        gister.ceilingUsd(long),
        greaterThan(
          utf8.encode(long).length * 0.10 / 1000000 +
              transcriptBriefMaxTokens * 0.50 / 1000000,
        ),
      );
      expect(gister.ceilingUsd(long), lessThan(0.03));
    });
  });
}
