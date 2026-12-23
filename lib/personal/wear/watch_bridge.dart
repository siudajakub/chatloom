// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';
import 'dart:convert';

import 'package:chatloom/config/setting_keys.dart';
import 'package:chatloom/pages/chat/conversation_message_actions.dart';
import 'package:chatloom/personal/capabilities.dart';
import 'package:chatloom/personal/message_notification.dart'
    show personalAppLockConfigured;
import 'package:chatloom/personal/personal_client.dart';
import 'package:chatloom/personal/wear/watch_account.dart';
import 'package:chatloom/personal/wear/watch_chats.dart';
import 'package:chatloom/personal/wear/watch_protocol.dart';
import 'package:chatloom/personal/wear/watch_requests.dart';
import 'package:chatloom/personal/wear/watch_settings.dart';
import 'package:chatloom/personal/wear/watch_transport.dart';
import 'package:chatloom/ui/notion/notion.dart';
import 'package:chatloom/utils/platform_infos.dart';
import 'package:chatloom/widgets/theme_builder.dart';
import 'package:flutter/foundation.dart';
import 'package:matrix/matrix.dart';

/// ChatLoom on the watch (`wear/PROTOCOL.md`): answers its requests from the
/// phone's already running Matrix client and keeps the published inbox (the
/// watch's offline copy, tile and complication) current.
///
/// One instance per isolate, installed next to `BackgroundPush` and like it
/// alive across the switch from a push wake to the app and back. It owns no
/// client and starts no sync loop. Until a watch has talked to this phone it
/// keeps no listeners and makes no platform calls beyond `ready`.
class WatchBridge {
  WatchBridge(this._transport, {WatchPhone phone = const WatchPhone()})
    : _phone = phone,
      _requests = WatchRequests(transport: _transport, phone: phone) {
    _transport.listen(handle);
  }

  static WatchBridge? _instance;

  final WatchTransport _transport;
  final WatchPhone _phone;
  final WatchRequests _requests;
  List<Client> Function() _clients = () => const [];
  Client? Function() _active = () => null;

  /// Connects the bridge to the clients of this isolate. Called by the push
  /// wake and by every new app surface; the callbacks read the current
  /// owner, so requests keep working while the surface changes.
  static void install({
    required List<Client> Function() clients,
    required Client? Function() active,
  }) {
    if (kIsWeb || !PlatformInfos.isAndroid) return;
    final bridge = _instance ??= WatchBridge(const ChannelWatchTransport());
    unawaited(
      bridge
          .attach(clients: clients, active: active)
          // The watch must never keep the app or a push wake from starting.
          .catchError((Object _) {}),
    );
  }

  /// The watches with ChatLoom, for Settings. Null when this phone cannot
  /// tell (no Play services).
  static Future<List<WatchNode>?> watches() async {
    try {
      return await const ChannelWatchTransport().nodes().timeout(
        const Duration(seconds: 5),
      );
    } catch (_) {
      return null;
    }
  }

  /// A push was handled: the chats on the watch follow before the process
  /// may stop again. Bounded and never throws.
  static Future<void> pushHandled() async {
    final bridge = _instance;
    if (bridge == null) return;
    try {
      // A push may bring its message without a sync the bridge would see.
      if (bridge._subscribed.isNotEmpty) {
        bridge._changedInbox = true;
        bridge._markChats(null);
      }
      await bridge.refresh().timeout(const Duration(seconds: 6));
    } catch (_) {}
  }

  /// The app lock was set, changed or removed.
  static void lockChanged() => _instance?.rulesChanged();

  /// A setting that decides what a watch may show or offers it changed.
  static void settingsChanged() => _instance?.rulesChanged();

  /// Another account was opened in the app, or one signed in.
  static void accountChanged() => _instance?.rulesChanged();

  @visibleForTesting
  static set debugInstance(WatchBridge? bridge) => _instance = bridge;

  // ---- Lifecycle ----

  bool _announced = false;

