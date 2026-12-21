"""Select scoped, revision-bound Wikipedia and Wiktionary readings offline."""

import re

from corroboration import WIKI_HOSTS, wiki_reference
from generate import PHONE, digest, strict_json, valid_ipa
from ipa import RHOTIC_SCHWA, to_joe
from language_context import metadata
from prepare_idaho import name_key

LICENCE = "CC BY-SA 4.0"
LICENCE_URL = "https://creativecommons.org/licenses/by-sa/4.0/"
WIKI_NAMES = {"wikipedia": "Wikipedia", "wiktionary": "Wiktionary"}
RULE = "published-reading-wins"


def load_input(path, items_sha256, ledger_sha256=None):
    raw = path.read_bytes()
    document = strict_json(raw)
    if document["items_sha256"] != items_sha256:
        raise ValueError("published readings belong to a different feed")
    bound_ledger = document.get("ledger_sha256")
    if bound_ledger is not None and bound_ledger != ledger_sha256:
        raise ValueError("published readings belong to a different ledger")
    if not isinstance(document["records"], list):
        raise ValueError("published readings require a records array")
    return document["records"], digest(raw)


def read_vocabulary(path):
    raw = path.read_bytes()
    symbols = set()
    for line in raw.decode("utf-8").splitlines():
        phone, token_id = line.rsplit(" ", 1)
        if len(phone) != 1 or not token_id.isdecimal():
            raise ValueError("expected a Kokoro v1.0 character and token ID on each line")
        symbols.add(phone)
    if not {" ", "ə", "ˈ"}.issubset(symbols):
        raise ValueError("incomplete Kokoro v1.0 vocabulary")
    return symbols, digest(raw)


def choose_variant(variants):
    """Variants follow lead order; IPA and respelling of one variant share an entry."""
    if not variants:
        raise ValueError("published record has no transcriptions")
    for index, variant in enumerate(variants):
        if variant.get("local") is True:
            return variant, index, "explicitly local"
    return variants[0], 0, "first listed" if len(variants) > 1 else "only reading"


def kokoro_spelling(ipa):
    # Keep the rhotic NURSE vowel and any length mark without Joe's ɝ glyph.
    return re.sub(r"ɝ(ː?)", r"ɜ\1ɹ", ipa)


def voice_compatible(ipa, kokoro_symbols):
    return valid_ipa(ipa) and kokoro_symbols.issuperset(kokoro_spelling(ipa))


def pack_ipa(ipa, kokoro_symbols):
    if voice_compatible(ipa, kokoro_symbols):
        mapped = kokoro_spelling(ipa)
        if valid_ipa(mapped):
            return mapped
    return None


def mapped_reading(variant, kokoro_symbols):
    transcription = variant["transcription"]
    if not isinstance(transcription, str) or not transcription.strip():
        raise ValueError("published reading has an empty transcription")
    notation = variant["notation"]
    if notation == "respelling":
        # The evidence supplies a verified, literal mapping for a standalone
        # respelling. Check that every character is accounted for, including
        # stress casing and separators. Never infer phones from plain spelling.
        mapping = variant.get("mapping")
        if not mapping:
            return {"reason": variant.get("reason", "respelling does not determine the phonemes")}
        if (any(not isinstance(pair, list) or len(pair) != 2
                or not all(isinstance(value, str) for value in pair) or not pair[0]
                or (not pair[1] and pair[0] != "-") for pair in mapping)
                or "".join(group for group, _ in mapping) != transcription
                or not variant.get("mapping_reference")):
            return {"reason": "respelling mapping does not account for the source text"}
        ipa = "".join(phones for _, phones in mapping)
    elif notation == "ipa":
        ipa = transcription
        if (ipa.startswith("/") and ipa.endswith("/")) or (ipa.startswith("[") and ipa.endswith("]")):
            ipa = ipa[1:-1]
        if variant.get("spaces_are_syllable_breaks") is True:
            ipa = ipa.replace(" ", "")
    else:
        raise ValueError(f"unknown published notation {notation!r}")

    # Brackets and syllable separators are transcription notation. Retain
    # stresses, vowel length and word spaces. These substitutions are the
    # broad U.S. equivalents used for the Joe pack.
    ipa = to_joe(ipa.replace(".", "")).replace("ɒ", "ɑ").replace("ɛəɹ", "ɛɹ").replace("ɪəɹ", "ɪɹ")
    ipa = RHOTIC_SCHWA.sub(r"ɚ\1", ipa)
    # Rhotic NURSE needs a shared spelling: Kokoro lacks Joe's single ɝ glyph.
    ipa = kokoro_spelling(ipa)
    ipa = re.sub(r"ɜː(?!ɹ)", "ɜːɹ", ipa)
    unsupported = {
        voice: sorted(set(ipa) - symbols)
        for voice, symbols in (("Joe", PHONE | {" "}), ("Kokoro v1.0", kokoro_symbols))
        if not symbols.issuperset(ipa)
    }
    result = {"mapped_ipa": ipa}
    if unsupported:
        return result | {"unsupported_symbols": unsupported, "reason": "; ".join(
            f"{voice} lacks {', '.join(repr(symbol) for symbol in symbols)}"
            for voice, symbols in unsupported.items()
        )}
    if not valid_ipa(ipa):
        return result | {"reason": "Joe IPA has an empty or non-speech unit, or exceeds the byte limit"}
    return result


