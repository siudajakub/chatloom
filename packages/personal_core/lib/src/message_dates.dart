// SPDX-License-Identifier: AGPL-3.0-or-later

/// Finds the one date or time a chat message names, in Polish and English,
/// for "Remind me" suggestions. Pure Dart, no network, no model: the phone
/// and the Mac read a message the same way.
///
/// A wrong suggestion is worse than a missing one, so the grammar is strict:
/// anything that looks like a date or a time but is not fully understood
/// (a range, an alternative, "around 3", "every Friday") refuses the whole
/// message instead of guessing.
library;

/// The date a message names.
class MessageDate {
  const MessageDate({
    required this.at,
    required this.exactTime,
    required this.start,
    required this.end,
    this.deadline = false,
  });

  /// Local time; a day without a clock time is at 9:00.
  final DateTime at;

  /// A clock time was written ("o 15", "at 3 pm"), i.e. an appointment.
  final bool exactTime;

  /// "do piątku", "by 5 pm": something is due then, nothing starts then.
  final bool deadline;

  /// UTF-16 range in the text, from the first to the last date word.
  final int start, end;
}

/// A [date] and whether its sentence asks for something to be done: a
/// promise by the writer ("wyślę", "I'll send") or a request to the reader
/// ("zadzwoń", "can you").
class MessageDateHint {
  const MessageDateHint(
    this.date, {
    required this.promise,
    required this.request,
  });

  final MessageDate date;
  final bool promise;
  final bool request;
}

/// Longer texts (newsletters, pasted documents) are not read at all.
const messageDateMaxLength = 1000;

/// Null unless [text], sent at [sentAt], names exactly one date that is
/// certain and still after [now].
MessageDate? findMessageDate(
  String text, {
  required DateTime sentAt,
  required DateTime now,
}) {
  final date = _DateScan(text, sentAt.toLocal()).run();
  return date != null && date.at.isAfter(now) ? date : null;
}

/// [findMessageDate] as of the moment the message was sent, plus the cues of
/// the date's sentence. Depends on the message alone, so it can be cached.
MessageDateHint? readMessageDate(String text, {required DateTime sentAt}) {
  final scan = _DateScan(text, sentAt.toLocal());
  final date = scan.run();
  return date == null
      ? null
      : MessageDateHint(
          date,
          promise: scan.promises(),
          request: scan.requests(),
        );
}

/// When to remind about [date]: one hour before an appointment, or 15
/// minutes before when that hour is less than 30 minutes away; at the time
/// itself for a day without a clock time. Null when the date is less than 30
/// minutes or more than 60 days ahead of [now].
DateTime? reminderTimeFor(MessageDate date, DateTime now) {
  const soonest = Duration(minutes: 30);
  final ahead = date.at.difference(now);
  if (ahead < soonest || ahead > const Duration(days: 60)) return null;
  if (!date.exactTime) return date.at;
  final hourBefore = date.at.subtract(const Duration(hours: 1));
  return hourBefore.difference(now) >= soonest
      ? hourBefore
      : date.at.subtract(const Duration(minutes: 15));
}

const _diacritics = {
  'ą': 'a',
  'ć': 'c',
  'ę': 'e',
  'ł': 'l',
  'ń': 'n',
  'ó': 'o',
  'ś': 's',
  'ź': 'z',
  'ż': 'z',
  '’': "'",
};

/// Lower case without Polish diacritics; keeps every UTF-16 position.
String _fold(String text) {
  final out = StringBuffer();
  for (var i = 0; i < text.length; i++) {
    final lower = text[i].toLowerCase();
    final char = lower.length == 1 ? lower : text[i];
    out.write(_diacritics[char] ?? char);
  }
  return out.toString();
}

/// Text that is not the writer's own words: code, links, addresses, quoted
/// lines and quotations.
final _foreign = [
  RegExp(r'```[\s\S]*?(?:```|$)'),
  RegExp(r'`[^`\n]*`'),
  RegExp(r'(?:https?://|www\.)\S+'),
  RegExp(r'\S+@\S+'),
  RegExp(r'^[ \t]*>.*$', multiLine: true),
  RegExp(r'[„“][^„“”"\n]*[”“"]'),
  RegExp(r'«[^«»\n]*»'),
  RegExp(r'"[^"\n]*"'),
];

final _dottedMeridiem = RegExp(r'([ap])\.m\.');
final _tokenPattern = RegExp(r"[a-z]+(?:'[a-z]+)*|\d+|\n|\S");
final _polishLetters = RegExp('[ąćęłńóśźżĄĆĘŁŃÓŚŹŻ]');
final _lowerCase = RegExp('[a-ząćęłńóśźż0-9]');

const _dashes = {'-', '–', '—'};
const _chainSeparators = {':', '.', '-', '–', '/', ','};
const _money = {
  r'$',
  '€',
  '£',
  'zl',
  'zlotych',
  'zlote',
  'zloty',
  'pln',
  'eur',
  'euro',
  'usd',
  'gbp',
  'chf',
  'gr',
  'groszy',
  'dolarow',
  'dollars',
  'dollar',
  'bucks',
};

/// What a number counts or measures when it is no time and no date.
const _measures = {
  '%',
  '°',
  'x',
  'kg',
  'g',
  'km',
  'm',
  'cm',
  'mm',
  'l',
  'ml',
  'kb',
  'mb',
  'gb',
  'tb',
  'k',
  'tys',
  'mln',
  'pkt',
  'procent',
  'percent',
};

/// Before a day or time these make it a start, an end or a guess.
const _open = {
  'od',
  'po',
  'przed',
  'miedzy',
  'kolo',
  'okolo',
  'from',
  'since',
  'after',
  'before',
  'until',
  'till',
  'between',
  'around',
  'about',
  '~',
};
const _either = {'albo', 'lub', 'or', '/', 'ewentualnie', 'wzglednie'};
const _joins = {..._either, 'i', 'oraz', 'czy', 'a', 'and', 'to', 'do'};

const _accusativeDays = {
  'poniedzialek': 1,
  'wtorek': 2,
  'srode': 3,
  'czwartek': 4,
  'piatek': 5,
  'sobote': 6,
  'niedziele': 7,
};
const _genitiveDays = {
  'poniedzialku': 1,
  'wtorku': 2,
  'srody': 3,
  'czwartku': 4,
  'piatku': 5,
  'soboty': 6,
  'niedzieli': 7,
};
const _polishShortDays = {
  'pon': 1,
  'wt': 2,
  'sr': 3,
  'czw': 4,
  'pt': 5,
  'sob': 6,
  'nd': 7,
  'niedz': 7,
};
const _nominativeDays = {'sroda': 3, 'sobota': 6, 'niedziela': 7};
const _englishDays = {
  'monday': 1,
  'tuesday': 2,
  'wednesday': 3,
  'thursday': 4,
  'friday': 5,
  'saturday': 6,
  'sunday': 7,
};
const _shortDays = {
  'mon': 1,
  'tue': 2,
  'tues': 2,
  'wed': 3,
  'thu': 4,
  'thur': 4,
  'thurs': 4,
  'fri': 5,
  'sat': 6,
  'sun': 7,
};

/// Day words that never name one coming day.
const _otherDays = {
  'poniedzialki',
  'wtorki',
  'czwartki',
  'piatki',
  'poniedzialkiem',
  'wtorkiem',
  'czwartkiem',
  'piatkiem',
  'mondays',
  'tuesdays',
  'wednesdays',
  'thursdays',
  'fridays',
  'saturdays',
  'sundays',
  'weekend',
  'weekendu',
  'weekendem',
  'weekends',
};

/// Before a bare weekday with a clock time ("piątek o 15") these name
/// another day than the next one, or many.
const _otherDayBefore = {
  ..._open,
  'w',
  'we',
  'na',
  'co',
  'kazdy',
  'kazda',
  'drugi',
  'druga',
  'przyszly',
  'przyszla',
  'nastepny',
  'nastepna',
  'zeszly',
  'zeszla',
  'ostatni',
  'ostatnia',
  'miniony',
  'miniona',
  'every',
  'each',
  'last',
  'past',
  'previous',
  'next',
  'other',
  'good',
  'black',
};

/// "I'll send it Friday", "call me Friday".
const _englishObjects = {
  'you',
  'it',
  'that',
  'them',
  'him',
  'her',
  'me',
  'us',
  'back',
  'over',
  'there',
};

