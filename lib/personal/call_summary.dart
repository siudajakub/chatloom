// SPDX-License-Identifier: AGPL-3.0-or-later
import 'package:chatloom/personal/bridge_notices.dart';
import 'package:chatloom/personal/bridged_room.dart';
import 'package:chatloom/personal/own_sender.dart';
import 'package:flutter/foundation.dart';
import 'package:matrix/matrix.dart';

/// One set of words for a call, shared by the timeline's call row and the
/// inbox preview: "Missed voice call", "Video call · 3 min",
/// "Voice call · No answer". The networks' own wording ("Call missed",
/// "Missed audio call", "Video call ended (1 minute)") never reaches the UI
/// once the bridge's facts are known.
@immutable
class CallSummary {
  const CallSummary({
    required this.title,
    this.detail,
    this.video = false,
    this.direction,
    this.missed = false,
  });

  /// "Missed voice call", "Video call", "Declined call".
  final String title;

  /// Duration or result: "3 min", "No answer", "Started".
  final String? detail;
  final bool video;
  final BridgeCallDirection? direction;

  /// Missed, declined, failed or silenced: drawn with the danger colour.
  final bool missed;

  /// The inbox and notification line.
  String get preview => detail == null ? title : '$title · $detail';

  @override
  String toString() => 'CallSummary(redacted)';
}

/// [call] in ChatLoom's words. [event] (the call's own message) supplies the
/// direction when the bridge reported none: mautrix bridges post a call
/// entry as the person who placed it, so an own entry is outgoing and a
/// contact's incoming; a bridge bot's entry stays without a direction.
CallSummary callSummary(BridgeCallNotice call, {Event? event}) {
  final direction = call.direction ?? (event == null ? null : _sender(event));
  final noun = switch (call.kind) {
    BridgeCallKind.voice => 'voice call',
    BridgeCallKind.video => 'video call',
    BridgeCallKind.unknown => 'call',
  };
  final plain = '${noun[0].toUpperCase()}${noun.substring(1)}';
  final outgoing = direction == BridgeCallDirection.outgoing;
  final duration = call.duration == null || call.duration == Duration.zero
      ? null
      : callDurationLabel(call.duration!);
  final (title, detail, missed) = switch (call.outcome) {
    // An unanswered call of one's own is "No answer", never red (WhatsApp).
    BridgeCallOutcome.missed when outgoing => (plain, 'No answer', false),
    BridgeCallOutcome.canceled when outgoing => (plain, 'Canceled', false),
    BridgeCallOutcome.missed ||
    BridgeCallOutcome.canceled => ('Missed $noun', null, true),
    BridgeCallOutcome.rejected => ('Declined $noun', null, true),
    BridgeCallOutcome.failed => ('Failed $noun', null, true),
    BridgeCallOutcome.silenced => ('Silenced $noun', null, true),
    BridgeCallOutcome.started => (plain, duration ?? 'Started', false),
    BridgeCallOutcome.disconnected => (
      plain,
      duration == null ? 'Disconnected' : '$duration · Disconnected',
      false,
    ),
    BridgeCallOutcome.incoming ||
    BridgeCallOutcome.outgoing ||
    BridgeCallOutcome.answered ||
    BridgeCallOutcome.ended => (plain, duration, false),
    // A label the client cannot read stays the network's own words.
    BridgeCallOutcome.unknown => (
      plain,
      duration ?? _unparsed(call.text, plain),
      false,
    ),
  };
  return CallSummary(
    title: title,
    detail: detail,
    video: call.kind == BridgeCallKind.video,
    direction: direction,
    missed: missed,
  );
}

/// The network's text when it says more than the title ("Call" says
/// nothing, "Video call (0:00)" only an empty duration).
String? _unparsed(String text, String title) {
  final lower = text.trim().toLowerCase();
  if (lower.isEmpty ||
      lower == title.toLowerCase() ||
      lower.startsWith('${title.toLowerCase()} (')) {
    return null;
  }
  return text.trim();
}

BridgeCallDirection? _sender(Event event) {
  final room = event.room;
  if (OwnSenderResolver.of(room.client).isOwnEvent(event)) {
    return BridgeCallDirection.outgoing;
  }
  if (isBridgeBotMember(room, event.senderId)) return null;
  return BridgeCallDirection.incoming;
}

/// "47 sec", "3 min", "1 h 2 min": short and rounded down, like the call
/// lists of Telegram and WhatsApp. A started minute counts from one.
String callDurationLabel(Duration duration) {
  final seconds = duration.inSeconds;
  if (seconds < Duration.secondsPerMinute) return '$seconds sec';
  final hours = duration.inHours;
  final minutes = duration.inMinutes % Duration.minutesPerHour;
  if (hours == 0) return '$minutes min';
  return minutes == 0 ? '$hours h' : '$hours h $minutes min';
}

/// A native Matrix call (`m.call.invite`) as a call entry. Its outcome
/// (answer, hangup) is not drawn: only the invite has a row.
BridgeCallNotice? matrixCallNotice(Event event) {
  if (event.type != EventTypes.CallInvite || event.redacted) return null;
  final offer = event.content['offer'];
  final sdp = offer is Map ? offer['sdp'] : null;
  final video = sdp is String && sdp.contains('m=video');
  return BridgeCallNotice(
    video ? 'Video call' : 'Voice call',
    network: null,
    kind: video ? BridgeCallKind.video : BridgeCallKind.voice,
    outcome: BridgeCallOutcome.unknown,
  );
}

/// The preview of a bridge notice or a native call: call entries in
/// [callSummary]'s words (Slack's huddle notices keep theirs), every other
/// notice its own text.
String bridgeNoticePreview(Event event, BridgeServiceNotice notice) {
  if (notice is! BridgeCallNotice || notice.network == 'Slack') {
    return notice.text;
  }
  return callSummary(notice, event: event).preview;
}
