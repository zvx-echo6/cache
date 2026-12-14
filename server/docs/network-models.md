# Network models and training export

Cache uses OpenAI-compatible `/models` and `/chat/completions` endpoints. A bare server address uses `/v1/`; an explicit base path is preserved, including Open WebUI's `/api/`. HTTP is supported for user-selected local servers. Redirects are refused so an API key cannot follow a redirect to another host. mDNS discovery is deferred.

Public addresses default to HTTPS and explicit public HTTP is refused before a request or API key can be sent. Local addresses default to HTTP; explicit HTTPS is always available. Local means localhost/loopback, RFC 1918, 100.64.0.0/10, IPv4 link-local, IPv6 ULA fc00::/7, IPv6 link-local fe80::/10, and `.local` names. Public DNS names require HTTPS even if they resolve to a private address. Existing saved addresses are revalidated before generation.

The device's existing Ask tool loop owns tools, searches and citation checks. Only the selected model's compute runs upstream. Requests contain messages, Cache's tool schemas and tool choice. The server's generation defaults apply; implementation-specific token-limit and sampling options are omitted so they cannot reject an otherwise tool-capable model. No provider-side files, knowledge bases or tools are requested. Questions and matching source snippets leave the device for the selected server; the connection form states this before connecting.

Every listed model receives exactly one non-streaming test request with `cache_tool_check(value: "cache")`. A valid function call needs a nonempty call ID, the expected function name and JSON arguments matching that schema. Text answers, invalid arguments and tool request rejections leave the model ineligible. There is no substitution for an unsupported model.

The browser calls the same authenticated `/api/core` endpoint as existing settings. Upstream HTTP requests run in the Linux helper; API keys are kept in its existing private keystore outside AppFs. Native clients use the existing platform secure store. Network keys and configuration are outside the settings sync key allowlist and all exports. No secret is read back through these operations.

## Headless configuration

Use an existing signed-in cookie jar named `cache-session.cookies`, and set `CACHE_URL` to the existing Cache server URL. For a server configured for password sign-in, the existing sign-in call is:

```sh
umask 077
CACHE_URL=https://your-cache-server
read -r -s -p 'Cache password: ' CACHE_PASSWORD
printf '\n'
printf '%s' "$CACHE_PASSWORD" | jq -Rs '{password:.}' |
  curl --fail-with-body --cookie-jar cache-session.cookies \
    -H 'Content-Type: application/json' --data-binary @- "$CACHE_URL/auth/login"
unset CACHE_PASSWORD
```

Other sign-in policies keep their existing key or second-factor requirements. No new authentication bypass is provided.

Connect to a server as seen from the Linux host. This example uses a local Ollama server with no API key:

```sh
curl --fail-with-body --cookie cache-session.cookies \
  -H 'Content-Type: application/json' --data-binary @- "$CACHE_URL/api/core" <<'JSON'
{"op":"network.connect","args":{"address":"http://127.0.0.1:11434","key":""}}
JSON
```

For a keyed server, keep the key off the command line and shell history:

```sh
CACHE_MODEL_ADDRESS=https://your-model-server/api
read -r -s -p 'Model API key: ' CACHE_MODEL_KEY
printf '\n'
printf '%s' "$CACHE_MODEL_KEY" |
  jq -Rs --arg address "$CACHE_MODEL_ADDRESS" \
    '{op:"network.connect",args:{address:$address,key:.}}' |
  curl --fail-with-body --cookie cache-session.cookies \
    -H 'Content-Type: application/json' --data-binary @- "$CACHE_URL/api/core"
unset CACHE_MODEL_KEY
```

List checked models. Core operations return HTTP 200 with either `ok:true` and `result`, or `ok:false` and `error`; check `ok` in addition to the HTTP status:

```sh
curl --fail-with-body --cookie cache-session.cookies \
  -H 'Content-Type: application/json' \
  --data-binary '{"op":"network.list","args":{}}' "$CACHE_URL/api/core" |
  jq -e 'select(.ok == true) | .result'
```

Select one model using its normalized address and exact ID from that response:

```sh
CACHE_MODEL_BASE=http://127.0.0.1:11434/v1/
CACHE_MODEL_ID=your-model-id
jq -n --arg address "$CACHE_MODEL_BASE" --arg model "$CACHE_MODEL_ID" \
  '{op:"network.select",args:{selected:([$address,$model]|tojson)}}' |
  curl --fail-with-body --cookie cache-session.cookies \
    -H 'Content-Type: application/json' --data-binary @- "$CACHE_URL/api/core"
```

Reload an already-open browser after a headless configuration change. No server restart is needed. `network.select` with `selected:null` switches off network selection; choose an installed local model in Models to use it. `network.remove` takes `address` and removes the connection and key.

## Generation and fallback

Native clients consume server-sent events directly. Browser generations use `network.start {selected,request}` → `{id}`, then `network.poll {id}` → `{done,message?,promptTokens?,generatedTokens?,error?,unreachable?}`. `network.stop {id}` closes only that generation. Polling releases the helper queue between requests so Cache tools remain available to other tabs. Unclaimed generations expire after five minutes; the helper holds at most sixteen.

An unreachable model server triggers the existing on-device backend when a supported local model is installed. Ask displays the fallback. Remaining tool rounds and the generated title stay local for that turn. The next Ask turn clears the old notice and retries the selected network model. Without a local model, Ask reports the unavailable network model and the need for an offline model. API errors such as an invalid key are surfaced without exposing the server response body. Unsupported models never become eligible through fallback.

## Training export

Completed server Ask turns retain the normal conversation transcript: every model-visible assistant tool call, its tool result and the final raw model answer. Citation display filtering does not replace the stored raw message. For newly completed turns, the server history also stores the exact request messages and tool schemas for every round, including the system prompt and the final-round instruction when the tool cap is reached. This metadata is excluded from the normal transcript.

Export JSONL without any new UI:

```sh
curl --fail-with-body --cookie cache-session.cookies \
  -H 'Content-Type: application/json' \
  --data-binary '{"op":"history.export","args":{}}' "$CACHE_URL/api/core" |
  jq -ej 'select(.ok == true) | .result.jsonl' > conversations.jsonl
```

For one conversation use `{"op":"history.export","args":{"id":123}}`. Each nonempty line is a completed turn with `system_prompt`, `tools`, `messages` (the final request plus answer), and `requests` (every model-visible round). Connection settings, API keys and device IDs are never included. User-written content and source snippets remain conversation data and are intentionally retained.

Deleted conversations and incomplete turns are excluded. Turns created before exact prompt/schema capture was available cannot be reconstructed accurately and are omitted; `result.turns` counts the exported turns. This export reads server history only. It does not publish data or transfer phone histories.
