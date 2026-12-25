// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';

import 'package:chatloom/personal/native_app/native_chat.dart';
import 'package:chatloom/ui/notion/notion.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';

/// How starting a call in WhatsApp went (`NativeCallPlugin.kt`).
enum NativeCallResult {
  started,
  notInContacts,
  contactsDenied,

  /// Denied for good: only Android's app settings can allow it.
  contactsBlocked,
  appMissing,
  unavailable,
}

/// Calls in WhatsApp's own app. Only Android has a way in: the call entry
/// WhatsApp adds to a person saved in the phone's contacts.
abstract final class NativeCalls {
  static const channel = MethodChannel('pl.personal.chat/native_call');

  static Future<bool> _flag(String method) async {
    try {
      return await channel.invokeMethod<bool>(method) == true;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  static Future<bool> canReadContacts() => _flag('canReadContacts');
  static Future<bool> openSettings() => _flag('openSettings');

  static Future<NativeCallResult> start(
    NativeChat chat, {
    required bool video,
  }) async {
    try {
      final result = await channel.invokeMethod<String>('call', {
        'number': chat.id,
        'video': video,
      });
      return switch (result) {
        'started' => NativeCallResult.started,
        'not_in_contacts' => NativeCallResult.notInContacts,
        'contacts_denied' => NativeCallResult.contactsDenied,
        'contacts_blocked' => NativeCallResult.contactsBlocked,
        'app_missing' => NativeCallResult.appMissing,
        _ => NativeCallResult.unavailable,
      };
    } on PlatformException {
      return NativeCallResult.unavailable;
    } on MissingPluginException {
      return NativeCallResult.unavailable;
    }
  }
}

/// "Open in WhatsApp / Messenger / Instagram" of the ⋯ menu.
Future<void> openNativeChat(BuildContext context, NativeChat chat) async {
  final messenger = ScaffoldMessenger.of(context);
  if (await chat.open()) return;
  messenger.showSnackBar(
    SnackBar(content: Text('Couldn’t open ${chat.appName}.')),
  );
}

/// Voice and video call buttons of a chat header. Nothing where a call
/// cannot start: other networks, groups, unknown numbers, the Mac.
class NativeCallButtons extends StatefulWidget {
  /// The open chat, or the sources of a merged person.
  final Iterable<Room> rooms;
  final String name;
  const NativeCallButtons({super.key, required this.rooms, required this.name});

  @override
  State<NativeCallButtons> createState() => _NativeCallButtonsState();
}

class _NativeCallButtonsState extends State<NativeCallButtons> {
  /// One call at a time: a second tap must never start another.
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void didUpdateWidget(NativeCallButtons oldWidget) {
    super.didUpdateWidget(oldWidget);
    final before = {for (final room in oldWidget.rooms) room.id};
    if (widget.rooms.any((room) => !before.contains(room.id))) {
      unawaited(_load());
    }
  }

  /// Also what "Open in …" of the ⋯ menu next to the buttons needs.
  Future<void> _load() async {
    if (await NativeChat.load(widget.rooms) && mounted) setState(() {});
  }

  List<NativeChat> get _chats => [
    for (final chat in NativeChat.all(widget.rooms))
      if (chat.network == 'whatsapp') chat,
  ];

  Future<void> _tap(BuildContext anchor, {required bool video}) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await _call(anchor, video: video);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _call(BuildContext anchor, {required bool video}) async {
    final chats = _chats;
    if (chats.isEmpty) return;
    final name = widget.name;
    final chat = chats.length == 1
        ? chats.single
        : await showNotionMenu<NativeChat>(
            anchor,
            alignEnd: true,
            semanticLabel: 'Choose a number',
            entries: [
              for (final chat in chats)
                NotionMenuEntry(
                  value: chat,
                  label: chat.label,
                  icon: video ? Icons.videocam_outlined : Icons.call_outlined,
                ),
            ],
          );
    if (chat == null) return;
    final canRead = await NativeCalls.canReadContacts();
    if (!mounted) return;
    final confirmed = await showNotionConfirmDialog(
      context: context,
      title: video ? 'Video call $name?' : 'Call $name?',
      message: canRead
          ? 'The call starts in WhatsApp right away.'
          : 'The call starts in WhatsApp right away. Android first asks for '
                'access to contacts. ChatLoom uses it only on this phone, to '
                'find this person’s WhatsApp call.',
      confirmLabel: video ? 'Video call' : 'Call',
    );
    if (!confirmed || !mounted) return;
    final result = await NativeCalls.start(chat, video: video);
    if (!mounted) return;
    switch (result) {
      case NativeCallResult.started:
        return;
      case NativeCallResult.notInContacts:
        await _offerChat(
          chat,
          title: 'Not in your contacts',
          message:
              'WhatsApp only lets other apps call people saved in this '
              'phone’s contacts. You can call $name from the chat in WhatsApp.',
        );
      case NativeCallResult.unavailable:
        await _offerChat(
          chat,
          title: 'The call didn’t start',
          message: 'You can call $name from the chat in WhatsApp.',
        );
      case NativeCallResult.contactsBlocked:
        final open = await showNotionConfirmDialog(
          context: context,
          title: 'Allow access to contacts',
          message:
              'ChatLoom needs it to start WhatsApp calls. In Android settings, '
              'open Permissions, then Contacts.',
          confirmLabel: 'Open settings',
        );
        if (open) await NativeCalls.openSettings();
      case NativeCallResult.contactsDenied:
        _say('Calls need access to contacts.');
      case NativeCallResult.appMissing:
        _say('WhatsApp isn’t installed on this phone.');
    }
  }

  Future<void> _offerChat(
    NativeChat chat, {
    required String title,
    required String message,
  }) async {
    final open = await showNotionConfirmDialog(
      context: context,
      title: title,
      message: message,
      confirmLabel: 'Open in WhatsApp',
    );
    if (open && mounted) await openNativeChat(context, chat);
  }

  void _say(String text) =>
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));

  @override
  Widget build(BuildContext context) {
    if (_chats.isEmpty) return const SizedBox.shrink();
    Widget button(IconData icon, String label, {required bool video}) =>
        Builder(
          builder: (anchor) => NotionIconButton(
            icon: icon,
            label: label,
            onPressed: _busy ? null : () => _tap(anchor, video: video),
          ),
        );
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        button(Icons.call_outlined, 'Voice call in WhatsApp', video: false),
        button(Icons.videocam_outlined, 'Video call in WhatsApp', video: true),
      ],
    );
  }
}
