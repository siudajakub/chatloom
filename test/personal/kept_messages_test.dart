// SPDX-License-Identifier: AGPL-3.0-or-later
// "Keep deleted messages": which deletions are kept, the bounded device
// store, clearing, sign-out, privacy, the SDK hook and the deletion
// notification text. Fictional offline fixtures; no account or network.
import 'dart:async';

import 'package:chatloom/config/setting_keys.dart';
import 'package:chatloom/l10n/l10n.dart';
import 'package:chatloom/pages/chat/message_deletion.dart';
import 'package:chatloom/pages/settings_chat/settings_chat.dart';
import 'package:chatloom/personal/deleted_messages.dart';
import 'package:chatloom/personal/kept_message_notification.dart';
import 'package:chatloom/personal/kept_messages.dart';
import 'package:chatloom/personal/message_preview.dart';
import 'package:chatloom/personal/personal_client.dart';
import 'package:chatloom/ui/notion/notion_theme.dart';
import 'package:chatloom/widgets/settings_switch_list_tile.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';
import 'package:personal_core/personal_core.dart'
    show personalRoomMarker, personalSchemaVersion;
import 'package:shared_preferences/shared_preferences.dart';

const _owner = '@owner:example.invalid';
const _anna = '@anna:example.invalid';
const _bot = '@whatsappbot:example.invalid';

class _NoDatabase implements DatabaseApi {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected database access');
}

class _Client extends Client {
  _Client() : super('kept fixture', database: _NoDatabase());
  @override
  String get userID => _owner;
}

/// A client created before sign-in (`ClientManager.createClient`).
class _LateClient extends Client {
  _LateClient() : super('kept late fixture', database: _NoDatabase());
  String? user;
  @override
  String? get userID => user;
}

class _MemoryStorage implements KeptMessagesStorage {
  final records = <String, Map<String, dynamic>>{};
  int writes = 0;
  int reads = 0;
  Completer<void>? readGate;
  final deleted = <String>[];
  @override
  Future<Map<String, Map<String, dynamic>>> readAll() async {
    reads++;
    await readGate?.future;
    return {...records};
  }

