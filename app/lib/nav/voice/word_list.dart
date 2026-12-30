import 'package:flutter/services.dart' show rootBundle;

/// The asset of cache_voice that holds the official Kokoro US English lexicon (`lexicon-us-en.txt`, the same pinned bytes the Kokoro
/// download uses: see kKokoroVoice), bundled so the words are on the phone whether or not the Kokoro voice is downloaded, on
/// Android and on iPhone.
const String kBundledLexiconAsset = 'packages/cache_voice/assets/kokoro/lexicon-us-en.txt';

/// Its licence (Apache-2.0), kept with it and listed with the app's licences.
const String kBundledLexiconLicenceAsset = 'packages/cache_voice/assets/kokoro/LICENSE';

Future<Set<String>?>? _words;

/// The words of the bundled lexicon (lowercase; their pronunciations are not kept). Read once, on first use; null when it cannot be
/// read (the token is then left as it is).
Future<Set<String>?> bundledWords([Future<String> Function()? load]) => _words ??= _read(load ?? () => rootBundle.loadString(kBundledLexiconAsset));

/// Forgets what was read (for tests).
void resetBundledWords() => _words = null;

Future<Set<String>?> _read(Future<String> Function() load) async {
  try {
    final words = <String>{};
    for (final line in (await load()).split('\n')) {
      final at = line.indexOf(' ');
      if (at > 0) words.add(line.substring(0, at).toLowerCase());
    }
    return words.isEmpty ? null : words;
  } catch (_) {
    return null;
  }
}

/// A word check over the bundled lexicon for [expandRoadRefs], or null when it cannot be read.
Future<bool Function(String)?> bundledWordCheck() async {
  final words = await bundledWords();
  return words?.contains;
}
