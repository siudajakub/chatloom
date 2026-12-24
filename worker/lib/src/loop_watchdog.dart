// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';
import 'dart:io';
import 'dart:isolate';

/// Ends the process when the daemon loop stops turning, so that systemd
/// starts it again (`Restart=on-failure`).
///
/// It runs in its own isolate: neither an await that never completes nor a
/// blocking native call (SQLite) in the main isolate stops it. It cannot
/// help when the whole process is stopped, waits in the kernel
/// (uninterruptible I/O), or blocks where the VM cannot reach a safepoint.
///
/// It is never stopped: it ends with the main isolate, and until then also
/// covers a hung shutdown.
class LoopWatchdog {
  static const limit = Duration(minutes: 10);
  static const interval = Duration(seconds: 30);
  static const stalledExitCode = 70;

  final SendPort _port;
  final _sinceBeat = Stopwatch();
  LoopWatchdog._(this._port);

  static Future<LoopWatchdog> start({
    Duration limit = LoopWatchdog.limit,
    Duration interval = LoopWatchdog.interval,
  }) async {
    final ready = ReceivePort();
    await Isolate.spawn(_watch, (
      ready.sendPort,
      limit,
      interval,
    ), debugName: 'loop-watchdog');
    return LoopWatchdog._(await ready.first as SendPort);
  }

  /// A completed loop turn, or progress within a long one.
  void beat() {
    if (_sinceBeat.isRunning && _sinceBeat.elapsedMilliseconds < 100) return;
    _sinceBeat
      ..reset()
      ..start();
    _port.send(null);
  }

  static void _watch((SendPort, Duration, Duration) setup) {
    final (ready, limit, interval) = setup;
    final beats = ReceivePort();
    // Ticks, not wall time: a paused machine or process does not count.
    var silent = 0;
    beats.listen((_) => silent = 0);
    ready.send(beats.sendPort);
    Timer.periodic(interval, (timer) async {
      if (interval * ++silent < limit) return;
      timer.cancel();
      stderr.writeln('Worker stopped: loop_stalled');
      try {
        await stderr.flush().timeout(const Duration(seconds: 2));
      } catch (_) {
        // Exiting matters more than the line.
      }
      exit(stalledExitCode);
    });
  }
}
