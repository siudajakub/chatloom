// SPDX-License-Identifier: AGPL-3.0-or-later
// Multi-device scenarios (wave 17): two app installs of one account share a
// fake homeserver (rooms, unread counts, read markers) and a fake private
// journal with a worker that has the revision semantics of
// `server/worker/lib/src/engine.dart`. Each install runs the real replica, inbox
// projection and read-marker code. Offline fixtures, fictional ids only.
import 'dart:convert';

import 'package:chatloom/config/setting_keys.dart';
import 'package:chatloom/pages/chat_list/chat_list.dart'
    show
        clearInboxMovedDown,
        markInboxRowRead,
        moveDownCutoff,
        moveInboxRowDown,
        moveInboxRowUp,
        movedDownLocalOnlyNotice;
import 'package:chatloom/personal/inbox_projection.dart';
import 'package:chatloom/personal/personal_client.dart';
import 'package:chatloom/personal/push_rule_mirror.dart';
import 'package:chatloom/personal/read_targets.dart';
import 'package:chatloom/utils/matrix_sdk_extensions/filtered_timeline_extension.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:personal_core/personal_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _owner = '@fixture:example.invalid';
const _bot = '@bridge:example.invalid';
const _peer = '@person:example.invalid';
final _t0 = DateTime.utc(2026, 12, 13, 9);

class _NoDatabase implements DatabaseApi {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected I/O');
}

// ── Homeserver ─────────────────────────────────────────────────────────────

/// One server event; [counts] says whether the homeserver's push rules
/// count it for the account (Beeper counts a reaction to the user's own
/// message, for example).
class _ServerEvent {
  _ServerEvent(this.event, {required this.counts});
  final MatrixEvent event;
  final bool counts;
}

/// Rooms with their events (oldest first) and the account's read position.
/// The unread count is what the homeserver sends every device.
class _Homeserver {
  final rooms = <String, List<_ServerEvent>>{};
  final read = <String, String>{};
  var online = true;
  var _n = 0;
  DateTime clock = _t0;

  String _next() => '\$fixture-${_n++}';

  MatrixEvent add(
    String room,
    String type, {
    String sender = _peer,
    Map<String, Object?> content = const {},
    String? stateKey,
    bool? counts,
  }) {
    clock = clock.add(const Duration(seconds: 10));
    final event = MatrixEvent(
      type: type,
      content: content,
      senderId: sender,
      eventId: _next(),
      originServerTs: clock,
      stateKey: stateKey,
    );
    rooms
        .putIfAbsent(room, () => [])
        .add(
          _ServerEvent(
            event,
            counts:
                counts ??
                (sender != _owner &&
                    stateKey == null &&
                    {
                      EventTypes.Message,
                      EventTypes.Encrypted,
                      EventTypes.Sticker,
                    }.contains(type) &&
                    content['m.relates_to'] == null),
          ),
        );
    return event;
  }

  MatrixEvent message(String room, {String sender = _peer}) => add(
    room,
    EventTypes.Message,
    sender: sender,
    content: {'msgtype': MessageTypes.Text, 'body': 'Fictional'},
  );

  int count(String room) {
    final events = rooms[room] ?? const [];
    final at = events.indexWhere((e) => e.event.eventId == read[room]);
    return events.skip(at + 1).where((e) => e.counts).length;
  }

  /// A receipt or read marker never moves the read position back.
  void markRead(String room, String eventId) {
    final events = rooms[room]!;
    final next = events.indexWhere((e) => e.event.eventId == eventId);
    if (next < 0) throw StateError('Unknown event');
    final current = events.indexWhere((e) => e.event.eventId == read[room]);
    if (next > current) read[room] = eventId;
  }

  MatrixEvent newest(String room) => rooms[room]!.last.event;
}

class _Client extends Client {
  _Client(String name, this.server)
    : super('synthetic $name', database: _NoDatabase()) {
    baseUri = Uri.parse('https://example.invalid');
  }
  final _Homeserver server;
  final markers = <String>[];

  @override
  String get userID => _owner;
  @override
  Map<String, List<String>> get directChats => const {};