const _polishMonths = {
  'stycznia': 1,
  'lutego': 2,
  'marca': 3,
  'kwietnia': 4,
  'maja': 5,
  'czerwca': 6,
  'lipca': 7,
  'sierpnia': 8,
  'wrzesnia': 9,
  'pazdziernika': 10,
  'listopada': 11,
  'grudnia': 12,
};
const _englishMonths = {
  'january': 1,
  'february': 2,
  'march': 3,
  'april': 4,
  'may': 5,
  'june': 6,
  'july': 7,
  'august': 8,
  'september': 9,
  'october': 10,
  'november': 11,
  'december': 12,
  'jan': 1,
  'feb': 2,
  'mar': 3,
  'apr': 4,
  'jun': 6,
  'jul': 7,
  'aug': 8,
  'sep': 9,
  'sept': 9,
  'oct': 10,
  'nov': 11,
  'dec': 12,
};
const _ordinals = {'st', 'nd', 'rd', 'th'};

const _counts = {
  'a': 1,
  'an': 1,
  'one': 1,
  'two': 2,
  'three': 3,
  'four': 4,
  'five': 5,
  'six': 6,
  'seven': 7,
  'ten': 10,
  'jeden': 1,
  'jedna': 1,
  'dwa': 2,
  'dwie': 2,
  'trzy': 3,
  'cztery': 4,
  'piec': 5,
  'szesc': 6,
  'siedem': 7,
  'dziesiec': 10,
};
const _minutes = {'minute', 'minut', 'minuty', 'minutes', 'min', 'mins'};
const _hours = {'godzine', 'godziny', 'godzin', 'hour', 'hours', 'h', 'hrs'};
const _dayUnits = {'dzien', 'dni', 'day', 'days'};
const _weekUnits = {'tydzien', 'tygodnie', 'tygodni', 'week', 'weeks'};

/// "za godzinę pracy" is a price, not a time.
const _perHour = {'pracy', 'jazdy', 'lekcji', 'zajec', 'parkowania', 'najmu'};

const _hourWords = {
  'siodmej': 7,
  'osmej': 8,
  'dziewiatej': 9,
  'dziesiatej': 10,
  'jedenastej': 11,
  'dwunastej': 12,
  'trzynastej': 13,
  'czternastej': 14,
  'pietnastej': 15,
  'szesnastej': 16,
  'siedemnastej': 17,
  'osiemnastej': 18,
  'dziewietnastej': 19,
  'dwudziestej': 20,
  'pierwszej': 1,
  'drugiej': 2,
  'trzeciej': 3,
  'czwartej': 4,
  'piatej': 5,
  'szostej': 6,
  'one': 1,
  'two': 2,
  'three': 3,
  'four': 4,
  'five': 5,
  'six': 6,
  'seven': 7,
  'eight': 8,
  'nine': 9,
  'ten': 10,
  'eleven': 11,
  'twelve': 12,
};

/// Times this grammar does not read; a message with one is refused.
const _unreadTimes = {
  'wpol',
  'kwadrans',
  'polnocy',
  'polnoc',
  'midnight',
  'noca',
  'quarter',
};

/// Words that may follow a bare hour ("o 15 w biurze", "at 3 with Anna").
/// Any other word may be what the number counts ("o 15 osób").
const _afterHour = {
  'w', 'we', 'na', 'do', 'z', 'ze', 'u', 'i', 'a', 'przy', 'pod', 'obok', //
  'bo', 'zeby', 'jak', 'czy', 'to', 'tez', 'ale', 'tylko', 'juz', 'po',
  'pasuje', 'moge', 'mozemy', 'mozesz', 'bede', 'bedziemy', 'jestem', 'jest',
  'mamy', 'masz', 'mam', 'spotkanie', 'widzimy', 'dobrze', 'ok', 'super',
  'prosze', 'dzieki', 'jutro', 'pojutrze', 'dzis', 'dzisiaj', 'rano',
  'wieczorem', 'popoludniu', 'zadzwonie', 'zadzwon', 'oddzwonie', 'daj',
  'dam', 'podesle', 'wysle', 'bez', 'nie', 'nadal',
  'on', 'in', 'at', 'with', 'for', 'and', 'or', 'the', 'is', 'works',
  'please', 'pls', 'thanks', 'tomorrow', 'today', 'tonight', 'sharp', 'my',
  'your', 'our', 'this', 'by', 'so', 'then', 'but', 'because', 'if', 'still',
  'instead', 'albo', 'lub', 'oraz',
  ..._accusativeDaySet, ..._englishDaySet,
};
const _accusativeDaySet = {
  'poniedzialek',
  'wtorek',
  'srode',
  'czwartek',
  'piatek',
  'sobote',
  'niedziele',
};
const _englishDaySet = {
  'monday',
  'tuesday',
  'wednesday',
  'thursday',
  'friday',
  'saturday',
  'sunday',
};

/// Before a dotted number these make it a version, a price or a score.
const _versionBefore = {
  'v',
  'ver',
  'version',
  'wersja',
  'wersji',
  'wersje',
  'build',
  'release',
  'ios',
  'android',
  'python',
  'node',
  'za',
  'kosztuje',
  'kosztuja',
  'cena',
  'price',
  'costs',
  'cost',
  'wynik',
  'score',
  'kurs',
  'srednia',
  'ocena',
  'nr',
  'numer',
  'punkt',
  'section',
  'sekcja',
  'zad',
  'zadanie',
  'cwiczenie',
  'rozdzial',
  'lekcja',
  'strona',
};

/// Before a day adjective's noun and its hour: "Jutrzejsze spotkanie jest o
/// 15", "Tomorrow's meeting starts at 3 pm".
const _startVerbs = {'jest', 'bedzie', 'is', 'starts', 'begins'};
const _dayOwners = {
  "tomorrow's": 0,
  'jutrzejszy': 0,
  'jutrzejsza': 0,
  'jutrzejsze': 0,
  "monday's": 1,
  'poniedzialkowy': 1,
  'poniedzialkowa': 1,
  'poniedzialkowe': 1,
  "tuesday's": 2,
  'wtorkowy': 2,
  'wtorkowa': 2,
  'wtorkowe': 2,
  "wednesday's": 3,
  'srodowy': 3,
  'srodowa': 3,
  'srodowe': 3,
  "thursday's": 4,
  'czwartkowy': 4,
  'czwartkowa': 4,
  'czwartkowe': 4,
  "friday's": 5,
  'piatkowy': 5,
  'piatkowa': 5,
  'piatkowe': 5,
  "saturday's": 6,
  'sobotni': 6,
  'sobotnia': 6,
  'sobotnie': 6,
  "sunday's": 7,
  'niedzielny': 7,
  'niedzielna': 7,
  'niedzielne': 7,
};

