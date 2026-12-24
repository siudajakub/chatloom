// SPDX-License-Identifier: AGPL-3.0-or-later

/// Automatic prefetch of voice notes, round videos, round thumbnails and the
/// separate thumbnails of photos and videos about to scroll into view.
///
/// The prefetcher downloads **ciphertext only** into the encrypted media cache
/// (the same bytes and key the Matrix SDK stores in
/// `downloadAndDecryptAttachment(cacheAttachment: true)`), so a later tap on
/// play is a cache hit. It never decrypts, never writes plaintext files and
/// never sends read/played receipts.
///
/// ## Attaching from a timeline list (owner: ChatEventList / merged page)
///
/// ```dart
/// RoomPrefetchScope? _prefetch;
/// List<Event> _prefetchEvents = const [];
///
/// // Once the timeline exists (idempotent; one scope per open list):
/// _prefetch ??= MediaPrefetcher.of(room.client).attach(
///   roomIds: {room.id},                 // merged page: all member room ids
///   events: () => _prefetchEvents,      // newest first, same list as rows
/// );
///
/// // In build, after computing the visible events:
/// _prefetchEvents = events;
///
/// // In the itemBuilder, for an event row, with its index into events():
/// _prefetch?.noteBuilt(eventIndex);     // O(1): two ints + idle timer
///
/// // In dispose:
/// _prefetch?.dispose();                 // aborts this scope's downloads
/// ```
///
/// Policy: at open the newest [MediaPrefetcher.initialCount] qualifying events;
/// while scrolling, after [MediaPrefetcher.idleDelay] without builds, the
/// built range ± [MediaPrefetcher.windowMargin] (nearest the centre first);
/// new arrivals in attached rooms first. At most [MediaPrefetcher.maxConcurrent]
/// downloads, deduplicated by `mxc://`, each capped at
/// [MediaPrefetcher.maxItemBytes] (under the cache `maxFileSize`), and at most
/// [MediaPrefetcher.scopeBudgetBytes] of network per open chat on Wi-Fi or
/// Ethernet. Explicitly enabled cellular/unknown transport uses one worker,
/// smaller files and a separate 2 MiB ceiling. Limited or
/// protected media, unknown-size bodies, unsent/redacted events and rounds whose
/// verified media state is not loaded or expired are never fetched. Work stops
/// when the scope is disposed, the app is not resumed, the privacy lock engages
/// (`PersonalPrivacy.surfaceGeneration` changes), the account logs out, the
/// setting `personalAutoDownloadVoiceRounds` is off, or (with
/// `personalAutoDownloadWifiOnly`) the device is not on Wi-Fi/Ethernet.
/// Scanner-managed media is left to explicit playback: the SDK scanner path
/// cannot bound or abort encrypted transfers and does not report progress.
///
/// Photos and videos: only their own thumbnail, never the original, for the
/// newest [MediaPrefetcher.initialCount] of them and the
/// [MediaPrefetcher.pictureMargin] rows around the built range (built rows
/// load themselves). They come after every voice note and round, run one at a
/// time so a worker stays free for those, and stop at half of the chat's
/// budget. Data saver keeps them off mobile data, and view-once media is
/// never fetched ahead. A picture on screen and the prefetch never download
/// the same bytes side by side (`MediaInflight`).
library;

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:chatloom/config/setting_keys.dart';
import 'package:chatloom/personal/disappearing_state.dart';
import 'package:chatloom/personal/privacy.dart';
import 'package:chatloom/personal/round_video/telegram_round_service.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/widgets.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';
import 'package:personal_core/personal_core.dart';

import 'media_inflight.dart';
import 'protected_matrix_database.dart';

/// Thrown inside a download to stop it (cancellation, cap, idle timeout).
class MediaPrefetchAborted implements Exception {
  final String reason;
  const MediaPrefetchAborted(this.reason);
  @override
  String toString() => 'MediaPrefetchAborted($reason)';
}

/// Cooperative cancellation for one download. [onAbort] doubles as the
/// `http.AbortableRequest.abortTrigger`.
class MediaPrefetchCancellation {
  final bool Function() _stillWanted;
  final _abort = Completer<void>();
  int _received = 0;
  MediaPrefetchCancellation(this._stillWanted);

  bool get valid => !_abort.isCompleted && _stillWanted();
  Future<void> get onAbort => _abort.future;
  int get receivedBytes => _received;

  /// Body bytes received, including bytes discarded after an error or cap.
  void received(int count) => _received += math.max(0, count);

  /// Complete responses and cumulative progress must not double-count chunks.
  void receivedTotal(int count) => _received = math.max(_received, count);
  void cancel() {
    if (!_abort.isCompleted) _abort.complete();
  }
}

/// Connectivity describes the transport, not whether Wi-Fi is metered.
enum MediaPrefetchNetwork { blocked, wifiOrEthernet, cellularOrUnknown }

@visibleForTesting
MediaPrefetchNetwork mediaPrefetchNetwork(
  Iterable<ConnectivityResult> networks, {
  required bool wifiOnly,
}) {
  final available = networks.where((n) => n != ConnectivityResult.none).toSet();
  if (available.isEmpty) return MediaPrefetchNetwork.blocked;
  final local =
      available.contains(ConnectivityResult.wifi) ||
      available.contains(ConnectivityResult.ethernet);
  // A simultaneous cellular transport may carry traffic after a handover.
  if (local && !available.contains(ConnectivityResult.mobile)) {
    return MediaPrefetchNetwork.wifiOrEthernet;
  }
  return wifiOnly
      ? MediaPrefetchNetwork.blocked
      : MediaPrefetchNetwork.cellularOrUnknown;
}

