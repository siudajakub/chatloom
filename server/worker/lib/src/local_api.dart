// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:personal_core/personal_core.dart';

import 'engine.dart';
import 'journal_op_log.dart';
import 'ports.dart';

typedef _Json = Map<String, Object?>;

/// A small typed API on a Unix socket for one trusted local process (the MCP
/// gateway), so that nothing else ever opens the worker's databases.
///
/// Off unless `localApiSocket` is configured. HTTP/1.1, `POST /v1/<op>` with
/// a JSON object. Every request that is read gets HTTP 200 and an envelope:
/// `{"ok":true,"result":…}` or `{"ok":false,"error":"<code>"}`; a code never
/// carries content, ids or exception text.
///
/// Reads are answered at once by bounded store queries. Writes are queued and
/// executed by the daemon loop ([drain]) as ordinary [PersonalOperation]s, so
/// devices receive them exactly like another device's change. No handler
/// touches the Matrix client, crypto, the network or files.
class LocalApi {
  static const version = 1;
  static const capabilities = [
    'status',
    'organization',
    'people',
    'networks',
    'conversation',
    'transcripts',
    'transcript',
    'summaries',
    'reminders',
    'scheduled',
    ..._writes,
  ];
  // There is deliberately no `set_archived`: the apps store the newest event
  // id of every source chat with an archive, as their own SDK sees it, and
  // the worker has no such data (see server/worker/README.md).
  static const _writes = [
    'set_placement',
    'move_down',
    'reminder_create',
    'reminder_cancel',
  ];

  static const maxConnections = 4;
  static const maxBodyBytes = 16 * 1024;
  static const maxResponseBytes = 512 * 1024;
  static const maxQueued = 32;
  static const maxTextLength = 20000;

  /// Items stop here, so that a page always fits [maxResponseBytes].
  static const _pageBytes = 480 * 1024;

  /// An oversized body is read (and dropped) up to here before the refusal,
  /// so that the client sees the answer instead of a broken pipe.
  static const _discardBytes = 1024 * 1024;
  static const _maxPeople = 2000;

  /// Transcript or summary jobs one request looks at.
  static const _jobWindow = 500;

  /// Largest metadata value written here. A result must stay below the
  /// journal's event limit (about 44 kB of JSON before encryption) or it is
  /// parked forever, and a later conflict result repeats the value up to
  /// three times.
  static const maxValueBytes = 12000;

  static const _outcomePrefix = 'local-api-op:';
  static const _outcomeAge = Duration(days: 30);
  static const _activeReminders = ['queued', 'waitingKeys', 'waitingSync'];

  final String socketPath;
  final WorkerEngine engine;
  final String accountId;

  /// `allowConversationSends` of the worker config (reported only).
  final bool sendsEnabled;

  /// Wakes the daemon loop after a write was queued.
  final void Function() onQueued;
  final DateTime Function() clock;
  final Duration readTimeout, writeWait, responseTimeout;
  final WorkerLog _log;

  final _queue = Queue<_Write>();
  ServerSocket? _socket;
  HttpServer? _http;
  Future<void>? _closed;
  DateTime? _errorLoggedAt;

  LocalApi({
    required this.socketPath,
    required this.engine,
    required this.accountId,
    required this.sendsEnabled,
    required this.onQueued,
    this.readTimeout = const Duration(seconds: 10),
    this.writeWait = const Duration(seconds: 8),
    this.responseTimeout = const Duration(seconds: 10),
    DateTime Function()? clock,
    WorkerLog? log,
  }) : clock = clock ?? DateTime.now,
       _log = log ?? stderr.writeln;

  /// Binds the socket (mode 0660) and starts answering. A failure is a
  /// [WorkerFailure]; the caller keeps the worker running without the API.
  Future<void> start() async {
    if (_closed != null) return;
    await _removeStaleSocket();
    final socket = await ServerSocket.bind(
      InternetAddress(socketPath, type: InternetAddressType.unix),
      0,
      backlog: 8,
    );
    _socket = socket;
    if (_closed != null) return _dispose();
    final chmod = await Process.run('chmod', ['660', socketPath]);
    if (chmod.exitCode != 0) {
      await _dispose();
      throw const WorkerFailure('local_api_socket_permissions');
    }
    _forgetOldOutcomes();
    if (_closed != null) return _dispose();
    // Last line of defence: whatever escapes a handler or the HTTP
    // implementation ends here, never in the daemon's uncaught handler.
    runZonedGuarded(() {
      late final HttpServer http;
      http = HttpServer.listenOn(
        _AdmittedSockets(
          socket,
          (client) =>
              http.connectionsInfo().total < maxConnections || _refuse(client),
        ),
      );
      // A connection that never completes its request headers is dropped at
      // the second tick at the latest.
      http.idleTimeout = readTimeout ~/ 2;
      _http = http;
      http.listen((request) => unawaited(_serve(request)), onError: (_) {});
    }, (_, _) => _internalError());
  }

