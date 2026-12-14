# Ask tool-use evaluation

Run this from `app/` on a Linux Flutter test host with the project's dependencies, local Linux native libraries and model files already available. The runner makes a new conversation for each question and retains the loaded model across conversations. Each JSONL row is flushed after the turn. Use a new output filename for each attempt.

## Inputs

| Variable | Value |
| --- | --- |
| `ASK_CORPUS` | Absolute path to the reviewed question JSONL. Only `question_verbatim` enters the model request. |
| `ASK_REVIEW` | Optional path to the First-50 Markdown. The runner verifies each printed ID and question against the JSONL and follows review order. Omit to use JSONL order. |
| `ASK_MODEL` | Local GGUF matching the size and SHA-256 of the first standard Cache-tuned recommendation in the bundled manifest. |
| `ASK_PROFILE` | Disposable, writable directory containing `docs/zims/`, `docs/libraries/`, `docs/live-defs/` and `support/`. It must contain a library or ZIM and enabled live source definitions. Use copies for databases, library shards, region packs and indexes. A ZIM file can be linked read-only. |
| `ASK_EMBED_MODEL` | Optional path to the library's query embedding GGUF. Omit for keyword search. |
| `ASK_SHIM`, `ASK_ROAD_TILES` | Local Valhalla shim and optional downloaded road tile build directory. Regional places and off-road data follow the app's layout under `support/regions/`. |
| `ASK_OUT` | New JSONL output path in an existing directory. A sibling `.manifest.json` captures model identity, source inventory, corpus digest and actual tool schemas. |
| `ASK_PROBE_IDS` | Optional comma-separated IDs for first-decision observation only. The runner stops at the first recognized tool name or visible text, with a 16-token limit and no tool dispatch. These rows have a separate status and denominator. |
| `ASK_PROFILE_PHASES` | Set to `1` for per-request timings on full turns and a rendered schema token count after the sample. |

The profile uses a public Boise location, the host's local clock, offline network policy, local core tools and the app's published actions for an empty journal. Change actions await confirmation. UI navigation is unavailable. Web search requires an online, keyed profile and is absent. The core can still offer dated local sources through `live_data`.

Set `LD_LIBRARY_PATH` to the directories containing the matching `libcache_llama.so`, `libcache_search.so` and `libzim.so.9`. On Sherman use a booked, load-limited user unit, for example with the variables above exported by a job-local script containing these commands.

```sh
flutter test --no-pub --no-test-assets --reporter expanded tool/ask_eval/run_test.dart
python3 tool/ask_eval/summarize.py "$ASK_OUT" > "$ASK_OUT.summary.json"
```

## Reading the results

For a manual comparison of clarifying questions, set `ASK_REVIEW_TEXT_IDS` to an explicit comma-separated list of reviewed DEV IDs. The ledger saves the visible final answer only for those full turns. Leave the variable unset for the held-out run. It has no effect on inference.

The manifest's `model_load_ms` measures the first session load including the
worker startup. It excludes verifying the file digest and opening the library.
One load serves the entire worker run. Row latency starts after that load.

In a profiled run each full turn has a `rounds` array in request order.
`prompt_tokens` is the rendered input size. `reused_tokens` came from the
cache and `evaluated_tokens` needed fresh evaluation. `start_ms` includes
template rendering, sampler setup, cache alignment and prefill. Within that
interval `prefill_us` measures just the prompt decode phase, including the
backend synchronization and any prefix written during decode. Older native
libraries leave it null. `generation_ms` runs from the end of preparation to
final parsing, including token streaming. `requested_tool_calls` counts calls
returned by the model. `tool_execution` measures dispatch through completion,
with each call assigned to the request that produced it. `tool_rounds` is the
number of requests that led to at least one dispatch. Bounded first-decision
probes retain their separate status.

After timed turns finish, the harness uses the same template, system text
and a one-character user message to measure the rendered prompt twice, with
and without installed schemas. No tool executes. The difference is saved as
`schema_tokens` in the sibling `.schema.json` file.

- `tools` lists dispatched tool names in order for a complete turn, including repeats. `call_ms` gives elapsed time at each dispatch. `latency_ms` measures the full turn through the terminal update, including retrieval and answer generation, excluding initial model load. Probe latency ends at the observation cutoff.
- The flag score requires a library attempt for both `yes` and `partly`, and a live-source attempt exactly when `time_sensitive=yes`. Library search qualifies even when it returns nothing. Reading a local library citation qualifies. A web or place citation alone does not. Both `live_data` and `web_search` count as a live-source attempt. Access to cached, dated information does not imply any network traffic.
- The second score compares the set of observed tool families with the set implied by the collection's `needs` codes. Reference codes map to library, MAP to map, CALC to calculation, LIVE to live data and WEB to web. OP adds no requirement. It treats mixed codes as requiring every listed family. Exact family agreement is a stricter proxy and can penalize a useful extra search or an unavailable capability. These labels do not specify a unique tool, argument or order. Inspect the traces when judging a miss.
- A probe's prose prefix does not establish that the model would never call a tool. Context-full turns, first-decision probes and infrastructure errors are shown separately. The summary also records the expected and recorded row counts so an interrupted run can be identified.
