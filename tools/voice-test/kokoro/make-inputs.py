"""Port of the December 19 gated make-overlays.py Kokoro path."""
import json
from pathlib import Path
import re
import string
import sys

VOWELS = "AIOWYaeiouæɐɑɒɔəɚɛɜɝɪʊʌʏøœɨɯᵻ"
ONSET = re.compile(r"([ˈˌ])([^\sˈˌ" + VOWELS + r"]+)(?=[" + VOWELS + r"])")
ORDER = ("kuna", "overland", "emerald-meridian", "eagle", "idaho-city",
         "east-1100-south", "oneida", "pocatello")


def spelling(number):
    letters = string.ascii_lowercase
    assert 0 <= number < 26**3
    return "".join(letters[(number // 26**index) % 26] for index in (2, 1, 0))


def clean_stress(phones):
    return ONSET.sub(r"\2\1", phones)


def misaki_us(phones):
    # The upstream eSpeak fallback uses tied IPA. Cache stores untied IPA.
    pairs = {
        "aɪ": "I", "aʊ": "W", "eɪ": "A", "oʊ": "O", "ɔɪ": "Y",
        "dʒ": "ʤ", "tʃ": "ʧ", "ɜːɹ": "ɜɹ", "ɜː": "ɜɹ", "ɝ": "ɜɹ",
        "ɚ": "əɹ", "r": "ɹ", "ɐ": "ə", "ɪə": "iə", "ɾ": "T", "ː": "",
    }
    for pair, equivalent in pairs.items():
        phones = phones.replace(pair, equivalent)
    return phones


def carrier_ing(word, lexicon):
    """Misaki stem_ing silent-e candidate and normal, non-/t/ suffix."""
    if not word.endswith("ing") or len(word) < 5:
        return None
    for stem in (word[:-3] + "e", word[:-3]):
        phones = lexicon.get(stem)
        if phones and phones[-1] != "t":
            return phones + ["ɪ", "ŋ"]
    return None


def token_ids(path):
    # Sherpa represents the literal space token by a line containing only its ID.
    ids = {}
    for line in path.read_text().splitlines():
        fields = line.split()
        if fields:
            ids[fields[0] if len(fields) > 1 else " "] = int(fields[-1])
    return ids


def piper_phones(ipa, vocabulary):
    for index, pair in enumerate(("aɪ", "aʊ", "ɔɪ", "eɪ", "oʊ"), 0xe0a1):
        ipa = ipa.replace(pair, chr(index))
    assert all(symbol in vocabulary for symbol in ipa), (ipa, set(ipa) - vocabulary)
    return ipa


def combine_passage(rows):
    # The original 90-word text is absent from the retained November receipt.
    # Concatenate the audited prompts so every name and Joe sentence has known IPA.
    sequence = rows * 2
    by_id = {row["id"]: row for row in rows}
    sequence += [by_id[key] for key in ("overland", "emerald-meridian", "kuna")]
    text = ""
    names = []
    for row in sequence:
        offset = len(text)
        names.extend({**span, "start": span["start"] + offset, "end": span["end"] + offset}
                     for span in row["names"])
        text += row["text"] + " "
    assert len(text.split()) == 90
    return {"id": "passage-90", "text": text.rstrip(), "names": names,
            "joe_sentences": [row["ipa"] for row in sequence]}


def make_overlay(rows, kokoro, original_path):
    ids = token_ids(kokoro / "tokens.txt")
    original = original_path.read_text()
    lexicon = {}
    for line in original.splitlines():
        if " || " in line:
            word, phones = line.split(" || ", 1)
            lexicon[word] = phones.split()
        elif line.strip():
            word, *phones = line.split()
            lexicon[word] = phones

    added = {}
    for row in rows:
        carrier = row["text"]
        for span in reversed(row["names"]):
            assert carrier[span["start"]:span["end"]] == span["name"], span
            carrier = carrier[:span["start"]] + " " + carrier[span["end"]:]
        for word in re.findall(r"[a-z]+(?:'[a-z]+)*", carrier.lower()):
            if word not in lexicon:
                phones = carrier_ing(word, lexicon)
                if phones:
                    assert all(symbol in ids for symbol in phones), (word, phones)
                    added[word] = phones

    entries = dict(added)
    inputs = {}
    number = 0
    for row in rows:
        text = row["text"]
        # Inputs are ASCII text, so these offsets also index Android UTF-16.
        assert text.isascii(), text
        audit = []
        for span in reversed(row["names"]):
            phones = misaki_us(clean_stress(span["ipa"]))
            replacements = []
            for part in phones.split():
                assert all(symbol in ids for symbol in part), (row["id"], part, span)
                key = "zzcachex" + spelling(number)
                number += 1
                assert key not in lexicon and key not in entries
                entries[key] = list(part)
                replacements.append(key)
            assert replacements
            text = text[:span["start"]] + " ".join(replacements) + text[span["end"]:]
            audit.append({**span, "native_tokens": phones, "lexicon_entries": replacements,
                          "token_ids_by_word": [[ids[symbol] for symbol in part]
                                                for part in phones.split()]})
        # The fixed digits fixture spells out its carrier quantity before the
        # native lexicon sees it. The street number is inside the audited name.
        for span in reversed(row.get("english_numbers", [])):
            assert row["text"][span["start"]:span["end"]] == span["digits"], span
            assert all(span["end"] <= name["start"] for name in row["names"]), span
            for word in span["spoken"].split():
                # The legacy English lexicon groups some adjacent IPA symbols.
                assert word in lexicon and all(
                    symbol in ids or all(char in ids for char in symbol) for symbol in lexicon[word]
                ), word
            text = text[:span["start"]] + span["spoken"] + text[span["end"]:]
        inputs[row["id"]] = {"text": text, "overrides": list(reversed(audit))}

    # Keep the complete stock lexicon plus the same additions as the gate.
    with (kokoro / "lexicon.txt").open("w") as file:
        file.write(original)
        if not original.endswith("\n"):
            file.write("\n")
        for word, phones in entries.items():
            file.write(word + " || " + " ".join(phones) + "\n")
    return inputs, added


def main():
    models, v1_lexicon, legacy_lexicon = map(Path, sys.argv[1:])
    phrases = json.loads(Path(__file__).with_name("phrases.json").read_text())
    by_id = {row["id"]: row for row in phrases}
    rows = [by_id[key] for key in ORDER]
    rows += [by_id["digits"], combine_passage(rows)]
    v1, v1_carrier = make_overlay(rows, models / "kokoro-v1", v1_lexicon)
    legacy, legacy_carrier = make_overlay(rows, models / "kokoro", legacy_lexicon)
    piper = token_ids(models / "joe/tokens.txt")
    fixtures = {}
    for row in rows:
        key = row["id"]
        sentences = row["joe_sentences"] if "joe_sentences" in row else [row["ipa"]]
        fixtures[key] = {
            "text": row["text"], "english_numbers": row.get("english_numbers", []),
            "kokoro_v1": v1[key], "kokoro_v019": legacy[key],
            "joe_sentences": [piper_phones(ipa, piper.keys()) for ipa in sentences],
        }
    (models / "fixtures.json").write_text(json.dumps({
        "carrier_additions": {"kokoro_v1": v1_carrier, "kokoro_v019": legacy_carrier},
        "phrases": fixtures,
    }, ensure_ascii=False, indent=2) + "\n")


if __name__ == "__main__":
    main()
