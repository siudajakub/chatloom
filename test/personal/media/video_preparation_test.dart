// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:chatloom/personal/media/exact_video_encoder.dart';
import 'package:chatloom/personal/media/media_access.dart';
import 'package:chatloom/personal/media/media_preparation_exception.dart';
import 'package:chatloom/personal/media/media_quality.dart';
import 'package:chatloom/personal/share/network_media_profile.dart';
import 'package:chatloom/utils/resize_video.dart';
import 'package:cross_file/cross_file.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import 'mini_mp4.dart';

class _UnreadVideo extends XFile {
  final int size = 20000000;
  int reads = 0;
  _UnreadVideo(super.path) : super(mimeType: 'video/mp4');

  @override
  Future<int> length() async => size;

  @override
  Future<Uint8List> readAsBytes() async {
    reads++;
    return Uint8List(32);
  }
}

/// Counts reads of the whole file; reading its boxes takes ranges.
class _CountedVideo extends XFile {
  int wholeReads = 0;
  _CountedVideo(super.path) : super(mimeType: 'video/mp4');

  @override
  Stream<Uint8List> openRead([int? start, int? end]) {
    if (start == null) wholeReads++;
    return super.openRead(start, end);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('light_compressor');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory temporary;
  late _UnreadVideo source;
  late List<MethodCall> calls;

  Map<String, Object> metadata() => {
    'width': 3840,
    'height': 2160,
    'durationMs': 60000,
    'bitrate': 50000000,
    'frameRate': 60.0,
    'mimeType': 'video/mp4',
  };

  setUp(() async {
    debugVideoTranscodeSupported = true;
    temporary = await Directory.systemTemp.createTemp('video-prepare-');
    source = _UnreadVideo('${temporary.path}/source.mp4');
    await File(source.path).writeAsBytes([1, 2, 3]);
    calls = [];
  });

  tearDown(() async {
    messenger.setMockMethodCallHandler(channel, null);
    debugVideoTranscodeSupported = null;
    await temporary.delete(recursive: true);
  });

  test('codec failure never reads or sends the original', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'getMediaInfo') return metadata();
      if (call.method == 'startCompression') {
        return jsonEncode({'onFailure': 'failed'});
      }
      return null;
    });
    await expectLater(
      source.prepareVideo(compress: true, maxUploadSize: 100000000),
      throwsA(isA<MediaPreparationException>()),
    );
    expect(source.reads, 0);
    expect(calls.map((c) => c.method), ['getMediaInfo', 'startCompression']);
  });

  test(
    'unknown large video metadata never triggers an original upload',
    () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return <String, Object>{};
      });
      await expectLater(
        source.prepareVideo(compress: true, maxUploadSize: 100000000),
        throwsA(isA<MediaPreparationException>()),
      );
      expect(source.reads, 0);
      expect(calls.map((c) => c.method), ['getMediaInfo']);
    },
  );

  /// Answers the encoder with [output] and counts the encodes.
  void encodesTo(File output, {Map<String, Object>? info}) {
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'getMediaInfo') return info ?? metadata();
      if (call.method == 'startCompression') {
        return jsonEncode({
          'onSuccess': output.path,
          'originalSize': 1,
          'compressedSize': await output.length(),
        });
      }
      return null;
    });
  }

  Future<File> sparse(String name, int size) async {
    final file = File('${temporary.path}/$name');
    await file.create();
    final handle = await file.open(mode: FileMode.write);
    await handle.truncate(size);
    await handle.close();
    return file;
  }

  Future<XFile> clip(Uint8List bytes) async {
    final file = File('${temporary.path}/clip.mp4');
    await file.writeAsBytes(bytes);
    return XFile(file.path, name: 'clip.mp4', mimeType: 'video/mp4');
  }

  int encodes() => calls.where((c) => c.method == 'startCompression').length;

  test('a larger encode goes out when the source cannot', () async {
    // Fails forever otherwise: every Retry gives the same larger file.
    final output = await sparse('encoded.mp4', source.size + 1);
    encodesTo(output);
    final (video, _) = await source.prepareVideo(
      compress: true,
      maxUploadSize: 100000000,
    );
    expect(video.bytes, hasLength(source.size + 1));
    expect(source.reads, 0);
    expect(await output.exists(), isFalse);
    expect(await File(source.path).exists(), isTrue);
  });

  test('a larger encode of a clip that can go sends the clip', () async {
    final bytes = miniMp4(mediaBytes: 3000000, location: true);
    final file = await clip(bytes);
    final output = await sparse('encoded.mp4', bytes.length + 1);
    encodesTo(output);
    final (video, _) = await file.prepareVideo(
      compress: true,
      maxUploadSize: 100000000,
    );
    expect(video.bytes, hasLength(bytes.length));
    expect(
      String.fromCharCodes(video.bytes),
      isNot(contains('+52.2297')),
      reason: 'the location goes from an unchanged clip too',
    );
    expect(await output.exists(), isFalse);
    expect(await File(file.path).readAsBytes(), bytes);
  });

  group('HEVC', () {
    const lean = <String, Object>{
      'width': 1280,
      'height': 720,
      'durationMs': 20000,
      'bitrate': 1200000,
      'frameRate': 30.0,
      'mimeType': 'video/mp4',
    };

    test('is encoded again where the network does not pass it on', () async {
      final file = await clip(miniMp4(video: 'hvc1', mediaBytes: 3000000));
      final output = File('${temporary.path}/encoded.mp4');
      await output.writeAsBytes(miniMp4());
      encodesTo(output, info: lean);
      final (video, _) = await file.prepareVideo(
        compress: true,
        maxUploadSize: 100000000,
        profile: NetworkMediaProfiles.table['whatsapp']!.standard,
      );
      expect(encodes(), 1);
      expect(video.bytes, miniMp4());
    });

    test('goes unchanged on Slack in HD, like any H.264 clip', () async {
      for (final (codec, profile) in [
        ('hvc1', NetworkMediaProfiles.table['slack']!.hd),
        ('avc1', NetworkMediaProfiles.table['whatsapp']!.standard),
      ]) {
        calls.clear();
        final bytes = miniMp4(video: codec, mediaBytes: 3000000);
        final file = await clip(bytes);
        encodesTo(File('${temporary.path}/unused.mp4'), info: lean);
        final (video, _) = await file.prepareVideo(
          compress: true,
          maxUploadSize: 100000000,
          profile: profile,
        );
        expect(encodes(), 0, reason: codec);
        expect(video.bytes, bytes);
      }
    });
  });

  group('a kept clip goes out as the MP4 it is', () {
    const lean = <String, Object>{
      'width': 1280,
      'height': 720,
      'durationMs': 20000,
      'bitrate': 1200000,
      'frameRate': 30.0,
    };

    Future<XFile> named(String name, String mime, Uint8List bytes) async {
      final file = File('${temporary.path}/$name');
      await file.writeAsBytes(bytes);
      return XFile(file.path, mimeType: mime);
    }

    for (final (name, mime, brand) in [
      ('clip.m4v', 'video/x-m4v', 'M4V '),
      ('clip.3gp', 'video/3gpp', '3gp5'),
      ('clip.mov', 'video/quicktime', 'isom'),
    ]) {
      test('$name with an MP4 inside', () async {
        final bytes = miniMp4(brand: brand, mediaBytes: 3000000);
        encodesTo(File('${temporary.path}/unused.mp4'), info: lean);
        final (video, _) = await (await named(
          name,
          mime,
          bytes,
        )).prepareVideo(compress: true, maxUploadSize: 100000000);
        expect(encodes(), 0);
        expect((video.name, video.mimeType), ('clip.mp4', 'video/mp4'));
        expect(video.bytes, bytes);
      });
    }

    test('a real QuickTime file is encoded, never only renamed', () async {
      final bytes = miniMp4(brand: 'qt  ', mediaBytes: 3000000);
      final output = File('${temporary.path}/encoded.mp4');
      await output.writeAsBytes(miniMp4());
      encodesTo(output, info: lean);
      final file = await named('clip.mov', 'video/quicktime', bytes);
      final (video, _) = await file.prepareVideo(
        compress: true,
        maxUploadSize: 100000000,
      );
      expect(encodes(), 1);
      expect(video.bytes, miniMp4());
      // Sent without an encode it keeps its own type.
      final (kept, _) = await file.prepareVideo(
        compress: false,
        maxUploadSize: 100000000,
      );
      expect((kept.name, kept.mimeType), ('clip.mov', 'video/quicktime'));
    });

    test('a long lean 1080p clip that fits goes in both qualities', () async {
      final row = NetworkMediaProfiles.table['messenger']!;
      final bytes = miniMp4(mediaBytes: 3000000);
      // 8 minutes at 366 kbit/s: too long to encode for 25 MB, small enough
      // to go.
      encodesTo(
        File('${temporary.path}/unused.mp4'),
        info: {
          ...lean,
          'width': 1920,
          'height': 1080,
          'durationMs': 480000,
          'bitrate': 366000,
        },
      );
      for (final preset in [row.standard, row.hd]) {
        final file = await named('clip.mp4', 'video/mp4', bytes);
        final (video, _) = await file.prepareVideo(
          compress: true,
          maxUploadSize: 100000000,
          profile: preset,
        );
        expect(video.bytes, bytes, reason: preset.label);
      }
      expect(encodes(), 0);
    });
  });

  group('the byte limit', () {
    final capped = NetworkMediaPreset.of(
      MediaProfile.standard,
      videoMaxBytes: 25000000,
    );

    setUp(() {
      ExactVideoEncoder.debugCreateLease = () async => (await MediaAccess.open(
        directory: Directory('${temporary.path}/renders'),
      )).createWriter(extension: '.mp4');
    });
    tearDown(() {
      ExactVideoEncoder.debugCreateLease = null;
      ExactVideoEncoder.debugRender = null;
    });

    test('an encode over it is tried once more, smaller', () async {
      final plans = <VideoPlan>[];
      ExactVideoEncoder.debugRender = (from, to, plan) async {
        expect(from, source.path);
        plans.add(plan);
        await File(to).writeAsBytes(miniMp4(location: true));
      };
      final output = await sparse('encoded.mp4', 30000000);
      encodesTo(output);
      final (video, _) = await source.prepareVideo(
        compress: true,
        maxUploadSize: 100000000,
        profile: capped,
      );
      expect(encodes(), 1);
      expect(plans, hasLength(1));
      expect(plans.single.videoBitrate, lessThan(2500 * 1000 * 25 ~/ 30));
      expect(String.fromCharCodes(video.bytes), isNot(contains('+52.2297')));
      expect(await output.exists(), isFalse);
    });

    test('a second encode still over it fails, and only then', () async {
      var renders = 0;
      ExactVideoEncoder.debugRender = (from, to, plan) async {
        renders++;
        final file = File(to);
        await file.writeAsBytes(miniMp4());
        final handle = await file.open(mode: FileMode.append);
        await handle.truncate(26000000);
        await handle.close();
      };
      encodesTo(await sparse('encoded.mp4', 30000000));
      await expectLater(
        source.prepareVideo(
          compress: true,
          maxUploadSize: 100000000,
          profile: capped,
        ),
        throwsA(isA<MediaTooLargeException>()),
      );
      expect((encodes(), renders), (1, 1));
      expect(await File(source.path).exists(), isTrue);
    });

    test('a second encode that breaks says so, not "too long"', () async {
      var renders = 0;
      ExactVideoEncoder.debugRender = (from, to, plan) async {
        renders++;
        throw StateError('fictional codec');
      };
      encodesTo(await sparse('encoded.mp4', 30000000));
      await expectLater(
        source.prepareVideo(
          compress: true,
          maxUploadSize: 100000000,
          profile: capped,
        ),
        throwsA(
          isA<MediaPreparationException>()
              .having((e) => e is MediaTooLargeException, 'too large', isFalse)
              .having((e) => e.message, 'message', isNot(contains('Trim'))),
        ),
      );
      expect((encodes(), renders), (1, 1));
    });

    test('the exact encoder is not asked again once it failed', () async {
      var renders = 0;
      ExactVideoEncoder.debugRender = (from, to, plan) async {
        renders++;
        throw StateError('fictional codec');
      };
      // Economy is under the usual encoder's floor: exact first, then usual,
      // whose result is measured over the limit.
      encodesTo(await sparse('encoded.mp4', 30000000));
      await expectLater(
        source.prepareVideo(
          compress: true,
          maxUploadSize: 100000000,
          profile: NetworkMediaPreset.of(
            MediaProfile.economy,
            videoMaxBytes: 25000000,
          ),
        ),
        throwsA(isA<MediaTooLargeException>()),
      );
      expect((encodes(), renders), (1, 1));
    });

    test('a cancel while the file is being created starts no encode', () async {
      final asked = Completer<void>(), gate = Completer<void>();
      final create = ExactVideoEncoder.debugCreateLease!;
      late ManagedMediaFile lease;
      ExactVideoEncoder.debugCreateLease = () async {
        asked.complete();
        await gate.future;
        return lease = await create();
      };
      var renders = 0;
      ExactVideoEncoder.debugRender = (from, to, plan) async => renders++;
      encodesTo(File('${temporary.path}/unused.mp4'));
      final job = VideoPrepareJob();
      final failed = expectLater(
        source.prepareVideo(
          compress: true,
          maxUploadSize: 100000000,
          job: job,
          profile: MediaProfile.economy,
        ),
        throwsA(isA<VideoPrepareCancelled>()),
      );
      await asked.future;
      await job.cancel();
      gate.complete();
      await failed;
      expect((encodes(), renders), (0, 0));
      expect(await lease.file.exists(), isFalse);
    });

    test('a clip too long for it fails before any encode', () async {
      encodesTo(
        File('${temporary.path}/unused.mp4'),
        info: {...metadata(), 'durationMs': 3600000},
      );
      await expectLater(
        source.prepareVideo(
          compress: true,
          maxUploadSize: 100000000,
          profile: capped,
        ),
        throwsA(isA<MediaTooLargeException>()),
      );
      expect(encodes(), 0);
    });

    test('a bitrate the usual encoder ignores uses the exact one', () async {
      final plans = <VideoPlan>[];
      ExactVideoEncoder.debugRender = (from, to, plan) async {
        plans.add(plan);
        await File(to).writeAsBytes(miniMp4());
      };
      encodesTo(File('${temporary.path}/unused.mp4'));
      await source.prepareVideo(
        compress: true,
        maxUploadSize: 100000000,
        profile: MediaProfile.economy,
      );
      expect(encodes(), 0);
      expect(plans.single.videoBitrate, lessThan(2000 * 1000));
      expect((plans.single.width, plans.single.height), (854, 480));
    });

    test('an exact encode that is not H.264 with AAC falls back', () async {
      for (final wrong in [
        miniMp4(video: 'hvc1'),
        miniMp4(audio: 'samr'),
        miniMp4(audio: 'Opus'),
      ]) {
        calls.clear();
        ExactVideoEncoder.debugRender = (from, to, plan) =>
            File(to).writeAsBytes(wrong);
        final output = File('${temporary.path}/encoded.mp4');
        await output.writeAsBytes(miniMp4());
        encodesTo(output);
        final (video, _) = await source.prepareVideo(
          compress: true,
          maxUploadSize: 100000000,
          profile: MediaProfile.economy,
        );
        expect(encodes(), 1);
        expect(video.bytes, miniMp4());
      }
    });
  });

  test(
    'oversize uncompressed files are refused before native work or reads',
    () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return null;
      });
      await expectLater(
        source.prepareVideo(compress: false, maxUploadSize: 1000000),
        throwsA(isA<FileTooBigMatrixException>()),
      );
      expect(source.reads, 0);
      expect(calls, isEmpty);
    },
  );

  test(
    'economy sends encoded output and keeps original when thumbnail fails',
    () async {
      final output = File('${temporary.path}/encoded.mp4');
      await output.writeAsBytes([8, 9, 10, 11]);
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        if (call.method == 'getMediaInfo') return metadata();
        if (call.method == 'getVideoThumbnail') {
          throw PlatformException(code: 'FAILED');
        }
        return jsonEncode({
          'onSuccess': output.path,
          'originalSize': source.size,
          'compressedSize': 4,
        });
      });
      final (video, thumbnail) = await source.prepareVideo(
        compress: true,
        maxUploadSize: 100000000,
        profile: MediaProfile.economy,
      );
      expect(video.bytes, [8, 9, 10, 11]);
      expect(thumbnail, isNull);
      final arguments =
          calls.firstWhere((c) => c.method == 'startCompression').arguments
              as Map;
      expect(arguments['videoWidth'], 854);
      expect(arguments['videoHeight'], 480);
      expect(arguments['audioBitrate'], 96000);
      expect(source.reads, 0);
      expect(await output.exists(), isFalse);
      expect(await File(source.path).exists(), isTrue);
    },
  );

  test(
    'cancellation during thumbnail generation stops the file read',
    () async {
      final thumbnailStarted = Completer<void>();
      final thumbnailGate = Completer<String?>();
      final job = VideoPrepareJob();
      // A clip that needs no encode.
      final file = _CountedVideo(
        (await clip(miniMp4(mediaBytes: 3000000))).path,
      );
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'getMediaInfo') {
          return {
            'width': 1280,
            'height': 720,
            'durationMs': 60000,
            'bitrate': 2000000,
            'frameRate': 30.0,
            'mimeType': 'video/mp4',
          };
        }
        if (call.method == 'getVideoThumbnail') {
          thumbnailStarted.complete();
          return thumbnailGate.future;
        }
        return null;
      });
      final prepared = file.prepareVideo(
        compress: true,
        maxUploadSize: 100000000,
        job: job,
      );
      final failed = expectLater(
        prepared,
        throwsA(isA<VideoPrepareCancelled>()),
      );
      await thumbnailStarted.future;
      await job.cancel();
      thumbnailGate.complete(null);
      await failed;
      expect(file.wholeReads, 0);
    },
  );
}
