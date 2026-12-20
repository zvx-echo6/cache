# Cache for Linux

Cache for Linux (it also runs on Raspberry Pi) is the same Cache as on a phone, running on a machine of your own and serving the browser app from one port. You sign in
with a single password (no username), a security key, a key file, or a mix (see "Signing in" below). The core runs in a helper process (`server/helper`, a Dart program that hosts the
app's own core dispatcher); the server watches its process even with every browser closed and restarts it if it dies (waits of
1, 2, 5, then 10 seconds, logging each restart). This process check sends no core requests. Stopping the service cancels pending
restarts and unfinished helper startup. The server forwards the browser's `POST /api/core {"op","args"}` calls to it, one at a time. The server owns the one
shared engine, so a browser's `open`, `close` and `setSources` are answered without being forwarded (the browser never
replaces the server's source list). While the helper is down, calls
get HTTP 503 with `{"ok":false,"error":{"code":"core_unavailable",...}}`.

## Build

From the repository root:

    cd packages/cache_search/native
    cargo build --release -p cache_server

The program is `target/release/cache`. It also needs the helper and the core library (see the release tarball
below), whose paths are the `--helper` and `--core-lib` options; by default they are `helper/cache-core-helper` and
`lib/libcache_search.so` beside the program.

Set `"group_exchange": true` in `<data>/config.json` to opt in to group exchange. Cache Server passes that
setting to every helper it launches. With the field absent, the existing `CACHE_GROUP_EXCHANGE=1` environment opt-in applies.

### Road routing and places

