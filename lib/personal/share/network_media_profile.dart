// SPDX-License-Identifier: AGPL-3.0-or-later

/// What each network does with the photos and videos ChatLoom sends, as one
/// table: the preset a send uses without HD (sensibly compressed) and with
/// HD (the most the network keeps, or the original where it keeps bytes).
/// Numbers: wave 17 hdresearch (`wave17-hdresearch-REPORT.md`, bridge code
/// of mautrix-go v0.32 and the forks; official apps' published sizes).
///
/// No bridge reads an "HD" flag: HD is only a larger prepared file.
/// "Original file" goes out as a file (`m.file`), never encoded again.
///
/// Both halves of a row have the same size limit, so a long clip never comes
/// out worse in HD than in Standard. Formats a bridge would convert itself
/// (WhatsApp: PNG and WebP to JPEG q80, HEVC to 2 Mbit/s; Telegram: WebP to
/// JPEG q75) are converted once, better, on the device.
///
/// bridgev2 refuses an event whose `info.size` exceeds the chat's declared
/// `max_size` (`com.beeper.room_features`, portal.go:1207), so
/// [NetworkMediaProfiles.presetFor] always clamps a row to the limits the
/// chat's bridge declares; a bridge that declares none (Discord, legacy)
/// gets the row's [NetworkMediaProfile.fallbackVideoMaxBytes].
///
/// Not verified (needs a real send): what Instagram and non-E2EE Messenger
/// keep server-side (2048 px assumed); WhatsApp's own JPEG quality.
library;

import 'dart:math' as math;

import 'package:chatloom/personal/bridge_health_monitor.dart'
    show bridgeNetworkOfRoom;
import 'package:chatloom/personal/capabilities.dart';
import 'package:chatloom/personal/media/media_quality.dart';
import 'package:matrix/matrix.dart';

/// One concrete preset (a table row's standard or HD half, or a clamped
/// copy of one).
class NetworkMediaPreset implements MediaPreset {
  @override
  final String label;
  @override
  final int photoMaxSide;
  @override
  final int photoJpegQuality;
  @override
  final bool photoOriginal;
  @override
  final int videoMaxSide;
  @override
  final int videoBitrate;
  @override
  final int videoSkipBitrate;
  @override
  final int? videoMaxBytes;
  @override
  final int? videoAudioOverride;
  @override
  final int? photoMaxBytes;
  @override
  final bool photoPngAsJpeg;
  @override
  final bool photoWebpAsJpeg;
  @override
  final bool videoHevc;

  const NetworkMediaPreset({
    required this.label,
    required this.photoMaxSide,
    required this.photoJpegQuality,
    this.photoOriginal = false,
    required this.videoMaxSide,
    required this.videoBitrate,
    required this.videoSkipBitrate,
    this.videoMaxBytes,
    this.videoAudioOverride,
    this.photoMaxBytes,
    this.photoPngAsJpeg = false,
    this.photoWebpAsJpeg = false,
    this.videoHevc = false,
  });

  /// [base]'s numbers with the given overrides.
  NetworkMediaPreset.of(
    MediaPreset base, {
    String? label,
    int? photoMaxSide,
    int? videoMaxSide,
    int? videoBitrate,
    int? videoSkipBitrate,
    int? videoMaxBytes,
    int? photoMaxBytes,
    bool? photoPngAsJpeg,
    bool? photoWebpAsJpeg,
  }) : this(
         label: label ?? base.label,
         photoMaxSide: photoMaxSide ?? base.photoMaxSide,
         photoJpegQuality: base.photoJpegQuality,
         photoOriginal: base.photoOriginal,
         videoMaxSide: videoMaxSide ?? base.videoMaxSide,
         videoBitrate: videoBitrate ?? base.videoBitrate,
         videoSkipBitrate: videoSkipBitrate ?? base.videoSkipBitrate,
         videoMaxBytes: videoMaxBytes ?? base.videoMaxBytes,
         videoAudioOverride: base.videoAudioOverride,
         photoMaxBytes: photoMaxBytes ?? base.photoMaxBytes,
         photoPngAsJpeg: photoPngAsJpeg ?? base.photoPngAsJpeg,
         photoWebpAsJpeg: photoWebpAsJpeg ?? base.photoWebpAsJpeg,
         videoHevc: base.videoHevc,
       );