/// Side effects of the prefetcher, injectable for tests.
abstract class MediaPrefetchPorts {
  /// `AppSettings.personalAutoDownloadVoiceRounds`.
  bool get enabled;

  /// Wi-Fi-only policy; true when downloads may use the current network.
  Future<bool> networkAllowed();
  Future<MediaPrefetchNetwork> networkPolicy();

  /// App resumed, privacy surface unlocked/foreground, account logged in.
  bool get surfaceActive;

  /// Changes whenever the privacy surface locks/unlocks or backgrounds.
  int get surfaceGeneration;

  /// Largest ciphertext the SDK cache stores (exclusive); 0 = no file cache.
  int get maxCacheableBytes;

  /// Whether thumbnails of photos and videos may be fetched ahead on
  /// [network].
  bool picturesAllowed(MediaPrefetchNetwork network);

  bool isRoundStateKnown(Event event);
  bool isRoundExpired(Event event);
  Future<void> preloadRoundStates(Room room, Iterable<String> eventIds);

  /// Same gate the SDK runs before every attachment access; throws to deny.
  Future<void> authorize(Event event, bool thumbnail);
  Future<bool> isCached(Uri mxc);
  Future<void> store(Uri mxc, Uint8List ciphertext);

  /// Returns ciphertext to store, or null when nothing should be stored
  /// (for example, automatic transfers are unavailable with a scanner).
  Future<Uint8List?> download(
    Event event,
    Uri mxc, {
    required bool thumbnail,
    required int maxBytes,
    required MediaPrefetchCancellation cancellation,
  });
}

class _Job {
  final Uri mxc;
  final Event event;
  final bool thumbnail;
  final int size;
  int priority;
  int sequence;
  final RoomPrefetchScope charged;
  final owners = <RoomPrefetchScope>{};
  MediaPrefetchCancellation? cancellation;
  bool cancelled = false;
  _Job(
    this.mxc,
    this.event,
    this.thumbnail,
    this.size,
    this.priority,
    this.sequence,
    this.charged,
  ) {
    owners.add(charged);
  }

  /// The thumbnail of an ordinary photo or video.
  bool get picture => priority >= MediaPrefetcher._picture;

  /// Still wanted after the list scrolled somewhere else: a new arrival, or
  /// the newest photos (one tap on "jump to latest" away).
  bool get anywhere =>
      priority == MediaPrefetcher._arrival ||
      priority == MediaPrefetcher._picture + MediaPrefetcher._arrival ||
      priority == MediaPrefetcher._picture + MediaPrefetcher._initial;

  void cancel() {
    cancelled = true;
    cancellation?.cancel();
  }
}

class _Candidate {
  final Event event;
  final bool round;
  final Uri? mxc;
  final int? size;
  final Uri? thumbnail;
  final int? thumbnailSize;
  const _Candidate(
    this.event,
    this.round,
    this.mxc,
    this.size,
    this.thumbnail,
    this.thumbnailSize,
  );
}

/// Per-client prefetch queue. Use [MediaPrefetcher.of] and [attach].
class MediaPrefetcher with WidgetsBindingObserver {
  static const maxConcurrent = 2;
  static const maxItemBytes = 8 * 1024 * 1024;
  static const maxThumbnailBytes = 2 * 1024 * 1024;
  static const scopeBudgetBytes = 16 * 1024 * 1024;
  static const initialCount = 6;
  static const initialScanLimit = 200;
  static const windowMargin = 3;
  static const cellularBudgetBytes = 2 * 1024 * 1024;
  static const cellularMaxItemBytes = 512 * 1024;
  static const cellularMaxThumbnailBytes = 128 * 1024;
  static const cellularInitialCount = 3;
  static const cellularWindowMargin = 1;
  static const retryDelay = Duration(minutes: 2);

  /// Rows on each side of the built range whose photo and video thumbnails
  /// are fetched, and the newest rows searched for them at open.
  static const pictureMargin = 10;
  static const cellularPictureMargin = 3;
  static const initialPictureRows = 30;

  /// Bound work retained during a long fling, even if the list keeps building
  /// without an idle frame. The most recently built rows win.
  static const maxBuiltRange = 64;
  static const maxQueuedJobs = 128;
  static const idleDelay = Duration(milliseconds: 300);

  static const _arrival = 0, _window = 1, _initial = 2;

  /// Added to those for photos and videos: after every voice note and round.
  static const _picture = 3;

  static final _instances = <Client, MediaPrefetcher>{};

  static MediaPrefetcher of(Client client) => _instances.putIfAbsent(
    client,
    () => MediaPrefetcher._(
      client,
      ClientMediaPrefetchPorts(client),
      observeEnvironment: true,
    ),
  );

  /// In-flight prefetch of [mxc] (any account); play paths may await it and
  /// then read the cache. Never completes with an error.
  static Future<void>? inflight(Uri mxc) => MediaInflight.of(mxc);

