// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'untrusted_text.dart';

/// A phone number of a shared contact, as the sender wrote it.
@immutable
class ContactPhone {
  const ContactPhone(
    this.number, {
    this.label,
    this.whatsAppId,
    this.countryUnknown = false,
  });

  /// Digits and the usual separators only.
  final String number;

  /// "Mobile", "Work"… when the card says so.
  final String? label;

  /// The international digits next to the number (`waid`). The sender wrote
  /// them too, so they may belong to someone else than [number].
  final String? whatsAppId;

  /// The network did not say whether [number] has its country code: it is
  /// shown as written and never looked up.
  final bool countryUnknown;

  /// `+48600100200`, or null for a number without its country code: looking
  /// a local number up would find a stranger or nobody. The number the card
  /// shows wins; `waid` only completes one without a country code, and
  /// whoever looks this up shows it first.
  String? get international {
    if (countryUnknown) return null;
    final compact = number
        .split(RegExp(r'[^\d+\s().\-/]'))
        .first
        // "+44 (0)20 …": the zero is only dialled inside the country.
        .replaceFirst(RegExp(r'(?<=\d\s*)\(0\)'), '')
        .replaceAll(RegExp(r'[^\d+]'), '');
    final value = compact.startsWith('00')
        ? '+${compact.substring(2)}'
        : compact;
    if (_international.hasMatch(value)) return value;
    final id = whatsAppId;
    return id == null ? null : '+$id';
  }
}

final _international = RegExp(r'^\+[1-9]\d{6,14}$');
final _notPhone = RegExp(r'[^\d+()\-./ #*,;xX]');
final _email = RegExp(r'^[^@\s<>"]{1,64}@[^@\s<>"/]{1,190}$');

/// One person of a vCard file or of a bridge's contact message. Everything
/// in it was written by whoever sent it: text is cleaned and bounded here,
/// links, photos and notes are left out, and nothing is looked up.
@immutable
class ContactCard {
  const ContactCard({
    required this.name,
    this.organization,
    this.phones = const [],
    this.emails = const [],
    this.telegramUserId,
    this.source,
  });

  final String name;
  final String? organization;
  final List<ContactPhone> phones;
  final List<String> emails;

  /// The Telegram account of a contact shared in Telegram.
  final String? telegramUserId;

  /// This person's own part of the vCard file, `BEGIN:VCARD` to
  /// `END:VCARD`: what "Add to contacts" hands over, instead of the file.
  final String? source;

  /// Bigger files stay ordinary files. A card with a photo is well below.
  static const maxBytes = 256 * 1024;
  static const maxContacts = 50;
  static const maxPhones = 10;
  static const maxEmails = 5;
  static const _maxLine = 2000;

  static const telegramKey = 'fi.mau.telegram.contact';

  /// The people of a vCard file (2.1, 3.0 or 4.0). Empty when it is too
  /// big or holds nobody with a name, number or address.
  static List<ContactCard> parse(Uint8List bytes) {
    if (bytes.length > maxBytes) return const [];
    return parseText(utf8.decode(bytes, allowMalformed: true));
  }

  static List<ContactCard> parseText(String text) {
    if (text.length > maxBytes) return const [];
    final cards = <ContactCard>[];
    final lines = const LineSplitter().convert(text);
    _Builder? open;
    var body = 0;
    void close(int end) {
      final card = open?.build(
        [
          'BEGIN:VCARD',
          ...lines.sublist(body, end),
          'END:VCARD',
          '',
        ].join('\r\n'),
      );
      if (card != null) cards.add(card);
      open = null;
    }

    for (final line in _unfold(lines)) {
      final property = _Property.parse(line.text);
      if (property == null) continue;
      final marker = property.value.trim().toUpperCase();
      if (property.name == 'BEGIN' && marker == 'VCARD') {
        close(line.start);
        if (cards.length >= maxContacts) return cards;
        open = _Builder();
        body = line.end;
      } else if (property.name == 'END' && marker == 'VCARD') {
        close(line.start);
      } else {
        open?.add(property);
      }
    }
    close(lines.length);
    return cards;
  }

