// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:convert';
import 'dart:io';
import 'package:personal_worker/src/loop_watchdog.dart';
import 'package:test/test.dart';

Future<(int, String)> probe(String mode) async {
  final process = await Process.start(Platform.resolvedExecutable, [
    'run',
    'test/fixtures/loop_watchdog_probe.dart',
    mode,
  ]);
  addTearDown(() => process.kill(ProcessSignal.sigkill));
  final error = utf8.decoder.bind(process.stderr).join();
  final code = await process.exitCode.timeout(const Duration(seconds: 60));
  return (code, await error);
}

void main() {
  for (final mode in ['hung', 'blocked']) {
    test('a $mode main isolate ends the process', () async {
      final (code, error) = await probe(mode);
      expect(code, LoopWatchdog.stalledExitCode);
      expect(error, contains('Worker stopped: loop_stalled'));
    }, timeout: const Timeout(Duration(seconds: 90)));
  }

  test(
    'a turning loop runs on, and the watchdog does not outlive it',
    () async {
      final (code, error) = await probe('beating');
      expect(code, 3);
      expect(error, isNot(contains('loop_stalled')));
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );
}