  @override
  Future<void> setReadMarker(
    String roomId, {
    String? mFullyRead,
    String? mRead,
    String? mReadPrivate,
  }) async {
    if (!server.online) throw StateError('Offline');
    final id = mRead ?? mReadPrivate ?? mFullyRead!;
    markers.add(id);
    server.markRead(roomId, id);
  }

  @override
  Future<GetRoomEventsResponse> getRoomEvents(
    String roomId,
    Direction dir, {
    String? from,
    String? to,
    int? limit,
    String? filter,
  }) async {
    if (!server.online) throw StateError('Offline');
    return GetRoomEventsResponse(
      start: 'fixture',
      chunk: [server.newest(roomId)],
    );
  }
}

// ── Private journal and worker ─────────────────────────────────────────────

class _Entry {
  _Entry.command(this.device, this.op) : result = false;
  _Entry.result(this.op) : device = null, result = true;
  final String? device;
  final PersonalOperation op;
  final bool result;
}

/// Commands run in journal order while the worker runs; a device it does
/// not trust is ignored without an answer (`server/worker/lib/src/journal.dart`).
class _Journal {
  final entries = <_Entry>[];
  final trusted = <String>{};
  final _txids = <String>{};
  final _stored = <String, (int, Object?)>{};
  var workerOnline = true;
  var _processed = 0;

  void send(String device, PersonalOperation op) {
    if (!_txids.add('$device|${op.opId}')) return;
    entries.add(_Entry.command(device, op));
    work();
  }

  void work() {
    if (!workerOnline) return;
    while (_processed < entries.length) {
      final entry = entries[_processed++];
      if (entry.result || !trusted.contains(entry.device)) continue;
      final op = entry.op;
      final (revision, old) = _stored[op.entityId] ?? (0, null);
      PersonalOperation answer(Map<String, dynamic> payload) =>
          PersonalOperation(
            opId: 'result:${op.opId}',
            kind: 'metadata.result',
            entityId: op.entityId,
            baseRevision: payload['revision'] as int,
            createdAt: op.createdAt,
            payload: {...payload, 'acceptedOpId': op.opId},
          );
      if (revision != op.baseRevision) {
        entries.add(
          _Entry.result(
            answer({
              'state': 'conflict',
              'revision': revision,
              'existingValue': old,
              'proposedValue': op.payload['value'],
            }),
          ),
        );
        continue;
      }
      final value = op.payload['value'];
      _stored[op.entityId] = (revision + 1, value);
      entries.add(
        _Entry.result(
          answer({
            'state': 'done',
            'value': value,
            'deleted': false,
            'revision': revision + 1,
          }),
        ),
      );
    }
  }
}

// ── One app install ────────────────────────────────────────────────────────

class _Personal extends PersonalClient {
  _Personal(super.client, this.device)
    : super.forTesting(
        openStore: () async => throw StateError('No fixture files'),
      );
  final _Device device;
  var ignoredByWorker = false;

  @override
  bool get ready => true;
  @override
  Future<void> load() async {}
  @override
  Map<String, Map<String, dynamic>> get values => device.replica.values;
  @override
  Map<String, PersonalOperation> get pending => device.replica.pending;
  @override
  Map<String, Map<String, dynamic>> get conflicts => device.replica.conflicts;
  @override
  bool wroteCurrent(String entity) => device.replica.wroteCurrent(entity);
  @override
  bool get workerIgnoresThisDevice => ignoredByWorker;
  @override
  Future<void> put(String key, Map<String, dynamic> value) async {
    await device.replica.queueMetadata(key, value);
    await device.publish();
  }
}

class _Device {
  _Device(this.name, this.server, this.journal) {
    client = _Client(name, server);
    for (final id in server.rooms.keys) {
      _addRoom(id);
    }
    replica = PersonalReplica(
      read: (key) async => _store[key],
      write: (key, value) async =>
          _store[key] = jsonDecode(jsonEncode(value)) as Map<String, dynamic>,
      newOperationId: () => '$name-op-${_ops++}',
      clock: () => DateTime.now().toUtc(),
    );
    personal = _Personal(client, this);
    sync();
  }

  final String name;
  final _Homeserver server;
  final _Journal journal;
  late final _Client client;
  late final PersonalReplica replica;
  late final _Personal personal;
  final _store = <String, Map<String, dynamic>>{};
  final _published = <String>{};
  var _ops = 0;
  var _cursor = 0;
  var online = true;