  Future<void> _removeStaleSocket() async {
    final type = FileSystemEntity.typeSync(socketPath, followLinks: false);
    if (type == FileSystemEntityType.notFound) return;
    if (type != FileSystemEntityType.unixDomainSock) {
      throw const WorkerFailure('local_api_path_not_a_socket');
    }
    var live = true;
    try {
      final probe = await Socket.connect(
        InternetAddress(socketPath, type: InternetAddressType.unix),
        0,
        timeout: const Duration(seconds: 1),
      );
      probe.destroy();
    } on SocketException catch (e) {
      // ECONNREFUSED: nobody listens any more. Anything else (no access,
      // busy) says nothing, so the file stays.
      live = e.osError?.errorCode != 111;
    }
    // Another service's socket (a wrong path in the config) stays.
    if (live) throw const WorkerFailure('local_api_socket_in_use');
    File(socketPath).deleteSync();
  }

  /// Stops at once: queued writes are answered `stopping` (they were not
  /// executed), open and stalled connections are dropped. Idempotent.
  Future<void> close() => _closed ??= _dispose();

  Future<void> _dispose() async {
    while (_queue.isNotEmpty) {
      _queue.removeFirst().done.complete(const {'error': 'stopping'});
    }
    final socket = _socket;
    _socket = null;
    try {
      await _http?.close(force: true).timeout(const Duration(seconds: 1));
    } catch (_) {}
    if (socket == null) return;
    try {
      await socket.close().timeout(const Duration(seconds: 1));
    } catch (_) {}
    try {
      File(socketPath).deleteSync();
    } on FileSystemException {
      // Removed with its runtime directory.
    }
  }

  /// Answers a connection over the limit without parsing it.
  bool _refuse(Socket client) {
    final body = jsonEncode({'ok': false, 'error': 'busy'});
    unawaited(client.done.then<void>((_) {}, onError: (_) {}));
    client.write(
      'HTTP/1.1 503 Service Unavailable\r\n'
      'content-type: application/json\r\nconnection: close\r\n'
      'content-length: ${body.length}\r\n\r\n$body',
    );
    unawaited(
      client
          .flush()
          .timeout(const Duration(seconds: 1))
          .then<void>((_) {}, onError: (_) {})
          .whenComplete(client.destroy),
    );
    return false;
  }

  void _internalError() {
    final now = clock();
    final last = _errorLoggedAt;
    if (last != null && now.difference(last) < const Duration(minutes: 1)) {
      return;
    }
    _errorLoggedAt = now;
    _log('Local API internal_error');
  }

  // Requests

  Future<void> _serve(HttpRequest request) async {
    final response = request.response;
    unawaited(response.done.then<void>((_) {}, onError: (_) {}));
    try {
      response.persistentConnection = false;
      // Whatever happens, the connection ends: this destroys it.
      response.deadline = readTimeout + writeWait + responseTimeout;
      _Json envelope;
      try {
        envelope = {'ok': true, 'result': await _answer(request)};
      } on WorkerFailure catch (e) {
        envelope = {'ok': false, 'error': JournalOpLog.code(e.code)};
      } catch (_) {
        _internalError();
        envelope = {'ok': false, 'error': 'internal_error'};
      }
      var bytes = utf8.encode(jsonEncode(envelope));
      if (bytes.length > maxResponseBytes) {
        bytes = utf8.encode('{"ok":false,"error":"response_too_large"}');
      }
      response
        ..statusCode = HttpStatus.ok
        ..deadline = responseTimeout
        ..headers.contentType = ContentType.json
        ..contentLength = bytes.length
        ..add(bytes);
      await response.close();
    } catch (_) {
      // The client went away.
    }
  }