/// Words that name or move a day and that this grammar does not read. One
/// left over in the sentence of the date refuses the message.
const _unreadDays = {
  'dzien', 'dnia', 'dni', 'dniu', 'dniem', 'dniach', 'doba', 'doby', 'dobe', //
  'tydzien', 'tygodnia', 'tygodniu', 'tygodnie', 'tygodni', 'tygodniem',
  'tydz', 'tyg', 'miesiac', 'miesiaca', 'miesiace', 'miesiecy', 'miesiacu',
  'miesiacem', 'mies', 'msc', 'kwartal', 'kwartalu', 'rok', 'roku',
  'day', 'days', 'week', 'weeks', 'wk', 'wks', 'fortnight', 'month',
  'months', 'mth', 'mths', 'year',
  'koniec', 'konca', 'koncu', 'koncem', 'poczatek', 'poczatku',
  'poczatkiem', 'polowa', 'polowie', 'end', 'beginning', 'middle', 'early',
  'late', 'eod', 'eow', 'cob',
  'robocze', 'roboczy', 'roboczych', 'robocza', 'business', 'nazajutrz',
  'tomorrow', 'today', 'tonight', 'yesterday', 'tonite', 'tomoz', 'tmw',
  'tmoro', 'tomoro', 'morrow', 'moro', 'wensday', 'wendsday',
  'pn', 'ndz',
  'wigilia', 'wigilie', 'wigilii', 'swieta', 'swiat', 'swietach', 'swieto',
  'sylwester', 'sylwestra', 'wielkanoc', 'wielkanocy', 'narodzenie',
  'narodzenia', 'narodzeniu', 'majowke', 'majowka', 'majowce', 'walentynki',
  'andrzejki', 'mikolajki', 'rocznica', 'rocznice',
  'christmas', 'xmas', 'eve', 'easter', 'thanksgiving', 'halloween',
  'holiday', 'holidays', 'valentine', 'valentines', 'anniversary',
  'next', 'following', 'someday', 'kiedys',
  'nastepny', 'nastepna', 'nastepnego', 'nastepnej', 'nastepnym',
  'przyszly', 'przyszla', 'przyszlego', 'przyszlej', 'przyszlym',
  'kolejny', 'kolejna', 'kolejnego', 'kolejnej', 'kolejnym', 'innego',
  'innym',
  'styczen', 'styczniu', 'luty', 'lutym', 'marzec', 'marcu', 'kwiecien',
  'kwietniu', 'maj', 'maju', 'czerwiec', 'czerwcu', 'lipiec', 'lipcu',
  'sierpien', 'sierpniu', 'wrzesien', 'wrzesniu', 'pazdziernik',
  'pazdzierniku', 'listopad', 'listopadzie', 'grudzien', 'grudniu',
  'third', 'fourth', 'fifth', 'sixth', 'seventh', 'eighth', 'ninth', 'tenth',
  'eleventh', 'twelfth', 'twentieth', 'thirtieth',
};
final _dayStem = RegExp(
  r'^(?:jutrzejsz|pojutrzejsz|dzisiejsz|wczorajsz|poniedzialk|wtork|srodow'
  r'|czwartk|piatk|sobot|niedziel)',
);

/// "dwudziestego ósmego", "piętnastego", "fifteenth".
final _ordinalDay = RegExp(
  r'^(?:pierwsz|drugi|trzeci|czwart|piat|szost|siodm|osm|dziewiat|dziesiat'
  r'|[a-z]*nast|dwudziest|trzydziest)ego$|teenth$',
);
final _tomorrowTypo = RegExp(r'^t[aeou]?m+[aeou]?r+[aeou]?w+$');
const _oftenMistyped = {
  'jutro', 'pojutrze', 'poniedzialek', 'wtorek', 'srode', 'czwartek', //
  'piatek', 'sobote', 'niedziele', 'tomorrow', 'monday', 'tuesday',
  'wednesday', 'thursday', 'friday', 'saturday', 'sunday',
};

/// One letter away from a day, but words of their own.
const _notMistyped = {'robota', 'robote', 'roboty', 'srodek', 'worek'};

/// Beside a clock time these may move it to another day or time zone.
const _besideClock = {
  'another', 'other', 'sometime', 'lat', 'lata', 'years', 'ish', //
  'utc', 'gmt', 'cet', 'cest', 'eet', 'eest', 'wet', 'bst', 'ist', 'msk', //
  'est', 'edt', 'et', 'cst', 'cdt', 'ct', 'mst', 'mdt', 'mt', 'pst', 'pdt',
  'akst', 'hst', 'jst', 'kst', 'sgt', 'hkt', 'aest', 'aedt', 'acst', 'awst',
  'nzst', 'nzdt', 'sast', 'brt', 'gst', 'time', 'czasu',
};

/// A clock time alone is not today's when it hangs on one of these: "jak
/// wrócę, zadzwonię o 15", "call me on our anniversary at 3 pm". A place
/// after "w" or "on" looks the same as an occasion, so both refuse.
const _besideToday = {
  'kiedy', 'gdy', 'jak', 'skoro', 'po', 'przed', 'when', 'whenever', 'once', //
  'after', 'before', 'until', 'till', 'w', 'we', 'na', 'za', 'przy', 'on',
  'in', 'over',
  'urlop', 'urlopu', 'urlopie', 'wakacje', 'wakacji', 'wakacjach', 'ferie',
  'ferii', 'feriach', 'urodziny', 'urodzin', 'urodzinach', 'imieniny',
  'imienin', 'imieninach', 'vacation', 'trip', 'birthday',
};

/// "Jutro o 8 mam pociąg": without one of these a Polish 7, 8 or 9 may be
/// the evening ("Kolacja jutro o 8").
const _morningCues = {
  'pociag', 'autobus', 'samolot', 'lot', 'wylot', 'odjazd', 'wyjazd', //
  'wyjezdzamy', 'pobudka', 'budzik', 'sniadanie', 'biurze',
};

/// "Pamiętaj o 15 ..." may be about fifteen of something.
const _aboutBefore = {
  'pamietaj',
  'pamietajcie',
  'pamietac',
  'zapomnij',
  'zapomnijcie',
};

const _uncertain = {
  'moze',
  'chyba',
  'prawdopodobnie',
  'jesli',
  'jezeli',
  'gdyby',
  'jakby',
  'maybe',
  'perhaps',
  'probably',
  'might',
  'if',
  'unless',
  'zamiast',
  'odwolane',
  'odwolany',
  'odwolana',
};
const _habits = {
  'zwykle',
  'zazwyczaj',
  'zawsze',
  'codziennie',
  'kazdy',
  'kazda',
  'kazde',
  'usually',
  'always',
  'daily',
  'weekly',
  'every',
  'each',
};
const _past = {
  'wczoraj', 'przedwczoraj', 'temu', 'zeszly', 'zeszla', 'zeszlym', //
  'ubiegly', 'ubieglym', 'miniony',
  'byl', 'byla', 'bylo', 'byli', 'byly', 'mial', 'miala', 'mialo', 'mieli',
  'mialy', 'dzwonil', 'dzwonila', 'zadzwonil', 'zadzwonila', 'pisal',
  'pisala', 'napisal', 'napisala', 'mowil', 'mowila', 'powiedzial',
  'powiedziala', 'wyslal', 'wyslala', 'poszedl', 'poszla', 'przyszedl',
  'przyszla', 'przyszlo', 'przyjechal', 'przyjechala', 'zrobil', 'zrobila',
  'dostal', 'dostala', 'kupil', 'kupila', 'odbyl', 'odbyla', 'odbylo',
  'skonczyl', 'skonczyla', 'skonczylo', 'spotkal', 'spotkala', 'zapomnial',
  'zapomniala',
  'yesterday', 'ago', 'last', 'was', 'were', 'had', 'did', 'been', 'went',
  'came', 'sent', 'met', 'saw', 'got', 'told', 'said', 'left', 'took',
  'made', 'gave', 'bought', 'paid', 'forgot', 'spoke', 'wrote',
};
final _polishPastEnding = RegExp(
  r'(?:l(?:em|am|ismy|ysmy|iscie|yscie)|[aeiy]li)$',
);

/// "wysłałeś", "zaczęło", on the original spelling: "files" and "rules" end
/// alike without it.
final _polishPastSpelled = RegExp(
  r'ł(?:eś|aś|es|as|a|o|y)?$',
  caseSensitive: false,
);
final _englishPastEnding = RegExp(r'^[a-z]{2,}ed$');
const _notPast = {
  'problem', 'mailem', 'emailem', 'reklam', 'hotelem', 'kanalem', //
  'celem', 'artykulem', 'tytulem', 'materialem', 'stolem', 'czyli',
  'chwili', 'szkola', 'cala', 'caly', 'cale', 'mala', 'maly', 'mila', 'mily',
  'malo', 'kolo', 'stol', 'zespol', 'artykul', 'tytul', 'haslo', 'zrodlo',
  'cieplo', 'pol', 'dol', 'stala', 'staly', 'zl',
  'need', 'feed', 'speed', 'indeed', 'seed', 'proceed', 'exceed', 'succeed',
  'shed', 'embed', 'scheduled', 'planned', 'booked', 'confirmed', 'moved',
  'agreed', 'supposed', 'required', 'interested', 'attached', 'updated',
  'invited', 'signed',
};
const _negations = {
  'nie', 'nigdy', 'not', 'never', "don't", 'dont', "won't", 'wont', //
  "can't", 'cant', 'cannot', "isn't", "aren't", "doesn't", "didn't",
  "couldn't", "wouldn't",
};

/// "nie zapomnij", "don't forget", "nie ma sprawy": not a refusal.
const _harmlessNegation = {'zapomnij', 'zapomnijcie', 'forget', 'worry'};
const _englishNo = {'meeting', 'call', 'class', 'lesson', 'training', 'need'};

