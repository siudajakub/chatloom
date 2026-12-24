// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:chatloom/config/setting_keys.dart';
import 'package:chatloom/personal/media/media_inflight.dart';
import 'package:chatloom/personal/media/media_prefetcher.dart';
import 'package:chatloom/personal/media/protected_matrix_database.dart';
import 'package:chatloom/personal/round_video/round_media_loader.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:matrix/matrix.dart';
import 'package:personal_core/personal_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _mb = 1024 * 1024;

class _Database implements DatabaseApi {
  final files = <String, Uint8List>{};
  final stored = <String>[];
  @override
  bool get supportsFileStoring => true;
  @override
  int get maxFileSize => 10 * 1000 * 1000;
  @override
  Future<Uint8List?> getFile(Uri mxcUri) async => files[mxcUri.toString()];
  @override
  Future<void> storeFile(Uri mxcUri, Uint8List bytes, int time) async {
    stored.add(mxcUri.toString());
    files[mxcUri.toString()] = bytes;
  }

  // Versions cache used by getDownloadUri when logged in.
  @override
  Future<({Map<String, Object?> content, DateTime savedAt})?>
  getCustomCacheObject(String cacheKey) async => null;
  @override
  Future<void> cacheCustomObject(
    String cacheKey,
    Map<String, Object?> object,
  ) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('fixture must not access account storage');
}

class _GenerationDatabase extends _Database implements ProtectedMatrixDatabase {
  @override
  int mediaCacheGeneration = 0;
}

class _Ports implements MediaPrefetchPorts {
  @override
  bool enabled = true;
  @override
  bool surfaceActive = true;
  @override
  int surfaceGeneration = 0;
  bool network = true;
  bool cellular = false;
  bool pictures = true;
  @override
  bool picturesAllowed(MediaPrefetchNetwork network) => pictures;
  @override
  int maxCacheableBytes = 10 * 1000 * 1000;

  /// eventId → state; a missing key means "not loaded".
  final states = <String, Map<String, dynamic>?>{};

  /// What a batched preload finds (eventId → state, null = known absence).
  final preloadable = <String, Map<String, dynamic>?>{};
  final preloadCalls = <List<String>>[];
  final authorized = <String>[];
  final cached = <String>{};
  final stored = <String, Uint8List>{};
  final downloads = <String>[];
  final maxBytes = <String, int>{};
  final cancellations = <String, MediaPrefetchCancellation>{};
  final sizes = <String, int>{};
  Completer<void>? gate;
  Completer<void>? preloadGate;
  Completer<void>? networkGate;
  int active = 0, maxActive = 0;
  int returnExtra = 0;
  int receivedBeforeFailure = 0;
  bool failDownload = false;

  @override
  Future<bool> networkAllowed() async => network;
  @override
  Future<MediaPrefetchNetwork> networkPolicy() async {
    if (networkGate case final Completer<void> pending) {
      await pending.future;
    }
    return !network
        ? MediaPrefetchNetwork.blocked
        : cellular
        ? MediaPrefetchNetwork.cellularOrUnknown
        : MediaPrefetchNetwork.wifiOrEthernet;
  }

  @override
  bool isRoundStateKnown(Event event) => states.containsKey(event.eventId);
  @override
  bool isRoundExpired(Event event) => states[event.eventId]?['expired'] == true;
  @override
  Future<void> preloadRoundStates(Room room, Iterable<String> ids) async {
    preloadCalls.add(ids.toList());
    await preloadGate?.future;
    for (final id in ids) {
      if (preloadable.containsKey(id)) states[id] = preloadable[id];
    }
  }

  @override
  Future<void> authorize(Event event, bool thumbnail) async {
    authorized.add('${event.eventId}:$thumbnail');
  }

  @override
  Future<bool> isCached(Uri mxc) async =>
      cached.contains(mxc.toString()) || stored.containsKey(mxc.toString());

  @override
  Future<void> store(Uri mxc, Uint8List ciphertext) async {
    stored[mxc.toString()] = ciphertext;
  }

  @override
  Future<Uint8List?> download(
    Event event,
    Uri mxc, {
    required bool thumbnail,
    required int maxBytes,
    required MediaPrefetchCancellation cancellation,
  }) async {
    final key = mxc.toString();
    downloads.add(key);
    this.maxBytes[key] = maxBytes;
    cancellations[key] = cancellation;
    active++;
    maxActive = math.max(maxActive, active);
    try {
      final gate = this.gate;
      if (gate != null) {
        await Future.any([gate.future, cancellation.onAbort]);
      } else {
        await Future<void>.delayed(Duration.zero);
      }
      if (!cancellation.valid && gate == null) return null;
      if (failDownload) {
        cancellation.received(receivedBeforeFailure);
        throw const MediaPrefetchAborted('fixture');
      }
      final size = thumbnail
          ? event.thumbnailInfoMap['size'] as int
          : event.infoMap['size'] as int;
      return Uint8List(size + returnExtra);
    } finally {
      active--;
    }
  }
}