  Future<_Json> _answer(HttpRequest request) async {
    if (request.response.statusCode != HttpStatus.ok) {
      throw const WorkerFailure('invalid_request');
    }
    final body = await _body(request);
    if (_closed != null) throw const WorkerFailure('stopping');
    if (request.method != 'POST') {
      throw const WorkerFailure('method_not_allowed');
    }
    final path = request.uri.path;
    final op = path.startsWith('/v1/') ? path.substring(4) : '';
    if (!capabilities.contains(op)) throw const WorkerFailure('unknown_op');
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(body));
    } catch (_) {
      throw const WorkerFailure('invalid_json');
    }
    if (decoded is! Map<String, dynamic>) {
      throw const WorkerFailure('invalid_json');
    }
    final input = _Input(decoded);
    if (_writes.contains(op)) return _write(op, input);
    switch (op) {
      case 'status':
        input.end();
        return {
          'api': version,
          'capabilities': capabilities,
          'now': clock().millisecondsSinceEpoch,
        };
      case 'organization':
        return _organization(input);
      case 'people':
        return _peoplePage(input);
      case 'networks':
        input.end();
        return _networks();
      case 'conversation':
        return _conversation(input);
      case 'transcripts':
        return _transcripts(input);
      case 'transcript':
        return _transcript(input);
      case 'summaries':
        return _summaries(input);
      case 'reminders':
        input.end();
        return _reminders();
      case 'scheduled':
        input.end();
        return _scheduled();
    }
    throw const WorkerFailure('unknown_op');
  }

  /// The whole body within [readTimeout], never more than [maxBodyBytes] of
  /// it in memory.
  Future<Uint8List> _body(HttpRequest request) async {
    final done = Completer<Uint8List>();
    final bytes = BytesBuilder(copy: false);
    var total = 0;
    void fail(String code) {
      if (!done.isCompleted) done.completeError(WorkerFailure(code));
    }

    final timer = Timer(readTimeout, () => fail('timeout'));
    // Never cancelled: that would drop the connection before the refusal is
    // written. What still arrives is discarded; the answer ends the
    // connection, and its deadline ends it in any case.
    request.listen(
      (chunk) {
        if (done.isCompleted) return;
        total += chunk.length;
        if (total <= maxBodyBytes) {
          bytes.add(chunk);
        } else if (total > _discardBytes) {
          fail('body_too_large');
        }
      },
      onError: (_) => fail('invalid_request'),
      onDone: () {
        if (total > maxBodyBytes) {
          fail('body_too_large');
        } else if (!done.isCompleted) {
          done.complete(bytes.takeBytes());
        }
      },
      cancelOnError: true,
    );
    try {
      return await done.future;
    } finally {
      timer.cancel();
    }
  }

  // Reads

  /// [items] in order while they fit one response; true when all did.
  static bool _fill(List<_Json> page, Iterable<_Json> items) {
    var bytes = 0;
    for (final item in items) {
      bytes += utf8.encode(jsonEncode(item)).length + 1;
      if (bytes > _pageBytes) return false;
      page.add(item);
    }
    return true;
  }

  static int? _millis(Object? iso) => iso is String
      ? DateTime.tryParse(iso)?.toUtc().millisecondsSinceEpoch
      : null;

  /// Capped at [maxTextLength], never inside a surrogate pair.
  static _Json _text(Object? value) {
    if (value is! String) return const {};
    if (value.length <= maxTextLength) {
      return {'text': value, 'truncated': false};
    }
    final split = value.codeUnitAt(maxTextLength - 1) & 0xfc00 == 0xd800;
    return {
      'text': value.substring(0, maxTextLength - (split ? 1 : 0)),
      'truncated': true,
    };
  }

  /// The whitelisted private state of [entity]; never its theme, avatar,
  /// labels or any other stored field. `archived` is the stored switch: an
  /// app shows the chat again once a newer message arrived. An unreadable
  /// value (or one of a newer version) yields only what is certain.
  _Json _state(
    String entity,
    ({int revision, bool deleted, Object? value})? org,
    ({int revision, bool deleted, Object? value})? moved,
  ) {
    final result = <String, Object?>{'entity': entity};
    final value = org == null || org.deleted ? null : org.value;
    ConversationMetadata? metadata;
    if (value == null) {
      metadata = ConversationMetadata(entityId: entity);
    } else if (value is Map) {
      try {
        metadata = ConversationMetadata.fromJson({
          ...Map<String, dynamic>.from(value),
          'entityId': entity,
        });
      } catch (_) {}
    }
    if (metadata != null) {
      result.addAll({
        'placement': ?(metadata.ignored
            ? ChatPlacement.ignored.name
            : metadata.placement?.name),
        'archived': metadata.archived,
        if (metadata.archived && value is Map)
          'archivedAt': ?_millis(value['archivedAt']),
        'pinned': metadata.isPinned,
        'muted': metadata.mutedAt(clock()),
        'lowPriority': metadata.lowPriority,
        'nickname': ?metadata.nickname,
      });
    }
    final down = moved == null || moved.deleted ? null : moved.value;
    final until = down is Map ? down['until'] : null;
    if (until is int && until > 0) result['movedDownUntil'] = until;
    result['revision'] = org?.revision ?? 0;
    return result;
  }

  ({int revision, bool deleted, Object? value})? _row(String id) {
    final row = engine.store.metadata(id);
    return row == null
        ? null
        : (
            revision: row['revision'] as int,
            deleted: row['deleted'] as bool,
            value: row['value'],
          );
  }

  _Json _organization(_Input input) {
    final after = input.optionalString('after') ?? '';
    final limit = input.limit(200, 100);
    input.end();
    const org = 'org:', moved = PersonalReplica.movedDownPrefix;
    // One row more than fits tells whether there is a next page. An entity
    // of the first `limit` in the union is in the first `limit` of each.
    Map<String, ({int revision, bool deleted, Object? value})> rows(
      String prefix,
    ) => {
      for (final row in engine.store.metadataRowsWithPrefix(
        prefix,
        limit: limit + 1,
        after: '$prefix$after',
      ))
        row.id.substring(prefix.length): (
          revision: row.revision,
          deleted: row.deleted,
          value: row.value,
        ),
    };
    final orgs = rows(org), downs = rows(moved);
    final entities = {...orgs.keys, ...downs.keys}.toList()..sort();
    final page = <_Json>[];
    String? last;
    var bytes = 0;
    var complete = entities.length <= limit;
    for (final entity in entities.take(limit)) {
      final a = orgs[entity], b = downs[entity];
      if (a?.deleted != false && b?.deleted != false) {
        last = entity;
        continue;
      }
      final item = _state(entity, a, b);
      bytes += utf8.encode(jsonEncode(item)).length + 1;
      if (bytes > _pageBytes) {
        complete = false;
        break;
      }
      page.add(item);
      last = entity;
    }
    return {'items': page, 'after': complete ? null : last};
  }

  /// Where groups of a network go by default, only for networks with a stored
  /// choice; the apps' built-in defaults apply to the others.
  _Json _networks() {
    const prefix = 'network-policy:';
    return {
      'networks': [
        for (final row in engine.store.metadataRowsWithPrefix(
          prefix,
          limit: 100,
        ))
          if (!row.deleted && row.value is Map)
            {
              'network': row.id.substring(prefix.length),
              'groupPlacement': NetworkPreferences.fromJson(
                Map<String, dynamic>.from(row.value as Map),
                row.id.substring(prefix.length),
              ).groupPlacement.name,
            },
      ],
    };
  }

  /// Merged persons as the apps resolve them (personal_core), except that the
  /// worker does not know which chats are joined one-to-one chats right now:
  /// every listed chat counts as one.
  PersonGroupResolution _persons() {
    final rows = engine.store.metadataRowsWithPrefix(
      'person:',
      limit: _maxPeople + 1,
      after: 'person:',
    );
    if (rows.length > _maxPeople) throw const WorkerFailure('too_many_people');
    final parsed = parsePersonGroups({
      for (final row in rows)
        if (!row.deleted && row.value is Map)
          row.id: Map<String, dynamic>.from(row.value as Map),
    }, accountId: accountId);
    return resolvePersonGroups(parsed.groups, (_) => PersonMemberState.active);
  }

  static _Json _person(PersonGroup group) => {
    'id': group.id,
    'name': group.name,
    'roomIds': [for (final member in group.members) member.roomId],
    'defaultRoomId': group.defaultRoomId,
  };

  String _entityOf(String roomId) {
    final person = _persons().ownerOf(roomId);
    return person == null ? roomId : 'person:${person.id}';
  }

  _Json _peoplePage(_Input input) {
    final after = input.optionalString('after') ?? '';
    final limit = input.limit(200, 100);
    input.end();
    final rest =
        _persons().valid.where((g) => g.id.compareTo(after) > 0).toList()
          ..sort((a, b) => a.id.compareTo(b.id));
    final page = <_Json>[];
    final complete =
        _fill(page, rest.take(limit).map(_person)) && rest.length <= limit;
    return {'people': page, 'after': complete ? null : page.last['id']};
  }

  _Json _conversation(_Input input) {
    final roomId = input.roomId();
    input.end();
    final person = _persons().ownerOf(roomId);
    final entity = person == null ? roomId : 'person:${person.id}';
    return {
      ..._state(
        entity,
        _row('org:$entity'),
        _row('${PersonalReplica.movedDownPrefix}$entity'),
      ),
      'person': person == null ? null : _person(person),
    };
  }

  /// One transcript job, or null when it is not a readable one of [roomId].
  /// The job keeps no message or change time, so none is reported.
  _Json? _transcriptOf(Map<String, dynamic>? job, String roomId) {
    if (job == null || job['kind'] != 'transcript') return null;
    final SourceEventRef source;
    try {
      source = SourceEventRef.fromJson(
        Map<String, dynamic>.from(job['source'] as Map),
      );
    } catch (_) {
      return null;
    }
    if (source.conversation.accountId != accountId ||
        source.conversation.roomId != roomId) {
      return null;
    }
    // Only a published text: a held result (`pendingResult`) may belong to a
    // message that was deleted meanwhile.
    final done = job['state'] == 'done';
    final gist = done ? job['gist'] : null;
    final language = job['language'];
    final seconds = job['durationSeconds'];
    return {
      'roomId': roomId,
      'eventId': source.eventId,
      'state': job['state'],
      if (done) ..._text(job['text']),
      if (gist is String) 'gist': gist,
      if (language is String) 'language': language,
      if (seconds is num && seconds.isFinite)
        'durationMs': (seconds * 1000).round(),
    };
  }

  _Json _transcripts(_Input input) {
    final roomId = input.roomId();
    final limit = input.limit(50, 20);
    final before = input.optionalString('before');
    input.end();
    final cursor = before == null ? null : int.tryParse(before);
    if (before != null && (cursor == null || cursor < 1)) {
      throw const WorkerFailure('invalid_request');
    }
    final jobs = engine.store.recentJobs(
      'transcript',
      window: _jobWindow,
      limit: limit,
      before: cursor,
      containing: '"roomId":${jsonEncode(roomId)}',
    );
    final page = <_Json>[];
    var next = jobs.next;
    var bytes = 0;
    int? last;
    for (final row in jobs.rows) {
      final item = _transcriptOf(row.job, roomId);
      if (item != null) {
        bytes += utf8.encode(jsonEncode(item)).length + 1;
        if (bytes > _pageBytes) {
          next = last;
          break;
        }
        page.add(item);
      }
      last = row.position;
    }
    return {'transcripts': page, 'before': next?.toString()};
  }

  _Json _transcript(_Input input) {
    final roomId = input.roomId();
    final eventId = input.string('eventId', _Input.eventPattern);
    input.end();
    final id = transcriptEntityId(
      SourceEventRef(
        conversation: ConversationRef(accountId: accountId, roomId: roomId),
        eventId: eventId,
      ),
    );
    return _transcriptOf(engine.store.job(id), roomId) ??
        (throw const WorkerFailure('not_found'));
  }

  _Json _summaries(_Input input) {
    final wanted = input.optionalRoomId();
    final limit = input.limit(20, 10);
    input.end();
    final jobs = engine.store.recentJobs(
      'summary',
      window: _jobWindow,
      limit: wanted == null ? limit : _jobWindow,
    );
    Iterable<_Json> items() sync* {
      for (final row in jobs.rows) {
        final job = row.job;
        // The job itself does not name its chat; the request that created
        // it (kept for replay protection) does.
        final request = engine.store.commandBody('${job['acceptedOpId']}');
        final payload = request?['payload'];
        final conversation = payload is Map ? payload['conversation'] : null;
        final roomId = conversation is Map ? conversation['roomId'] : null;
        if (wanted != null && roomId != wanted) continue;
        yield {
          'id': job['id'],
          if (roomId is String) 'roomId': roomId,
          'kind': job['question'] == true ? 'question' : 'summary',
          'state': job['state'],
          if (job['state'] == 'done') ..._text(job['text']),
        };
      }
    }

    final page = <_Json>[];
    _fill(page, items().take(limit));
    return {'summaries': page};
  }

  _Json _reminders() {
    final items = [
      for (final job in engine.store.jobsWhere('reminder', _activeReminders))
        <String, Object?>{
          'id': job['id'],
          'roomId': ?(job['conversation'] as Map?)?['roomId'],
          'dueAt': ?_millis(job['dueAt']),
          'untilReply': job['untilReply'] == true,
          'revision': job['revision'],
        },
    ]..sort(_byDue);
    final page = <_Json>[];
    _fill(page, items);
    return {'reminders': page};
  }

  _Json _scheduled() {
    final items = [
      for (final job in engine.store.jobsWhere('schedule', const [
        'queued',
        'paused',
        'waitingKeys',
        'processing',
      ]))
        <String, Object?>{
          'id': job['id'],
          'roomId':
              ?((job['target'] as Map?)?['conversation'] as Map?)?['roomId'],
          'dueAt': ?_millis(job['dueAt']),
          'text': ?_text((job['content'] as Map?)?['body'])['text'],
          'state': job['state'],
        },
    ]..sort(_byDue);
    final page = <_Json>[];
    _fill(page, items);
    return {'scheduled': page, 'sendsEnabled': sendsEnabled};
  }

  static int _byDue(_Json a, _Json b) =>
      (a['dueAt'] as int? ?? 0).compareTo(b['dueAt'] as int? ?? 0);

  // Writes

  Future<_Json> _write(String op, _Input input) async {
    final opId = input.uuid('opId');
    final now = clock();
    final write = switch (op) {
      'set_placement' => _Write(op, opId, now, {
        'roomId': input.roomId(),
        'placement': input.oneOf('placement', const ['inbox', 'aside']),
      }),
      'move_down' => _Write(op, opId, now, {
        'roomId': input.roomId(),
        'until': _until(input, now),
      }),
      'reminder_create' => _Write(op, opId, now, {
        'id': input.uuid('id'),
        'roomId': input.roomId(),
        'dueAt': _dueAt(input),
        'untilReply': input.optionalBool('untilReply') ?? false,
      }),
      _ => _Write(op, opId, now, {'id': input.uuid('id')}),
    };
    input.end();
    var outcome = _known(write);
    if (outcome == null) {
      final waiting = _queue.where((w) => w.opId == opId).firstOrNull;
      if (waiting != null) {
        if (waiting.digest != write.digest) {
          throw const WorkerFailure('op_id_reused');
        }
        outcome = _again(await _wait(waiting));
      } else {
        // Only a new request must name a possible time: a repeated one gets
        // the stored outcome also after its time has passed.
        if (op == 'reminder_create') _requireFuture(write);
        if (_queue.length >= maxQueued) throw const WorkerFailure('busy');
        if (op == 'move_down') {
          final entity = _entityOf(write.args['roomId'] as String);
          write.seen = (entity, _row(_movedKey(entity))?.revision ?? 0);
        }
        _queue.add(write);
        onQueued();
        outcome = await _wait(write);
      }
    }
    final error = outcome['error'];
    if (error != null) throw WorkerFailure('$error');
    return outcome;
  }

  Future<_Json> _wait(_Write write) => write.done.future.timeout(
    writeWait,
    onTimeout: () => const {'error': 'pending'},
  );

  static _Json _again(_Json outcome) =>
      outcome.containsKey('error') ? outcome : {...outcome, 'duplicate': true};

  /// `until` as the apps write it: the time up to which messages stay down
  /// (0: "Move up"). A time ahead of the clock would bury messages that do
  /// not exist yet, and one before 2001 is not in milliseconds.
  static int _until(_Input input, DateTime now) {
    final until = input.integer('until');
    if (until != 0 &&
        (until < 1000000000000 ||
            until > now.millisecondsSinceEpoch + 60 * 1000)) {
      throw const WorkerFailure('invalid_until');
    }
    return until;
  }

  static int _dueAt(_Input input) {
    final dueAt = input.integer('dueAt');
    // Year 2001 (milliseconds, not seconds) to 2100.
    if (dueAt < 1000000000000 || dueAt > 4102444800000) {
      throw const WorkerFailure('invalid_due_at');
    }
    return dueAt;
  }

  /// The apps' rule (`reminderTimeValid`): at least 30 seconds ahead.
  void _requireFuture(_Write write) {
    final due = write.args['dueAt'] as int;
    if (due <= write.at.millisecondsSinceEpoch + 30 * 1000) {
      throw const WorkerFailure('invalid_due_at');
    }
  }

  /// Executes the queued writes. The daemon calls it right after the journal
  /// was reconciled, so every device change already received comes first. No
  /// awaits: reading the current state, merging and accepting are one step.
  /// Never throws.
  void drain() {
    while (_queue.isNotEmpty && _closed == null) {
      final write = _queue.removeFirst();
      _Json outcome;
      try {
        outcome = _known(write) ?? _execute(write);
      } catch (_) {
        _internalError();
        // Not stored: the same opId may try again.
        outcome = const {'error': 'internal_error'};
      }
      write.done.complete(outcome);
      final error = outcome['error'];
      _log(
        'Local API ${write.op} '
        '${error != null
            ? 'refused:${JournalOpLog.code('$error')}'
            : outcome['changed'] == true
            ? 'accepted'
            : 'unchanged'}',
      );
    }
  }

  /// The outcome of an earlier request with the same opId; null when it was
  /// never executed.
  _Json? _known(_Write write) {
    final stored = engine.store.checkpoint('$_outcomePrefix${write.opId}');
    if (stored == null) return null;
    final record = jsonDecode(stored) as Map<String, dynamic>;
    if (record['digest'] != write.digest) {
      return const {'error': 'op_id_reused'};
    }
    if (record['outcome'] case final Map outcome) {
      return _again(Map<String, Object?>.from(outcome));
    }
    // The process ended between executing and recording the outcome. The
    // command is stored in the same transaction as its effect.
    final base = record['base'] as int;
    if (!engine.store.hasCommand(write.commandId)) return null;
    final key = record['key'] as String;
    final revision = write.reminder
        ? (engine.store.job(key)?['revision'] as int?) ?? 0
        : _row(key)?.revision ?? 0;
    return revision > base
        ? _again(write.outcome(record['entity'] as String, base + 1))
        : const {'error': 'conflict'};
  }

  _Json _execute(_Write write) {
    _Json outcome;
    try {
      outcome = switch (write.op) {
        'set_placement' => _setPlacement(write),
        'move_down' => _moveDown(write),
        'reminder_create' => _createReminder(write),
        _ => _cancelReminder(write),
      };
    } on WorkerFailure catch (e) {
      outcome = {'error': JournalOpLog.code(e.code)};
    }
    _remember(write, {'outcome': outcome});
    return outcome;
  }

  void _remember(_Write write, _Json fields) => engine.store.setCheckpoint(
    '$_outcomePrefix${write.opId}',
    jsonEncode({
      'digest': write.digest,
      'at': write.at.toUtc().toIso8601String(),
      ...fields,
    }),
  );

  void _forgetOldOutcomes() {
    final before = clock().subtract(_outcomeAge);
    final store = engine.store;
    for (final entry in store.checkpointsWithPrefix(_outcomePrefix).entries) {
      final record = jsonDecode(entry.value) as Map<String, dynamic>;
      final at = DateTime.tryParse('${record['at']}');
      if (at == null || at.isBefore(before)) store.deleteCheckpoint(entry.key);
    }
  }

  /// Runs one command as the journal would (`WorkerJournal._process`): the
  /// engine stores it with its effect and queues the result every device
  /// applies; a refusal is recorded and published too.
  _Json _accept(
    _Write write,
    String kind,
    String key,
    String entity,
    int base,
    Map<String, dynamic> payload,
  ) {
    final op = PersonalOperation(
      opId: write.commandId,
      kind: kind,
      entityId: key,
      baseRevision: base,
      createdAt: write.at,
      payload: payload,
    );
    _remember(write, {'key': key, 'entity': entity, 'base': base});
    String result;
    try {
      result = engine.accept(op);
    } on WorkerFailure catch (e) {
      result = engine.rejectInvalid(op, e.code);
    }
    if (result == 'accepted') return write.outcome(entity, base + 1);
    if (result.startsWith('rejected:')) {
      throw WorkerFailure(result.substring('rejected:'.length));
    }
    // `duplicate`: the opId's outcome was forgotten after [_outcomeAge].
    throw WorkerFailure(result == 'conflict' ? 'conflict' : 'op_id_reused');
  }

  _Json _put(_Write write, String key, String entity, int base, _Json value) {
    if (utf8.encode(jsonEncode(value)).length > maxValueBytes) {
      throw const WorkerFailure('value_too_large');
    }
    return _accept(write, 'metadata.put', key, entity, base, {'value': value});
  }

  /// `NotionMetadataActions.moveTo`: the destination clears the other
  /// visibility flags. Every other stored field is kept as it is, also ones
  /// this build does not know.
  _Json _setPlacement(_Write write) {
    final entity = _entityOf(write.args['roomId'] as String);
    final key = 'org:$entity';
    final row = _row(key);
    final stored = row == null || row.deleted ? null : row.value;
    final placement = ChatPlacement.values.byName(
      write.args['placement'] as String,
    );
    final ConversationMetadata current;
    final Map<String, dynamic> existing;
    try {
      existing = stored == null ? {} : Map<String, dynamic>.from(stored as Map);
      current = ConversationMetadata.fromJson({
        ...existing,
        'entityId': entity,
      });
    } catch (_) {
      // Never replace a value this build cannot read.
      throw const WorkerFailure('invalid_stored_state');
    }
    final revision = row?.revision ?? 0;
    if (current.placement == placement &&
        !current.archived &&
        !current.ignored &&
        !current.lowPriority) {
      return write.outcome(entity, revision, changed: false);
    }
    final moved = current.moveTo(placement).toJson();
    return _put(write, key, entity, revision, {
      ...moved,
      ...existing,
      for (final field in const [
        'entityId',
        'placement',
        'ignored',
        'archived',
        'lowPriority',
        'revision',
      ])
        field: moved[field],
    });
  }

  static String _movedKey(String entity) =>
      '${PersonalReplica.movedDownPrefix}$entity';

  /// `moveInboxRowDown` / `moveInboxRowUp`: `at` is when it was asked, and
  /// the later request wins (`PersonalReplica.movedDownTime`).
  _Json _moveDown(_Write write) {
    final entity = _entityOf(write.args['roomId'] as String);
    final key = _movedKey(entity);
    final row = _row(key);
    final value = row == null || row.deleted ? null : row.value;
    final revision = row?.revision ?? 0;
    final until = write.args['until'] as int;
    final current = value is Map ? value['until'] : null;
    if (until == (current is int ? current : 0)) {
      return write.outcome(entity, revision, changed: false);
    }
    final at = write.at.millisecondsSinceEpoch;
    if (write.seen != (entity, revision) &&
        PersonalReplica.movedDownTime(value) > at) {
      // A device asked later, while this request waited.
      throw const WorkerFailure('superseded');
    }
    return _put(write, key, entity, revision, {'until': until, 'at': at});
  }

  _Json _createReminder(_Write write) {
    final id = write.args['id'] as String;
    if (engine.store.job(id) != null) {
      throw const WorkerFailure('already_exists');
    }
    final roomId = write.args['roomId'] as String;
    final due = DateTime.fromMillisecondsSinceEpoch(
      write.args['dueAt'] as int,
      isUtc: true,
    );
    // The network label is display-only; a merged person's record names it.
    final member = _persons()
        .ownerOf(roomId)
        ?.members
        .where((m) => m.roomId == roomId)
        .firstOrNull;
    return _accept(write, 'reminder.create', id, id, 0, {
      'id': id,
      'conversation': ConversationRef(
        accountId: accountId,
        roomId: roomId,
        network: member?.network ?? 'unknown',
      ).toJson(),
      'dueAt': due.toIso8601String(),
      'untilReply': write.args['untilReply'],
    });
  }

  _Json _cancelReminder(_Write write) {
    final id = write.args['id'] as String;
    final job = engine.store.job(id);
    if (job == null || job['kind'] != 'reminder') {
      throw const WorkerFailure('not_found');
    }
    final revision = job['revision'] as int;
    if (job['state'] == 'cancelled') {
      return write.outcome(id, revision, changed: false);
    }
    // Like the apps: a reminder that fired can no longer be cancelled.
    if (!_activeReminders.contains(job['state'])) {
      throw const WorkerFailure('too_late');
    }
    return _accept(write, 'reminder.cancel', id, id, revision, {'id': id});
  }
}

