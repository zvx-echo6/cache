"""Read place and pronunciation markup from a pinned Wikimedia revision."""

import html
import json
import math
import re
import unicodedata
from pathlib import Path

from prepare_idaho import name_key

IPAC_PATH = Path(__file__).with_name("ipac-en.json")
IPAC = json.loads(IPAC_PATH.read_bytes())["tokens"]
LANGUAGES = {"en": "English", "es": "Spanish", "fr": "French"}
IPA_TEMPLATES = {"ipa", "ipa-en", "ipa-endia", "ipa-all", "ipalink", "ipa link", "ipa-es", "ipa-fr"}
RESPELL_TEMPLATES = {"respell", "pronunciation respelling", "respelling", "pron-en", "enpr"}
IPAC_FLAGS = {"local", "us", "uk", "lang", "uslang", "uklang", "ipa", "also", "alsolang",
              "pron", "pronounced", "and", "or"}
DELIMITED = re.compile(r"/([^/\n]+?)/|\[([^\]\n]+?)\]")
HEADING = re.compile(r"(?m)^(={2,6})[ \t]*([^=\n]+?)[ \t]*\1[ \t]*$")
BOLD = re.compile(r"'''([^\n]+?)'''")
FOREIGN_SUBJECT = re.compile(r"^(list of|history of|geography of|category:|template:)\b", re.I)
PLACE_KIND = re.compile(
    r"\b(?:city|town|village|municipality|settlement|community|locality|borough|"
    r"neighbou?rhood|suburb|census.designated place|populated place|township|"
    r"municipal district|city district|capital|parish|county|state|province)\b", re.I,
)
COPULA = re.compile(r"\b(?:is|are|was|were)\b", re.I)
NON_PLACE_CLAUSE = re.compile(r"\b(?:about|for|from|in|of|on|after)\b", re.I)
LOCAL = re.compile(r"\b(?:locally?|local pronunciation)\b", re.I)
IGNORED_MARKUP = re.compile(
    r"<!--.*?-->|<ref\b[^>]*?/\s*>|<ref\b[^>]*>.*?</ref\s*>|"
    r"<(?:gallery|templatestyles|nowiki)\b[^>]*>.*?</(?:gallery|templatestyles|nowiki)\s*>",
    re.S | re.I,
)


def templates(source):
    """Yield template fields without splitting pipes of nested markup."""
    stack = []
    for match in re.finditer(r"\{\{|\}\}|\[\[|\]\]|\|", source):
        token = match[0]
        if token in ("{{", "[["):
            stack.append((token, match.start(), []))
        elif token == "|" and stack and stack[-1][0] == "{{":
            stack[-1][2].append(match.start())
        elif stack and (stack[-1][0], token) in (("{{", "}}"), ("[[", "]]")):
            opener, start, pipes = stack.pop()
            if opener == "{{":
                bounds = zip([start + 1, *pipes], [*pipes, match.start()])
                name, *args = (source[left + 1:right].strip() for left, right in bounds)
                yield start, match.end(), name.casefold().replace("_", " "), args


def arguments(fields):
    positional = {}
    named = {}
    index = 1
    for field in fields:
        name, marker, value = field.partition("=")
        if marker and re.fullmatch(r"[\w -]+", name.strip()):
            name, value = name.strip(), value.strip()
            if name.isascii() and name.isdecimal():
                if 1 <= int(name) <= 100:
                    positional[int(name)] = value
            else:
                named[name.lower()] = value
        else:
            positional[index] = field.strip()
            index += 1
    return [positional.get(i, "") for i in range(1, max(positional, default=0) + 1)], named


def plain_text(source):
    spans = sorted((start, end) for start, end, _, _ in templates(source))
    parts = []
    offset = 0
    for start, end in spans:
        if start >= offset:
            parts.append(source[offset:start])
            offset = end
    parts.append(source[offset:])
    source = re.sub(r"\[\[(?:File|Image|Category):.*?\]\]", "", "".join(parts), flags=re.I)
    return html.unescape(re.sub(r"\[\[(?:[^\]|]+\|)?([^\]]+)\]\]", r"\1", source))


def area_key(area):
    chars = unicodedata.normalize("NFKD", area.casefold())
    return " ".join(re.findall(r"\w+", "".join(char for char in chars if not unicodedata.combining(char))))


def in_area(text, area):
    key = area_key(area)
    return bool(key and re.search(r"(?<!\w)" + re.escape(key) + r"(?!\w)", area_key(text)))


def own_area(text, area, others):
    for other in others:
        if area_key(other) != area_key(area) and in_area(other, area):
            text = re.sub(r"(?<!\w)" + re.escape(area_key(other)) + r"(?!\w)", " ", area_key(text))
    return in_area(text, area)