  @override
  int get videoMaxFps => MediaQuality.videoMaxFps;

  @override
  int get videoAudioBitrate =>
      videoAudioOverride ?? MediaQuality.videoAudioBitrate;

  @override
  bool operator ==(Object other) =>
      other is NetworkMediaPreset &&
      other.label == label &&
      other.photoMaxSide == photoMaxSide &&
      other.photoJpegQuality == photoJpegQuality &&
      other.photoOriginal == photoOriginal &&
      other.videoMaxSide == videoMaxSide &&
      other.videoBitrate == videoBitrate &&
      other.videoSkipBitrate == videoSkipBitrate &&
      other.videoMaxBytes == videoMaxBytes &&
      other.videoAudioOverride == videoAudioOverride &&
      other.photoMaxBytes == photoMaxBytes &&
      other.photoPngAsJpeg == photoPngAsJpeg &&
      other.photoWebpAsJpeg == photoWebpAsJpeg &&
      other.videoHevc == videoHevc;

  @override
  int get hashCode => Object.hash(
    label,
    photoMaxSide,
    photoJpegQuality,
    photoOriginal,
    videoMaxSide,
    videoBitrate,
    videoSkipBitrate,
    videoMaxBytes,
    videoAudioOverride,
    photoMaxBytes,
    photoPngAsJpeg,
    photoWebpAsJpeg,
    videoHevc,
  );

  @override
  String toString() =>
      'NetworkMediaPreset($label ${photoMaxSide}px q$photoJpegQuality'
      '${photoOriginal ? ' original' : ''} ${videoMaxSide}p '
      '${videoBitrate ~/ 1000}k${videoMaxBytes == null ? '' : ' ≤${videoMaxBytes! ~/ 1000000}MB'})';
}

/// One network's row.
class NetworkMediaProfile {
  /// Canonical network (`whatsapp`, `messenger`, …; see `canonicalNetwork`).
  final String network;

  /// Without HD: the sweet spot, never more than the network keeps.
  final MediaPreset standard;

  /// With HD: the most the network keeps without recompressing.
  final MediaPreset hd;

  /// The video size cap when the chat's bridge declares none (Discord's
  /// free upload limit); null: only the declaration and the server limit.
  final int? fallbackVideoMaxBytes;

  const NetworkMediaProfile({
    required this.network,
    required this.standard,
    required this.hd,
    this.fallbackVideoMaxBytes,
  });
}

const _mb = 1000 * 1000;
const _mib = 1024 * 1024;

/// 720p / 1080p as the long side of a 16:9 frame.
const _p720 = 1280;
const _p1080 = 1920;

NetworkMediaPreset _preset(
  String label, {
  required int photo,
  required int q,
  bool original = false,
  required int video,
  required int bitrate,
  int? skipBitrate,
  int? maxBytes,
  int? photoMaxBytes,
  bool pngAsJpeg = false,
  bool webpAsJpeg = false,
  bool hevc = false,
}) => NetworkMediaPreset(
  label: label,
  photoMaxSide: photo,
  photoJpegQuality: q,
  photoOriginal: original,
  videoMaxSide: video,
  videoBitrate: bitrate,
  // A source this lean at the target size is kept (re-encoding only loses).
  videoSkipBitrate: skipBitrate ?? bitrate * 13 ~/ 10,
  videoMaxBytes: maxBytes,
  photoMaxBytes: photoMaxBytes,
  photoPngAsJpeg: pngAsJpeg,
  photoWebpAsJpeg: webpAsJpeg,
  videoHevc: hevc,
);

abstract final class NetworkMediaProfiles {
  /// Matrix itself and networks without a row: the global profiles.
  static const fallback = NetworkMediaProfile(
    network: 'matrix',
    standard: MediaProfile.standard,
    hd: MediaProfile.hd,
  );