  @visibleForTesting
  Future<void> attach({
    required List<Client> Function() clients,
    required Client? Function() active,
  }) async {
    _clients = clients;
    _active = active;
    if (_announced) {
      // A new app surface may show another account.
      await rulesChanged();
      return;
    }
    _announced = true;
    try {
      // Requests wait on the native side until the chats can be read.
      final client = _session.client;
      if (client != null) {
        await _loaded(client).timeout(const Duration(seconds: 20));
      }
    } catch (_) {
      // Answered with `not_ready`, which tells the watch more than silence.
    }
    try {
      await _transport.ready();
    } catch (_) {
      // No Play services or an old native side: there is no watch.
      return;
    }
    _listen();
    if (KnownWatches.any) _markInbox();
  }

  WatchSession get _session {
    Client? active;
    try {
      active = _active();
    } catch (_) {
      // The app surface has no account yet.
    }
    return WatchSession.of(_clients(), active);
  }

  /// By [PersonalClient], which a new sign-in replaces.
  static final _localInbox = Expando<Future<void>>('watch inbox');

  Future<void> _loaded(Client client) async {
    await client.roomsLoading;
    await client.accountDataLoading;
    // Hidden messages, merged people and mutes must be known before any
    // name or text leaves the phone.
    final personal = _phone.personalOf(client);
    await (_localInbox[personal] ??= _loadLocal(client, personal));
  }

  Future<void> _loadLocal(Client client, PersonalClient personal) async {
    try {
      await _phone.loadInbox(client);
    } catch (_) {
      // Read again by the next request.
      _localInbox[personal] = null;
      rethrow;
    }
  }

  /// The chats and private data of [client], read from the phone's store.
  Future<PersonalClient> _opened(Client client, WatchBudget budget) async {
    try {
      await budget.wait(_loaded(client), atMost: const Duration(seconds: 15));
    } catch (_) {
      throw WatchError.notReady;
    }
    return _phone.personalOf(client);
  }

  // ---- Requests ----

  /// Answers one request. Always completes with a response, never throws.
  Future<String> handle(String nodeId, String json) async {
    final clock = Stopwatch()..start();
    var id = '';
    var method = 'unknown';
    var outcome = 'ok';
    String response;
    try {
      if (json.length > watchMaxRequestChars) throw WatchError.tooLarge;
      final Object? decoded;
      try {
        decoded = jsonDecode(json);
      } on FormatException {
        throw WatchError.badRequest;
      }
      id = WatchRequest.idOf(decoded);
      final request = WatchRequest.parse(decoded);
      method = request.method.name;
      final budget = WatchBudget();
      response = watchResult(
        id,
        await budget.wait(_answer(nodeId, request, budget)),
      );
      if (response.length > watchMaxResponseBytes ||
          utf8.encode(response).length > watchMaxResponseBytes) {
        throw WatchError.tooLarge;
      }
    } catch (error) {
      final code = switch (error) {
        WatchError() => error,
        TimeoutException() => WatchError.timeout,
        PersonalCapabilityUnavailable() => WatchError.notAllowed,
        _ => WatchError.internal,
      };
      // The type only: an exception's text may name a chat.
      outcome = error is WatchError ? error.code : '${error.runtimeType}';
      response = watchFailure(id, code);
    }
    Logs().v(
      '[Watch] $method $outcome ${response.length}B '
      '${clock.elapsedMilliseconds}ms',
    );
    return response;
  }

