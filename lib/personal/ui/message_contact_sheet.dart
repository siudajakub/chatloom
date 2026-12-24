// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';

import 'package:chatloom/personal/bridge_contact_search.dart';
import 'package:chatloom/personal/bridge_start_chat.dart';
import 'package:chatloom/personal/contact_card.dart';
import 'package:chatloom/personal/person_location.dart';
import 'package:chatloom/personal/untrusted_text.dart';
import 'package:chatloom/ui/notion/notion.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';

/// Whether a chat with [card] could be started from what it holds: a number
/// with its country code, or the Telegram account itself.
bool canMessageContact(ContactCard card) =>
    card.telegramUserId != null ||
    card.phones.any((phone) => phone.international != null);

/// "Message on …" of a contact card: the networks that can look the contact
/// up and start a chat. Opening it asks each bridge only what it supports;
/// the contact goes to one network, when its row is tapped. [room] is the
/// chat the card came from: its own account of that network is preferred.
Future<void> showMessageContact(
  BuildContext context, {
  required Room room,
  required ContactCard card,
  BridgeDirectory? directory,
}) async {
  final router = GoRouter.maybeOf(context);
  final opened = await showNotionSheet<Room>(
    context: context,
    title: 'Message ${card.name} on',
    builder: (context) => _MessageContact(
      room: room,
      card: card,
      directory: directory ?? BridgeDirectory.of(room.client),
    ),
  );
  if (opened != null) router?.go(conversationLocation(opened));
}

/// The own login (`UserLogin` id) whose chat [room] is, as the bridge of
/// [botId] states it (bridgev2 `fi.mau.receiver`). Null for a chat its
/// logins share, like most groups.
String? roomLoginOf(Room room, String botId) {
  for (final type in const ['m.bridge', 'uk.half-shot.bridge']) {
    for (final state in room.states[type]?.values ?? <StrippedStateEvent>[]) {
      final channel = state.content['channel'];
      if (state.content['bridgebot'] != botId || channel is! Map) continue;
      final receiver = channel['fi.mau.receiver'];
      if (receiver is String && receiver.isNotEmpty) return receiver;
    }
  }
  return null;
}

class _MessageContact extends StatefulWidget {
  final Room room;
  final ContactCard card;
  final BridgeDirectory directory;
  const _MessageContact({
    required this.room,
    required this.card,
    required this.directory,
  });

  @override
  State<_MessageContact> createState() => _MessageContactState();
}

typedef _Target = ({BridgeEndpoint bridge, SearchIdentifier identifier});

class _MessageContactState extends State<_MessageContact> {
  late final List<BridgeEndpoint> _bridges = discoverBridges(_client.rooms);
  Client get _client => widget.room.client;
  bool _checking = true;

  /// The row being looked up or started; the others wait.
  String? _busy;
  final _notes = <String, String>{};

  @override
  void initState() {
    super.initState();
    unawaited(_probe());
  }

  Future<void> _probe() async {
    await widget.directory.probe(_bridges);
    if (mounted) setState(() => _checking = false);
  }

  static String _key(_Target target) =>
      '${target.bridge.botId} ${target.identifier.value}';

  List<BridgeLogin> _logins(BridgeEndpoint bridge) =>
      widget.directory.stateOf(bridge).whoami?.usableLogins ?? const [];

  /// The login that looks the contact up: the one of the chat the card came
  /// from, else the bridge's default.
  BridgeLogin? _loginFor(BridgeEndpoint bridge) {
    final logins = _logins(bridge);
    final own = roomLoginOf(widget.room, bridge.botId);
    return logins.where((login) => login.id == own).firstOrNull ??
        logins.firstOrNull;
  }

  /// The account a chat starts from, when the network has several.
  String? _accountOf(BridgeEndpoint bridge, BridgeLogin? login) {
    final logins = [
      for (final other in _bridges)
        if (other.network == bridge.network) ..._logins(other),
    ];
    return logins.length < 2 || login == null
        ? null
        : plainLine(login.name, max: 60) ?? login.id;
  }