/// One validated write waiting for the daemon loop.
class _Write {
  final String op, opId;
  final DateTime at;
  final _Json args;
  final done = Completer<_Json>();

  /// `move_down` only: the entity and its revision when this was asked.
  (String, int)? seen;
  _Write(this.op, this.opId, this.at, this.args);

  late final digest = '${sha256.convert(utf8.encode(jsonEncode([op, args])))}';

  /// Kept apart from the operation ids of the devices.
  late final commandId = stableId('local-api', opId);
  bool get reminder => op.startsWith('reminder_');

  _Json outcome(String entity, int revision, {bool changed = true}) => {
    reminder ? 'id' : 'entity': entity,
    'revision': revision,
    'changed': changed,
    'duplicate': false,
  };
}

/// Typed access to a request's fields; an unknown field is refused.
class _Input {
  static final _room = RegExp(r'^![^\s\x00-\x1f\x7f]{1,254}$');
  static final eventPattern = RegExp(r'^\$[^\s\x00-\x1f\x7f]{1,254}$');
  static final _uuid = RegExp(
    r'^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$',
  );
  final Map<String, dynamic> _fields;
  final _read = <String>{};
  _Input(this._fields);

  Object? _take(String name) {
    _read.add(name);
    return _fields[name];
  }

  String? optionalRoomId() => _take('roomId') == null ? null : roomId();