  /// Every answer follows a last look at the rules, and from there on nothing
  /// waits: an app lock set, the feature switched off or an account left while
  /// the request ran decides about its answer too, also about a failure.
  Future<Map<String, Object?>> _answer(
    String nodeId,
    WatchRequest request,
    WatchBudget budget,
  ) async {
    if (nodeId.isEmpty) throw WatchError.badRequest;
    if (!WatchSettings.enabled) throw WatchError.disabled;
    // From here on something may be published under this name.
    await WatchAccount.prepare();
    if (await KnownWatches.remember(nodeId, secure: request.secure)) {
      // What may be published can have changed.
      unawaited(rulesChanged());
    }
    _listen();
    final method = request.method;
    final session = _session;
    final client = session.client;
    if (client == null) {
      throw session.signedOut ? WatchError.signedOut : WatchError.notReady;
    }
    // Chats, unsent messages and answers belong to the account the watch got
    // them from. Under another one nothing is done.
    if (method != WatchMethod.hello &&
        method != WatchMethod.subscribe &&
        (request.params.account == null ||
            request.params.account != WatchAccount.of(client))) {
      throw WatchError.signedOut;
    }
    final guard = _Guard(this, client, nodeId, secure: request.secure);
    if (method != WatchMethod.hello && method != WatchMethod.inbox) {
      // Before any work: a refused request leaves no trace.
      await guard.allow();
    }
    final personal = await _opened(client, budget);
    guard.current();
    switch (method) {
      case WatchMethod.hello || WatchMethod.inbox:
        try {
          return await _overview(personal, nodeId, request, budget, guard);
        } finally {
          guard.current();
        }
      case WatchMethod.subscribe:
        try {
          return _subscribe(nodeId, request, personal);
        } finally {
          await guard.allow();
        }
      default:
        try {
          return await _requests.answer(
            personal,
            nodeId,
            request,
            budget,
            guard,
          );
        } finally {
          await guard.allow();
        }
    }
  }

  /// `hello` and `inbox`, which also have an answer without content.
  Future<Map<String, Object?>> _overview(
    PersonalClient personal,
    String nodeId,
    WatchRequest request,
    WatchBudget budget,
    _Guard guard,
  ) async {
    final hello = request.method == WatchMethod.hello;
    if (!await guard.hides()) {
      final result = hello
          ? await _hello(personal, hidden: false)
          : await _requests.answer(personal, nodeId, request, budget, guard);
      if (!await guard.hides()) return result;
    }
    return hello
        ? await _hello(personal, hidden: true)
        : _hiddenInbox(
            WatchAccount.of(personal.client),
            WatchChats(personal).unread,
          );
  }

  /// Whether an app lock is set now. Fails closed: an unreadable one counts
  /// as set. One that was set while it was read does too.
  Future<bool> _locked() async {
    while (true) {
      final generation = _generation;
      try {
        if (await personalAppLockConfigured()) return true;
      } catch (_) {
        return true;
      }
      if (generation == _generation) return false;
    }
  }

  static Map<String, Object?> _hiddenInbox(String? account, int unread) => {
    ...WatchRequests.inboxHead(account: account, hidden: true, unread: unread),
    'chats': const <Object>[],
    'hasMore': false,
  };

  static Future<Map<String, Object?>> _hello(
    PersonalClient personal, {
    required bool hidden,
  }) async {
    final account = WatchAccount.of(personal.client);
    if (account == null) throw WatchError.notReady;
    await WatchAccount.rememberGreeted(account);
    final store = AppSettings.store;
    // The watch is always dark, whatever theme the phone uses.
    final palette = NotionPalette.resolve(
      ThemeBuilder.readAppearance(store),
      NotionColors.dark,
      Brightness.dark,
    );
    final gradient = palette.bubbleGradientFor(
      ThemeBuilder.readDisplayPreferences(store).bubbleFinish,
    );
    return {
      'protocol': watchProtocolVersion,
      'account': account,
      'accent': ThemeBuilder.formatCustomAccent(palette.accent),
      'bubbleTop': ThemeBuilder.formatCustomAccent(
        gradient?.first ?? palette.bubble,
      ),
      'bubbleBottom': ThemeBuilder.formatCustomAccent(
        gradient?.last ?? palette.bubble,
      ),
      'hidden': hidden,
      'unread': WatchChats(personal).unread,
      if (!hidden) ...{
        'quickReplies': WatchSettings.quickReplies,
        'reactions': ConversationMessageActions.preferredReactions(),
      },
    };
  }

  // ---- Live changes ----

  static const _subscriptionTime = Duration(seconds: 90);
  static const _catchUpEvery = Duration(seconds: 15);

  /// Node and chat (null: the inbox) → until when changes are reported.
  final _subscribed = <(String, String?), DateTime>{};
  Stopwatch? _sinceCatchUp;