  /// The contact of a Telegram message, or null.
  static ContactCard? fromTelegram(Map<String, Object?> content) {
    final raw = content[telegramKey];
    if (raw is! Map) return null;
    final id = raw['user_id'];
    final phone = raw['phone_number'];
    final vcard = raw['vcard'];
    final card = vcard is String && vcard.isNotEmpty
        ? parseText(vcard).firstOrNull
        : null;
    final account = id is int && id > 0;
    final phones = <ContactPhone>[];
    final written = phone is String && phone.length <= 40
        ? plainLine(phone.replaceAll(_notPhone, ' '), max: 40)
        : null;
    if (written != null && written.contains(RegExp(r'\d'))) {
      // Telegram drops the plus from an account's own number. A number
      // typed into a card by hand may as well be a local one.
      phones.add(
        written.startsWith('+') || account
            ? ContactPhone('+${written.replaceAll(RegExp(r'\D'), '')}')
            : ContactPhone(written, countryUnknown: true),
      );
    }
    for (final other in card?.phones ?? const <ContactPhone>[]) {
      final known = phones.indexWhere(
        (item) =>
            item.number.replaceAll(RegExp(r'\D'), '') ==
            other.number.replaceAll(RegExp(r'\D'), ''),
      );
      if (known < 0) {
        if (phones.length < maxPhones) phones.add(other);
      } else if (phones[known].countryUnknown && other.number.startsWith('+')) {
        phones[known] = other;
      }
    }
    final name =
        plainLine(
          [
            raw['first_name'],
            raw['last_name'],
          ].whereType<String>().map((part) => part.trim()).join(' '),
        ) ??
        card?.name ??
        phones.firstOrNull?.number;
    if (name == null) return null;
    return ContactCard(
      name: name,
      organization: card?.organization,
      phones: phones,
      emails: card?.emails ?? const [],
      telegramUserId: account ? '$id' : null,
    );
  }

  /// Whether [content] is a vCard attachment small enough to read.
  static bool isFile(Map<String, Object?> content) {
    final info = content['info'];
    final size = info is Map ? info['size'] : null;
    if (size is! int || size <= 0 || size > maxBytes) return false;
    final type = info is Map ? info['mimetype'] : null;
    final mime = type is String
        ? type.split(';').first.trim().toLowerCase()
        : '';
    if (const {'text/vcard', 'text/x-vcard', 'text/directory'}.contains(mime)) {
      return true;
    }
    final name = content['filename'] ?? content['body'];
    return (mime.isEmpty || mime == 'application/octet-stream') &&
        name is String &&
        name.toLowerCase().endsWith('.vcf');
  }

  /// The name of a vCard attachment whose name does not say it is one
  /// (`invoice.html`): the card shows it, so nothing hides behind a contact.
  static String? unexpectedFileName(Map<String, Object?> content) {
    final name = plainLine(content['filename'] ?? content['body'], max: 1000);
    return name == null ||
            RegExp(r'\.(vcf|vcard)$').hasMatch(name.toLowerCase())
        ? null
        : name;
  }

  @override
  String toString() => 'ContactCard(redacted)';
}

class _Builder {
  String? _formatted;
  String? _structured;
  String? _organization;
  final _phones = <ContactPhone>[];
  final _emails = <String>[];

  void add(_Property property) {
    switch (property.name) {
      case 'FN':
        _formatted ??= plainLine(_unescape(property.value));
      case 'N':
        final parts = _split(property.value);
        String part(int index) => index < parts.length ? parts[index] : '';
        _structured ??= plainLine('${part(1)} ${part(2)} ${part(0)}');
      case 'ORG':
        _organization ??= plainLine(
          _split(
            property.value,
          ).where((part) => part.trim().isNotEmpty).join(', '),
        );
      case 'TEL':
        if (_phones.length >= ContactCard.maxPhones) return;
        final phone = _phone(property);
        if (phone != null &&
            !_phones.any((known) => known.number == phone.number)) {
          _phones.add(phone);
        }
      case 'EMAIL':
        if (_emails.length >= ContactCard.maxEmails) return;
        final email = plainLine(_unescape(property.value), max: 254);
        if (email != null && _email.hasMatch(email)) _emails.add(email);
    }
  }

  static ContactPhone? _phone(_Property property) {
    var value = _unescape(property.value).trim();
    if (value.toLowerCase().startsWith('tel:')) value = value.substring(4);
    final number = plainLine(value.replaceAll(_notPhone, ' '), max: 40);
    if (number == null || !number.contains(RegExp(r'\d'))) return null;
    final id = property.parameter('WAID');
    final types = property.types;
    return ContactPhone(
      number,
      whatsAppId: id != null && RegExp(r'^[1-9]\d{6,14}$').hasMatch(id)
          ? id
          : null,
      label: types.contains('FAX')
          ? 'Fax'
          : types.contains('CELL')
          ? 'Mobile'
          : types.contains('WORK')
          ? 'Work'
          : types.contains('HOME')
          ? 'Home'
          : null,
    );
  }

