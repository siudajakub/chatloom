// SPDX-License-Identifier: AGPL-3.0-or-later
// Fictional offline stand-ins for reply suggestions: no network, no worker.
import 'dart:async';

import 'package:chatloom/personal/personal_client.dart';
import 'package:chatloom/personal/suggestions/suggestion_service.dart';
import 'package:chatloom/personal/worker_readiness.dart';
import 'package:matrix/matrix.dart';
import 'package:personal_core/personal_core.dart';

import '../wear/watch_test_support.dart';

const workerKey = 'fixture-worker-key';

WorkerReadiness heartbeat({
  String? suggestions = 'ready',
  int? version = 1,
  bool healthy = true,
  bool verified = true,
  Duration age = Duration.zero,
  String deviceKey = workerKey,
}) => WorkerReadiness(
  receivedAt: DateTime.now().subtract(age),
  healthy: healthy,
  verified: verified,
  suggestions: suggestions,
  suggestionsVersion: version,
  deviceKey: deviceKey,
);

class FixtureDevice extends DeviceKeys {
  FixtureDevice(
    Client client,
    String id,
    String key, {
    this.trusted = true,
    this.shut = false,
  }) : super.fromJson({
         'user_id': client.userID,
         'device_id': id,
         'algorithms': <String>[],
         'keys': {'curve25519:$id': key, 'ed25519:$id': 'fixture-$id'},
         'signatures': <String, dynamic>{},
       }, client);
  final bool trusted;
  final bool shut;
  @override
  bool get verified => trusted && !shut;
  @override
  bool get blocked => shut;
}

class SuggestionClient extends WatchClient {
  SuggestionClient() : super(name: 'offline suggestion fixture');
  final devices = <DeviceKeys>[];
  bool encrypts = true;
  @override
  bool get encryptionEnabled => encrypts;
  @override
  Map<String, DeviceKeysList> get userDeviceKeys => {
    userID: DeviceKeysList(userID, this)
      ..deviceKeys = {for (final device in devices) device.deviceId!: device},
  };
}

/// Real replica; only the connection to the private journal is simulated.
class SuggestionPersonal extends PersonalClient {
  SuggestionPersonal(super.client, MemoryStore store)
    : super.forTesting(openStore: () async => store);
  bool fakeReady = true;
  final puts = <(String, Map<String, dynamic>)>[];
  @override
  bool get ready => fakeReady;
  @override
  Future<void> load() async {}
  @override
  Future<void> put(String key, Map<String, dynamic> value) async {
    puts.add((key, value));
    values[key] = value;
    notifyListeners();
  }

  void policy(SuggestionPolicy policy) =>
      values[suggestionPolicyEntity] = policy.toJson();
}

/// The real service with the encrypted sending replaced.
class WireSuggestions extends SuggestionService {
  WireSuggestions(super.client, {super.personal});
  final requests = <SuggestionRequest>[];
  final recipients = <DeviceKeys>[];

  /// Answers a request; none by default.
  FutureOr<void> Function(SuggestionRequest request)? onRequest;

  @override
  Future<void> deliver(DeviceKeys device, SuggestionRequest request) async {
    recipients.add(device);
    requests.add(request);
    await onRequest?.call(request);
  }

  void answer(
    SuggestionResult result, {
    String? sender,
    String? key = workerKey,
    String type = SuggestionLimits.resultType,
  }) => client.onToDeviceEvent.add(
    ToDeviceEvent(
      sender: sender ?? client.userID!,
      type: type,
      content: result.toJson(),
      encryptedContent: key == null ? null : {'sender_key': key},
    ),
  );
}

/// Suggestions without anything behind them, for the composer and the watch.
class FakeSuggestions extends SuggestionService {
  FakeSuggestions(super.client, {super.personal});
  final asks = <SuggestionAsk>[];
  int cancelled = 0;
  bool ready = true;
  List<String> texts = const ['Sure', 'Not today', 'Later?'];
  SuggestionException? failure;

  /// Holds the answer until completed.
  Completer<void>? gate;

  @override
  bool get available => ready;
  @override
  Future<List<String>> suggest(SuggestionAsk ask) async {
    asks.add(ask);
    await ask.beforeSend?.call();
    await gate?.future;
    if (failure case final failure?) throw failure;
    return texts;
  }

  @override
  void cancel(Room target) => cancelled++;
}
