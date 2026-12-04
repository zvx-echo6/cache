# The chat model protocol, `/api/llm/*` (version 1)

The browser build of Cache runs the whole Ask loop itself (prompt, tools, citations). Only the model runs on the server, through
`libcache_llama.so` (the library the embedder already uses). The browser's `LlamaSession` talks to these routes.

The generation messages, tools, context-exhaustion behavior and token limits follow the app's native session,
`packages/cache_llama/lib/llama_session_io.dart`. Events carry what a `PartialMessage`
(`packages/cache_llama/lib/partial_message.dart`) is made from. The server model is shared across browsers, so its lifecycle and
queue have different ownership from a phone's model. Host-owned prompt warming and saved-prefix support use that same queue.
Code: `server/src/llm.rs` (service, queue, events), the chat calls are `packages/cache_search/native/cache_embed/src/chat.rs`.

## Common rules

- Every route needs a signed-in session (the same cookie as the other `/api/` routes); without one: 401.
- Every `POST` body is a JSON object with `"v": 1`. A missing or other `v` is **400** `unsupported_version`. `GET /api/llm/models`
  has no body; it takes an optional `?v=1` and refuses another value.
- Errors before a stream starts are the server's usual `{"ok":false,"error":{"code","message"}}`. Success replies of `models`,
  `load` and `stop` are `{"ok":true,"result":...}`. `generate` and `warm` answer with streams (below), not that envelope.
- One model is loaded for the whole server (not per browser). One generation, warm, load or unload runs at a time; the others wait in
  arrival order. Nothing here blocks the other HTTP routes: the native calls run on worker threads.
- Hiding a browser tab or leaving Ask never automatically unloads that shared model. The explicit Unload action frees it for
  every browser. Phone background and idle memory-release policies still apply to the phone's own model.

## `GET /api/llm/models`

The chat models on the server: every `.gguf` file in `<data>/models/` except the embedding model the server uses
(`bge-m3-Q8_0.gguf`). The server cannot tell chat models from other GGUF files without opening them, so every other `.gguf` is
listed. `.part` files and other file types are not.

    {"ok":true,"result":{"v":1,"models":[
      {"id":"Qwen3-4B-Q4_K_M.gguf","size":2497281120,"loaded":false},
      {"id":"other.gguf","size":123,"loaded":true,"n_ctx":8192,"info":{"description","n_ctx","chat_format","supports_tools"}}]}}

`id` is the file name and the only handle a client ever has. `info` and `n_ctx` appear for the loaded model only.

## `POST /api/llm/load`

    {"v":1,"model":"<id>","n_ctx":8192}

`n_ctx` is optional (default 8192, as `LlamaSession.load`; 256 to 262144). The reply is the model's `ModelInfo`, the JSON of
`cl_info`, in the shape of Dart's `ModelInfo.fromJson`:

    {"ok":true,"result":{"description":"...","n_ctx":8192,"chat_format":"...","supports_tools":true}}

