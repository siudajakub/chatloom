// SPDX-FileCopyrightText: 2019-Present Christian Kußowski
// SPDX-FileCopyrightText: 2019-Present Contributors to FluffyChat
//
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:chatloom/config/setting_keys.dart';
import 'package:chatloom/config/themes.dart';
import 'package:chatloom/personal/media/media_diagnostics.dart';
import 'package:chatloom/personal/media/media_inflight.dart';
import 'package:chatloom/personal/media/protected_matrix_database.dart';
import 'package:chatloom/personal/media/unmetered_network.dart';
import 'package:chatloom/ui/notion/notion.dart';
import 'package:chatloom/utils/bounded_byte_cache.dart';
import 'package:chatloom/utils/client_download_content_extension.dart';
import 'package:chatloom/utils/matrix_sdk_extensions/matrix_file_extension.dart';
import 'package:chatloom/utils/mobile_sync_policy.dart';
import 'package:chatloom/widgets/cover_resize_image.dart';
import 'package:chatloom/widgets/lottie_sticker_data.dart';
import 'package:chatloom/widgets/matrix.dart';
import 'package:http/http.dart' as http;
import 'package:lottie/lottie.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';
import 'package:personal_core/personal_core.dart'
    show RoundMediaPolicy, RoundVideoDescriptor;

/// Where an [MxcImage] stands, for callers that draw their own progress.
enum MxcImageLoad {
  /// No frame yet: downloading, decrypting or decoding.
  loading,

  /// The first frame is on screen.
  ready,

  /// The media could not be loaded or decoded. Network errors keep retrying
  /// in the background and may still turn into [ready].
  failed,
}

/// Fetches the bytes of an unencrypted `mxc://` [uri] in place of
/// `downloadMxcCached` (the same request: [isThumbnail] at physical [width]
/// × [height]). The sticker panel keeps its own long-lived disk cache this
/// way without a fork of [MxcImage].
typedef MxcBytesLoader =
    Future<Uint8List> Function(
      Client client,
      Uri uri, {
      num? width,
      num? height,
      required bool isThumbnail,
      required bool animated,
      required ThumbnailMethod thumbnailMethod,
    });

class MxcImage extends StatefulWidget {
  final Uri? uri;
  final Event? event;
  final double? width;
  final double? height;
  final BoxFit? fit;
  final bool isThumbnail;
  final bool animated;
  final Duration retryDuration;

  /// When set, a terminal failure (not found, undecodable) is asked again
  /// after this delay (doubling), and on app resume: for media that may
  /// appear later, like bridged avatars.
  final Duration? retryFailedAfter;
  final Duration animationDuration;
  final Curve animationCurve;
  final ThumbnailMethod thumbnailMethod;
  final Widget Function(BuildContext context)? placeholder;
  final bool usePlaceholderOnError;
  final String? cacheKey;
  final String? cacheName;
  final Client? client;
  final BorderRadius borderRadius;

  /// Decode a full-size image ([isThumbnail] false) only as large as needed
  /// to cover [width] × [height] (see [CoverResizeImage]).
  final bool decodeToCover;

  /// Paint opacity applied while drawing the image (no compositing layer).
  final double opacity;

  /// Caps the decode of a full-size image ([isThumbnail] false) to this many
  /// physical pixels on its long side (never upscaled), so a 50 MP original
  /// does not take 200 MB of RAM. A change keeps the previous frame until
  /// the new decode is ready (the viewer sharpens on zoom). The decodes are
  /// evicted from the shared [ImageCache] when they are replaced or the
  /// widget goes away, so they never push avatars and thumbnails out.
  final int? maxDecodeSide;

  /// Encryption of an [uri] attachment (an `EncryptedFile` JSON without
  /// `url`, as in `com.beeper.linkpreviews` `beeper:image:encryption`): the
  /// original is downloaded and decrypted locally; no thumbnail is asked for.
  final Map<String, Object?>? encryption;

  /// Called after the frame in which the state changes (never during
  /// build); the widget starts in [MxcImageLoad.loading].
  final ValueChanged<MxcImageLoad>? onLoadStateChanged;

  /// Loads an [uri] without [encryption] instead of the default download
  /// (which goes through the SQLCipher media cache and falls back from a
  /// missing thumbnail to the original). The memory cache, decoding and
  /// Lottie handling stay the same.
  final MxcBytesLoader? loadBytes;

  static void clearCache(String cacheName) =>
      _MxcImageState._imageDataCache.removeWhere((key) => key.$2 == cacheName);

  /// Whether [bytes] may hold more than one frame: a GIF, an animated WebP
  /// (`VP8X` with the animation flag) or an APNG (`acTL` before the image
  /// data). A cheap header sniff; a still GIF counts too (it costs only the
  /// visibility gate).
  static bool isAnimatedImage(Uint8List bytes) {
    bool at(int offset, String tag) {
      if (bytes.length < offset + tag.length) return false;
      for (var i = 0; i < tag.length; i++) {
        if (bytes[offset + i] != tag.codeUnitAt(i)) return false;
      }
      return true;
    }

    if (at(0, 'GIF8')) return true;
    if (at(0, 'RIFF') && at(8, 'WEBP')) {
      return at(12, 'VP8X') && bytes.length > 20 && bytes[20] & 0x02 != 0;
    }
    if (at(0, '\x89PNG')) {
      // Chunks: length (4) + type (4) + data + CRC (4), from offset 8.
      var offset = 8;
      while (offset + 8 <= bytes.length) {
        final length =
            (bytes[offset] << 24) |
            (bytes[offset + 1] << 16) |
            (bytes[offset + 2] << 8) |
            bytes[offset + 3];
        if (at(offset + 4, 'acTL')) return true;
        if (at(offset + 4, 'IDAT') || length < 0) return false;
        offset += 12 + length;
      }
    }
    return false;
  }

  /// Drops parsed Lottie stickers (tests, memory pressure).
  static void clearLottieCache() => _MxcImageState._lottieCache.clear();

  /// Encoded bytes kept by [trimMemory] in the background: the most recently
  /// shown thumbnails and avatars, next to where the user left off.
  static const int backgroundRetainedBytes = 4 * 1024 * 1024;