  /// Aborts everything for [client] (logout / account removal).
  static void closeFor(Client client) => _instances.remove(client)?._close();

  /// Called by the privacy surface immediately, including during a stalled
  /// response that would otherwise notice the lock only at its next chunk.
  static void surfaceChanged() {
    for (final instance in _instances.values.toList()) {
      instance._environmentChanged();
    }
  }

  /// Revokes background work before downloaded media is cleared. A fresh
  /// scroll or arrival may start work again; clearing never reseeds it.
  static void cacheCleared(DatabaseApi database) {
    for (final instance in _instances.values.toList()) {
      if (identical(instance.client.database, database)) {
        instance._cacheCleared();
      }
    }
  }

  final Client client;
  final MediaPrefetchPorts ports;
  final Duration idle;
  final bool observeEnvironment;
  final _scopes = <RoomPrefetchScope>{};
  final _queue = <_Job>[];
  final _running = <String, _Job>{};
  final _known = <String, _Job>{};
  final _retryAfter = <String, DateTime>{};
  StreamSubscription<Event>? _arrivals;
  StreamSubscription<LoginState>? _login;
  StreamSubscription<List<ConnectivityResult>>? _connectivity;
  bool _observing = false;
  int _environmentRevision = 0;
  MediaPrefetchNetwork _network = MediaPrefetchNetwork.blocked;
  int _sequence = 0;
  bool _closed = false;
  int? _generation;

  MediaPrefetcher._(
    this.client,
    this.ports, {
    this.idle = idleDelay,
    this.observeEnvironment = false,
  }) {
    _login = client.onLoginStateChanged.stream.listen((state) {
      if (state == LoginState.loggedOut &&
          identical(_instances[client], this)) {
        closeFor(client);
      }
    });
  }

  @visibleForTesting
  factory MediaPrefetcher.test(
    Client client,
    MediaPrefetchPorts ports, {
    Duration idle = Duration.zero,
  }) => _instances[client] = MediaPrefetcher._(client, ports, idle: idle);

  @visibleForTesting
  int get queuedCount => _queue.length;
  @visibleForTesting
  int get runningCount => _running.length;

  RoomPrefetchScope attach({
    required Set<String> roomIds,
    required List<Event> Function() events,
  }) {
    final scope = RoomPrefetchScope._(this, Set.unmodifiable(roomIds), events);
    if (_closed) {
      scope._disposed = true;
      return scope;
    }
    _scopes.add(scope);
    if (observeEnvironment && !_observing) {
      _observing = true;
      WidgetsBinding.instance.addObserver(this);
      if (_onScreen(WidgetsBinding.instance.lifecycleState)) _listenNetwork();
    }
    _arrivals ??= client.onTimelineEvent.stream.listen(_arrived);
    scope._schedule();
    return scope;
  }

  void _arrived(Event event) {
    if (_closed) return;
    for (final scope in _scopes) {
      if (scope.roomIds.contains(event.room.id)) {
        unawaited(scope._enqueue([event], _arrival, pictures: [event]));
      }
    }
  }

  void _detach(RoomPrefetchScope scope) {
    _scopes.remove(scope);
    _queue.removeWhere((job) {
      job.owners.remove(scope);
      if (job.owners.isNotEmpty) return false;
      _known.remove(job.mxc.toString());
      return true;
    });
    for (final job in _running.values.toList()) {
      job.owners.remove(scope);
      if (job.owners.isEmpty) job.cancel();
    }
    if (_scopes.isEmpty) {
      unawaited(_arrivals?.cancel());
      _arrivals = null;
      _stopObserving();
    }
  }

