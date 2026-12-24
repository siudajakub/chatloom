// SPDX-License-Identifier: AGPL-3.0-or-later

/// A merged chat sends attachments with the same dialog as every other chat
/// ([SendFileDialog]: preview, caption, image editing, compression, an
/// optimistic bubble per file). This file adds what is specific to a merged
/// chat's frozen source: the bridge's declared media limits and reply
/// support, checked before anything appears in the chat. The measurements
/// and [checkAttachment] serve the preview of every chat.
library;

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:chatloom/pages/chat/message_deletion.dart'
    show bridgedNetworkLabel;
import 'package:chatloom/personal/capabilities.dart';
import 'package:chatloom/personal/media/media_quality.dart';
import 'package:chatloom/personal/media/mp4_info.dart';
import 'package:chatloom/personal/media/photo_encoder.dart';
import 'package:chatloom/ui/notion/notion.dart';
import 'package:chatloom/utils/size_string.dart';
import 'package:cross_file/cross_file.dart';
import 'package:light_compressor_v2/light_compressor_v2.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';
import 'package:mime/mime.dart';

/// The bridge feature and measurements of one picked file; [layout] is what
/// an MP4 or MOV file says about itself, null for any other.
typedef MergedAttachmentMeasure = ({
  BridgeFeature feature,
  BridgeMediaRequest media,
  Mp4Info? layout,
});

/// Whether [measured] is a video whose size or duration the device could not
/// tell (the probe failed or timed out). It may work the next time.
bool isUnmeasuredVideo(MergedAttachmentMeasure measured) {
  final media = measured.media;
  return measured.feature == BridgeFeature.video &&
      ((media.width ?? 0) <= 0 ||
          (media.height ?? 0) <= 0 ||
          (media.durationSeconds ?? 0) <= 0);
}

/// Measures [file] without loading a video into memory: images are read
/// only for their size, videos are probed natively (best effort).
Future<MergedAttachmentMeasure> measureMergedAttachment(XFile file) async {
  final size = await file.length();
  final header = size <= 0
      ? null
      : await file
            .openRead(0, size < 64 ? size : 64)
            .fold<List<int>>([], (bytes, chunk) => bytes..addAll(chunk));
  final mime =
      lookupMimeType(file.name, headerBytes: header) ??
      file.mimeType ??
      'application/octet-stream';
  final kind = MatrixFile.msgTypeFromMime(mime);
  int? width, height;
  double? seconds;
  Mp4Info? layout;
  if (kind == MessageTypes.Image) {
    try {
      (width, height) = await _imageSize(file, size);
    } catch (_) {}
  } else if (kind == MessageTypes.Video && file.path.isNotEmpty) {
    layout = await Mp4Info.of(file);
    try {
      final info = await LightCompressor()
          .getMediaInfo(file.path)
          .timeout(const Duration(seconds: 5));
      width = info.width;
      height = info.height;
      final ms = info.duration?.inMilliseconds;
      seconds = ms == null ? null : ms / 1000;
    } catch (_) {}
  }
  return (
    feature: switch (kind) {
      MessageTypes.Image => BridgeFeature.image,
      MessageTypes.Video => BridgeFeature.video,
      MessageTypes.Audio => BridgeFeature.audio,
      _ => BridgeFeature.upload,
    },
    media: BridgeMediaRequest(
      mimeType: mime,
      sizeBytes: size,
      width: width,
      height: height,
      durationSeconds: seconds,
    ),
    layout: layout,
  );
}

/// The size of the photo [file], from its header where that has it; only
/// other formats (HEIC) are read whole.
Future<(int?, int?)> _imageSize(XFile file, int size) async {
  final head = BytesBuilder(copy: false);
  await for (final chunk in file.openRead(0, math.min(size, 256 * 1024))) {
    head.add(chunk);
  }
  final header = PhotoHeader.sniff(head.takeBytes());
  final width = header.width, height = header.height;
  if (width != null && height != null && width > 0 && height > 0) {
    return (header.orientation ?? 1) >= 5 ? (height, width) : (width, height);
  }
  final buffer = await ui.ImmutableBuffer.fromUint8List(
    await file.readAsBytes(),
  );
  ui.ImageDescriptor? descriptor;
  try {
    descriptor = await ui.ImageDescriptor.encoded(buffer);
    return (descriptor.width, descriptor.height);
  } finally {
    descriptor?.dispose();
    buffer.dispose();
  }
}

/// How the video [measured] is compressed with [preset]; null when it is no
/// video or could not be measured.
VideoPlan? _videoPlan(MergedAttachmentMeasure measured, MediaPreset preset) {
  final media = measured.media, layout = measured.layout;
  final size = media.sizeBytes;
  if (measured.feature != BridgeFeature.video ||
      isUnmeasuredVideo(measured) ||
      size == null) {
    return null;
  }
  return VideoPlan.decide(
    width: media.width,
    height: media.height,
    durationMs: (media.durationSeconds! * 1000).round(),
    bytes: size,
    // The file itself says what it is; its name may not.
    mimeType: layout == null ? media.mimeType : null,
    compatible: layout?.sendableAsMp4(hevc: preset.videoHevc) ?? true,
    profile: preset,
  );
}