  /// A bridged chat of a network without a row (hdresearch's fallback):
  /// the global profiles, 25 MB per video unless declared.
  static const unknownBridge = NetworkMediaProfile(
    network: 'unknown',
    standard: MediaProfile.standard,
    hd: MediaProfile.hd,
    fallbackVideoMaxBytes: 25 * _mb,
  );

  /// Keys: canonical networks (`canonicalNetwork`); Messenger splits by
  /// end-to-end encryption ([messengerKey]).
  static final table = <String, NetworkMediaProfile>{
    // E2EE: the bytes arrive as sent. PNG/WebP would become JPEG q80
    // (alpha lost) and MOV/WebM a 2 Mbit/s re-encode on the bridge, which
    // the client avoids by sending JPEG and MP4. Video above 100 MB only
    // as a file.
    'whatsapp': NetworkMediaProfile(
      network: 'whatsapp',
      standard: _preset(
        'whatsapp-standard',
        photo: 1600,
        q: 80,
        video: _p720,
        bitrate: 2500 * 1000,
        skipBitrate: MediaQuality.videoSkipBitrate,
        maxBytes: 100 * _mb,
        pngAsJpeg: true,
        webpAsJpeg: true,
      ),
      hd: _preset(
        'whatsapp-hd',
        photo: 4096,
        q: 88,
        video: _p1080,
        bitrate: 6000 * 1000,
        maxBytes: 100 * _mb,
        pngAsJpeg: true,
        webpAsJpeg: true,
      ),
    ),
    // Photos are re-encoded by Telegram (≤1280 and ≤2560 layers), videos
    // in chats are not; Telegram's own ladder: 720p 2.6, 1080p 6.8 Mbit/s.
    'telegram': NetworkMediaProfile(
      network: 'telegram',
      standard: _preset(
        'telegram-standard',
        photo: 1280,
        q: 87,
        video: _p720,
        bitrate: 2600 * 1000,
        skipBitrate: MediaQuality.videoSkipBitrate,
        photoMaxBytes: 10 * _mib,
        webpAsJpeg: true,
      ),
      hd: _preset(
        'telegram-hd',
        photo: 2560,
        q: 92,
        video: _p1080,
        bitrate: 6800 * 1000,
        photoMaxBytes: 10 * _mib,
        webpAsJpeg: true,
      ),
    ),
    // Messenger over WhatsApp's E2EE transport: bytes kept, 100 MB.
    'messenger+e2e': NetworkMediaProfile(
      network: 'messenger',
      standard: _preset(
        'messenger-e2ee-standard',
        photo: 2048,
        q: 80,
        video: _p720,
        bitrate: 2500 * 1000,
        skipBitrate: MediaQuality.videoSkipBitrate,
        maxBytes: 100 * _mb,
      ),
      hd: _preset(
        'messenger-e2ee-hd',
        photo: 4096,
        q: 88,
        video: _p1080,
        bitrate: 6000 * 1000,
        maxBytes: 100 * _mb,
      ),
    ),
    // Messenger without E2EE (groups): Meta's CDN re-processes; 25 MB video.
    'messenger': NetworkMediaProfile(
      network: 'messenger',
      standard: _preset(
        'messenger-standard',
        photo: 2048,
        q: 80,
        video: _p720,
        bitrate: 2500 * 1000,
        skipBitrate: MediaQuality.videoSkipBitrate,
        maxBytes: 25 * _mb,
        photoMaxBytes: 8 * _mb,
      ),
      hd: _preset(
        'messenger-hd',
        photo: 2048,
        q: 90,
        video: _p1080,
        bitrate: 5000 * 1000,
        maxBytes: 25 * _mb,
        photoMaxBytes: 8 * _mb,
      ),
      fallbackVideoMaxBytes: 25 * _mb,
    ),
    // Instagram DM: re-processed server-side (sizes unpublished); 25 MB.
    'instagram': NetworkMediaProfile(
      network: 'instagram',
      standard: _preset(
        'instagram-standard',
        photo: 1440,
        q: 80,
        video: _p720,
        bitrate: 2500 * 1000,
        skipBitrate: MediaQuality.videoSkipBitrate,
        maxBytes: 25 * _mb,
        photoMaxBytes: 8 * _mb,
      ),
      hd: _preset(
        'instagram-hd',
        photo: 2048,
        q: 90,
        video: _p1080,
        bitrate: 5000 * 1000,
        maxBytes: 25 * _mb,
        photoMaxBytes: 8 * _mb,
      ),
      fallbackVideoMaxBytes: 25 * _mb,
    ),
    // Slack keeps the upload (1 GB): HD sends the original where it fits.
    'slack': NetworkMediaProfile(
      network: 'slack',
      standard: MediaProfile.standard,
      hd: _preset(
        'slack-hd',
        photo: 4096,
        q: 90,
        original: true,
        video: 3840,
        bitrate: 8000 * 1000,
        skipBitrate: 1 << 40,
        hevc: true,
      ),
    ),
    // Legacy Discord bridge: no room features; free accounts 20 MB per file
    // (Nitro unknown). HD sends the original where it fits.
    'discord': NetworkMediaProfile(
      network: 'discord',
      standard: _preset(
        'discord-standard',
        photo: 2048,
        q: 80,
        video: _p720,
        bitrate: 2500 * 1000,
        skipBitrate: MediaQuality.videoSkipBitrate,
        maxBytes: 20 * _mb,
        photoMaxBytes: 20 * _mb,
      ),
      hd: _preset(
        'discord-hd',
        photo: 4096,
        q: 90,
        original: true,
        video: _p1080,
        bitrate: 6000 * 1000,
        skipBitrate: 1 << 40,
        maxBytes: 20 * _mb,
        photoMaxBytes: 20 * _mb,
      ),
      fallbackVideoMaxBytes: 20 * _mb,
    ),
    // Not deployed yet; Signal Android's own sizes. 100 MiB per file.
    'signal': NetworkMediaProfile(
      network: 'signal',
      standard: _preset(
        'signal-standard',
        photo: 1600,
        q: 70,
        video: _p720,
        bitrate: 2000 * 1000,
        skipBitrate: MediaQuality.videoSkipBitrate,
        maxBytes: 100 * _mib,
      ),
      hd: _preset(
        'signal-hd',
        photo: 4096,
        q: 75,
        video: _p1080,
        bitrate: 5000 * 1000,
        maxBytes: 100 * _mib,
      ),
    ),
  };