- Loads by id only. The id must be a bare file name ending `.gguf`: no `/`, `\`, `..`, NUL or leading `.` (400 `bad_model`), and it
  must be in the list above (404 `model_not_found`; the embedder is not). A path from a client is never used.
- The same model at the same `n_ctx` again is a no-op and returns the same info. Another model (or another `n_ctx`) frees the
  loaded one first, then loads, exactly as the app does (so a failed load leaves nothing loaded).
- The call waits for a running generation to end, then loads (loads share the generation queue, so when 8 are already waiting it
answers 429 `busy`). The server stays responsive during the load. It can take a while; the reply comes when the model is ready.
- Failure to load (library missing, CPU without AVX2, native error): 503 `load_failed` with the native reason.
- Native call: `cl_load(path, n_ctx, 0 /* threads: automatic */, err, 512)`, then `cl_info(h, buf, 4 MiB)` (`{}` if it fails).
- Before loading, the host configures the native saved-prefix directory as `<data>/model-prefix`. Configuration and load are
  serialized as one operation. Browser-provided filesystem paths and phone load options are not accepted. Prefix file eligibility,
  model identity checks and bounded retention remain owned by the native library. An older library without `cl_configure` still
  loads, but has no persistent-prefix support; new Linux packages require the complete current symbol set.

## `POST /api/llm/generate`

    {"v":1,"model":"<id>","request":{ ...the map LlamaSession.generate receives... }}

`model` is optional and sits beside `v` and `request`, not inside `request` (which goes to the model untouched). When given, it must
be the id that is loaded at the moment this generation's turn starts; otherwise the stream is a single `error` event with code
`model_changed` and nothing is generated. A client that loaded a model should send its id, so that another browser loading a
different model in between cannot make the answer come from the wrong one.

`request` is passed to the model whole, as `jsonEncode(request)` is on the phone: `messages`, optional `tools`, optional
`enable_thinking` (default true), optional `temperature` (0 = greedy), and `max_tokens`. The body may be up to 16 MiB.

Before the stream starts: 400 (`bad_json`, `unsupported_version`), 409 `no_model` (nothing loaded). Otherwise 200, `Content-Type: application/x-ndjson`, one JSON object per line (`\n`), each with a
`type`:

| `type` | when | fields |
|---|---|---|
| `queued` | the generation has to wait for another; again whenever its place changes | `position`: how many are ahead (the running one counts), so 1 is next |
| `started` | the generation has its turn and the native call `cl_start` has returned (the prompt is ready); sent once, before the first `partial` | `id`: a random 128-bit id (32 hex digits), new for every generation; `POST /api/llm/stop` takes it |
| `partial` | after each token that produced text | the `cl_partial` message: `role`, `content` (visible answer only), `reasoning_content`, `tool_calls` (`[{id,type:"function",function:{name,arguments}}]`), maybe `parse_error`; feed it to `PartialMessage.fromJson(json)` |
| `done` | the end | the `cl_finish` message (same fields) plus `prompt_tokens`, `generated_tokens` and optional model observations below; feed it to `PartialMessage.fromJson` with `isFinal: true` and the matching token/timing arguments |
| `error` | something failed | `code`, `message` |

Current servers include `start_ms` (native preparation, tokenization and prompt evaluation together), `first_token_ms` (through
the first generated token, including a special token with no visible text), and `total_ms` (through the final parse). Each is
measured from the request's native start, after its queue turn begins; time spent delivering stream events is excluded. If no
token was generated, `first_token_ms` is absent. `reused_tokens` is the number of prompt tokens reused from the KV cache, and
`prefix_note` is the native layer's technical prefix-cache note when nonempty. Those two observations are included only when
the installed native library provides their optional symbols. The browser maps these fields to `PartialMessage` and keeps
absent observations unknown, including when it connects to an older server. These are additive fields in protocol version 1.

`error` codes: `busy` (8 generations are already waiting; the limit is checked under the queue lock, so it is exact),
`model_changed` (see `model` above), `no_model` (no model was loaded when its turn came), `context_full` (`cl_start` returned -3: the prompt does not fit the context), `start_failed` (`cl_start` refused for any other reason; `message` is the native reason),
`generation_failed` (`cl_next` returned -2; `message` is "The model stopped with an error while answering"), `internal` (the engine
crashed). After `done` or `error` the stream ends. A stream that ends without either was cut off and is an error to the client.
A generation that is stopped, or reaches `max_tokens`, still ends with `done`.

How the native generation loop follows the worker in `llama_session_io.dart`:

1. `cl_start_e(h, jsonEncode(request), epoch, err, 512)` with the native stop epoch captured when this queue turn begins; -3 is
   `context_full`, any other non-zero is `start_failed`. An older library without the epoch symbols falls back to `cl_start`.
2. Loop `n = cl_next(h, tok, 1024)` while `n >= 0`. After each call, `capped = max_tokens != null && cl_generated_tokens(h) >= max_tokens`.
   If `n > 0`, `cl_partial(h, buf, 4 MiB)` (if it is not negative) is sent as a `partial`. If `capped`, break.
   `max_tokens` counts only when it is a whole number above 0 (the native layer ignores the key).
3. `n == -2` is `generation_failed`. Otherwise `cl_finish(h, buf, 4 MiB)` (the empty assistant message
   `{"role":"assistant","content":""}` if it fails) and `done` carries it with `cl_prompt_tokens`, `cl_generated_tokens` and the
   available observations above. The optional `cl_prefix_note` is read before `cl_finish`, as on the phone.

**Every `partial` carries the whole message so far** (all of `content`, `reasoning_content` and `tool_calls` up to now), not a
delta. This mirrors Dart, where each `cl_partial` replaces the previous `PartialMessage`. The cost is bandwidth: an answer of N
tokens sends on the order of N^2/2 tokens of text over the stream. It is bounded by `max_tokens` (the app uses 2048), and a
client that wants less can ignore partials it has not yet had time to draw; it cannot ask for deltas in version 1.

**Client disconnect:** one connection watcher belongs to the active queue turn. Closing the response calls `cl_stop` even while
native prompt preparation is running and has not produced an event. The watcher is stopped and joined before the queue turn is
released, so it cannot cancel the next browser's work. Failed event delivery also stops and drains the generation. A client that
keeps the connection open but stops reading counts as gone too:
if one event cannot be queued for 30 seconds, the generation is stopped the same way (otherwise it would hold the one turn for
everyone). A client that is still waiting in the queue leaves it. This is what canceling
the Dart stream does (`stop()` in `onCancel`).

## `POST /api/llm/warm`

    {"v":1,"model":"<id>","request":{...stable prompt and tools...},"check_only":false}

The `model` is required and must be the loaded model when the queue turn begins. `request` is a JSON object passed unchanged to
the native warm operation. `check_only` is an optional boolean, default false. The body limit is 16 MiB, as for generation. A
missing loaded model is 409 `no_model` before streaming; a model replaced while queued produces `model_changed` in the stream.
The authenticated response is NDJSON and uses the same bounded queue as generation. It may send `queued`, then sends `started`
with an operation id **before** invoking native warm. Its terminal event is:

    {"type":"warm","outcome":"read","tokens":1234}

Outcomes follow `cl_warm`: `covered` (already available), `read` (prepared, or needs preparation when `check_only` is true),
`stopped` or `skipped`. `tokens` is the native
nonnegative token count. Native failure produces `error` with `warm_failed`; queue, model and internal errors use the generation
codes. A missing optional native warm API yields `skipped`, never a fabricated successful read. A browser connecting to an
older server with no endpoint treats HTTP 404 as unsupported.

`cancelWarm()` aborts only that HTTP request. It removes a queued warm or stops its active native work, including prefill.
Cancellation never sends an unscoped global stop. Closing one browser does not unload the server model or stop another request.
Both generation and warming capture the stop epoch after acquiring their turn, so a prior caller's cancellation does not cancel
an unrelated operation still waiting in the queue.

## `POST /api/llm/unload`

    {"v":1}   ->   {"ok":true,"result":{"unloaded":true}}

Frees the model the server has loaded (the same session rule as `load`: signed in only). The model is shared by every browser, so
it is freed for all of them. A generation that is running is stopped (`cl_stop`; its stream still ends with `done`, carrying the
answer so far) and waited out before the model is freed, as `load` waits for it. Generations already waiting in the queue are
served first; one that arrives after this finds no model and gets `no_model`. Afterwards `GET /api/llm/models` reports `loaded:
false` for every file, and `DELETE /api/models/files/<file>` no longer answers `409 in_use`. Idempotent: with nothing loaded it
answers `{"unloaded":false}`. `429 busy` when too many requests are already waiting for the model.

## `POST /api/llm/stop`

    {"v":1,"id":"<id from started>"}   ->   {"ok":true,"result":{"stopped":true}}

Calls `cl_stop` on the generation with that id; its stream still ends with `done`, carrying the answer so far, exactly as
`LlamaSession.stop()` on the phone ends with the final message. `id` is optional but must be a string when given. `stopped` is
false when that generation is not the one running (it ended, or never started): nothing is stopped then, and nobody else's
generation can be hit with an id.

- **Without `id`**, the current behavior: `cl_stop` on **whatever is running**, which with several browsers signed in may be
  someone else's. Clients should always send the id.
- For generation, **`started` is sent after native prompt preparation returns**. The epoch-aware native start preserves a stop
  requested after this queue turn began. For warm, `started` precedes the native call and the same epoch protection applies.
- **Before `started`** (waiting in the queue, or the prompt being prepared) a client has no id. To cancel then, **close your
  `generate` request** (abort the fetch). That takes it out of the queue if it is waiting, or stops native prompt preparation if it is
  running, and touches nobody else's. The stream ends with no message.
- Closing the request after `started` also stops it, but the client then gets no final message. The browser's `LlamaSession.stop()` sends
  `POST /stop` with the id and goes on reading until `done`.

## Host-specific behavior

The server chooses its own load configuration and CPU backend; phone-specific memory-pressure policies, weight-repacking and
preread settings are not browser controls. Explicit unload affects all browsers. The browser owns its Ask loop and generation
requests, while the host owns model lifetime, prefix files and queue ordering. Hardware acceptance must verify actual warm
reuse, cold-reload prefix restoration, cancellation during long prefill and the next queued request on a real packaged model
library; service tests with a fake backend establish ownership and protocol behavior only.