  /// Releases memory-only copies that are rebuilt without the network.
  ///
  /// Parsed Lottie stickers always go (re-parsed from their bytes). Under
  /// memory pressure every retained encoded image goes as well. With
  /// [background], only entries whose source has a disk cache (the SQLCipher
  /// media cache or a custom loader's own cache) are trimmed, down to
  /// [backgroundRetainedBytes]. Mounted images keep their own bytes and
  /// frames either way.
  static void trimMemory({bool background = false}) {
    _MxcImageState._lottieCache.clear();
    if (!background) {
      _MxcImageState._imageDataCache.clear();
      return;
    }
    _MxcImageState._imageDataCache.trimTo(
      backgroundRetainedBytes,
      evictable: _MxcImageState._diskBacked,
    );
  }

  @visibleForTesting
  static int get debugRetainedBytes =>
      _MxcImageState._imageDataCache.retainedBytes;

  @visibleForTesting
  static int get debugRetainedEntries => _MxcImageState._imageDataCache.length;

  @visibleForTesting
  static int get debugParsedLottie => _MxcImageState._lottieCache.length;

  /// Whether [bytes] could be a Lottie sticker: gzip (TGS) or text starting
  /// with `{`. Images fail this at once, so they never pay for a parse (or
  /// a background isolate and a copy of their bytes) to find out.
  static bool mayBeLottie(Uint8List bytes) {
    if (bytes.length > 2 && bytes[0] == 0x1f && bytes[1] == 0x8b) return true;
    for (final byte in bytes) {
      if (byte == 0x20 || byte == 0x0a || byte == 0x0d || byte == 0x09) {
        continue;
      }
      return byte == 0x7b;
    }
    return false;
  }

  /// Puts the [bytes] of a server thumbnail of [uri] in memory, decoded, as
  /// if an [MxcImage] with these arguments had shown it before: the next one
  /// draws it on its first frame. [side] is the logical width and height.
  /// Completes when the picture is decoded; never throws.
  static Future<void> seedThumbnail(
    Client client,
    Uri uri,
    Uint8List bytes, {
    required String cacheKey,
    required double side,
    required double devicePixelRatio,
    MxcBytesLoader? loadBytes,
  }) {
    final physical = side * devicePixelRatio;
    final bucket = _MxcImageState._thumbnailSide(physical);
    _MxcImageState._imageDataCache.put((
      client,
      '',
      cacheKey,
      uri.toString(),
      bucket,
      bucket,
      true,
      false,
      ThumbnailMethod.scale,
      loadBytes,
      null,
      _MxcImageState._accountOf(client),
    ), bytes);
    final decoded = Completer<void>();
    final pixels = max(1, physical.ceil());
    final stream = _boxed(
      MemoryImage(bytes),
      pixels,
      pixels,
    ).resolve(ImageConfiguration.empty);
    late final ImageStreamListener listener;
    void done() {
      stream.removeListener(listener);
      if (!decoded.isCompleted) decoded.complete();
    }

    listener = ImageStreamListener((image, _) {
      // The image cache keeps its own handle.
      image.dispose();
      done();
    }, onError: (Object _, StackTrace? _) => done());
    stream.addListener(listener);
    return decoded.future;
  }

  /// Decodes [original] at the size of its box, never upscaled.
  static ImageProvider _boxed(MemoryImage original, int? width, int? height) =>
      ResizeImage(
        original,
        width: width,
        height: height,
        policy: ResizeImagePolicy.fit,
      );

  /// Encoded bytes another [MxcImage] already holds in memory for [event]'s
  /// media (a timeline bubble, the media grid), whatever size it asked for;
  /// the largest copy wins. Lets the photo viewer start from the picture the
  /// user just tapped instead of an empty frame.
  static Uint8List? cachedPreviewOf(Event event) {
    if (event.redacted ||
        !RoundMediaPolicy.fromContent(event.content).canPlay ||
        _MxcImageState._isRound(event)) {
      // Round expiry needs an asynchronous SDK check. A synchronous viewer
      // preview cannot establish that the old bytes are still authorized.
      return null;
    }
    final client = event.room.client;
    final account = _MxcImageState._accountOf(client);
    final transactionId = event.transactionId;
    return _MxcImageState._imageDataCache.largestWhere(
      (key) =>
          identical(key.$1, client) &&
          key.$12 == account &&
          (key.$4 == event.eventId ||
              (transactionId != null && key.$3 == transactionId)),
    );
  }

  const MxcImage({
    this.uri,
    this.event,
    this.width,
    this.height,
    this.fit,
    this.placeholder,
    this.usePlaceholderOnError = false,
    this.isThumbnail = true,
    this.animated = false,
    this.animationDuration = ChatLoomThemes.animationDuration,
    this.retryDuration = const Duration(seconds: 2),
    this.retryFailedAfter,
    this.animationCurve = ChatLoomThemes.animationCurve,
    this.thumbnailMethod = ThumbnailMethod.scale,
    this.cacheKey,
    this.client,
    this.borderRadius = BorderRadius
        .zero, // design-lint: allow unclipped by default; callers pass a radius
    this.cacheName,
    this.decodeToCover = false,
    this.opacity = 1,
    this.maxDecodeSide,
    this.encryption,
    this.onLoadStateChanged,
    this.loadBytes,
    super.key,
  });

  @override
  State<MxcImage> createState() => _MxcImageState();
}

typedef _ImageKey = (
  Client,
  String,
  String,
  String?,
  double?,
  double?,
  bool,
  bool,
  ThumbnailMethod,
  MxcBytesLoader?,
  Map<String, Object?>?,
  _Account,
);

typedef _Account = (String?, Uri?, DatabaseApi, int);

typedef _EventFlight = ({
  Future<MatrixFile> future,
  void Function() acquire,
  void Function() release,
});

/// Identity of a source for the parsed-Lottie cache: the same sticker shown
/// in two rows or scrolled back into view parses once.
typedef _LottieKey = (
  Client,
  String,
  bool,
  MxcBytesLoader?,
  Map<String, Object?>?,
  ThumbnailMethod,
  _Account,
);

class _MxcImageState extends State<MxcImage> with WidgetsBindingObserver {
  static final _imageDataCache = BoundedByteCache<_ImageKey>(
    maxBytes: 32 * 1024 * 1024,
    maxEntries: 512,
  );
  static final _lottieCache = LottieCompositionCache<_LottieKey>();
  // A preview and its quoted/grid copy may mount in the same frame. The SDK
  // caches ciphertext but does not share concurrent downloads/decryption.
  // Limit sharing to the exact event instance, preserving its SDK access gate.
  static final _eventLoads =
      Expando<Map<(bool, _Account, bool, int), _EventFlight>>();
  _EventFlight? _eventFlight;