  @override
  Future<void> write(String key, Map<String, dynamic> value) async {
    writes++;
    records[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    deleted.add(key);
    records.remove(key);
  }
}

class _SigningOut extends PersonalClient {
  _SigningOut(super.client)
    : super.forTesting(openStore: () => throw StateError('No fixture store'));
  final purged = <String>[];
  @override
  Future<void> purgeLocalRecordsOnSignOut(String prefix) async =>
      purged.add(prefix);
}

void main() {
  late _Client client;
  late Room room;
  late _MemoryStorage storage;
  late KeptMessages kept;
  var options = const KeepDeletedOptions(enabled: true);
  var now = DateTime.utc(2026, 10, 31, 12);
  var sequence = 0;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
  });

  setUp(() {
    client = _Client();
    room = Room(id: '!kept:example.invalid', client: client)
      ..membership = Membership.join;
    client.rooms.add(room);
    room.setState(
      Event(
        room: room,
        type: 'm.bridge',
        stateKey: 'fixture',
        content: {
          'bridgebot': _bot,
          'protocol': {'id': 'whatsapp'},
        },
        eventId: r'$bridge',
        senderId: _bot,
        originServerTs: DateTime.utc(2026),
      ),
    );
    storage = _MemoryStorage();
    options = const KeepDeletedOptions(enabled: true);
    now = DateTime.utc(2026, 10, 31, 12);
    kept = KeptMessages(
      storageFor: (_) => storage,
      optionsFor: () => options,
      now: () => now,
    );
  });

  tearDown(() => MessageDeletions.debugReset(client));

  Event message({
    String sender = _anna,
    String body = 'a fictional secret',
    Map<String, Object?> extra = const {},
    String type = EventTypes.Message,
  }) => Event(
    room: room,
    eventId: '\$m${sequence++}',
    senderId: sender,
    type: type,
    originServerTs: DateTime.utc(2026, 10, 31, 11),
    content: {'msgtype': 'm.text', 'body': body, ...extra},
  );

  RedactionCapture capture(
    Event original, {
    String redactor = _anna,
    Map<String, Object?> content = const {},
    Event? edit,
    DateTime? at,
    bool live = true,
  }) => RedactionCapture(
    room: room,
    original: original,
    latestEdit: edit,
    live: live,
    redaction: Event(
      room: room,
      eventId: '\$r${sequence++}',
      senderId: redactor,
      type: EventTypes.Redaction,
      originServerTs: at ?? DateTime.utc(2026, 10, 31, 11, 30),
      content: {'redacts': original.eventId, ...content},
      redacts: original.eventId,
    ),
  );

  Event redacted(Event original, RedactionCapture by) =>
      original..setRedactionEvent(by.redaction);

  group('what is kept', () {
    test(
      'on by default (J 12-13); off keeps, stores, announces nothing',
      () async {
        expect(AppSettings.keepDeletedMessages.value, isTrue);
        final defaults = KeepDeletedOptions.fromSettings();
        expect(defaults.enabled, isTrue);
        expect(defaults.byOthers, isTrue);
        expect(defaults.own, isTrue);
        expect(defaults.disappearing, isFalse);
        options = KeepDeletedOptions.off;
        var announced = 0;
        kept.attach(client, onKept: (_, _) => announced++);
        expect(client.onBeforeRedaction, isNull);
        final original = message();
        await kept.capture(capture(original));
        expect(storage.writes, 0);
        expect(announced, 0);
        expect(kept.lookUp(redacted(original, capture(original))), isNull);
      },
    );

    test('another person\'s deletion: kept once, announced once', () async {
      var announced = 0;
      kept.attach(client, onKept: (_, k) => announced++);
      expect(client.onBeforeRedaction, isNotNull);
      final original = message(body: 'call me later');
      final by = capture(original, at: DateTime.utc(2026, 10, 31, 11, 58));
      await kept.capture(by);
      await kept.capture(by);
      expect(storage.writes, 1);
      expect(announced, 1);
      final copy = kept.lookUp(redacted(original, by))!;
      expect(copy.content['body'], 'call me later');
      expect(copy.deletedAt, DateTime.utc(2026, 10, 31, 11, 58));
      expect(copy.deletedBy, _anna);
      expect(copy.kind, DeletedKind.other);
      expect(personalPreviewLabel(original), isNot(contains('call me')));
    });

    test('old or paged deletions are kept but never announced', () async {
      var announced = 0;
      kept.attach(client, onKept: (_, _) => announced++);
      // A catch-up after hours offline: live, but long ago.
      final stale = message(body: 'from last night');
      await kept.capture(
        capture(stale, at: now.subtract(const Duration(hours: 8))),
      );
      // A sync gap paged later or a redacted copy: recent, but not live.
      final paged = message(body: 'found on a history page');
      await kept.capture(
        capture(
          paged,
          at: now.subtract(const Duration(minutes: 1)),
          live: false,
        ),
      );
      expect(storage.writes, 2);
      expect(kept.countFor(client), 2);
      expect(announced, 0);
      // Just now, from the forward sync: announced.
      final fresh = message(body: 'just now');
      await kept.capture(
        capture(fresh, at: now.subtract(KeptMessages.alertMaxAge)),
      );
      expect(announced, 1);
    });

    test('own deletions only with their own switch, never announced', () async {
      var announced = 0;
      kept.attach(client, onKept: (_, _) => announced++);
      final own = message(sender: _owner);
      await kept.capture(capture(own, redactor: _owner));
      expect(storage.writes, 0);
      options = const KeepDeletedOptions(enabled: true, own: true);
      await kept.capture(capture(own, redactor: _owner));
      expect(storage.writes, 1);
      expect(announced, 0);
      options = const KeepDeletedOptions(enabled: true, byOthers: false);
      await kept.capture(capture(message()));
      expect(storage.writes, 1);
    });

    test('view-once and disappearing only with the explicit opt-in', () async {
      final timed = capture(
        message(),
        redactor: _bot,
        content: {'reason': 'Message disappeared'},
      );
      final viewOnce = capture(
        message(
          extra: {
            'com.beeper.view_limited': {'count': 1},
          },
        ),
      );
      final disappearing = capture(
        message(
          extra: {
            'com.beeper.disappearing_timer': {
              'type': 'after_read',
              'timer': 60000,
            },
          },
        ),
      );
      for (final c in [timed, viewOnce, disappearing]) {
        expect(kept.keepable(c, options), isNull);
      }
      options = const KeepDeletedOptions(enabled: true, disappearing: true);
      for (final c in [timed, viewOnce, disappearing]) {
        expect(kept.keepable(c, options)?.kind, DeletedKind.disappeared);
      }
    });

    test('reactions, edits, tidy-ups and undecryptable messages never', () {
      final reaction = message(type: EventTypes.Reaction);
      final edit = message(
        extra: {
          'm.relates_to': {
            'rel_type': RelationshipTypes.edit,
            'event_id': r'$x',
          },
        },
      );
      final undelivered = message(sender: _owner);
      MessageDeletions.markQuietTarget(room, undelivered.eventId);
      final locked = Event(
        room: room,
        eventId: r'$locked',
        senderId: _anna,
        type: EventTypes.Encrypted,
        originServerTs: DateTime.utc(2026),
        content: {'algorithm': 'm.megolm.v1.aes-sha2', 'ciphertext': 'x'},
      );
      const all = KeepDeletedOptions(
        enabled: true,
        own: true,
        disappearing: true,
      );
      for (final original in [reaction, edit, undelivered, locked]) {
        expect(kept.keepable(capture(original), all), isNull);
      }
      final quiet = capture(message(sender: _owner), redactor: _owner);
      MessageDeletions.markQuiet(room, quiet.redaction.eventId);
      expect(kept.keepable(quiet, all), isNull);
    });

    test('the private journal room never', () {
      room.setState(
        Event(
          room: room,
          type: personalRoomMarker,
          stateKey: '',
          content: {'schema': personalSchemaVersion},
          eventId: r'$journal',
          senderId: _owner,
          originServerTs: DateTime.utc(2026),
        ),
      );
      const all = KeepDeletedOptions(
        enabled: true,
        own: true,
        disappearing: true,
      );
      expect(kept.keepable(capture(message()), all), isNull);
    });

    test('incognito changes nothing: keeping sends nothing', () async {
      final previous = AppSettings.personalIncognito.value;
      addTearDown(() => AppSettings.personalIncognito.setItem(previous));
      for (final incognito in [true, false]) {
        await AppSettings.personalIncognito.setItem(incognito);
        expect(kept.keepable(capture(message()), options), isNotNull);
      }
    });

    test('the newest edit is what was last seen', () {
      final original = message(body: 'first');
      final edit = Event(
        room: room,
        eventId: r'$edit',
        senderId: _anna,
        type: EventTypes.Message,
        originServerTs: DateTime.utc(2026, 10, 31, 11, 10),
        content: {
          'msgtype': 'm.text',
          'body': '* second',
          'm.new_content': {'msgtype': 'm.text', 'body': 'second'},
          'm.relates_to': {
            'rel_type': RelationshipTypes.edit,
            'event_id': original.eventId,
          },
        },
      );
      final copy = kept.keepable(capture(original, edit: edit), options)!;
      expect(copy.content['body'], 'second');
      expect(copy.content.containsKey('m.relates_to'), isFalse);
      expect(copy.edited, isTrue);
    });
  });

  group('device store', () {
    test(
      'ensureLoaded awaits hydrated entries and shares the store read',
      () async {
        final gate = storage.readGate = Completer<void>();
        storage.records['${room.id}|\$a'] = KeptMessage(
          roomId: room.id,
          eventId: r'$a',
          senderId: _anna,
          type: EventTypes.Message,
          content: const {'body': 'synthetic'},
          sentAt: now,
          deletedAt: now,
          deletedBy: _anna,
          kind: DeletedKind.other,
        ).toJson();
        final ready = kept.ensureLoaded(client);
        expect(identical(ready, kept.ensureLoaded(client)), isTrue);
        expect(kept.countFor(client), 0);
        expect(storage.reads, 1);
        gate.complete();
        await ready;
        expect(kept.countFor(client), 1);
        await kept.ensureLoaded(client);
        expect(storage.reads, 1);
      },
    );

    test(
      'dispose during hydration leaves entries and stored data alone',
      () async {
        final gate = storage.readGate = Completer<void>();
        storage.records['unreadable'] = {'v': 99};
        final ready = kept.ensureLoaded(client);
        final required = expectLater(
          kept.ensureLoaded(client, requireSuccess: true),
          throwsStateError,
        );
        kept.dispose();
        gate.complete();
        await ready;
        await required;
        expect(kept.countFor(client), 0);
        expect(storage.deleted, isEmpty);
      },
    );

    test('required hydration reports read failure and can retry', () async {
      var failing = true;
      kept = KeptMessages(
        storageFor: (_) => _FlakyStorage(storage, () => failing),
        optionsFor: () => options,
      );
      await expectLater(
        kept.ensureLoaded(client, requireSuccess: true),
        throwsStateError,
      );
      failing = false;
      await kept.ensureLoaded(client, requireSuccess: true);
      expect(kept.countFor(client), 0);
    });

    test('bounded by age and count when loaded', () async {
      kept = KeptMessages(
        storageFor: (_) => storage,
        optionsFor: () => options,
        capacity: 2,
        now: () => now,
      );
      KeptMessage entry(int i, DateTime deletedAt) => KeptMessage(
        roomId: room.id,
        eventId: '\$old$i',
        senderId: _anna,
        type: EventTypes.Message,
        content: {'msgtype': 'm.text', 'body': 'old $i'},
        sentAt: deletedAt,
        deletedAt: deletedAt,
        deletedBy: _anna,
        kind: DeletedKind.other,
      );
      storage.records
        ..['${room.id}|\$old0'] = entry(
          0,
          now.subtract(const Duration(days: 181)),
        ).toJson()
        ..['${room.id}|\$old1'] = entry(
          1,
          now.subtract(const Duration(days: 3)),
        ).toJson()
        ..['${room.id}|\$old2'] = entry(
          2,
          now.subtract(const Duration(days: 2)),
        ).toJson()
        ..['${room.id}|\$old3'] = entry(
          3,
          now.subtract(const Duration(days: 1)),
        ).toJson()
        ..['${room.id}|broken'] = {'v': 99};
      kept.load(client);
      await kept.debugReady(client);
      expect(kept.countFor(client), 2);
      expect(storage.records.keys, {'${room.id}|\$old2', '${room.id}|\$old3'});
      // A new deletion pushes the oldest out.
      await kept.capture(capture(message()));
      expect(kept.countFor(client), 2);
      expect(storage.records.containsKey('${room.id}|\$old2'), isFalse);
    });

    test('a store that was not open yet is read on the next load', () async {
      var failing = true;
      final flaky = _FlakyStorage(storage, () => failing);
      kept = KeptMessages(storageFor: (_) => flaky, optionsFor: () => options);
      storage.records['${room.id}|\$a'] = KeptMessage(
        roomId: room.id,
        eventId: r'$a',
        senderId: _anna,
        type: EventTypes.Message,
        content: const {'body': 'a'},
        sentAt: now,
        deletedAt: now,
        deletedBy: _anna,
        kind: DeletedKind.other,
      ).toJson();
      kept.load(client);
      await kept.debugReady(client);
      expect(kept.countFor(client), 0);
      failing = false;
      kept.load(client);
      await kept.debugReady(client);
      expect(kept.countFor(client), 1);
    });

    test('a copy taken while the store was closed is written later', () async {
      var failing = true;
      final closed = _FlakyStorage(storage, () => failing, writes: true);
      kept = KeptMessages(storageFor: (_) => closed, optionsFor: () => options);
      kept.attach(client);
      final original = message(body: 'kept across restarts');
      final by = capture(original);
      await kept.capture(by);
      expect(kept.lookUp(redacted(original, by)), isNotNull);
      expect(storage.records, isEmpty);
      // The store opens: the next load writes what only lived in memory.
      failing = false;
      kept.load(client);
      await kept.debugReady(client);
      final key = '${room.id}|${original.eventId}';
      expect(storage.records.keys, [key]);
      expect(
        storage.records[key]!['content'],
        containsPair('body', 'kept across restarts'),
      );
    });

    test(
      'attached before sign-in, it keeps once the account is known',
      () async {
        final fresh = _LateClient();
        final freshRoom = Room(id: '!late:example.invalid', client: fresh)
          ..membership = Membership.join;
        fresh.rooms.add(freshRoom);
        kept.attach(fresh);
        expect(fresh.onBeforeRedaction, isNotNull);
        fresh.user = _owner;
        final original = Event(
          room: freshRoom,
          eventId: r'$late',
          senderId: _anna,
          type: EventTypes.Message,
          originServerTs: DateTime.utc(2026, 10, 31, 11),
          content: {'msgtype': 'm.text', 'body': 'early bird'},
        );
        await fresh.onBeforeRedaction!(
          RedactionCapture(
            room: freshRoom,
            original: original,
            redaction: Event(
              room: freshRoom,
              eventId: r'$lateRedaction',
              senderId: _anna,
              type: EventTypes.Redaction,
              originServerTs: DateTime.utc(2026, 10, 31, 12),
              content: {'redacts': r'$late'},
              redacts: r'$late',
            ),
          ),
        );
        expect(kept.countFor(fresh), 1);
        expect(storage.records, hasLength(1));
        // A second attach (the GUI's, with the alert) keeps one of each.
        var announced = 0;
        kept.attach(fresh, onKept: (_, _) => announced++);
        expect(kept.countFor(fresh), 1);
        kept.debugReset(fresh);
      },
    );

    test('leaving a chat deletes its kept messages', () async {
      kept.attach(client);
      final other = Room(id: '!other:example.invalid', client: client)
        ..membership = Membership.join;
      client.rooms.add(other);
      await kept.capture(capture(message()));
      await kept.capture(capture(message()));
      final elsewhere = Event(
        room: other,
        eventId: r'$elsewhere',
        senderId: _anna,
        type: EventTypes.Message,
        originServerTs: DateTime.utc(2026, 10, 31, 11),
        content: {'msgtype': 'm.text', 'body': 'stays'},
      );
      await kept.capture(
        RedactionCapture(
          room: other,
          original: elsewhere,
          redaction: Event(
            room: other,
            eventId: r'$elsewhereRedaction',
            senderId: _anna,
            type: EventTypes.Redaction,
            originServerTs: DateTime.utc(2026, 10, 31, 12),
            content: {'redacts': r'$elsewhere'},
            redacts: r'$elsewhere',
          ),
        ),
      );
      expect(kept.countFor(client), 3);
      client.onSync.add(
        SyncUpdate(
          nextBatch: 'left',
          rooms: RoomsUpdate(leave: {room.id: LeftRoomUpdate()}),
        ),
      );
      await pumpEventQueue();
      expect(kept.countFor(client), 1);
      expect(storage.records.keys, ['${other.id}|\$elsewhere']);
      kept.debugReset(client);
    });

    test('"Clear kept messages" deletes everything of the account', () async {
      kept.attach(client);
      await kept.capture(capture(message()));
      await kept.capture(capture(message()));
      expect(kept.countFor(client), 2);
      await kept.clear(client);
      expect(kept.countFor(client), 0);
      expect(storage.records, isEmpty);
    });

    test('sign-out forgets them and purges the device store', () async {
      kept.attach(client);
      await kept.capture(capture(message()));
      final personal = _SigningOut(client);
      await kept.forget(client, personal);
      expect(personal.purged, [PersonalKeptMessagesStorage.prefix]);
      expect(kept.countFor(client), 0);
      expect(client.onBeforeRedaction, isNull);
    });

    test('the hook follows the setting', () {
      options = KeepDeletedOptions.off;
      kept.attach(client);
      expect(client.onBeforeRedaction, isNull);
      options = const KeepDeletedOptions(enabled: true);
      kept.refreshHooks();
      expect(client.onBeforeRedaction, isNotNull);
      options = KeepDeletedOptions.off;
      kept.refreshHooks();
      expect(client.onBeforeRedaction, isNull);
    });

    test('turning keeping off hides what was kept', () async {
      kept.attach(client);
      final original = message();
      final by = capture(original);
      await kept.capture(by);
      redacted(original, by);
      expect(kept.lookUp(original), isNotNull);
      options = KeepDeletedOptions.off;
      expect(kept.lookUp(original), isNull);
    });
  });

  group('privacy', () {
    test('no content in toString', () {
      final original = message(body: 'top secret words');
      final by = capture(original);
      final copy = kept.keepable(by, options)!;
      expect(copy.toString(), isNot(contains('secret')));
      expect(by.toString(), isNot(contains('secret')));
      expect('$copy $by', isNot(contains(_anna)));
    });

    test('deletion notification text follows the notification privacy', () {
      final l10n = englishL10n;
      final locked = deletionNotificationText(
        previews: true,
        locked: true,
        chatName: 'Family',
        deleterName: 'Anna',
        preview: 'secret',
        group: true,
        l10n: l10n,
      );
      expect('${locked.title} ${locked.body}', isNot(contains('Anna')));
      expect(locked.body, isNot(contains('secret')));
      final generic = deletionNotificationText(
        previews: false,
        locked: false,
        chatName: 'Family',
        deleterName: 'Anna',
        preview: 'secret',
        group: true,
        l10n: l10n,
      );
      expect(generic.body, 'A message was deleted');
      expect(generic.title, isNot(contains('Family')));
      final direct = deletionNotificationText(
        previews: true,
        locked: false,
        chatName: 'Anna',
        deleterName: 'Anna',
        preview: 'see you',
        group: false,
        l10n: l10n,
      );
      expect(direct.title, 'Anna deleted a message');
      expect(direct.body, '“see you”');
      final groupText = deletionNotificationText(
        previews: true,
        locked: false,
        chatName: 'Family',
        deleterName: 'Anna',
        preview: 'see you',
        group: true,
        l10n: l10n,
      );
      expect(groupText.title, 'Family');
      expect(groupText.body, 'Anna deleted a message: “see you”');
      expect(
        deletionNotificationId('c', room.id, r'$a'),
        isNot(deletionNotificationId('c', room.id, r'$b')),
      );
    });
  });

  group('settings', () {
    setUp(() async {
      for (final setting in [
        AppSettings.keepDeletedMessages,
        AppSettings.keepDeletedByOthers,
        AppSettings.keepDeletedOwn,
        AppSettings.keepDeletedDisappearing,
      ]) {
        await AppSettings.store.remove(setting.key);
      }
    });

    testWidgets('a master switch, then which deletions are kept', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(800, 3200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          theme: NotionTheme.build(Brightness.dark),
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          home: const SettingsChat(),
        ),
      );
      await tester.pumpAndSettle();
      expect(AppSettings.keepDeletedMessages.value, isTrue);
      expect(AppSettings.keepDeletedByOthers.value, isTrue);
      expect(AppSettings.keepDeletedOwn.value, isTrue);
      expect(AppSettings.keepDeletedDisappearing.value, isFalse);
      final master = find.byKey(const Key('settings_keep_deleted'));
      await tester.ensureVisible(master);
      expect(find.text('Keep deleted messages'), findsOneWidget);
      expect(find.textContaining('reached this device'), findsOneWidget);
      expect(find.text('Nothing is kept on this device'), findsOneWidget);
      for (final (key, setting, value) in [
        ('settings_keep_deleted_own', AppSettings.keepDeletedOwn, false),
        (
          'settings_keep_deleted_disappearing',
          AppSettings.keepDeletedDisappearing,
          true,
        ),
      ]) {
        final row = find.byKey(Key(key));
        await tester.ensureVisible(row);
        await tester.tap(row);
        await tester.pumpAndSettle();
        expect(setting.value, value);
      }
      final others = find.byWidgetPredicate(
        (w) =>
            w is SettingsSwitchListTile &&
            w.setting == AppSettings.keepDeletedByOthers,
      );
      expect(others, findsOneWidget);
      await tester.tap(master);
      await tester.pumpAndSettle();
      expect(AppSettings.keepDeletedMessages.value, isFalse);
      expect(tester.takeException(), isNull);
    });
  });
}

class _FlakyStorage implements KeptMessagesStorage {
  _FlakyStorage(this.inner, this.failing, {this.writes = false});
  final KeptMessagesStorage inner;
  final bool Function() failing;

  /// Writes fail too while [failing] (the store is not open at all).
  final bool writes;
  @override
  Future<Map<String, Map<String, dynamic>>> readAll() async {
    if (failing()) throw StateError('Encrypted storage is not open');
    return inner.readAll();
  }

  @override
  Future<void> write(String key, Map<String, dynamic> value) async {
    if (writes && failing()) throw StateError('Encrypted storage is not open');
    await inner.write(key, value);
  }

  @override
  Future<void> delete(String key) => inner.delete(key);
}
