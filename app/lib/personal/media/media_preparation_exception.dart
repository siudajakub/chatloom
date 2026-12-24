// SPDX-License-Identifier: AGPL-3.0-or-later

/// A media encoder could not safely produce the selected send quality.
/// Never replace this failure with an implicit upload of the original.
class MediaPreparationException implements Exception {
  /// What the person reads in the bubble or the send preview.
  final String message;

  const MediaPreparationException([
    this.message =
        'This media could not be compressed. Retry, or choose File from the '
        'attachment menu to send the original.',
  ]);

  @override
  String toString() => 'MediaPreparationException';
}

/// Even the smallest encode is over [maxBytes]: Retry cannot help.
class MediaTooLargeException extends MediaPreparationException {
  final int maxBytes;

  const MediaTooLargeException(this.maxBytes, String message) : super(message);
}
