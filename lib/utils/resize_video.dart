// SPDX-FileCopyrightText: 2019-Present Christian Kußowski
// SPDX-FileCopyrightText: 2019-Present Contributors to FluffyChat
//
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:async';
import 'dart:math' as math;

import 'package:chatloom/pages/chat/recording_output_cleanup.dart';
import 'package:chatloom/personal/media/exact_video_encoder.dart';
import 'package:chatloom/personal/media/media_preparation_exception.dart';
import 'package:chatloom/personal/media/media_quality.dart';
import 'package:chatloom/personal/media/mp4_info.dart';
import 'package:chatloom/personal/media/photo_encoder.dart';
import 'package:chatloom/personal/media/upload_progress.dart';
import 'package:chatloom/utils/platform_infos.dart';
import 'package:chatloom/utils/size_string.dart';
import 'package:cross_file/cross_file.dart';
import 'package:flutter/foundation.dart';
import 'package:light_compressor_v2/light_compressor_v2.dart';
import 'package:matrix/matrix.dart';
import 'package:mime/mime.dart';

/// A video picked for sending whose bytes are not read yet (MD-05): the
/// bubble shows at once with the file's size, and the bytes are read only
/// when its job prepares it ([PrepareVideo.prepareVideo]).
class PendingVideoFile extends MatrixVideoFile {
  final int declaredSize;

  PendingVideoFile({
    required super.name,
    required this.declaredSize,
    super.mimeType,
  }) : super(bytes: Uint8List(0));

  @override
  int get size => declaredSize;
}

/// One video is compressed at a time (memory, the hardware codec): picking
/// ten clips keeps at most one prepared copy in memory.
Future<void> _videoTail = Future<void>.value();

/// Allows synthetic codec-channel tests on the Linux build host.
@visibleForTesting
bool? debugVideoTranscodeSupported;

/// The handle of one video's preparation, so the "×" on its bubble can
/// stop it (MD-17): the codec is cancelled when this video holds it,
/// otherwise it never starts.
class VideoPrepareJob {
  bool _cancelled = false;
  bool _running = false;

  /// The running encode of [ExactVideoEncoder], when it is that one's turn.
  String? _exactTask;

  bool get cancelled => _cancelled;

  Future<void> cancel() async {
    _cancelled = true;
    if (_exactTask case final task?) await ExactVideoEncoder.cancel(task);
    if (_running) await LightCompressor().cancelCompression();
  }
}

/// An encoded copy of a video and how to remove it.
typedef _Encoded = ({String path, Future<void> Function() remove});

/// The least bitrate the usual compressor honours (`light_compressor_v2`:
/// never under 2 Mbit/s, nor over the source's own).
const _usualMinBitrate = 2000 * 1000;

class VideoPrepareCancelled implements Exception {
  const VideoPrepareCancelled();
}

extension PrepareVideo on XFile {
  /// The video to send and its thumbnail, by [MediaQuality]'s profile:
  ///
  /// - the source is probed first (size, rotation, bitrate, frame rate,
  ///   container and codecs);
  /// - with [compress] it is re-encoded by [profile]: 720p30 H.264 at
  ///   ~2.5 Mbit/s by default, 1080p30 at ~5 Mbit/s for HD, less where the
  ///   network's limit asks for it, unless it is already that lean and what
  ///   the network takes ([VideoPlan]); a compressor failure leaves the
  ///   send retryable instead of uploading the original without consent;
  /// - an encode that did not get smaller is sent only when the source could
  ///   not go as it is; one over the limit is tried once more, smaller;
  /// - the location and other private data are removed from what is sent,
  ///   the source file is never changed;
  /// - width/height are the displayed size (a portrait clip stored rotated
  ///   is announced portrait), with the duration;
  /// - the thumbnail is the first frame at ≤ 800 px JPEG with a blurhash;
  /// - the size is checked against [maxUploadSize] before any bytes are
  ///   read, and only the file actually sent is read.
  ///
  /// The re-encoded copy and the thumbnail the codec writes are plaintext
  /// files: they are deleted as soon as their bytes are read.
  Future<(MatrixVideoFile, MatrixImageFile?)> prepareVideo({
    required bool compress,
    required int maxUploadSize,
    VideoPrepareJob? job,
    MediaPreset profile = MediaProfile.standard,
  }) {
    final run = _videoTail.then(
      (_) => _prepareVideo(compress, maxUploadSize, job, profile),
    );
    _videoTail = run.then<void>((_) {}, onError: (Object _) {});
    return run;
  }

