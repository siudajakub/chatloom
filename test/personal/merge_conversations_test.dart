// SPDX-License-Identifier: AGPL-3.0-or-later
// Offline fixtures: fictional bridged rooms, no account, store or network.
import 'package:chatloom/config/setting_keys.dart';
import 'package:chatloom/pages/chat_list/chat_actions_menu.dart';
import 'package:chatloom/pages/chat_list/chat_list.dart'
    show
        chatMenuItems,
        clearInboxMovedDown,
        moveDownCutoff,
        moveInboxRowDown,
        moveInboxRowUp,
        movedDownRepairKey,
        repairStaleMovedDown;
import 'package:chatloom/personal/inbox_projection.dart';
import 'package:chatloom/personal/person_merge.dart';
import 'package:chatloom/personal/personal_client.dart';
import 'package:chatloom/personal/ui/merge_picker_sheet.dart';
import 'package:chatloom/personal/ui/notion_network_adapter.dart';
import 'package:chatloom/ui/notion/notion_theme.dart';
import 'package:chatloom/widgets/matrix.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';
import 'package:personal_core/personal_core.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _owner = '@fixture:example.invalid';
const _bot = '@bridge:example.invalid';
const _peer = '@person:example.invalid';

class _NoDatabase implements DatabaseApi {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected I/O');
}

/// Beeper bridges usually leave `m.direct` empty: no native DM mapping.
class _Client extends Client {
  _Client() : super('synthetic merge', database: _NoDatabase());
  @override
  String get userID => _owner;
  final direct = <String, List<String>>{};
  @override
  Map<String, List<String>> get directChats => direct;
}

void _state(
  Room room,
  String type,
  Map<String, dynamic> content, {
  String key = '',
  String sender = _bot,
}) => room.setState(
  Event(
    room: room,
    type: type,
    stateKey: key,
    content: content,
    senderId: sender,
    eventId: '\$fixture-$type-$key',
    originServerTs: DateTime.utc(2026),
  ),
);

Room _room(
  _Client client,
  String id, {
  String network = 'whatsapp',
  String? kind = 'dm',
  bool technical = false,
  int minute = 0,
  String bridgeSender = _bot,
  String bot = _bot,
}) {
  final room = Room(
    id: '!$id:example.invalid',
    client: client,
    membership: Membership.join,
  );
  client.rooms.add(room);
  _state(room, EventTypes.RoomName, {
    'name': technical ? 'Bridge control' : 'Fictional $id',
  });
  _state(
    room,
    'm.bridge',
    {
      'bridgebot': bot,
      'protocol': {'id': network},
      'com.beeper.room_type.v2': ?kind,
    },
    key: 'fixture',
    sender: bridgeSender == _bot ? bot : bridgeSender,
  );
  final members = [_owner, bot, if (!technical) _peer];
  for (final member in members) {
    _state(room, EventTypes.RoomMember, {'membership': 'join'}, key: member);
  }
  room.summary.mJoinedMemberCount = members.length;
  room.summary.mInvitedMemberCount = 0;
  room.lastEvent = Event(
    room: room,
    type: EventTypes.Message,
    eventId: '\$last-$id',
    senderId: _peer,
    originServerTs: DateTime.utc(2026, 10, 19, 12, minute),
    content: {'msgtype': MessageTypes.Text, 'body': 'Fictional'},
  );
  return room;
}

/// Presentation adapter: values change at once, every change stays pending
/// until [ack] (the worker's acknowledgement), like the replica's metadata
/// slot. Replica coalescing itself has separate core tests.
class _Private extends PersonalClient {
  _Private(super.client)
    : super.forTesting(
        openStore: () async => throw StateError('No fixture files'),
      );
  bool available = true;
  @override
  bool get ready => available;
  @override
  Future<void> load() async {}
  var _ops = 0;
  final writes = <String>[];
  final local = <String, Map<String, dynamic>>{};
  final wrote = <String>{};

  @override
  Future<Map<String, dynamic>?> readLocalRecord(String key) async => local[key];

  @override
  Future<void> writeLocalRecord(String key, Map<String, dynamic> value) async {
    local[key] = value;
  }

  @override
  bool wroteCurrent(String entity) => wrote.contains(entity);

  void _stage(String kind, String key, Map<String, dynamic> payload) {
    pending.removeWhere((_, op) => op.entityId == key);
    final id = 'synthetic:${_ops++}';
    pending[id] = PersonalOperation(
      opId: id,
      kind: kind,
      entityId: key,
      payload: payload,
      createdAt: DateTime.utc(2026),
    );
  }

  @override
  Future<void> put(String key, Map<String, dynamic> value) async {
    writes.add('put $key');
    _stage('metadata.put', key, {'value': value});
    values[key] = value;
    notifyListeners();
  }

  @override
  Future<void> delete(String key) async {
    if (pending.values.any((op) => op.entityId == key)) {
      throw StateError('Metadata already awaiting acknowledgement');
    }
    writes.add('delete $key');
    _stage('metadata.delete', key, {});
    notifyListeners();
  }

  void ack(String key) {
    final ops = pending.values.where((op) => op.entityId == key).toList();
    for (final op in ops) {
      pending.remove(op.opId);
      if (op.kind == 'metadata.delete') values.remove(key);
    }
    notifyListeners();
  }
}

class _Matrix extends MatrixState {
  Client active;
  _Matrix(this.active);
  @override
  Client get client => active;
  @override
  Matrix get widget => Matrix(clients: [active], store: AppSettings.store);
}