  void _releaseEvent() {
    _eventFlight?.release();
    _eventFlight = null;
  }

  Future<MatrixFile> _attachment(Event event, bool thumbnail) {
    final pending = _eventLoads[event] ??= {};
    final account = _accountOf(event.room.client);
    final deferOriginal = _deferOriginal(event, thumbnail);
    final maxBytes = _imageTransferLimit;
    final key = (thumbnail, account, deferOriginal, maxBytes);
    final flight = pending.putIfAbsent(key, () {
      final client = event.room.client;
      final abort = Completer<void>();
      final done = Completer<MatrixFile>();
      var consumers = 0;
      final mxc = event.attachmentOrThumbnailMxcUrl(getThumbnail: thumbnail);
      final leaveScreen = mxc == null ? null : MediaInflight.enterScreen(mxc);
      late final _EventFlight shared;
      final scanner = client.contentScannerConfig != null;
      final deadline = Timer(_transferDeadline(event, thumbnail), () {
        leaveScreen?.call();
        if (!abort.isCompleted) abort.complete();
        if (!done.isCompleted) {
          done.completeError(TimeoutException('Media download timed out'));
        }
      });
      void settled() {
        deadline.cancel();
        leaveScreen?.call();
        if (pending[key] == shared) pending.remove(key);
      }

      shared = (
        future: done.future,
        acquire: () => consumers++,
        release: () {
          if (--consumers != 0) return;
          deadline.cancel();
          leaveScreen?.call();
          if (!abort.isCompleted) abort.complete();
          if (!done.isCompleted) {
            done.completeError(
              TimeoutException('Media load no longer visible'),
            );
          }
          // Reopening the view or remounting an explicit retry may start a
          // new flight. Mounted automatic retries keep sharing the old one.
          if (pending[key] == shared) pending.remove(key);
        },
      );
      Future<MatrixFile> load() => event.downloadAndDecryptAttachment(
        getThumbnail: thumbnail,
        cacheAttachment: !RoundMediaPolicy.fromContent(
          event.content,
        ).disappearing,
        downloadCallback: scanner
            ? null
            : (uri) {
                if (abort.isCompleted) {
                  throw TimeoutException('Media download timed out');
                }
                if (_accountOf(client) != account) {
                  throw StateError('Media account changed during load');
                }
                if (deferOriginal) throw const MediaDownloadDeferred();
                return client.downloadMediaBytes(
                  uri,
                  abortTrigger: abort.future,
                  cancelled: () => abort.isCompleted,
                  maxBytes: maxBytes,
                );
              },
      );
      // A prefetch of the same bytes finishes first and leaves them in the
      // cache; one that takes too long is stopped, never run beside this.
      final prefetch = MediaInflight.settle(
        mxc,
        cancelled: () => abort.isCompleted,
      );
      final underlying =
          (prefetch == null
                  ? Future<MatrixFile>.sync(load)
                  : prefetch.then((_) {
                      if (abort.isCompleted) {
                        throw TimeoutException('Media load no longer visible');
                      }
                      MediaInflight.takeOver(mxc!);
                      return load();
                    }))
              .then((file) {
                if (_accountOf(event.room.client) != account) {
                  throw StateError('Media account changed during load');
                }
                if (file.bytes.length > _maxImageBytes) {
                  throw const MediaDownloadLimitExceeded(_maxImageBytes);
                }
                return file;
              });
      unawaited(
        underlying.then<void>(
          (file) {
            settled();
            if (!done.isCompleted) done.complete(file);
          },
          onError: (Object error, StackTrace stack) {
            settled();
            if (!done.isCompleted) done.completeError(error, stack);
          },
        ),
      );
      return shared;
    });
    if (_eventFlight != flight) {
      _releaseEvent();
      _eventFlight = flight;
      flight.acquire();
    }
    return flight.future;
  }

  Uint8List? _imageData;
  static const _maxAutomaticOriginalBytes = 2 * 1024 * 1024;
  static const _maxUnmeteredOriginalBytes = 16 * 1024 * 1024;
  static const _maxImageBytes = 64 * 1024 * 1024;
  bool _deferred = false;
  bool _decodeFailureLogged = false;
  bool _allowOriginal = false;
  MediaReadCancellation? _uriCancellation;

  int get _imageTransferLimit => widget.isThumbnail && !_allowOriginal
      ? (UnmeteredNetwork.available.value
            ? _maxUnmeteredOriginalBytes
            : AppSettings.personalDataSaver.value
            ? _maxAutomaticOriginalBytes
            : 8 * 1024 * 1024)
      : _maxImageBytes;

  /// Data saver holds large originals back, except on Wi-Fi or Ethernet:
  /// bridges such as WhatsApp send photos without a thumbnail, so there the
  /// message would stay an empty tile for no benefit.
  static bool get _savingData =>
      AppSettings.personalDataSaver.value && !UnmeteredNetwork.available.value;

  MediaReadCancellation get _uriRead =>
      _uriCancellation ??= MediaReadCancellation();

  // Stable physical buckets prevent one server rendition/cache entry for
  // every fractional layout width while keeping thumbnail requests bounded.
  static double? _thumbnailSide(double? side) {
    if (side == null || !side.isFinite || side <= 0) return null;
    for (final bucket in [96, 192, 320, 480, 640, 800, 1024, 1600]) {
      if (side <= bucket) return bucket.toDouble();
    }
    return 1600;
  }

  bool _automaticOriginal(Event event, bool thumbnail) =>
      widget.isThumbnail &&
      (!thumbnail ||
          event.attachmentOrThumbnailMxcUrl(getThumbnail: true) ==
              event.attachmentMxcUrl) &&
      !_allowOriginal &&
      _savingData &&
      event.messageType == MessageTypes.Image;

  /// 30 s, longer for a large original: a photo of several MB on a slow link
  /// would otherwise be cut off and started over on every retry.
  static Duration _transferDeadline(Event event, bool thumbnail) {
    final size = thumbnail ? null : event.infoMap['size'];
    final extra = size is int && size > 0 ? size ~/ (128 * 1024) : 0;
    return Duration(seconds: 30 + min(extra, 150));
  }