  void _stopObserving() {
    if (!_observing) return;
    _observing = false;
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_connectivity?.cancel());
    _connectivity = null;
  }

  static bool _onScreen(AppLifecycleState? state) =>
      state != AppLifecycleState.hidden && state != AppLifecycleState.paused;

  /// Network changes matter only while the app is shown: in the background
  /// the subscription kept Android's network callback registered and woke
  /// the app on every capability change (battery, 2026-11-26).
  void _listenNetwork() {
    _connectivity ??= Connectivity().onConnectivityChanged.listen(
      (_) => _environmentChanged(),
      onError: (Object _) => _environmentChanged(),
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_observing) {
      if (_onScreen(state)) {
        _listenNetwork();
      } else {
        unawaited(_connectivity?.cancel());
        _connectivity = null;
      }
    }
    _environmentChanged();
  }

  void _environmentChanged() {
    if (_closed) return;
    if (ports case final ClientMediaPrefetchPorts production) {
      production.invalidateNetwork();
    }
    final revision = ++_environmentRevision;
    _generation = ports.surfaceGeneration;
    _dropAll();
    final pending = [
      for (final job in _running.values)
        if (MediaInflight.of(job.mxc) case final Future<void> work) work,
    ];
    unawaited(
      Future.wait(pending).then((_) {
        if (_closed ||
            revision != _environmentRevision ||
            !ports.surfaceActive) {
          return;
        }
        for (final scope in _scopes) {
          scope.refresh();
        }
      }),
    );
  }

  void _cacheCleared() {
    if (_closed) return;
    // Revoke asynchronous enqueues, flushes and a pending resume callback.
    _environmentRevision++;
    _generation = ports.surfaceGeneration;
    _dropAll();
    for (final scope in _scopes) {
      scope._timer?.cancel();
      scope._timer = null;
      scope._flushAgain = false;
      scope._min = scope._max = null;
      scope._windowRevision++;
    }
  }

  void _close() {
    if (_closed) return;
    _closed = true;
    _stopObserving();
    for (final scope in _scopes.toList()) {
      scope._disposed = true;
      scope._timer?.cancel();
    }
    _scopes.clear();
    _queue.clear();
    _known.clear();
    for (final job in _running.values) {
      job.cancel();
    }
    unawaited(_arrivals?.cancel());
    unawaited(_login?.cancel());
  }

  /// Privacy lock / backgrounding drops queued work; it is rebuilt from the
  /// next scroll or arrival once the surface is active again.
  bool _surfaceUsable() {
    if (_closed || !ports.enabled || !ports.surfaceActive) {
      _dropAll();
      return false;
    }
    final generation = ports.surfaceGeneration;
    if (_generation != null && _generation != generation) {
      _generation = generation;
      _dropAll();
      return false;
    }
    _generation = generation;
    return true;
  }

  void _dropAll() {
    for (final job in _queue) {
      _known.remove(job.mxc.toString());
    }
    _queue.clear();
    for (final job in _running.values) {
      job.cancel();
    }
    for (final scope in _scopes) {
      scope._initialDone = false;
    }
  }

  bool _delivered(Event event) =>
      event.type == EventTypes.Message &&
      !event.redacted &&
      event.status.isSent &&
      event.eventId.startsWith(r'$') &&
      identical(event.room.client, client);

  /// The separate thumbnail the row of a photo or video shows, or null. The
  /// SDK may answer with the original when that is the smaller file; it is
  /// left to the row.
  ({Uri mxc, int size})? _pictureOf(Event event) {
    if (!_delivered(event) || !event.hasThumbnail) return null;
    final type = event.messageType;
    if (type != MessageTypes.Image &&
        (type != MessageTypes.Video ||
            RoundVideoDescriptor.fromContent(event.content) != null)) {
      return null;
    }
    // Stricter than for voice notes: view-once media (Instagram) shows
    // nothing before it is opened.
    if (!RoundMediaPolicy.fromContent(event.content).canExport ||
        roomMayDisappear(event.room)) {
      return null;
    }
    final mxc = event.attachmentOrThumbnailMxcUrl(getThumbnail: true);
    final size = event.thumbnailInfoMap['size'];
    if (mxc == null ||
        !mxc.isScheme('mxc') ||
        mxc == event.attachmentMxcUrl ||
        size is! int ||
        size <= 0 ||
        size > maxThumbnailBytes ||
        size >= ports.maxCacheableBytes) {
      return null;
    }
    return (mxc: mxc, size: size);
  }

  _Candidate? _candidate(Event event) {
    if (!_delivered(event)) return null;
    final type = event.messageType;
    final round =
        type == MessageTypes.Video &&
        RoundVideoDescriptor.fromContent(event.content) != null;
    if (!round &&
        (type != MessageTypes.Audio ||
            !event.content.containsKey('org.matrix.msc3245.voice'))) {
      return null;
    }
    if (!RoundMediaPolicy.fromContent(event.content).canPersist) return null;
    // Chats with a disappearing-message timer (mautrix bridgev2 room state)
    // are never prefetched; anything but an explicit "off" counts as on,
    // and so does a state not loaded yet (see roomMayDisappear).
    if (roomMayDisappear(event.room)) return null;
    final mxc = event.attachmentMxcUrl;
    final size = event.infoMap['size'];
    final storable = ports.maxCacheableBytes;
    // Unknown size: the SDK would neither read nor write the cache for it.
    final bodyAllowed =
        mxc != null &&
        mxc.isScheme('mxc') &&
        size is int &&
        size > 0 &&
        size <= maxItemBytes &&
        size < storable;
    Uri? thumbnail;
    int? thumbnailSize;
    if (round && event.hasThumbnail) {
      final value = event.thumbnailInfoMap['size'];
      final uri = event.thumbnailMxcUrl;
      if (uri != null &&
          uri.isScheme('mxc') &&
          value is int &&
          value > 0 &&
          value <= maxThumbnailBytes &&
          value < storable) {
        thumbnail = uri;
        thumbnailSize = value;
      }
    }
    if (!bodyAllowed && thumbnail == null) return null;
    return _Candidate(
      event,
      round,
      bodyAllowed ? mxc : null,
      bodyAllowed ? size : null,
      thumbnail,
      thumbnailSize,
    );
  }

  bool _roundAllowed(Event event) =>
      ports.isRoundStateKnown(event) && !ports.isRoundExpired(event);

  void _add(
    RoomPrefetchScope scope,
    Event event,
    Uri mxc,
    int size,
    bool thumbnail,
    int priority,
  ) {
    final key = mxc.toString();
    final retryAfter = _retryAfter[key];
    if (retryAfter != null && DateTime.now().isBefore(retryAfter)) return;
    final existing = _known[key];
    final sequence = _sequence++;
    if (existing != null) {
      existing.owners.add(scope);
      // Better (or refreshed same-tier) priority moves it up the queue.
      if (priority <= existing.priority) {
        existing
          ..priority = priority
          ..sequence = sequence;
      }
      return;
    }
    if (MediaInflight.contains(mxc) || MediaInflight.isOnScreen(mxc)) return;
    if (_queue.length >= maxQueuedJobs) {
      var worst = 0;
      for (var i = 1; i < _queue.length; i++) {
        final a = _queue[i], b = _queue[worst];
        if (a.priority > b.priority ||
            (a.priority == b.priority && a.sequence < b.sequence)) {
          worst = i;
        }
      }
      if (priority > _queue[worst].priority) return;
      final dropped = _queue.removeAt(worst);
      _known.remove(dropped.mxc.toString());
    }
    final job = _Job(mxc, event, thumbnail, size, priority, sequence, scope);
    _known[key] = job;
    _queue.add(job);
  }

  void _pump() {
    if (_queue.isEmpty || !_surfaceUsable()) return;
    final concurrency = _network == MediaPrefetchNetwork.cellularOrUnknown
        ? 1
        : maxConcurrent;
    while (_running.length < concurrency && _queue.isNotEmpty) {
      var best = 0;
      for (var i = 1; i < _queue.length; i++) {
        final a = _queue[i], b = _queue[best];
        if (a.priority < b.priority ||
            (a.priority == b.priority && a.thumbnail && !b.thumbnail) ||
            (a.priority == b.priority &&
                a.thumbnail == b.thumbnail &&
                a.sequence < b.sequence)) {
          best = i;
        }
      }
      // One photo at a time: the other worker waits for a voice note.
      if (_queue[best].picture && _running.values.any((job) => job.picture)) {
        return;
      }
      final job = _queue.removeAt(best);
      final key = job.mxc.toString();
      _running[key] = job;
      unawaited(
        MediaInflight.track(
          job.mxc,
          _run(job),
          cancel: job.cancel,
        ).whenComplete(() {
          _running.remove(key);
          if (identical(_known[key], job)) _known.remove(key);
          _pump();
        }),
      );
    }
  }

  Future<void> _run(_Job job) async {
    final generation = ports.surfaceGeneration;
    final database = client.database;
    final cacheGeneration = database is ProtectedMatrixDatabase
        ? database.mediaCacheGeneration
        : 0;
    bool wanted() =>
        !job.cancelled &&
        !_closed &&
        job.owners.isNotEmpty &&
        ports.enabled &&
        ports.surfaceActive &&
        ports.surfaceGeneration == generation &&
        identical(client.database, database) &&
        (database is! ProtectedMatrixDatabase ||
            database.mediaCacheGeneration == cacheGeneration);
    final cancellation = job.cancellation = MediaPrefetchCancellation(wanted);
    final scope = job.charged;
    final round = !job.picture && job.event.messageType == MessageTypes.Video;
    var reserved = 0, slack = 0;
    var attempted = false;
    var stored = false;
    try {
      if (!cancellation.valid) return;
      final network = await ports.networkPolicy();
      if (network == MediaPrefetchNetwork.blocked || !cancellation.valid) {
        return;
      }
      if (job.picture && !ports.picturesAllowed(network)) return;
      final cellular = network == MediaPrefetchNetwork.cellularOrUnknown;
      if (round && !_roundAllowed(job.event)) return;
      await ports.authorize(job.event, job.thumbnail);
      if (!cancellation.valid) return;
      if (await ports.isCached(job.mxc) || !cancellation.valid) return;
      // Its row was built meanwhile and downloads it already.
      if (MediaInflight.isOnScreen(job.mxc)) return;
      final total = cellular ? cellularBudgetBytes : scopeBudgetBytes;
      final budget = job.picture ? total ~/ 2 : total;
      final itemLimit = job.thumbnail
          ? (cellular ? cellularMaxThumbnailBytes : maxThumbnailBytes)
          : (cellular ? cellularMaxItemBytes : maxItemBytes);
      // A photo counts what others will really use, not their caps: a voice
      // note on its way reserves more than half of the budget.
      final left = job.picture
          ? math.min(
              budget - (scope._spent - scope._slack),
              total - scope._spent,
            )
          : budget - scope._spent;
      if (job.size > itemLimit || job.size > left) return;
      // The remaining budget also caps a response whose advertised size lies.
      final limit = math.min(itemLimit, left);
      reserved = limit;
      slack = limit - job.size;
      scope._spent += reserved;
      scope._slack += slack;
      attempted = true;
      final bytes = await ports.download(
        job.event,
        job.mxc,
        thumbnail: job.thumbnail,
        maxBytes: limit,
        cancellation: cancellation,
      );
      if (bytes == null) return;
      cancellation.receivedTotal(bytes.length);
      if (!cancellation.valid ||
          (round && !_roundAllowed(job.event)) ||
          bytes.isEmpty ||
          bytes.length > limit ||
          bytes.length >= ports.maxCacheableBytes) {
        return;
      }
      await ports.store(job.mxc, bytes);
      stored = true;
    } catch (_) {
      // Best effort: the explicit play path still downloads on demand.
    } finally {
      // Failed, capped, scanner-managed and cancelled bodies count as well.
      scope._spent += cancellation.receivedBytes - reserved;
      scope._slack -= slack;
      if (attempted && !stored && !job.cancelled) {
        _retryAfter.remove(job.mxc.toString());
        _retryAfter[job.mxc.toString()] = DateTime.now().add(retryDelay);
        if (_retryAfter.length > maxQueuedJobs) {
          _retryAfter.remove(_retryAfter.keys.first);
        }
      }
    }
  }
}

