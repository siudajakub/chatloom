// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';
import 'dart:convert';

import 'package:chatloom/personal/contact_card.dart';
import 'package:chatloom/personal/copy_notice.dart';
import 'package:chatloom/personal/media/cancellable_download.dart';
import 'package:chatloom/personal/media/open_file.dart';
import 'package:chatloom/personal/ui/message_contact_sheet.dart';
import 'package:chatloom/ui/notion/notion.dart';
import 'package:chatloom/utils/matrix_sdk_extensions/event_extension.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';

/// Contacts read from vCard files this session, so scrolling back does not
/// download them again. In memory only, per signed-in client.
final _read = Expando<Map<String, List<ContactCard>>>('contact cards');
const _maxRead = 100;
const _maxReadLength = 4 * 1024 * 1024;

int _length(List<ContactCard> cards) =>
    cards.fold(0, (sum, card) => sum + (card.source?.length ?? 0));

/// A short-lived copy of [card] for the contacts app: always `contact.vcf`
/// with that person's part only, never the received file or its name.
Future<OpenedFileCopy> createContactCopy(
  ContactCard card,
  OpenedFileCopies copies,
) => copies.create(utf8.encode(card.source!), 'contact.vcf');

Future<void> _addToContacts(
  BuildContext context,
  Event event,
  ContactCard card,
) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (!await event.guardMediaExport(context)) return;
  OpenedFileCopy? copy;
  var opened = false;
  try {
    copy = await createContactCopy(card, await OpenedFileCopies.shared());
    opened = await openWithSystemApp(copy.file, 'text/vcard');
  } catch (error) {
    Logs().w('contact_open_failed', error.runtimeType.toString());
  }
  if (opened) return;
  await copy?.delete();
  messenger?.showSnackBar(
    const SnackBar(
      content: Text('No app on this device could open this contact.'),
    ),
  );
}

/// A vCard file as a contact card. [fallback] (the ordinary file bubble)
/// shows while it loads and whenever it cannot be read as contacts.
class ContactFileMessage extends StatefulWidget {
  const ContactFileMessage({
    super.key,
    required this.event,
    required this.textColor,
    required this.fallback,
    this.load,
  });

  final Event event;
  final Color textColor;
  final Widget fallback;

  /// Test seam; by default the ordinary attachment download, stopped once
  /// more than [ContactCard.maxBytes] arrive.
  final Future<Uint8List> Function(Event event)? load;

  @override
  State<ContactFileMessage> createState() => _ContactFileMessageState();
}

class _ContactFileMessageState extends State<ContactFileMessage> {
  MediaDownloadToken? _token;
  List<ContactCard> _cards = const [];

  String get _key => '${widget.event.eventId} ${widget.event.attachmentMxcUrl}';

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void didUpdateWidget(ContactFileMessage oldWidget) {
    super.didUpdateWidget(oldWidget);
    final old = oldWidget.event;
    if (old.eventId != widget.event.eventId ||
        old.status != widget.event.status ||
        old.attachmentMxcUrl != widget.event.attachmentMxcUrl) {
      _token?.cancel();
      _cards = const [];
      unawaited(_load());
    }
  }

  @override
  void dispose() {
    _token?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    final event = widget.event;
    if (!event.status.isSent) return;
    final client = event.room.client;
    final key = _key;
    final known = _read[client]?[key];
    if (known != null) {
      _cards = known;
      return;
    }
    final token = _token = MediaDownloadToken();
    final List<ContactCard> cards;
    try {
      final bytes =
          await (widget.load?.call(event) ??
              downloadAttachmentCancellable(
                event,
                token: token,
                // The declared size is the sender's word.
                onDownloadProgress: (bytes) {
                  if (bytes > ContactCard.maxBytes * 2) token.cancel();
                },
              ).then((file) => file.bytes));
      cards = ContactCard.parse(bytes);
    } catch (_) {
      // Stays an ordinary file; its tap reports a failed download.
      return;
    }
    final read = _read[client] ??= {};
    var kept = read.values.fold(_length(cards), (sum, c) => sum + _length(c));
    while (read.isNotEmpty &&
        (read.length >= _maxRead || kept > _maxReadLength)) {
      kept -= _length(read.remove(read.keys.first)!);
    }
    read[key] = cards;
    if (!mounted || token.cancelled || key != _key) return;
    setState(() => _cards = cards);
  }

  @override
  Widget build(BuildContext context) => _cards.isEmpty
      ? widget.fallback
      : ContactCardView(
          cards: _cards,
          room: widget.event.room,
          textColor: widget.textColor,
          fileName: ContactCard.unexpectedFileName(widget.event.content),
          onAdd: systemFileOpenSupported
              ? (card) => _addToContacts(context, widget.event, card)
              : null,
        );
}