/// What [measured] becomes once the send preview compresses it with
/// [preset]: photos at most the preset's long side and byte limit, in the
/// network's formats (size at most the original, about q85 per pixel when
/// encoded again), videos by their [VideoPlan]. Other files, unknown sizes
/// and a video the plan keeps stay as measured. Limits must be checked
/// against what is sent: a 4K, 300 MB phone video fits a 25 MB network once
/// compressed.
BridgeMediaRequest compressedMeasurement(
  MergedAttachmentMeasure measured,
  MediaPreset preset,
) {
  final media = measured.media;
  switch (measured.feature) {
    case BridgeFeature.image:
      return _compressedPhoto(media, preset);
    case BridgeFeature.video:
      final plan = _videoPlan(measured, preset);
      if (plan == null) return media;
      if (plan.skip) {
        // Kept, and sent as the MP4 it is whatever its name says.
        final asMp4 =
            measured.layout?.sendableAsMp4(hevc: preset.videoHevc) ?? false;
        if (!asMp4 || media.mimeType == 'video/mp4') return media;
        return BridgeMediaRequest(
          mimeType: 'video/mp4',
          sizeBytes: media.sizeBytes,
          width: media.width,
          height: media.height,
          durationSeconds: media.durationSeconds,
        );
      }
      final seconds = media.durationSeconds!;
      return BridgeMediaRequest(
        mimeType: 'video/mp4',
        sizeBytes: math.min(
          media.sizeBytes!,
          plan.estimatedBytes((seconds * 1000).round()),
        ),
        width: plan.width,
        height: plan.height,
        durationSeconds: seconds,
      );
    default:
      return media;
  }
}

BridgeMediaRequest _compressedPhoto(
  BridgeMediaRequest media,
  MediaPreset preset,
) {
  final mime = media.mimeType;
  // Kept whole: resizing would drop frames.
  if (mime == 'image/gif') return media;
  final reformat = switch (mime) {
    'image/jpeg' => false,
    'image/png' => preset.photoPngAsJpeg,
    'image/webp' => preset.photoWebpAsJpeg,
    _ => true,
  };
  final width = media.width, height = media.height, size = media.sizeBytes;
  if (width == null || height == null || width <= 0 || height <= 0) {
    return reformat
        ? BridgeMediaRequest(mimeType: 'image/jpeg', sizeBytes: size)
        : media;
  }
  final limit = preset.photoMaxBytes;
  final longSide = math.max(width, height);
  final shrink = longSide > preset.photoMaxSide;
  final scale = shrink ? preset.photoMaxSide / longSide : 1.0;
  final w = math.max(1, (width * scale).round());
  final h = math.max(1, (height * scale).round());
  final encoded = (w * h * MediaQuality.efficientBytesPerPixel).ceil();
  final wasteful =
      mime == 'image/jpeg' &&
      !preset.photoOriginal &&
      size != null &&
      size > MediaQuality.smallPhotoBytes &&
      size > encoded;
  final over = limit != null && size != null && size > limit;
  if (!shrink && !reformat && !wasteful && !over) return media;
  var estimate = size;
  if (size != null) {
    // A HEIC can be smaller than the JPEG made of it.
    estimate = reformat ? encoded : math.min(size, encoded);
    if (limit != null) estimate = math.min(estimate, limit);
  }
  return BridgeMediaRequest(
    mimeType: 'image/jpeg',
    sizeBytes: estimate,
    width: w,
    height: h,
    durationSeconds: media.durationSeconds,
  );
}

/// About how many bytes [measured] is sent as with [preset]; null when the
/// video could not be measured.
int? estimatedSendSize(MergedAttachmentMeasure measured, MediaPreset preset) {
  final size = measured.media.sizeBytes;
  if (measured.feature == BridgeFeature.video &&
      _videoPlan(measured, preset) == null &&
      size != null &&
      size > MediaQuality.videoSmallBytes) {
    return null;
  }
  return compressedMeasurement(measured, preset).sizeBytes;
}