/// One open chat (or merged conversation). Cheap to feed from `itemBuilder`.
class RoomPrefetchScope {
  final MediaPrefetcher _owner;
  final Set<String> roomIds;
  final List<Event> Function() _events;
  bool _disposed = false;
  bool _initialDone = false;
  bool _flushing = false;
  bool _flushAgain = false;
  int _windowRevision = 0;
  int _spent = 0;

  /// The part of [_spent] held only as a cap above the advertised sizes.
  int _slack = 0;
  int? _min, _max;
  Timer? _timer;
  final _clock = Stopwatch()..start();
  Duration _lastBuilt = Duration.zero;

  RoomPrefetchScope._(this._owner, this.roomIds, this._events);

  bool get disposed => _disposed;

  /// Received body bytes, including discarded/failed transfers. While work
  /// runs this also reserves its response cap (cache hits are free).
  int get spentBytes => _spent;

  /// Call from the list's itemBuilder with the row's index into `events()`.
  /// Records the built range; work starts after the list is idle.
  void noteBuilt(int index) {
    if (_disposed || index < 0) return;
    if (_min == null || index < _min!) _min = index;
    if (_max == null || index > _max!) _max = index;
    if (_max! - _min! > MediaPrefetcher.maxBuiltRange) {
      if (index == _max) {
        _min = _max! - MediaPrefetcher.maxBuiltRange;
      } else {
        _max = _min! + MediaPrefetcher.maxBuiltRange;
      }
    }
    _windowRevision++;
    _lastBuilt = _clock.elapsed;
    _schedule();
  }

