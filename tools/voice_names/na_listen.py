#!/usr/bin/env python3
"""Sample and score a completed run offline on the Sherman voice toolchain."""

import argparse
import gzip
import hashlib
import html
import json
import re
import subprocess
import sys
from collections import Counter, defaultdict
from pathlib import Path

from ipa import canonical
from language_context import LANGUAGES, flags_for, validate
from listen_score import score
from na_feed import NA_FEED_NAME
from prepare_idaho import name_key

HERE = Path(__file__).resolve().parent
VOICE = HERE.parents[1] / "packages" / "cache_voice"
SEED = 20261220
VOICES = {"joe": "Joe", "kokoro": "Kokoro v1.0 af_heart"}
ARMS = ("baseline", "candidate")
CARRIERS = {
    "place": ("Follow the signs for ", " and stay in the right lane."),
    "road": ("Turn right onto ", " and stay in the right lane ahead."),
}


def json_lines(path):
    open_text = gzip.open if path.suffix == ".gz" else Path.open
    with open_text(path, "rt", encoding="utf-8") as stream:
        yield from (json.loads(line) for line in stream if line.strip())


def save(path, value):
    path.write_text(json.dumps(value, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def pack_decisions(pack, feed):
    report = json.loads((pack / "pack-verification.json").read_bytes())
    decisions = pack / "pack-decisions.jsonl"
    if (report.get("items_sha256") != digest(feed) or report.get("pack_decisions_sha256") != digest(decisions)
            or type(report.get("shipping")) is not bool):
        raise ValueError("the listening pack, feed and scoped decisions do not match")
    return decisions, report["shipping"]


def seeded(seed, *parts):
    return hashlib.sha256(json.dumps([seed, *parts], ensure_ascii=False).encode()).hexdigest()


def utf16_length(text):
    return len(text.encode("utf-16-le")) // 2


def name_span(item, label):
    if item["unit"] == "phrase":
        return (0, len(label)) if name_key(label) == item["key"] else None
    spans = [match.span() for match in re.finditer(r"\S+", label) if name_key(match[0]) == item["key"]]
    return spans[0] if len(spans) == 1 else None


def is_priority(lang, region):
    return (lang == "es" and region.startswith("mx-")) or (lang == "fr" and region == "ca-quebec")


def indexed_decisions(rows, items):
    choices = defaultdict(dict)
    for row in rows:
        item = items.get(row["id"])
        if item is None or any(item[field] != row[field] for field in ("key", "unit", "target", "baseline")):
            raise ValueError(f"decisions and feed disagree for {row['id']}")
        if not flags_for(item):
            continue
        for field in ("language_flags", "language_by_country"):
            if field in row and row[field] != item.get(field):
                raise ValueError(f"language metadata disagrees for {row['id']}")
        if row["status"] not in ("candidate", "protected", "keep_joe"):
            continue
        ipa = row.get("ipa")
        if row["status"] != "keep_joe" and not ipa:
            raise ValueError(f"missing stored IPA for {row['id']}")
        path = ("published" if row.get("published") else row["source"]) if ipa else "baseline"
        coverage = item["coverage"]
        if path == "osm":
            # The feed binds tagged spellings to their own witnessed slots.
            # A model or published decision cannot borrow those slots.
            if not item.get("map_ipa") or canonical(ipa) != canonical(item["map_ipa"]):
                raise ValueError(f"map reading differs from the feed for {row['id']}")
            coverage = item["map_coverage"]
        known_slots = {tuple(pair) for pair in coverage}
        for cell, scope in row["coverage"]:
            if (cell, scope) not in known_slots:
                raise ValueError(f"decision covers a foreign slot for {row['id']}")
            known = choices[row["id"]].get((cell, scope))
            if known and known[0] and ipa and known != (ipa, path):
                raise ValueError(f"conflicting stored decisions for {row['id']} in {cell}/{scope}")
            if known is None or ipa:
                choices[row["id"]][cell, scope] = (ipa, path)
    return choices


def witnesses_by_item(items, choices, witnesses):
    if witnesses is None:
        for item_id, slots in choices.items():
            item = items[item_id]
            scope = "road" if item["kind"] == "road" else "place"
            region, = item.get("regions") or [""]
            for cell, slot_scope in slots:
                if scope == slot_scope:
                    yield item_id, item["label"], cell, scope, region, flags_for(item), None
        return

    by_key = {(item["unit"], item["key"]): item_id for item_id, item in items.items() if item_id in choices}
    region_files = sorted(witnesses.glob("*.jsonl.gz"))
    needed = {region for item_id in choices for region in items[item_id].get("regions", ())}
    missing = needed - {source.name.removesuffix(".jsonl.gz") for source in region_files}
    if missing or not region_files:
        raise ValueError(f"missing regional witnesses: {', '.join(sorted(missing)) or witnesses}")
    for source in region_files:
        region = source.name.removesuffix(".jsonl.gz")
        if needed and region not in needed:
            continue
        for row in json_lines(source):
            for match in row["items"]:
                item_id = by_key.get((match["unit"], match["key"]))
                if not item_id:
                    continue
                langs = flags_for(items[item_id]).intersection(match.get("language_evidence", ()))
                if langs:
                    for cell in row["cells"]:
                        if (cell, row["scope"]) in choices[item_id]:
                            yield item_id, row["label"], cell, row["scope"], region, langs, [
                                row["osm_type"], row["id"],
                            ]


def sample(rows, feed, witnesses, quota, seed):
    items = {item["id"]: item for item in feed}
    for item in items.values():
        validate(item)
    choices = indexed_decisions(rows, items)
    if witnesses is None and any(
        len(items[item_id].get("regions", [])) > 1
        or any(is_priority(lang, region)
               for region in items[item_id].get("regions", []) for lang in flags_for(items[item_id]))
        for item_id in choices
    ):
        raise ValueError("provide --witnesses for region-specific language and slot evidence")

    candidates = {lang: {} for lang in LANGUAGES}
    for item_id, label, cell, scope, region, langs, witness in witnesses_by_item(items, choices, witnesses):
        if scope not in CARRIERS:
            continue
        item = items[item_id]
        bounds = name_span(item, label)
        if not bounds:
            continue
        ipa, path = choices[item_id][cell, scope]
        changed = ipa is not None and canonical(ipa) != canonical(item["baseline"])
        start, end = bounds
        before, after = CARRIERS[scope]
        rank = seeded(seed, item_id, label, cell, scope, region, witness)
        for lang in langs:
            priority = is_priority(lang, region)
            bucket = (item_id, scope, path, changed, priority)
            previous = candidates[lang].get(bucket)
            if previous and previous[0] <= rank:
                continue
            candidates[lang][bucket] = (rank, {
                "id": item_id, "lang": lang, "region": region, "admin": item["admin"], "cell": cell,
                "name": label, "span": label[start:end], "unit": item["unit"], "key": item["key"],
                "scope": scope, "path": path, "changed": changed, "stored_ipa": ipa,
                "candidate_ipa": ipa if changed else None, "baseline_ipa": item["baseline"],
                "priority_region": priority, "witness": witness, "before": before, "after": after,
                "text": before + label + after,
                "start16": utf16_length(before + label[:start]), "end16": utf16_length(before + label[:end]),
            })

    # Select across languages together and reserve each language's preferred
    # region early. Each next choice fills gaps in scope, provenance and controls.
    eligible = {
        lang: {row["id"] for _, row in candidates[lang].values()} for lang in LANGUAGES
    }
    counts = {lang: Counter() for lang in LANGUAGES}
    selected, used_ids, used_names = [], set(), set()
    for _ in range(quota):
        for lang in sorted(LANGUAGES, key=lambda code: len(eligible[code])):
            def order(ranked):
                rank, row = ranked
                control, scope, path = row["changed"], row["scope"], row["path"]
                published_model = path in ("published", "model")
                seen = counts[lang]
                return (
                    -int(row["priority_region"] and not seen["priority_region"]),
                    -(int(not seen[control]) + int(not seen[scope]) + int(published_model and not seen[path])),
                    sum(seen[key] for key in (control, scope, path)),
                    int(any(row["id"] in eligible[other] for other in LANGUAGES if lang != other)),
                    rank,
                )

            available = (
                entry for entry in candidates[lang].values()
                if entry[1]["id"] not in used_ids and name_key(entry[1]["name"]) not in used_names
            )
            best = min(available, key=order, default=None)
            if best is None:
                continue
            _, row = best
            counts[lang].update([row["scope"], row["path"], row["changed"]])
            if row["priority_region"]:
                counts[lang]["priority_region"] += 1
            selected.append(row)
            used_ids.add(row["id"])
            used_names.add(name_key(row["name"]))

    selected.sort(key=lambda row: seeded(seed, "page", row["id"], row["lang"]))
    return [row | {"sample_id": f"{index:02d}"} for index, row in enumerate(selected, 1)]


def verify_models(roots):
    checked = []
    for line in (HERE / "listen-models.tsv").read_text(encoding="utf-8").splitlines():
        family, filename, size, checksum, *url = line.split("\t")
        model = roots[family] / filename
        if model.stat().st_size != int(size) or digest(model) != checksum:
            raise ValueError(f"pinned model checksum or size mismatch: {model}")
        checked.append({"family": family, "file": filename, "sha256": checksum, "bytes": int(size), "url": url[0] if url else None})
    return checked


def build_clip_plan(selected, seed, staging):
    for row in selected:
        number = row["sample_id"]
        row["clips"] = {}
        for voice in VOICES:
            order = sorted(ARMS, key=lambda arm: seeded(seed, "blind", number, voice, arm))
            row["clips"][voice] = {
                arm: str(staging / f"{number}-{voice}-{letter}.wav")
                for letter, arm in zip("ab", order, strict=True)
            }


def collect_gate(selected, rendered, transcripts):
    transcripts = {(row["id"], row["voice"], row["arm"]): row["transcript"] for row in transcripts}
    rendered = {(row["id"], row["voice"], row.get("arm")): row for row in rendered}
    results = []
    for row in selected:
        for voice in VOICES:
            for arm in ARMS:
                key = (row["sample_id"], voice, arm)
                entry = dict(zip(("id", "voice", "arm"), key, strict=True))
                if key in rendered:
                    expected = transcripts[key]
                    entry |= {"transcript": expected, **score(row["before"], row["name"], row["after"], expected)}
                else:
                    error = rendered[(row["sample_id"], voice, None)]["error"]
                    entry |= {"pass": False, "render_error": error}
                results.append(entry)
    return results


def finish(output, selected, gate, seed, quota):
    evidence = output / "Evidence"
    private = evidence / "rejected-audio"
    public = output / "Audio"
    private.mkdir()
    public.mkdir()
    by_id = defaultdict(list)
    for score_row in gate:
        by_id[score_row["id"]].append(score_row)
    answer_key, rejected, visible, complete = [], [], [], []
    for row in selected:
        number = row["sample_id"]
        passing = {}
        for voice, paths in row["clips"].items():
            failures = [entry for entry in by_id[number] if entry["voice"] == voice and not entry["pass"]]
            destination = private if failures else public
            if failures:
                rejected.append({
                    "id": number, "item_id": row["id"], "name": row["name"],
                    "voice": voice, "failed_clips": failures,
                })
            else:
                passing[voice] = paths
            for filename in paths.values():
                clip = Path(filename)
                if clip.exists():
                    clip.rename(destination / clip.name)
        if len(passing) == len(VOICES):
            complete.append(row)
        if not passing:
            continue
        visible.append(row | {"voices": list(passing)})
        answer_key.append({
            "id": number, "item_id": row["id"], "name": row["name"], "language": row["lang"],
            "path": row["path"], "changed": row["changed"], "stored_ipa": row["stored_ipa"],
            "voices": {
                voice: {Path(filename).stem[-1].upper(): arm for arm, filename in paths.items()}
                for voice, paths in passing.items()
            },
        })
    save(evidence / "answer-key.json", {"seed": seed, "samples": answer_key})
    save(evidence / "carrier-gate.json", gate)
    save(evidence / "held.json", rejected)
    render_page(output / "Listen.html", visible)
    selected_counts = Counter(row["lang"] for row in selected)
    complete_counts = Counter(row["lang"] for row in complete)
    summary = {
        "seed": seed, "requested_per_language": quota, "selected": dict(selected_counts),
        "on_page": dict(Counter(row["lang"] for row in visible)), "both_voices_passed": dict(complete_counts),
        "pairs_held": len(rejected), "clips_scored": sum("wer" in row for row in gate),
        "clips_passed": sum(row["pass"] for row in gate),
        "language_sample_complete": all(complete_counts[lang] == quota for lang in LANGUAGES),
    }
    save(evidence / "summary.json", summary)
    return summary


def render_page(path, samples):
    escape = html.escape
    cards = []
    for row in samples:
        number = row["sample_id"]
        groups = []
        for voice in row["voices"]:
            label = VOICES[voice]
            players = "".join(
                f'<label>{letter.upper()} <audio controls preload="none" aria-label="{label} {letter.upper()}" '
                f'src="Audio/{number}-{voice}-{letter}.wav"></audio></label>'
                for letter in "ab"
            )
            options = "".join(
                f'<label><input type="radio" name="{number}-{voice}" value="{value}"> {text}</label>'
                for value, text in (("a", "A"), ("b", "B"), ("same", "Same"), ("neither", "Neither"))
            )
            groups.append(f"<fieldset><legend>{label}</legend><div class=players>{players}</div><div>{options}</div></fieldset>")
        cards.append(f"<section><h2>{escape(row['name'])}</h2><p>{escape(row['text'])}</p>{''.join(groups)}</section>")
    content = "".join(cards) or "<p>No comparisons passed the carrier gate.</p>"
    storage_key = seeded(SEED, "choices", [row["clips"] for row in samples])
    path.write_text(f"""<!doctype html>
<html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Voice names listening sample</title>
<style>
body {{ font: 1rem/1.45 system-ui, sans-serif; color: #162732; background: #f3f7f8; margin: 2rem auto; max-width: 62rem; padding: 0 1rem; }}
section {{ background: white; padding: 1rem; margin: 1rem 0; border: 1px solid #becdd2; border-radius: .5rem; }}
h2 {{ margin: 0; }}
fieldset {{ margin: .75rem 0; border: 1px solid #becdd2; }}
label {{ margin-right: .85rem; }}
.players {{ display: flex; flex-wrap: wrap; gap: .65rem; margin-bottom: .5rem; }}
audio {{ vertical-align: middle; max-width: 70vw; }}
button {{ font: inherit; padding: .45rem .75rem; }}
</style>
<main><h1>Voice names listening sample</h1>
<p>Listen to A and B for each voice. Choose the reading you would prefer to hear in directions.</p>
<form id="choices">{content}<button type="button" id="export">Save choices</button></form></main>
<script>
const form = document.querySelector('#choices');
const storageKey = 'voice-names-{storage_key}';
try {{
  const saved = JSON.parse(localStorage.getItem(storageKey) || '{{}}');
  for (const input of form.querySelectorAll('input')) input.checked = saved[input.name] === input.value;
}} catch {{}}
form.addEventListener('change', () => {{
  try {{ localStorage.setItem(storageKey, JSON.stringify(Object.fromEntries(new FormData(form)))); }} catch {{}}
}});
document.querySelector('#export').addEventListener('click', () => {{
  const choices = Object.fromEntries(new FormData(form));
  const url = URL.createObjectURL(new Blob([JSON.stringify(choices, null, 2) + '\\n'], {{type: 'application/json'}}));
  const link = document.createElement('a');
  link.href = url;
  link.download = 'listening-choices.json';
  link.click();
  setTimeout(() => URL.revokeObjectURL(url), 1000);
}});
</script></html>
""", encoding="utf-8")


def run_helper(args, evidence, mode, data):
    path = evidence / f"{mode}-input.json"
    save(path, data)
    with (evidence / f"{mode}.jsonl").open("w") as stdout, (evidence / f"{mode}.log").open("w") as stderr:
        subprocess.run([
            args.dart, f"--packages={args.dart_packages}", str(HERE / "render_na_listen.dart"),
            mode, str(evidence / "settings.json"), str(path),
        ], check=True, stdout=stdout, stderr=stderr)
    return list(json_lines(evidence / f"{mode}.jsonl"))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for flag, help_text in {
        "items": "the run's exact feed JSON array (na-feed.json for North America)",
        "output": "a new directory for Listen.html, Audio and private Evidence",
        "dart": "pinned Sherman Dart binary",
        "dart-packages": "existing sherpa_onnx 2.0.4 Dart package configuration",
        "sherpa-lib": "sherpa_onnx_linux 2.0.4 shared-library directory",
        "espeak-lib": "libcache_voice.so built with the checkout's pinned eSpeak submodule",
        "tts-models": "read-only kokharness models directory",
        "whisper-models": "directory containing the three pinned small.en files from listen-models.tsv",
    }.items():
        aliases = ("--na-feed",) if flag == "items" else ()
        parser.add_argument(f"--{flag}", *aliases, type=Path, required=True, help=help_text)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--decisions", type=Path, help="the completed run's scoped decision JSONL")
    source.add_argument("--pack", type=Path, help="a verified NA pack directory, including review packs")
    parser.add_argument("--witnesses", type=Path, help="the feed's regional witnesses directory")
    parser.add_argument("--per-language", type=int, default=20, help="sample size per language (default 20)")
    parser.add_argument("--seed", type=int, default=SEED, help=f"fixed sampling and A/B seed (default {SEED})")
    args = parser.parse_args()
    if args.witnesses is not None and args.items.name != NA_FEED_NAME:
        parser.error(f"the North America feed must be named {NA_FEED_NAME}")
    if args.per_language < 1:
        parser.error("--per-language must be positive")
    decisions, shipping = pack_decisions(args.pack, args.items) if args.pack else (args.decisions, None)
    roots = {"tts": args.tts_models.resolve(), "whisper": args.whisper_models.resolve()}
    selected = sample(json_lines(decisions), json.loads(args.items.read_bytes()),
                      args.witnesses, args.per_language, args.seed)
    pins = verify_models(roots) if selected else []
    joe_config = VOICE / "test" / "fixtures" / "en_US-joe-medium.onnx.json"
    espeak_data = VOICE / "assets" / "espeak-ng-data"
    output = args.output.resolve()
    output.mkdir(parents=True)
    evidence = output / "Evidence"
    evidence.mkdir(mode=0o700)
    staging = evidence / "rendering"
    staging.mkdir()
    build_clip_plan(selected, args.seed, staging)
    save(evidence / "provenance.json", {
        "items_sha256": digest(args.items), "decisions_sha256": digest(decisions),
        "pack_shipping": shipping,
        "witnesses": str(args.witnesses.resolve()) if args.witnesses else None,
        "seed": args.seed, "models": pins, "sherpa_onnx": "2.0.4", "kokoro_speaker": "af_heart",
        "espeak_bridge_sha256": digest(args.espeak_lib), "joe_config_sha256": digest(joe_config),
        "espeak_data": json.loads((espeak_data / "manifest.json").read_bytes()),
    })
    save(evidence / "settings.json", {
        **{kind: str(root) for kind, root in roots.items()},
        "joe_config": str(joe_config), "espeak_data": str(espeak_data),
        "espeak_lib": str(args.espeak_lib.resolve()), "sherpa_lib": str(args.sherpa_lib.resolve()),
    })
    rendered = run_helper(args, evidence, "render", selected) if selected else []
    paths = {row["sample_id"]: row["clips"] for row in selected}
    clips = [
        {field: row[field] for field in ("id", "voice", "arm")} |
        {"file": paths[row["id"]][row["voice"]][row["arm"]]}
        for row in rendered if "arm" in row
    ]
    transcripts = run_helper(args, evidence, "transcribe", clips) if clips else []
    gate = collect_gate(selected, rendered, transcripts)
    summary = finish(output, selected, gate, args.seed, args.per_language)
    staging.rmdir()
    print(json.dumps(summary, ensure_ascii=False))
    return 0 if summary["language_sample_complete"] else 3


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f"Listening sample failed: {error}")