  Future<(MatrixVideoFile, MatrixImageFile?)> _prepareVideo(
    bool compress,
    int maxUploadSize,
    VideoPrepareJob? job,
    MediaPreset profile,
  ) async {
    if (job?.cancelled ?? false) throw const VideoPrepareCancelled();
    final native =
        (debugVideoTranscodeSupported ??
            PlatformInfos.supportsVideoTranscode) &&
        path.isNotEmpty;
    final sourceSize = await length();
    if (!compress && sourceSize > maxUploadSize) {
      throw FileTooBigMatrixException(sourceSize, maxUploadSize);
    }
    MediaInfo? source;
    if (native) {
      try {
        source = await LightCompressor().getMediaInfo(path);
      } catch (e) {
        Logs().w('Video could not be probed', e.runtimeType);
      }
    }
    if (job?.cancelled ?? false) throw const VideoPrepareCancelled();
    if (compress &&
        sourceSize > MediaQuality.videoSmallBytes &&
        (!native ||
            source == null ||
            (source.width ?? 0) <= 0 ||
            (source.height ?? 0) <= 0)) {
      throw const MediaPreparationException();
    }
    final layout = await Mp4Info.of(this);
    final compatible = layout?.sendableAsMp4(hevc: profile.videoHevc) ?? false;
    final plan = compress && source != null
        ? VideoPlan.decide(
            width: source.width,
            height: source.height,
            durationMs: source.duration?.inMilliseconds,
            bytes: sourceSize,
            bitrate: source.bitrate,
            frameRate: source.frameRate,
            // The file itself says what it is; a name or a picker may not.
            mimeType: layout == null
                ? source.mimeType ?? mimeType ?? lookupMimeType(path)
                : null,
            compatible: compatible,
            maxUploadSize: maxUploadSize,
            profile: profile,
          )
        : VideoPlan.keep;
    if (plan.tooLarge) throw _tooLarge(plan.maxBytes!);
    _Encoded? output;
    var info = source;
    try {
      if (!plan.skip) {
        output = await _encode(
          plan,
          job,
          source: source!,
          layout: layout,
          // The source itself, if the encode turns out larger.
          sourceSize: compatible && sourceSize <= (plan.maxBytes ?? sourceSize)
              ? sourceSize
              : null,
        );
      }
      if (output != null) {
        try {
          info = await LightCompressor().getMediaInfo(output.path);
        } catch (_) {
          // The source's dimensions would incorrectly advertise 4K
          // after a 720p encode. Keep the planned stored frame size.
          info = MediaInfo(
            width: plan.width,
            height: plan.height,
            duration: source?.duration,
            rotation: source?.rotation,
            mimeType: 'video/mp4',
          );
        }
      }
      if (job?.cancelled ?? false) throw const VideoPrepareCancelled();
      final sendPath = output?.path ?? path;
      final sendSize = output == null
          ? sourceSize
          : await XFile(output.path).length();
      if (sendSize > maxUploadSize) {
        throw FileTooBigMatrixException(sendSize, maxUploadSize);
      }
      final (width, height) = displaySize(
        info?.width,
        info?.height,
        info?.rotation,
      );
      final thumbnail = native ? await _thumbnail(sendPath) : null;
      if (job?.cancelled ?? false) throw const VideoPrepareCancelled();
      final bytes = await cleanVideoBytes(
        await readOwned(output == null ? this : XFile(output.path)),
        owned: true,
      );
      if (job?.cancelled ?? false) throw const VideoPrepareCancelled();
      // Its location could not be told apart from the video: never sent
      // silently.
      if (bytes == null) throw const MediaPreparationException();
      // A kept `.m4v`, `.3gp` or MP4-brand `.mov` is an MP4: under its old
      // type the networks refuse it after the whole upload.
      final asMp4 = output != null || compatible;
      return (
        MatrixVideoFile(
          bytes: bytes,
          name: asMp4 ? _mp4Name(name) : name,
          mimeType: asMp4 ? 'video/mp4' : mimeType ?? lookupMimeType(path),
          width: width,
          height: height,
          duration: (info?.duration ?? source?.duration)?.inMilliseconds,
        ),
        thumbnail,
      );
    } finally {
      await output?.remove();
    }
  }