  /// Re-scan without a scroll (e.g. after the timeline finished loading).
  void refresh() => _schedule();

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _timer?.cancel();
    _timer = null;
    _owner._detach(this);
  }

  void _schedule() {
    if (_disposed || _timer != null) return;
    _timer = Timer(_owner.idle, _tick);
  }

  void _tick() {
    _timer = null;
    if (_disposed) return;
    final quiet = _clock.elapsed - _lastBuilt;
    if (_owner.idle > Duration.zero && quiet < _owner.idle) {
      _timer = Timer(_owner.idle - quiet, _tick);
      return;
    }
    unawaited(_flush());
  }

  Future<void> _flush() async {
    if (_flushing) {
      _flushAgain = true;
      return;
    }
    _flushing = true;
    try {
      await _flushOnce();
    } finally {
      _flushing = false;
      if (_flushAgain) {
        _flushAgain = false;
        _schedule();
      }
    }
  }

  Future<void> _flushOnce() async {
    if (_disposed || !_owner._surfaceUsable()) return;
    final revision = _owner._environmentRevision;
    final network = await _owner.ports.networkPolicy();
    if (_disposed ||
        revision != _owner._environmentRevision ||
        !_owner._surfaceUsable() ||
        network == MediaPrefetchNetwork.blocked) {
      return;
    }
    _owner._network = network;
    final cellular = network == MediaPrefetchNetwork.cellularOrUnknown;
    final events = _events();
    if (events.isEmpty) return;
    if (!_initialDone) {
      _initialDone = true;
      // Newest-first prefix holding the first [initialCount] candidates; its
      // rounds also get their media states preloaded in one batch.
      final scan = math.min(events.length, MediaPrefetcher.initialScanLimit);
      var end = 0, found = 0;
      final count = cellular
          ? MediaPrefetcher.cellularInitialCount
          : MediaPrefetcher.initialCount;
      while (end < scan && found < count) {
        final candidate = _owner._candidate(events[end++]);
        if (candidate != null &&
            (!cellular ||
                (candidate.size != null &&
                    candidate.size! <= MediaPrefetcher.cellularMaxItemBytes) ||
                (candidate.thumbnailSize != null &&
                    candidate.thumbnailSize! <=
                        MediaPrefetcher.cellularMaxThumbnailBytes))) {
          found++;
        }
      }
      await _enqueue(
        events.sublist(0, end),
        MediaPrefetcher._initial,
        pictures: events
            .take(MediaPrefetcher.initialPictureRows)
            .where((event) => _owner._pictureOf(event) != null)
            .take(count)
            .toList(),
      );
    }
    if (revision != _owner._environmentRevision) return;
    final min = _min, max = _max;
    _min = _max = null;
    if (min == null || max == null || _disposed) return;
    final margin = cellular
        ? MediaPrefetcher.cellularWindowMargin
        : MediaPrefetcher.windowMargin;
    final from = math.max(0, min - margin);
    final to = math.min(events.length - 1, max + margin);
    if (from > to) return;
    final centre = (min + max) / 2;
    final order = [for (var i = from; i <= to; i++) i]
      ..sort((a, b) => (a - centre).abs().compareTo((b - centre).abs()));
    // Far-away window work from the previous position is no longer wanted.
    _owner._queue.removeWhere((job) {
      if (job.anywhere || !job.owners.contains(this)) return false;
      job.owners.remove(this);
      if (job.owners.isNotEmpty) return false;
      _owner._known.remove(job.mxc.toString());
      return true;
    });
    // The rows next to the built ones, nearest first; older before newer.
    final reach = cellular
        ? MediaPrefetcher.cellularPictureMargin
        : MediaPrefetcher.pictureMargin;
    await _enqueue(
      [for (final i in order) events[i]],
      MediaPrefetcher._window,
      pictures: [
        for (var step = 1; step <= reach; step++) ...[
          if (max + step < events.length) events[max + step],
          if (min - step >= 0 && min - step < events.length) events[min - step],
        ],
      ],
    );
  }

  /// Queues the voice notes and rounds of [events], and the thumbnails of
  /// the photos and videos in [pictures].
  Future<void> _enqueue(
    Iterable<Event> events,
    int priority, {
    Iterable<Event> pictures = const [],
  }) async {
    final owner = _owner;
    final generation = owner.ports.surfaceGeneration;
    final revision = owner._environmentRevision;
    final windowRevision = _windowRevision;
    bool wanted() =>
        !_disposed &&
        !owner._closed &&
        owner.ports.enabled &&
        owner.ports.surfaceActive &&
        owner.ports.surfaceGeneration == generation &&
        owner._environmentRevision == revision &&
        (priority != MediaPrefetcher._window ||
            windowRevision == _windowRevision);
    if (_disposed ||
        owner._closed ||
        !owner.ports.enabled ||
        !owner.ports.surfaceActive) {
      return;
    }
    final network = await owner.ports.networkPolicy();
    if (!wanted() || network == MediaPrefetchNetwork.blocked) return;
    owner._network = network;
    final cellular = network == MediaPrefetchNetwork.cellularOrUnknown;
    final candidates = <_Candidate>[];
    final unknown = <Room, List<String>>{};
    for (final event in events) {
      if (!roomIds.contains(event.room.id) ||
          !identical(event.room.client, owner.client)) {
        continue;
      }
      // Batch-load reverse states for every visible round (also ones too big
      // to prefetch) so rows do not query them one by one.
      if (!event.redacted &&
          event.eventId.startsWith(r'$') &&
          RoundVideoDescriptor.fromContent(event.content) != null &&
          !owner.ports.isRoundStateKnown(event)) {
        (unknown[event.room] ??= []).add(event.eventId);
      }
      final candidate = owner._candidate(event);
      if (candidate != null) candidates.add(candidate);
    }
    for (final entry in unknown.entries) {
      try {
        await owner.ports.preloadRoundStates(entry.key, entry.value);
      } catch (_) {
        // Unknown state stays unknown: those rounds are skipped below.
      }
      if (!wanted()) return;
    }
    if (!wanted()) return;
    for (final c in candidates) {
      if (c.round && !owner._roundAllowed(c.event)) continue;
      final thumbnail = c.thumbnail, thumbnailSize = c.thumbnailSize;
      if (thumbnail != null &&
          thumbnailSize != null &&
          (!cellular ||
              thumbnailSize <= MediaPrefetcher.cellularMaxThumbnailBytes)) {
        owner._add(this, c.event, thumbnail, thumbnailSize, true, priority);
      }
      final mxc = c.mxc, size = c.size;
      if (mxc != null &&
          size != null &&
          (!cellular || size <= MediaPrefetcher.cellularMaxItemBytes)) {
        owner._add(this, c.event, mxc, size, false, priority);
      }
    }
    if (pictures.isNotEmpty && owner.ports.picturesAllowed(network)) {
      for (final event in pictures) {
        if (!roomIds.contains(event.room.id)) continue;
        final picture = owner._pictureOf(event);
        if (picture == null ||
            (cellular &&
                picture.size > MediaPrefetcher.cellularMaxThumbnailBytes)) {
          continue;
        }
        owner._add(
          this,
          event,
          picture.mxc,
          picture.size,
          true,
          priority + MediaPrefetcher._picture,
        );
      }
    }
    owner._pump();
  }
}

