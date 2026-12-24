// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';

import 'package:chatloom/personal/conversation_classification.dart';
import 'package:chatloom/personal/disappearing_state.dart';
import 'package:chatloom/personal/personal_client.dart';
import 'package:chatloom/personal/privacy.dart';
import 'package:chatloom/personal/suggestions/suggestion_context.dart';
import 'package:chatloom/personal/worker_readiness.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:matrix/matrix.dart';
import 'package:personal_core/personal_core.dart';
import 'package:uuid/uuid.dart';

/// Why there are no suggestions, besides the worker's [SuggestionErrors].
abstract final class SuggestionProblems {
  static const notReady = 'suggest_not_ready';
  static const notAllowed = 'suggest_not_allowed';
  static const noMessages = 'suggest_no_messages';
  static const offline = 'suggest_offline';
  static const timeout = 'suggest_timeout';
  static const cancelled = 'suggest_cancelled';
}

class SuggestionException implements Exception {
  final String code;

  /// The request may have reached the worker, so it may have been paid for.
  final bool sent;
  const SuggestionException(this.code, {this.sent = false});
  @override
  String toString() => 'SuggestionException($code)';
}

/// One short line for the composer's strip.
String suggestionErrorText(String code) => switch (code) {
  SuggestionErrors.notConfigured =>
    'Reply suggestions are not set up on your server.',
  SuggestionErrors.busy => 'Another request is still running. Try again.',
  SuggestionErrors.dailyBudget => 'Today’s limit for suggestions is used up.',
  SuggestionErrors.keyRejected => 'The AI provider rejected the key.',
  SuggestionErrors.creditEmpty => 'The AI provider is out of credit.',
  SuggestionErrors.rateLimited =>
    'The AI provider is busy. Try again in a minute.',
  SuggestionErrors.unavailable => 'The AI provider cannot be reached.',
  SuggestionProblems.notReady => 'Your server is not connected right now.',
  SuggestionProblems.notAllowed => 'Suggestions are off for this chat.',
  SuggestionProblems.noMessages => 'There is nothing to reply to here.',
  SuggestionProblems.offline => 'No connection. Try again.',
  SuggestionProblems.timeout ||
  SuggestionErrors.expired => 'This took too long. Try again.',
  _ => 'Could not get suggestions. Try again.',
};

/// The synced settings as this device has them. Whether anything may be sent
/// is up to [SuggestionService.available] as well.
SuggestionPolicy suggestionPolicyOf(PersonalClient personal) =>
    SuggestionPolicy.fromValue(personal.values[suggestionPolicyEntity]);

/// The settings allow [room]; its network counts under the bridge's own name
/// and under the common one.
bool suggestionsAllowedIn(PersonalClient personal, Room room) {
  if (room.isSpace ||
      room.membership != Membership.join ||
      PersonalPrivacy.isJournal(room)) {
    return false;
  }
  final policy = suggestionPolicyOf(personal);
  final network = PersonalClient.networkOf(room);
  return policy.allows(roomId: room.id, network: network) &&
      policy.allows(
        roomId: room.id,
        network: canonicalNetwork(network) ?? network,
      );
}

/// Whether suggestions may be made in a conversation at all. One chat with
/// disappearing messages rules out a whole merged person.
bool suggestionsAllowed(
  PersonalClient personal,
  Room target,
  Iterable<Room> sources,
) =>
    suggestionsAllowedIn(personal, target) &&
    !roomMayDisappear(target) &&
    !sources.any(roomMayDisappear);

/// What the suggestions are for, fixed when the user asks.
class SuggestionAsk {
  const SuggestionAsk({
    required this.target,
    required this.sources,
    this.replyTo,
    this.threadId,
    this.thread = const [],
    this.avoid = const [],
    this.surface = true,
    this.beforeSend,
    this.catchUp,
    this.atMost = SuggestionLimits.appTimeout,
  });

  /// The chat the reply would go to.
  final Room target;

  /// Every chat of the conversation (a merged person has several).
  final List<Room> sources;
  final Event? replyTo;
  final String? threadId;

  /// The loaded messages of [threadId].
  final List<SuggestionEvent> thread;
  final List<String> avoid;

  /// Asked for in the app: an app lock drops the request. A watch has rules
  /// of its own ([beforeSend]).
  final bool surface;

  /// The last look at the rules before anything leaves this device. Nothing
  /// waits between its end and the sending.
  final Future<void> Function()? beforeSend;

  /// Fetches news while no sync loop runs (the app is closed).
  final Future<void> Function()? catchUp;

  /// How long to wait for the answer.
  final Duration atMost;
}

/// Asks the paired worker for reply suggestions: one encrypted device message
/// there, one back. Nothing is stored, nothing is written to a room, and a
/// request is never repeated by itself, because each one costs money. It has
/// no way to send a message to anyone.
class SuggestionService {
  static final _instances = Expando<SuggestionService>('suggestions');
  static SuggestionService of(Client client) =>
      _instances[client] ??= SuggestionService(client);