  static MediaTooLargeException _tooLarge(int maxBytes) =>
      MediaTooLargeException(
        maxBytes,
        'This video is too long for the '
        '${maxBytes.sizeLabel} limit here, even compressed. '
        'Trim it and send it again.',
      );

  /// The encode of [plan], or null when it did not get smaller and the source
  /// of [sourceSize] bytes can go instead (null: it cannot).
  Future<_Encoded?> _encode(
    VideoPlan plan,
    VideoPrepareJob? job, {
    required MediaInfo source,
    required Mp4Info? layout,
    required int? sourceSize,
  }) async {
    var current = plan;
    var exactFailed = false;
    for (var attempt = 1; ; attempt++) {
      final sourceRate = source.bitrate;
      final usualFloor = sourceRate != null && sourceRate > 0
          ? math.min(_usualMinBitrate, sourceRate)
          : _usualMinBitrate;
      _Encoded? output;
      if (attempt > 1 || current.videoBitrate < usualFloor) {
        output = await _encodeExact(current, job, source);
        // The usual encoder may still land under the limit; it already had
        // its turn on the second attempt. Nothing was measured there, so
        // this is no verdict on the video's length.
        if (output == null) {
          if (attempt > 1) throw const MediaPreparationException();
          exactFailed = true;
        }
      }
      output ??= await _encodeUsual(current, job, layout);
      var handedOver = false;
      try {
        final size = await XFile(output.path).length();
        if (size <= 0) throw const MediaPreparationException();
        if (sourceSize != null && size >= sourceSize) return null;
        final limit = plan.maxBytes;
        if (limit == null || size <= limit) {
          handedOver = true;
          return output;
        }
        // Only the exact encoder could make it smaller.
        final smaller = attempt == 1 && !exactFailed
            ? current.smaller(size)
            : null;
        if (smaller == null) throw _tooLarge(limit);
        current = smaller;
      } finally {
        if (!handedOver) await output.remove();
      }
    }
  }

  /// [ExactVideoEncoder] at [plan]'s bitrate; null when this device cannot.
  Future<_Encoded?> _encodeExact(
    VideoPlan plan,
    VideoPrepareJob? job,
    MediaInfo source,
  ) async {
    if (job?.cancelled ?? false) throw const VideoPrepareCancelled();
    final task = 'send-${DateTime.now().microsecondsSinceEpoch}';
    final tracker = UploadProgress.current;
    job?._exactTask = task;
    try {
      final lease = await ExactVideoEncoder.encode(
        source: path,
        sourceWidth: source.width!,
        plan: plan,
        task: task,
        cancelled: () => job?.cancelled ?? false,
        onProgress: tracker?.prepare,
      );
      if (job?.cancelled ?? false) {
        await lease.close();
        throw const VideoPrepareCancelled();
      }
      return (path: lease.file.path, remove: lease.close);
    } catch (e) {
      if (job?.cancelled ?? false) throw const VideoPrepareCancelled();
      Logs().w('Exact video encode failed', e.runtimeType);
      return null;
    } finally {
      job?._exactTask = null;
      tracker?.prepare(null);
    }
  }

