// SPDX-License-Identifier: AGPL-3.0-or-later
// Fictional offline stand-ins for the watch bridge tests: no platform calls,
// no network, no account storage.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:chatloom/config/setting_keys.dart';
import 'package:chatloom/personal/message_notification.dart';
import 'package:chatloom/personal/personal_client.dart';
import 'package:chatloom/personal/storage/personal_store.dart';
import 'package:chatloom/personal/wear/watch_bridge.dart';
import 'package:chatloom/personal/wear/watch_requests.dart';
import 'package:chatloom/personal/wear/watch_transport.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:matrix/src/models/timeline_chunk.dart';
import 'package:personal_core/personal_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../notion/conversation_test_support.dart';

const owner = '@owner:example.invalid';
const anna = '@anna:example.invalid';
const bot = '@bridge:example.invalid';

class MemoryStore implements PersonalStore {
  final records = <String, Map<String, dynamic>>{};
  bool failing = false;

  void _check() {
    if (failing) throw StateError('Fictional storage failure');
  }

  @override
  Future<Map<String, Map<String, dynamic>>> readPrefix(String prefix) async {
    _check();
    return {
      for (final entry in records.entries)
        if (entry.key.startsWith(prefix)) entry.key: entry.value,
    };
  }

  @override
  Future<Map<String, dynamic>?> get(String key) async {
    _check();
    return records[key];
  }

  @override
  Future<void> put(String key, Map<String, dynamic> value) async {
    _check();
    // As the real store: what is not JSON fails here, not in production.
    records[key] = jsonDecode(jsonEncode(value)) as Map<String, dynamic>;
  }

  @override
  Future<void> delete(String key) async {
    _check();
    records.remove(key);
  }

  @override
  Future<void> close() async {}
}

class WatchDatabase extends ConversationDatabase {
  final events = <Event>[];

  /// Downloaded media by address.
  final media = <Uri, Uint8List>{};
  @override
  int get maxFileSize => 1024 * 1024;
  @override
  Future<Uint8List?> getFile(Uri mxcUri) async => media[mxcUri];
  @override
  Future<List<Event>> getEventList(
    Room room, {
    int start = 0,
    bool onlySending = false,
    int? limit,
  }) async => [
    for (final event in events)
      if (event.room.id == room.id) event,
  ];
  @override
  Future<Event?> getEventById(String eventId, Room room) async => events
      .where((event) => event.eventId == eventId && event.room.id == room.id)
      .firstOrNull;
}

class WatchClient extends Client {
  WatchClient() : this._(WatchDatabase());
  WatchClient._(this.fixtures)
    : super('offline watch fixture', database: fixtures);
  final WatchDatabase fixtures;
  bool loggedIn = true;
  @override
  String get userID => owner;
  @override
  String? get deviceID => 'FIXTUREDEVICE';
  @override
  bool isLogged() => loggedIn;
  @override
  Map<String, List<String>> get directChats => {
    anna: [for (final room in rooms) room.id],
  };
}

class WatchRoom extends ConversationRoom {
  WatchRoom(super.client, super.id, {super.network, String title = 'Anna'}) {
    state(EventTypes.RoomName, {'name': title});
  }

  /// What the server was asked to send, in order.
  final sent = <({String txid, String text, String? reply, String? thread})>[];
  final failures = <Object>[];
  final files =
      <({String txid, MatrixFile file, Map<String, dynamic>? extra})>[];
  final readMarkers = <({String id, bool? public})>[];
  final reactionTransactions = <String?>[];

  /// Holds sends on the "network" until completed.
  Completer<void>? gate;
  int timelines = 0;

  /// Older messages, one page per history request.
  final pages = <List<Event>>[];

  @override
  Future<Timeline> getTimeline({
    void Function(int)? onChange,
    void Function(int)? onRemove,
    void Function(int)? onInsert,
    void Function()? onNewEvent,
    void Function()? onUpdate,
    String? eventContextId,
    int? limit = Room.defaultHistoryCount,
  }) async {
    timelines++;
    return WatchTimeline(this, [...sourceEvents], [...pages]);
  }

  @override
  Future<Event?> getEventById(String eventID) async =>
      sourceEvents.where((event) => event.eventId == eventID).firstOrNull;

