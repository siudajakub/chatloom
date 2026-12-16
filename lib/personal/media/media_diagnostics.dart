// SPDX-License-Identifier: AGPL-3.0-or-later
import 'package:chatloom/personal/diagnostics_log.dart';
import 'package:chatloom/personal/personal_client.dart';
import 'package:matrix/matrix.dart';

final _reported = <(String, Type)>{};

/// Records that a message's photo or video could not be loaded: the network
/// label, the media type and the kind of error, never an identifier.
///
/// A message reports each kind of error once per run, however often its row
/// is rebuilt.
void logMediaFailure(Event event, Object error) {
  try {
    if (_reported.length >= 500) _reported.clear();
    if (!_reported.add((event.eventId, error.runtimeType))) return;
    final network = PersonalClient.networkOf(
      event.room,
    ).toString().toLowerCase().replaceAll(RegExp('[^a-z0-9]'), '');
    DiagnosticsLog.add('media.fail', {
      'net': network.length > 24 ? network.substring(0, 24) : network,
      'type': switch (event.messageType) {
        MessageTypes.Image => 'image',
        MessageTypes.Video => 'video',
        MessageTypes.Sticker => 'sticker',
        _ => 'other',
      },
      'err': error.runtimeType.toString().replaceAll(
        RegExp('[^A-Za-z0-9_]'),
        '',
      ),
      if (error is MatrixException) 'status': error.response?.statusCode ?? 0,
    });
  } catch (_) {
    // Diagnostics never get in the way of the message.
  }
}
