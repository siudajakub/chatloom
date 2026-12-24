// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:convert';
import 'dart:io';
import 'package:http/http.dart' as http;
import 'health.dart';

/// Tells the push gateway on this host that the daemon loop turns, and which
/// problems last. The phone reads both there, so an outage is noticed while
/// the worker cannot publish anything itself. Best effort: a lost ping is
/// replaced by the next one.
class HealthPing {
  static const interval = Duration(seconds: 60);
  final Uri url;
  final String token;
  final Duration timeout;
  final http.Client Function() clientFactory;
  final DateTime Function() clock;
  DateTime? _sentAt;
  bool _busy = false;
  bool _failed = false;

  /// [relayUrl] is the validated loopback URL of the reminder relay: same
  /// gateway, same credential.
  HealthPing({
    required Uri relayUrl,
    required this.token,
    this.timeout = const Duration(seconds: 5),
    http.Client Function()? clientFactory,
    DateTime Function()? clock,
  }) : url = relayUrl.replace(path: '/internal/health'),
       clientFactory = clientFactory ?? http.Client.new,
       clock = clock ?? DateTime.now;

  /// Never throws; at most one request at a time and per [interval].
  Future<void> sendIfDue(List<WorkerIssue> issues) async {
    final now = clock();
    final sent = _sentAt;
    if (_busy ||
        (sent != null &&
            !now.isBefore(sent) &&
            now.difference(sent) < interval)) {
      return;
    }
    _busy = true;
    _sentAt = now;
    final client = clientFactory();
    var ok = false;
    try {
      final request = http.Request('POST', url)
        ..followRedirects = false
        ..headers['Authorization'] = 'Bearer $token'
        ..headers['Content-Type'] = 'application/json'
        ..body = jsonEncode({
          'v': 1,
          'issues': [
            for (final issue in issues)
              {
                'code': issue.code,
                'since': issue.since.millisecondsSinceEpoch ~/ 1000,
              },
          ],
        });
      final response = await client.send(request).timeout(timeout);
      await response.stream.drain<void>().timeout(timeout);
      ok = response.statusCode == 200;
    } catch (_) {
      // Reported below.
    } finally {
      client.close();
      _busy = false;
    }
    if (ok == _failed) {
      _failed = !ok;
      stderr.writeln('Health ping ${ok ? 'accepted' : 'deferred'}');
    }
  }
}