  List<_Target> get _targets {
    final card = widget.card;
    final result = <_Target>[];
    for (final bridge in _bridges) {
      final state = widget.directory.stateOf(bridge);
      if (state.status != BridgeRemoteStatus.ready ||
          !state.capabilities.createDm) {
        continue;
      }
      final telegram = card.telegramUserId;
      final identifiers = bridge.network == 'telegram' && telegram != null
          // The account itself: a number may be hidden from this account.
          ? [
              SearchIdentifier(
                SearchIdentifierKind.username,
                telegram,
                card.name,
              ),
            ]
          : [
              for (final phone in card.phones)
                if (phone.international case final number?)
                  SearchIdentifier(
                    SearchIdentifierKind.phone,
                    number,
                    // Exactly what is looked up: the card may show another
                    // number than the one the sender put behind it.
                    number,
                  ),
            ];
      for (final identifier in identifiers) {
        if (!canLookUp(state.capabilities, identifier)) continue;
        final target = (bridge: bridge, identifier: identifier);
        if (!result.any((known) => _key(known) == _key(target))) {
          result.add(target);
        }
      }
    }
    return result;
  }

  Room? _open(String? roomId) {
    final room = roomId == null ? null : _client.getRoomById(roomId);
    return room != null &&
            {Membership.join, Membership.invite}.contains(room.membership)
        ? room
        : null;
  }

  Future<void> _message(_Target target) async {
    if (_busy != null) return;
    final key = _key(target);
    final (:bridge, :identifier) = target;
    setState(() {
      _busy = key;
      _notes.remove(key);
    });
    try {
      final login = _loginFor(bridge);
      await widget.directory.lookUp(bridge, identifier, loginId: login?.id);
      if (!mounted) return;
      final state = widget.directory.stateOf(bridge);
      final answer = BridgeDirectory.lookupKey(identifier, login?.id);
      final found = state.lookups[answer];
      if (found == null) {
        _notes[key] =
            state.lookupErrors[answer] ?? 'Not found on ${bridge.label}.';
        return;
      }
      var room = _open(found.contact.dmRoomId);
      if (room == null) {
        final name = found.contact.name.trim();
        final confirmed = await confirmBridgedChat(
          context,
          name: name.isEmpty ? widget.card.name : name,
          network: bridge.label,
          number: identifier.kind == SearchIdentifierKind.phone
              ? identifier.value
              : null,
          account: _accountOf(bridge, login),
        );
        if (!confirmed || !mounted) return;
        room = await startBridgedChat(
          directory: widget.directory,
          bridge: bridge,
          identifier: found.contact.ghostId ?? found.contact.id,
          loginId: found.loginId,
          client: _client,
        );
      }
      if (mounted) Navigator.of(context).pop(room);
    } catch (error) {
      if (mounted) _notes[key] = bridgedChatError(error, bridge.label);
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final typography = context.notion.typography;
    final targets = _checking ? const <_Target>[] : _targets;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          _checking
              ? 'Checking your networks…'
              : targets.isEmpty
              ? 'None of your connected networks can start a chat with this '
                    'contact right now.'
              : 'The contact is looked up only on the network you choose.',
          style: typography.calloutMuted,
        ),
        for (final target in targets)
          NotionListRow(
            key: ValueKey('message-on ${_key(target)}'),
            title: target.bridge.label,
            subtitle: [
              target.identifier.kind == SearchIdentifierKind.phone
                  ? target.identifier.value
                  : 'The account in this card',
              ?_notes[_key(target)],
            ].join(' · '),
            trailing: _busy == _key(target)
                ? const NotionDelayedSpinner(size: NotionSize.icon)
                : null,
            onTap: _busy == null ? () => _message(target) : null,
          ),
      ],
    );
  }
}