def reading_variants(source, allowed, *, default_language="en"):
    variants = []
    previous_end = 0

    def add(notation, text, markup, language, local, **extra):
        if text.strip() and language in allowed:
            variants.append(dict(notation=notation, transcription=text.strip(), local=local,
                                 source_markup=markup, language=language, **extra))

    trimmed = IGNORED_MARKUP.sub("", source)
    for start, end, name, fields in sorted(templates(trimmed)):
        if name not in IPA_TEMPLATES | RESPELL_TEMPLATES | {"ipac-en", "audio-ipa"}:
            continue
        if start < previous_end:
            continue
        parts, named = arguments(fields)
        local_prefix = trimmed[max(previous_end, start - 42):start]
        local = bool(LOCAL.search(local_prefix))
        raw = trimmed[start:end]
        gap = trimmed[previous_end:start]
        previous_end = end
        if name == "ipac-en":
            local |= any(part.casefold() == "local" for part in parts)
            unknown = [part for part in parts if part and part not in IPAC and part.casefold() not in IPAC_FLAGS]
            if unknown:
                add("respelling", " ".join(parts), raw, "en", local,
                    reason="unrecognized IPAc-en tokens: " + ", ".join(unknown))
            else:
                add("ipa", "".join(IPAC.get(part, "") for part in parts), raw, "en", local)
            continue
        language = named.get("lang", name.removeprefix("ipa-") if name in ("ipa-es", "ipa-fr")
                             else default_language)
        if parts and name not in RESPELL_TEMPLATES and re.fullmatch(r"[a-z]{2,3}(?:-[a-zA-Z]+)*", parts[0]):
            language, parts = parts[0], parts[1:]
        language = language.split("-", 1)[0]
        local |= any(LOCAL.search(value) for key, value in named.items()
                     if re.fullmatch(r"(?:a|q|qq|qual|accent)\d*", key))
        if name in RESPELL_TEMPLATES:
            written = "-".join(parts).replace("-_-", " ").replace("_", " ").strip()
            if (written and not gap.strip() and variants and variants[-1]["notation"] == "ipa"
                    and "respelling" not in variants[-1]):
                variants[-1].update(respelling=written, respelling_markup=raw)
            else:
                add("respelling", written, raw, language, local)
            continue
        if name == "audio-ipa":
            parts = parts[1:]
        for part in parts:
            readings = [left or right for left, right in DELIMITED.findall(part)]
            if not readings and any(ord(char) > 127 for char in part) and re.fullmatch(r"[\w ˈˌː.̩͜͡]+", part):
                readings = [part]
            for reading in readings:
                add("ipa", reading, raw, language, local)
    if not variants:
        wording = re.search(r"(?i)\bpronounced\s+(''([^'\n]+)''|/([^/\n]+)/)", trimmed)
        if wording:
            add("ipa" if wording[3] else "respelling", wording[3] or wording[2], wording[0],
                default_language, bool(LOCAL.search(trimmed[max(0, wording.start() - 20):wording.start()])))
    return variants


def lead_subject(source):
    lead = HEADING.split(IGNORED_MARKUP.sub("", source), maxsplit=1)[0]
    spans = [(start, end) for start, end, _, _ in templates(lead)]
    for match in BOLD.finditer(lead):
        if any(start <= match.start() < end for start, end in spans):
            continue
        paragraph = lead[match.start():].split("\n\n", 1)[0]
        sentence = re.split(r"\.\s+(?=[A-Z])", plain_text(paragraph), maxsplit=1)[0]
        return paragraph, sentence, [name_key(alias) for alias in BOLD.findall(sentence)]
    return "", "", []


def coordinate_cell(lat, lon):
    if (type(lat) in (int, float) and type(lon) in (int, float)
            and math.isfinite(lat) and math.isfinite(lon)
            and -90 <= lat < 90 and -180 <= lon < 180):
        return (math.floor(lat) + 90) * 360 + math.floor(lon) + 180
    return None


def coord_template(source):
    def angle(parts):
        return sum(float(value) / 60 ** index for index, value in enumerate(parts[:-1])) * (
            1 if parts[-1] in ("N", "E") else -1
        )

    candidates = []
    for start, _, template, fields in templates(source):
        if template not in ("coord", "coordinates"):
            continue
        parts, named = arguments(fields)
        title = "title" in named.get("display", "").split(",")
        infobox = re.search(r"\|\s*coordinates\s*=\s*$", source[max(0, start - 60):start], re.I)
        if not title and not infobox:
            continue
        try:
            cut = next((i for i, value in enumerate(parts[:4]) if value in ("N", "S")), None)
            if cut is None:
                lat, lon = map(float, parts[:2])
            else:
                lat = angle(parts[:cut + 1])
                lon = angle(parts[cut + 1:2 * cut + 2])
        except (TypeError, ValueError, IndexError):
            continue
        cell = coordinate_cell(lat, lon)
        if cell is not None:
            candidates.append((not title, start, cell))
    return min(candidates)[2] if candidates else None