  bool _deferOriginal(Event event, bool thumbnail) {
    if (!_automaticOriginal(event, thumbnail)) return false;
    final size = event.infoMap['size'];
    return size is! int || size <= 0 || size > _maxAutomaticOriginalBytes;
  }

  LottieComposition? _lottie;
  Timer? _retryTimer;
  int _generation = 0, _failures = 0;
  bool _loading = false;

  /// A terminal failure (unavailable, unsupported, undecryptable): a static
  /// fallback replaces the loader, so nothing animates forever.
  bool _failed = false;

  /// Recoverable failure: show a static fallback while retries continue in
  /// the background, instead of leaving the first-load spinner on screen.
  bool _retrying = false;
  static const _quietRetries = 2;

  /// A transfer that ran into its deadline has already kept the user waiting.
  bool _stalled = false;

  /// Bytes came from the memory cache before the first frame: render them
  /// directly, without the placeholder cross-fade.
  bool _fromCache = false;
  MxcImageLoad _reported = MxcImageLoad.loading;

  /// A frame of the current bytes is on screen.
  bool _shown = false;

  /// The decode size changed after a frame was shown ([MxcImage.maxDecodeSide]):
  /// the new decode swaps in place, without the placeholder fade.
  bool _swapped = false;

  /// The capped decode in use (see [MxcImage.maxDecodeSide]).
  ImageProvider? _capped;
  Client? _dependencyClient;
  _Account? _dependencyAccount;
  double? _dependencyDpr;

  /// Bytes last sniffed by [_loops] and the answer, so a rebuild does not
  /// sniff again.
  Uint8List? _sniffed;
  bool _sniffedAnimated = false;

  /// The content animates (Lottie, animated GIF/WebP/PNG): it plays only
  /// while visible ([NotionContentLoopGate]).
  bool _loops(Uint8List? data, LottieComposition? lottie) {
    if (lottie != null) return true;
    if (data == null) return false;
    if (!identical(data, _sniffed)) {
      _sniffed = data;
      _sniffedAnimated = MxcImage.isAnimatedImage(data);
    }
    return _sniffedAnimated;
  }