def own_place_region(item, record):
    region = record.get("place_region")
    if not isinstance(region, str) or not region:
        return False
    regions = item.get("regions") or item.get("admin", ())
    return name_key(region) in {name_key(value) for value in regions}


def select(records, items, coverage_cells, kokoro_symbols):
    """Resolve the source for each exact device key, cell and place scope."""
    by_slot = {}
    for record in records:
        source = record["source"]
        if source not in WIKI_HOSTS or record["licence"] != LICENCE:
            raise ValueError("published readings require a Wikipedia or Wiktionary CC BY-SA 4.0 source")
        reference = wiki_reference(record)
        item = items.get(record["id"])
        key = name_key(record["key"])
        if item is None or item["key"] != key:
            continue
        if source == "wiktionary" and not own_place_region(item, record):
            continue
        for pair in record["coverage"]:
            cell, scope = pair
            if (type(cell) is not int or scope != "place" or cell not in coverage_cells
                    or pair not in item["coverage"]):
                continue
            slot = (cell, scope, key)
            choices = by_slot.setdefault(slot, {})
            choices.setdefault(source, []).append((item, record, reference))

    manifest = {"rule": RULE, "stored": [], "held": []}
    for (cell, scope, key), choices in sorted(by_slot.items()):
        source = "wikipedia" if "wikipedia" in choices else "wiktionary"
        matches = sorted(choices[source], key=lambda match: (match[2]["page_title"], match[2]["revision_id"]))
        item, record, reference = matches[0]
        variant, index, variant_rule = choose_variant(record["variants"])
        result = mapped_reading(variant, kokoro_symbols)
        entry = reference | {
            "id": item["id"], "name": item["target"], "key": key, "cell": cell, "scope": scope,
            "source": WIKI_NAMES[source], "source_scope": record["source_scope"],
            "licence_url": LICENCE_URL, "selection_rule": RULE, "variant_rule": variant_rule,
            "variant_index": index, "original_transcription": variant["transcription"],
            "notation": variant["notation"],
        } | result | metadata(item)
        for field in ("source_markup", "respelling", "respelling_markup", "language"):
            if field in variant:
                entry[field] = variant[field]
        if "mapping" in variant:
            entry.update(mapping=variant["mapping"], mapping_reference=variant.get("mapping_reference"))
        if len(matches) > 1:
            alternatives = [
                reference | mapped_reading(choose_variant(record["variants"])[0], kokoro_symbols)
                for _, record, reference in matches
            ]
            if any("reason" in candidate or candidate.get("mapped_ipa") != result.get("mapped_ipa")
                   for candidate in alternatives):
                entry.update(reason="conflicting published readings for this place slot", alternatives=alternatives)
            else:
                entry["matching_revisions"] = [reference for _, _, reference in matches[1:]]
        manifest["held" if "reason" in entry else "stored"].append(entry)
    return manifest


def credits(manifest):
    lines = [
        "# Voice name pronunciation credits", "",
        "Cache converts the cited transcriptions and respellings to the voice pack’s IPA notation.",
        f"The adapted pronunciations below are available under [{LICENCE}]({LICENCE_URL}).", "",
    ]
    credited = set()
    for entry in sorted(manifest["stored"], key=lambda row: (row["name"], row["revision_id"])):
        identity = entry["name"], entry["source"], entry["revision_id"]
        if identity in credited:
            continue
        credited.add(identity)
        lines.append(
            f"- **{entry['name']}** — pronunciation derived from {entry['source']} contributors "
            f"for [{entry['page_title']}]({entry['revision_url']}) "
            f"([contributors and history]({entry['history_url']})), "
            f"[{LICENCE}]({LICENCE_URL})."
        )
    return "\n".join(lines) + "\n"
