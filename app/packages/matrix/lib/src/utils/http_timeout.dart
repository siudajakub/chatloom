// SPDX-FileCopyrightText: 2019-Present, 2021 Famedly GmbH
//
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:async';

import 'package:http/http.dart' as http;

http.StreamedResponse replaceStream(
  http.StreamedResponse base,
  Stream<List<int>> stream,
) => http.StreamedResponse(
  http.ByteStream(stream),
  base.statusCode,
  contentLength: base.contentLength,
  request: base.request,
  headers: base.headers,
  isRedirect: base.isRedirect,
  persistentConnection: base.persistentConnection,
  reasonPhrase: base.reasonPhrase,
);

/// Http Client that enforces a timeout on requests.
/// Timeout calculation is done in a subclass.
///
/// The timeout bounds both the wait for the response headers and every gap
/// in the response body. Without the header bound a request written to a
/// dead keep-alive socket (for example after a NAT mapping expired) waits
/// for the operating system's TCP timeout, which can be many minutes, and
/// whatever awaits it (the sync loop's key query) hangs with it.
abstract class TimeoutHttpClient extends http.BaseClient {
  TimeoutHttpClient(this.inner);

  http.Client inner;

  Duration get timeout;

  /// Request bodies above this size may legitimately take longer than
  /// [timeout] to upload, so their headers are not timed.
  static const int largeBodyBytes = 1024 * 1024;

  /// Whether the wait for the response headers of [request] is exempt from
  /// [timeout]. `/sync` has its own budget in the sync loop (an initial sync
  /// may take minutes on the server), and uploads send their body before the
  /// server can answer.
  static bool exemptsHeaderTimeout(http.BaseRequest request) {
    final path = request.url.path;
    if (path.endsWith('/sync')) return true;
    if (path.contains('/upload')) return true;
    final length = request.contentLength;
    if (length != null && length > largeBodyBytes) return true;
    return false;
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final pending = inner.send(request);
    final http.StreamedResponse response;
    if (exemptsHeaderTimeout(request)) {
      response = await pending;
    } else {
      final timeout = this.timeout;
      response = await pending.timeout(
        timeout,
        onTimeout: () {
          // The inner request cannot be aborted here, but its late answer
          // must neither raise an unhandled error nor keep its connection
          // busy: its body is discarded at once.
          unawaited(
            pending.then(
              (answer) => answer.stream.listen(null).cancel(),
              onError: (_) {},
            ),
          );
          throw TimeoutException(
            'No response headers for ${request.method} ${request.url.path}',
            timeout,
          );
        },
      );
    }
    return replaceStream(response, response.stream.timeout(timeout));
  }
}

class FixedTimeoutHttpClient extends TimeoutHttpClient {
  FixedTimeoutHttpClient(super.inner, this.timeout);
  @override
  Duration timeout;
}
