// SPDX-License-Identifier: AGPL-3.0-or-later
// Synthetic child process for the loop watchdog: no account, no network.
import 'dart:io';
import 'dart:isolate';
import 'package:personal_worker/src/loop_watchdog.dart';

Future<void> main(List<String> arguments) async {
  final watchdog = await LoopWatchdog.start(
    limit: const Duration(seconds: 2),
    interval: const Duration(milliseconds: 200),
  );
  switch (arguments.single) {
    case 'beating':
      // Works for longer than the limit, then ends with its own code: the
      // watchdog must not keep the process alive.
      for (var i = 0; i < 20; i++) {
        watchdog.beat();
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      exitCode = 3;
    case 'hung':
      // An await that never completes, in a process with open ports.
      await ReceivePort().first;
    case 'blocked':
      // A blocking native call freezes the whole main isolate.
      sleep(const Duration(minutes: 5));
  }
}