const _promises = {
  'wysle', 'podesle', 'przesle', 'odesle', 'dosle', 'wrzuce', //
  'zadzwonie', 'oddzwonie', 'przedzwonie', 'dam', 'odpisze', 'napisze',
  'odpowiem', 'zrobie', 'sprawdze', 'przygotuje', 'ogarne', 'zalatwie',
  'dokoncze', 'skoncze', 'kupie', 'zamowie', 'zarezerwuje', 'przyniose',
  'przywioze', 'odbiore', 'zaplace', 'przeleje', 'oddam', 'zwroce',
  'potwierdze', 'przypomne', 'umowie', 'wpadne', 'podjade', 'przyjde',
  'przyjade', 'podrzuce', 'postaram',
};
const _promiseVerbs = {
  'send', 'call', 'ring', 'text', 'write', 'email', 'mail', 'message', //
  'reply', 'answer', 'respond', 'let', 'get', 'check', 'do', 'finish',
  'bring', 'buy', 'pay', 'book', 'order', 'pick', 'prepare', 'review',
  'look', 'confirm', 'submit', 'share', 'forward', 'post', 'upload', 'fix',
  'update', 'remind', 'transfer', 'return', 'drop', 'come', 'try', 'handle',
  'give', 'make', 'tell', 'ask', 'sort', 'arrange', 'schedule', 'ping',
  'follow',
};
const _requests = {
  'zadzwon', 'zadzwoncie', 'przedzwon', 'oddzwon', 'podeslij', 'wyslij', //
  'przeslij', 'odeslij', 'dosylaj', 'przypomnij', 'przypomnijcie', 'napisz',
  'odpisz', 'sprawdz', 'przynies', 'przywiez', 'kup', 'odbierz', 'przyjdz',
  'przyjedz', 'wpadnij', 'zrob', 'przygotuj', 'potwierdz', 'zaplac',
  'przelej', 'oddaj', 'pamietaj', 'pamietajcie', 'zapomnij', 'zapomnijcie',
  'zarezerwuj', 'podrzuc', 'wrzuc',
};
const _polishAsks = {'mozesz', 'moglbys', 'moglabys', 'mozecie'};
const _requestVerbs = {
  'call', 'text', 'ring', 'send', 'remind', 'tell', 'email', 'ping', //
  'message', 'give', 'bring', 'show', 'pay', 'reply', 'confirm', 'review',
  'book', 'buy', 'pick', 'finish', 'let', 'remember', 'check', 'submit',
  'return',
};

/// "Send the file", but not "Book club" or "Check-in".
const _imperativeObjects = {
  'me', 'us', 'it', 'them', 'him', 'her', 'the', 'that', 'this', 'a', //
  'my', 'your', 'back',
};

/// "He will call me", "I need to call": the verb is not addressed to the
/// reader.
const _notImperative = {
  'will', 'would', 'to', 'can', 'could', 'should', 'did', 'might', 'they', //
  'i', 'we', 'you', "he'll", "she'll", "they'll", "i'll", "we'll", 'gonna',
};

enum _DayPart { morning, afternoon, evening }

class _Token {
  const _Token(this.text, this.start, this.end);
  final String text;
  final int start, end;
}

class _Clock {
  const _Clock(
    this.hour,
    this.minute, {
    required this.polish,
    this.meridiem = '',
    this.certain = false,
  });
  final int hour, minute;
  final bool polish;

  /// `am`, `pm` or empty.
  final String meridiem;

  /// "09:30", noon: the hour needs no guess about the half of the day.
  final bool certain;

  /// Minutes since midnight, or null when morning and evening are both
  /// possible or [part] contradicts the hour.
  int? resolve(_DayPart? part) {
    final value = _resolveHour(part);
    return value == null ? null : value * 60 + minute;
  }

  int? _resolveHour(_DayPart? part) {
    if (meridiem.isNotEmpty) {
      if (hour < 1 || hour > 12) return null;
      // "Friday at 12 am": the night before or after?
      if (hour == 12 && meridiem == 'am') return null;
      return hour % 12 + (meridiem == 'pm' ? 12 : 0);
    }
    if (hour < 1 || hour > 23) return null;
    if (hour >= 13) return part == _DayPart.morning ? null : hour;
    if (part == _DayPart.morning) return hour >= 5 && hour < 12 ? hour : null;
    if (part == _DayPart.afternoon) {
      return hour == 12
          ? 12
          : hour <= 6
          ? hour + 12
          : null;
    }
    if (part == _DayPart.evening) {
      return hour >= 5 && hour < 12 ? hour + 12 : null;
    }
    if (certain) return hour;
    // Polish writes the 24-hour clock; English "at 3" is the afternoon.
    // "o 3" and "at 8" can be either half of the day.
    if (polish) return hour >= 7 ? hour : null;
    // "at 5" and "at 6" may be an early start.
    if (hour <= 4) return hour + 12;
    return hour >= 10 ? hour : null;
  }

  /// A Polish "o 8" or "8:30" that nothing puts in the morning.
  bool get halfUnknown =>
      polish && meridiem.isEmpty && !certain && hour >= 7 && hour <= 9;
}

/// One left-to-right pass over the words of a message. Every date word is
/// either understood and recorded, or makes the message [refused].
class _DateScan {
  _DateScan(this.original, this.sentAt);

  final String original;
  final DateTime sentAt;
  List<_Token> tokens = const [];

  final days = <DateTime>{};
  final parts = <_DayPart>{};
  final clocks = <_Clock>[];
  final instants = <DateTime>{};
  bool deadline = false;
  bool refused = false;

  /// "next week": the day in it is only a guess.
  bool weekOnly = false;

  /// Token range of the date words, and the end of the latest one.
  int first = -1, last = -1, consumed = -1;

  /// Every token read as part of the date.
  final taken = <int>{};
  int sentenceStart = 0, sentenceEnd = 0;

  MessageDate? run() {
    if (original.length > messageDateMaxLength) return null;
    tokens = _tokenize(original);
    var i = 0;
    while (i < tokens.length && !refused) {
      final used = isNumber(i) ? _number(i) : _word(i);
      i += used > 0 ? used : 1;
    }
    return refused || first < 0 ? null : _finish();
  }

  static List<_Token> _tokenize(String original) {
    var text = _fold(original);
    for (final pattern in _foreign) {
      text = text.replaceAllMapped(
        pattern,
        (match) => '\u0001' * match[0]!.length,
      );
    }
    text = text.replaceAllMapped(_dottedMeridiem, (match) => '${match[1]}m  ');
    return [
      for (final match in _tokenPattern.allMatches(text))
        _Token(match[0]!, match.start, match.end),
    ];
  }

  // Reading tokens; every index may be out of range.

  String w(int i) => i >= 0 && i < tokens.length ? tokens[i].text : '';

  bool isNumber(int i) {
    final text = w(i);
    if (text.isEmpty) return false;
    final code = text.codeUnitAt(0);
    return code >= 48 && code <= 57;
  }

  bool isWord(int i) {
    final text = w(i);
    if (text.isEmpty) return false;
    final code = text.codeUnitAt(0);
    return code >= 97 && code <= 122;
  }

  /// No space between token [i] and the one before it.
  bool glued(int i) =>
      i > 0 && i < tokens.length && tokens[i - 1].end == tokens[i].start;

  /// The value of a number of at most two digits, or -1.
  int small(int i) => isNumber(i) && w(i).length <= 2 ? int.parse(w(i)) : -1;

  bool _capital(int i) {
    final char = original[tokens[i].start];
    return char != char.toLowerCase();
  }

  DateTime get _today => DateTime(sentAt.year, sentAt.month, sentAt.day);

  int _refuse([int used = 1]) {
    refused = true;
    return used;
  }

  /// Records tokens [from] to [to] (exclusive) as part of the date.
  void _take(int from, int to) {
    if (_either.contains(w(from - 1)) || _either.contains(w(to))) {
      refused = true;
    }
    for (var i = from; i < to; i++) {
      taken.add(i);
    }
    if (first < 0) first = from;
    last = to - 1;
    consumed = to;
  }

  void _addDays(int offset) {
    // Past midnight "tomorrow" may still mean after sleeping.
    if (offset > 0 && sentAt.hour < 4) refused = true;
    days.add(DateTime(sentAt.year, sentAt.month, sentAt.day + offset));
  }

  // Words.