Future<void> _settle() async {
  for (var i = 0; i < 30; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

Event _voice(
  Room room,
  String id, {
  Object? size = 1000,
  String? mxc,
  Map<String, dynamic> extra = const {},
  EventStatus status = EventStatus.synced,
}) => Event(
  room: room,
  eventId: '\$$id',
  senderId: '@peer:example.invalid',
  type: EventTypes.Message,
  status: status,
  originServerTs: DateTime.utc(2026),
  content: {
    'msgtype': 'm.audio',
    'body': 'voice.ogg',
    'url': mxc ?? 'mxc://example.invalid/$id',
    'info': {'size': ?size, 'mimetype': 'audio/ogg'},
    'org.matrix.msc3245.voice': <String, dynamic>{},
    ...extra,
  },
);

Event _round(Room room, String id, {int size = 2000, int? thumbnailSize}) =>
    Event(
      room: room,
      eventId: '\$$id',
      senderId: '@peer:example.invalid',
      type: EventTypes.Message,
      originServerTs: DateTime.utc(2026),
      content: {
        'msgtype': 'm.video',
        'body': 'round.mp4',
        'url': 'mxc://example.invalid/$id',
        'info': {
          'fi.mau.telegram.round_message': true,
          'duration': 10000,
          'size': size,
          'mimetype': 'video/mp4',
          if (thumbnailSize != null) ...{
            'thumbnail_url': 'mxc://example.invalid/$id-thumb',
            'thumbnail_info': {'size': thumbnailSize, 'mimetype': 'image/jpeg'},
          },
        },
      },
    );

/// A photo or video with a separate thumbnail `<id>-thumb`.
Event _photo(
  Room room,
  String id, {
  String type = MessageTypes.Image,
  int size = 3 * _mb,
  int? thumbnailSize = 40 * 1024,
  Map<String, dynamic> extra = const {},
}) => Event(
  room: room,
  eventId: '\$$id',
  senderId: '@peer:example.invalid',
  type: EventTypes.Message,
  originServerTs: DateTime.utc(2026),
  content: {
    'msgtype': type,
    'body': 'media',
    'url': 'mxc://example.invalid/$id',
    'info': {
      'size': size,
      if (thumbnailSize != null) ...{
        'thumbnail_url': 'mxc://example.invalid/$id-thumb',
        'thumbnail_info': {'size': thumbnailSize, 'mimetype': 'image/jpeg'},
      },
    },
    ...extra,
  },
);

String _thumb(String id) => 'mxc://example.invalid/$id-thumb';

void main() {
  late Client client;
  late Room room;
  late _Ports ports;
  late MediaPrefetcher prefetcher;
  final requests = <http.BaseRequest>[];

  setUp(() {
    requests.clear();
    client = Client(
      'prefetch fixture',
      database: _Database(),
      httpClient: MockClient((request) async {
        requests.add(request);
        return http.Response('{}', 404);
      }),
    );
    // An opened chat: its state is loaded (see roomMayDisappear).
    room = Room(id: '!room:example.invalid', client: client)..partial = false;
    ports = _Ports();
    prefetcher = MediaPrefetcher.test(client, ports);
  });

  tearDown(() {
    MediaPrefetcher.closeFor(client);
  });

  test('open chat prefetches the newest six qualifying voice notes, '
      'two at a time, without receipts', () async {
    final events = [for (var i = 0; i < 25; i++) _voice(room, 'v$i')];
    final scope = prefetcher.attach(roomIds: {room.id}, events: () => events);
    await _settle();
    expect(ports.downloads.length, MediaPrefetcher.initialCount);
    expect(ports.downloads.first, 'mxc://example.invalid/v0');
    expect(ports.stored.length, MediaPrefetcher.initialCount);
    expect(ports.maxActive, lessThanOrEqualTo(MediaPrefetcher.maxConcurrent));
    expect(
      ports.maxBytes.values.every(
        (limit) => limit <= MediaPrefetcher.maxItemBytes && limit > 0,
      ),
      isTrue,
    );
    expect(ports.authorized.first, r'$v0:false');
    // The prefetcher only reaches the network through the download port: no
    // receipt, read marker, typing or event send ever leaves the client.
    expect(requests, isEmpty);
    scope.dispose();
  });

  test('scroll window, cache hits, size caps and limited media', () async {
    final events = [
      _voice(room, 'big', size: 9 * _mb),
      _voice(room, 'unknown', size: null),
      _voice(room, 'sending', status: EventStatus.sending),
      _voice(
        room,
        'limited',
        extra: {
          'info': {'size': 1000, 'com.beeper.view_once': true},
        },
      ),
      _voice(room, 'cached'),
      for (var i = 0; i < 40; i++) _voice(room, 'w$i'),
    ];
    ports.cached.add('mxc://example.invalid/cached');
    final scope = prefetcher.attach(roomIds: {room.id}, events: () => events);
    await _settle();
    final initial = ports.downloads.toSet();
    expect(initial, isNot(contains('mxc://example.invalid/big')));
    expect(initial, isNot(contains('mxc://example.invalid/unknown')));
    expect(initial, isNot(contains('mxc://example.invalid/sending')));
    expect(initial, isNot(contains('mxc://example.invalid/limited')));
    expect(initial, isNot(contains('mxc://example.invalid/cached')));
    // The cached candidate consumes no network budget.
    expect(initial.length, MediaPrefetcher.initialCount - 1);
    // Scrolled to rows 35–37: window 32..40, nearest centre first.
    scope.noteBuilt(35);
    scope.noteBuilt(37);
    await _settle();
    final later = ports.downloads.skip(initial.length).toList();
    expect(later.first, 'mxc://example.invalid/w31'); // index 36
    expect(later, contains('mxc://example.invalid/w35')); // index 40
    expect(later, isNot(contains('mxc://example.invalid/w39')));
    expect(later, isNot(contains('mxc://example.invalid/w0')));
    scope.dispose();
  });

  test('per-chat budget stays below 16 MiB of network', () async {
    final events = [
      for (var i = 0; i < 10; i++) _voice(room, 'b$i', size: 7 * _mb),
    ];
    final scope = prefetcher.attach(roomIds: {room.id}, events: () => events);
    await _settle();
    expect(ports.downloads.length, 2);
    expect(scope.spentBytes, 14 * _mb);
    scope.dispose();
  });

  test('cellular prefetch is serial, small and capped at 2 MiB', () async {
    ports.cellular = true;
    final events = [
      for (var i = 0; i < 12; i++) _voice(room, 'mobile$i', size: 512 * 1024),
    ];
    final scope = prefetcher.attach(roomIds: {room.id}, events: () => events);
    await _settle();
    expect(ports.downloads, hasLength(MediaPrefetcher.cellularInitialCount));
    expect(ports.maxActive, 1);
    scope.noteBuilt(5);
    await _settle();
    expect(ports.downloads, hasLength(4));
    expect(scope.spentBytes, MediaPrefetcher.cellularBudgetBytes);
    expect(
      ports.maxBytes.values.every(
        (limit) => limit <= MediaPrefetcher.cellularMaxItemBytes,
      ),
      isTrue,
    );
    scope.dispose();
  });

  test('large rounds still prefetch a small thumbnail on cellular', () async {
    ports.cellular = true;
    ports.states[r'$large-round'] = null;
    final events = [
      _round(room, 'large-round', size: 20 * _mb, thumbnailSize: 300),
    ];
    final scope = prefetcher.attach(roomIds: {room.id}, events: () => events);
    await _settle();
    expect(ports.downloads, ['mxc://example.invalid/large-round-thumb']);
    expect(scope.spentBytes, 300);
    scope.dispose();
  });

  test(
    'failed transfers count and repeated scrolls do not retry them',
    () async {
      ports
        ..failDownload = true
        ..receivedBeforeFailure = 600;
      final events = [_voice(room, 'failed')];
      final scope = prefetcher.attach(roomIds: {room.id}, events: () => events);
      await _settle();
      expect(scope.spentBytes, 600);
      scope.noteBuilt(0);
      scope.refresh();
      await _settle();
      expect(ports.downloads, hasLength(1));
      expect(scope.spentBytes, 600);
      expect(ports.stored, isEmpty);
      scope.dispose();
    },
  );

  test('successful downloads are reused on repeated scrolls', () async {
    final events = [_voice(room, 'once')];
    final scope = prefetcher.attach(roomIds: {room.id}, events: () => events);
    await _settle();
    scope.noteBuilt(0);
    scope.refresh();
    await _settle();
    expect(ports.downloads, hasLength(1));
    expect(scope.spentBytes, 1000);
    scope.dispose();
  });

  test('attached music does not use the voice-note prefetch budget', () async {
    final music = _voice(room, 'music');
    music.content.remove('org.matrix.msc3245.voice');
    final events = [music, _voice(room, 'voice')];
    final scope = prefetcher.attach(roomIds: {room.id}, events: () => events);
    await _settle();
    expect(ports.downloads, ['mxc://example.invalid/voice']);
    scope.dispose();
  });

  test(
    'surface changes abort stalled work and resume existing scopes',
    () async {
      final events = [_voice(room, 'resume')];
      ports.gate = Completer<void>();
      final scope = prefetcher.attach(roomIds: {room.id}, events: () => events);
      await _settle();
      final cancellation = ports.cancellations.values.single;
      ports
        ..surfaceActive = false
        ..surfaceGeneration += 1;
      MediaPrefetcher.surfaceChanged();
      await _settle();
      expect(cancellation.valid, isFalse);
      expect(prefetcher.runningCount, 0);
      expect(ports.stored, isEmpty);
      ports
        ..gate = null
        ..surfaceActive = true
        ..surfaceGeneration += 1;
      MediaPrefetcher.surfaceChanged();
      await _settle();
      expect(ports.stored.keys, ['mxc://example.invalid/resume']);
      expect(ports.downloads, hasLength(2));
      scope.dispose();
    },
  );

  test(
    'a cache clear during transfer cannot repopulate cleared media',
    () async {
      final database = _GenerationDatabase();
      final guardedClient = Client(
        'cache generation fixture',
        database: database,
      );
      final guardedRoom = Room(
        id: '!guarded:example.invalid',
        client: guardedClient,
      )..partial = false;
      final guardedPorts = _Ports()..gate = Completer<void>();
      final guardedPrefetcher = MediaPrefetcher.test(
        guardedClient,
        guardedPorts,
      );
      final events = [_voice(guardedRoom, 'old-generation')];
      final scope = guardedPrefetcher.attach(
        roomIds: {guardedRoom.id},
        events: () => events,
      );
      await _settle();
      expect(guardedPorts.downloads, hasLength(1));
      database.mediaCacheGeneration++;
      guardedPorts.gate!.complete();
      await _settle();
      expect(guardedPorts.stored, isEmpty);
      expect(guardedPorts.cancellations.values.single.valid, isFalse);
      scope.dispose();
      MediaPrefetcher.closeFor(guardedClient);
    },
  );

  for (final phase in ['network', 'state', 'download']) {
    test(
      'clear during $phase waits for new activity before prefetch',
      () async {
        final held = Completer<void>();
        switch (phase) {
          case 'network':
            ports.networkGate = held;
          case 'state':
            ports.preloadGate = held;
          case 'download':
            ports.gate = held;
        }
        ports.preloadable[r'$clear'] = null;
        final events = [_round(room, 'clear')];
        final scope = prefetcher.attach(
          roomIds: {room.id},
          events: () => events,
        );
        scope.noteBuilt(0);
        await _settle();
        final before = ports.downloads.length;
        expect(before, phase == 'download' ? 1 : 0);
        // Also revoke an already scheduled resume and a pending scroll timer.
        MediaPrefetcher.surfaceChanged();
        scope.noteBuilt(0);
        MediaPrefetcher.cacheCleared(client.database);
        ports
          ..networkGate = null
          ..preloadGate = null
          ..gate = null;
        held.complete();
        await _settle();
        expect(ports.downloads, hasLength(before));
        expect(ports.stored, isEmpty);
        expect(prefetcher.queuedCount, 0);
        expect(prefetcher.runningCount, 0);
        scope.noteBuilt(0);
        await _settle();
        expect(ports.downloads, hasLength(before + 1));
        expect(ports.stored.keys, ['mxc://example.invalid/clear']);
        scope.dispose();
      },
    );
  }

  test('network classifier blocks unknown transports under Wi-Fi only', () {
    for (final networks in [
      <ConnectivityResult>[],
      [ConnectivityResult.none],
      [ConnectivityResult.mobile],
      [ConnectivityResult.vpn],
      [ConnectivityResult.wifi, ConnectivityResult.mobile],
    ]) {
      expect(
        mediaPrefetchNetwork(networks, wifiOnly: true),
        MediaPrefetchNetwork.blocked,
      );
    }
    expect(
      mediaPrefetchNetwork([ConnectivityResult.wifi], wifiOnly: true),
      MediaPrefetchNetwork.wifiOrEthernet,
    );
    expect(
      mediaPrefetchNetwork([ConnectivityResult.ethernet], wifiOnly: true),
      MediaPrefetchNetwork.wifiOrEthernet,
    );
    expect(
      mediaPrefetchNetwork([ConnectivityResult.vpn], wifiOnly: false),
      MediaPrefetchNetwork.cellularOrUnknown,
    );
    expect(
      mediaPrefetchNetwork([ConnectivityResult.mobile], wifiOnly: false),
      MediaPrefetchNetwork.cellularOrUnknown,
    );
    expect(
      mediaPrefetchNetwork([ConnectivityResult.none], wifiOnly: false),
      MediaPrefetchNetwork.blocked,
    );
  });

  test(
    'a long continuous scroll retains only a bounded recent window',
    () async {
      final events = [for (var i = 0; i < 1000; i++) _voice(room, 'fling$i')];
      final scope = prefetcher.attach(roomIds: {room.id}, events: () => events);
      await _settle();
      ports.downloads.clear();
      for (var i = 0; i <= 900; i++) {
        scope.noteBuilt(i);
      }
      for (var i = 0; i < 5; i++) {
        await _settle();
      }
      expect(
        ports.downloads,
        hasLength(
          MediaPrefetcher.maxBuiltRange + 2 * MediaPrefetcher.windowMargin + 1,
        ),
      );
      expect(
        ports.downloads,
        isNot(contains('mxc://example.invalid/fling100')),
      );
      expect(ports.downloads, contains('mxc://example.invalid/fling900'));
      scope.dispose();
    },
  );

  test('visible scroll work overtakes the initial offscreen backlog', () async {
    final events = [for (var i = 0; i < 100; i++) _voice(room, 'priority$i')];
    ports.gate = Completer<void>();
    final scope = prefetcher.attach(roomIds: {room.id}, events: () => events);
    await _settle();
    expect(ports.downloads, hasLength(2));
    scope.noteBuilt(80);
    await _settle();
    ports.gate!.complete();
    await _settle();
    expect(ports.downloads[2], 'mxc://example.invalid/priority80');
    scope.dispose();
  });

  test(
    'privacy generation change during state preload cannot enqueue old work',
    () async {
      ports.preloadGate = Completer<void>();
      ports.preloadable[r'$slow-round'] = null;
      final events = [_round(room, 'slow-round')];
      final scope = prefetcher.attach(roomIds: {room.id}, events: () => events);
      await _settle();
      expect(ports.preloadCalls, hasLength(1));
      // Lock and unlock while the state read is pending: active=true alone
      // must not bring the old request back to life.
      ports.surfaceGeneration++;
      ports.preloadGate!.complete();
      await _settle();
      expect(prefetcher.queuedCount, 0);
      expect(ports.downloads, isEmpty);
      scope.dispose();
    },
  );

  test('repeated flushes coalesce a pending state preload', () async {
    ports.preloadGate = Completer<void>();
    ports.preloadable[r'$slow-round'] = null;
    final events = [_round(room, 'slow-round')];
    final scope = prefetcher.attach(roomIds: {room.id}, events: () => events);
    await _settle();
    for (var i = 0; i < 5; i++) {
      scope.noteBuilt(0);
      scope.refresh();
      await _settle();
    }
    expect(ports.preloadCalls, hasLength(1));
    ports.preloadGate!.complete();
    await _settle();
    expect(ports.downloads, ['mxc://example.invalid/slow-round']);
    scope.dispose();
  });

  test('arrival bursts keep the prefetch queue bounded', () async {
    ports.gate = Completer<void>();
    final scope = prefetcher.attach(roomIds: {room.id}, events: () => []);
    await _settle();
    for (var i = 0; i < 1000; i++) {
      client.onTimelineEvent.add(_voice(room, 'burst$i'));
    }
    await _settle();
    expect(prefetcher.runningCount, MediaPrefetcher.maxConcurrent);
    expect(prefetcher.queuedCount, MediaPrefetcher.maxQueuedJobs);
    scope.dispose();
    await _settle();
    expect(ports.downloads, hasLength(2));
  });

  test('duplicates by mxc download once across events and scopes', () async {
    final events = [
      _voice(room, 'a', mxc: 'mxc://example.invalid/same'),
      _voice(room, 'b', mxc: 'mxc://example.invalid/same'),
    ];
    ports.gate = Completer<void>();
    final first = prefetcher.attach(roomIds: {room.id}, events: () => events);
    final second = prefetcher.attach(roomIds: {room.id}, events: () => events);
    await _settle();
    expect(ports.downloads, ['mxc://example.invalid/same']);
    expect(
      MediaPrefetcher.inflight(Uri.parse('mxc://example.invalid/same')),
      isNotNull,
    );
    // One owner leaving does not cancel the shared download.
    first.dispose();
    ports.gate!.complete();
    await _settle();
    expect(ports.stored.keys, ['mxc://example.invalid/same']);
    expect(
      MediaPrefetcher.inflight(Uri.parse('mxc://example.invalid/same')),
      isNull,
    );
    second.dispose();
  });

  test('disposing the scope aborts the download and stores nothing', () async {
    final events = [for (var i = 0; i < 4; i++) _voice(room, 'd$i')];
    ports.gate = Completer<void>();
    final scope = prefetcher.attach(roomIds: {room.id}, events: () => events);
    await _settle();
    expect(ports.downloads.length, 2);
    final cancellation = ports.cancellations.values.first;
    scope.dispose();
    await _settle();
    expect(cancellation.valid, isFalse);
    expect(prefetcher.queuedCount, 0);
    expect(prefetcher.runningCount, 0);
    expect(ports.stored, isEmpty);
    expect(ports.downloads.length, 2);
  });

  test('privacy lock aborts in-flight work and drops the queue', () async {
    final events = [for (var i = 0; i < 6; i++) _voice(room, 'l$i')];
    ports.gate = Completer<void>();
    final scope = prefetcher.attach(roomIds: {room.id}, events: () => events);
    await _settle();
    expect(ports.downloads.length, 2);
    ports
      ..surfaceGeneration += 1
      ..surfaceActive = false;
    ports.gate!.complete();
    await _settle();
    expect(ports.cancellations.values.every((c) => !c.valid), isTrue);
    expect(ports.stored, isEmpty);
    expect(ports.downloads.length, 2);
    expect(prefetcher.queuedCount, 0);
    scope.dispose();
  });

  test('disappearing messages and chats are never prefetched', () async {
    final events = [
      _voice(
        room,
        'timed',
        extra: {
          beeperDisappearingTimerKey: {'type': 'after_read', 'timer': 60000},
        },
      ),
      _voice(room, 'garbled', extra: {beeperDisappearingTimerKey: 'soon'}),
      _voice(
        room,
        'off',
        extra: {beeperDisappearingTimerKey: <String, dynamic>{}},
      ),
    ];
    var scope = prefetcher.attach(roomIds: {room.id}, events: () => events);
    await _settle();
    expect(ports.downloads, ['mxc://example.invalid/off']);
    scope.dispose();

    // The chat's own setting (mautrix bridgev2 room state) blocks every
    // message in it; a malformed value fails closed.
    for (final content in <Map<String, dynamic>>[
      {'type': 'after_send', 'timer': 3600000},
      {'type': 7},
    ]) {
      final timedRoom = Room(id: '!timed:example.invalid', client: client)
        ..partial = false
        ..setState(
          StrippedStateEvent(
            type: beeperDisappearingTimerKey,
            content: content,
            senderId: '@bridge:example.invalid',
            stateKey: '',
          ),
        );
      final timed = [_voice(timedRoom, 'in-${content['type']}')];
      scope = prefetcher.attach(roomIds: {timedRoom.id}, events: () => timed);
      scope.noteBuilt(0);
      await _settle();
      expect(ports.downloads, ['mxc://example.invalid/off']);
      expect(ports.authorized, isNot(contains(r'$in-after_send:false')));
      scope.dispose();
    }

    // A chat whose state is not loaded (never opened in this session) may
    // have a timer the SDK has not read: nothing is fetched from it.
    final unloaded = Room(id: '!unloaded:example.invalid', client: client);
    final hidden = [_voice(unloaded, 'unloaded')];
    scope = prefetcher.attach(roomIds: {unloaded.id}, events: () => hidden);
    scope.noteBuilt(0);
    await _settle();
    expect(ports.downloads, ['mxc://example.invalid/off']);
    scope.dispose();
  });

  test('production attachment gate denies when none is installed', () async {
    final ports = ClientMediaPrefetchPorts(client);
    final event = _voice(room, 'gate');
    expect(client.authorizeAttachmentAccess, isNull);
    await expectLater(
      ports.authorize(event, false),
      throwsA(isA<MediaPrefetchAborted>()),
    );
    final seen = <String>[];
    client.authorizeAttachmentAccess = (event, thumbnail) async {
      seen.add('${event.eventId}:$thumbnail');
    };
    await ports.authorize(event, true);
    expect(seen, [r'$gate:true']);
  });

  test(
    'scanner media never starts automatic transfers; cached play works',
    () async {
      client.contentScannerConfig = MatrixContentScannerConfig(
        downloadUri: Uri.parse('https://scanner.invalid/download/'),
        downloadThumbnailUri: Uri.parse('https://scanner.invalid/thumbnail/'),
        downloadEncryptedUri: Uri.parse(
          'https://scanner.invalid/download_encrypted',
        ),
      );
      final ports = ClientMediaPrefetchPorts(client);
      expect(await ports.networkPolicy(), MediaPrefetchNetwork.blocked);
      expect(await ports.networkAllowed(), isFalse);
      final event = _voice(room, 'scanner');
      final cancellation = MediaPrefetchCancellation(() => true);
      expect(
        await ports.download(
          event,
          event.attachmentMxcUrl!,
          thumbnail: false,
          maxBytes: 1024,
          cancellation: cancellation,
        ),
        isNull,
      );
      expect(requests, isEmpty);
      expect(cancellation.receivedBytes, 0);
      final bytes = Uint8List.fromList([1, 2, 3]);
      (client.database as _Database).files[event.attachmentMxcUrl.toString()] =
          bytes;
      final cached = await event.downloadAndDecryptAttachment(
        fromLocalStoreOnly: true,
      );
      expect(cached.bytes, bytes);
      expect(requests, isEmpty);
    },
  );

  test('backgrounded app does not start work', () async {
    ports.surfaceActive = false;
    final events = [_voice(room, 'bg')];
    final scope = prefetcher.attach(roomIds: {room.id}, events: () => events);
    await _settle();
    expect(ports.downloads, isEmpty);
    scope.dispose();
  });

  test('setting off means no work at all', () async {
    ports.enabled = false;
    final events = [_voice(room, 'off'), _round(room, 'r-off')];
    final scope = prefetcher.attach(roomIds: {room.id}, events: () => events);
    scope.noteBuilt(0);
    await _settle();
    expect(ports.downloads, isEmpty);
    expect(ports.authorized, isEmpty);
    expect(ports.preloadCalls, isEmpty);
    scope.dispose();
  });

  test('Wi-Fi-only policy blocks downloads on other networks', () async {
    ports.network = false;
    final events = [_voice(room, 'cell')];
    final scope = prefetcher.attach(roomIds: {room.id}, events: () => events);
    await _settle();
    expect(ports.downloads, isEmpty);
    scope.dispose();
  });

  test(
    'rounds need a loaded, unexpired media state; thumbnails first',
    () async {
      final events = [
        _round(room, 'ok', thumbnailSize: 300),
        _round(room, 'expired'),
        _round(room, 'unknown'),
        _round(room, 'huge-thumb', thumbnailSize: 3 * _mb),
      ];
      ports.preloadable
        ..[r'$ok'] =
            null // known absence of reverse state
        ..[r'$expired'] = {'expired': true}
        ..[r'$huge-thumb'] = {'expired': false};
      final scope = prefetcher.attach(roomIds: {room.id}, events: () => events);
      await _settle();
      expect(ports.preloadCalls.single.toSet(), {
        r'$ok',
        r'$expired',
        r'$unknown',
        r'$huge-thumb',
      });
      expect(ports.downloads, [
        'mxc://example.invalid/ok-thumb',
        'mxc://example.invalid/ok',
        'mxc://example.invalid/huge-thumb',
      ]);
      expect(
        ports.maxBytes['mxc://example.invalid/ok-thumb'],
        MediaPrefetcher.maxThumbnailBytes,
      );
      scope.dispose();
    },
  );

  group('photo and video thumbnails', () {
    test('only separate thumbnails, never an original', () async {
      final events = [
        _photo(room, 'photo'),
        _photo(room, 'bare', thumbnailSize: null),
        // The SDK shows the original of a photo smaller than its thumbnail.
        _photo(room, 'tiny', size: 1000),
        _photo(room, 'video', type: MessageTypes.Video, size: 90 * _mb),
      ];
      final scope = prefetcher.attach(roomIds: {room.id}, events: () => events);
      await _settle();
      expect(ports.downloads, [_thumb('photo'), _thumb('video')]);
      expect(ports.authorized, [r'$photo:true', r'$video:true']);
      expect(ports.stored.keys, ports.downloads);
      scope.dispose();
    });

    test('the newest ones, then the rows beyond the built range', () async {
      final events = [for (var i = 0; i < 80; i++) _photo(room, 'p$i')];
      final scope = prefetcher.attach(roomIds: {room.id}, events: () => events);
      await _settle();
      expect(ports.downloads, [
        for (var i = 0; i < MediaPrefetcher.initialCount; i++) _thumb('p$i'),
      ]);
      ports.downloads.clear();
      scope
        ..noteBuilt(40)
        ..noteBuilt(44);
      await _settle();
      await _settle();
      // Built rows load themselves; nearest first, older before newer.
      expect(ports.downloads, [
        for (var step = 1; step <= MediaPrefetcher.pictureMargin; step++) ...[
          _thumb('p${44 + step}'),
          _thumb('p${40 - step}'),
        ],
      ]);
      scope.dispose();
    });

    test('voice notes go first and always find a free worker', () async {
      ports.gate = Completer<void>();
      final events = [
        for (var i = 0; i < 5; i++) _photo(room, 'p$i'),
        _voice(room, 'old-voice'),
      ];
      final scope = prefetcher.attach(roomIds: {room.id}, events: () => events);
      await _settle();
      expect(ports.downloads, [
        'mxc://example.invalid/old-voice',
        _thumb('p0'),
      ]);
      scope.dispose();
      await _settle();

      ports.downloads.clear();
      final photos = events.sublist(0, 5);
      final next = prefetcher.attach(roomIds: {room.id}, events: () => photos);
      await _settle();
      expect(ports.downloads, [_thumb('p0')], reason: 'one photo at a time');
      client.onTimelineEvent.add(_voice(room, 'new-voice'));
      await _settle();
      expect(ports.downloads.last, 'mxc://example.invalid/new-voice');
      ports.gate!.complete();
      await _settle();
      expect(ports.downloads, hasLength(6));
      expect(ports.maxActive, MediaPrefetcher.maxConcurrent);
      next.dispose();
    });

    test('photos leave half of the budget to voice notes', () async {
      final events = [
        for (var i = 0; i < 40; i++) _photo(room, 'b$i', thumbnailSize: _mb),
      ];
      final scope = prefetcher.attach(roomIds: {room.id}, events: () => events);
      await _settle();
      scope.noteBuilt(15);
      await _settle();
      await _settle();
      expect(scope.spentBytes, MediaPrefetcher.scopeBudgetBytes ~/ 2);
      client.onTimelineEvent.add(_voice(room, 'voice', size: 7 * _mb));
      await _settle();
      expect(ports.stored, contains('mxc://example.invalid/voice'));
      scope.dispose();
    });

    test('cellular keeps to small thumbnails and a short window', () async {
      ports.cellular = true;
      final events = [
        _photo(room, 'large', thumbnailSize: 200 * 1024),
        for (var i = 1; i < 40; i++) _photo(room, 'c$i'),
      ];
      final scope = prefetcher.attach(roomIds: {room.id}, events: () => events);
      await _settle();
      expect(ports.downloads, isNot(contains(_thumb('large'))));
      ports.downloads.clear();
      scope.noteBuilt(20);
      await _settle();
      expect(ports.downloads.toSet(), {
        for (final i in [17, 18, 19, 21, 22, 23]) _thumb('c$i'),
      });
      expect(ports.maxActive, 1);
      scope.dispose();
    });

    test('protected, view-once and disappearing media stay away', () async {
      final timed = Room(id: '!timed:example.invalid', client: client)
        ..partial = false
        ..setState(
          StrippedStateEvent(
            type: beeperDisappearingTimerKey,
            content: {'type': 'after_send', 'timer': 3600000},
            senderId: '@bridge:example.invalid',
            stateKey: '',
          ),
        );
      final events = [
        _photo(room, 'limited', extra: {'com.beeper.view_once': true}),
        _photo(
          room,
          'raven',
          extra: {
            instagramRavenKey: {'version': 1, 'view_mode': 0},
          },
        ),
        _photo(room, 'protected', extra: {'protected_content': true}),
        _photo(
          room,
          'timer',
          extra: {
            beeperDisappearingTimerKey: {'type': 'after_read', 'timer': 60000},
          },
        ),
        _photo(timed, 'timed'),
        _photo(room, 'plain'),
      ];
      final scope = prefetcher.attach(
        roomIds: {room.id, timed.id},
        events: () => events,
      );
      await _settle();
      expect(ports.downloads, [_thumb('plain')]);
      scope.dispose();
    });

    test('Data saver keeps them off mobile data', () async {
      SharedPreferences.setMockInitialValues({});
      await AppSettings.init(loadWebConfigFile: false);
      final production = ClientMediaPrefetchPorts(client);
      const wifi = MediaPrefetchNetwork.wifiOrEthernet;
      const cellular = MediaPrefetchNetwork.cellularOrUnknown;
      expect(production.picturesAllowed(wifi), isTrue);
      expect(production.picturesAllowed(cellular), isFalse);
      await AppSettings.personalDataSaver.setItem(false);
      expect(production.picturesAllowed(cellular), isTrue);
      await AppSettings.showThumbnailsInTimeline.setItem(false);
      expect(production.picturesAllowed(wifi), isFalse);

      ports.pictures = false;
      final events = [_photo(room, 'saved'), _voice(room, 'voice')];
      final scope = prefetcher.attach(roomIds: {room.id}, events: () => events);
      await _settle();
      expect(ports.downloads, ['mxc://example.invalid/voice']);
      scope.dispose();
    });

    test('a photo on screen is not downloaded beside its row', () async {
      final leave = MediaInflight.enterScreen(Uri.parse(_thumb('seen')));
      final events = [_photo(room, 'seen')];
      var scope = prefetcher.attach(roomIds: {room.id}, events: () => events);
      await _settle();
      expect(ports.downloads, isEmpty);
      scope.dispose();
      leave();
      leave();
      scope = prefetcher.attach(roomIds: {room.id}, events: () => events);
      await _settle();
      expect(ports.downloads, [_thumb('seen')]);
      scope.dispose();
    });

    test('a row can take over a running prefetch', () async {
      ports.gate = Completer<void>();
      final events = [_photo(room, 'slow')];
      final scope = prefetcher.attach(roomIds: {room.id}, events: () => events);
      await _settle();
      final uri = Uri.parse(_thumb('slow'));
      expect(MediaInflight.contains(uri), isTrue);
      MediaInflight.takeOver(uri);
      await _settle();
      expect(MediaInflight.contains(uri), isFalse);
      expect(ports.cancellations.values.single.valid, isFalse);
      expect(ports.stored, isEmpty);
      scope.dispose();
    });

    for (final end in ['lock', 'logout']) {
      test('a $end stops them and stores nothing', () async {
        ports.gate = Completer<void>();
        final events = [for (var i = 0; i < 4; i++) _photo(room, 'l$i')];
        final scope = prefetcher.attach(
          roomIds: {room.id},
          events: () => events,
        );
        await _settle();
        expect(ports.downloads, hasLength(1));
        if (end == 'lock') {
          ports
            ..surfaceActive = false
            ..surfaceGeneration += 1;
          MediaPrefetcher.surfaceChanged();
        } else {
          MediaPrefetcher.closeFor(client);
        }
        await _settle();
        expect(ports.cancellations.values.single.valid, isFalse);
        expect(prefetcher.queuedCount, 0);
        expect(prefetcher.runningCount, 0);
        expect(ports.downloads, hasLength(1));
        expect(ports.stored, isEmpty);
        scope.dispose();
      });
    }
  });

  test('new arrivals in attached rooms are fetched first', () async {
    final events = <Event>[];
    final scope = prefetcher.attach(roomIds: {room.id}, events: () => events);
    await _settle();
    final other = Room(id: '!other:example.invalid', client: client);
    client.onTimelineEvent.add(_voice(other, 'elsewhere'));
    client.onTimelineEvent.add(_voice(room, 'arrived'));
    await _settle();
    expect(ports.downloads, ['mxc://example.invalid/arrived']);
    scope.dispose();
  });

  test('oversize download result is not stored', () async {
    ports.returnExtra = MediaPrefetcher.maxItemBytes;
    final events = [_voice(room, 'liar', size: 1000)];
    final scope = prefetcher.attach(roomIds: {room.id}, events: () => events);
    await _settle();
    expect(ports.downloads.length, 1);
    expect(ports.stored, isEmpty);
    scope.dispose();
  });

  group('readBoundedBody', () {
    test('returns ciphertext unchanged', () async {
      final bytes = await readBoundedBody(
        http.StreamedResponse(
          Stream.fromIterable([
            [1, 2],
            [3],
          ]),
          200,
        ),
        maxBytes: 3,
        cancellation: MediaPrefetchCancellation(() => true),
      );
      expect(bytes, [1, 2, 3]);
    });

    test('rejects errors, declared and streamed oversize', () async {
      Future<Uint8List?> read(http.StreamedResponse response) =>
          readBoundedBody(
            response,
            maxBytes: 3,
            cancellation: MediaPrefetchCancellation(() => true),
          );
      expect(await read(http.StreamedResponse(Stream.value([1]), 404)), isNull);
      expect(
        await read(
          http.StreamedResponse(Stream.value([1]), 200, contentLength: 4),
        ),
        isNull,
      );
      expect(
        await read(
          http.StreamedResponse(
            Stream.fromIterable([
              [1, 2],
              [3, 4],
            ]),
            200,
          ),
        ),
        isNull,
      );
    });

    test('counts bytes discarded after an oversized response', () async {
      final cancellation = MediaPrefetchCancellation(() => true);
      final bytes = await readBoundedBody(
        http.StreamedResponse(
          Stream.fromIterable([
            [1, 2],
            [3, 4],
          ]),
          200,
        ),
        maxBytes: 3,
        cancellation: cancellation,
      );
      expect(bytes, isNull);
      expect(cancellation.receivedBytes, 4);
    });

    test('cancellation and idle timeout abort the stream', () async {
      final controller = StreamController<List<int>>();
      final cancellation = MediaPrefetchCancellation(() => true);
      final pending = readBoundedBody(
        http.StreamedResponse(controller.stream, 200),
        maxBytes: 10,
        cancellation: cancellation,
      );
      controller.add([1]);
      await _settle();
      cancellation.cancel();
      expect(await pending, isNull);
      await controller.close();

      final stalled = StreamController<List<int>>();
      final idle = MediaPrefetchCancellation(() => true);
      expect(
        await readBoundedBody(
          http.StreamedResponse(stalled.stream, 200),
          maxBytes: 10,
          cancellation: idle,
          idleTimeout: const Duration(milliseconds: 10),
        ),
        isNull,
      );
      expect(idle.valid, isFalse);
      await stalled.close();
    });
  });

  test('production download sends only an authenticated media GET and '
      'stores the ciphertext the SDK would cache', () async {
    final seen = <http.BaseRequest>[];
    final ciphertext = utf8.encode('opaque-ciphertext');
    final database = _Database();
    final networkClient = Client(
      'prefetch network fixture',
      database: database,
      httpClient: MockClient((request) async {
        seen.add(request);
        if (request.url.path == '/_matrix/client/versions') {
          return http.Response(
            jsonEncode({
              'versions': ['v1.11'],
            }),
            200,
          );
        }
        return http.Response.bytes(ciphertext, 200);
      }),
    );
    networkClient
      ..homeserver = Uri.parse('https://hs.example.invalid')
      ..accessToken = 'fixture-token';
    final networkRoom = Room(id: '!room:example.invalid', client: networkClient)
      ..partial = false;
    final ports = _NetworkPorts(networkClient);
    final networkPrefetcher = MediaPrefetcher.test(networkClient, ports);
    final events = [_voice(networkRoom, 'net', size: ciphertext.length)];
    final scope = networkPrefetcher.attach(
      roomIds: {networkRoom.id},
      events: () => events,
    );
    for (var i = 0; i < 20 && database.stored.isEmpty; i++) {
      await _settle();
    }
    expect(database.files['mxc://example.invalid/net'], ciphertext);
    final media = seen.where((r) => r.url.path.contains('/media/')).single;
    expect(media.method, 'GET');
    expect(
      media.url.path,
      '/_matrix/client/v1/media/download/example.invalid/net',
    );
    expect(media.headers['authorization'], 'Bearer fixture-token');
    expect(
      seen.every(
        (r) =>
            r.method == 'GET' &&
            !r.url.path.contains('/receipt') &&
            !r.url.path.contains('/read_markers') &&
            !r.url.path.contains('/send/'),
      ),
      isTrue,
    );
    scope.dispose();
    MediaPrefetcher.closeFor(networkClient);
  });

  group('play paths', () {
    test('round loader waits for an in-flight prefetch first', () async {
      final event = _round(room, 'await');
      final prefetch = Completer<void>();
      MediaInflight.track(event.attachmentMxcUrl!, prefetch.future);
      var downloads = 0;
      final loader = RoundMediaLoader(
        download:
            (event, {required cacheAttachment, onDownloadProgress}) async {
              downloads++;
              throw const RoundMediaUnavailable('fixture');
            },
      );
      final load = loader.load(event);
      await _settle();
      expect(downloads, 0);
      prefetch.complete();
      await expectLater(load, throwsA(isA<RoundMediaUnavailable>()));
      expect(downloads, 1);
    });

    test('round thumbnails are read from the encrypted cache', () async {
      final database = _Database();
      final cachedClient = Client(
        'thumbnail cache fixture',
        database: database,
        httpClient: MockClient(
          (request) async => throw StateError('thumbnail hit the network'),
        ),
      );
      final cachedRoom = Room(id: '!room:example.invalid', client: cachedClient)
        ..partial = false;
      final thumbnail = Uint8List.fromList([7, 7, 7]);
      database.files['mxc://example.invalid/cached-thumb'] = thumbnail;
      final bytes = await RoundMediaLoader().thumbnail(
        _round(cachedRoom, 'cached', thumbnailSize: thumbnail.length),
      );
      expect(bytes, thumbnail);
    });
  });
}

class _NetworkPorts extends ClientMediaPrefetchPorts {
  _NetworkPorts(super.client);
  @override
  bool get enabled => true;
  @override
  Future<bool> networkAllowed() async => true;
  @override
  Future<MediaPrefetchNetwork> networkPolicy() async =>
      MediaPrefetchNetwork.wifiOrEthernet;
  @override
  bool picturesAllowed(MediaPrefetchNetwork network) => true;
  @override
  bool get surfaceActive => true;
  @override
  int get surfaceGeneration => 0;
  @override
  Future<void> authorize(Event event, bool thumbnail) async {}
  @override
  Future<bool> isCached(Uri mxc) async =>
      await client.database.getFile(mxc) != null;
}
