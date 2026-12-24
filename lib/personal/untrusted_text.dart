// SPDX-License-Identifier: AGPL-3.0-or-later

/// Control characters, zero-width marks and bidirectional overrides: they
/// let a sender hide or reverse part of a name, number or address.
final _hidden = RegExp(
  '[\\u0000-\\u0008\\u000B\\u000C\\u000E-\\u001F\\u007F-\\u009F'
  '\\u200B\\u200E\\u200F\\u202A-\\u202E\\u2060\\u2066-\\u2069\\uFEFF]',
);
final _space = RegExp(r'\s+');

/// [value] as one plain line for a card (a contact, an event, an invite):
/// without hidden characters, white space collapsed, at most [max]
/// characters. Null when nothing is left.
String? plainLine(Object? value, {int max = 200}) {
  if (value is! String) return null;
  final bounded = value.length > max * 4 ? value.substring(0, max * 4) : value;
  final text = bounded.replaceAll(_hidden, '').replaceAll(_space, ' ').trim();
  if (text.isEmpty) return null;
  return text.runes.length <= max
      ? text
      : '${String.fromCharCodes(text.runes.take(max)).trimRight()}…';
}

/// Like [plainLine] with the line breaks kept (at most one empty line).
String? plainParagraphs(String value, {int max = 4000}) {
  final bounded = value.length > max * 4 ? value.substring(0, max * 4) : value;
  final text = bounded
      .replaceAll(RegExp(r'\r\n?'), '\n')
      .replaceAll(_hidden, '')
      .replaceAll(RegExp(r'[^\S\n]+'), ' ')
      .replaceAll(RegExp(r' ?\n ?'), '\n')
      .replaceAll(RegExp(r'\n{3,}'), '\n\n')
      .trim();
  if (text.isEmpty) return null;
  return text.runes.length <= max
      ? text
      : '${String.fromCharCodes(text.runes.take(max)).trimRight()}…';
}