/// Production ports: AppSettings, connectivity_plus, PersonalPrivacy,
/// TelegramRoundService, the SDK attachment gate and the encrypted cache.
class ClientMediaPrefetchPorts implements MediaPrefetchPorts {
  final Client client;
  static const idleTimeout = Duration(seconds: 20);
  static const networkCacheTime = Duration(seconds: 2);
  Future<List<ConnectivityResult>>? _networkCheck;
  DateTime? _networkCheckedAt;
  ClientMediaPrefetchPorts(this.client);

  void invalidateNetwork() {
    _networkCheck = null;
    _networkCheckedAt = null;
  }

  @override
  bool get enabled => AppSettings.personalAutoDownloadVoiceRounds.value;

  @override
  Future<bool> networkAllowed() async =>
      await networkPolicy() != MediaPrefetchNetwork.blocked;

  @override
  Future<MediaPrefetchNetwork> networkPolicy() async {
    if (client.contentScannerConfig != null) {
      return MediaPrefetchNetwork.blocked;
    }
    try {
      final checkedAt = _networkCheckedAt;
      if (checkedAt == null ||
          DateTime.now().difference(checkedAt) >= networkCacheTime) {
        _networkCheckedAt = DateTime.now();
        _networkCheck = Connectivity().checkConnectivity().timeout(
          const Duration(seconds: 2),
        );
      }
      final networks = await _networkCheck!;
      return mediaPrefetchNetwork(
        networks,
        wifiOnly: AppSettings.personalAutoDownloadWifiOnly.value,
      );
    } catch (_) {
      return MediaPrefetchNetwork.blocked;
    }
  }

