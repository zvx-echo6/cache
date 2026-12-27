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
String expandRoadRefs(String text) {
  return text
      .replaceAllMapped(_us, (m) => 'U.S. ${m[1]}')
      .replaceAllMapped(_interstate, (m) => 'Interstate ${m[1]}')
      .replaceAllMapped(_state, (m) => 'State Highway ${m[1]}')
      .replaceAllMapped(_idaho, (m) => 'Idaho ${m[1]}')
      .replaceAllMapped(_highway, (m) => 'Highway ${m[1]}')
      .replaceAllMapped(_county, (m) => 'County Road ${m[1]}');
}

final RegExp _idaho = RegExp(r'(?<![A-Za-z0-9.])ID(?:[ -]|(?=\d))(\d+)\b');
final RegExp _highway = RegExp(r'(?<![A-Za-z0-9.])(?:Hwy|HWY)\.?[ -]?(\d+)\b');
final RegExp _county = RegExp(r'(?<![A-Za-z0-9.])CR(?:[ -]|(?=\d))(\d+)\b');

final RegExp _us = RegExp(r'(?<![A-Za-z0-9.])US(?:[ -]|(?=\d))(\d+)\b');
final RegExp _interstate = RegExp(r'(?<![A-Za-z0-9.])I[ -](\d+)\b');
final RegExp _state = RegExp(r'(?<![A-Za-z0-9.])S[RH](?:[ -]|(?=\d))(\d+)\b');