  int _word(int i) {
    if (_otherDays.contains(w(i)) || _unreadTimes.contains(w(i))) {
      return _refuse();
    }
    var used = _relative(i);
    if (used == 0) used = _dayOwner(i);
    if (used == 0) used = _dayWord(i);
    if (used == 0) used = _weekday(i);
    if (used == 0) used = _monthFirst(i);
    if (used == 0) used = _clockWord(i);
    if (used == 0) used = _dayPart(i);
    return used;
  }

  /// "za 2 godziny", "za tydzień", "in 3 days".
  int _relative(int i) {
    final polish = w(i) == 'za';
    if (!polish && w(i) != 'in') return 0;
    if (polish && w(i + 1) == 'pol' && w(i + 2) == 'godziny') {
      return _instant(i, i + 3, 30);
    }
    if (!polish &&
        w(i + 1) == 'half' &&
        w(i + 2) == 'an' &&
        w(i + 3) == 'hour') {
      return _instant(i, i + 4, 30);
    }
    var j = i + 1;
    var count = 1;
    var bare = false;
    if (isNumber(j)) {
      if (_chainEnd(j) != j + 1) return 0;
      count = small(j);
      j++;
    } else if (_counts.containsKey(w(j))) {
      count = _counts[w(j)]!;
      j++;
    } else if (polish) {
      bare = true;
    } else {
      return 0;
    }
    final unit = w(j);
    final minutes = _minutes.contains(unit);
    final hours = _hours.contains(unit);
    final dayUnit = _dayUnits.contains(unit);
    final week = _weekUnits.contains(unit);
    if (!minutes && !hours && !dayUnit && !week) return 0;
    j++;
    if (count < 1 || isNumber(j) || _counts.containsKey(w(j)) && w(j) != 'a') {
      return _refuse();
    }
    if (bare &&
        (_perHour.contains(w(j)) ||
            tokens.any((token) => _money.contains(token.text)))) {
      return _refuse();
    }
    if (minutes) return _instant(i, j, count);
    if (hours) return _instant(i, j, count * 60);
    _addDays(week ? count * 7 : count);
    _take(i, j);
    return j - i;
  }

  int _instant(int from, int to, int minutes) {
    final minute = DateTime(
      sentAt.year,
      sentAt.month,
      sentAt.day,
      sentAt.hour,
      sentAt.minute,
    );
    instants.add(minute.add(Duration(minutes: minutes)));
    _take(from, to);
    return to - from;
  }

  /// "Tomorrow's meeting is at 3 pm", "Piątkowe spotkanie o 15": only as the
  /// first word, with one noun and the hour. Elsewhere the hour may belong to
  /// another day ("at 3 pm let's talk about tomorrow's meeting").
  int _dayOwner(int i) {
    final day = _dayOwners[w(i)];
    if (day == null) return 0;
    var j = i + 2;
    if (_startVerbs.contains(w(j))) {
      j++;
    } else if (w(j) == 'zaczyna' && w(j + 1) == 'sie') {
      j += 2;
    }
    if (i > 0 && !_endsSentence(i - 1) ||
        !isWord(i + 1) ||
        w(j) != 'o' && w(j) != 'at') {
      return _refuse();
    }
    if (day == 0) {
      _addDays(1);
    } else {
      final ahead = (day - sentAt.weekday + 7) % 7;
      if (ahead == 0) return _refuse();
      _addDays(ahead);
    }
    _take(i, i + 1);
    return 1;
  }

  int _dayWord(int i) {
    final word = w(i);
    final next = w(i + 1);
    var from = i;
    var to = i + 1;
    if (word == 'jutro' ||
        word == 'tomorrow' ||
        word == 'tmrw' ||
        word == 'tmr') {
      if (w(i - 1) == 'by') {
        deadline = true;
        from = i - 1;
      }
      _addDays(1);
    } else if (word == 'jutra') {
      if (w(i - 1) != 'do') return _refuse();
      deadline = true;
      from = i - 1;
      _addDays(1);
    } else if (word == 'pojutrze') {
      _addDays(2);
    } else if (word == 'day' && next == 'after' && w(i + 2) == 'tomorrow') {
      if (w(i - 1) == 'the') from = i - 1;
      to = i + 3;
      _addDays(2);
    } else if (word == 'dzis' || word == 'dzisiaj' || word == 'today') {
      _addDays(0);
    } else if (word == 'tonight') {
      _addDays(0);
      parts.add(_DayPart.evening);
    } else if (word == 'this' && (next == 'evening' || next == 'afternoon')) {
      _addDays(0);
      parts.add(next == 'evening' ? _DayPart.evening : _DayPart.afternoon);
      to = i + 2;
    } else if (word == 'this' && next == 'morning') {
      return _refuse();
    } else if (word == 'next' && next == 'week' ||
        (word == 'przyszlym' || word == 'nastepnym') && next == 'tygodniu') {
      if (w(i - 1) == 'w') from = i - 1;
      to = i + 2;
      weekOnly = true;
      _addDays(8 - sentAt.weekday);
    } else {
      return 0;
    }
    if (_open.contains(w(from - 1))) return _refuse();
    _take(from, to);
    return to - i;
  }

  int _weekday(int i) {
    final word = w(i);
    final before = w(i - 1);
    final accusative = _accusativeDays[word];
    final genitive = _genitiveDays[word];
    final english = _englishDays[word] ?? _shortDays[word];
    final short = _polishShortDays[word];
    final day =
        accusative ?? genitive ?? _nominativeDays[word] ?? english ?? short;
    // "2nd", "22nd": the end of a number, not "niedziela".
    if (day == null || glued(i) && isNumber(i - 1)) return 0;
    var from = i;
    var thisWeek = false;
    if ((accusative != null || short != null) &&
        (before == 'w' || before == 'we' || before == 'na')) {
      from = i - 1;
    } else if (accusative != null &&
        (before == 'ten' || before == 'te') &&
        (w(i - 2) == 'w' || w(i - 2) == 'we' || w(i - 2) == 'na')) {
      from = i - 2;
      thisWeek = true;
    } else if ((genitive != null || short != null) && before == 'do') {
      from = i - 1;
      deadline = true;
    } else if (english != null &&
        (before == 'on' || before == 'by' || before == 'this')) {
      from = i - 1;
      if (before == 'by') deadline = true;
      thisWeek = before == 'this';
    } else if (_englishDays.containsKey(word) &&
        _englishObjects.contains(before)) {
      from = i;
    } else if ((_startsClock(i + 1) || _startsDate(i + 1)) &&
        !_otherDayBefore.contains(before)) {
      from = i;
    } else if (_shortDays.containsKey(word) || short != null) {
      return 0; // "sun", "sat" and "wed" are ordinary words too.
    } else {
      return _refuse();
    }
    // "w niedziele" (plural) differs from "w niedzielę" by one diacritic.
    if (word == 'niedziele' &&
        original[tokens[i].end - 1].toLowerCase() == 'e' &&
        _polishLetters.hasMatch(original)) {
      return _refuse();
    }
    final ahead = (day - sentAt.weekday + 7) % 7;
    if (ahead == 0 && (thisWeek || sentAt.hour < 4)) return _refuse();
    days.add(
      DateTime(
        sentAt.year,
        sentAt.month,
        sentAt.day + (ahead == 0 ? 7 : ahead),
      ),
    );
    _take(from, i + 1);
    return 1;
  }

  /// Whether a clock time starts at token [i] ("o 15", "15:30", "3 pm").
  bool _startsClock(int i) {
    final j = w(i) == ',' ? i + 1 : i;
    final word = w(j);
    if (word == 'o' || word == 'at' || word == 'godz') return true;
    if (!isNumber(j)) return false;
    return w(j + 1) == 'am' ||
        w(j + 1) == 'pm' ||
        w(j + 1) == ':' && glued(j + 1) && w(j + 2).length == 2;
  }

  /// "piątek 25.12", "Friday, 25 December".
  bool _startsDate(int i) {
    final j = w(i) == ',' ? i + 1 : i;
    return _monthWord(w(j)) && isNumber(j + 1) ||
        isNumber(j) &&
            (_monthWord(w(j + 1)) ||
                _ordinals.contains(w(j + 1)) && glued(j + 1) ||
                w(j + 1) == '.' && glued(j + 1) && isNumber(j + 2));
  }