The core routes on roads with Valhalla through `lib/libvalhalla_shim.so` (built and tested by `.github/workflows/valhalla.yml`,
shipped in the tarball). The server hands the helper the shim's full path as `CACHE_VALHALLA_SHIM` (default: next to the core
library; `--valhalla-shim` overrides it), and the helper opens the core with the phone's own config sections
(`buildCoreExtras`): `routing.valhalla` (empty `tiles`, the region engine's folder `<data>/app/support/regions/tiles`),
`places` (`merged_dir` `<data>/app/support/regions/places`) and `regions` (`<data>/app/support/regions`). `/api/core` with
op `server.features` says what is there:

    {"routing": {"available": <the shim is a file>, "shim": "<path>"},
     "places":  {"available": <the merged places database is there>, "merged_dir": "<path>"},
     "extras":  {<the config sections the core was opened with; "routing" only when routing is available>}}

### Regions

The browser downloads regions the way the phone does, and the server runs the download, so it goes on with no tab open. The helper
answers three ops through `/api/core` (`server/helper/bin/regions_ops.dart`): `regions.open` (the engine is open; `unavailable` when the
core has none), `regions.call {method, args}` and `regions.close` (nothing: the engine is the server's). The methods are the region
engine's (`status`, `plan`, `add`, `remove`, `stream`, `set_policy`, `check_update`, `update`; docs/REGIONS.md) on the same engine the
search core opened (one per folder, `<data>/app/support/regions`), plus the off-road packs, which the phone downloads in Dart and the
helper downloads here (`offroad_packs.dart`): `offroad_fetch {path,url,bytes,sha256}`, `offroad_status {paths}`, `offroad_cancel {path}`
and `offroad_remove {path}`. A pack is `<build>/<id>/offroad.sqlite` under `regions/offroad`, fetched only from the data host
(`data.cached.info`, `cache.echo6.co`), resumed from its `.part` file and checked against its SHA-256. When the core opens, the helper
reads `<support>/regions-app.json` (written by the app), gives the engine the person's Pause (the engine does not keep it) and
carries on the packs the kept regions still miss. The region and off-road catalogues are fetched through `/api/fetch` and kept in
`<support>/region-catalogue`.

### Map tiles

The core's layer engine serves map tiles from a tile server inside the helper process, on 127.0.0.1 and a random port, which a browser cannot
reach. The server forwards to it:

    GET /api/tiles/layers/<id>/<z>/<x>/<y>[.ext]     -> the tile, as the tile server answers it
    GET /api/tiles/layers/<id>/tilejson.json         -> the layer's TileJSON

The answer is passed through unchanged: 200 with the tile (`Content-Type`, `X-Cache-Status`), 204 where the source has no tile, 503 with
`Retry-After` for a tile that may come later (the map asks again). It needs the same signed-in session cookie as every `/api/` call; MapLibre's
requests are same-origin, so they carry it and there is no separate token. The port is found by the helper's `layers` op with `server`
(the call the browser makes to start the tile server; no `online` option is sent), kept, and asked for again once when a connection fails
(after a helper restart); 503 `core_unavailable` while the helper is down, 502 `tile_server_unreachable` when the port does not answer.
Only `layers/...` paths of letters, digits, `.`, `_`, `-` are forwarded (404 otherwise), only GET and HEAD, and the query is dropped.
The map fonts are not here: they are Flutter assets under `/assets/assets/map/fonts/`.

### Videos

The browser's Videos run on the same engine as the phone's. The helper opens a video core handle on `<data>/app/docs/videos` (the phone's folder
under the files root, so a video that arrives by sync lands there too) and answers the `video.*` ops through `/api/core`: `video.info`,
`video.call {op, request}` (any `cs_video_*` call), `video.jobStart|jobProgress|jobCancel|jobFree` and `video.jobs`. A download is a core job
in the helper, so it goes on with no tab open; pausing cancels it and keeps the partial file, resuming starts it again (the core continues the
file), and a tab opened later lists the running and finished downloads with `video.jobs`. A server restart ends running downloads; their partial
files stay. The helper handles one request at a time, so a slow video-site call holds up other ops until it answers.

Playing goes through three GET routes. A same-origin `<video>` sends the session cookie, so none needs a token:

    GET|HEAD /api/video/media/<path under the videos folder>   a saved video, sound, caption or picture, with Range (206, 416)
    GET|HEAD /api/video/zim/<zim id>/<entry path>              a video or caption entry of a ZIM, with Range (the last entry read is kept in memory)
    GET      /api/video/stream?u=<address>                     a video site's file, caption or picture, read by the server, with Range

`media` takes plain file names only (no `..`, hidden or empty names, backslashes) and the real file must be inside the videos folder (404
otherwise). `stream` reaches `http`/`https` hosts whose every address is public: the client's name lookup refuses loopback, private,
link-local, shared (100.64/10), multicast and reserved addresses, so a redirect or a DNS answer cannot reach this machine or the home
network (502); up to four redirects; `Range` is passed on; an upstream error status is passed on with no body. What it sends back has a
media, caption or picture type only (anything else is `application/octet-stream`) and `Content-Security-Policy: sandbox`, so a page from a
video site cannot run on this origin. An HLS playlist (`.m3u8`) is rewritten so its parts, keys and sub-playlists come back through this
route; a private video's `videoFileToken` is kept on addresses of the site it came with. 401 without a session; only GET and HEAD.

### The text embedder

The server embeds text with the same model the phone uses (bge-m3 Q8_0, the pinned `lm-kit/bge-m3-gguf` revision in
`app/lib/models/search_model.dart`), for the library builder and for the browser's search by meaning. `src/embed.rs` loads
`lib/libcache_llama.so` (llama.cpp behind `cl_embed`, built from `packages/cache_llama`; `--embed-lib` overrides the path)
through the `cache_embed` crate, so a vector is the phone's vector. The model (634,553,856 bytes, sha256 checked) is not in
the tarball: it is downloaded into `<data>/models/` on first need, resuming a `.part` file after an interruption.

    GET  /api/models/embedder             -> {state: missing | downloading {bytes,total} | ready | error {error}, file, size, library_found}
    POST /api/models/embedder/download    -> the same; starts or continues the download
    POST /api/embed {texts:[...]}         -> {vectors, model, dims}; 1 to 64 texts; 503 model_missing until the model is there

Both need a signed-in session. The loaded model takes about 700 MB and is let go after two minutes without a call. On x86_64
the library uses AVX2, FMA and F16C; a CPU without them gets `embed_unavailable`. In Rust, the builder calls
`EmbedService::embed_batch(&[String])`.

### Model files (the Models screens in the browser)

`src/models.rs` keeps the chat-model files for the browser: the server runs the downloads (one at a time, resumable from
`<data>/models/.partial/`, SHA-256 checked, no tab needed), so a download goes on with the page closed. It fetches only from
huggingface.co and its file store (`*.huggingface.co`, `*.hf.co`) and from data.cached.info / cache.echo6.co, https only, and every
redirect hop is checked against that list. All behind the sign-in:

    GET    /api/models/downloads                       -> {downloads: [{name, state: queued|running|verifying|paused|failed|done, done, total, error?}]}
    POST   /api/models/downloads {name, repo, revision, path | url, size, sha256?, search?}   -> the same; queues or continues one
    POST   /api/models/downloads/<name>/pause|resume   -> the same
    DELETE /api/models/downloads/<name>                -> the same; stops it and throws the part file away
    DELETE /api/models/files/<name>                    -> deletes a model file (409 in_use for the loaded one)
    POST   /api/models/upload?name=<x.gguf>            -> streams the body (Content-Length needed) into the models folder
    GET    /api/system/memory                          -> {total, avail, threshold, low} in bytes, from /proc/meminfo

`search: true` makes the server start the search model (above) when that file is done. The embedder's own download is listed
in `downloads` as one more entry.

### The chat model (Ask in the browser)

The browser build of Ask runs the whole loop (prompt, tools, citations) in the page; only the model runs on the server, through the
same `libcache_llama.so` (`cl_load`, `cl_start`, `cl_next`, ...). The routes are `GET /api/llm/models`, `POST /api/llm/load`,
`POST /api/llm/generate` (an NDJSON stream) and `POST /api/llm/stop`, protocol version 1, all behind the sign-in. Chat models are
the `.gguf` files in `<data>/models/` other than the embedder; they are loaded by file name only. One model is loaded for the
whole server and one answer is generated at a time (others wait and are told their place). The protocol mirrors the app's own
session, `packages/cache_llama/lib/llama_session_io.dart`. Every route, field and event: [docs/llm-protocol.md](docs/llm-protocol.md).

Security keys use OpenSSL (through webauthn-rs). On Linux it is built from source and linked statically, so the installed
server needs no libssl; the build needs `perl` and `make`. On Windows the build links a static OpenSSL from vcpkg instead:
`vcpkg install openssl:x64-windows-static-md`, then set `OPENSSL_DIR` to `<vcpkg>\installed\x64-windows-static-md`,
`OPENSSL_STATIC=1` and `OPENSSL_NO_VENDOR=1` before `cargo build`.

## Supported systems

The release binaries are built on Ubuntu 22.04 and need glibc 2.35 or newer: Ubuntu 22.04+, Debian 12+ and Raspberry Pi OS
bookworm (64-bit)+, on x86_64 and aarch64. Older systems are not supported. The build fails if a binary needs a newer glibc.

## Install (Linux, systemd)

The release tarball (built by `.github/workflows/server-release.yml`) holds `cache`, `helper/cache-core-helper`,
`lib/libcache_search.so`, `web/` (the Flutter web build), `cache.service` and a `VERSION` file. With sudo, from the account
of the person Cache is for:

    sudo sh packaging/install.sh <path-to-release-tarball>
    sudo sh packaging/install.sh --user <name> <path-to-release-tarball>    (for another account, or to hand it over)

Where things are: the program and its releases are in `/opt/cache-app`; your library and settings are in `/var/lib/cache-app`
(the libraries you build in `app/docs/libraries`, ZIM files in `app/docs/zims`, the password and sign-in settings in `auth.json`);
there is no configuration folder, the few settings are files in the data folder. The names say `cache-app` on purpose: a folder
simply called `cache` reads as safe to delete, and nothing is ever written under any system cache folder (a test fails if a
default path does). The data folder belongs to the person Cache runs as (`<person>:<their group>`, mode 0750).

**Cache runs as the person who installed it**, as a system service that starts at boot with no login, so the folder picker
and folder sync can open any folder that person can open, starting at their home. The person is `--user <name>`, else the
account that ran `sudo` (`SUDO_USER`; also `DOAS_USER` and `PKEXEC_UID`), else, on an update, the one recorded in
`/etc/cache-app/person`. It refuses root, the `cache` account, system accounts (uid outside `UID_MIN`..`UID_MAX` of
`/etc/login.defs`) and an account with no home folder. The release's `cache.service` keeps `User=cache` only as a fallback
(it never runs as root) and carries the marker `X-Cache-RunsAs=person`; the person is named in the drop-in
`/etc/systemd/system/cache.service.d/person.conf`, written again on every install. The unit has `ProtectHome=no` and
`ProtectSystem=full` (`/usr`, `/boot`, `/efi` and `/etc` read-only): the person's own permissions are the boundary.

It unpacks to `/opt/cache-app/releases/<version>`, points `/opt/cache-app/current` at it, writes the record and the
drop-in, installs and starts the service, and on a first install makes the data folder for the person and asks for the
password twice (set as the person). It makes no system user. Running it again with a newer tarball is an update; the data
and the password stay. It installs no packages.

An update from a release that ran as the `cache` user keeps the data where it is and changes only its owner: it stops the
service, writes the drop-in, runs `chown -R <person>:<group> /var/lib/cache-app` (systemd re-owns it too, but only when the
top folder's owner differs, so a run cut short is finished here), starts the service and waits for it. It then checks that
every file belongs to the person and that `sync/identity.key` (the device identity the linked phones know), `auth.json` and
`tls/cert.pem` have the same SHA-256 as before (the hashes are never printed), and that `sync/sync.json` is still there; if a
check fails it stops the service and names the check. The `cache` user is kept, for a rollback to such a release.

One Cache per computer: an update run by another account is refused with the owner's name; `--user <name>` hands it over
(the drop-in and the record change, and the data is re-owned).

The version is `<Cargo version>+<short git sha>`, for example `0.1.0+d5145e6`, so two builds of the same Cargo version
are two releases. `cache --version` and the first line of the service log (`journalctl -u cache`) show it.

### Open Cache and received links on a Linux desktop

Packages built from this source include a **Cache** application shortcut and a handler for received `cachelink:` links. The installer adds
`co.cache.Cache.desktop` to `/usr/local/share/applications`; it does not change your chosen default applications. Open Cache
from your desktop's application menu, or choose Cache when another application asks how to open a Cache link. If your desktop
needs an explicit choice, run this from your own desktop account:

    xdg-mime default co.cache.Cache.desktop x-scheme-handler/cachelink

The shortcut calls `/opt/cache-app/current/cache-open`, which opens your preferred browser at `https://localhost:8443/`.
This uses the installed service and normal sign-in. A received link waits through sign-in, and the Sharing
screen still asks you to confirm before linking. Opening a link never signs in or pairs a device automatically.

If you normally use a different hostname or port, save that exact origin in
`$XDG_CONFIG_HOME/cache-app/browser-origin` (or `$HOME/.config/cache-app/browser-origin` when `XDG_CONFIG_HOME` is unset):

    mkdir -p "${XDG_CONFIG_HOME:-$HOME/.config}/cache-app"
    printf '%s\n' 'https://cache.example.net:8443/' > "${XDG_CONFIG_HOME:-$HOME/.config}/cache-app/browser-origin"

Use the same origin where you normally sign in, especially when using security keys. It must be one HTTPS address with no
credentials, path, query or fragment; a final `/` is allowed. Plain HTTP is accepted only for `localhost`, `127.0.0.1` or
`[::1]`. `CACHE_BROWSER_ORIGIN` overrides the file for a particular invocation. The file is read as data, never executed.

The launcher passes a single, encoded `#cachelink=` fragment to the browser, so the link code is not part of an HTTP request.
The app removes that handoff from the address bar and handles it through the existing link inbox and confirmation. Launcher
errors omit the code. This needs a Linux desktop session and its `xdg-open` utility; a headless service does not launch a
browser. It can target a deliberately configured remote Cache origin, but does not install URL handling on a separate
Windows, macOS or other client computer. Existing paste and camera paths remain available there.

For both rollback and return across this feature, retain the **new installer outside the current release** and use it for
both operations. It restores the selected release's desktop entry, or
removes only its own marked entry when the old release has no launcher. An older release's installer does not know about
this entry and cannot remove it. Your MIME defaults and unrelated application entries stay unchanged; `--repair` can restore
a missing Cache entry from the current release. An unmarked or symbolic-link entry with the same name is left alone.

Source checks use stub desktop commands and disposable roots, without opening a browser or installing anything:

    sh server/packaging/test/cache_open_test.sh
    sh server/packaging/test/install_test.sh

Actual desktop dispatch, signing in with a received link, confirmation and permitted peer linking still need acceptance on
the chosen complete package; passing these source checks alone does not establish those results.

### Rollback

An install keeps exactly one earlier release: the one that was running becomes `/opt/cache-app/previous`, and anything
older is removed. The release in use is never removed. Installing the same build again replaces that release's folder
(the old copy stays reachable until the new one is in place, so `current` never points at nothing). To go back:

    sudo sh packaging/install.sh --rollback

It swaps `current` and `previous`, installs that release's unit file and restarts the service. Running it again goes
forward again. The data folder is shared by both releases and is never moved or copied. The release now current decides
who it runs as:

- its `cache.service` has `X-Cache-RunsAs=person`: the drop-in is written again from `/etc/cache-app/person` (refused when
  there is no record), and the data is re-owned to the person if any of it is not theirs;
- it has no marker (a release from before Cache ran as the person): the drop-in is removed (the record stays), the `cache`
  user and group are made again if they are missing, and the data goes back to `cache:cache`, exactly as that release ran.

Both check ownership and the identity hashes as an update does. Roll back across this change with the newer `install.sh`
(the one in the newer release or tarball): an older release's own `install.sh --rollback` does not know the drop-in, so
the older release keeps running as the person. That still works (it only needs `/var/lib/cache-app`), but it is not the
release exactly as it ran before.

If Cache ever runs as the `cache` account although the release in use runs as the person (the drop-in is missing, for example
after an update with an older release's `install.sh`), it cannot open the person's folders, and the browser says so at the top
of Settings ("Cache can't open your folders. Run the installer again to fix this."). To put the person back, with no tarball:

    sudo sh /opt/cache-app/current/install.sh --repair

It reads the person from `/etc/cache-app/person` and checks them as an install does, then stops the service, writes the record
and the drop-in, gives the data folder to the person, starts the service and makes the same ownership and identity checks as an
update. When everything is already right it only restarts the service. It is refused when there is no record, and on a release
without the `X-Cache-RunsAs=person` marker (that release runs as `cache` on purpose). The card in Settings is gone once Cache
runs as the person.

## Signing in

Anyone without a session gets the sign-in page for every page request (`/`, `/index.html`, any path without a file
extension) and HTTP 401 for every other file; `/api/*` answers `401` JSON as before. The page has its CSS, script and logo
inline, so it needs nothing else before you sign in. After a sign-in it reloads and the app is served.

The server has one sign-in setting, kept in `auth.json` and changed at `https://<host>:8443/settings/keys` (sign in
first; it applies at once, no restart):

| Setting | Meaning |
|---|---|
| Password only | the password (the default, and what a fresh install uses) |
| Password or key | the password, or a key |
| Password and key | the password, then a key (the password step gives a 5 minute, HttpOnly half cookie that only the key endpoints accept) |
| Key only | a key; the password endpoint answers 403 |

"Start with the password box" (only for Password or key) makes the page show the password box at once instead of asking
the security key first.

A key is either of two kinds:

- **Security key** (WebAuthn, a USB/NFC key). Needs `--public-origin https://your-host-name[:port]` (or
  `{"public_origin": "https://your-host-name"}` in `<data>/config.json`): WebAuthn is tied to a fixed host name, so the
  server must be told the address people use. Without it, or with an IP address, security keys are off: the sign-in page
  hides the security-key button and the settings page shows "Needs a hostname with a trusted certificate". **Browsers
  refuse WebAuthn on sites with certificate errors**, so the default self-signed certificate does not work for security
  keys: use your own certificate (see TLS) or put the server behind a reverse proxy that has one. Registering a key asks
  for a touch only (no PIN is demanded), and signing in is one touch.
- **Key file**. "Make a key file" downloads `cache-<name>.key`, a small text file holding a random 32-byte secret. The
  server keeps only the file's id and a SHA-256 of the secret, never the secret, so a lost file cannot be recovered, only
  replaced. Signing in with it posts the file's bytes (at most 4 KB) and needs the browser's file picker each time.

The settings page will not let you lock yourself out: Key only and Password and key are disabled while no key is
registered, and the last key cannot be removed while the setting needs one. Wrong passwords, keys and files are slowed
down together (see below). Registered keys are listed and can be removed on the computer too, as the person Cache runs as
(no sudo needed):

    /opt/cache-app/current/cache keys --data /var/lib/cache-app --list
    /opt/cache-app/current/cache keys --data /var/lib/cache-app --remove <id>

(removing the last key while the setting needs one puts sign-in back to password only).

## Set or reset the password

    /opt/cache-app/current/cache set-password --data /var/lib/cache-app [--sign-out-all]

(as the person Cache runs as; on a release from before this, `sudo -u cache` in front)

No restart is needed. The running server re-reads `auth.json` at the next sign-in after it changed, so the old password
stops working and the new one works at once. Browsers that are already signed in stay signed in, unless you add
`--sign-out-all`: it empties `sessions.json`, and the running server drops its sessions on its next request, so every
browser has to sign in again.

`set-password` also puts the sign-in setting back to Password only (and "Start with the password box" off) and keeps the
registered keys, so it is the way back in if a key is lost.

The password is read from standard input (one line; hidden when typed on a terminal). It is stored as a salted
PBKDF2-HMAC-SHA256 hash. Wrong passwords, keys and key files are slowed down together: from the second failure in a row
the answer is held back 2, 4, 8, 16 and then 30 seconds.

## Logs

The server writes plain lines to standard error, which systemd sends to the journal at its default priority (info); the
unit sets no log level and there is none to set. `journalctl -u cache` shows, among others: `cache <version>
starting`, `helper started (pid N)`, `helper ready`, `core opened (N sources)`, `restarting the helper in Ns (reason: ...)`
and `helper stopped`.

## Running by hand

    cache serve --data <dir> --web <dir> [--listen 0.0.0.0:8443] [--no-tls] [--public-origin https://host[:port]] [--helper <exe>] [--core-lib <lib>]

## Files and folders

Under the data folder (`/var/lib/cache-app` when installed):

| Path | What |
|---|---|
| `auth.json` | the password hash, the sign-in setting, the registered security keys and the key files' ids and hashes (owner only, written atomically; a change is picked up by the running server) |
| `config.json` | optional: `{"public_origin": "https://your-host-name"}`, the same as `--public-origin` |
| `sessions.json` | signed-in sessions, as hashes, valid for 30 days (owner only) |
| `tls/cert.pem`, `tls/key.pem` | the certificate and key (the key is owner only) |
| `sources.json` | optional: the sources the core opens, a JSON array as the app's `SearchCore.open` sends them, e.g. `[{"kind":"zim","path":"/var/lib/cache-app/app/docs/zims/wiki.zim","index_dir":"/var/lib/cache-app/app/support/indexes/wiki.zim.idx"}]`. Missing means the helper finds them: every `*.zim` in `app/docs/zims` and every folder with a `shard` folder in `app/docs/libraries` |
| `app/support/` | the app's support folder (`getApplicationSupportDirectory` on a phone): the core's databases (`user.sqlite`, `live.sqlite`, `notebook/`), `regions/`, `layers/`, `indexes/` |
| `app/docs/` | the app's documents folder: `zims/`, `libraries/` (one folder per library), `live-defs/` |
| `zims/`, `libraries/`, `index/` | the older folders, no longer read |

## Indexing

With no browser open, the helper indexes what the phone indexes (`server/helper/bin/index_driver.dart`): the keyword index of each
ZIM and library, seals of older indexes, the EPUBs and caption files inside ZIMs (`index_source`), and the PDFs inside ZIMs. The
PDF text comes from MuPDF, through the hidden `cache pdf-text` command that the helper runs for each PDF (`CACHE_PDF_TEXT_EXE`,
which the server sets to itself); the chunks and records are the core's own, so the indexes are the phone's format. Work yields to
the host's heat (thermal zones) and memory (`/proc/meminfo`). Design: `renders/linux-parity/indexing-design.md`.

Pause and Resume (the Catalog's "Pause all" and "Resume", helper op `index.pause`) stop what runs, keeping what it did, and start
nothing until Resume; like the phone's they are kept in memory, so a restart resumes. Design: `renders/linux-parity/library-rest-design.md`.

## The guide library

The setup guide the app bundles is installed on the server with no browser open, so guide search works in a browser as on a phone.
The server gives the helper the package from its web build (`<web>/assets/assets/guide/cache-guide.cache-library`, as
`CACHE_GUIDE_LIBRARY`); after the core opens, `server/helper/bin/guide_install.dart` unpacks it to `app/docs/libraries/cache-guide`
(the steps of the phone's `LibrariesState.ensureGuide`) and replaces it when the app carries another `version`. Not done when
`sources.json` gives the sources (that list is the operator's own).

## The starter map layers

The map layers the app bundles (hillshade, contour lines, the elevation layer from Mapterhorn that route elevation charts and
off-road routing read, imagery, WorldCover and OpenFreeMap) are put in place as on a phone. The server gives the helper the folder
from its web build (`<web>/assets/packages/cache_search/layers`, as `CACHE_STARTER_LAYERS`); before the core opens,
`server/helper/bin/starter_layers.dart` writes each definition to `app/support/layer-defs` when it is missing or differs (the
phone's `installStarterLayers`).

## The helper

The server starts `cache-core-helper` with `CACHE_CORE_LIB` (the core library), `CACHE_APP_SUPPORT` and `CACHE_APP_DOCS`
(the two `app/` folders above) and `CACHE_DATA` (the data folder). It answers these ops over the line protocol (`sharing.*` only with
`CACHE_DATA`):

- **`sharing.*`**: the sharing host (`server/helper/bin/sharing_host.dart`), the one owner of the sync engine on the server: it opens the
  engine on `<data>/sync`, shares the folders of the share table (the phone's share ids on the server's folders), polls the engine's
  status every 2 s into a cache, and keeps `<data>/sharing.json` (the phone's format). It starts with the helper when `sharing.json`
  says sharing is set up, and stops when the helper's input ends. A browser asks it through `sharing.state`, `sharing.setup`,
  `sharing.set_kind`, `sharing.set_item`, `sharing.set_private`, `sharing.link_start` and `sharing.call` (only `link_code`, `unlink`, `set_name`,
  `set_peer_name`, `set_link`, `sync_now`, `share_items`, and `status` from the cache; the keys, `set_secrets` and `take_secrets`,
  are never reachable from a browser). The network settings are the engine's own defaults, as on the phone; nothing here opens a port.
  Shares are removed with `keep_history`, and a gated folder (the notebooks' `photos`) sends only the files the host lists.
- **Notebook sync** (`server/helper/bin/notebook_sync_host.dart`, with `core_notebook_store.dart`): the phone's notebook sync engine
  with no Flutter, over the core's notebooks, keeps `<support>/notebook-share` the same as the notebooks while the Notebooks kind is
  on. The helper is the one writer of that folder. It runs a pass at start and when the core opens, when the engine reports a change
  in the `notebooks` share (import), a moment after any write to the core's notebooks (export) and when the kind is switched on. A
  private notebook stays out of the share until its "Include in sync and sharing" is on (`sharing.set_private`; kept in
  `<support>/notebook-sync/targets.json`). A photo that arrives is stored in `<support>/notebook/photos/<id>.jpg` (and `thumbs/`,
  the same bytes: the helper has no image library). The built-in templates come from the web build (`CACHE_NOTEBOOK_TEMPLATES`).
- **Notes folders** (Obsidian and Logseq on this computer; `server/helper/bin/folder_pick_ops.dart` and `folder_connections.dart`): the
  person picks a folder of the computer Cache runs on in the browser's own folder picker, which lists folders with `devfs.list {path?}`
  (from the home folder of the user Cache runs as, up to `/`; subfolders only, hidden ones left out, each marked `obsidian` when it has
  `.obsidian` and `logseq` when it has `logseq/config.edn`, with whether it can be opened; `io_error` for one that cannot be read). The
  `nbfolders.*` ops (`state`, `connect`, `disconnect`, `pause`, `sync`, `set_tag`, `resolve`) connect a folder, and the helper then
  keeps it the same as the notebooks with the phone's engine over `core_notebook_store.dart` (the phone's triggers: at start, 2 s after
  a write to the notebooks, every 2 minutes; the phone's merge rules and status lines), with no tab open. The connections are kept in
  `<support>/notebook-sync/folders.json` and each one's record in `<support>/notebook-sync/<obsidian|logseq>.json`.

- **`open`** (sent by the server only): the helper builds the core's config with the app's own `buildCoreExtras`
  (`app/lib/search/core_config.dart`) on the server paths, as `SourcesState._defaultExtras` does on desktop Linux, and opens the
  core with it. The server logs `core opened (N sources; config sections: ...)`; the helper's own lines (`[helper] ...`) say
  where the sources came from and which extras it sent (`layers, live, notebook, places, regions, routing, user`). Not done on
  the server yet: the ICU data install (`installIcuData`) and the starter map layers (`installStarterLayers`).
- **`fs.*`**, the browser's only way to the app's files, confined to two roots, `support` and `docs`: `fs.read`, `fs.readString`,
  `fs.write` (atomic: temp file, then rename; makes parent folders), `fs.list`, `fs.stat`, `fs.exists`, `fs.delete`
  (`recursive?`), `fs.mkdir`. Paths are relative, use `/`, and may not contain `..` or leave the root even through a symlink
  (`bad_path`); missing files give `not_found`, other failures `io_error`. Bytes travel as `{"$bytes": "<base64>"}`.
- every other op goes to the core's dispatcher.

- **`history.*`**: the Ask conversations, kept on the server (one JSON file per conversation in `app/support/history/`, no
  SQLite in the helper) so every tab and browser lists, reopens, renames and deletes the same ones. The browser's store is
  `app/lib/history/server_conversation_store.dart`. Ops are in `server/helper/bin/history_ops.dart`.
- **`keys.*`**: the keystore, `<data>/keystore.json` (owner only, outside the `fs.*` roots): the Kagi and data-source keys, video
  tokens and the app PIN. `keys.names`, `keys.set`, `keys.delete`, and `keys.get` for names the phone UI shows (`*.user`) and
  the PIN hash only. A browser hands a key to the engine as a reference, `keystore://<name>`, which the helper swaps for the
  value before the core op runs, so the browser never holds the key. The helper remembers the last `setWeb` and sends it to the
  engine again after `open`. Code inside the helper (the sharing host's `set_secrets` and `take_secrets`) calls the `KeyStore`
  class directly (`get`, `set`, `delete`, `names`). These are not the sign-in keys of `src/keys.rs`. The swap also reaches the
  video ops (`video.call`'s request and `video.jobStart`'s token, which the helper answers itself) and `GET /api/fetch` (a
  reference in `url`, for trying an own data source with its saved key: the server asks the helper's `keys.expandUrl`, which a
  tab may not call). Code on a signed-in page can still use a reference to send a stored key to an address of its own choosing
  (within what the fetch rules allow), so "the browser never holds the key" is about normal use, not a script on the page.

## TLS

By default the server speaks HTTPS. On first start it makes a self-signed certificate (names: localhost, the
machine's name and 127.0.0.1), so a browser asks you to accept it once. To use your own certificate, replace the two
PEM files in `tls/`. To put the server behind your own reverse proxy, run it with `--no-tls` (plain HTTP; the
session cookie then goes without the Secure flag, so keep that port off the open network).
