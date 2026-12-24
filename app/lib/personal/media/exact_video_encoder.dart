// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';
import 'dart:io';

import 'package:chatloom/personal/media/media_access.dart';
import 'package:chatloom/personal/media/media_preparation_exception.dart';
import 'package:chatloom/personal/media/media_quality.dart';
import 'package:chatloom/personal/media/mp4_info.dart';
import 'package:cross_file/cross_file.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pro_video_editor/pro_video_editor.dart';

/// Plaintext renders of videos (one lease each), swept at startup.
const editedVideoFolder = 'personal_media_edits';

Future<MediaAccess>? _access;

/// A private, locked file for one rendered video; its owner closes it.
Future<ManagedMediaFile> createVideoRenderLease() async {
  final access = _access ??= getTemporaryDirectory().then(
    (temporary) => MediaAccess.open(
      directory: Directory('${temporary.path}/$editedVideoFolder'),
    ),
  );
  try {
    return await (await access).createWriter(extension: '.mp4');
  } catch (_) {
    _access = null;
    rethrow;
  }
}

/// Encodes a video at exactly [VideoPlan.videoBitrate].
///
/// The usual compressor (`light_compressor_v2`) never goes below 2 Mbit/s
/// (or the source's bitrate), so a long clip missed its network's limit and
/// Economy saved nothing. The video editor's encoder, already on board, has
/// no such floor; it is used only where the usual one cannot do the job.
abstract final class ExactVideoEncoder {
  /// Tests: writes the encode of a plan to a path.
  @visibleForTesting
  static Future<void> Function(String source, String output, VideoPlan plan)?
  debugRender;

  @visibleForTesting
  static Future<ManagedMediaFile> Function()? debugCreateLease;

  /// The encode of the video at [source] ([sourceWidth] px wide as stored).
  /// [task] names it for [cancel]; [cancelled] is asked once the encode is
  /// about to start, when [cancel] has nothing to stop yet. Throws when the
  /// device cannot make an H.264/AAC file of it (an HDR clip may come out as
  /// HEVC, AMR or Opus sound may be copied).
  static Future<ManagedMediaFile> encode({
    required String source,
    required int sourceWidth,
    required VideoPlan plan,
    required String task,
    bool Function()? cancelled,
    void Function(double done)? onProgress,
  }) async {
    final lease = await (debugCreateLease ?? createVideoRenderLease)();
    StreamSubscription<ProgressModel>? progress;
    try {
      if (cancelled?.call() ?? false) throw const MediaPreparationException();
      final render = debugRender;
      if (render != null) {
        await render(source, lease.file.path, plan);
      } else {
        if (onProgress != null) {
          progress = ProVideoEditor.instance
              .progressStreamById(task)
              .listen((p) => onProgress(p.progress), onError: (Object _) {});
        }
        final scale = plan.width / sourceWidth;
        await ProVideoEditor.instance.renderVideoToFile(
          lease.file.path,
          VideoRenderData(
            id: task,
            videoSegments: [
              VideoSegment(video: EditorVideo.file(File(source))),
            ],
            transform: scale < 1
                ? ExportTransform(scaleX: scale, scaleY: scale)
                : null,
            outputFormat: VideoOutputFormat.mp4,
            bitrate: plan.videoBitrate,
            // Always set: it also keeps the plugin from copying a source that
            // is only a little over the bitrate.
            maxFrameRate: plan.fps,
            shouldOptimizeForNetworkUse: true,
          ),
          nativeLogLevel: NativeLogLevel.warning,
        );
      }
      final info = await Mp4Info.of(XFile(lease.file.path));
      if (info == null || !info.isH264 || !info.isAacOrSilent) {
        throw const MediaPreparationException();
      }
      return lease;
    } catch (_) {
      await lease.close();
      rethrow;
    } finally {
      await progress?.cancel();
    }
  }

  /// Stops [task]; one that already ended is unknown to the plugin.
  static Future<void> cancel(String task) async {
    try {
      await ProVideoEditor.instance.cancel(task);
    } catch (_) {}
  }
}