  @override
  Future<String?> sendTextEvent(
    String message, {
    String? txid,
    Event? inReplyTo,
    String? editEventId,
    bool parseMarkdown = true,
    bool parseCommands = true,
    String msgtype = MessageTypes.Text,
    String? threadRootEventId,
    String? threadLastEventId,
    StringBuffer? commandStdout,
    bool addMentions = true,
    bool displayPendingEvent = true,
  }) async {
    sent.add((
      txid: txid!,
      text: message,
      reply: inReplyTo?.eventId,
      thread: threadRootEventId,
    ));
    await gate?.future;
    if (failures.isNotEmpty) throw failures.removeAt(0);
    return '\$event-${sent.length}';
  }

  @override
  Future<String?> sendFileEvent(
    MatrixFile file, {
    String? txid,
    Event? inReplyTo,
    String? editEventId,
    int? shrinkImageMaxDimension,
    MatrixImageFile? thumbnail,
    Map<String, dynamic>? extraContent,
    String? threadRootEventId,
    String? threadLastEventId,
    bool displayPendingEvent = true,
  }) async {
    files.add((txid: txid!, file: file, extra: extraContent));
    await gate?.future;
    if (failures.isNotEmpty) throw failures.removeAt(0);
    return '\$file-${files.length}';
  }

  @override
  Future<String?> sendReaction(String eventId, String key, {String? txid}) {
    reactionTransactions.add(txid);
    return super.sendReaction(eventId, key, txid: txid);
  }

  @override
  Future<void> setReadMarker(
    String? eventId, {
    String? mRead,
    bool? public,
  }) async => readMarkers.add((id: eventId!, public: public));

  Event last(String id, String text, {int minute = 40, bool outgoing = false}) {
    final event = message(id, text, minute: minute, outgoing: outgoing);
    return lastEvent = event;
  }
}

class WatchTimeline extends Timeline {
  WatchTimeline(Room room, List<Event> events, this.pages)
    : super(
        room: room,
        chunk: TimelineChunk(events: events),
      );
  final List<List<Event>> pages;
  @override
  bool get canRequestHistory => pages.isNotEmpty;
  @override
  Future<void> requestHistory({
    int historyCount = Room.defaultHistoryCount,
    StateFilter? filter,
  }) async => events.addAll(pages.removeAt(0));
}

class FakeTransport implements WatchTransport {
  WatchRequestHandler? handler;
  int readyCalls = 0;
  int nodeCalls = 0;
  List<WatchNode> connected = const [
    WatchNode(id: 'watch-1', name: 'Fictional Watch', nearby: true),
  ];
  Object? nodeFailure;
  final published = <Map<String, dynamic>>[];
  final events = <({Map<String, dynamic> event, List<String> nodes})>[];
  final files = <({String request, String path, bool existed})>[];
  final shrunk = <int>[];

  @override
  void listen(WatchRequestHandler handler) => this.handler = handler;
  @override
  Future<void> ready() async => readyCalls++;
  @override
  Future<List<WatchNode>> nodes() async {
    nodeCalls++;
    if (nodeFailure != null) throw nodeFailure!;
    return connected;
  }

  @override
  Future<void> publishInbox(String json) async =>
      published.add(jsonDecode(json) as Map<String, dynamic>);
  @override
  Future<void> event(String json, Iterable<String> nodeIds) async => events.add(
    (event: jsonDecode(json) as Map<String, dynamic>, nodes: nodeIds.toList()),
  );
  @override
  Future<void> sendFile(String nodeId, String requestId, String path) async =>
      files.add((
        request: requestId,
        path: path,
        existed: File(path).existsSync(),
      ));
  @override
  Future<Uint8List> shrinkImage(
    Uint8List bytes, {
    required int maxPx,
    required int maxBytes,
  }) async {
    shrunk.add(maxPx);
    return Uint8List.fromList([1, 2, 3]);
  }
}

class FakePhone extends WatchPhone {
  FakePhone(this.personal, this.temporary);
  PersonalClient personal;
  final Directory temporary;
  bool review = false;
  int catchUps = 0;
  int loads = 0;
  Object? loadFailure;
  final cleared = <String>[];

  @override
  PersonalClient personalOf(Client client) => personal;
  @override
  Future<void> loadInbox(Client client) async {
    loads++;
    if (loadFailure != null) throw loadFailure!;
    await personal.loadLocal();
  }