  @override
  bool get surfaceActive {
    final state = WidgetsBinding.instance.lifecycleState;
    return PersonalPrivacy.surfaceUnlocked &&
        PersonalPrivacy.surfaceForeground &&
        (state == null || state == AppLifecycleState.resumed) &&
        client.isLogged();
  }

  @override
  int get surfaceGeneration => PersonalPrivacy.surfaceGeneration;

  @override
  int get maxCacheableBytes {
    final database = client.database;
    return database.supportsFileStoring ? database.maxFileSize : 0;
  }

  /// Not when the timeline shows no thumbnails, and not over mobile data
  /// under Data saver: what nobody has scrolled to yet can wait.
  @override
  bool picturesAllowed(MediaPrefetchNetwork network) =>
      AppSettings.showThumbnailsInTimeline.value &&
      (network == MediaPrefetchNetwork.wifiOrEthernet ||
          !AppSettings.personalDataSaver.value);

  TelegramRoundService get _rounds => TelegramRoundService.of(client);

  @override
  bool isRoundStateKnown(Event event) => _rounds.isMediaStateKnown(event);

  @override
  bool isRoundExpired(Event event) =>
      _rounds.verifiedMediaStateSnapshot(event)?['expired'] == true;

  @override
  Future<void> preloadRoundStates(Room room, Iterable<String> eventIds) =>
      _rounds.preloadMediaStates(room, eventIds);

  @override
  Future<void> authorize(Event event, bool thumbnail) async {
    // No installed attachment gate means privacy wiring is missing: deny
    // rather than download unchecked.
    final gate = client.authorizeAttachmentAccess;
    if (gate == null) throw const MediaPrefetchAborted('no_gate');
    await gate(event, thumbnail);
  }

  @override
  Future<bool> isCached(Uri mxc) async {
    final database = client.database;
    if (database is ProtectedMatrixDatabase) return database.hasFile(mxc);
    return await database.getFile(mxc) != null;
  }

  @override
  Future<void> store(Uri mxc, Uint8List ciphertext) => client.database
      .storeFile(mxc, ciphertext, DateTime.now().millisecondsSinceEpoch);

  @override
  Future<Uint8List?> download(
    Event event,
    Uri mxc, {
    required bool thumbnail,
    required int maxBytes,
    required MediaPrefetchCancellation cancellation,
  }) async {
    if (client.contentScannerConfig != null) {
      // Preserve the scanner for user-started playback. Its encrypted POST
      // neither exposes byte progress nor supports AbortableRequest, so it
      // cannot meet background prefetch's budget and cancellation contract.
      return null;
    }
    final uri = await mxc.getDownloadUri(client).timeout(idleTimeout);
    final token = client.accessToken;
    if (!uri.hasScheme || token == null || !cancellation.valid) return null;
    // Same request as the SDK's _downloadAttachmentBytes (no scanner).
    final request = http.AbortableRequest(
      'GET',
      uri,
      abortTrigger: cancellation.onAbort,
    )..headers['authorization'] = 'Bearer $token';
    final response = await client.httpClient
        .send(request)
        .timeout(
          idleTimeout,
          onTimeout: () {
            cancellation.cancel();
            throw const MediaPrefetchAborted('headers_timeout');
          },
        );
    return readBoundedBody(
      response,
      maxBytes: maxBytes,
      cancellation: cancellation,
      idleTimeout: idleTimeout,
    );
  }
}

/// Reads a media response, aborting on non-2xx, oversize (declared or
/// streamed), cancellation, or [idleTimeout] without data. Null = discard.
@visibleForTesting
Future<Uint8List?> readBoundedBody(
  http.StreamedResponse response, {
  required int maxBytes,
  required MediaPrefetchCancellation cancellation,
  Duration idleTimeout = ClientMediaPrefetchPorts.idleTimeout,
}) {
  final declared = response.contentLength;
  if (response.statusCode < 200 ||
      response.statusCode >= 300 ||
      (declared != null && declared > maxBytes) ||
      !cancellation.valid) {
    cancellation.cancel();
    unawaited(response.stream.listen(null, onError: (Object _) {}).cancel());
    return Future.value();
  }
  final done = Completer<Uint8List?>();
  final builder = BytesBuilder(copy: false);
  late final StreamSubscription<List<int>> subscription;
  Timer? idle;
  void finish(Uint8List? value) {
    idle?.cancel();
    if (done.isCompleted) return;
    if (value == null) {
      cancellation.cancel();
      unawaited(subscription.cancel());
    }
    done.complete(value);
  }

  void armIdle() {
    idle?.cancel();
    idle = Timer(idleTimeout, () => finish(null));
  }

  subscription = response.stream.listen(
    (chunk) {
      if (done.isCompleted) return;
      cancellation.received(chunk.length);
      if (!cancellation.valid) return finish(null);
      builder.add(chunk);
      if (builder.length > maxBytes) return finish(null);
      armIdle();
    },
    onError: (Object _) => finish(null),
    onDone: () => finish(builder.takeBytes()),
    cancelOnError: true,
  );
  unawaited(cancellation.onAbort.then((_) => finish(null)));
  armIdle();
  return done.future;
}