  Map<String, Object?> _subscribe(
    String nodeId,
    WatchRequest request,
    PersonalClient personal,
  ) {
    final chatId = request.params.optionalText('chatId');
    // An unknown chat has nothing to report.
    if (chatId != null) WatchChats(personal).resolve(chatId);
    final now = DateTime.now();
    _subscribed
      ..removeWhere((_, until) => until.isBefore(now))
      ..remove((nodeId, chatId));
    while (_subscribed.length >= 16) {
      _subscribed.remove(_subscribed.keys.first);
    }
    _subscribed[(nodeId, chatId)] = now.add(_subscriptionTime);
    final since = _sinceCatchUp;
    if (since == null || since.elapsed > _catchUpEvery) {
      _sinceCatchUp = Stopwatch()..start();
      // Its news arrives as events; the answer does not wait for it.
      unawaited(
        Future.sync(
          () => _phone.catchUp(personal.client),
        ).catchError((Object _) {}),
      );
    }
    return const {};
  }

  Client? _listeningTo;
  final _listeners = <StreamSubscription<Object?>>[];

  @visibleForTesting
  bool get listening => _listeningTo != null;

  /// Follows the account's changes, from the first request of a watch on.
  void _listen() {
    final wanted = WatchSettings.enabled && KnownWatches.any;
    final session = _session;
    final client = wanted ? session.client : null;
    if (identical(client, _listeningTo)) return;
    // Between two accounts, or right before a sign-out is reported: that
    // report must still arrive here.
    if (wanted && client == null && !session.signedOut) return;
    final replaced = _listeningTo != null;
    _stopListening();
    if (replaced) {
      // They showed the chats of the account before.
      _subscribed.clear();
      _requests.closeHistories();
      _markInbox();
    }
    if (client == null) return;
    _listeningTo = client;
    _listeners.addAll([
      client.onSync.stream.listen(_onSync, onError: (_) {}),
      _phone.personalOf(client).changeDetails.listen((change) {
        if (!change.content || change.draftsOnly) return;
        _markInbox();
        _markChats(null);
      }, onError: (_) {}),
      client.onLoginStateChanged.stream.listen((state) {
        if (state != LoginState.loggedIn) rulesChanged();
      }, onError: (_) {}),
    ]);
  }

  void _stopListening() {
    for (final listener in _listeners) {
      unawaited(listener.cancel());
    }
    _listeners.clear();
    _listeningTo = null;
    _timer?.cancel();
    _timer = null;
    _firstPending = null;
    _eventTimer?.cancel();
    _eventTimer = null;
    _changedInbox = false;
    _changedChats.clear();
  }

  void _onSync(SyncUpdate sync) {
    final rooms = sync.rooms;
    final accountData = sync.accountData?.isNotEmpty ?? false;
    if (rooms == null && !accountData) return;
    var inbox =
        accountData ||
        (rooms?.invite?.isNotEmpty ?? false) ||
        (rooms?.leave?.isNotEmpty ?? false);
    final chats = <String>{...?rooms?.invite?.keys, ...?rooms?.leave?.keys};
    for (final MapEntry(key: roomId, value: update)
        in rooms?.join?.entries ??
            const <MapEntry<String, JoinedRoomUpdate>>[]) {
      final changed =
          (update.timeline?.events?.isNotEmpty ?? false) ||
          (update.state?.isNotEmpty ?? false) ||
          (update.accountData?.isNotEmpty ?? false) ||
          update.unreadNotifications != null;
      inbox |= changed;
      // Someone read the messages; typing is not shown on the watch.
      if (changed ||
          (update.ephemeral?.any((event) => event.type == 'm.receipt') ??
              false)) {
        chats.add(roomId);
      }
    }
    if (inbox) _markInbox();
    if (chats.isNotEmpty) _markChats(chats);
  }

  Timer? _eventTimer;
  bool _changedInbox = false;
  final _changedChats = <String>{};

  /// Rooms with news for a watch showing them; null when anything may have
  /// changed.
  void _markChats(Set<String>? rooms) {
    if (_subscribed.isEmpty) return;
    _changedChats.addAll(rooms ?? const {'*'});
    _scheduleEvents();
  }

  void _scheduleEvents() =>
      _eventTimer ??= Timer(const Duration(milliseconds: 500), () {
        _eventTimer = null;
        unawaited(_sendEvents());
      });