  /// Tests: makes [of] return [service] for [client].
  @visibleForTesting
  static void debugUse(Client client, SuggestionService service) =>
      _instances[client] = service;

  @visibleForTesting
  SuggestionService(this.client, {PersonalClient? personal})
    : _fixedPersonal = personal;

  final Client client;
  final PersonalClient? _fixedPersonal;
  // Not kept: a new sign-in replaces it.
  PersonalClient get _personal => _fixedPersonal ?? PersonalClient.of(client);

  /// By the id of the chat to answer.
  final _running = <String, _Attempt>{};

  /// Whether the worker offers suggestions, by its last heartbeat.
  static bool offeredBy(WorkerReadiness? heartbeat) =>
      heartbeat?.suggestions == 'ready' &&
      heartbeat?.suggestionsVersion == SuggestionLimits.version;

  /// The worker answers right now and its session can be trusted.
  bool get available {
    final heartbeat = _personal.workerReadiness;
    // Online also means that the synced settings are loaded.
    return _personal.workerOnline &&
        suggestionPolicyOf(_personal).enabled &&
        heartbeat?.healthy != false &&
        heartbeat?.verified == true &&
        offeredBy(heartbeat) &&
        client.encryptionEnabled &&
        workerDevice != null;
  }

  /// The session the heartbeat came from: the only device that gets a request
  /// and the only one whose answer counts.
  DeviceKeys? get workerDevice {
    final key = _personal.workerReadiness?.deviceKey;
    final account = client.userID;
    if (key == null || key.isEmpty || account == null) return null;
    final devices = [
      for (final device
          in client.userDeviceKeys[account]?.deviceKeys.values ??
              const <DeviceKeys>[])
        if (device.curve25519Key == key) device,
    ];
    if (devices.length != 1) return null;
    final device = devices.single;
    return device.verified &&
            !device.blocked &&
            device.deviceId != client.deviceID
        ? device
        : null;
  }

  /// See [suggestionsAllowed].
  bool allowsConversation(Room target, Iterable<Room> sources) =>
      suggestionsAllowed(_personal, target, sources);

  /// Up to three texts. Throws a [SuggestionException].
  Future<List<String>> suggest(SuggestionAsk ask) async {
    final chat = ask.target.id;
    if (_running.containsKey(chat)) {
      throw const SuggestionException(SuggestionErrors.busy);
    }
    final attempt = _running[chat] = _Attempt(client, surface: ask.surface);
    try {
      return await _suggest(ask, attempt);
    } on SuggestionException {
      rethrow;
    } catch (_) {
      // The caller's own refusal passes as it is.
      if (ask.beforeSend != null && !attempt.sent) rethrow;
      throw SuggestionException(SuggestionErrors.failed, sent: attempt.sent);
    } finally {
      if (identical(_running[chat], attempt)) _running.remove(chat);
    }
  }

  /// Drops the request for [target]: its answer is not used any more.
  void cancel(Room target) => _running.remove(target.id)?.cancel();

  Future<List<String>> _suggest(SuggestionAsk ask, _Attempt attempt) async {
    void check() {
      if (attempt.dropped(client)) {
        throw SuggestionException(
          SuggestionProblems.cancelled,
          sent: attempt.sent,
        );
      }
    }

    void checkRules() {
      check();
      if (!allowsConversation(ask.target, ask.sources)) {
        throw const SuggestionException(SuggestionProblems.notAllowed);
      }
      if (!available) {
        throw const SuggestionException(SuggestionProblems.notReady);
      }
    }

    check();
    if (!available) {
      throw const SuggestionException(SuggestionProblems.notReady);
    }
    await attempt.race(
      Future.wait([ask.target, ...ask.sources].map(loadRoomState)),
    );
    checkRules();
    final context = await attempt.race(
      loadContext(
        {
          ask.target.id: ask.target,
          for (final source in ask.sources)
            // Chats switched off on their own are left out.
            if (suggestionsAllowedIn(_personal, source)) source.id: source,
        }.values.toList(),
        ask,
      ),
    );
    if (context.messages.isEmpty) {
      throw const SuggestionException(SuggestionProblems.noMessages);
    }
    if (client.userDeviceKeysLoading case final loading?) {
      await attempt.race(loading);
    }
    await attempt.race(ask.beforeSend?.call() ?? Future<void>.value());

    // From here to the sending nothing waits.
    checkRules();
    final device = workerDevice!;
    final account = client.userID!;
    final key = device.curve25519Key!;
    final now = DateTime.now();
    final request = SuggestionRequest(
      id: 'suggest-${const Uuid().v4()}',
      createdAt: now,
      now: suggestionTime(now),
      group: context.group,
      style: suggestionPolicyOf(_personal).effectiveStyle,
      messages: context.messages,
      replyTo: context.replyTo,
      avoid: ask.avoid.reversed
          .take(4 * SuggestionLimits.suggestions)
          .map(
            (text) => suggestionClip(text, SuggestionLimits.maxSuggestionChars),
          )
          .toList()
          .reversed,
    ).fitted();
    if (!request.isValid) {
      throw const SuggestionException(SuggestionErrors.invalidRequest);
    }

    final answer = Completer<SuggestionResult>();
    final answers = client.onToDeviceEvent.stream.listen((event) {
      if (answer.isCompleted || !_isFromWorker(event, account, key)) return;
      final result = SuggestionResult.tryParse(event.content);
      if (result != null && result.id == request.id) answer.complete(result);
    });
    try {
      attempt.sent = true;
      await attempt.race(_send(device, request));
      if (ask.catchUp case final catchUp?) {
        unawaited(_catchUp(catchUp, answer, attempt));
      }
      final result = await attempt.race(
        answer.future.timeout(
          ask.atMost,
          onTimeout: () => throw const SuggestionException(
            SuggestionProblems.timeout,
            sent: true,
          ),
        ),
      );
      check();
      if (result.error case final error?) {
        throw SuggestionException(error, sent: true);
      }
      return result.suggestions;
    } finally {
      attempt.finished = true;
      unawaited(answers.cancel());
    }
  }