def article_cell(page, country):
    coordinates = page.get("coordinates", ())
    if coordinates:
        point = next((point for point in coordinates if "primary" in point), None)
        if point is None and len(coordinates) != 1:
            return None
        point = point or coordinates[0]
        if point.get("globe", "earth") != "earth":
            return None
        expected = {"US": "US", "Canada": "CA", "Mexico": "MX"}.get(country)
        actual = point.get("country")
        if expected and isinstance(actual, str) and re.fullmatch("[A-Z]{2}", actual) and expected != actual:
            return None
        return coordinate_cell(point.get("lat"), point.get("lon"))
    return coord_template(page["wikitext"])


def wikipedia_reading(place, page):
    title = page["title"]
    if page.get("section_redirect") or page.get("disambiguation") or FOREIGN_SUBJECT.search(title):
        return None
    base = re.split(r",\s+|\s+\(", title, maxsplit=1)[0]
    intro, sentence, aliases = lead_subject(page["wikitext"])
    if name_key(base) != place.key and place.key not in aliases:
        return None
    subject = BOLD.search(sentence)
    predicate = COPULA.search(sentence, subject.end()) if subject else None
    descriptor = sentence[predicate.end():] if predicate else ""
    if not PLACE_KIND.search(NON_PLACE_CLAUSE.split(descriptor, maxsplit=1)[0]):
        return None
    qualifier = title[len(base):].strip(", ()")
    area = place.admin[-1]
    qualified = own_area(qualifier, area, place.other_areas)
    if qualifier and not qualified and any(in_area(qualifier, other) for other in place.other_areas):
        return None
    primary_clause = re.split(r"\b(?:named (?:after|for)|formerly known as)\b", sentence, maxsplit=1,
                              flags=re.I)[0]
    subject_area = own_area(primary_clause, area, place.other_areas)
    conflicting_area = any(in_area(primary_clause, other) for other in place.other_areas)
    if not subject_area and (conflicting_area or not qualified):
        return None
    cell = article_cell(page, place.admin[0])
    if cell not in place.cells:
        return None
    bold = BOLD.search(intro)
    copula = COPULA.search(intro, bold.end()) if bold else None
    pronunciation = intro[:copula.start()] if copula else intro[:420]
    variants = reading_variants(pronunciation, place.languages | {"en"})
    if not variants:
        for _, _, template, fields in templates(page["wikitext"]):
            if template.startswith("infobox "):
                _, named = arguments(fields)
                for field in ("pronunciation", "phonetic_spelling"):
                    if named.get(field):
                        variants.extend(reading_variants(named[field], place.languages | {"en"}))
    return cell, variants


def named_sections(text, parent_level):
    """Yield each section heading, direct text, and subtree within the parent."""
    headings = [(index, match) for index, match in enumerate(HEADING.finditer(text))]
    for index, heading in headings:
        level = len(heading[1])
        if level <= parent_level:
            continue
        until_next = headings[index + 1][1].start() if index + 1 < len(headings) else len(text)
        subtree_end = next((child.start() for _, child in headings[index + 1:]
                            if len(child[1]) <= level), len(text))
        yield heading[2].strip(), level, text[heading.end():until_next], text[heading.end():subtree_end]


def geographic_definition(line, area, language):
    for _, _, template, fields in templates(line):
        if template != "place":
            continue
        parts, _ = arguments(fields)
        if parts and parts[0] == language and any(PLACE_KIND.search(part) for part in parts[1:]):
            if any(area_key(part.split("/", 1)[-1]) == area_key(area) for part in parts[1:]):
                return True
    visible = plain_text(line).strip()
    kind, sep, location = visible.partition(" in ")
    return bool(sep and PLACE_KIND.search(kind) and in_area(location, area))


def wiktionary_reading(place, page):
    if page.get("section_redirect") or name_key(page["title"]) != place.key:
        return []
    accepted = []
    for heading, level, _, section in named_sections(IGNORED_MARKUP.sub("", page["wikitext"]), 1):
        if level != 2:
            continue
        lang = next((code for code in sorted(place.languages) if LANGUAGES[code] == heading), None)
        if lang is None:
            continue
        groups = [body for title, depth, _, body in named_sections(section, 2)
                  if depth == 3 and re.fullmatch(r"Etymology \d+", title)]
        for group in groups or [section]:
            headings = list(named_sections(group, 2))
            definitions = [line for title, _, direct, _ in headings if title == "Proper noun"
                           for line in direct.splitlines() if re.match(r"^#\s+", line)]
            if (not definitions
                    or not all(geographic_definition(line, place.admin[-1], lang) for line in definitions)):
                continue
            pronunciation = "\n".join(direct for title, _, direct, _ in headings if title == "Pronunciation")
            accepted.extend(reading_variants(pronunciation, {lang}, default_language=lang))
    return accepted
