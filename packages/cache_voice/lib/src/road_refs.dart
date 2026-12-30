// Copyright (C) 2026 Happy Little LLC. Licensed under the GNU Affero General Public License, version 3 or (at your option)
// any later version.

/// Road numbers as the map writes them, in the words they are said in, so every navigation voice gets the same text before it
/// makes phonemes ("US 30" is the U.S. route, not the word "us"). These are machine-format references (a fixed set of
/// abbreviations followed by a number), not language: only the capital-letter forms followed by digits are changed, so the word
/// "us" in a sentence is never touched.
///
///   US 30, US-30      ->  U.S. 30
///   I-84, I 84        ->  Interstate 84
///   SR 55, SH-55      ->  State Highway 55
///   ID 55, ID-55      ->  Idaho 55
///   Hwy 20, HWY 20    ->  Highway 20
///   CR 12             ->  County Road 12
///
/// The expansion is idempotent. The voices say "U.S." as the letters U and S (see KokoroPhonemizer for the Kokoro voice).
///
/// A short all-capital name (2 to 5 capital letters, as a saved place "ISR") that is not a word is spelled out, as the dotted
/// letters the voices already say one by one ("ISR" -> "I.S.R."), not read as a word ("isser"). Whether it is a word is for
/// [isWord] to say (given the lowercase token; the big pronunciation lexicon of the Kokoro voice): "HOME", "WORK", "GYM" and "MOM"
/// are words and stay as typed. Without [isWord] (the lexicon is not on the phone yet) nothing is spelled and the token goes on to
/// the voice's own handling. The road references above are expanded first, so they keep their wording; the compass points and
/// AM/PM (see [_notSpelled]) are left as they are, and so are mixed-case words, lowercase words and all-capital words of 6 letters
/// or more.
String expandRoadRefs(String text, {bool Function(String lowercaseWord)? isWord}) {
  return text
      .replaceAllMapped(_us, (m) => 'U.S. ${m[1]}')
      .replaceAllMapped(_interstate, (m) => 'Interstate ${m[1]}')
      .replaceAllMapped(_state, (m) => 'State Highway ${m[1]}')
      .replaceAllMapped(_idaho, (m) => 'Idaho ${m[1]}')
      .replaceAllMapped(_highway, (m) => 'Highway ${m[1]}')
      .replaceAllMapped(_county, (m) => 'County Road ${m[1]}')
      .replaceAllMapped(_compass, (m) => _compassWords[m[0]]!)
      .replaceAllMapped(_stateAfterComma, (m) => '${m[0]!.split('').join('.')}.')
      .replaceAllMapped(_allCaps, (m) {
    final token = m[0]!;
    if (isWord == null || _notSpelled.contains(token) || isWord(token.toLowerCase())) return token;
    return '${token.split('').join('.')}.';
  });
}

/// A standalone NE, NW, SE or SW (a whole word: "4th St NE", "4th St, NE") is the compass point of an address and is said as the
/// word, so no voice reads it as "nee" or as letters. (The app words a maneuver's own compass direction itself, in lowercase, from
/// the core's field; this is for the text of a street name, in capitals as the map writes it.)
final RegExp _compass = RegExp(r'(?<![A-Za-z0-9.])(?:NE|NW|SE|SW)(?!\.?[A-Za-z0-9])');
const Map<String, String> _compassWords = {'NE': 'Northeast', 'NW': 'Northwest', 'SE': 'Southeast', 'SW': 'Southwest'};

/// A US state code (the 50 states and DC, except NE, which is read as the compass point above) right after a comma, as it ends an address-style place name ("Boise, ID", "Portland, OR"):
/// always spelled, even when the word list has the word ("id", "or"). A state code with a number after it is a road reference
/// ("ID 55") and was already expanded above; one with no comma before it ("Boise ID") is left to the rule below.
final RegExp _stateAfterComma = RegExp(
    r'(?<=, )(?:A[LKZR]|C[AOT]|D[CE]|FL|GA|HI|I[DLNA]|K[SY]|LA|M[EDAINSOT]|N[VHJMYCD]|O[HKR]|PA|RI|S[CD]|T[NX]|UT|V[AT]|W[AIVY])(?![A-Za-z0-9])');

/// 2 to 5 capital letters standing alone (not part of a longer word, a dotted initialism or a number).
final RegExp _allCaps = RegExp(r'(?<![A-Za-z0-9.])[A-Z]{2,5}(?![A-Za-z0-9])');

/// All-capital tokens other than names that keep the way they are already said: the compass points, and AM/PM of a clock time.
const Set<String> _notSpelled = {'NNE', 'NNW', 'SSE', 'SSW', 'ENE', 'ESE', 'WNW', 'WSW', 'AM', 'PM'};

final RegExp _idaho = RegExp(r'(?<![A-Za-z0-9.])ID(?:[ -]|(?=\d))(\d+)\b');
final RegExp _highway = RegExp(r'(?<![A-Za-z0-9.])(?:Hwy|HWY)\.?[ -]?(\d+)\b');
final RegExp _county = RegExp(r'(?<![A-Za-z0-9.])CR(?:[ -]|(?=\d))(\d+)\b');

final RegExp _us = RegExp(r'(?<![A-Za-z0-9.])US(?:[ -]|(?=\d))(\d+)\b');
final RegExp _interstate = RegExp(r'(?<![A-Za-z0-9.])I[ -](\d+)\b');
final RegExp _state = RegExp(r'(?<![A-Za-z0-9.])S[RH](?:[ -]|(?=\d))(\d+)\b');
