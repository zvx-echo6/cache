"""Comparison of broad English IPA for the Idaho Joe voice job."""

import re
import unicodedata

# In broad English transcriptions ASCII r denotes /ɹ/. Keep flaps, vowel
# rhoticity, length, diacritics and differences in the actual phone sequence.
GLYPHS = str.maketrans({"r": "ɹ", "g": "ɡ", "ʧ": "tʃ", "ʤ": "dʒ"})
VOWELS = frozenset("iyɨʉɯuɪʏʊeøɘɵɤoɛœɜɞʌɔæɐaɶɑɒəɚɝᵻ")
STRESS = frozenset("ˈˌ")
TIED_JOE_PHONES = re.compile(r"t[͜͡]ʃ|d[͜͡]ʒ|a[͜͡][ɪʊ]|[eɔ][͜͡]ɪ|o[͜͡]ʊ")
TIE_BARS = str.maketrans("", "", "͜͡")
PROSODY_MARKS = str.maketrans("", "", "ˈˌːˑ")
RHOTIC_SCHWA = re.compile(r"ə(ː?)ɹ(?![ˈˌ]*[" + "".join(sorted(VOWELS)) + "])")


def to_joe(ipa):
    """Use Joe's phone symbols while retaining stress, length, and word breaks."""
    ipa = unicodedata.normalize("NFD", ipa).translate(GLYPHS)
    return TIED_JOE_PHONES.sub(lambda match: match[0].translate(TIE_BARS), ipa)


def canonical(ipa):
    """Return each word's phones and stress marks anchored to their nuclei.

    Stress before an onset and stress directly before the same vowel are
    different placements of the same notation. Preserve which nucleus carries
    primary or secondary stress, any unattached mark, and spoken word breaks.
    The result is solely for comparison.
    """
    if ipa is None:
        return None
    ipa = to_joe(ipa)
    words = []
    for word in ipa.split():
        phones = []
        marks = []
        for symbol in word.replace(".", ""):
            if symbol in STRESS:
                marks.append((len(phones), symbol))
            else:
                phones.append(symbol)
        nuclei = [
            index for index, phone in enumerate(phones)
            if phone in VOWELS or (index + 1 < len(phones) and phones[index + 1] == "̩")
        ]
        stress = []
        for offset, symbol in marks:
            nucleus = next((index for index in nuclei if index >= offset), None)
            # Keep unattached marks at their original offset and distinguish
            # them from stress attached to a nucleus.
            stress.append((nucleus is not None, offset if nucleus is None else nucleus, symbol))
        words.append(("".join(phones), tuple(stress)))
    return tuple(words)


def corroboration_phones(ipa):
    """Compare broad US segments in audited external readings.

    External notation can use spaces as syllable breaks, and can omit stress
    or length. Preserve those features in the selected model IPA for storage.
    Blind-model agreement still uses canonical() directly.
    """
    ipa = "".join(to_joe(ipa).split()).replace("‿", "").strip("/[]")
    ipa = ipa.replace("ɒ", "ɑ").replace("ɛəɹ", "ɛɹ").replace("ɪəɹ", "ɪɹ")
    ipa = RHOTIC_SCHWA.sub(r"ɚ\1", ipa)
    ipa = re.sub(r"ɜ(ː?)ɹ?", r"ɝ\1", ipa)
    return tuple(phones.translate(PROSODY_MARKS) for phones, _ in canonical(ipa))
