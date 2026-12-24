// SPDX-License-Identifier: AGPL-3.0-or-later
import 'package:chatloom/personal/bridge_notices.dart';
import 'package:chatloom/personal/call_summary.dart';
import 'package:chatloom/personal/message_preview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

const _owner = '@owner:example.invalid';
const _contact = '@remote_1:example.invalid';

class _Database implements DatabaseApi {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected database access');
}

class _Client extends Client {
  _Client() : super('offline call summary', database: _Database());
  @override
  String get userID => _owner;
}

BridgeCallNotice _call(
  BridgeCallKind kind,
  BridgeCallOutcome outcome, {
  BridgeCallDirection? direction,
  Duration? duration,
  String text = 'Call',
}) => BridgeCallNotice(
  text,
  network: 'WhatsApp',
  kind: kind,
  outcome: outcome,
  direction: direction,
  duration: duration,
);

void main() {
  const voice = BridgeCallKind.voice;
  const video = BridgeCallKind.video;
  const incoming = BridgeCallDirection.incoming;
  const outgoing = BridgeCallDirection.outgoing;

  test('durations are short and rounded down', () {
    expect(callDurationLabel(const Duration(seconds: 47)), '47 sec');
    expect(callDurationLabel(const Duration(minutes: 3, seconds: 7)), '3 min');
    expect(callDurationLabel(const Duration(hours: 1)), '1 h');
    expect(
      callDurationLabel(const Duration(hours: 1, minutes: 2, seconds: 3)),
      '1 h 2 min',
    );
  });

  test('outcomes read in one set of words', () {
    String preview(BridgeCallNotice call) => callSummary(call).preview;
    final missed = callSummary(
      _call(voice, BridgeCallOutcome.missed, direction: incoming),
    );
    expect(missed.preview, 'Missed voice call');
    expect(missed.missed, isTrue);
    final unanswered = callSummary(
      _call(voice, BridgeCallOutcome.missed, direction: outgoing),
    );
    expect(unanswered.preview, 'Voice call · No answer');
    expect(unanswered.missed, isFalse);
    expect(
      preview(
        _call(
          video,
          BridgeCallOutcome.answered,
          direction: incoming,
          duration: const Duration(minutes: 3, seconds: 7),
        ),
      ),
      'Video call · 3 min',
    );
    expect(
      preview(_call(video, BridgeCallOutcome.rejected, direction: incoming)),
      'Declined video call',
    );
    expect(
      preview(_call(voice, BridgeCallOutcome.canceled, direction: incoming)),
      'Missed voice call',
    );
    expect(
      preview(_call(voice, BridgeCallOutcome.canceled, direction: outgoing)),
      'Voice call · Canceled',
    );
    expect(
      preview(_call(BridgeCallKind.unknown, BridgeCallOutcome.started)),
      'Call · Started',
    );
    expect(
      preview(_call(voice, BridgeCallOutcome.failed)),
      'Failed voice call',
    );
    // A zero duration (Messenger's "Video call (0:00)") says nothing.
    expect(
      preview(
        _call(
          video,
          BridgeCallOutcome.ended,
          duration: Duration.zero,
          text: 'Video call (0:00)',
        ),
      ),
      'Video call',
    );
    // An unreadable label stays the network's words.
    expect(
      preview(_call(video, BridgeCallOutcome.unknown, text: 'Call on hold')),
      'Video call · Call on hold',
    );
    expect(
      preview(_call(video, BridgeCallOutcome.unknown, text: 'Video call')),
      'Video call',
    );
  });

  test('the sender gives the direction a bridge did not report', () {
    final room = Room(id: '!fixture:example.invalid', client: _Client());
    Event entry(String sender) => Event(
      room: room,
      type: EventTypes.Message,
      content: const {'msgtype': MessageTypes.Notice, 'body': 'Call missed'},
      senderId: sender,
      eventId: '\$fixture-$sender',
      originServerTs: DateTime.utc(2026, 12, 13),
    );
    final call = _call(voice, BridgeCallOutcome.missed);
    expect(callSummary(call, event: entry(_owner)).direction, outgoing);
    expect(
      callSummary(call, event: entry(_owner)).preview,
      'Voice call · No answer',
    );
    expect(callSummary(call, event: entry(_contact)).direction, incoming);
    expect(callSummary(call).direction, isNull);
  });

  test('a native Matrix call invite is a call entry', () {
    final room = Room(id: '!fixture:example.invalid', client: _Client());
    Event invite(String sdp, {String sender = _contact}) => Event(
      room: room,
      type: EventTypes.CallInvite,
      content: {
        'call_id': 'fixture',
        'version': 1,
        'lifetime': 60000,
        'offer': {'type': 'offer', 'sdp': sdp},
      },
      senderId: sender,
      eventId: '\$fixture-${sdp.hashCode}-$sender',
      originServerTs: DateTime.utc(2026, 12, 13),
    );
    final videoInvite = invite('v=0\r\nm=audio 9\r\nm=video 9\r\n');
    expect(matrixCallNotice(videoInvite)?.kind, video);
    expect(personalEventPreview(videoInvite), 'Video call');
    final own = invite('v=0\r\nm=audio 9\r\n', sender: _owner);
    expect(matrixCallNotice(own)?.kind, voice);
    // No "You: " prefix: the arrow already says who called.
    expect(personalEventPreview(own), 'Voice call');
    final message = Event(
      room: room,
      type: EventTypes.Message,
      content: const {'msgtype': MessageTypes.Text, 'body': 'Voice call'},
      senderId: _contact,
      eventId: r'$fixture-text',
      originServerTs: DateTime.utc(2026, 12, 13),
    );
    expect(matrixCallNotice(message), isNull);
  });
}