  Future<void> _sendEvents() async {
    final inbox = _changedInbox;
    final rooms = {..._changedChats};
    _changedInbox = false;
    _changedChats.clear();
    final now = DateTime.now();
    _subscribed.removeWhere((_, until) => until.isBefore(now));
    final client = _session.client;
    if (_subscribed.isEmpty || client == null || !WatchSettings.enabled) return;
    try {
      final chats = WatchChats(_phone.personalOf(client));
      final receivers = <String?, Set<String>>{};
      for (final (nodeId, chatId) in _subscribed.keys) {
        if (chatId == null
            ? inbox
            : rooms.contains('*') || _concerns(chats, chatId, rooms)) {
          (receivers[chatId] ??= {}).add(nodeId);
        }
      }
      for (final MapEntry(key: chatId, value: nodeIds) in receivers.entries) {
        final allowed = await _allowed(nodeIds);
        if (!WatchSettings.enabled || !identical(_session.client, client)) {
          return;
        }
        if (allowed.isEmpty) continue;
        await _transport.event(
          jsonEncode({
            'v': watchProtocolVersion,
            'type': chatId == null ? 'inbox' : 'chat',
            'chatId': ?chatId,
          }),
          allowed,
        );
      }
    } catch (_) {
      // The watch also refreshes when it is opened or subscribes again.
    }
  }

  /// Those of [nodeIds] that may get content now.
  Future<List<String>> _allowed(Set<String> nodeIds) async {
    final locked = !nodeIds.every(KnownWatches.isSecure) && await _locked();
    return [
      for (final id in nodeIds)
        if (!locked || KnownWatches.isSecure(id)) id,
    ];
  }

  static bool _concerns(WatchChats chats, String chatId, Set<String> rooms) {
    try {
      return chats
          .resolve(chatId)
          .sources
          .any((source) => rooms.contains(source.id));
    } on WatchError {
      // It is gone; the watch learns that by asking.
      return true;
    }
  }

  // ---- The published inbox ----

  static const _debounce = Duration(milliseconds: 1500);
  static const _maxWait = Duration(seconds: 10);

  Timer? _timer;
  Stopwatch? _firstPending;

  void _markInbox() {
    if (_subscribed.isNotEmpty) {
      _changedInbox = true;
      _scheduleEvents();
    }
    final pending = _firstPending ??= Stopwatch()..start();
    final left = _maxWait - pending.elapsed;
    _timer?.cancel();
    _timer = Timer(
      left < _debounce ? (left.isNegative ? Duration.zero : left) : _debounce,
      () => unawaited(refresh()),
    );
  }

  /// Increments when an earlier decision about what may be published no
  /// longer holds.
  int _generation = 0;
  Future<void>? _publishing;
  bool _again = false;

  /// The content last published, without its time, and whose it is. The
  /// content names the account too: a sign-out or another account is always
  /// a change, also when nothing else could be seen before.
  ({String? account, String content})? _published;
  ({List<WatchNode> nodes, Stopwatch age})? _nodes;

  /// Brings the published inbox up to date now.
  Future<void> refresh() {
    _timer?.cancel();
    _timer = null;
    _firstPending = null;
    // Nothing was ever published: no watch has asked for anything.
    if (AppSettings.personalWatchNodes.value.isEmpty) return Future.value();
    if (_publishing case final running?) {
      _again = true;
      return running;
    }
    return _publishing = _publishAll().whenComplete(() => _publishing = null);
  }

  Future<void> _publishAll() async {
    do {
      _again = false;
      try {
        await _publish();
      } catch (_) {
        // Unknown what the watch has now: the next change publishes again.
        _published = null;
      }
    } while (_again);
  }