Future<void> _flush() => Future<void>.delayed(Duration.zero);

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
  });

  late _Client client;
  late _Private personal;
  late Room whatsapp, telegram, signal, group, technical;
  setUp(() {
    client = _Client();
    whatsapp = _room(client, 'wa', minute: 3);
    telegram = _room(client, 'tg', network: 'telegram', minute: 2);
    signal = _room(client, 'sig', network: 'signal', minute: 1);
    group = _room(client, 'grp', network: 'telegram', kind: 'group');
    technical = _room(client, 'ctl', technical: true);
    personal = _Private(client);
  });
  tearDown(() {
    personal.dispose();
    PersonalClient.unmergeAcknowledgementWait = const Duration(seconds: 20);
  });

  test('a saved merge of bridged DMs without m.direct is one inbox row', () {
    // Regression: merge validity required native m.direct, which Beeper
    // bridges do not write, so every saved merge silently did nothing.
    expect(client.directChats, isEmpty);
    final saved = PersonGroup(
      id: 'person-a',
      name: 'Fictional person',
      members: [personal.ref(whatsapp), personal.ref(telegram)],
      defaultRoomId: whatsapp.id,
    );
    personal.values['person:person-a'] = saved.toJson().cast<String, dynamic>();
    final projection = InboxProjection(personal);
    final rows = projection.rooms(client.rooms);
    expect(rows.where((r) => r == whatsapp || r == telegram), [whatsapp]);
    expect(projection.groupFor(telegram)?.id, 'person-a');
    expect(projection.groupById('person-a'), isNotNull);
    expect(projection.displayName(whatsapp), 'Fictional person');
    expect(notionRoomNetworks(projection, whatsapp), {'whatsapp', 'telegram'});
  });

  test('an explicitly declared network group still never merges', () {
    personal.values['person:bad'] = PersonGroup(
      id: 'bad',
      name: 'Fictional person',
      members: [personal.ref(whatsapp), personal.ref(group)],
      defaultRoomId: whatsapp.id,
    ).toJson().cast<String, dynamic>();
    final projection = InboxProjection(personal);
    expect(projection.groupFor(group), isNull);
    expect(projection.groupFor(whatsapp), isNull);
    expect(InboxProjection.mergeable(group), isFalse);
    expect(InboxProjection.mergeable(whatsapp), isTrue);
    expect(personal.values, contains('person:bad'));
  });

  test('forged bridge state from a non-bot member never grants a merge', () {
    final forged = _room(client, 'forged', bridgeSender: _peer);
    expect(forged.isDirectChatForDisplay, isTrue); // presentation only
    expect(InboxProjection.mergeable(forged), isFalse);
    personal.values['person:forged'] = PersonGroup(
      id: 'forged',
      name: 'Fictional person',
      members: [personal.ref(whatsapp), personal.ref(forged)],
      defaultRoomId: whatsapp.id,
    ).toJson().cast<String, dynamic>();
    expect(InboxProjection(personal).groupFor(forged), isNull);
    expect(
      mergeCandidates(personal, anchor: whatsapp).map((c) => c.entityId),
      isNot(contains(forged.id)),
    );
    expect(
      () => planMerge(personal, [whatsapp, forged], anchor: whatsapp),
      throwsArgumentError,
    );
    // A later group declaration by anyone also rules the bot's DM out.
    _state(
      whatsapp,
      'com.beeper.bridge',
      {
        'bridgebot': _bot,
        'protocol': {'id': 'whatsapp'},
        'com.beeper.room_type.v2': 'group',
      },
      key: 'other',
      sender: _peer,
    );
    expect(InboxProjection.mergeable(whatsapp), isFalse);
  });

  test('a 2-member bridged group without a room type never merges', () {
    // Its bot declares the DMs (`dm`) elsewhere, as every bridgev2 bridge
    // does; it leaves groups and channels undeclared.
    final pair = _room(client, 'pair', network: 'telegram', kind: null);
    expect(pair.isDirectChatForDisplay, isFalse);
    expect(InboxProjection.mergeable(pair), isFalse);
    expect(
      () => planMerge(personal, [whatsapp, pair], anchor: whatsapp),
      throwsArgumentError,
    );
    // A stale native m.direct entry does not turn it into a DM either.
    client.direct[_peer] = [pair.id];
    expect(pair.isDirectChatForDisplay, isFalse);
    expect(InboxProjection.mergeable(pair), isFalse);
  });

  test('a bridge that never declares kinds keeps the legacy rule', () {
    const legacyBot = '@legacy-bridge:example.invalid';
    final pair = _room(
      client,
      'legacy',
      network: 'telegram',
      kind: null,
      bot: legacyBot,
    );
    expect(pair.isDirectChatForDisplay, isTrue); // complete member list
    expect(InboxProjection.mergeable(pair), isFalse);
    // A native m.direct mapping keeps such a chat mergeable.
    client.direct[_peer] = [pair.id];
    expect(InboxProjection.mergeable(pair), isTrue);
  });

  test('an unacknowledged merge cannot be unmerged silently', () async {
    PersonalClient.unmergeAcknowledgementWait = const Duration(
      milliseconds: 50,
    );
    final plan = planMerge(personal, [whatsapp, telegram], anchor: whatsapp);
    await applyMerge(personal, plan);
    final removal = personal.removeGroup(plan.group.id);
    expect(InboxProjection(personal).groupFor(whatsapp), isNull);
    await expectLater(removal, throwsStateError);
    // Shown again, nothing staged: the user sees it is still merged.
    expect(InboxProjection(personal).groupFor(whatsapp)?.id, plan.group.id);
    expect(personal.writes, isNot(contains('delete person:${plan.group.id}')));
  });

  test('picker candidates: DMs and persons only, local search', () {
    personal.values['nickname:${signal.id}'] = {'name': 'Private nickname'};
    final candidates = mergeCandidates(personal, anchor: whatsapp);
    final ids = candidates.map((c) => c.entityId).toList();
    expect(ids, [telegram.id, signal.id]); // newest first, anchor excluded
    expect(ids, isNot(contains(group.id)));
    expect(ids, isNot(contains(technical.id)));
    String only(String query) =>
        candidates.where((c) => c.matches(query)).single.entityId;
    expect(only('TELEGRAM'), telegram.id);
    expect(only('private nick'), signal.id);
    expect(candidates.where((c) => c.matches('fictional sig')).length, 1);
    expect(candidates.where((c) => c.matches('nobody')), isEmpty);
  });

  test(
    'merge shows one row at once; unmerge right after it restores',
    () async {
      final plan = planMerge(personal, [whatsapp, telegram], anchor: whatsapp);
      expect(plan.createsGroup, isTrue);
      await applyMerge(personal, plan);
      var projection = InboxProjection(personal);
      final rows = projection.rooms(client.rooms);
      expect(rows, contains(whatsapp));
      expect(rows, isNot(contains(telegram)));
      final merged = projection.groupFor(whatsapp)!;
      expect(merged.members.map((m) => m.roomId), [whatsapp.id, telegram.id]);
      expect(merged.name, 'Fictional wa');
      // Opening the person resolves both sources (route lookup).
      expect(projection.groupById(merged.id)?.members, hasLength(2));

      // The merge still awaits its acknowledgement: unmerge must not fail.
      final removal = personal.removeGroup(merged.id);
      projection = InboxProjection(personal);
      expect(projection.rooms(client.rooms), containsAll([whatsapp, telegram]));
      expect(personal.writes, isNot(contains('delete person:${merged.id}')));
      personal.ack('person:${merged.id}');
      await removal;
      expect(personal.writes, contains('delete person:${merged.id}'));
      expect(personal.groups, isEmpty); // hidden while the delete is pending
      personal.ack('person:${merged.id}');
      expect(personal.values, isNot(contains('person:${merged.id}')));
      expect(
        InboxProjection(personal).rooms(client.rooms),
        containsAll([whatsapp, telegram]),
      );
    },
  );

  test('undo before acknowledgement cancels nothing it cannot', () async {
    final plan = planMerge(personal, [whatsapp, telegram], anchor: whatsapp);
    await applyMerge(personal, plan);
    final undo = undoMerge(personal, plan);
    expect(InboxProjection(personal).groupFor(whatsapp), isNull);
    // Merging again before the delete is staged cancels the removal.
    await personal.putGroup(plan.group);
    await undo;
    expect(InboxProjection(personal).groupFor(whatsapp)?.id, plan.group.id);
    expect(personal.writes, isNot(contains('delete person:${plan.group.id}')));
  });

  test(
    'adding a chat to a merged person keeps its id; persons unite',
    () async {
      final first = planMerge(personal, [whatsapp, telegram], anchor: whatsapp);
      await applyMerge(personal, first);
      personal.ack('person:${first.group.id}');
      final candidates = mergeCandidates(personal, anchor: signal);
      final person = candidates.singleWhere((c) => c.group != null);
      expect(person.entityId, 'person:${first.group.id}');
      expect(person.networks, {'whatsapp', 'telegram'});
      final extend = planMerge(personal, [
        signal,
        ...person.sources,
      ], anchor: signal);
      expect(extend.createsGroup, isFalse);
      expect(extend.group.id, first.group.id);
      expect(extend.group.members, hasLength(3));
      expect(extend.absorbed, isEmpty);
      await applyMerge(personal, extend);
      expect(
        InboxProjection(personal)
            .rooms(client.rooms)
            .where((r) => [whatsapp, telegram, signal].contains(r)),
        hasLength(1),
      );
      await undoMerge(personal, extend);
      expect(InboxProjection(personal).groupFor(signal), isNull);
      expect(InboxProjection(personal).groupFor(telegram)?.id, first.group.id);
    },
  );

  test('two merged persons merge into one; the other is unmerged', () async {
    final extra = _room(client, 'ig', network: 'instagram');
    final a = planMerge(personal, [whatsapp, telegram], anchor: whatsapp);
    await applyMerge(personal, a);
    personal.ack('person:${a.group.id}');
    final b = planMerge(personal, [signal, extra], anchor: signal);
    await applyMerge(personal, b);
    personal.ack('person:${b.group.id}');
    final both = planMerge(personal, [whatsapp, signal], anchor: whatsapp);
    expect(both.group.id, a.group.id);
    expect(both.absorbed.single.id, b.group.id);
    expect(both.group.members, hasLength(4));
    await applyMerge(personal, both);
    await _flush();
    expect(personal.groups.map((g) => g.id), [a.group.id]);
    expect(InboxProjection(personal).groupFor(extra)?.id, a.group.id);
  });

  test('a network group or another account cannot be planned', () {
    expect(
      () => planMerge(personal, [whatsapp, group], anchor: whatsapp),
      throwsArgumentError,
    );
    final other = _Client();
    final foreign = _room(other, 'foreign');
    expect(
      () => planMerge(personal, [whatsapp, foreign], anchor: whatsapp),
      throwsArgumentError,
    );
    expect(() => planMerge(personal, [whatsapp]), throwsArgumentError);
  });

  test('long-press menu: read state, pin, mute, archive, merge, ignore', () {
    List<String> labels(Room room) => [
      for (final item in chatMenuItems(
        personal,
        room,
        pinLabel: 'Pin',
        unpinLabel: 'Unpin',
      ))
        item.label,
    ];
    expect(labels(whatsapp), [
      'Mark as unread',
      'Pin',
      'Mute…',
      'Archive',
      'Merge…',
      'Move to Aside',
      'Ignore chat',
    ]);
    personal.values['person:p'] = PersonGroup(
      id: 'p',
      name: 'Fictional person',
      members: [personal.ref(whatsapp), personal.ref(telegram)],
      defaultRoomId: whatsapp.id,
    ).toJson().cast<String, dynamic>();
    expect(labels(telegram), [
      'Mark as unread',
      'Pin',
      'Mute…',
      'Archive',
      'Unmerge',
      'Move to Aside',
      'Ignore chat',
    ]);
    final groupMenu = chatMenuItems(
      personal,
      group,
      pinLabel: 'Pin',
      unpinLabel: 'Unpin',
    );
    expect(
      groupMenu.singleWhere((i) => i.action == ChatMenuAction.merge).enabled,
      isFalse,
    );
    personal.available = false;
    expect(
      chatMenuItems(
        personal,
        signal,
        pinLabel: 'Pin',
        unpinLabel: 'Unpin',
      ).where((i) => i.enabled).map((i) => i.label),
      // Read state is room account data / a receipt, and the Mute menu
      // still opens the notification settings without private sync.
      ['Mark as unread', 'Mute…'],
    );
    personal.available = true;
    // A muted, archived chat offers the way back; the mute ends by itself.
    personal.values['org:${signal.id}'] = {
      'muted': true,
      'mutedUntil': DateTime.now()
          .add(const Duration(hours: 1))
          .toUtc()
          .toIso8601String(),
      'archived': true,
    };
    expect(labels(signal), containsAll(['Unmute', 'Unarchive']));
    personal.values['org:${signal.id}'] = {
      'muted': true,
      'mutedUntil': DateTime.now()
          .subtract(const Duration(minutes: 1))
          .toUtc()
          .toIso8601String(),
    };
    expect(labels(signal), containsAll(['Mute…', 'Archive']));
    expect(
      muteMenuItems(
        canMute: false,
      ).where((i) => i.enabled).map((i) => i.action),
      [MuteChoice.settings],
    );
    expect(muteMenuItems(canMute: true).map((i) => i.label), [
      'For 1 hour',
      'For 8 hours',
      'For 1 week',
      'Until I unmute',
      'Notification settings…',
    ]);
  });

  test('Move down: an unread chat sorts among read ones until its next '
      'message, still unread', () async {
    List<String> labels(Room room) => [
      for (final item in chatMenuItems(
        personal,
        room,
        pinLabel: 'Pin',
        unpinLabel: 'Unpin',
      ))
        item.label,
    ];
    List<Room> order() => InboxProjection(
      personal,
    ).rooms(client.rooms).where((r) => r != group).toList();
    InboxRecord record(Room room) => InboxProjection(personal).recordFor(room);
    // Read chats offer no Move down.
    expect(labels(signal), isNot(contains('Move down')));
    expect(order(), [whatsapp, telegram, signal]);
    signal.notificationCount = 2;
    expect(order(), [signal, whatsapp, telegram]);
    expect(labels(signal), [
      'Mark as read',
      'Pin',
      'Move down',
      'Mute…',
      'Archive',
      'Merge…',
      'Move to Aside',
      'Ignore chat',
    ]);
    expect(
      chatMenuItems(
        personal,
        signal,
        pinLabel: 'Pin',
        unpinLabel: 'Unpin',
      ).singleWhere((i) => i.action == ChatMenuAction.moveDown).enabled,
      isTrue,
    );

    await moveInboxRowDown(personal, signal.id, record(signal).lastActivity!);
    // One private synced write; no receipt, the chat stays unread.
    expect(personal.writes, ['put ${InboxProjection.movedDownKey(signal.id)}']);
    expect(
      personal.values[InboxProjection.movedDownKey(signal.id)],
      containsPair(
        'until',
        DateTime.utc(2026, 10, 19, 12, 1).millisecondsSinceEpoch,
      ),
    );
    // When the user asked: the later request wins between devices.
    expect(
      personal.values[InboxProjection.movedDownKey(signal.id)]!['at'],
      isA<int>(),
    );
    expect(order(), [whatsapp, telegram, signal]);
    expect(record(signal).unread, isTrue);
    expect(record(signal).unreadCount, 2);
    expect(record(signal).movedDown, isTrue);
    expect(signal.notificationCount, 2);
    expect(labels(signal), contains('Move up'));
    expect(labels(signal), isNot(contains('Move down')));

    // Move up takes it back without touching the read state.
    await moveInboxRowUp(personal, signal.id);
    expect(order(), [signal, whatsapp, telegram]);
    expect(labels(signal), contains('Move down'));
    await moveInboxRowDown(personal, signal.id, record(signal).lastActivity!);
    expect(order(), [whatsapp, telegram, signal]);

    // A newer message raises it again.
    signal.lastEvent = Event(
      room: signal,
      type: EventTypes.Message,
      eventId: '\$newer-sig',
      senderId: _peer,
      originServerTs: DateTime.utc(2026, 10, 19, 12, 5),
      content: {'msgtype': MessageTypes.Text, 'body': 'Fictional'},
    );
    expect(order(), [signal, whatsapp, telegram]);
    expect(record(signal).movedDown, isFalse);
    expect(labels(signal), contains('Move down'));
  });

  test('Move down is only for chats the unread rule raises', () async {
    List<String> labels(Room room) => [
      for (final item in chatMenuItems(
        personal,
        room,
        pinLabel: 'Pin',
        unpinLabel: 'Unpin',
      ))
        item.label,
    ];
    signal.notificationCount = 1;
    // Pinned: pins sort on their own.
    personal.values['org:${signal.id}'] = {'pinOrder': 0};
    expect(labels(signal), isNot(contains('Move down')));
    // Muted: never raised.
    personal.values['org:${signal.id}'] = {'muted': true};
    expect(labels(signal), isNot(contains('Move down')));
    personal.values.remove('org:${signal.id}');
    expect(labels(signal), contains('Move down'));
    // Without private sync the row stays visible but disabled.
    personal.available = false;
    expect(
      chatMenuItems(
        personal,
        signal,
        pinLabel: 'Pin',
        unpinLabel: 'Unpin',
      ).singleWhere((i) => i.action == ChatMenuAction.moveDown).enabled,
      isFalse,
    );
    personal.available = true;

    // Pinning or marking unread forgets a Move down; an inert value is
    // left alone.
    await clearInboxMovedDown(personal, signal.id);
    expect(personal.writes, isEmpty);
    final activity = InboxProjection(personal).recordFor(signal).lastActivity!;
    await moveInboxRowDown(personal, signal.id, activity);
    expect(InboxProjection(personal).recordFor(signal).movedDown, isTrue);
    await clearInboxMovedDown(personal, signal.id);
    expect(InboxProjection(personal).recordFor(signal).movedDown, isFalse);
    expect(
      personal.values[InboxProjection.movedDownKey(signal.id)],
      containsPair('until', 0),
    );
    personal.writes.clear();
    await clearInboxMovedDown(personal, signal.id);
    expect(personal.writes, isEmpty);
  });

  test('Move down from a device behind on sync still covers what the '
      'other devices already show', () async {
    // The phone tapped Move down while its sync lagged: its newest synced
    // message is 12:01, but the server (and the Mac) already had 12:03.
    signal.notificationCount = 1;
    final stale = InboxProjection(personal).moveDownActivity(signal)!;
    final tap = DateTime.utc(2026, 10, 19, 12, 4);
    expect(moveDownCutoff(stale, now: tap), tap);
    await moveInboxRowDown(
      personal,
      signal.id,
      moveDownCutoff(stale, now: tap),
    );

    // The receiving device has the 12:03 message: still moved down.
    signal.lastEvent = Event(
      room: signal,
      type: EventTypes.Message,
      eventId: '\$already-on-server',
      senderId: _peer,
      originServerTs: DateTime.utc(2026, 10, 19, 12, 3),
      content: {'msgtype': MessageTypes.Text, 'body': 'Fictional'},
    );
    expect(InboxProjection(personal).recordFor(signal).movedDown, isTrue);

    // A message the server gets after the tap raises it again.
    signal.lastEvent = Event(
      room: signal,
      type: EventTypes.Message,
      eventId: '\$after-tap',
      senderId: _peer,
      originServerTs: DateTime.utc(2026, 10, 19, 12, 5),
      content: {'msgtype': MessageTypes.Text, 'body': 'Fictional'},
    );
    expect(InboxProjection(personal).recordFor(signal).movedDown, isFalse);

    // A clock behind the newest message never moves the cutoff back.
    expect(moveDownCutoff(stale, now: DateTime.utc(2026, 10, 19, 11)), stale);
  });

  test(
    'one-time repair re-covers a stale Move down this device wrote',
    () async {
      // An older version stored the newest message this (lagging) device
      // knew; after a sync it is still the newest, so nothing gets buried.
      signal.notificationCount = 1;
      final key = InboxProjection.movedDownKey(signal.id);
      final known = InboxProjection(personal).moveDownActivity(signal)!;
      personal.values[key] = {'until': known.millisecondsSinceEpoch};
      personal.wrote.add(key);
      final now = known.add(const Duration(hours: 1));
      expect(await repairStaleMovedDown(personal, [signal], now: now), 1);
      // The cutoff moves to now; the request keeps its original time, so
      // the repair never outranks a later change from another device.
      expect(personal.values[key], {
        'until': now.millisecondsSinceEpoch,
        'at': known.millisecondsSinceEpoch,
      });
      expect(personal.local[movedDownRepairKey], {
        'at': now.millisecondsSinceEpoch,
        'repaired': 1,
      });

      // Once per account.
      personal.pending.clear();
      personal.values[key] = {'until': known.millisecondsSinceEpoch};
      personal.writes.clear();
      expect(await repairStaleMovedDown(personal, [signal], now: now), 0);
      expect(personal.writes, isEmpty);
    },
  );

  test('repair leaves raised rows and other devices\' writes alone', () async {
    signal.notificationCount = 1;
    final key = InboxProjection.movedDownKey(signal.id);
    final known = InboxProjection(personal).moveDownActivity(signal)!;
    final now = known.add(const Duration(hours: 1));

    // Written by another device: not this device's to rewrite.
    personal.values[key] = {'until': known.millisecondsSinceEpoch};
    expect(await repairStaleMovedDown(personal, [signal], now: now), 0);
    expect(personal.writes, isEmpty);

    // A newer message already raised the row: it stays raised.
    personal.local.clear();
    personal.wrote.add(key);
    personal.values[key] = {
      'until': known
          .subtract(const Duration(minutes: 1))
          .millisecondsSinceEpoch,
    };
    expect(await repairStaleMovedDown(personal, [signal], now: now), 0);
    expect(personal.writes, isEmpty);

    // Without private sync nothing runs and nothing is marked done.
    personal.local.clear();
    personal.available = false;
    expect(await repairStaleMovedDown(personal, [signal], now: now), 0);
    expect(personal.local, isEmpty);
  });

  test('Move down survives a different preview on a receiving device', () {
    final message = signal.lastEvent!;
    personal.values[InboxProjection.movedDownKey(signal.id)] = {
      'until': message.originServerTs.millisecondsSinceEpoch,
    };
    signal.notificationCount = 1;
    signal.lastEvent = Event(
      room: signal,
      type: EventTypes.refreshingLastEvent,
      eventId: '\$local-placeholder',
      senderId: _owner,
      originServerTs: message.originServerTs.add(const Duration(minutes: 8)),
      content: {},
    );
    final projection = InboxProjection(personal);
    expect(projection.moveDownActivity(signal), isNull);
    expect(projection.recordFor(signal).movedDown, isTrue);
    expect(projection.recordFor(signal).unread, isTrue);

    signal.lastEvent = Event(
      room: signal,
      type: EventTypes.Message,
      eventId: '\$new-server-message',
      senderId: _peer,
      originServerTs: message.originServerTs.add(const Duration(minutes: 1)),
      content: {'msgtype': MessageTypes.Text, 'body': 'Fictional'},
    );
    expect(projection.recordFor(signal).movedDown, isFalse);
  });

  test('Move down covers a merged person until any of its chats gets a '
      'newer message', () async {
    signal.lastEvent = Event(
      room: signal,
      type: EventTypes.Message,
      eventId: '\$later-sig',
      senderId: _peer,
      originServerTs: DateTime.utc(2026, 10, 19, 12, 4),
      content: {'msgtype': MessageTypes.Text, 'body': 'Fictional'},
    );
    personal.values['person:p'] = PersonGroup(
      id: 'p',
      name: 'Fictional person',
      members: [personal.ref(whatsapp), personal.ref(telegram)],
      defaultRoomId: whatsapp.id,
    ).toJson().cast<String, dynamic>();
    List<Room> order() => InboxProjection(
      personal,
    ).rooms(client.rooms).where((r) => r != group).toList();
    telegram.notificationCount = 1;
    expect(order(), [whatsapp, signal]);
    final projection = InboxProjection(personal);
    expect(projection.entityFor(telegram), 'person:p');
    // The menu of the person's row offers it for the whole person.
    expect(
      chatMenuItems(
        personal,
        whatsapp,
        pinLabel: 'Pin',
        unpinLabel: 'Unpin',
      ).map((i) => i.action),
      contains(ChatMenuAction.moveDown),
    );
    await moveInboxRowDown(
      personal,
      'person:p',
      projection.recordFor(whatsapp).lastActivity!,
    );
    expect(personal.writes, [
      'put ${InboxProjection.movedDownKey('person:p')}',
    ]);
    expect(order(), [signal, whatsapp]);
    expect(InboxProjection(personal).recordFor(telegram).unread, isTrue);
    // A newer message in the other source chat raises the person.
    telegram.lastEvent = Event(
      room: telegram,
      type: EventTypes.Message,
      eventId: '\$newer-tg',
      senderId: _peer,
      originServerTs: DateTime.utc(2026, 10, 19, 12, 6),
      content: {'msgtype': MessageTypes.Text, 'body': 'Fictional'},
    );
    expect(order(), [whatsapp, signal]);
  });

  test('a timed mute limits notifications until it ends', () {
    PersonalNotificationMode mode() =>
        InboxProjection(personal).notificationModeFor(whatsapp);
    String iso(Duration offset) =>
        DateTime.now().add(offset).toUtc().toIso8601String();
    expect(mode(), PersonalNotificationMode.all);
    personal.values['org:${whatsapp.id}'] = {
      'muted': true,
      'mutedUntil': iso(const Duration(hours: 1)),
      'notificationMode': 'all',
    };
    expect(mode(), PersonalNotificationMode.mentionsOnly);
    personal.values['org:${whatsapp.id}'] = {
      'muted': true,
      'mutedUntil': iso(const Duration(minutes: -1)),
    };
    expect(mode(), PersonalNotificationMode.all);
    // Muting never loosens a fully muted network default.
    personal.values['network-policy:whatsapp'] = {'notifications': 'muted'};
    personal.values['org:${whatsapp.id}'] = {'muted': true};
    expect(mode(), PersonalNotificationMode.muted);
    personal.values.remove('network-policy:whatsapp');
    personal.values.remove('org:${whatsapp.id}');
  });

  testWidgets('picker: search, select, confirm', (tester) async {
    final matrix = _Matrix(client);
    List<MergeCandidate>? result;
    await tester.pumpWidget(
      Provider<MatrixState>.value(
        value: matrix,
        child: MaterialApp(
          theme: NotionTheme.build(Brightness.dark),
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: TextButton(
                  onPressed: () async => result = await showMergePicker(
                    context,
                    personal: personal,
                    anchor: whatsapp,
                  ),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.text('Fictional tg'), findsOneWidget);
    expect(find.text('Fictional sig'), findsOneWidget);
    expect(find.text('Fictional grp'), findsNothing);
    final confirm = find.byKey(const ValueKey('merge-confirm'));
    expect(
      tester
          .widget<ButtonStyleButton>(
            find.descendant(
              of: confirm,
              matching: find.byWidgetPredicate((w) => w is ButtonStyleButton),
            ),
          )
          .onPressed,
      isNull,
    );
    await tester.enterText(find.byType(TextField), 'telegram');
    await tester.pumpAndSettle();
    expect(find.text('Fictional sig'), findsNothing);
    await tester.tap(find.text('Fictional tg'));
    await tester.pumpAndSettle();
    await tester.tap(confirm);
    await tester.pumpAndSettle();
    expect(result?.map((c) => c.entityId), [telegram.id]);
  });

  testWidgets('menu panel renders its items and returns the choice', (
    tester,
  ) async {
    ChatMenuAction? chosen;
    await tester.pumpWidget(
      MaterialApp(
        theme: NotionTheme.build(Brightness.dark),
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () async => chosen = await showChatActionsMenu(
                context,
                anchor: const Rect.fromLTWH(0, 100, 400, 64),
                title: 'Fictional chat',
                items: chatMenuItems(
                  personal,
                  whatsapp,
                  pinLabel: 'Pin',
                  unpinLabel: 'Unpin',
                ),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    for (final label in [
      'Mark as unread',
      'Pin',
      'Mute…',
      'Archive',
      'Merge…',
      'Move to Aside',
      'Ignore chat',
    ]) {
      expect(find.text(label), findsOneWidget);
    }
    for (final gone in ['Leave', 'More', 'Add tag', 'Notifications']) {
      expect(find.text(gone), findsNothing);
    }
    await tester.tap(find.text('Merge…'));
    await tester.pumpAndSettle();
    expect(chosen, ChatMenuAction.merge);
  });

  // ---------------------------------------------------------------------
  // Wave 5: merges survive, can be managed, and resolve overlaps.

  PersonGroup save(String id, List<Room> rooms, {Room? defaultRoom}) {
    final group = PersonGroup(
      id: id,
      name: 'Fictional person',
      members: [for (final room in rooms) personal.ref(room)],
      defaultRoomId: (defaultRoom ?? rooms.first).id,
    );
    personal.values['person:$id'] = group.toJson().cast<String, dynamic>();
    return group;
  }

  test('a left or deleted source keeps the person merged (FT-01)', () {
    final person = save('p', [whatsapp, telegram, signal]);
    client.rooms.remove(telegram); // left: the SDK drops the room
    var projection = InboxProjection(personal);
    expect(projection.groupFor(whatsapp)?.id, 'p');
    expect(projection.groupFor(signal)?.id, 'p');
    final rows = projection.rooms(client.rooms);
    expect(rows.where((r) => r == whatsapp || r == signal), [whatsapp]);
    expect(projection.displayName(signal), 'Fictional person');
    final statuses = {
      for (final source in projection.sourcesOf(person))
        source.member.roomId: source.status,
    };
    expect(statuses[telegram.id], PersonSourceStatus.inactive);
    expect(statuses[whatsapp.id], PersonSourceStatus.active);
    expect(notionRoomNetworks(projection, whatsapp), {'whatsapp', 'signal'});

    // Two chats, one gone: still the person (pins, name, notifications).
    personal.values.remove('person:p');
    save('two', [whatsapp, signal]);
    client.rooms.remove(signal);
    projection = InboxProjection(personal);
    expect(projection.entityFor(whatsapp), 'person:two');
    expect(projection.unreadCount(whatsapp), whatsapp.notificationCount);

    // An invitation is not a joined chat either.
    client.rooms.add(signal);
    signal.membership = Membership.invite;
    expect(InboxProjection(personal).groupFor(whatsapp)?.id, 'two');
    expect(InboxProjection(personal).groupFor(signal), isNull);
  });

  test('a source that became a group chat still never merges', () {
    save('p', [whatsapp, telegram]);
    _state(telegram, 'm.bridge', {
      'bridgebot': _bot,
      'protocol': {'id': 'telegram'},
      'com.beeper.room_type.v2': 'group',
    }, key: 'later');
    final projection = InboxProjection(personal);
    expect(projection.groupFor(whatsapp), isNull);
    expect(projection.groupFor(telegram), isNull);
    expect(projection.resolution.unsafe.single.id, 'p');
    // Merging again drops the group chat and repairs the person.
    final plan = planMerge(personal, [whatsapp, signal], anchor: whatsapp);
    expect(plan.group.id, 'p');
    expect(plan.group.members.map((m) => m.roomId), [whatsapp.id, signal.id]);
  });

  test('overlapping merges resolve the same way, none vanishes (FT-10)', () {
    // Two devices merged WhatsApp into two persons before the worker
    // confirmed either.
    save('b-pixel', [whatsapp, telegram]);
    save('a-mac', [whatsapp, signal]);
    final projection = InboxProjection(personal);
    expect(projection.groupFor(whatsapp)?.id, 'a-mac');
    expect(projection.groupFor(signal)?.id, 'a-mac');
    expect(projection.groupFor(telegram)?.id, 'b-pixel');
    final pixel = projection.groupById('b-pixel')!;
    final whatsappSource = projection
        .sourcesOf(pixel)
        .singleWhere((s) => s.member.roomId == whatsapp.id);
    expect(whatsappSource.status, PersonSourceStatus.elsewhere);
    expect(whatsappSource.owner?.id, 'a-mac');
    expect(projection.unreadCount(telegram), telegram.notificationCount);
    final rows = projection.rooms(client.rooms);
    expect(rows, contains(whatsapp)); // a-mac
    expect(rows, contains(telegram)); // b-pixel, its remaining chat
    expect(rows, isNot(contains(signal)));
  });

  test(
    'a failed absorb leaves one merged person, not four chats (CC-14)',
    () async {
      PersonalClient.unmergeAcknowledgementWait = const Duration(
        milliseconds: 20,
      );
      final extra = _room(client, 'ig', network: 'instagram');
      final a = planMerge(personal, [whatsapp, telegram], anchor: whatsapp);
      await applyMerge(personal, a);
      final b = planMerge(personal, [signal, extra], anchor: signal);
      await applyMerge(personal, b);
      // The worker is offline: nothing is acknowledged.
      final both = planMerge(personal, [whatsapp, signal], anchor: whatsapp);
      expect(both.absorbed.single.id, b.group.id);
      await applyMerge(personal, both);
      for (var i = 0; i < 10; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 30));
      }
      // The absorbed person could not be removed and is back in the store.
      expect(personal.groups.map((g) => g.id), contains(b.group.id));
      final projection = InboxProjection(personal);
      for (final room in [whatsapp, telegram, signal, extra]) {
        expect(projection.groupFor(room)?.id, a.group.id);
      }
      expect(projection.resolution.covered.single.id, b.group.id);
      expect(
        projection
            .rooms(client.rooms)
            .where((r) => [whatsapp, telegram, signal, extra].contains(r)),
        hasLength(1),
      );
    },
  );

  test('remove, add and default source keep the person (FT-02)', () async {
    final person = save('p', [whatsapp, telegram, signal]);
    personal.ack('person:p');
    var next = await removePersonSource(personal, person, whatsapp.id);
    expect(next!.members.map((m) => m.roomId), [telegram.id, signal.id]);
    // The default left with WhatsApp: an active chat takes over.
    expect(next.defaultRoomId, telegram.id);
    expect(InboxProjection(personal).groupFor(whatsapp), isNull);
    expect(InboxProjection(personal).groupFor(signal)?.id, 'p');

    next = await setPersonDefaultSource(personal, next, signal.id);
    expect(personal.groups.single.defaultRoomId, signal.id);

    final add = planAddToPerson(personal, next, [whatsapp]);
    expect(add.group.id, 'p');
    await applyMerge(personal, add);
    expect(InboxProjection(personal).groupFor(whatsapp)?.id, 'p');
    expect(personal.groups.single.defaultRoomId, signal.id);

    // Down to one chat: the person is unmerged; the chats stay.
    personal.ack('person:p');
    final two = await removePersonSource(
      personal,
      personal.groups.single,
      whatsapp.id,
    );
    personal.ack('person:p');
    final last = await removePersonSource(personal, two!, telegram.id);
    expect(last, isNull);
    expect(personal.writes, contains('delete person:p'));
    expect(InboxProjection(personal).groupFor(signal), isNull);
  });

  test('an all-left person gets a replacement chat', () {
    final person = save('p', [whatsapp, telegram]);
    client.rooms
      ..remove(whatsapp)
      ..remove(telegram);
    final plan = planAddToPerson(personal, person, [signal]);
    expect(plan.group.id, 'p');
    expect(plan.group.members.map((m) => m.roomId), [
      whatsapp.id,
      telegram.id,
      signal.id,
    ]);
    expect(plan.group.defaultRoomId, signal.id);
  });

  test('routing, name and photo live outside the group JSON (sync)', () async {
    final person = save('p', [whatsapp, telegram]);
    personal.ack('person:p');
    _state(telegram, EventTypes.RoomAvatar, {
      'url': 'mxc://example.invalid/telegram-photo',
    });
    await setPersonRouting(
      personal,
      person,
      PersonRouting.fixed,
      defaultRoomId: telegram.id,
    );
    await usePersonSourceName(personal, personal.groups.single, telegram.id);
    await setPersonAvatarSource(personal, person, telegram.id);
    var projection = InboxProjection(personal);
    expect(projection.preferencesFor('p').routing, PersonRouting.fixed);
    expect(personal.groups.single.defaultRoomId, telegram.id);
    expect(projection.personName(person), 'Fictional tg');
    expect(projection.displayName(whatsapp), 'Fictional tg');
    expect(
      projection.avatarFor(whatsapp).toString(),
      'mxc://example.invalid/telegram-photo',
    );

    // An older build rewrites the group from its known fields only.
    final old = PersonGroup.fromJson(
      Map<String, dynamic>.from(personal.values['person:p']!),
    );
    personal.values['person:p'] = old.toJson().cast<String, dynamic>();
    projection = InboxProjection(personal);
    expect(projection.preferencesFor('p').routing, PersonRouting.fixed);
    expect(projection.personName(old), 'Fictional tg');
    expect(personal.invalidGroupCount, 0);

    // The contact renames on Telegram: the name follows.
    _state(telegram, EventTypes.RoomName, {'name': 'Renamed'});
    expect(InboxProjection(personal).displayName(signal), 'Fictional sig');
    expect(InboxProjection(personal).displayName(whatsapp), 'Renamed');

    // A custom name wins everywhere, the record included.
    await setPersonNickname(personal, old, 'Mum');
    projection = InboxProjection.snapshot(personal);
    expect(projection.displayName(telegram), 'Mum');
    final record = projection.buildIndex(client.rooms).recordFor(whatsapp)!;
    expect(record.displayName, 'Mum');
    // Search finds her by a network name.
    expect(personSearchText(projection, record), contains('Renamed'));
    expect(personSearchText(projection, record), contains('Telegram'));
  });

  test('person notification mode is what push reads (FT-05)', () async {
    final person = save('p', [whatsapp, telegram]);
    await setPersonNotificationMode(
      personal,
      person,
      PersonalNotificationMode.muted,
    );
    var projection = InboxProjection(personal);
    expect(
      projection.notificationModeFor(telegram),
      PersonalNotificationMode.muted,
    );
    // An override for one network wins over the person.
    await setPersonSourceNotificationMode(
      personal,
      telegram.id,
      PersonalNotificationMode.all,
    );
    projection = InboxProjection(personal);
    expect(
      projection.notificationModeFor(telegram),
      PersonalNotificationMode.all,
    );
    expect(
      projection.notificationModeFor(whatsapp),
      PersonalNotificationMode.muted,
    );
  });

  test('merge suggestions: same name or phone, dismissible (FT-09)', () async {
    _state(whatsapp, EventTypes.RoomName, {'name': 'Anna Nowak'});
    _state(signal, EventTypes.RoomName, {'name': 'Anna Maria Nowak'});
    var suggestions = personMergeSuggestions(personal);
    expect(suggestions, hasLength(1));
    expect(
      {suggestions.single.first.entityId, suggestions.single.second.entityId},
      {whatsapp.id, signal.id},
    );
    expect(personMergeSuggestions(personal, anchor: telegram), isEmpty);
    await dismissMergeSuggestion(personal, suggestions.single);
    expect(personMergeSuggestions(personal), isEmpty);

    // A phone number the bridge exposes in the member state.
    for (final room in [telegram, signal]) {
      _state(room, EventTypes.RoomMember, {
        'membership': 'join',
        'com.beeper.bridge.identifiers': ['tel:+48 600 100 200'],
      }, key: _peer);
    }
    suggestions = personMergeSuggestions(personal, anchor: telegram);
    expect(suggestions.single.reason, MergeSuggestionReason.phone);
    // Never merged by itself.
    expect(personal.groups, isEmpty);
  });
}
