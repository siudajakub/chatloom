// SPDX-License-Identifier: AGPL-3.0-or-later
// Fictional rooms only: per-network presets, clamping and the photo target.
import 'package:chatloom/personal/capabilities.dart';
import 'package:chatloom/personal/media/media_quality.dart';
import 'package:chatloom/personal/media/mp4_info.dart';
import 'package:chatloom/personal/merged_attachments.dart';
import 'package:chatloom/personal/share/network_media_profile.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../notion/conversation_test_support.dart';
import '../media/mini_mp4.dart';

void main() {
  ConversationRoom room(String network, {Map<String, dynamic>? features}) {
    final client = ConversationClient();
    final room = ConversationRoom(
      client,
      '!$network:example.invalid',
      network: network,
    );
    if (features != null) {
      room.state(bridgeFeaturesEventType, features, key: 'fixture');
    }
    return room;
  }

  group('table', () {
    test('every row: HD at least as sharp as standard', () {
      for (final row in NetworkMediaProfiles.table.values) {
        expect(
          row.hd.photoMaxSide,
          greaterThanOrEqualTo(row.standard.photoMaxSide),
          reason: row.network,
        );
        expect(
          row.hd.videoMaxSide,
          greaterThanOrEqualTo(row.standard.videoMaxSide),
          reason: row.network,
        );
        expect(
          row.hd.videoBitrate,
          greaterThanOrEqualTo(row.standard.videoBitrate),
          reason: row.network,
        );
      }
    });

    test('WhatsApp: 1600 px standard, 4096 px q88 and 1080p in HD', () {
      final whatsapp = room('whatsapp');
      final standard = NetworkMediaProfiles.presetFor(
        whatsapp,
        MediaProfile.standard,
      );
      final hd = NetworkMediaProfiles.presetFor(whatsapp, MediaProfile.hd);
      expect(standard.photoMaxSide, 1600);
      expect(hd.photoMaxSide, 4096);
      expect(hd.photoJpegQuality, 88);
      expect(hd.videoMaxSide, 1920);
      expect(hd.videoMaxBytes, 100 * 1000 * 1000);
    });

    test('Telegram: its own ladder (1280 q87 / 2560 q92)', () {
      final telegram = room('telegram');
      final standard = NetworkMediaProfiles.presetFor(
        telegram,
        MediaProfile.standard,
      );
      expect((standard.photoMaxSide, standard.photoJpegQuality), (1280, 87));
      final hd = NetworkMediaProfiles.presetFor(telegram, MediaProfile.hd);
      expect((hd.photoMaxSide, hd.photoJpegQuality), (2560, 92));
      expect(hd.videoBitrate, 6800 * 1000);
    });

    test('Messenger splits by end-to-end encryption', () {
      final plain = room('facebookgo', features: {'id': 'meta-caps'});
      final e2ee = room('facebookgo', features: {'id': 'meta-caps+e2e'});
      expect(
        NetworkMediaProfiles.presetFor(plain, MediaProfile.hd).photoMaxSide,
        2048,
      );
      expect(
        NetworkMediaProfiles.presetFor(plain, MediaProfile.hd).videoMaxBytes,
        25 * 1000 * 1000,
      );
      expect(
        NetworkMediaProfiles.presetFor(e2ee, MediaProfile.hd).photoMaxSide,
        4096,
      );
    });

    test('Discord declares nothing: the 20 MB fallback caps video', () {
      final discord = room('discord');
      // The fixture's default features declare no file limits.
      final standard = NetworkMediaProfiles.presetFor(
        discord,
        MediaProfile.standard,
      );
      expect(standard.videoMaxBytes, 20 * 1000 * 1000);
      final hd = NetworkMediaProfiles.presetFor(discord, MediaProfile.hd);
      expect(hd.photoOriginal, isTrue);
    });

    test('economy keeps its sizes, with the network formats and limits', () {
      final preset = NetworkMediaProfiles.presetFor(
        room('whatsapp'),
        MediaProfile.economy,
      );
      expect(preset.photoMaxSide, MediaProfile.economy.photoMaxSide);
      expect(preset.photoJpegQuality, MediaProfile.economy.photoJpegQuality);
      expect(preset.videoBitrate, MediaProfile.economy.videoBitrate);
      expect(preset.photoPngAsJpeg, isTrue);
      expect(preset.videoMaxBytes, 100 * 1000 * 1000);
      expect(
        NetworkMediaProfiles.presetFor(room('slack'), MediaProfile.economy),
        MediaProfile.economy,
      );
    });

    test('formats: only what the bridge would convert badly', () {
      ({bool png, bool webp, bool hevc}) formats(String key) {
        final hd = NetworkMediaProfiles.table[key]!.hd;
        return (
          png: hd.photoPngAsJpeg,
          webp: hd.photoWebpAsJpeg,
          hevc: hd.videoHevc,
        );
      }

      expect(formats('whatsapp'), (png: true, webp: true, hevc: false));
      expect(formats('telegram'), (png: false, webp: true, hevc: false));
      expect(formats('slack'), (png: false, webp: false, hevc: true));
      expect(formats('instagram'), (png: false, webp: false, hevc: false));
      expect(NetworkMediaProfiles.table['slack']!.standard.videoHevc, isFalse);
    });

    test('a small server limit clamps photos and videos, a large one not', () {
      final slack = NetworkMediaProfiles.table['slack']!.hd;
      final small = NetworkMediaProfiles.within(slack, 5000000);
      expect((small.photoMaxBytes, small.videoMaxBytes), (5000000, 5000000));
      expect(small.videoHevc, isTrue);
      final large = NetworkMediaProfiles.within(slack, 100000000);
      expect((large.photoMaxBytes, large.videoMaxBytes), (null, 100000000));
      final instagram = NetworkMediaProfiles.table['instagram']!.hd;
      expect(
        NetworkMediaProfiles.within(instagram, 100000000),
        same(instagram),
      );
    });

    test('HD never makes a long clip worse than Standard', () {
      for (final MapEntry(:key, :value) in NetworkMediaProfiles.table.entries) {
        for (final seconds in [20, 60, 180, 400, 700]) {
          VideoPlan plan(MediaPreset preset) => VideoPlan.decide(
            width: 3840,
            height: 2160,
            durationMs: seconds * 1000,
            bytes: seconds * 6000000,
            bitrate: 48000000,
            frameRate: 30,
            mimeType: 'video/mp4',
            maxUploadSize: 100000000,
            profile: preset,
          );
          final standard = plan(value.standard), hd = plan(value.hd);
          final why = '$key, $seconds s';
          expect(
            hd.videoBitrate,
            greaterThanOrEqualTo(standard.videoBitrate),
            reason: why,
          );
          expect(hd.width, greaterThanOrEqualTo(standard.width), reason: why);
          expect(hd.tooLarge, standard.tooLarge, reason: why);
          final limit = hd.maxBytes!;
          if (!hd.tooLarge) {
            expect(
              hd.estimatedBytes(seconds * 1000),
              lessThanOrEqualTo(limit),
              reason: why,
            );
          }
        }
      }
    });

    test('an unknown bridge gets the global profiles with 25 MB video', () {
      final other = room('linkedin');
      final preset = NetworkMediaProfiles.presetFor(other, MediaProfile.hd);
      expect(preset.photoMaxSide, MediaQuality.photoHdMaxSide);
      expect(preset.videoMaxBytes, 25 * 1000 * 1000);
    });
  });

  group('declared limits win', () {
    test('max_size and max_width clamp the preset', () {
      final instagram = room(
        'instagram',
        features: {
          'id': 'meta-caps',
          'file': {
            'm.image': {
              'mime_types': {'image/jpeg': 2},
              'max_width': 1080,
              'max_height': 1350,
            },
            'm.video': {
              'mime_types': {'video/mp4': 2},
              'max_size': 15 * 1000 * 1000,
            },
          },
        },
      );
      final hd = NetworkMediaProfiles.presetFor(instagram, MediaProfile.hd);
      expect(hd.photoMaxSide, 1080);
      expect(hd.videoMaxBytes, 15 * 1000 * 1000);
      // Quality stays the row's.
      expect(hd.photoJpegQuality, 90);
    });

    test('a larger declaration never loosens the row', () {
      final preset = NetworkMediaProfiles.clampToDeclared(
        MediaProfile.hd,
        video: const BridgeCapabilityEvidence(
          CapabilityResult(CapabilityStatus.available, ''),
          limits: {'max_size': 2000 * 1000 * 1000},
        ),
      );
      expect(preset.videoMaxBytes, 2000 * 1000 * 1000);
      expect(
        NetworkMediaProfiles.clampToDeclared(MediaProfile.hd),
        same(MediaProfile.hd),
      );
    });
  });

  group('photo target', () {
    test('packs a quality off the band and unpacks it', () {
      const preset = NetworkMediaPreset(
        label: 'fixture',
        photoMaxSide: 1280,
        photoJpegQuality: 87,
        videoMaxSide: 1280,
        videoBitrate: 1,
        videoSkipBitrate: 1,
      );
      final packed = PhotoTarget.pack(preset);
      expect(packed, greaterThan(65535));
      expect(PhotoTarget.unpack(packed), (1280, 87));
      // A plain side (older sends, Retry) keeps its band.
      expect(PhotoTarget.unpack(2048), (2048, null));
      expect(PhotoTarget.pack(MediaProfile.standard), 2048);
    });

    test('carries the network formats and byte limit for Retry', () {
      for (final preset in [
        NetworkMediaProfiles.table['whatsapp']!.standard,
        NetworkMediaProfiles.table['telegram']!.hd,
        NetworkMediaProfiles.table['discord']!.hd,
      ]) {
        final packed = PhotoTarget.pack(preset);
        expect(PhotoTarget.unpack(packed).$1, preset.photoMaxSide);
        final rules = PhotoTarget.rules(packed);
        expect(rules.pngAsJpeg, preset.photoPngAsJpeg);
        expect(rules.webpAsJpeg, preset.photoWebpAsJpeg);
        final limit = preset.photoMaxBytes;
        if (limit == null) {
          expect(rules.maxBytes, isNull);
        } else {
          expect(rules.maxBytes, inInclusiveRange(limit - 100000, limit));
        }
      }
      // A plain side has no rules.
      final plain = PhotoTarget.rules(2048);
      expect((plain.pngAsJpeg, plain.webpAsJpeg), (false, false));
      expect(plain.maxBytes, isNull);
    });

    test('a network quality reaches the JPEG encoder plan', () {
      final plan = PhotoPlan.decide(
        format: PhotoFormat.jpeg,
        width: 4000,
        height: 3000,
        bytes: 5000000,
        maxSide: 1280,
        jpegQuality: 87,
      );
      expect((plan.width, plan.quality), (1280, 87));
    });

    test('original keeps a large upright JPEG within the side', () {
      final plan = PhotoPlan.decide(
        format: PhotoFormat.jpeg,
        width: 4000,
        height: 3000,
        bytes: 9000000,
        maxSide: 4096,
        jpegQuality: PhotoTarget.original,
      );
      expect(plan.action, PhotoAction.keep);
      final bigger = PhotoPlan.decide(
        format: PhotoFormat.jpeg,
        width: 6000,
        height: 4000,
        bytes: 9000000,
        maxSide: 4096,
        jpegQuality: PhotoTarget.original,
      );
      expect(bigger.action, PhotoAction.jpeg);
      expect(bigger.quality, 90);
    });
  });

  group('video under a network cap', () {
    const capped = NetworkMediaPreset(
      label: 'capped',
      photoMaxSide: 2048,
      photoJpegQuality: 90,
      videoMaxSide: 1920,
      videoBitrate: 5000 * 1000,
      videoSkipBitrate: 6500 * 1000,
      videoMaxBytes: 25 * 1000 * 1000,
    );

    test('a lean source over the cap is re-encoded to fit', () {
      final plan = VideoPlan.decide(
        width: 1920,
        height: 1080,
        durationMs: 30000,
        bytes: 22 * 1000 * 1000,
        bitrate: 5800 * 1000,
        frameRate: 30,
        mimeType: 'video/mp4',
        profile: const NetworkMediaPreset(
          label: 'tiny-cap',
          photoMaxSide: 2048,
          photoJpegQuality: 90,
          videoMaxSide: 1920,
          videoBitrate: 5000 * 1000,
          videoSkipBitrate: 6500 * 1000,
          videoMaxBytes: 20 * 1000 * 1000,
        ),
      );
      expect(plan.skip, isFalse);
      expect(plan.targetSizeMb, lessThanOrEqualTo(19));
    });

    test('a long clip steps down to 720p and fits the cap', () {
      final plan = VideoPlan.decide(
        width: 3840,
        height: 2160,
        durationMs: 180000,
        bytes: 900 * 1000 * 1000,
        bitrate: 40000000,
        frameRate: 30,
        mimeType: 'video/mp4',
        profile: capped,
      );
      expect((plan.width, plan.height), (1280, 720));
      expect(plan.targetSizeMb, lessThanOrEqualTo(24));
    });

    test('a short clip keeps 1080p under the cap', () {
      final plan = VideoPlan.decide(
        width: 3840,
        height: 2160,
        durationMs: 20000,
        bytes: 120 * 1000 * 1000,
        bitrate: 48000000,
        frameRate: 30,
        mimeType: 'video/mp4',
        profile: capped,
      );
      expect((plan.width, plan.height), (1920, 1080));
      expect(plan.targetSizeMb, lessThanOrEqualTo(24));
    });
  });

  group('the check before the upload', () {
    CapabilityResult check(
      BridgeMediaRequest media,
      MediaPreset? preset, {
      BridgeFeature feature = BridgeFeature.video,
      Mp4Info? layout,
      Map<String, dynamic>? features,
    }) => checkAttachment(room('instagram', features: features), (
      feature: feature,
      media: media,
      layout: layout,
    ), compressTo: preset);
    BridgeMediaRequest video(double seconds, int size) => BridgeMediaRequest(
      mimeType: 'video/mp4',
      sizeBytes: size,
      width: 1920,
      height: 1080,
      durationSeconds: seconds,
    );
    final row = NetworkMediaProfiles.table['instagram']!;
    const files = {
      'file': {
        'm.file': {
          'mime_types': {'*/*': 2},
          'max_size': 25 * 1000 * 1000,
        },
      },
    };

    test('HD that cannot be sharp offers Standard, which goes', () {
      final long = video(300, 400 * 1000 * 1000);
      final hd = check(long, row.hd);
      expect(hd.status, CapabilityStatus.unavailable);
      expect(hd.reason, contains('Choose Standard'));
      expect(hd.reason, contains('25 MB'));
      expect(
        check(long, row.standard).status,
        isNot(CapabilityStatus.unavailable),
      );
    });

    test('a long lean clip that fits goes in every quality', () async {
      // 8 minutes, 22 MB: too long to encode for 25 MB, but it fits.
      final lean = video(480, 22 * 1000 * 1000);
      for (final preset in [row.standard, row.hd]) {
        expect(
          check(lean, preset).status,
          isNot(CapabilityStatus.unavailable),
          reason: preset.label,
        );
      }
      // Not as HEVC: it would have to be encoded.
      final hevc = await Mp4Info.ofBytes(miniMp4(video: 'hvc1'));
      expect(
        check(lean, row.standard, layout: hevc).reason,
        contains('Trim it'),
      );
    });

    test('a clip that could not be probed is not judged by its raw size', () {
      const raw = BridgeMediaRequest(
        mimeType: 'video/quicktime',
        sizeBytes: 300 * 1000 * 1000,
      );
      Map<String, dynamic> takes(Map<String, dynamic> media) => {'file': media};
      final declared = takes({
        'm.video': {
          'mime_types': {'video/mp4': 2},
          'max_size': 25 * 1000 * 1000,
        },
      });
      expect(
        check(raw, row.standard, features: declared).status,
        CapabilityStatus.unverified,
      );
      // A network without videos still says so.
      expect(
        check(
          raw,
          row.standard,
          features: takes({
            'm.image': {
              'mime_types': {'image/jpeg': 2},
            },
          }),
        ).status,
        CapabilityStatus.unavailable,
      );
    });

    test('a clip too long for the network says to trim it', () {
      final result = check(video(3600, 900 * 1000 * 1000), row.standard);
      expect(result.status, CapabilityStatus.unavailable);
      expect(result.reason, contains('Trim it'));
    });

    test('an original over the limit names both sizes and HD', () {
      final result = check(video(60, 160 * 1000 * 1000), null, features: files);
      expect(result.status, CapabilityStatus.unavailable);
      expect(result.reason, contains('160 MB'));
      expect(result.reason, contains('25 MB'));
      expect(result.reason, contains('HD or Standard'));
    });

    test('a document over the limit is refused without a quality', () {
      final result = check(
        const BridgeMediaRequest(
          mimeType: 'application/pdf',
          sizeBytes: 30 * 1000 * 1000,
        ),
        row.standard,
        feature: BridgeFeature.upload,
        features: files,
      );
      expect(result.status, CapabilityStatus.unavailable);
      expect(result.reason, isNot(contains('Standard')));
    });

    test('what the bridge says nothing about is only unverified', () {
      expect(
        check(video(20, 30 * 1000 * 1000), row.hd).status,
        isNot(CapabilityStatus.unavailable),
      );
    });
  });

  group('merged preflight measures what is sent', () {
    test('a 4K 300 MB video fits a 25 MB network once compressed', () {
      final measured = compressedMeasurement((
        feature: BridgeFeature.video,
        media: const BridgeMediaRequest(
          mimeType: 'video/mp4',
          sizeBytes: 300 * 1000 * 1000,
          width: 3840,
          height: 2160,
          durationSeconds: 60,
        ),
        layout: null,
      ), NetworkMediaProfiles.table['instagram']!.standard);
      expect(measured.sizeBytes, lessThanOrEqualTo(25 * 1000 * 1000));
      expect(measured.width, 1280);
    });

    test('a photo is measured at the preset side', () {
      final measured = compressedMeasurement((
        feature: BridgeFeature.image,
        media: const BridgeMediaRequest(
          mimeType: 'image/heic',
          sizeBytes: 12 * 1000 * 1000,
          width: 8000,
          height: 6000,
        ),
        layout: null,
      ), MediaProfile.standard);
      expect((measured.width, measured.height), (2048, 1536));
      expect(measured.sizeBytes, lessThan(12 * 1000 * 1000));
      expect(measured.mimeType, 'image/jpeg');
    });

    test('a kept clip is checked as the MP4 it goes out as', () async {
      Future<BridgeMediaRequest> sent(String brand, String mime) async =>
          compressedMeasurement((
            feature: BridgeFeature.video,
            media: BridgeMediaRequest(
              mimeType: mime,
              sizeBytes: 3000000,
              width: 1280,
              height: 720,
              durationSeconds: 20,
            ),
            layout: await Mp4Info.ofBytes(miniMp4(brand: brand)),
          ), MediaProfile.standard);
      for (final (brand, mime) in [
        ('M4V ', 'video/x-m4v'),
        ('3gp5', 'video/3gpp'),
        ('isom', 'video/quicktime'),
      ]) {
        final media = await sent(brand, mime);
        expect(media.mimeType, 'video/mp4', reason: mime);
        expect(media.sizeBytes, 3000000, reason: 'kept, not encoded');
      }
    });

    test('a small HEIC is checked as the JPEG that is sent', () {
      final measured = compressedMeasurement((
        feature: BridgeFeature.image,
        media: const BridgeMediaRequest(
          mimeType: 'image/heic',
          sizeBytes: 200 * 1000,
          width: 1000,
          height: 800,
        ),
        layout: null,
      ), MediaProfile.standard);
      expect(measured.mimeType, 'image/jpeg');
      expect((measured.width, measured.height), (1000, 800));
    });

    test('a video without a duration is measured as it is', () {
      const media = BridgeMediaRequest(
        mimeType: 'video/mp4',
        sizeBytes: 300 * 1000 * 1000,
        width: 3840,
        height: 2160,
      );
      expect(
        compressedMeasurement((
          feature: BridgeFeature.video,
          media: media,
          layout: null,
        ), MediaProfile.standard),
        same(media),
      );
    });
  });
}