/// What [room]'s network says to one measured file, before anything is
/// uploaded; the reason of a refusal names the limit and what to do.
///
/// [compressTo] is the preset photos and videos are compressed with (null:
/// sent as files). [name] tells the file apart when several are sent.
CapabilityResult checkAttachment(
  Room room,
  MergedAttachmentMeasure measured, {
  required MediaPreset? compressTo,
  String? name,
}) {
  final photoOrVideo =
      measured.feature == BridgeFeature.image ||
      measured.feature == BridgeFeature.video;
  // A photo or video sent as a file meets the limits for files.
  final feature = compressTo == null && photoOrVideo
      ? BridgeFeature.upload
      : measured.feature;
  final network = bridgedNetworkLabel(room) ?? 'this network';
  final what = name != null
      ? '“$name”'
      : switch (measured.feature) {
          BridgeFeature.image => 'This photo',
          BridgeFeature.video => 'This video',
          _ => 'This file',
        };
  if (compressTo != null && isUnmeasuredVideo(measured)) {
    // Its raw size says nothing about what is sent. Only a network that takes
    // no MP4 at all refuses it; the preparation measures it again.
    final evidence = RoomCapabilities.evidenceForFeature(
      feature,
      room,
      media: const BridgeMediaRequest(mimeType: 'video/mp4'),
    );
    return evidence.result.status == CapabilityStatus.unavailable
        ? evidence.result
        : CapabilityResult(
            CapabilityStatus.unverified,
            '$what couldn’t be checked before sending.',
          );
  }
  final limit = compressTo?.videoMaxBytes;
  if (compressTo != null && limit != null) {
    final plan = _videoPlan(measured, compressTo);
    if (plan != null && plan.tooLarge) {
      return CapabilityResult(
        CapabilityStatus.unavailable,
        '$what is too long for the ${limit.sizeLabel} limit of $network, '
        'even compressed. Trim it and send it again.',
      );
    }
    if (plan != null && plan.starved) {
      return CapabilityResult(
        CapabilityStatus.unavailable,
        '$what is too long for HD within the ${limit.sizeLabel} limit of '
        '$network. Choose Standard, or trim it.',
      );
    }
  }
  final media = compressTo == null
      ? measured.media
      : compressedMeasurement(measured, compressTo);
  final evidence = RoomCapabilities.evidenceForFeature(
    feature,
    room,
    // A caption the bridge drops or limits never refuses the media:
    // the send preview sends it as its own message (BR-04).
    media: media,
  );
  if (evidence.reasonCode != 'mediaLimit') return evidence.result;
  final maxSize = evidence.limits['max_size'];
  final maxSeconds = evidence.limits['max_duration'];
  final size = media.sizeBytes, seconds = media.durationSeconds;
  if (maxSize != null && size != null && size > maxSize) {
    return CapabilityResult(
      CapabilityStatus.unavailable,
      '$what is ${size.sizeLabel} and $network takes up to '
      '${maxSize.sizeLabel}.'
      '${!photoOrVideo
          ? ''
          : compressTo == null
          ? ' Choose HD or Standard instead.'
          : feature == BridgeFeature.video
          ? ' Trim it and send it again.'
          : ''}',
    );
  }
  if (maxSeconds != null && seconds != null && seconds > maxSeconds) {
    return CapabilityResult(
      CapabilityStatus.unavailable,
      '$what is longer than the $maxSeconds seconds $network takes. '
      'Trim it and send it again.',
    );
  }
  return evidence.result;
}

/// [SendFileDialog.preflight] for a merged chat's source [room]. Refuses
/// what the bridge declares unsupported (with its reason), and asks once
/// before sending what it has not verified (merged chats only offer
/// verified features). [replyTo] must still be in [room] and replyable.
Future<bool> mergedAttachmentPreflight(
  BuildContext context, {
  required Room room,
  required Event? replyTo,
  required List<XFile> files,
  required String caption,
  MediaPreset? compressTo,
  Future<MergedAttachmentMeasure> Function(XFile file) measure =
      measureMergedAttachment,
}) async {
  final unknown = <String>{};
  for (final file in files) {
    final result = checkAttachment(
      room,
      await measure(file),
      compressTo: compressTo,
      name: files.length > 1 ? file.name : null,
    );
    if (result.status == CapabilityStatus.unavailable) {
      throw PersonalCapabilityUnavailable(result.reason);
    }
    if (result.status == CapabilityStatus.unverified) {
      unknown.add(result.reason);
    }
  }
  if (replyTo != null) {
    final reply = await room.getEventById(replyTo.eventId);
    final capability = reply == null
        ? null
        : RoomCapabilities.forFeature(BridgeFeature.reply, room, event: reply);
    if (reply == null ||
        reply.redacted ||
        reply.room.id != room.id ||
        capability?.status == CapabilityStatus.unavailable) {
      throw const PersonalCapabilityUnavailable(
        'The message you are replying to is unavailable in this network.',
      );
    }
    if (capability?.status == CapabilityStatus.unverified) {
      unknown.add(capability!.reason);
    }
  }
  if (unknown.isEmpty) return true;
  if (!context.mounted) return false;
  return showNotionConfirmDialog(
    context: context,
    title: 'Not verified for this network',
    message:
        '${unknown.join('\n')}\n\nYou can send it anyway and see whether it arrives.',
    confirmLabel: 'Send anyway',
    cancelLabel: 'Back',
  );
}
