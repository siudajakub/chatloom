// SPDX-License-Identifier: AGPL-3.0-or-later
import 'package:flutter/services.dart';

/// A paired watch that has ChatLoom installed.
class WatchNode {
  final String id;
  final String name;

  /// Connected right now.
  final bool nearby;
  const WatchNode({required this.id, required this.name, this.nearby = false});

  @override
  String toString() => 'WatchNode(redacted)';
}

typedef WatchRequestHandler =
    Future<String> Function(String nodeId, String json);

/// The phone's link to its watches. Tests use a fake.
abstract interface class WatchTransport {
  void listen(WatchRequestHandler handler);

  /// Requests that arrived before this call are delivered now.
  Future<void> ready();
  Future<List<WatchNode>> nodes();

  /// Replaces the inbox every watch gets. [urgent] wakes the watch for it;
  /// otherwise it may arrive up to half an hour later.
  Future<void> publishInbox(String json, {required bool urgent});
  Future<void> event(String json, Iterable<String> nodeIds);

  /// Every file a watch has asked for so far stays on the phone, also one
  /// that is on its way.
  Future<void> revokeMedia();

  /// Completes when the native side has read the file completely.
  Future<void> sendFile(String nodeId, String requestId, String path);
  Future<Uint8List> shrinkImage(
    Uint8List bytes, {
    required int maxPx,
    required int maxBytes,
  });
}

/// The Android side (`android/…/wear/`), over the Wearable Data Layer.
class ChannelWatchTransport implements WatchTransport {
  static const _channel = MethodChannel('pl.personal.chat/wear');
  const ChannelWatchTransport();

  @override
  void listen(WatchRequestHandler handler) =>
      _channel.setMethodCallHandler((call) async {
        if (call.method != 'request') throw MissingPluginException();
        final arguments = call.arguments;
        final node = arguments is Map ? arguments['nodeId'] : null;
        final json = arguments is Map ? arguments['json'] : null;
        return handler(node is String ? node : '', json is String ? json : '');
      });

  @override
  Future<void> ready() => _channel.invokeMethod<void>('ready');

  @override
  Future<List<WatchNode>> nodes() async => [
    for (final node
        in await _channel.invokeListMethod<Object?>('nodes') ?? const [])
      if (node is Map && node['id'] is String)
        WatchNode(
          id: node['id'] as String,
          name: node['name'] is String ? node['name'] as String : 'Watch',
          nearby: node['nearby'] == true,
        ),
  ];

  @override
  Future<void> publishInbox(String json, {required bool urgent}) => _channel
      .invokeMethod<void>('publishInbox', {'json': json, 'urgent': urgent});

  @override
  Future<void> event(String json, Iterable<String> nodeIds) => _channel
      .invokeMethod<void>('event', {'json': json, 'nodeIds': nodeIds.toList()});

  @override
  Future<void> revokeMedia() => _channel.invokeMethod<void>('revokeMedia');

  @override
  Future<void> sendFile(String nodeId, String requestId, String path) =>
      _channel.invokeMethod<void>('sendFile', {
        'nodeId': nodeId,
        'requestId': requestId,
        'path': path,
      });

  @override
  Future<Uint8List> shrinkImage(
    Uint8List bytes, {
    required int maxPx,
    required int maxBytes,
  }) async =>
      await _channel.invokeMethod<Uint8List>('shrinkImage', {
        'bytes': bytes,
        'maxPx': maxPx,
        'maxBytes': maxBytes,
      }) ??
      (throw PlatformException(code: 'image'));
}