  /// The usual compressor. Failure never uploads the original.
  Future<_Encoded> _encodeUsual(
    VideoPlan plan,
    VideoPrepareJob? job,
    Mp4Info? layout,
  ) async {
    if (job?.cancelled ?? false) throw const VideoPrepareCancelled();
    job?._running = true;
    final tracker = UploadProgress.current;
    // Only a send that shows a bubble listens to the encoder.
    final progress = tracker == null
        ? null
        : LightCompressor().onProgressUpdated.listen(
            (percent) => tracker.prepare(percent / 100),
            onError: (Object _) {},
          );
    try {
      final result = await LightCompressor().compressVideo(
        path: path,
        videoQuality: VideoQuality.medium,
        android: AndroidConfig(isSharedStorage: false),
        ios: IOSConfig(saveInGallery: false),
        // Sound that is not AAC would be copied into the MP4 as it is.
        audio: switch (plan.profile.videoAudioOverride) {
          final bitrate? => AudioConfig(bitrate: bitrate),
          null when layout != null && !layout.isAacOrSilent => AudioConfig(
            bitrate: plan.profile.videoAudioBitrate,
          ),
          null => null,
        },
        // A lean source would otherwise fail; the plan already decided.
        isMinBitrateCheckEnabled: false,
        video: Video(
          // Unique: macOS writes `<name>.mp4` into the temporary directory.
          videoName: 'chatloom-${DateTime.now().microsecondsSinceEpoch}',
          videoWidth: plan.width,
          videoHeight: plan.height,
          targetSizeMb: plan.targetSizeMb,
          videoFps: plan.fps,
        ),
      );
      if (result is OnCancelled || (job?.cancelled ?? false)) {
        if (result is OnSuccess && result.destinationPath != path) {
          await _deleteCodecOutput(result.destinationPath);
        }
        throw const VideoPrepareCancelled();
      }
      if (result is OnSuccess && result.destinationPath != path) {
        final output = result.destinationPath;
        return (path: output, remove: () => _deleteCodecOutput(output));
      }
      throw const MediaPreparationException();
    } on VideoPrepareCancelled {
      rethrow;
    } on MediaPreparationException {
      rethrow;
    } catch (e) {
      if (job?.cancelled ?? false) throw const VideoPrepareCancelled();
      Logs().w('Video compression failed', e.runtimeType);
      throw const MediaPreparationException();
    } finally {
      job?._running = false;
      await progress?.cancel();
      tracker?.prepare(null);
    }
  }

  Future<MatrixImageFile?> _thumbnail(String videoPath) async {
    String? thumbnailPath;
    try {
      thumbnailPath = await LightCompressor().getVideoThumbnail(
        videoPath,
        quality: 90,
      );
      final frame = await XFile(thumbnailPath).readAsBytes();
      final dot = name.lastIndexOf('.');
      final base = dot > 0 ? name.substring(0, dot) : name;
      // The codec's full-resolution frame, shrunk like a photo thumbnail.
      final small = await encodePhoto(
        MatrixImageFileResizeArguments(
          bytes: frame,
          maxDimension: MediaQuality.thumbnailMaxSide,
          fileName: '$base.thumbnail.jpg',
          calcBlurhash: true,
        ),
      );
      // An unreadable frame is optional; never attach the full-size source
      // frame as a thumbnail when the resizer cannot process it.
      if (small == null ||
          small.width > MediaQuality.thumbnailMaxSide ||
          small.height > MediaQuality.thumbnailMaxSide) {
        return null;
      }
      return MatrixImageFile(
        bytes: small.bytes,
        name: '$base.thumbnail.jpg',
        mimeType: small.mimeType ?? 'image/jpeg',
        width: small.width,
        height: small.height,
        blurhash: small.blurhash,
      );
    } catch (e) {
      Logs().w('Video thumbnail failed', e.runtimeType);
      return null;
    } finally {
      if (thumbnailPath != null && thumbnailPath != path) {
        await _deleteCodecOutput(thumbnailPath);
      }
    }
  }

  static String _mp4Name(String name) {
    final dot = name.lastIndexOf('.');
    return '${dot > 0 ? name.substring(0, dot) : name}.mp4';
  }

  /// Removes a file the codec wrote for this send (never the picked video).
  Future<void> _deleteCodecOutput(String output) async {
    if (output == path) return;
    try {
      await cleanupRecordingOutput(ownedNativePath: output);
    } catch (e) {
      Logs().w('Could not remove a temporary video file', e.runtimeType);
    }
  }
}