  bool _monthWord(String word) =>
      _polishMonths.containsKey(word) || _englishMonths.containsKey(word);

  bool _isMonthWord(int i) {
    final word = w(i);
    if (_polishMonths.containsKey(word)) return true;
    if (!_englishMonths.containsKey(word)) return false;
    // "may" and "march" are ordinary words, "mar" is a name.
    return word != 'may' && word != 'march' && word != 'mar' || _capital(i);
  }

  /// "December 28", "Dec 28th".
  int _monthFirst(int i) {
    final month = _englishMonths[w(i)];
    if (month == null || !_isMonthWord(i)) return 0;
    var j = i + 1;
    if (w(j) == '.' && glued(j)) j++;
    final day = small(j);
    if (day < 0) return 0;
    if (_chainEnd(j) != j + 1 || _dashes.contains(w(j + 1))) return _refuse();
    j++;
    if (_ordinals.contains(w(j)) && glued(j)) {
      j++;
    } else if (!_hourFollower(j) && !isNumber(j)) {
      return _refuse();
    }
    return _calendar(i, j, day, month, i);
  }

  /// Shared end of every written date: an optional year at [to], then the
  /// words in front of it at [from] ("do", "on the", "od").
  int _calendar(int from, int to, int day, int month, int at) {
    var end = to;
    var year = 0;
    if (w(end) == ',' && w(end + 1).length == 4 && isNumber(end + 1)) end++;
    if (isNumber(end) && w(end).length == 4) {
      year = int.parse(w(end));
      end++;
    } else if (isNumber(end) && !_startsClock(end)) {
      return _refuse(); // "3 maja 12" is an address.
    }
    var start = from;
    if (w(start - 1) == 'the') start--;
    final before = w(start - 1);
    if (_open.contains(before)) return _refuse();
    if (_joins.contains(before) && before != 'do' && isNumber(start - 2)) {
      return _refuse();
    }
    if (before == 'do' || before == 'by') {
      deadline = true;
      start--;
    } else if (before == 'on' || before == 'na' || before == 'dnia') {
      start--;
    }
    var date = DateTime(year == 0 ? sentAt.year : year, month, day);
    if (date.month != month || date.day != day) return _refuse();
    if (year == 0 && date.isBefore(_today)) {
      date = DateTime(sentAt.year + 1, month, day);
      if (date.month != month || date.difference(_today).inDays > 60) {
        return _refuse();
      }
    }
    days.add(date);
    _take(start, end);
    return end - at;
  }

  /// "o 15", "o godz. 15:30", "at 3 pm", "do 17:00", "by 5 pm".
  int _clockWord(int i) {
    final word = w(i);
    if (word != 'o' &&
        word != 'at' &&
        word != 'godz' &&
        word != 'do' &&
        word != 'by') {
      return 0;
    }
    final due = word == 'do' || word == 'by';
    final polish = word != 'at' && word != 'by';
    var j = word == 'godz' ? i : i + 1;
    final named =
        polish &&
        (w(j) == 'godz' || w(j) == 'godzinie' || due && w(j) == 'godziny');
    if (named) {
      j++;
      if (w(j) == '.') j++;
    }
    if (!polish && w(j) == 'noon') {
      if (due) deadline = true;
      clocks.add(const _Clock(12, 0, polish: false, certain: true));
      _take(i, j + 1);
      return j + 1 - i;
    }
    if (!isNumber(j)) {
      if (due && !named) return 0;
      return _hourWord(i, j, polish);
    }
    final end = _chainEnd(j);
    if (word == 'o' && end == j + 1 && _aboutBefore.contains(w(i - 1))) {
      return _refuse();
    }
    // "do 17" may be a day of the month, "by 5" an amount, "do 28.12" a date.
    if (due && !named && w(end) != 'pm' && w(end) != 'am') {
      if (end == j + 1 || w(j + 1) != ':') return 0;
    }
    final used = _clock(i, j, polish);
    if (due && used > 0 && !refused) deadline = true;
    return used;
  }

  int _hourWord(int from, int i, bool polish) {
    final hour = _hourWords[w(i)];
    if (hour == null) {
      return w(i) == 'half' || w(i) == 'pol' ? _refuse() : 0;
    }
    var value = hour;
    var j = i + 1;
    if (hour == 20 && (_hourWords[w(j)] ?? 9) <= 3) {
      value += _hourWords[w(j)]!;
      j++;
    }
    var meridiem = '';
    if (!polish && (w(j) == 'am' || w(j) == 'pm')) {
      meridiem = w(j);
      j++;
    }
    if (!_hourFollower(j) || _dashes.contains(w(j))) return _refuse();
    clocks.add(_Clock(value, 0, polish: polish, meridiem: meridiem));
    _take(from, j);
    return j - from;
  }

  /// A clock time whose number is token [i]; the phrase starts at [from].
  int _clock(int from, int i, bool polish) {
    final hour = small(i);
    var minute = 0;
    final end = _chainEnd(i);
    var j = end;
    if (hour < 0 || end > i + 3) return _refuse();
    if (end == i + 3) {
      minute = w(i + 2).length == 2 ? small(i + 2) : -1;
      final dotted = w(i + 1) == '.';
      if (w(i + 1) != ':' && !dotted ||
          minute < 0 ||
          minute > 59 ||
          dotted && minute % 5 != 0 ||
          // "o 15.10" may be about 15 October.
          dotted && minute >= 1 && minute <= 12) {
        return _refuse();
      }
    }
    var meridiem = '';
    if (w(j) == 'am' || w(j) == 'pm') {
      meridiem = w(j);
      j++;
    } else if (glued(j) && isWord(j) && w(j) != 'h') {
      return _refuse(); // "15:00z", "15tej".
    }
    if (_dashes.contains(w(j)) && isNumber(j + 1) ||
        _money.contains(w(j)) ||
        _measures.contains(w(j))) {
      return _refuse();
    }
    if (end == i + 1 && meridiem.isEmpty && !_hourFollower(j)) {
      return _refuse();
    }
    clocks.add(
      _Clock(
        hour,
        minute,
        polish: polish,
        meridiem: meridiem,
        certain: w(i).length == 2 && w(i).startsWith('0'),
      ),
    );
    _take(from, j);
    return j - from;
  }

  /// Whether a bare hour may end before token [i].
  bool _hourFollower(int i) {
    if (i >= tokens.length) return true;
    if (isNumber(i)) return false;
    if (isWord(i)) return _afterHour.contains(w(i));
    return !_money.contains(w(i)) &&
        !_measures.contains(w(i)) &&
        w(i) != '/' &&
        w(i) != '+' &&
        w(i) != '*' &&
        w(i) != '\u0001';
  }

  /// "wieczorem", "po południu", "in the morning", "Friday evening".
  int _dayPart(int i) {
    final word = w(i);
    if (word == 'wieczorem') {
      parts.add(_DayPart.evening);
    } else if (word == 'rano' || word == 'rana' && w(i - 1) == 'z') {
      parts.add(_DayPart.morning);
    } else if (word == 'popoludniu') {
      parts.add(_DayPart.afternoon);
    } else if (word == 'po' && w(i + 1) == 'poludniu') {
      parts.add(_DayPart.afternoon);
      _take(i, i + 2);
      return 2;
    } else if (word == 'poludnie' && w(i - 1) == 'w' ||
        word == 'noon' && i == consumed) {
      clocks.add(const _Clock(12, 0, polish: true, certain: true));
    } else if (word == 'night' && i == consumed ||
        word == 'nocy' && w(i - 1) == 'w') {
      return _refuse();
    } else if ((word == 'morning' ||
            word == 'afternoon' ||
            word == 'evening') &&
        (i == consumed || w(i - 1) == 'the' && w(i - 2) == 'in')) {
      parts.add(
        word == 'morning'
            ? _DayPart.morning
            : word == 'afternoon'
            ? _DayPart.afternoon
            : _DayPart.evening,
      );
    } else {
      return 0;
    }
    _take(i, i + 1);
    return 1;
  }

  // Numbers.

  /// The end of the numbers joined to [i] without spaces ("28.12.2026",
  /// "15:00-16:00").
  int _chainEnd(int i) {
    var j = i + 1;
    while (_chainSeparators.contains(w(j)) &&
        glued(j) &&
        isNumber(j + 1) &&
        glued(j + 1)) {
      j += 2;
    }
    return j;
  }