  @override
  Future<void> catchUp(Client client) async => catchUps++;
  @override
  Future<bool> needsTrustReview(Room room) async => review;
  @override
  Future<Directory> temporaryDirectory() async => temporary;
  @override
  Future<void> clearNotifications(Iterable<Room> rooms) async =>
      cleared.addAll(rooms.map((room) => room.id));
}

/// A phone with one signed-in account and one watch.
class WatchFixture {
  WatchFixture._(this.client, this.store, this.temporary) {
    personal = _open();
    phone = FakePhone(personal, temporary);
    bridge = WatchBridge(transport, phone: phone);
  }

  final WatchClient client;
  final MemoryStore store;
  final Directory temporary;
  final transport = FakeTransport();
  late PersonalClient personal;
  late FakePhone phone;
  late WatchBridge bridge;
  bool appLock = false;
  int _requests = 0;

  PersonalClient _open() {
    final personal = PersonalClient.forTesting(
      client,
      openStore: () async => store,
    );
    PersonalClient.debugUse(client, personal);
    return personal;
  }

  static Future<WatchFixture> create() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
    // The settings object outlives a test.
    await AppSettings.store.clear();
    final fixture = WatchFixture._(
      WatchClient(),
      MemoryStore(),
      Directory.systemTemp.createTempSync('watch-bridge-test'),
    );
    debugAppLockConfigured = () async => fixture.appLock;
    addTearDown(() {
      debugAppLockConfigured = null;
      WatchBridge.debugInstance = null;
      fixture.bridge.dispose();
      fixture.personal.dispose();
      fixture.temporary.deleteSync(recursive: true);
    });
    await fixture.attach();
    return fixture;
  }

  Future<void> attach() => bridge.attach(
    clients: () => [client],
    active: () => throw StateError('No app surface'),
  );

  /// The process ends and starts again: only stored records survive.
  Future<void> restart() {
    bridge.dispose();
    personal.dispose();
    personal = _open();
    phone = FakePhone(personal, temporary)
      ..review = phone.review
      ..loadFailure = phone.loadFailure;
    bridge = WatchBridge(transport, phone: phone);
    return attach();
  }

  Future<Map<String, dynamic>> request(
    String method, {
    Map<String, Object?> params = const {},
    bool secure = true,
    String node = 'watch-1',
  }) async =>
      jsonDecode(
            await transport.handler!(
              node,
              jsonEncode({
                'v': 1,
                'id': 'request-${++_requests}',
                'method': method,
                'secure': secure,
                'params': params,
              }),
            ),
          )
          as Map<String, dynamic>;

  Future<Map<String, dynamic>> ok(
    String method, {
    Map<String, Object?> params = const {},
    bool secure = true,
    String node = 'watch-1',
  }) async {
    final response = await request(
      method,
      params: params,
      secure: secure,
      node: node,
    );
    expect(response['ok'], isTrue, reason: '$method: ${response['error']}');
    return response['result'] as Map<String, dynamic>;
  }

  Future<String?> error(
    String method, {
    Map<String, Object?> params = const {},
    bool secure = true,
  }) async {
    final response = await request(method, params: params, secure: secure);
    expect(response['ok'], isFalse, reason: method);
    expect(response.keys.toSet(), {'v', 'id', 'ok', 'error'});
    return response['error'] as String?;
  }

  /// Merges [rooms] into the person [id], declared as DMs by their bridge.
  void merge(String id, String name, List<WatchRoom> rooms) {
    for (final room in rooms) {
      final network = PersonalClient.networkOf(room);
      room.setState(
        Event(
          room: room,
          type: 'm.bridge',
          stateKey: 'fixture',
          eventId: '\$bridge-${room.id}',
          senderId: bot,
          originServerTs: DateTime.utc(2026),
          content: {
            'bridgebot': bot,
            'protocol': {'id': network},
            'com.beeper.room_type.v2': 'dm',
          },
        ),
      );
      room.state(EventTypes.RoomMember, {'membership': 'join'}, key: bot);
      room.summary.mJoinedMemberCount = 3;
      room.summary.mInvitedMemberCount = 0;
    }
    personal.values['person:$id'] = PersonGroup(
      id: id,
      name: name,
      members: [for (final room in rooms) personal.ref(room)],
      defaultRoomId: rooms.first.id,
    ).toJson().cast<String, dynamic>();
  }
}

String action(int number) => 'action-fixture-$number';