  String string(String name, [Pattern? pattern]) {
    final value = _take(name);
    if (value is! String ||
        value.length > 512 ||
        (pattern != null && !value.startsWith(pattern))) {
      throw const WorkerFailure('invalid_request');
    }
    return value;
  }

  String? optionalString(String name) =>
      _take(name) == null ? null : string(name);
  String roomId() => string('roomId', _room);
  String uuid(String name) => string(name, _uuid).toLowerCase();

  String oneOf(String name, List<String> values) {
    final value = string(name);
    if (!values.contains(value)) throw const WorkerFailure('invalid_request');
    return value;
  }

  int integer(String name) {
    final value = _take(name);
    if (value is! int) throw const WorkerFailure('invalid_request');
    return value;
  }

  bool? optionalBool(String name) {
    final value = _take(name);
    if (value is! bool?) throw const WorkerFailure('invalid_request');
    return value;
  }

  int limit(int max, int fallback) {
    if (_take('limit') == null) return fallback;
    final value = integer('limit');
    if (value < 1 || value > max) throw const WorkerFailure('invalid_request');
    return value;
  }

  void end() {
    if (_fields.keys.any((name) => !_read.contains(name))) {
      throw const WorkerFailure('invalid_request');
    }
  }
}

/// The accepted connections of [_server] that [admit] lets through.
class _AdmittedSockets extends StreamView<Socket> implements ServerSocket {
  final ServerSocket _server;
  _AdmittedSockets(this._server, bool Function(Socket) admit)
    : super(_server.where(admit));
  @override
  int get port => _server.port;
  @override
  InternetAddress get address => _server.address;
  @override
  Future<ServerSocket> close() => _server.close();
}