  /// The table key of a Messenger chat: `messenger+e2e` when its bridge's
  /// room features id carries `+e2e` (Messenger over WhatsApp's transport).
  static String messengerKey(Room room) {
    final states = room.states[bridgeFeaturesEventType]?.values;
    for (final state in states ?? const <StrippedStateEvent>[]) {
      final id = state.content['id'];
      if (id is String && id.contains('+e2e')) return 'messenger+e2e';
    }
    return 'messenger';
  }

  /// The row of [room]: by its bridge's network, the fallback for Matrix.
  static NetworkMediaProfile ofRoom(Room room) {
    final network = bridgeNetworkOfRoom(room);
    if (network == null) {
      const bridgeTypes = [
        'm.bridge',
        'uk.half-shot.bridge',
        'com.beeper.bridge',
      ];
      final bridged = bridgeTypes.any(
        (type) => room.states[type]?.isNotEmpty ?? false,
      );
      return bridged ? unknownBridge : fallback;
    }
    if (network == 'messenger') return table[messengerKey(room)]!;
    return table[network] ?? unknownBridge;
  }

  /// The row of [network] (canonical name, `messenger+e2e`), else
  /// [fallback].
  static NetworkMediaProfile of(String? network) => table[network] ?? fallback;

  /// The preset a send to [room] uses: Economy has the global economy
  /// numbers with the network's formats and limits, otherwise the network's
  /// standard or HD half; each clamped to the limits [room]'s bridge
  /// declares.
  static MediaPreset presetFor(Room room, MediaProfile profile) {
    final row = ofRoom(room);
    return clampToDeclared(
      _rowPreset(row, profile),
      image: RoomCapabilities.evidenceForFeature(BridgeFeature.image, room),
      video: RoomCapabilities.evidenceForFeature(BridgeFeature.video, room),
      fallbackVideoMaxBytes: row.fallbackVideoMaxBytes,
    );
  }

