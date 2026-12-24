// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:chatloom/config/setting_keys.dart';
import 'package:chatloom/pages/chat/conversation_message_actions.dart';
import 'package:chatloom/personal/capabilities.dart';
import 'package:chatloom/personal/message_notification.dart'
    show personalAppLockConfigured;
import 'package:chatloom/personal/personal_client.dart';
import 'package:chatloom/personal/presence_status.dart';
import 'package:chatloom/personal/suggestions/suggestion_service.dart';
import 'package:chatloom/personal/wear/watch_account.dart';
import 'package:chatloom/personal/wear/watch_chats.dart';
import 'package:chatloom/personal/wear/watch_protocol.dart';
import 'package:chatloom/personal/wear/watch_published.dart';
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
/// keeps no listeners or timers, reads nothing and makes no platform calls
/// beyond `ready`.
class WatchBridge {
  WatchBridge(
    this._transport, {
    WatchPhone phone = const WatchPhone(),
    this.publishEvery = const Duration(minutes: 1),
  }) : _phone = phone,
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
    if (bridge == null || !KnownWatches.any) return;
    try {
      // A push may bring its message without a sync the bridge would see.
      bridge
        .._markInboxEvent()
        .._markChats(null);
      await bridge.refresh(leaving: true).timeout(const Duration(seconds: 6));
    } catch (_) {}
  }

  /// The app left the screen. Android may stop this process or its timers
  /// soon, so a change still waiting for its turn goes now.
  static void appLeft() {
    final bridge = _instance;
    if (bridge == null || bridge._timer == null) return;
    unawaited(bridge.refresh(leaving: true));
  }

  /// The app lock was [set] (or changed), or removed.
  static void lockChanged({required bool set}) =>
      _instance?.rulesChanged(revoke: set);

  /// A setting that decides what a watch may show or offers it changed.
  static void settingsChanged() => _instance?.rulesChanged();

  /// Another account was opened in the app, one signed in or one left.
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
    if (KnownWatches.any) {
      // First thing, before any chat is read: what the last process could
      // not hide any more, or what the rules hide since then.
      unawaited(_refresh(onlyHide: true));
      try {
        // Requests wait on the native side until the chats can be read.
        final client = _session.client;
        if (client != null) {
          await _loaded(client).timeout(const Duration(seconds: 20));
        }
      } catch (_) {
        // Answered with `not_ready`, which tells the watch more than silence.
      }
    }
    try {
      await _transport.ready();
    } catch (_) {
      // No Play services or an old native side: there is no watch.
      return;
    }
    _listen();
    // What changed while no process ran. The app has enough to do first.
    if (KnownWatches.any) _lookIn(const Duration(seconds: 10));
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
      // Files asked for while this watch still had a screen lock.
      if (!request.secure && await _locked()) _revokeMedia();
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
          // Before the chat is read. An older page says nothing about the
          // newest messages.
          final rev =
              method == WatchMethod.messages &&
                  request.params.optionalText('before') == null
              ? _rev(personal, request.params.text('chatId'))
              : null;
          final result = await _requests.answer(
            personal,
            nodeId,
            request,
            budget,
            guard,
          );
          return rev == null ? result : {...result, 'rev': rev};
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
      // Before the list is read: a change in between makes it an old one.
      final rev = hello ? null : _rev(personal, null);
      final result = hello
          ? await _hello(personal, hidden: false)
          : await _requests.answer(personal, nodeId, request, budget, guard);
      if (!await guard.hides()) {
        return rev == null ? result : {...result, 'rev': rev};
      }
    }
    return hello
        ? await _hello(personal, hidden: true)
        : {
            ..._hiddenInbox(
              WatchAccount.of(personal.client),
              WatchChats(personal).unread,
            ),
            'updatedAt': _requests.clock.next(),
          };
  }

  /// Whether an app lock is set now. Fails closed: one that cannot be read,
  /// or not in time, counts as set. One that was set while it was read does
  /// too.
  Future<bool> _locked() async {
    while (true) {
      final generation = _generation;
      try {
        if (await personalAppLockConfigured().timeout(
          const Duration(seconds: 3),
        )) {
          return true;
        }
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
        'suggestions': await _suggestionsOffered(personal),
      },
    };
  }

  static const _offeredKey = 'watchSuggestions';

  /// Whether the watch shows "Suggest replies". A process that just started
  /// has not heard from the worker yet and goes by what the last one knew;
  /// the request itself always checks.
  static Future<bool> _suggestionsOffered(PersonalClient personal) async {
    final heartbeat = personal.workerReadiness;
    var offered = SuggestionService.offeredBy(heartbeat);
    try {
      final stored =
          (await personal.readLocalRecord(_offeredKey))?['offered'] == true;
      if (heartbeat == null) {
        offered = stored;
      } else if (stored != offered) {
        await personal.writeLocalRecord(_offeredKey, {'offered': offered});
      }
    } catch (_) {
      // Without the private store only what is known now counts.
    }
    return offered && suggestionPolicyOf(personal).enabled;
  }

  // ---- Live changes ----

  static const _subscriptionTime = Duration(seconds: 90);
  static const _catchUpEvery = Duration(seconds: 15);

  /// Node and chat (null: the inbox) → until when changes are reported.
  final _subscribed = <(String, String?), DateTime>{};
  DateTime? _caughtUpAt;

  /// How long until [at], which is at most [limit] away unless the clock was
  /// set back. Not by a [Stopwatch], which stands still while the phone
  /// sleeps; a timer may be a little ahead of the clock.
  static Duration _until(DateTime? at, Duration limit) {
    final left = at?.difference(DateTime.now()) ?? Duration.zero;
    return left < const Duration(milliseconds: 50) || left > limit
        ? Duration.zero
        : left;
  }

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
    if (_until(_caughtUpAt?.add(_catchUpEvery), _catchUpEvery) ==
        Duration.zero) {
      _caughtUpAt = now;
      // Its news arrives as events; the answer does not wait for it.
      unawaited(
        Future.sync(
          () => _phone.catchUp(personal.client),
        ).catchError((Object _) {}),
      );
    }
    return {'rev': ?_rev(personal, chatId)};
  }

  // Changes since the bridge started, counted together. A revision names the
  // last one of the list or of a chat, so that a watch that renews its
  // subscription learns about an event it missed.
  final _process = base64Url.encode([
    for (var i = 0; i < 6; i++) Random.secure().nextInt(256),
  ]);
  int _changes = 0;
  int _inboxChange = 0;

  /// The last change that may concern every chat, and later ones by room.
  int _commonChange = 0;
  final _roomChanges = <String, int>{};

  /// The revision of [chatId] (null: the list) in this process, or null when
  /// this account is not followed.
  String? _rev(PersonalClient personal, String? chatId) {
    if (!identical(_listeningTo, personal.client)) return null;
    var change = chatId == null ? _inboxChange : _commonChange;
    if (chatId != null) {
      for (final source in WatchChats(personal).resolve(chatId).sources) {
        change = max(change, _roomChanges[source.id] ?? 0);
      }
    }
    return '$_process.$change';
  }

  Client? _listeningTo;
  final _listeners = <StreamSubscription<Object?>>[];

  @visibleForTesting
  bool get listening => _listeningTo != null;

  /// Nothing is followed and nothing is planned.
  @visibleForTesting
  bool get idle =>
      !listening && _timer == null && _chatTimer == null && _inboxTimer == null;

  /// Follows the account's changes, from the first request of a watch on.
  void _listen() {
    final wanted = WatchSettings.enabled && KnownWatches.any;
    if (!wanted && _listeningTo == null) return;
    final session = _session;
    final client = wanted ? session.client : null;
    if (identical(client, _listeningTo)) return;
    // Between two accounts, or right before a sign-out is reported: that
    // report must still arrive here.
    if (wanted && client == null && !session.signedOut) return;
    if (_listeningTo != null) {
      _stopListening();
      // They showed the chats of the account before.
      _revokeMedia();
      _subscribed.clear();
      _requests.closeHistories();
      _markInbox();
    }
    if (client == null) return;
    _listeningTo = client;
    // Nobody counted until now.
    _inboxChange = _commonChange = ++_changes;
    _roomChanges.clear();
    _listeners.addAll([
      client.onSync.stream.listen(_onSync, onError: (_) {}),
      _phone.personalOf(client).changeDetails.listen((change) {
        if (!change.content || change.draftsOnly) return;
        _markInbox();
        _markChats(null);
      }, onError: (_) {}),
      client.onLoginStateChanged.stream.listen((state) {
        if (state != LoginState.loggedIn) rulesChanged(revoke: true);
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
    _chatTimer?.cancel();
    _chatTimer = null;
    _inboxTimer?.cancel();
    _inboxTimer = null;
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
          accountDataBeyondPresence(update.accountData) ||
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

  static const _eventDelay = Duration(milliseconds: 500);

  /// Every inbox event makes the watch load its open list again.
  static const _inboxEventEvery = Duration(seconds: 2);

  Timer? _chatTimer;
  Timer? _inboxTimer;
  DateTime? _inboxEventAt;
  final _changedChats = <String>{};

  /// Rooms with news for a watch showing them; null when anything may have
  /// changed.
  void _markChats(Set<String>? rooms) {
    final change = ++_changes;
    if (rooms == null) {
      _commonChange = change;
      _roomChanges.clear();
    } else {
      for (final room in rooms) {
        _roomChanges[room] = change;
      }
    }
    if (!_subscribed.keys.any((key) => key.$2 != null)) return;
    _changedChats.addAll(rooms ?? const {'*'});
    _chatTimer ??= Timer(_eventDelay, () {
      _chatTimer = null;
      final changed = {..._changedChats};
      _changedChats.clear();
      unawaited(_sendEvents(changed));
    });
  }

  /// The first change is reported quickly, further ones together, and the
  /// last one always.
  void _markInboxEvent() {
    _inboxChange = ++_changes;
    if (!_subscribed.keys.any((key) => key.$2 == null)) return;
    final wait = _until(_inboxEventAt?.add(_inboxEventEvery), _inboxEventEvery);
    _inboxTimer ??= Timer(wait < _eventDelay ? _eventDelay : wait, () {
      _inboxTimer = null;
      _inboxEventAt = DateTime.now();
      unawaited(_sendEvents(null));
    });
  }

  /// Tells the watches that show one of [rooms]; null: the inbox.
  Future<void> _sendEvents(Set<String>? rooms) async {
    final now = DateTime.now();
    _subscribed.removeWhere((_, until) => until.isBefore(now));
    final client = _session.client;
    if (_subscribed.isEmpty || client == null || !WatchSettings.enabled) return;
    try {
      late final chats = WatchChats(_phone.personalOf(client));
      final receivers = <String?, Set<String>>{};
      for (final (nodeId, chatId) in _subscribed.keys) {
        final concerned = chatId == null
            ? rooms == null
            : rooms != null &&
                  (rooms.contains('*') || _concerns(chats, chatId, rooms));
        if (concerned) (receivers[chatId] ??= {}).add(nodeId);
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

  /// Between two publications that wake the watch, unless what may be seen
  /// changes. In between nothing is computed or sent, only remembered.
  final Duration publishEvery;

  /// Between two looks for a change worth publishing.
  Duration get _lookEvery => publishEvery ~/ 4;
  static const _debounce = Duration(milliseconds: 1500);

  Timer? _timer;
  DateTime? _timerAt;
  DateTime? _lookedAt;

  /// The inbox may have changed.
  void _markInbox() {
    _markInboxEvent();
    final looked = _until(_lookedAt?.add(_lookEvery), _lookEvery);
    final turn = _until(_nextWake, publishEvery * 2);
    final wait = looked > turn ? looked : turn;
    _lookIn(wait < _debounce ? _debounce : wait);
  }

  /// Looks for a change after [wait], or when it is planned already if that
  /// is sooner.
  void _lookIn(Duration wait) {
    if (_disposed) return;
    final now = DateTime.now();
    final at = now.add(wait);
    final planned = _timer == null ? null : _timerAt;
    // One that should be over by now slept with the phone.
    if (planned != null && !planned.isBefore(now) && !planned.isAfter(at)) {
      return;
    }
    _timer?.cancel();
    _timerAt = at;
    _timer = Timer(wait, () => unawaited(refresh()));
  }

  /// Increments when an earlier decision about what may be published no
  /// longer holds.
  int _generation = 0;
  Future<void>? _publishing;

  /// Completes when the rules change while something is being published.
  Completer<void>? _overtaken;
  bool _again = false;
  bool _leaving = false;
  int _failures = 0;

  /// The watch may still show what it must not.
  bool _hideOwed = false;

  /// What the watches have; null when that is not certain.
  WatchPublished? _published;
  bool _publishedRead = false;

  /// When something was published last, and when the last change of what may
  /// be seen was.
  DateTime? _publishedAt, _ruledAt;

  /// From when on a change may wake the watch again.
  DateTime? _nextWake;
  ({List<WatchNode> nodes, DateTime until})? _nodes;

  /// Looks at the inbox now and publishes what may go out now; the rest is
  /// planned. Before the process may stop ([leaving]) nothing is left to a
  /// plan.
  Future<void> refresh({bool leaving = false}) => _refresh(leaving: leaving);

  Future<void> _refresh({bool leaving = false, bool onlyHide = false}) {
    _timer?.cancel();
    _timer = null;
    // Nothing was ever published: no watch has asked for anything.
    if (AppSettings.personalWatchNodes.value.isEmpty) return Future.value();
    _leaving |= leaving;
    if (_publishing case final running?) {
      _again = true;
      return running;
    }
    return _publishing = _publishAll(onlyHide: onlyHide);
  }

  Future<void> _publishAll({required bool onlyHide}) async {
    var hide = onlyHide;
    do {
      _again = false;
      final leaving = _leaving;
      _leaving = false;
      if (!hide) _lookedAt = DateTime.now();
      _overtaken = Completer();
      try {
        await _publish(leaving: leaving, onlyHide: hide);
        _failures = 0;
      } on _Overtaken {
        _again = true;
        _leaving |= leaving;
      } catch (_) {
        _failures++;
        if (_hideOwed) {
          // For as long as this process lives; the next one begins with it.
          _lookIn(_hidePause);
        } else if (_failures <= 5) {
          // Not for ever on a phone where it never works.
          _lookIn(_lookEvery * _failures);
        }
      }
      hide = false;
    } while (_again);
    // Right after the last look at [_again]: a change from here on starts
    // the next publication.
    _overtaken = null;
    _publishing = null;
  }

  Duration get _hidePause {
    const first = Duration(milliseconds: 100), longest = Duration(minutes: 10);
    final pause =
        (_lookEvery > first ? _lookEvery : first) *
        (1 << min(_failures - 1, 9));
    return pause < longest ? pause : longest;
  }

  /// [work], unless the rules change before it is done: then nobody waits
  /// for it any longer.
  Future<T> _unlessOvertaken<T>(Future<T> work) => Future.any<T>([
    work,
    _overtaken!.future.then<T>((_) => throw const _Overtaken()),
  ]);

  /// Throws [_Overtaken] when the rules changed meanwhile: what was computed
  /// is thrown away, never published late.
  Future<void> _publish({required bool leaving, required bool onlyHide}) async {
    if (!_publishedRead) {
      _publishedRead = true;
      _published = WatchPublished.stored();
    }
    _hideOwed = false;
    final generation = _generation;
    final enabled = WatchSettings.enabled;
    final session = _session;
    final client = session.client;
    final account = session.account;
    final last = _published;
    // Whether the watch may show something that a list without content takes
    // away. That one waits for nothing it can do without.
    final must =
        last == null ||
        !last.hidden ||
        last.signedOut != session.signedOut ||
        last.account != account;
    if (onlyHide && !must) return;
    Map<String, Object?>? hiddenInbox;
    WatchInbox? page;
    List<String>? nodes;
    var counted = true, replaced = false;
    if (session.signedOut) {
      hiddenInbox = const {'hidden': true, 'signedOut': true};
    } else if (!enabled) {
      hiddenInbox = _hiddenInbox(account, 0);
    } else {
      final locked = await _unlessOvertaken(_locked());
      // Asking for the watches can take seconds and cannot allow anything
      // when one of those that are known has no lock.
      var hidden = locked && !KnownWatches.allSecure(const []);
      // The chats of an account that was left go first. Those of this one may
      // take long to read, or fail.
      final owner = last?.account ?? WatchAccount.greeted;
      replaced =
          !hidden &&
          client != null &&
          account != null &&
          owner.isNotEmpty &&
          owner != account;
      if (onlyHide && !hidden && !replaced) return;
      if (!hidden && !replaced) {
        nodes = await _unlessOvertaken(_connected());
        hidden = locked && (nodes == null || !KnownWatches.allSecure(nodes));
      }
      if (client == null) {
        // Still opening: what is published stays, unless it must go.
        if (!hidden || !must) return;
        hiddenInbox = _hiddenInbox(account, 0);
        counted = false;
      } else if (replaced) {
        hiddenInbox = _hiddenInbox(account, 0);
      } else {
        // The app was removed from the watch, nobody reads it.
        if (!hidden && nodes != null && nodes.isEmpty) return;
        if (hidden) {
          final unread = await _unlessOvertaken(_unread(client, must: must));
          counted = unread != null;
          hiddenInbox = _hiddenInbox(account, unread ?? 0);
        } else {
          page = await _unlessOvertaken(_firstPage(client));
        }
      }
    }
    final next = page == null
        ? WatchPublished.of(hiddenInbox!)
        : WatchPublished.of(page.head, rows: page.rows, hasMore: page.hasMore);
    final wake = _wakes(last, next, leaving: leaving);
    if (wake == null) return;
    _hideOwed = next.hidden && must;
    final Map<String, Object?> inbox;
    if (page == null) {
      inbox = {...hiddenInbox!, 'updatedAt': _requests.clock.next()};
      // The next process must not take the chats for shown and unchanged. It
      // would hide them again in any case, so this does not wait.
      if (must) unawaited(_forget());
    } else {
      inbox = await _unlessOvertaken(
        page.complete().timeout(const Duration(seconds: 10)),
      );
      // Should the process end before this is noted, the next one must not
      // believe that nothing is shown.
      if (last == null || !last.sameRules(next)) {
        await _unlessOvertaken(
          WatchPublished.forget().timeout(const Duration(seconds: 3)),
        );
      }
      if (await _unlessOvertaken(_hides(nodes))) throw const _Overtaken();
    }
    // The lock was set, the feature switched off or the account changed
    // meanwhile: decide again.
    if (generation != _generation ||
        enabled != WatchSettings.enabled ||
        !identical(client, _session.client)) {
      throw const _Overtaken();
    }
    try {
      await _unlessOvertaken(
        _transport
            .publishInbox(jsonEncode(inbox), urgent: wake)
            .timeout(const Duration(seconds: 10)),
      );
    } catch (_) {
      // Unknown what the watch has now: any state is a change. A later one
      // replaces it, also on its way: the watch ignores what is older.
      _published = null;
      unawaited(_forget());
      rethrow;
    }
    final now = DateTime.now();
    _publishedAt = now;
    if (last == null || !last.sameRules(next)) {
      _ruledAt = now;
      _nextWake = now.add(publishEvery);
    } else if (wake) {
      // A turn taken early is missing later: one a minute on average.
      final early = _until(_nextWake, publishEvery * 2);
      _nextWake = now.add(
        publishEvery + (early < publishEvery ? early : publishEvery),
      );
    }
    final published = _published = wake || last == null
        ? next
        : next.withSurfaceOf(last);
    if (!counted) {
      // The number follows as soon as it is known.
      _nextWake = null;
      _lookIn(_lookEvery);
    } else if (replaced) {
      // Now what this account has to show. A process that has just started
      // looks by itself.
      _nextWake = null;
      if (!onlyHide) {
        _again = true;
        _leaving |= leaving;
      }
    }
    try {
      await _unlessOvertaken(
        published.store().timeout(const Duration(seconds: 3)),
      );
    } catch (_) {
      // The next process publishes once more.
    }
  }

  static Future<void> _forget() async {
    try {
      await WatchPublished.forget();
    } catch (_) {
      // In memory it is forgotten all the same.
    }
  }

  /// Whether [next] goes out now and wakes the watch for it, or null when it
  /// does not go out now. Later turns are planned here.
  bool? _wakes(
    WatchPublished? last,
    WatchPublished next, {
    required bool leaving,
  }) {
    // Whose chats these are, and whether names may be seen, never waits.
    if (last == null || !last.sameRules(next)) return true;
    if (last.surface != next.surface) {
      final wait = _until(_nextWake, publishEvery * 2);
      if (wait == Duration.zero) return true;
      // The minute may never end for this process: it takes the next turn
      // now, once. A list without content is never sent the slow way: it
      // would take the place of one that has not left the phone yet.
      if (leaving && (next.hidden || wait <= publishEvery)) return true;
      _lookIn(wait);
      if (!leaving || last.content == next.content) return null;
    } else {
      if (last.content == next.content) return null;
      final wait = _until(_publishedAt?.add(publishEvery), publishEvery);
      if (!leaving && wait > Duration.zero) {
        _lookIn(wait);
        return null;
      }
    }
    return next.hidden ||
        // As above: another account's chats may still wait to be replaced.
        _until(_ruledAt?.add(publishEvery), publishEvery) > Duration.zero;
  }

  /// Whether the published inbox, which every watch of this phone gets, must
  /// not have names and text now.
  Future<bool> _hides(List<String>? nodes) async =>
      await _locked() && (nodes == null || !KnownWatches.allSecure(nodes));

  /// The number of unread chats. Hiding what the watch shows ([must]) does
  /// not wait for a store that is slow or cannot be read: null then.
  Future<int?> _unread(Client client, {required bool must}) async {
    try {
      await _loaded(client).timeout(
        must ? const Duration(seconds: 1) : const Duration(seconds: 15),
      );
      return WatchChats(_phone.personalOf(client)).unread;
    } catch (_) {
      if (!must) rethrow;
      return null;
    }
  }

  Future<WatchInbox> _firstPage(Client client) async {
    await _loaded(client).timeout(const Duration(seconds: 15));
    return _requests.inbox(
      _phone.personalOf(client),
      filter: 'main',
      budget: WatchBudget(const Duration(seconds: 10)),
      onDisk: true,
    );
  }

  /// The ids of all watches with the app, asked at most once a minute.
  Future<List<String>?> _connected() async {
    const keep = Duration(minutes: 1);
    var known = _nodes;
    if (known == null || _until(known.until, keep) == Duration.zero) {
      try {
        known = _nodes = (
          nodes: await _transport.nodes().timeout(const Duration(seconds: 4)),
          until: DateTime.now().add(keep),
        );
      } catch (_) {
        return null;
      }
    }
    return [for (final node in known.nodes) node.id];
  }

  /// Applies a changed lock, setting or sign-out at once: files on their way
  /// to a watch ([revoke], and always when there is nothing to show any
  /// more), the published inbox, live changes and open conversations.
  Future<void> rulesChanged({bool revoke = false}) async {
    _generation++;
    _nodes = null;
    // No watch has ever asked for anything: nothing is open or published.
    if (AppSettings.personalWatchNodes.value.isEmpty) return;
    final closed = _session.signedOut || !WatchSettings.enabled;
    if (revoke || closed) _revokeMedia();
    if (closed) {
      _subscribed.clear();
      _requests.closeHistories();
      _stopListening();
    } else {
      _listen();
    }
    _failures = 0;
    // Ahead of a list that is being read or sent under the old rules.
    if (_overtaken case final running? when !running.isCompleted) {
      running.complete();
    }
    final published = refresh();
    if (_subscribed.isNotEmpty && await _locked()) {
      _subscribed.removeWhere((key, _) => !KnownWatches.isSecure(key.$1));
    }
    await published;
  }

  /// Without waiting for it, or for anything before it.
  void _revokeMedia() => unawaited(
    Future.sync(_transport.revokeMedia).catchError((Object _) {
      // An old native side: its files are checked before they are handed
      // over, as before.
    }),
  );

  bool _disposed = false;

  @visibleForTesting
  void dispose() {
    _disposed = true;
    _stopListening();
    _subscribed.clear();
    _requests.closeHistories();
  }
}

/// The rules changed while something was prepared under the old ones.
class _Overtaken implements Exception {
  const _Overtaken();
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