/// Shared contacts inside a bubble: name, numbers with copy, "Message on …".
class ContactCardView extends StatelessWidget {
  const ContactCardView({
    super.key,
    required this.cards,
    required this.room,
    required this.textColor,
    this.fileName,
    this.onAdd,
  });

  final List<ContactCard> cards;

  /// The chat the contacts were shared in.
  final Room room;

  /// The bubble's own text colour.
  final Color textColor;

  /// The file's own name, when it does not look like a contact file.
  final String? fileName;

  /// Hands one contact to the system's contacts app.
  final ValueChanged<ContactCard>? onAdd;

  static const _inBubble = 3;

  void _showAll(BuildContext context) => showNotionSheet<void>(
    context: context,
    title: '${cards.length} contacts',
    builder: (context) => ConstrainedBox(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(context).height * .6,
      ),
      child: ListView.builder(
        shrinkWrap: true,
        itemCount: cards.length,
        itemBuilder: (context, index) => Padding(
          padding: const EdgeInsets.only(bottom: NotionSpace.md),
          child: _Contact(
            card: cards[index],
            room: room,
            textColor: context.notion.colors.text,
            onAdd: onAdd,
          ),
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) => ConstrainedBox(
    constraints: const BoxConstraints(maxWidth: NotionBubble.mediaMaxWidth),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: NotionSpace.xs,
      children: [
        for (final card in cards.take(_inBubble))
          _Contact(card: card, room: room, textColor: textColor, onAdd: onAdd),
        if (cards.length > _inBubble)
          NotionButton.ghost(
            key: const ValueKey('contacts-all'),
            label: 'Show all ${cards.length} contacts',
            icon: Icons.people_outline,
            foreground: textColor,
            onPressed: () => _showAll(context),
          ),
        if (fileName case final name?)
          Text(
            'File: $name',
            key: const ValueKey('contact-file-name'),
            style: NotionType.caption.copyWith(
              color: textColor.withValues(alpha: .72),
            ),
          ),
      ],
    ),
  );
}

class _Contact extends StatelessWidget {
  const _Contact({
    required this.card,
    required this.room,
    required this.textColor,
    this.onAdd,
  });

  final ContactCard card;
  final Room room;
  final Color textColor;
  final ValueChanged<ContactCard>? onAdd;

  Future<void> _copy(BuildContext context, String value, String done) async {
    await Clipboard.setData(ClipboardData(text: value));
    if (context.mounted) await showCopiedNotice(context, done);
  }

  Widget _line(
    BuildContext context, {
    required String value,
    required String? label,
    required String copyLabel,
    required String copied,
  }) => Row(
    children: [
      Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(value, style: NotionType.body.copyWith(color: textColor)),
            if (label != null)
              Text(
                label,
                style: NotionType.caption.copyWith(
                  color: textColor.withValues(alpha: .72),
                ),
              ),
          ],
        ),
      ),
      IconButton(
        tooltip: copyLabel,
        color: textColor,
        constraints: const BoxConstraints(
          minWidth: NotionSize.touchTarget,
          minHeight: NotionSize.touchTarget,
        ),
        icon: const Icon(Icons.copy_outlined, size: NotionSize.icon),
        onPressed: () => _copy(context, value, copied),
      ),
    ],
  );

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Row(
        children: [
          NotionInitialAvatar(name: card.name),
          const SizedBox(width: NotionSpace.sm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  card.name,
                  style: NotionType.bodyStrong.copyWith(color: textColor),
                ),
                if (card.organization case final organization?)
                  Text(
                    organization,
                    style: NotionType.caption.copyWith(
                      color: textColor.withValues(alpha: .72),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
      for (final phone in card.phones)
        _line(
          context,
          value: phone.number,
          label: phone.label,
          copyLabel: 'Copy number',
          copied: 'Phone number copied',
        ),
      for (final email in card.emails)
        _line(
          context,
          value: email,
          label: null,
          copyLabel: 'Copy email address',
          copied: 'Email address copied',
        ),
      if (canMessageContact(card))
        NotionButton.ghost(
          key: const ValueKey('contact-message'),
          label: 'Message on …',
          icon: Icons.chat_bubble_outline,
          foreground: textColor,
          onPressed: () => showMessageContact(context, room: room, card: card),
        ),
      if (onAdd case final onAdd? when card.source != null)
        NotionButton.ghost(
          key: const ValueKey('contact-add'),
          label: 'Add to contacts',
          icon: Icons.person_add_alt_outlined,
          foreground: textColor,
          onPressed: () => onAdd(card),
        ),
    ],
  );
}