  /// Tells [MxcImage.onLoadStateChanged] after this frame, once per change.
  void _report(MxcImageLoad state) {
    if (widget.onLoadStateChanged == null || _reported == state) return;
    final generation = _generation;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || generation != _generation || _reported == state) return;
      _reported = state;
      widget.onLoadStateChanged?.call(state);
    });
  }

  /// The app is on screen. `inactive` counts (the notification shade, a
  /// system dialog, another Mac window in front): the picture is still seen,
  /// so its download goes on, like the sync loop (`MobileSyncLifecycle`).
  bool get _active {
    final state = WidgetsBinding.instance.lifecycleState;
    return state == null || mobileSyncRunsIn(state);
  }

  Client _client() =>
      widget.client ?? widget.event?.room.client ?? Matrix.of(context).client;

  bool get _sourceBlocked {
    final event = widget.event;
    return event != null &&
        (event.redacted ||
            !RoundMediaPolicy.fromContent(event.content).canPlay);
  }

  static _Account _accountOf(Client client) {
    final database = client.database;
    return (
      client.userID,
      client.homeserver,
      database,
      database is ProtectedMatrixDatabase ? database.mediaCacheGeneration : 0,
    );
  }

  bool get _accountChanged =>
      _dependencyAccount != null &&
      (widget.uri != null || widget.event != null) &&
      _dependencyAccount != _accountOf(_client());

  /// Whether [a] and [b] show the same attachment. An edited message (a
  /// WhatsApp HD photo replaces the first one by an edit) gets a new [Event]
  /// from `getDisplayEvent` on every row build; treating each copy as another
  /// picture aborted its download and started over, so it never appeared in
  /// a busy chat.
  static bool _sameMedia(Event? a, Event? b) {
    if (identical(a, b)) return true;
    if (a == null || b == null) return false;
    return a.eventId == b.eventId &&
        identical(a.room, b.room) &&
        a.redacted == b.redacted &&
        a.status.isSent == b.status.isSent &&
        a.messageType == b.messageType &&
        a.attachmentMxcUrl == b.attachmentMxcUrl &&
        a.thumbnailMxcUrl == b.thumbnailMxcUrl &&
        RoundMediaPolicy.fromContent(a.content).canPlay ==
            RoundMediaPolicy.fromContent(b.content).canPlay;
  }

  static bool _isRound(Event event) =>
      RoundVideoDescriptor.fromContent(event.content) != null;

  /// Reloading [key] reads a disk cache rather than the network.
  static bool _diskBacked(_ImageKey key) {
    if (key.$10 != null) return true;
    try {
      return key.$12.$3.supportsFileStoring;
    } catch (_) {
      return false;
    }
  }

  _LottieKey? _lottieKey(Client client) {
    final source = widget.uri?.toString() ?? widget.event?.eventId;
    return source == null
        ? null
        : (
            client,
            source,
            widget.isThumbnail,
            widget.loadBytes,
            widget.encryption,
            widget.thumbnailMethod,
            _accountOf(client),
          );
  }

  void _accept(
    Uint8List data,
    _ImageKey? key,
    int generation, {
    LottieComposition? lottie,
  }) {
    if (!mounted || generation != _generation) return;
    if (_sourceBlocked || _accountChanged) {
      _fail(generation);
      return;
    }
    // A full-resolution original must not evict the entire scrolling cache.
    // Its mounted widget owns the bytes until it is closed.
    if (key != null && data.length <= 8 * 1024 * 1024) {
      _imageDataCache.put(key, data);
    }
    setState(() {
      _imageData = data;
      _lottie = lottie;
      _failures = 0;
      _failed = false;
      _retrying = false;
    });
  }

  void _fail(int generation) {
    if (!mounted || generation != _generation) return;
    _report(MxcImageLoad.failed);
    setState(() => _failed = true);
    final after = widget.retryFailedAfter;
    if (after == null || !_active) return;
    // Bridged media (Instagram avatars through direct media) can 404 for a
    // while; keep the fallback but ask again later, backing off.
    final delay = after * (1 << min(_failures++, 4));
    _retryTimer?.cancel();
    _retryTimer = Timer(delay, () {
      if (!mounted || generation != _generation) return;
      _failed = false;
      unawaited(_tryLoad());
    });
  }

  /// Accepts [data] as a Lottie sticker (TGS or Lottie JSON), parsing it once
  /// per source; false when it is not one.
  Future<bool> _acceptLottie(
    Uint8List data,
    _ImageKey? key,
    int generation,
    Client client,
  ) async {
    if (!mounted || generation != _generation) return true;
    if (_sourceBlocked || _accountChanged) {
      _fail(generation);
      return true;
    }
    final lottieKey = _lottieKey(client);
    final composition =
        (lottieKey == null ? null : _lottieCache.get(lottieKey)) ??
        (MxcImage.mayBeLottie(data)
            ? await LottieStickerData.decode(data)
            : null);
    if (composition == null) return false;
    if (!mounted || generation != _generation) return true;
    if (_sourceBlocked || _accountChanged) {
      _fail(generation);
      return true;
    }
    if (lottieKey != null) _lottieCache.put(lottieKey, composition);
    _accept(data, key, generation, lottie: composition);
    return true;
  }

  Future<Uint8List> _decrypt(
    Client client,
    Uint8List data,
    Map<String, Object?> file,
  ) async {
    final key = file.tryGetMap<String, Object?>('key');
    if (key?.tryGetList<String>('key_ops')?.contains('decrypt') != true) {
      throw StateError('Attachment key cannot decrypt');
    }
    final decrypted = await client.nativeImplementations.decryptFile(
      EncryptedFile(
        data: data,
        iv: file.tryGet<String>('iv')!,
        k: key!.tryGet<String>('k')!,
        sha256: file
            .tryGetMap<String, Object?>('hashes')!
            .tryGet<String>('sha256')!,
      ),
    );
    if (decrypted == null) throw StateError('Unable to decrypt attachment');
    return decrypted;
  }

  _ImageKey? _cacheKey(Client client) {
    final cacheKey = widget.cacheKey;
    if (cacheKey == null) return null;
    final dpr = MediaQuery.devicePixelRatioOf(context);
    // Only a server-generated URI thumbnail varies with the display size.
    // Event thumbnails are pre-generated files; originals and encrypted URI
    // attachments also return the same bytes at every decode size.
    final sized = _usesSizedThumbnail;
    return (
      client,
      widget.cacheName ?? '',
      cacheKey,
      widget.uri?.toString() ?? widget.event?.eventId,
      sized
          ? _thumbnailSide(widget.width == null ? null : widget.width! * dpr)
          : null,
      sized
          ? _thumbnailSide(widget.height == null ? null : widget.height! * dpr)
          : null,
      widget.isThumbnail,
      widget.animated,
      widget.thumbnailMethod,
      widget.loadBytes,
      widget.encryption,
      _accountOf(client),
    );
  }

  bool get _usesSizedThumbnail =>
      widget.uri != null && widget.encryption == null && widget.isThumbnail;

  Future<void> _load(int generation) async {
    final client = _client();
    final uri = widget.uri;
    final event = widget.event;
    if (_sourceBlocked) {
      _fail(generation);
      return;
    }
    if (event != null && _isRound(event)) {
      // Round expiry is asynchronous; even a memory hit must pass the same
      // SDK gate as a fresh download. Ordinary pictures remain synchronous.
      await client.authorizeAttachmentAccess?.call(event, widget.isThumbnail);
      if (!mounted || generation != _generation) return;
      if (_accountChanged) {
        _fail(generation);
        return;
      }
    }
    final key = _cacheKey(client);
    final cached = key == null ? null : _imageDataCache.get(key);
    if (cached != null) {
      if (await _acceptLottie(cached, null, generation, client)) return;
      _accept(cached, null, generation);
      return;
    }

    final encryption = widget.encryption;
    if (uri != null && encryption != null) {
      // Encrypted media has no server-side thumbnail: the original only.
      final data = await _decrypt(
        client,
        await client.downloadMxcCached(
          uri,
          allowNetwork: !widget.isThumbnail || _allowOriginal || !_savingData,
          maxBytes: _imageTransferLimit,
          cancellation: _uriRead,
        ),
        encryption,
      );
      if (!mounted || generation != _generation) return;
      _accept(data, key, generation);
      return;
    }

    if (uri != null) {
      final devicePixelRatio = MediaQuery.devicePixelRatioOf(context);
      final width = widget.width;
      final realWidth = width == null
          ? null
          : _thumbnailSide(width * devicePixelRatio);
      final height = widget.height;
      final realHeight = height == null
          ? null
          : _thumbnailSide(height * devicePixelRatio);

      Uint8List remoteData;
      final loadBytes = widget.loadBytes;
      if (loadBytes != null) {
        remoteData = await loadBytes(
          client,
          uri,
          width: realWidth,
          height: realHeight,
          isThumbnail: widget.isThumbnail,
          animated: widget.animated,
          thumbnailMethod: widget.thumbnailMethod,
        );
        if (!mounted || generation != _generation) return;
        if (await _acceptLottie(remoteData, key, generation, client)) return;
        _accept(remoteData, key, generation);
        return;
      }
      try {
        remoteData = await client.downloadMxcCached(
          uri,
          width: realWidth,
          height: realHeight,
          thumbnailMethod: widget.thumbnailMethod,
          isThumbnail: widget.isThumbnail,
          animated: widget.animated,
          maxBytes: _imageTransferLimit,
          cancellation: _uriRead,
        );
      } on MatrixException catch (e) {
        if (!widget.isThumbnail) rethrow;
        // A throttled/overloaded server needs backoff; requesting the larger
        // original immediately doubles the load and defeats that backoff.
        if (_retriable(e) || e.response?.statusCode == 429) rethrow;
        // Some bridge and remote media has no thumbnail (404/unrecognized);
        // the original still loads.
        Logs().d('Thumbnail unavailable, loading original', e);
        remoteData = await client.downloadMxcCached(
          uri,
          allowNetwork: _allowOriginal || !_savingData,
          maxBytes: _imageTransferLimit,
          cancellation: _uriRead,
        );
      }
      if (await _acceptLottie(remoteData, key, generation, client)) return;
      _accept(remoteData, key, generation);
      return;
    }

    if (event != null) {
      // A Lottie sticker animates from its original; its thumbnail (if the
      // bridge made one) is a still.
      final lottieMime = LottieStickerData.isLottieMime(
        event.attachmentMimetype,
      );
      final useThumbnail =
          widget.isThumbnail && event.hasThumbnail && !lottieMime;
      // Scanner downloads cannot use our transport callback. Defer an
      // oversized original before invoking that path; its SDK access gate
      // still runs when the user explicitly requests it.
      if (client.contentScannerConfig != null &&
          _deferOriginal(event, useThumbnail)) {
        throw const MediaDownloadDeferred();
      }
      if (!useThumbnail &&
          !lottieMime &&
          !{
            MessageTypes.Image,
            MessageTypes.Sticker,
          }.contains(event.messageType)) {
        Logs().d('Event of type ${event.messageType} has no thumbnail');
        _fail(generation);
        return;
      }
      final data = await _attachment(event, useThumbnail);
      if (!mounted || generation != _generation) return;
      if (data.detectFileType is MatrixImageFile && !lottieMime) {
        _accept(data.bytes, key, generation);
        return;
      }
      if (await _acceptLottie(data.bytes, key, generation, client)) return;
      // An image whose mimetype was wrong still renders as an image.
      if (data.detectFileType is MatrixImageFile) {
        _accept(data.bytes, key, generation);
        return;
      }
      Logs().d('Unsupported media for an image: ${event.attachmentMimetype}');
      _logFailure(generation, const FormatException());
      _fail(generation);
    }
  }

  /// Rate limits and server errors are worth another try; anything else a
  /// server says about media (not found, forbidden, too large) is final.
  static bool _retriable(MatrixException e) {
    final status = e.response?.statusCode ?? 0;
    return e.error == MatrixError.M_LIMIT_EXCEEDED ||
        status == 429 ||
        status >= 500;
  }

  Future<void> _tryLoad() async {
    if (!mounted ||
        !_active ||
        _loading ||
        _deferred ||
        _failed ||
        _imageData != null ||
        (widget.uri == null && widget.event == null)) {
      return;
    }
    final generation = _generation;
    _loading = true;
    try {
      await _load(generation);
      // No thumbnail, or the attachment is not an image.
      if (generation == _generation && _imageData == null) {
        _report(MxcImageLoad.failed);
      }
    } on MediaDownloadDeferred catch (_) {
      if (mounted && generation == _generation) {
        _logFailure(generation, const MediaDownloadDeferred());
        setState(() => _deferred = true);
      }
    } on MediaDownloadLimitExceeded catch (e) {
      _logFailure(generation, e);
      if (mounted &&
          generation == _generation &&
          widget.isThumbnail &&
          !_allowOriginal) {
        setState(() => _deferred = true);
      } else {
        _fail(generation);
      }
    } on IOException catch (e) {
      _logRetry(generation, e);
      _scheduleRetry(generation);
    } on http.ClientException catch (e) {
      _logRetry(generation, e);
      _scheduleRetry(generation);
    } on TimeoutException catch (e) {
      _logRetry(generation, e);
      _stalled = true;
      _scheduleRetry(generation);
    } on MatrixException catch (e) {
      Logs().d('Unable to load image', e);
      if (_retriable(e)) {
        _logRetry(generation, e);
        _scheduleRetry(generation);
      } else {
        _logFailure(generation, e);
        _fail(generation);
      }
    } catch (e) {
      // Authorization, unavailable keys or malformed attachments stay closed.
      // A static fallback replaces the loader instead of an unhandled
      // asynchronous exception or retrying protected media.
      Logs().d('Unable to load image', e);
      _logFailure(generation, e);
      _fail(generation);
    } finally {
      if (generation == _generation) _loading = false;
    }
  }

  void _logFailure(int generation, Object error) {
    final event = widget.event;
    if (event != null && mounted && generation == _generation) {
      logMediaFailure(event, error);
    }
  }

  /// Only the first of a series of automatic retries is worth a record.
  void _logRetry(int generation, Object error) {
    if (_failures == 0) _logFailure(generation, error);
  }

  void _scheduleRetry(int generation) {
    if (!mounted || generation != _generation) return;
    _report(MxcImageLoad.failed);
    setState(() => _retrying = true);
    if (!_active) return;
    final multiplier = 1 << min(_failures++, 5);
    final delay = Duration(
      microseconds: min(
        widget.retryDuration.inMicroseconds * multiplier,
        const Duration(minutes: 1).inMicroseconds,
      ).clamp(1000, const Duration(minutes: 1).inMicroseconds),
    );
    _retryTimer?.cancel();
    _retryTimer = Timer(delay, _tryLoad);
  }

  /// A photo held back on mobile data loads once Wi-Fi is there, and one
  /// waiting out its retry delay (up to a minute) is asked for at once.
  void _onNetworkChanged() {
    if (!mounted || !UnmeteredNetwork.available.value) return;
    if (_deferred) {
      setState(_resetImage);
    } else if (_retrying && (_retryTimer?.isActive ?? false)) {
      _retryTimer?.cancel();
      _failures = 0;
      unawaited(_tryLoad());
    }
  }

  void _resetImage() {
    _uriCancellation?.cancel();
    _uriCancellation = null;
    final capped = _capped;
    _capped = null;
    if (capped != null) {
      unawaited(capped.evict().catchError((Object _) => false));
    }
    _generation++;
    _releaseEvent();
    _retryTimer?.cancel();
    _loading = false;
    _failures = 0;
    _failed = false;
    _stalled = false;
    _retrying = false;
    _deferred = false;
    _decodeFailureLogged = false;
    _allowOriginal = false;
    _imageData = null;
    _lottie = null;
    _fromCache = false;
    _shown = false;
    _swapped = false;
    _reported = MxcImageLoad.loading;
    _dependencyAccount = widget.uri == null && widget.event == null
        ? null
        : _accountOf(_client());
    if (_sourceBlocked) {
      _failed = true;
      _report(MxcImageLoad.failed);
      return;
    }
    if (widget.uri != null || widget.event != null) {
      final client = _client();
      final key = _cacheKey(client);
      final cached = key == null ? null : _imageDataCache.get(key);
      final lottieKey = _lottieKey(client);
      final lottie = lottieKey == null ? null : _lottieCache.get(lottieKey);
      // Synchronous memory hit: no post-frame load, no fade-in on rebuilds
      // and list reorders. A Lottie sticker needs its parsed composition
      // too; without it the bytes are parsed once by the load below (a
      // header sniff here: never a synchronous gunzip during build).
      if (cached != null &&
          !(widget.event != null && _isRound(widget.event!)) &&
          (lottie != null || !MxcImage.mayBeLottie(cached))) {
        _imageData = cached;
        _lottie = lottie;
        _fromCache = true;
        return;
      }
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => _tryLoad());
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    UnmeteredNetwork.available.addListener(_onNetworkChanged);
    // didChangeDependencies (always called next) resolves the cache or
    // schedules the load.
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (widget.uri == null && widget.event == null) return;
    final owner =
        widget.client ?? widget.event?.room.client ?? Matrix.of(context).client;
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final reload =
        _dependencyClient != owner ||
        _dependencyAccount != _accountOf(owner) ||
        (_dependencyDpr != dpr && _usesSizedThumbnail);
    if (reload) {
      _dependencyClient = owner;
      _dependencyDpr = dpr;
      _resetImage();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (mobileSyncRunsIn(state)) {
      // Losing focus keeps a planned retry; coming back from the background
      // (first to `inactive`, where a Mac window may stay) has none left.
      final focusLost =
          state == AppLifecycleState.inactive &&
          (_loading || (_retryTimer?.isActive ?? false));
      if (focusLost) return;
      _retryTimer?.cancel();
      _failures = 0;
      if (widget.retryFailedAfter != null) _failed = false;
      unawaited(_tryLoad());
    } else {
      _retryTimer?.cancel();
      // Abort invisible work, retaining already decoded content for resume.
      _generation++;
      _releaseEvent();
      _uriCancellation?.cancel();
      _uriCancellation = null;
      _loading = false;
    }
  }

  @override
  void didHaveMemoryPressure() => MxcImage.trimMemory();

  @override
  void didUpdateWidget(MxcImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.uri != widget.uri ||
        _accountChanged ||
        !_sameMedia(oldWidget.event, widget.event) ||
        oldWidget.client != widget.client ||
        oldWidget.cacheKey != widget.cacheKey ||
        oldWidget.cacheName != widget.cacheName ||
        (_usesSizedThumbnail &&
            (oldWidget.width != widget.width ||
                oldWidget.height != widget.height)) ||
        oldWidget.isThumbnail != widget.isThumbnail ||
        oldWidget.animated != widget.animated ||
        oldWidget.thumbnailMethod != widget.thumbnailMethod ||
        oldWidget.loadBytes != widget.loadBytes ||
        oldWidget.encryption != widget.encryption) {
      _resetImage();
    }
  }

  /// Remembers the capped provider in use; a replaced one leaves the cache.
  ImageProvider _track(ImageProvider provider) {
    final previous = _capped;
    if (previous != null && previous != provider) {
      if (_shown) _swapped = true;
      unawaited(previous.evict().catchError((Object _) => false));
    }
    return _capped = provider;
  }

  @override
  void dispose() {
    _uriCancellation?.cancel();
    final capped = _capped;
    if (capped != null) {
      unawaited(capped.evict().catchError((Object _) => false));
    }
    _generation++;
    _releaseEvent();
    _retryTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    UnmeteredNetwork.available.removeListener(_onNetworkChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Protective metadata can change on the same Event instance. Never show
    // its old decoded frame while the enclosing timeline rebuilds.
    final blocked = _sourceBlocked || _accountChanged;
    final data = blocked ? null : _imageData;
    final hasData = data != null && data.isNotEmpty;
    final lottie = _lottie;
    // Every image with a known box decodes at that box in physical pixels
    // (never upscaled): originals too, such as custom emoji in reactions,
    // the composer and HTML, which used to decode a 512 px sticker for a
    // 20 dp glyph. Viewers without a box use [MxcImage.maxDecodeSide].
    // Animated images play at their encoded size: the engine ignores a
    // target size for multi-frame codecs.
    int? decodeSize(double? logical) {
      if (logical == null || !logical.isFinite || logical <= 0) {
        return null;
      }
      return max(1, (logical * MediaQuery.devicePixelRatioOf(context)).ceil());
    }

    ImageProvider imageProvider(Uint8List bytes) {
      final original = MemoryImage(bytes);
      if (widget.decodeToCover && !widget.isThumbnail) {
        final dpr = MediaQuery.devicePixelRatioOf(context);
        final width = widget.width, height = widget.height;
        if (width != null &&
            height != null &&
            width.isFinite &&
            height.isFinite &&
            width > 0 &&
            height > 0) {
          return _track(
            CoverResizeImage(
              original,
              width: max(1, (width * dpr).ceil()),
              height: max(1, (height * dpr).ceil()),
            ),
          );
        }
      }
      final side = widget.maxDecodeSide;
      if (side != null && side > 0 && !widget.isThumbnail) {
        return _track(
          ResizeImage(
            original,
            width: side,
            height: side,
            policy: ResizeImagePolicy.fit,
          ),
        );
      }
      final width = decodeSize(widget.width);
      final height = decodeSize(widget.height);
      if (width == null && height == null) return original;
      return MxcImage._boxed(original, width, height);
    }

    Widget errorFallback(
      BuildContext context,
      Object error,
      StackTrace? stackTrace,
    ) {
      Logs().d('Unable to render mxc image', error, stackTrace);
      if (hasData && !_decodeFailureLogged) {
        _decodeFailureLogged = true;
        _logFailure(_generation, error);
      }
      _report(MxcImageLoad.failed);
      if (widget.usePlaceholderOnError && widget.placeholder != null) {
        return widget.placeholder!(context);
      }
      return SizedBox(
        width: widget.width,
        height: widget.height,
        child: Material(
          color: Theme.of(context).colorScheme.surfaceContainer,
          child: Icon(
            Icons.broken_image_outlined,
            size: min(widget.height ?? 64, 64),
            color: Theme.of(context).colorScheme.onSurface,
          ),
        ),
      );
    }

    final placeholder = _MxcImagePlaceholder(
      width: widget.width,
      height: widget.height,
      placeholder: widget.placeholder,
    );
    if (_deferred && !hasData && !blocked) {
      return SizedBox(
        width: widget.width,
        height: widget.height,
        child: Stack(
          alignment: Alignment.center,
          children: [
            placeholder,
            LayoutBuilder(
              builder: (context, constraints) {
                // Quote thumbnails are only 34 dp; their enclosing quote
                // already opens the original. Do not squeeze a new control
                // into a slot smaller than a touch target.
                if (constraints.maxWidth < NotionTokens.touchTarget ||
                    constraints.maxHeight < NotionTokens.touchTarget) {
                  return Semantics(
                    label: 'Image not downloaded. Open the message to view.',
                    child: const Icon(
                      Icons.download_outlined,
                      size: NotionSize.iconSm,
                    ),
                  );
                }
                void load() {
                  setState(() {
                    _resetImage();
                    _allowOriginal = true;
                  });
                }

                final textScale = MediaQuery.textScalerOf(context).scale(1);
                if (constraints.maxWidth <
                    NotionTokens.touchTarget * 4 * textScale) {
                  return NotionIconButton(
                    icon: Icons.download_outlined,
                    label: 'Load image',
                    onPressed: load,
                  );
                }
                return NotionButton(
                  label: 'Load image',
                  icon: Icons.download_outlined,
                  onPressed: load,
                );
              },
            ),
          ],
        ),
      );
    }
    // The first retries still count as loading: a brief server or network
    // hiccup must not look like a broken photo.
    final broken =
        _failed ||
        blocked ||
        (_retrying && (_stalled || _failures > _quietRetries));
    if (broken && !hasData) {
      // Static: the caller's placeholder (with a broken-image mark unless it
      // asked for the placeholder alone) or the broken-image tile.
      final custom = widget.placeholder;
      if (custom == null) {
        return errorFallback(context, 'unavailable', null);
      }
      if (widget.usePlaceholderOnError) return custom(context);
      return Stack(
        alignment: Alignment.center,
        children: [custom(context), const _MxcImageFailureMark()],
      );
    }
    // A network or disk load fades the first decoded frame in over the
    // placeholder (initials, spinner) instead of popping; memory hits and
    // synchronous decodes show at once, so scrolling never flickers.
    Widget fadeInFrame(
      BuildContext context,
      Widget child,
      int? frame,
      bool wasSynchronouslyLoaded,
    ) {
      if (frame != null) {
        _report(MxcImageLoad.ready);
        _shown = true;
      }
      if (wasSynchronouslyLoaded || _fromCache || _swapped) return child;
      final duration = NotionMotion.reduced(context)
          ? Duration.zero
          : widget.animationDuration;
      final decoded = frame != null;
      return Stack(
        alignment: Alignment.center,
        children: [
          Positioned.fill(
            child: AnimatedOpacity(
              opacity: decoded ? 0 : 1,
              duration: duration,
              curve: NotionMotion.exitFast,
              child: placeholder,
            ),
          ),
          AnimatedOpacity(
            opacity: decoded ? 1 : 0,
            duration: duration,
            curve: widget.animationCurve,
            child: child,
          ),
        ],
      );
    }

    final loops = hasData && _loops(data, lottie);
    // A gated loop shows its first frame at once: a fade-in would be stuck
    // under the gate's muted tickers.
    Widget firstFrame(
      BuildContext context,
      Widget child,
      int? frame,
      bool wasSynchronouslyLoaded,
    ) {
      if (frame != null) _report(MxcImageLoad.ready);
      return child;
    }

    var imageChild = data == null
        ? _MxcImagePlaceholder(
            width: widget.width,
            height: widget.height,
            placeholder: widget.placeholder,
          )
        : (lottie != null
              ? Lottie(
                  composition: lottie,
                  width: widget.width,
                  height: widget.height,
                  fit: widget.fit,
                  // Reduced motion shows the first frame, like a still.
                  animate: !NotionMotion.reduced(context),
                )
              : Image(
                  // Gapless playback sharpens the same source, never carries
                  // a previous conversation's photo into a different source.
                  key: ValueKey(_generation),
                  image: imageProvider(data),
                  width: widget.width,
                  height: widget.height,
                  fit: widget.fit,
                  opacity: widget.opacity < 1
                      ? AlwaysStoppedAnimation(widget.opacity.clamp(0.0, 1.0))
                      : null,
                  filterQuality: widget.isThumbnail
                      ? FilterQuality.low
                      : FilterQuality.medium,
                  // A new decode size keeps the old frame until it is ready.
                  gaplessPlayback: widget.maxDecodeSide != null,
                  frameBuilder: loops ? firstFrame : fadeInFrame,
                  errorBuilder: errorFallback,
                ));
    if (loops) {
      // Animated stickers and GIF images loop only while on screen
      // (DESIGN.md motion rule 4); timeline and grid media also follow the
      // "autoplay" setting, the viewer (originals) always plays.
      imageChild = NotionContentLoopGate(
        enabled: !widget.isThumbnail || AppSettings.autoplayImages.value,
        child: imageChild,
      );
    }

    final clipped =
        widget.borderRadius ==
            BorderRadius
                .zero // design-lint: allow sentinel
        ? imageChild
        : ClipRRect(borderRadius: widget.borderRadius, child: imageChild);
    if (_fromCache && hasData) return clipped;
    if (!hasData) return placeholder;
    // Images fade their first frame in (above); a Lottie sticker fades in
    // once when it arrives.
    if (lottie == null) return clipped;
    _report(MxcImageLoad.ready);
    return NotionEntrance(
      rise: 0,
      afterRoute: false,
      duration: widget.animationDuration,
      child: clipped,
    );
  }
}

class _MxcImagePlaceholder extends StatelessWidget {
  final double? width;
  final double? height;
  final Widget Function(BuildContext context)? placeholder;

  const _MxcImagePlaceholder({
    required this.width,
    required this.height,
    required this.placeholder,
  });

  @override
  Widget build(BuildContext context) {
    return placeholder?.call(context) ??
        Container(
          width: width,
          height: height,
          alignment: Alignment.center,
          child: const NotionDelayedSpinner(),
        );
  }
}

/// A small static mark over a placeholder whose media could not be loaded.
class _MxcImageFailureMark extends StatelessWidget {
  const _MxcImageFailureMark();

  @override
  Widget build(BuildContext context) => const DecoratedBox(
    decoration: ShapeDecoration(
      color: NotionMediaColors.scrim,
      shape: CircleBorder(),
    ),
    child: Padding(
      padding: EdgeInsets.all(NotionSpace.xs),
      child: Icon(
        Icons.broken_image_outlined,
        color: NotionMediaColors.onScrim,
        size: NotionSize.icon,
        semanticLabel: 'Media unavailable',
      ),
    ),
  );
}