  ContactCard? build(String source) {
    final name =
        _formatted ??
        _structured ??
        _organization ??
        _phones.firstOrNull?.number ??
        _emails.firstOrNull;
    if (name == null) return null;
    return ContactCard(
      name: name,
      organization: _organization == name ? null : _organization,
      phones: List.unmodifiable(_phones),
      emails: List.unmodifiable(_emails),
      source: source,
    );
  }
}

/// `item1.TEL;type=CELL;waid=48600100200:+48 600 100 200`
class _Property {
  const _Property(this.name, this.parameters, this.value);

  final String name;
  final List<(String, String)> parameters;
  final String value;

  String? parameter(String name) =>
      parameters.where((item) => item.$1 == name).firstOrNull?.$2;

  /// `TYPE=cell,voice` and the bare `;CELL` of vCard 2.1.
  Set<String> get types => {
    for (final (name, value) in parameters)
      if (name == 'TYPE')
        ...value.toUpperCase().split(',')
      else if (value.isEmpty)
        name,
  };

  static _Property? parse(String line) {
    var quoted = false;
    var colon = -1;
    final cuts = <int>[];
    for (var i = 0; i < line.length; i++) {
      final char = line[i];
      if (char == '"') {
        quoted = !quoted;
      } else if (!quoted && char == ';') {
        cuts.add(i);
      } else if (!quoted && char == ':') {
        colon = i;
        break;
      }
    }
    if (colon <= 0) return null;
    final parts = <String>[];
    var start = 0;
    for (final cut in [...cuts, colon]) {
      parts.add(line.substring(start, cut));
      start = cut + 1;
    }
    final parameters = <(String, String)>[
      for (final part in parts.skip(1).take(20))
        if (part.indexOf('=') case final equals when equals > 0)
          (
            part.substring(0, equals).trim().toUpperCase(),
            part.substring(equals + 1).replaceAll('"', '').trim(),
          )
        else
          (part.trim().toUpperCase(), ''),
    ];
    var value = line.substring(colon + 1);
    if (_isQuotedPrintable(line.substring(0, colon))) {
      value = _quotedPrintable(value);
    }
    return _Property(
      parts.first.split('.').last.trim().toUpperCase(),
      parameters,
      value,
    );
  }
}

bool _isQuotedPrintable(String head) =>
    head.toUpperCase().contains('QUOTED-PRINTABLE');

/// Logical lines: folded lines (a leading space) and quoted-printable soft
/// breaks (a trailing `=`) joined, each bounded (a photo is cut, not kept),
/// with the lines of the file each one covers (`start` up to `end`).
Iterable<({String text, int start, int end})> _unfold(
  List<String> lines,
) sync* {
  StringBuffer? line;
  var start = 0;
  var quoted = false;
  var soft = false;
  void append(String part) {
    final room = ContactCard._maxLine - line!.length;
    if (room > 0) {
      line!.write(part.length > room ? part.substring(0, room) : part);
    }
  }

  for (final (index, raw) in lines.indexed) {
    final folded = raw.startsWith(' ') || raw.startsWith('\t');
    var part = raw;
    if (line == null || !(soft || folded)) {
      if (line != null) {
        yield (text: line.toString(), start: start, end: index);
      }
      line = StringBuffer();
      start = index;
      final colon = raw.indexOf(':');
      quoted = colon > 0 && _isQuotedPrintable(raw.substring(0, colon));
    } else if (!soft) {
      part = raw.substring(1);
    }
    soft = quoted && part.endsWith('=');
    append(soft ? part.substring(0, part.length - 1) : part);
  }
  if (line != null) {
    yield (text: line.toString(), start: start, end: lines.length);
  }
}

String _quotedPrintable(String value) {
  final bytes = <int>[];
  for (var i = 0; i < value.length; i++) {
    if (value[i] == '=' && i + 2 < value.length) {
      final byte = int.tryParse(value.substring(i + 1, i + 3), radix: 16);
      if (byte != null) {
        bytes.add(byte);
        i += 2;
        continue;
      }
    }
    bytes.addAll(utf8.encode(value[i]));
  }
  return utf8.decode(bytes, allowMalformed: true);
}

String _unescape(String value) => value.replaceAllMapped(
  RegExp(r'\\(.)'),
  (match) => switch (match[1]!) {
    'n' || 'N' => '\n',
    final other => other,
  },
);

/// The `;` separated parts of a structured value, unescaped.
List<String> _split(String value) => [
  for (final part in value.split(RegExp(r'(?<!\\);')).take(10)) _unescape(part),
];
