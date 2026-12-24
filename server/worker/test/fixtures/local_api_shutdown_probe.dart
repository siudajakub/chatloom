// SPDX-License-Identifier: AGPL-3.0-or-later
// Synthetic child process: the local API with the daemon's shutdown order.
// No SQLite (nor any other native library), account or credentials.
import 'dart:async';
import 'dart:io';
import 'package:personal_worker/src/engine.dart';
import 'package:personal_worker/src/local_api.dart';
import 'package:personal_worker/src/store.dart';

class FixtureStore implements WorkerStore {
  @override
  Map<String, String> checkpointsWithPrefix(String prefix) => const {};
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('unexpected store access');
}

class FixtureEngine implements WorkerEngine {
  @override
  final WorkerStore store = FixtureStore();
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('unexpected engine access');
}

Future<void> main(List<String> arguments) async {
  final api = LocalApi(
    socketPath: arguments.single,
    engine: FixtureEngine(),
    accountId: '@self:example.invalid',
    sendsEnabled: false,
    onQueued: () {},
  );
  final stopped = Completer<void>();
  final subscription = ProcessSignal.sigterm.watch().listen((_) {
    unawaited(api.close());
    if (!stopped.isCompleted) stopped.complete();
  });
  await api.start();
  stdout.writeln('listening');
  await stdout.flush();
  await stopped.future;
  await api.close();
  await subscription.cancel();
}