  Future<void> _publish() async {
    final generation = _generation;
    final enabled = WatchSettings.enabled;
    final session = _session;
    final client = session.client;
    final account = session.account;
    final Map<String, Object?> inbox;
    if (!enabled || session.signedOut) {
      inbox = _hiddenInbox(account, 0);
    } else {
      final nodes = await _connected();
      var hidden = await _hides(nodes);
      if (client == null) {
        // Still opening: what is published stays, unless it must go.
        if (!hidden) return;
        inbox = _hiddenInbox(account, 0);
      } else {
        if (!hidden && nodes != null && nodes.isEmpty) {
          // The app was removed from the watch, nobody reads it. Only the
          // chats of an account that was left may not stay there.
          final last = _published?.account ?? WatchAccount.greeted;
          if (last.isEmpty || last == account) return;
          hidden = true;
        }
        inbox = await _snapshot(client, hidden: hidden);
        if (!hidden && await _hides(nodes)) {
          _again = true;
          return;
        }
      }
    }
    // The lock was set, the feature switched off or the account changed
    // meanwhile: decide again.
    if (generation != _generation ||
        enabled != WatchSettings.enabled ||
        !identical(client, _session.client)) {
      _again = true;
      return;
    }
    final publish = (
      account: account,
      content: jsonEncode({...inbox}..remove('updatedAt')),
    );
    if (publish == _published) return;
    await _transport.publishInbox(jsonEncode(inbox));
    _published = publish;
  }

  /// Whether the published inbox, which every watch of this phone gets, must
  /// not have names and text now.
  Future<bool> _hides(List<String>? nodes) async =>
      await _locked() && (nodes == null || !KnownWatches.allSecure(nodes));

  Future<Map<String, Object?>> _snapshot(
    Client client, {
    required bool hidden,
  }) async {
    try {
      await _loaded(client).timeout(const Duration(seconds: 15));
    } catch (_) {
      // Hiding must not wait for a store that cannot be read.
      if (hidden) return _hiddenInbox(WatchAccount.of(client), 0);
      rethrow;
    }
    final personal = _phone.personalOf(client);
    if (hidden) {
      return _hiddenInbox(WatchAccount.of(client), WatchChats(personal).unread);
    }
    return _requests.inbox(
      personal,
      filter: 'main',
      budget: WatchBudget(const Duration(seconds: 10)),
      onDisk: true,
    );
  }

  /// The ids of all watches with the app, asked at most once a minute.
  Future<List<String>?> _connected() async {
    var known = _nodes;
    if (known == null || known.age.elapsed > const Duration(minutes: 1)) {
      try {
        known = _nodes = (
          nodes: await _transport.nodes().timeout(const Duration(seconds: 4)),
          age: Stopwatch()..start(),
        );
      } catch (_) {
        return null;
      }
    }
    return [for (final node in known.nodes) node.id];
  }

  /// Applies a changed lock, setting or sign-out at once: the published
  /// inbox, live changes and open conversations.
  Future<void> rulesChanged() async {
    _generation++;
    _nodes = null;
    if (_session.signedOut || !WatchSettings.enabled) {
      _subscribed.clear();
      _requests.closeHistories();
      _stopListening();
    } else {
      if (_subscribed.isNotEmpty && await _locked()) {
        _subscribed.removeWhere((key, _) => !KnownWatches.isSecure(key.$1));
      }
      _listen();
    }
    await refresh();
  }

  @visibleForTesting
  void dispose() {
    _stopListening();
    _subscribed.clear();
    _requests.closeHistories();
  }
}

/// The rules as they are now, for a request that is already running.
class _Guard implements WatchGuard {
  _Guard(this._bridge, this._client, this._nodeId, {required bool secure})
    : _userId = _client.userID,
      _claimed = secure;

  final WatchBridge _bridge;
  final Client _client;
  final String _nodeId;
  final String? _userId;
  final bool _claimed;

  @override
  void current() {
    if (!WatchSettings.enabled) throw WatchError.disabled;
    final session = _bridge._session;
    final client = session.client;
    if (identical(client, _client) && client?.userID == _userId) return;
    // The same account under a new client (a restarted app surface) or one
    // still opening: the watch keeps what it has and asks again.
    throw session.signedOut || (client != null && client.userID != _userId)
        ? WatchError.signedOut
        : WatchError.notReady;
  }

  /// Whether names and text must stay on the phone. A later request may have
  /// told that the watch lost its screen lock.
  Future<bool> hides() async {
    current();
    final secure = _claimed && KnownWatches.isSecure(_nodeId);
    final hides = !secure && await _bridge._locked();
    current();
    return hides;
  }

  @override
  Future<void> allow() async {
    if (await hides()) throw WatchError.contentHidden;
  }
}