  /// A number that no word before it has read as a time.
  int _number(int i) {
    final end = _chainEnd(i);
    final used = end - i;
    final before = w(i - 1);
    if (_money.contains(before) && !isWord(i - 1) ||
        glued(i) && (isWord(i - 1) || '#@_+*'.contains(before))) {
      return used; // "v2.12", "$15", "+48".
    }
    final separator = used > 1 ? w(i + 1) : '';
    var range = _dashes.contains(w(end)) && isNumber(end + 1);
    for (var j = i + 1; j < end; j += 2) {
      if (_dashes.contains(w(j))) range = true;
    }
    if (range) {
      // "10-12", "15:00 - 16:00", "2026-12-28"; a phone number is not.
      final length = w(i).length;
      return length <= 2 || length == 4 ? _refuse(used) : used;
    }
    final meridiem = w(end) == 'am' || w(end) == 'pm';
    if (used == 1) {
      final dated = _dayAndMonth(i);
      if (dated > 0 || refused) return dated;
    }
    if (used == 1 || separator == ':' || meridiem) {
      final bare = used == 1 && !meridiem;
      if (separator == ':' &&
          (used != 3 ||
              w(i + 2).length != 2 ||
              small(i) < 0 ||
              small(i) > 23 ||
              small(i + 2) > 59)) {
        return used; // "3:1", "1:02:03".
      }
      final joined = _joins.contains(before) && i - 1 == consumed;
      if (bare) {
        // "po 15", "ok. 15", "jutro 15": probably a time, but which?
        final vague =
            (i == consumed ||
                _open.contains(before) ||
                before == 'do' ||
                before == 'na' ||
                before == 'by' ||
                before == 'ok' ||
                before == '.' && w(i - 2) == 'ok') &&
            small(i) >= 1 &&
            small(i) <= 24 &&
            _hourFollower(end);
        return joined || vague ? _refuse() : used;
      }
      if (joined ||
          _open.contains(before) ||
          _joins.contains(before) && isNumber(i - 2)) {
        return _refuse(used);
      }
      if (meridiem) {
        // "It's 3 pm already".
        return before == "it's" ? _refuse(used) : _clock(i, i, false);
      }
      // A bare "15:30" is a time only right beside its day.
      final afterDay = i == consumed || before == ',' && i - 1 == consumed;
      if (!afterDay && !_startsDay(end)) return _refuse(used);
      final polish = afterDay
          ? !_englishBeside(consumed - 1)
          : !_englishBeside(end);
      return _clock(i, i, polish);
    }
    return separator == '.' ? _dottedDate(i, end) : used;
  }

  bool _englishBeside(int i) =>
      _englishDays.containsKey(w(i)) ||
      _shortDays.containsKey(w(i)) ||
      _englishMonths.containsKey(w(i)) ||
      const {
        'tomorrow',
        'tmrw',
        'tmr',
        'today',
        'on',
        'tonight',
      }.contains(w(i));

  bool _startsDay(int i) =>
      const {
        'jutro',
        'pojutrze',
        'dzis',
        'dzisiaj',
        'tomorrow',
        'tmrw',
        'tmr',
        'today',
        'on',
        'w',
        'we',
      }.contains(w(i)) &&
      (w(i) != 'on' ||
          _englishDays.containsKey(w(i + 1)) ||
          _shortDays.containsKey(w(i + 1))) &&
      (w(i) != 'w' && w(i) != 'we' || _accusativeDays.containsKey(w(i + 1)));

  /// "28 grudnia", "28th of December".
  int _dayAndMonth(int i) {
    var j = i + 1;
    if (_ordinals.contains(w(j)) && glued(j)) j++;
    if (w(j) == 'of') j++;
    final month = _polishMonths[w(j)] ?? _englishMonths[w(j)];
    if (month == null || !_isMonthWord(j)) return 0;
    if (small(i) < 1) return _refuse();
    final street = w(i - 1) == '.' ? w(i - 2) : w(i - 1);
    if (street == 'ul' || street == 'ulica' || street == 'ulicy') return 0;
    return _calendar(i, j + 1, small(i), month, i);
  }

  /// "28.12", "28.12.2026": a date only where it cannot be a price, a
  /// version or a score.
  int _dottedDate(int i, int end) {
    final used = end - i;
    final day = small(i);
    final month = w(i + 2).length == 2 ? small(i + 2) : -1;
    final year = used == 5 && w(i + 3) == '.' && w(i + 4).length == 4;
    if (used > 5 || used == 5 && !year || day < 1 || day > 31) return used;
    final before = w(i - 1);
    if (month < 1 || month > 12) {
      // "do 17.30" and "jutro 9.30" are times this grammar does not read.
      return i == consumed || before == 'do' || before == 'by'
          ? _refuse(used)
          : used;
    }
    if (_money.contains(w(end)) ||
        _measures.contains(w(end)) ||
        _versionBefore.contains(before)) {
      return used;
    }
    final led =
        const {'do', 'na', 'dnia', 'dniu', 'on', 'by'}.contains(before) ||
        w(end) == 'o' ||
        w(end) == 'godz';
    if (!year && day < 13 && !led && isWord(i - 1) && i != consumed) {
      return used;
    }
    return _calendar(i, year ? end - 1 : end, day, month, i);
  }

  // The result.

  MessageDate? _finish() {
    _findSentence();
    if (last >= sentenceEnd || !_certain() || _leavesDayUnread()) return null;
    if (weekOnly && (clocks.isNotEmpty || parts.isNotEmpty)) return null;
    DateTime? at;
    var exact = false;
    if (instants.isNotEmpty) {
      if (instants.length > 1 ||
          days.isNotEmpty ||
          clocks.isNotEmpty ||
          parts.isNotEmpty) {
        return null;
      }
      at = instants.single;
    } else {
      if (days.length > 1 || parts.length > 1) return null;
      final part = parts.isEmpty ? null : parts.single;
      if (part == null &&
          clocks.any((clock) => clock.halfUnknown) &&
          !_morningCue()) {
        return null;
      }
      final day = days.isEmpty ? _today : days.single;
      var minutes = 9 * 60;
      if (clocks.isNotEmpty) {
        final times = {for (final clock in clocks) clock.resolve(part)};
        final time = times.length == 1 ? times.single : null;
        if (time == null) return null;
        minutes = time;
        exact = true;
      } else if (part == _DayPart.evening) {
        minutes = 18 * 60;
      } else if (days.isEmpty || part == null && day == _today) {
        return null; // "rano" or "dziś" alone names no time.
      } else if (part == _DayPart.afternoon) {
        minutes = 15 * 60;
      }
      // Calendar arithmetic, so a daylight-saving day keeps its clock.
      at = DateTime(day.year, day.month, day.day, minutes ~/ 60, minutes % 60);
    }
    if (!at.isAfter(sentAt)) return null;
    return MessageDate(
      at: at,
      exactTime: exact,
      deadline: deadline,
      start: tokens[first].start,
      end: tokens[last].end,
    );
  }

  bool _morningCue() {
    for (var i = sentenceStart; i < sentenceEnd; i++) {
      if (_morningCues.contains(w(i))) return true;
    }
    return false;
  }

  /// Whether something in the sentence may name another day than the one
  /// read. A time without any day means today only as part of a promise or a
  /// request, and then nothing in the whole message may name a day.
  bool _leavesDayUnread() {
    final assumed = days.isEmpty && instants.isEmpty;
    if (assumed && !promises() && !requests()) return true;
    final timed = clocks.isNotEmpty || assumed;
    final to = assumed ? tokens.length : sentenceEnd;
    for (var i = assumed ? 0 : sentenceStart; i < to; i++) {
      if (taken.contains(i)) continue;
      if (isNumber(i)) {
        // "Friday 28", "the 28 tomorrow".
        final beside =
            taken.contains(i - 1) ||
            taken.contains(i + 1) ||
            (w(i - 1) == ',' || w(i - 1) == 'the') && taken.contains(i - 2);
        if (_mayBeDate(i, timed || beside)) return true;
        continue;
      }
      if (isWord(i) && _mayNameDay(i)) return true;
      if (timed && _besideClock.contains(w(i))) return true;
      if (assumed &&
          i >= sentenceStart &&
          i < sentenceEnd &&
          (_besideToday.contains(w(i)) || w(i) == '\u0001') &&
          !(w(i + 1) == 'the' && taken.contains(i + 2))) {
        return true;
      }
    }
    return false;
  }