  Room room(String id) => client.getRoomById(id)!;

  void _addRoom(String id) {
    final room = Room(id: id, client: client, membership: Membership.join);
    client.rooms.add(room);
    void state(String type, Map<String, dynamic> content, {String key = ''}) =>
        room.setState(
          Event(
            room: room,
            type: type,
            stateKey: key,
            content: content,
            senderId: _bot,
            eventId: '\$state-$type-$key',
            originServerTs: _t0,
          ),
        );
    state(EventTypes.RoomName, {'name': 'Fictional $id'});
    state('m.bridge', {
      'bridgebot': _bot,
      'protocol': {'id': id.contains('tg') ? 'telegram' : 'whatsapp'},
      'com.beeper.room_type.v2': 'dm',
    }, key: 'fixture');
    for (final member in [_owner, _bot, _peer]) {
      state(EventTypes.RoomMember, {'membership': 'join'}, key: member);
    }
    room.summary.mJoinedMemberCount = 3;
    room.summary.mInvitedMemberCount = 0;
  }

  /// The homeserver's /sync for this install: previews, counts and the
  /// account's read marker. Offline installs keep what they had.
  void sync() {
    if (!online) return;
    for (final entry in server.rooms.entries) {
      final room = this.room(entry.key);
      room.notificationCount = server.count(entry.key);
      final preview = entry.value.lastWhere(
        (e) =>
            client.roomPreviewLastEvents.contains(e.event.type) &&
            e.event.stateKey == null &&
            e.event.content['m.relates_to'] == null,
      );
      room.lastEvent = Event.fromMatrixEvent(preview.event, room);
      final read = server.read[entry.key];
      if (read != null) {
        room.roomAccountData['m.fully_read'] = BasicEvent(
          type: 'm.fully_read',
          content: {'event_id': read},
        );
      }
    }
  }

  /// The open chat's timeline, newest first.
  List<Event> timeline(String id) => [
    for (final e in server.rooms[id]!.reversed)
      Event.fromMatrixEvent(e.event, room(id)),
  ];

  Future<void> publish() async {
    if (!online) return;
    for (final opId in List.of(replica.pending.keys)) {
      if (_published.contains(opId)) continue;
      final op = await replica.markPublishing(opId);
      if (op == null) continue;
      journal.send(name, op);
      _published.add(opId);
    }
  }

  Future<void> replay() async {
    if (!online) return;
    while (_cursor < journal.entries.length) {
      final entry = journal.entries[_cursor++];
      if (entry.result) await replica.acceptResult(entry.op);
    }
  }

  Future<void> round() async {
    sync();
    await publish();
    await replay();
    await publish();
    await replay();
  }

  InboxProjection get projection => InboxProjection(personal);
  bool movedDown(String id) => projection.recordFor(room(id)).movedDown;
  bool unread(String id) => projection.recordFor(room(id)).unread;
  List<String> order() => [
    for (final room in projection.rooms(client.rooms)) room.id,
  ];

  void dispose() => personal.dispose();
}

Future<void> _settle(List<_Device> devices) async {
  for (var i = 0; i < 4; i++) {
    for (final device in devices) {
      await device.round();
    }
  }
}

