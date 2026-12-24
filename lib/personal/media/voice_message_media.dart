// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:typed_data';

import 'package:chatloom/personal/media/outgoing_media.dart';
import 'package:chatloom/personal/media/voice_format.dart';
import 'package:chatloom/personal/privacy.dart';
import 'package:matrix/matrix.dart';
import 'package:mime/mime.dart';

/// The type and file name a recording of [bytes] is sent with. [fileName] is
/// the recorder's own name, kept when its type has no known extension.
({String mimeType, String fileName}) voiceMessageFormat(
  Uint8List bytes, {
  required String fileName,
}) {
  final mimeType = voiceRecordingMime(
    bytes,
    lookupMimeType(fileName, headerBytes: bytes) ?? 'application/octet-stream',
  );
  final extension = extensionFromMime(mimeType.split(';').first);
  return (
    mimeType: mimeType,
    fileName: extension == null
        ? fileName
        : 'voice_message_${DateTime.now().millisecondsSinceEpoch}.$extension',
  );
}

/// Sends a finished recording as a voice message, from the composer or from
/// the watch. Returns once the bubble (and this device's copy of the audio)
/// is in the chat; the upload continues in the bubble, and a failure stays
/// there with Retry (same transaction, never a second message). [allowed] is
/// for a surface whose permission may end before that ([OutgoingMedia.send]).
Future<OutgoingMediaTicket> sendVoiceMessage(
  Room target,
  Uint8List bytes, {
  required String txid,
  required String fileName,
  required String? mimeType,
  required int durationMs,
  required List<int> waveform,
  Event? inReplyTo,
  String? threadRootEventId,
  String? threadLastEventId,
  SendPermission? allowed,
}) {
  final file = MatrixAudioFile(
    bytes: bytes,
    name: fileName,
    mimeType: mimeType,
  );
  return OutgoingMedia.send(
    target,
    file,
    txid: txid,
    inReplyTo: inReplyTo,
    threadRootEventId: threadRootEventId,
    threadLastEventId: threadLastEventId,
    allowed: allowed,
    extraContent: {
      'info': {...file.info, 'duration': durationMs},
      'org.matrix.msc3245.voice': {},
      'org.matrix.msc1767.audio': {
        'duration': durationMs,
        'waveform': waveform,
      },
    },
  );
}