  /// Only an event that arrived encrypted has [ToDeviceEvent.encryptedContent],
  /// and its sender key is the one that opened it.
  bool _isFromWorker(ToDeviceEvent event, String account, String key) =>
      event.type == SuggestionLimits.resultType &&
      event is! ToDeviceEventDecryptionError &&
      event.sender == account &&
      event.encryptedContent?['sender_key'] == key &&
      workerDevice?.curve25519Key == key;

  @visibleForTesting
  Future<SuggestionContext> loadContext(
    List<Room> sources,
    SuggestionAsk ask,
  ) => SuggestionHistory(
    personal: _personal,
    sources: sources,
    threadId: ask.threadId,
    thread: ask.thread,
  ).load(replyTo: ask.replyTo);

  @visibleForTesting
  Future<void> deliver(DeviceKeys device, SuggestionRequest request) =>
      client.sendToDeviceEncrypted(
        // The SDK takes devices out of the list it gets.
        [device],
        SuggestionLimits.requestType,
        request.toJson(),
        messageId: request.id,
        onlyVerified: true,
      );

  Future<void> _send(DeviceKeys device, SuggestionRequest request) async {
    final sending = deliver(device, request);
    try {
      await sending.timeout(const Duration(seconds: 8));
    } catch (_) {
      // The SDK keeps a failed device message for later. This one must not go
      // out when nobody waits for it any more.
      unawaited(
        sending
            .then<void>((_) {}, onError: (Object _) => _forget(request.id))
            .catchError((Object _) {}),
      );
      throw const SuggestionException(SuggestionProblems.offline, sent: true);
    }
  }

  Future<void> _forget(String id) async {
    for (final queued in await client.database.getToDeviceEventQueue()) {
      if (queued.txnId == id) {
        await client.database.deleteFromToDeviceQueue(queued.id);
      }
    }
  }

  static Future<void> _catchUp(
    Future<void> Function() catchUp,
    Completer<SuggestionResult> answer,
    _Attempt attempt,
  ) async {
    while (!answer.isCompleted && !attempt.finished) {
      try {
        await catchUp();
      } catch (_) {
        // Offline for a moment; the wait has its own end.
      }
      await Future.any<void>([
        answer.future,
        Future<void>.delayed(const Duration(milliseconds: 700)),
      ]);
    }
  }
}

class _Attempt {
  _Attempt(Client client, {required this.surface})
    : account = client.userID,
      device = client.deviceID,
      lockGeneration = PersonalPrivacy.surfaceLockGeneration;

  final bool surface;
  final String? account;
  final String? device;
  final int lockGeneration;
  final _cancelled = Completer<void>();
  bool sent = false;
  bool finished = false;

  void cancel() {
    if (!_cancelled.isCompleted) _cancelled.complete();
  }

  bool dropped(Client client) =>
      _cancelled.isCompleted ||
      client.userID != account ||
      client.deviceID != device ||
      (surface &&
          (!PersonalPrivacy.surfaceUnlocked ||
              PersonalPrivacy.surfaceLockGeneration != lockGeneration));

  /// [work], or the end of the wait when the request is cancelled.
  Future<T> race<T>(Future<T> work) => Future.any([
    work,
    _cancelled.future.then<T>(
      (_) =>
          throw SuggestionException(SuggestionProblems.cancelled, sent: sent),
    ),
  ]);
}