const _a = '!fixture-a:example.invalid';
const _b = '!fixture-b:example.invalid';
const _c = '!fixture-c-tg:example.invalid';

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
  });

  late _Homeserver server;
  late _Journal journal;
  late _Device phone, mac;

  setUp(() {
    server = _Homeserver();
    for (final room in [_a, _b, _c]) {
      server.message(room);
      server.message(room, sender: _owner);
    }
    journal = _Journal()..trusted.addAll(['phone', 'mac']);
    phone = _Device('phone', server, journal);
    mac = _Device('mac', server, journal);
  });
  tearDown(() {
    phone.dispose();
    mac.dispose();
  });

  /// The phone moves the unread chat [room] down, as the inbox menu does.
  Future<void> moveDown(_Device device, String room) async {
    final projection = device.projection;
    final activity = projection.moveDownActivity(device.room(room))!;
    await moveInboxRowDown(
      device.personal,
      projection.entityFor(device.room(room)),
      moveDownCutoff(activity),
    );
  }

  group('Move down', () {
    test('reaches the other device and sorts it among read chats', () async {
      server.message(_a);
      await _settle([phone, mac]);
      expect(mac.unread(_a), isTrue);
      expect(mac.order().first, _a, reason: 'unread rises to the top');
      await moveDown(phone, _a);
      await _settle([phone, mac]);
      expect(mac.movedDown(_a), isTrue);
      expect(mac.unread(_a), isTrue, reason: 'it stays unread');
      expect(mac.order().first, isNot(_a));
      expect(phone.order(), mac.order());
    });

    test('a device that was offline gets it when it resumes', () async {
      server.message(_a);
      await _settle([phone, mac]);
      mac.online = false;
      await moveDown(phone, _a);
      await _settle([phone, mac]);
      expect(mac.movedDown(_a), isFalse);
      mac.online = true;
      await _settle([phone, mac]);
      expect(mac.movedDown(_a), isTrue);
    });

    test('a lagging device still covers a message the other one has', () async {
      server.message(_a);
      await _settle([phone, mac]);
      // A newer message reached the Mac; the phone has not synced it yet.
      phone.online = false;
      server.message(_a);
      await _settle([mac]);
      phone.online = true;
      // Tapped before the phone's sync: its newest message is the older one.
      await moveDown(phone, _a);
      await _settle([phone, mac]);
      expect(mac.movedDown(_a), isTrue);
      expect(phone.movedDown(_a), isTrue);
    });

    test('a new message after the move raises it on every device', () async {
      server.message(_a);
      await _settle([phone, mac]);
      await moveDown(phone, _a);
      await _settle([phone, mac]);
      // A message the server receives after the tap (the cutoff is the
      // tap time on the device clock).
      server.clock = DateTime.now().toUtc();
      server.message(_a);
      await _settle([phone, mac]);
      expect(phone.movedDown(_a), isFalse);
      expect(mac.movedDown(_a), isFalse);
      expect(mac.order().first, _a);
    });

    test('concurrent moves on both devices converge', () async {
      server.message(_a);
      await _settle([phone, mac]);
      await moveDown(phone, _a);
      await moveInboxRowUp(mac.personal, _a);
      await _settle([phone, mac]);
      expect(phone.movedDown(_a), mac.movedDown(_a));
      expect(phone.personal.conflicts, isEmpty);
      expect(mac.personal.conflicts, isEmpty);
      expect(phone.personal.pending, isEmpty);
      expect(mac.personal.pending, isEmpty);
    });

    test('a stale Move up from an offline device does not undo a newer Move '
        'down', () async {
      server.message(_a);
      await _settle([phone, mac]);
      mac.online = false;
      await moveInboxRowUp(mac.personal, _a);
      // Later, on the phone.
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await moveDown(phone, _a);
      await _settle([phone]);
      mac.online = true;
      await _settle([phone, mac]);
      expect(phone.movedDown(_a), isTrue);
      expect(mac.movedDown(_a), isTrue);
    });

    test('m2: pinning on one device after an older Move down made offline '
        'on another wins, and a delete counts as a timed Move up', () async {
      server.message(_a);
      await _settle([phone, mac]);
      await moveDown(phone, _a);
      await _settle([phone, mac]);
      expect(mac.movedDown(_a), isTrue);
      // The phone, offline, moves it down again; later the Mac pins it.
      phone.online = false;
      await moveDown(phone, _a);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await clearInboxMovedDown(mac.personal, _a);
      await _settle([mac]);
      phone.online = true;
      await _settle([phone, mac]);
      expect(phone.movedDown(_a), isFalse);
      expect(mac.movedDown(_a), isFalse);
      for (final device in [phone, mac]) {
        expect(device.personal.conflicts, isEmpty);
        expect(device.personal.pending, isEmpty);
      }
      // A plain delete of the value is written as a Move up with its time.
      await moveDown(phone, _a);
      await _settle([phone, mac]);
      final key = InboxProjection.movedDownKey(
        mac.projection.entityFor(mac.room(_a)),
      );
      await mac.personal.delete(key);
      await _settle([phone, mac]);
      expect(phone.personal.values[key], containsPair('until', 0));
      expect(phone.personal.values[key]?['at'], isA<int>());
      expect(phone.movedDown(_a), isFalse);
    });

    test('merged chat: the person moves down everywhere and any source '
        'raises it again', () async {
      final group = PersonGroup(
        id: 'p',
        name: 'Fictional person',
        members: [
          phone.personal.ref(phone.room(_a)),
          phone.personal.ref(phone.room(_c)),
        ],
        defaultRoomId: _a,
      );
      await phone.personal.putGroup(group);
      server.message(_a);
      server.message(_c);
      await _settle([phone, mac]);
      expect(mac.projection.entityFor(mac.room(_c)), 'person:p');
      await moveDown(phone, _a);
      await _settle([phone, mac]);
      expect(mac.movedDown(_a), isTrue);
      expect(mac.movedDown(_c), isTrue);
      // A message the server receives after the tap (the cutoff is the
      // tap time on the device clock).
      server.clock = DateTime.now().toUtc();
      server.message(_c);
      await _settle([phone, mac]);
      expect(mac.movedDown(_a), isFalse);
      expect(phone.movedDown(_a), isFalse);
    });

    test(
      'worker down: shown here at once, elsewhere once it is back',
      () async {
        server.message(_a);
        await _settle([phone, mac]);
        journal.workerOnline = false;
        await moveDown(phone, _a);
        await _settle([phone, mac]);
        expect(phone.movedDown(_a), isTrue);
        expect(mac.movedDown(_a), isFalse);
        journal
          ..workerOnline = true
          ..work();
        await _settle([phone, mac]);
        expect(mac.movedDown(_a), isTrue);
        expect(phone.personal.pending, isEmpty);
      },
    );

    test('an untrusted device says the move stays on it', () async {
      server.message(_a);
      await _settle([phone, mac]);
      journal.trusted.remove('mac');
      mac.personal.ignoredByWorker = true;
      await moveDown(mac, _a);
      await _settle([phone, mac]);
      expect(phone.movedDown(_a), isFalse);
      expect(mac.personal.pending, isNotEmpty);
      expect(
        movedDownLocalOnlyNotice(mac.personal, down: true),
        contains('this device only'),
      );
      expect(movedDownLocalOnlyNotice(phone.personal, down: true), isNull);
    });
  });

  group('Mark as read', () {
    test(
      'inbox menu: newest event is a reaction to the user\'s message',
      () async {
        final own = server.message(_a, sender: _owner);
        server.add(
          _a,
          EventTypes.Reaction,
          content: {
            'm.relates_to': {
              'rel_type': RelationshipTypes.reaction,
              'event_id': own.eventId,
              'key': '👍',
            },
          },
          counts: true,
        );
        await _settle([phone, mac]);
        expect(phone.unread(_a), isTrue);
        expect(mac.unread(_a), isTrue);
        await markInboxRowRead(phone.personal, phone.room(_a));
        await _settle([phone, mac]);
        expect(server.count(_a), 0);
        expect(mac.unread(_a), isFalse);
      },
    );

    // The chat page's automatic marker at the bottom of the live timeline.
    Future<void> readInChat(_Device device, String id) async {
      final target = chatReadMarkerTarget(
        device.room(id),
        device.timeline(id),
      )!;
      await device.room(id).setReadMarker(target, mRead: target);
    }

    for (final (name, add) in <(String, void Function())>[
      (
        'a reaction',
        () => server.add(
          _a,
          EventTypes.Reaction,
          content: {
            'm.relates_to': {
              'rel_type': RelationshipTypes.reaction,
              'event_id': server.rooms[_a]![1].event.eventId,
              'key': '👍',
            },
          },
          counts: true,
        ),
      ),
      (
        // A bridge edits its call notice when the call ends.
        'the edit of a call notice after a voice call',
        () {
          final call = server.add(
            _a,
            EventTypes.Message,
            sender: _bot,
            content: {'msgtype': MessageTypes.Notice, 'body': 'Incoming call'},
            counts: true,
          );
          server.add(
            _a,
            EventTypes.Message,
            sender: _bot,
            content: {
              'msgtype': MessageTypes.Notice,
              'body': '* Missed call',
              'm.new_content': {
                'msgtype': MessageTypes.Notice,
                'body': 'Missed call',
              },
              'm.relates_to': {
                'rel_type': RelationshipTypes.edit,
                'event_id': call.eventId,
              },
            },
            counts: true,
          );
        },
      ),
      (
        'call signalling after the last message',
        () {
          server.message(_a);
          server.add(
            _a,
            EventTypes.CallHangup,
            content: {'call_id': 'fixture', 'version': '1'},
            counts: true,
          );
        },
      ),
      (
        'a redaction',
        () {
          final gone = server.message(_a);
          server.add(
            _a,
            EventTypes.Redaction,
            content: {'redacts': gone.eventId},
            counts: true,
          );
        },
      ),
      (
        'a hidden state event after the unread message',
        () {
          server.message(_a);
          server.add(
            _a,
            'm.room.topic',
            stateKey: '',
            content: {'topic': 'Fictional'},
          );
        },
      ),
    ]) {
      test('chat page at the bottom: newest event is $name', () async {
        add();
        await _settle([phone, mac]);
        expect(phone.unread(_a), isTrue);
        await readInChat(phone, _a);
        await _settle([phone, mac]);
        expect(server.count(_a), 0);
        expect(phone.unread(_a), isFalse);
        expect(mac.unread(_a), isFalse);
      });
    }

    test('m7: the incognito reopen position stays on a row while the marker '
        'goes to a newer reaction', () async {
      final message = server.message(_a);
      server.add(
        _a,
        EventTypes.Reaction,
        content: {
          'm.relates_to': {
            'rel_type': RelationshipTypes.reaction,
            'event_id': message.eventId,
            'key': '👍',
          },
        },
        counts: true,
      );
      await _settle([phone, mac]);
      final events = phone.timeline(_a);
      final target = chatReadMarkerTarget(phone.room(_a), events)!;
      expect(
        events.firstWhere((event) => event.eventId == target).type,
        EventTypes.Reaction,
      );
      final row = newestSeenRow(events)!;
      expect(row.eventId, message.eventId);
      expect(row.isVisibleInGui, isTrue);
    });

    test('merged chat: a source whose newest event is a reaction', () async {
      server.message(_c);
      final own = server.message(_c, sender: _owner);
      server.add(
        _c,
        EventTypes.Reaction,
        content: {
          'm.relates_to': {
            'rel_type': RelationshipTypes.reaction,
            'event_id': own.eventId,
            'key': '👍',
          },
        },
        counts: true,
      );
      await _settle([phone, mac]);
      final events = phone.timeline(_c);
      // The newest row of the source is the user's own message.
      final row = events.firstWhere((e) => e.type == EventTypes.Message);
      final target = sourceReadTarget(row, newestRow: row, loaded: events);
      await phone.room(_c).setReadMarker(target.eventId, mRead: target.eventId);
      await _settle([phone, mac]);
      expect(server.count(_c), 0);
      expect(mac.unread(_c), isFalse);
      // A row further up the merged list is not the live end: no jump.
      final older = events.lastWhere((e) => e.type == EventTypes.Message);
      expect(
        sourceReadTarget(older, newestRow: row, loaded: events).eventId,
        older.eventId,
      );
    });

    test(
      'a Beeper-muted chat read on one device is read on the other',
      () async {
        for (final device in [phone, mac]) {
          device.room(_b).roomAccountData['com.beeper.mute'] = BasicEvent(
            type: 'com.beeper.mute',
            content: {'muted_until': -1},
          );
        }
        // Beeper does not count messages in a muted chat.
        server.add(
          _b,
          EventTypes.Message,
          content: {'msgtype': MessageTypes.Text, 'body': 'Fictional'},
          counts: false,
        );
        await _settle([phone, mac]);
        expect(chatLoomSilencedUnread(mac.room(_b)), isTrue);
        await markInboxRowRead(phone.personal, phone.room(_b));
        await _settle([phone, mac]);
        expect(chatLoomSilencedUnread(phone.room(_b)), isFalse);
        expect(chatLoomSilencedUnread(mac.room(_b)), isFalse);
      },
    );

    test('offline: the marker fails and the chat stays unread', () async {
      server.message(_a);
      await _settle([phone, mac]);
      server.online = false;
      await expectLater(
        markInboxRowRead(phone.personal, phone.room(_a)),
        throwsStateError,
      );
      server.online = true;
      await _settle([phone, mac]);
      expect(mac.unread(_a), isTrue);
    });
  });
}