  /// A number no rule has read: "28/12" and "28th" always, any other that
  /// can be a day of the month beside a clock time.
  bool _mayBeDate(int i, bool timed) {
    if (glued(i)) {
      // "v2", "$15"; the rest of a chain was judged at its first number.
      if (isWord(i - 1) || '#@_+*'.contains(w(i - 1))) return false;
      if (_money.contains(w(i - 1))) return false;
      if (_chainSeparators.contains(w(i - 1)) &&
          glued(i - 1) &&
          isNumber(i - 2)) {
        return false;
      }
    }
    final end = _chainEnd(i);
    final suffix = w(end) == '-' ? end + 1 : end;
    if (glued(suffix) &&
        (_ordinals.contains(w(suffix)) ||
            const {'go', 'ego', 'tego', 'szego'}.contains(w(suffix)))) {
      return true;
    }
    final day = small(i);
    if (end > i + 1 && w(i + 1) == '/') return day > 0;
    if (!timed || _money.contains(w(end)) || _measures.contains(w(end))) {
      return false;
    }
    if (end == i + 1) {
      return day >= 1 && day <= 31 ||
          w(i).length == 4 && (w(i).startsWith('20') || w(i).startsWith('19'));
    }
    if (w(i + 1) == '.') {
      final month = small(i + 2);
      return day >= 1 && day <= 31 && month >= 1 && month <= 12;
    }
    return day >= 0;
  }

  bool _mayNameDay(int i) {
    final word = w(i);
    final before = w(i - 1);
    if (word == 'dzien' && w(i + 1) == 'dobry' ||
        word == 'dnia' && (before == 'milego' || before == 'dobrego') ||
        word == 'day' &&
            const {'good', 'nice', 'great', 'lovely'}.contains(before)) {
      return false;
    }
    final mark = word.indexOf("'");
    final base = mark < 0 ? word : word.substring(0, mark);
    return _unreadDays.contains(base) ||
        _englishDays.containsKey(base) ||
        _shortDays.containsKey(base) ||
        _polishShortDays.containsKey(base) ||
        _dayStem.hasMatch(base) ||
        _ordinalDay.hasMatch(base) ||
        (base == 'first' || base == 'second') && before == 'the' ||
        base != 'maja' && _isMonthWord(i) ||
        _mistypedDay(base);
  }

  static bool _mistypedDay(String word) {
    if (word.length < 4 || _notMistyped.contains(word)) return false;
    if (_tomorrowTypo.hasMatch(word)) return true;
    for (final day in _oftenMistyped) {
      if (_oneSlip(word, day)) return true;
    }
    return false;
  }

  /// One letter added, missing, wrong, or two swapped.
  static bool _oneSlip(String a, String b) {
    final shorter = a.length < b.length ? a.length : b.length;
    if (a.length + b.length > 2 * shorter + 1) return false;
    var start = 0;
    while (start < shorter && a[start] == b[start]) {
      start++;
    }
    var end = 0;
    while (end < shorter - start &&
        a[a.length - 1 - end] == b[b.length - 1 - end]) {
      end++;
    }
    final restA = a.length - start - end;
    final restB = b.length - start - end;
    return restA <= 1 && restB <= 1 ||
        restA == 2 &&
            restB == 2 &&
            a[start] == b[start + 1] &&
            a[start + 1] == b[start];
  }

  bool _endsSentence(int i) {
    final text = w(i);
    if (text == '\n' ||
        text == '!' ||
        text == '?' ||
        text == ';' ||
        text == '…') {
      return true;
    }
    if (text != '.') return false;
    if (const {'godz', 'ok', 'ul', 'np', 'tel', 'nr'}.contains(w(i - 1)) ||
        _polishShortDays.containsKey(w(i - 1)) && i + 1 < tokens.length ||
        _englishMonths.containsKey(w(i - 1)) && isNumber(i + 1)) {
      return false;
    }
    // "28.12", "28.12. o 15".
    return !isNumber(i - 1) ||
        i + 1 >= tokens.length ||
        !_lowerCase.hasMatch(original[tokens[i + 1].start]);
  }

  void _findSentence() {
    var i = first;
    while (i > 0 && !_endsSentence(i - 1)) {
      i--;
    }
    sentenceStart = i;
    i = first;
    while (i < tokens.length && !_endsSentence(i)) {
      i++;
    }
    sentenceEnd = i;
  }

  /// No past, habit, doubt or refusal around the date.
  bool _certain() {
    if (w(first - 1) == 'co') return false;
    for (var i = sentenceStart; i < sentenceEnd; i++) {
      final word = w(i);
      if (_past.contains(word) && (word != 'got' || w(i + 1) != 'it') ||
          word == 'instead' && w(i + 1) == 'of' ||
          word == 'ile' && w(i - 1) == 'o' ||
          _habits.contains(word) ||
          _uncertain.contains(word)) {
        return false;
      }
      if ((_polishPastEnding.hasMatch(word) ||
              _englishPastEnding.hasMatch(word) ||
              isWord(i) &&
                  _polishPastSpelled.hasMatch(
                    original.substring(tokens[i].start, tokens[i].end),
                  )) &&
          !_notPast.contains(word)) {
        return false;
      }
    }
    // A refusal counts within the clause of the date: "nie dzwoń jutro",
    // but "nie dzwoń do mnie, jutro oddzwonię".
    var from = first;
    while (from > sentenceStart && w(from - 1) != ',') {
      from--;
    }
    for (var i = from; i < sentenceEnd; i++) {
      if (i > last && w(i) == ',') break;
      if (_negated(i)) return false;
    }
    return true;
  }

  bool _negated(int i) {
    final next = w(i + 1);
    // Polish "no" means "well"; only a clearly English one refuses.
    if (w(i) == 'no') return _englishNo.contains(next);
    if (!_negations.contains(w(i)) || _harmlessNegation.contains(next)) {
      return false;
    }
    return next != 'ma' || w(i + 2) != 'sprawy' && w(i + 2) != 'problemu';
  }

  /// The writer promises something in the sentence of the date.
  bool promises() {
    for (var i = sentenceStart; i < sentenceEnd; i++) {
      final word = w(i);
      if (_promises.contains(word) && !_negated(i - 1)) return true;
      var j = 0;
      if (word == "i'll" || word == 'gonna') {
        j = i + 1;
      } else if (word == 'i' && w(i + 1) == 'will') {
        j = i + 2;
      } else if (word == 'going' &&
          w(i + 1) == 'to' &&
          (w(i - 1) == "i'm" || w(i - 1) == 'im' || w(i - 1) == 'am')) {
        j = i + 2;
      }
      if (j == 0) continue;
      // One adverb may stand between: "I'll definitely send".
      if (_promiseVerbs.contains(w(j)) ||
          !_negated(j) && _promiseVerbs.contains(w(j + 1))) {
        return true;
      }
    }
    return false;
  }

  /// The writer asks the reader for something in the sentence of the date.
  bool requests() {
    final question = w(sentenceEnd) == '?';
    for (var i = sentenceStart; i < sentenceEnd; i++) {
      final word = w(i);
      final next = w(i + 1);
      final before = w(i - 1);
      if (_requests.contains(word) && !_negated(i - 1)) return true;
      if ((word == 'daj' || word == 'dajcie') && next == 'znac') return true;
      if (_polishAsks.contains(word) && (question || before == 'czy')) {
        return true;
      }
      if ((word == 'can' || word == 'could' || word == 'would') &&
          next == 'you') {
        return true;
      }
      if ((word == "don't" || word == 'dont' || word == 'not') &&
          next == 'forget') {
        return true;
      }
      if (word == 'remember' && next == 'to' ||
          word == 'make' && next == 'sure' ||
          word == 'need' && next == 'you') {
        return true;
      }
      if (!_requestVerbs.contains(word)) continue;
      if (word == 'let') {
        if (next == 'me' && w(i + 2) == 'know') return true;
        continue;
      }
      if (before == 'please' ||
          before == 'pls' ||
          i == sentenceStart && _imperativeObjects.contains(next)) {
        return true;
      }
      if ((next == 'me' || next == 'us') &&
          !_notImperative.contains(before) &&
          !_negated(i - 1)) {
        return true;
      }
    }
    return false;
  }
}
