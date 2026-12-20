"""Align name and carrier words using the Idaho listening gate's scoring rules."""

import re
import unicodedata


def words(text):
    text = unicodedata.normalize("NFKD", text.casefold().replace("’", "'"))
    text = "".join(char for char in text if not unicodedata.combining(char))
    text = re.sub(r"\bon\s+to\b", "onto", text)
    return re.findall(r"[a-z0-9]+(?:'[a-z0-9]+)*", text)


def name_form(tokens):
    text = " ".join(tokens)
    equivalents = {
        r"eleven hundred|one thousand one hundred": "1100",
        "eight hundred": "800", "fourth": "4th", "eighteenth": "18th",
    }
    for spoken, written in equivalents.items():
        text = re.sub(rf"\b(?:{spoken})\b", written, text)
    abbreviations = {"rd": "road", "st": "street", "dr": "drive", "ln": "lane"}
    return "".join(abbreviations.get(word, word) for word in text.split()).replace("'", "")


def distance(reference, hypothesis):
    front = [(n, 0, 0, n) for n in range(len(hypothesis) + 1)]
    for i, expected in enumerate(reference, 1):
        current = [(i, 0, i, 0)]
        for j, heard in enumerate(hypothesis, 1):
            if expected == heard:
                current.append(front[j - 1])
                continue
            t, s, d, n = front[j - 1]
            substitution = (t + 1, s + 1, d, n)
            t, s, d, n = front[j]
            deletion = (t + 1, s, d + 1, n)
            t, s, d, n = current[j - 1]
            insertion = (t + 1, s, d, n + 1)
            current.append(min(substitution, deletion, insertion, key=lambda x: (x[0], x[2] + x[3], x[2])))
        front = current
    return front[-1]


def score(before, name, after, transcript):
    """Exclude the whole spoken name, including unchanged words around a word override."""
    prefix, expected_name, suffix = map(words, (before, name, after))
    hypothesis = words(transcript)
    carrier_words = len(prefix) + len(suffix)
    if not carrier_words:
        raise ValueError("carrier sentence is empty")
    name_key = name_form(expected_name)
    prefixes = [distance(prefix, hypothesis[:end]) for end in range(len(hypothesis) + 1)]
    suffixes = [distance(suffix, hypothesis[start:]) for start in range(len(hypothesis) + 1)]

    best = None
    for start, left in enumerate(prefixes):
        for end in range(start, len(hypothesis) + 1):
            heard_name = hypothesis[start:end]
            recognized = name_key == name_form(heard_name)
            right = suffixes[end]
            carrier_errors = left[0] + right[0]
            name_errors = 0 if recognized else distance(expected_name, heard_name)[0]
            rank = (carrier_errors + name_errors, not recognized, carrier_errors)
            if best is None or rank < best[0]:
                best = (rank, start, end, recognized, left, right)

    _, start, end, recognized, left, right = best
    errors, substitutions, deletions, insertions = [a + b for a, b in zip(left, right, strict=True)]
    return {
        "carrier_words": carrier_words,
        "carrier_errors": errors,
        "wer": errors / carrier_words,
        "pass": errors * 10 <= carrier_words,
        "substitutions": substitutions,
        "deletions": deletions,
        "insertions": insertions,
        "carrier": [
            {"expected": prefix, "recognized": hypothesis[:start], "errors": left[0]},
            {"expected": suffix, "recognized": hypothesis[end:], "errors": right[0]},
        ],
        "name": {"expected": name, "recognized": " ".join(hypothesis[start:end]), "match": recognized},
    }