  static MediaPreset _rowPreset(
    NetworkMediaProfile row,
    MediaProfile profile,
  ) => switch (profile) {
    MediaProfile.economy => _economy(row.standard),
    MediaProfile.standard => row.standard,
    MediaProfile.hd => row.hd,
  };

  static MediaPreset _economy(MediaPreset standard) {
    if (standard.videoMaxBytes == null &&
        standard.photoMaxBytes == null &&
        !standard.photoPngAsJpeg &&
        !standard.photoWebpAsJpeg) {
      return MediaProfile.economy;
    }
    return NetworkMediaPreset.of(
      MediaProfile.economy,
      videoMaxBytes: standard.videoMaxBytes,
      photoMaxBytes: standard.photoMaxBytes,
      photoPngAsJpeg: standard.photoPngAsJpeg,
      photoWebpAsJpeg: standard.photoWebpAsJpeg,
    );
  }

  /// A server limit under this can be smaller than one compressed photo.
  static const _photoServerLimit = 50 * _mb;

  /// [preset] on a server that takes at most [maxUploadSize] per file.
  static MediaPreset within(MediaPreset preset, int maxUploadSize) {
    final photo = preset.photoMaxBytes, video = preset.videoMaxBytes;
    final clampPhoto =
        maxUploadSize < _photoServerLimit &&
        (photo == null || maxUploadSize < photo);
    final clampVideo = video == null || maxUploadSize < video;
    if (!clampPhoto && !clampVideo) return preset;
    return NetworkMediaPreset.of(
      preset,
      photoMaxBytes: clampPhoto ? maxUploadSize : null,
      videoMaxBytes: clampVideo ? maxUploadSize : null,
    );
  }

  /// [preset] within the declared [image] and [video] limits (`max_width`,
  /// `max_height`, `max_size`; [fallbackVideoMaxBytes] when no `max_size`
  /// is declared). Without a limit [preset] is returned unchanged (the same
  /// object).
  static MediaPreset clampToDeclared(
    MediaPreset preset, {
    BridgeCapabilityEvidence? image,
    BridgeCapabilityEvidence? video,
    int? fallbackVideoMaxBytes,
  }) {
    int? side(BridgeCapabilityEvidence? evidence) {
      final limits = evidence?.limits ?? const <String, int>{};
      final sides = [?limits['max_width'], ?limits['max_height']];
      return sides.isEmpty ? null : sides.reduce(math.min);
    }

    final photoSide = side(image);
    final videoSide = side(video);
    final videoBytes = video?.limits['max_size'] ?? fallbackVideoMaxBytes;
    final photoBytes = image?.limits['max_size'];
    final clampPhotoBytes =
        photoBytes != null &&
        photoBytes < _photoServerLimit &&
        (preset.photoMaxBytes == null || photoBytes < preset.photoMaxBytes!);
    final clampPhoto = photoSide != null && photoSide < preset.photoMaxSide;
    final clampVideo = videoSide != null && videoSide < preset.videoMaxSide;
    final clampBytes =
        videoBytes != null &&
        (preset.videoMaxBytes == null || videoBytes < preset.videoMaxBytes!);
    if (!clampPhoto && !clampVideo && !clampBytes && !clampPhotoBytes) {
      return preset;
    }
    return NetworkMediaPreset.of(
      preset,
      photoMaxSide: clampPhoto ? photoSide : null,
      videoMaxSide: clampVideo ? videoSide : null,
      videoMaxBytes: clampBytes ? videoBytes : null,
      photoMaxBytes: clampPhotoBytes ? photoBytes : null,
    );
  }
}
