# Cache

An offline survival and preparedness assistant for phones and computers. Everything runs on the device with no network: a local LLM, a library, Kiwix, maps and routing.

Cache is a framework. No data and no models ship inside the app: people add the sources they want (models, ZIMs, libraries, region packs). The app must never depend on hosting run by the owner, so it can go to the app stores later.

Cache is built to pull data while online and then work offline for long periods, until it can get back online. Data with a clear end date, such as weather forecasts and alerts, carries the time it was fetched and when it stops being valid. Once it has expired, the app and the assistant say so plainly (for example: "I no longer have weather data. We need to go online for more.") instead of using it, and the app refreshes it when a connection returns.

Cache aims to be an all-in-one emergency app: install it, configure it while things are normal, and not find out in a crisis that some other app should have been installed beforehand.

- **Repo:** github.com/zvx-echo6/cache (private)
- **Board:** GitHub project "Cache" (owner zvx-echo6). Status lives on the board.
- **Audience:** the owner, family and close friends first; the app stores possibly later.
- **Decided 2026-10-20 to 2026-10-25.**

## Decisions

**Reticulum implementation update (2026-12-03):** the Sharing and sync transport choice below and the later proposed
Reticulum module describe the original plan. Current 1.2 development instead integrates PRNS Reticulum alongside iroh,
with native Android/iOS Bluetooth adapters. The statement that Reticulum is not used and the proposed separate-process
module are historical, not descriptions of the current implementation. See [the current review](RETICULUM_REVIEW.md)
and [local validation guide](RETICULUM_LOCAL_VALIDATION.md) for recovery work, remaining gaps and acceptance evidence.

| Area | Decision |
|---|---|
| Name | Cache. |
| Assistant name | Not decided yet. |
| App layout | A bottom bar of five buttons: Home (first) and Modules (last) are fixed, and the three in between are the user's choice of pinned modules, defaulting to Ask, Maps and Library. Modules are the big parts of Cache, each like its own app: Library (Kiwix ZIMs and libraries), Maps, Videos (PeerTube), Games, Journal, Tools (the small offline utilities, together in one module), Weather and alerts, and any added later. The Modules screen is a grid of them. Any module can be pinned to one of the bar's three slots, which can be reordered; a full bar offers a swap, never a silent replacement. Home holds shortcuts to anything in the app (a place, a page, a route, a game, a chat, a module), added with Add to Home wherever the user is. Home is customizable with a sensible default: the Ask box, quick actions (Hospital, First aid, Water, Navigate), status cards (weather, alerts, maps, model) and shortcuts; weather and alerts can be switched off, since they go stale off-grid; an Edit Home mode switches blocks on and off and reorders them, with Undo and Reset to default. Status cards never make stale data look current: expired data says "Needs a connection" with its last update, and alerts never show "none active" unless recently checked. Settings is a gear at the top right of Home and of each tab. Layouts travel with Setup sharing. Modules are a framework: each registers its icon, name, screen, downloads and settings, so new modules never change the navigation. Calm screens, one main thing per screen, four themes. Decided 2026-10-26. |
| Advanced settings | Few levers: too many settings make the app overwhelming to use and learn. Every screen works with sensible defaults, and technical settings (for libraries, models, ZIMs, live sources and the rest) sit behind an Advanced section that is closed by default. Decided 2026-10-25. |
| Platforms | Android and iPhone first; Windows later. |
| Framework | Flutter, with native C/C++ libraries called through FFI (and Rust through flutter_rust_bridge for Tantivy). |
| App is a framework | No data or models are bundled. Every source is added by the user or picked from a public catalogue. Nothing depends on owner-run hosting. Decided 2026-10-24. |
| LLM runtime | llama.cpp (GGUF) for every model. LiteRT-LM may be added later for the E models only, if memory needs it. |
| Models | Downloaded in the app from Hugging Face: search the whole catalogue, with each model's size and whether it fits the device. The owner's trained models ("Cached models") are published on Hugging Face under a neutral account and listed at the top of the Hugging Face section. |
| Recommended model | Gemma 4 E2B, uncensored (huihui-ai or TrevorJS; choose by quiz). Optional: Gemma 4 E4B (TrevorJS), Qwen3 8B (Josiefied), Gemma 4 12B. The app recommends the largest that fits the device's RAM; the user can pick any that fits. |
| Network models (optional) | Any OpenAI-compatible model server the phone can reach, on the internet or only on local Wi-Fi (no internet needed): cloud services (OpenAI, OpenRouter, Groq and similar) or the user's own servers (Ollama, LM Studio, llama-server, Open WebUI; Open WebUI's OpenAI-compatible API lives under /api with a key from its user settings, and its models show up as models). Two ways to connect: automatic discovery on the local network (mDNS), or typing an IP address and port (plus an optional API key). Users bring their own key where one is needed. Anthropic and Gemini connectors only if asked for later. A network server provides only compute and the model; all data stays on the phone. Server-side knowledge, documents, RAG and tools (for example Open WebUI knowledge bases) are not used. Search tools and citation checks run on the device, and the setup screen says plainly that questions and matching source snippets go to that server. Only models that pass the tool check can be used (see Tool-capable models). If the server can't be reached, the app falls back to the on-device model if one is installed and says so. The Windows version of Cache can serve its model to phones on the same Wi-Fi, so one computer can be the household's model server. Decided 2026-10-24. |
| Tool-capable models only | Every model, on-device or network, must support tool calls, so the model always decides what to search and every answer can cite the phone's data. On-device: the GGUF's chat template must support tool calls (read through llama.cpp's chat engine); models without it are marked "Not supported" and can't be activated, flagged in Hugging Face search where the template is visible, otherwise checked right after download. Network: on connecting, the app sends one test request asking the model to call a test tool; a model that doesn't return a proper tool call is marked as not supporting Cache's tools and can't be picked (Ollama also reports tool support directly). There is no fallback for models without tool support. Decided 2026-10-24. |
| Assistant tools | Defined in docs/TOOLS.md. Ask uses search, read, nearby, locate, live_data, calculate, act and, when configured and online, web_search. Directions are in Maps. |
| Web search | Offline first with supplemental online. An optional web_search tool, using a provider the user picks and the user's own API key (Kagi first; other providers plug into the same interface). Nothing is built in: no key ships with the app or the repo, and with no key set or no connection, the tool is left out of the assistant's tool list entirely, and the assistant says plainly that it can't search the web, then answers from the offline sources. The offline library is always searched first. Results are marked as from the web with their fetch time. Opening a full page fetches it directly within a short time budget, falling back to the snippet. Decided 2026-10-25. |
| API keys | Every service that needs a key (web search, what3words, fuel prices, traffic and any live source or layer that asks for one) gets it from the user, entered once in the app and kept in the phone's secure storage (Android Keystore, iOS Keychain), never shown again and never sent anywhere except that service. No key is ever built into the app, the repo or the published packs. A feature whose key is missing is simply unavailable and says so; nothing else breaks. Keys live in one place in settings, under Advanced. Decided 2026-10-25. |
| Sharing and sync | A peer-to-peer share and sync system between people's Cache devices, built into the shared Rust core so it works on Android, iOS and Windows alike. Flow: open Sharing; create a Cache identity (a key pair kept on the device) or restore it; tick what to share or sync, from "everything" down to single containers and folders (library sources, map layers and regions, models, videos, saved places, Home, settings, live sources); then two people who have done the same scan each other's QR code, which makes a known link. Private things are never offered: secure or private items (for example private Journal notes) are excluded at the source, so they are never listed, announced or sent. Data moves BitTorrent-style as signed, encrypted, content-addressed chunks (BLAKE3), resumable and verified, from every known peer that has them, so the more people sync, the more sources there are. Transports: local Wi-Fi (peers found by mDNS, no internet needed), the internet (direct connections with hole punching, falling back to relays; addresses published to the Mainline DHT or a lookup service, both configurable, with relays self-hostable), BLE between nearby phones, and mobile data only when allowed by the mobile-data setting. Bulk data never goes over LoRa radios (RNode); Reticulum is not used. Built on iroh (Rust, MIT/Apache-2.0, 1.x; dial by public key, iroh-blobs for chunked BLAKE3 transfer; Android and iOS supported); BLE is a transport we add (iroh reserves a BLE transport id but has none). Devices differ in storage (a desktop may keep everything; a 128 GB phone cannot), so each device chooses what it keeps: the share tree shows every item's size and the device's free space, large items others add appear as available rather than downloading on their own (on phones), a device never fills itself past a reserve and pauses with the reason instead of failing mid-file, and each peer serves whatever subset it holds while fetching the rest from others. Discovery and relays: by default devices publish to and look up from the Mainline DHT and a lookup service at the same time, and use public relays; every Cache device takes part in the DHT. In Advanced, a group can point at its own lookup server (iroh-dns-server) and relay (iroh-relay), both open source and self-hostable, and these addresses travel with a shared setup, so a family prefers its own servers; if all servers disappear, devices still find each other through the DHT online and mDNS or BLE nearby. Running the owner's own lookup server and relay (for example on edge1) is a later deployment decision for the owner. Relays and lookup services only see keys and addresses, never content. The receiving side shows what will change before applying, and API keys travel only if the sender chooses, protected by a passphrase. Open questions for the owner: identity backup (recovery phrase), one-way share versus two-way sync per checkbox (and merge rules for things both sides edit), and whether peers may relay encrypted chunks for each other. Replaces the earlier one-off setup QR/file and Wi-Fi-only device-to-device designs (2026-10-25). Decided 2026-10-28. |
| Answer style | Complete answers are fine. Cache is not the mesh, so the 300-byte mesh limit does not apply. |
| Library | Libraries are vector databases, used as they are: Qdrant collections, opened inside the app by Qdrant Edge (Qdrant's embedded engine, Apache-2.0, in beta). No server, no conversion, no splitting. A library is added from a Qdrant server (address, collection name, optional API key; the app downloads a snapshot of the collection), from a download link, or from a file on the device or SD card. A library comes with a small settings file next to the database, written by whoever builds it: which payload fields hold the title, text, page, source type and link; which points to leave out of search (for example points flagged as junk or replaced); and the embedding model the collection was built with (a GGUF run by llama.cpp), so queries match its vectors. Cache reads it when the library is added and asks nothing. Without a settings file, Cache guesses from common field names and the vector size, and asks only what it can't work out. An Advanced section on the add-library screen shows the same settings, filled in, to change: field mapping, leave-out rules, embedding model, keyword index on or off, and the Qdrant server to update from. Each point's payload decides what its citation shows and opens: for example a transcript point opens its video at the cited time, and a point taken from a ZIM opens that ZIM's article when the ZIM is on the device. A library bigger than the phone's memory must still open, with vectors and indexes read from storage. The app ships no library. The library builder code is to be published on GitHub so people can build their own libraries; this is a to-do before any public release and needs the owner's go. Decided 2026-10-25. |
| Updates | Every source has an update action; what it does depends on where the source came from. Qdrant server: the app sends the collection's segment manifest and downloads only the changed segments (Qdrant partial snapshots). Download link: the app checks whether the file is newer and downloads it whole. Catalogue ZIM: the app checks the catalogue for a newer dated release of the same title and downloads it whole, then uses a ready-made index if one is offered or rebuilds the ZIM's keyword index on the device. Imported file: Replace, choosing the newer file. The old copy stays in use until the new one is downloaded and checked, and the app checks free space first (an update can briefly need room for both). Citations keep working across updates; one whose item is gone says so. Update settings, with defaults for everything and an override per source: how often (off, daily, weekly, monthly), notify only or download automatically, ask before downloads over a set size, Wi-Fi only, only while charging, quiet hours, and Update all now. Android runs scheduled updates within these conditions; iOS runs background work when the system allows (usually overnight while charging), so a schedule there is approximate. Weather and alerts refresh through the same scheduler with their own intervals. Decided 2026-10-25. |
| Browse (Kiwix) | An offline browser: ZIMs open like websites and library items open as pages, with a start page of sites, an address bar, tabs, back and forward, bookmarks, history and one search. ZIMs come from Kiwix's public catalogue, from any other catalogue in Kiwix's catalogue (OPDS) format added as a source, or imported from a file on the device or SD card. ZIMs are used as they are, through libzim / libkiwix. |
| Search | One search box across all ZIMs and libraries, run inside the app by the Rust search core. Keyword search uses Tantivy indexes built on the device: each newly added ZIM is indexed slowly in the background (ready-made indexes for large, popular ZIMs are published with the region packs), and each library is indexed once after download from its mapped text field, unless the library already carries a scored full-text index of its own, which is then used instead. Indexing needs no AI model and no online service. Meaning search uses the library's own vectors through Qdrant Edge, which the search core links as a Rust crate (dense, plus sparse where the collection has them and the device can make sparse query vectors). All results merge into one ranked list; the assistant uses the same search. Decided 2026-10-25. |
| Videos | Video source connectors, starting with PeerTube through its official REST API (with login where the instance needs it). Browse and search a connected instance, stream when online, and download videos for offline use where the instance allows downloads, choosing the resolution (or audio only) to save space. Downloaded videos play offline. The assistant can cite transcript points from a library and open the video at the cited time, offline if downloaded, otherwise streamed. Optional YouTube connector, online only: the user follows in-app instructions to connect with their own YouTube Data API key; it can search, play in YouTube's official embedded player and bookmark. No YouTube downloads (YouTube's terms forbid them, and store rules reject downloaders); the assistant can cite bookmarked YouTube videos by title and description only. Only sources with an official API; no scraping. Decided 2026-10-24. |
| Maps | Offline first with online on top, like OsmAnd, and built as a framework: Cache knows kinds of layers and how to make them, never any one server. Every layer is an entry in a layer catalogue: a definition file (data, never code) that records what the layer is, its licence and attribution, where it covers, its original public source (address and format), the recipe that turns that source into something the map can draw, whether it may be kept offline, and how often it updates. The app shows the catalogue with a Download button per layer, for the current region or a drawn area, with its size shown first; "Download a region" is a preset bundle of layers. The recipes are a fixed set of built-in transforms: use tiles as-is; elevation to hillshade, drawn on the phone; elevation to contours, generated on the phone; a large raster cut to the chosen area on the phone (for example land cover); vector data built into vector tiles by a builder; online-only live tile services. Layers whose source must be processed ahead (for example public lands, Forest Service trails, MVUM, BLM routes) are built by recorded recipes in the public packs repository, run on GitHub Actions from the official sources, and published as PMTiles to a tile host; nothing depends on anyone remembering how a file was made. The app streams any layer from its host when online, caches what is viewed, and downloads it for offline use from the same file. Full parity with every kind of layer and feature the reference server has, in 1.0: base map, hillshade, contours, land cover, public lands, Forest Service and BLM trails and roads, MVUM, satellite and traffic (online only where their terms say so), places and geocoder, nearby, road and off-road routing, and turn-by-turn navigation. The same downloaded layers feed off-road routing, so downloading them for an area equips routing there too. One map layout for 1.0: the OpenMapTiles layout OpenFreeMap uses, with one style per theme built from a colour palette; a second style in the Protomaps layout, from the same palettes, serves servers that use it. Map fonts ship with the app. Simple: "Download a region". Advanced: add or edit layer definitions and every source address by hand, which is how a user points Cache at their own server. A layer or service that needs a connection says so instead of disappearing. Decided 2026-10-25. |
| Off-road routing | The reference server's unified off-road search (its Auto routing) ported faithfully to Rust in the core, not redesigned: a 30 m grid search over foot, bike (2w), ATV (4w) and 4x4 (vehicle), switching modes at parking lots, trailheads and road ends, costed from slope, land cover, trails and roads, land access (strict, pragmatic or emergency), wilderness rules and MVUM vehicle rules with their season dates. Its data comes in the region pack as one off-road file made by a desktop pack builder. Checked against the reference server on fixed test routes (answers within 3%). Outside the US, land access and MVUM data are missing and the assistant says so. Precomputed shortcuts for very long trips (the reference server's HPA) follow the reference server: when the reference server uses them, Cache does too, as part of parity. Built before training, so the model learns Cache's own output. Decided 2026-10-25. |
| Navigation | Works like a real maps app, following the phone's GPS: the map follows position and heading; the next turn and its distance stay on screen, with spoken prompts from the phone's offline text-to-speech; arrival time and distance remaining update while moving; leaving the route recalculates it on the phone, offline; off-road legs give bearing, distance and climb to the next point and recalculate when off course; it keeps running with the screen locked, as a background navigation service. GPS matching, progress and off-route detection live in the Rust core, so the screens and the assistant see the same state. Decided 2026-10-25. |
| Regions and downloads | Works like OsmAnd's Maps & Resources: three tabs, Downloads (the catalogue), Local (what is on the device, sorted by size, with deactivate, update and delete) and Updates (grouped, Update all, monthly map releases), all under the general update settings. Regions come at every geographic scale and overlap freely: multi-state (Pacific Northwest, Intermountain West), states, sub-state regions (Southern Idaho, Central Idaho, Northern Utah, SoCal, NorCal), valleys and metros (Salt Lake Valley, Los Angeles), counties (Twin Falls County, Orange County) and cities (Twin Falls). Official boundaries come from the US Census (states, counties, places, metro areas); informal regions are data, defined as unions of counties in an editable file. The catalogue is a browsable tree with search. A region is a bundle: base map, hillshade and contours, the built layers, road routing, off-road data, places, its wiki pack and its weather; "Download Idaho" takes the whole bundle, or the parts can be picked, and "Download this area" stays for a drawn box. Downloads never duplicate: every layer is stored once on the device as tiles, a region only fetches tiles not already there, and deleting a region removes only tiles no other region needs; the size shown before downloading counts only what is new. Viewing an area with nothing downloaded offers a quiet "Download <region>?". Decided 2026-10-25. |
| Places | Modelled on the reference server's places: names and categories from Overture and OpenStreetMap, filled in with phone, hours, website and brand, plus each place's Wikidata id, a short summary, and its Wikipedia and Wikivoyage article titles, matched by ids (OSM Wikidata tags and Wikipedia's official coordinate data), not by guessing. A place card shows those details and "Read about it". Drives nearby, locate, place search and navigate's destinations. Decided 2026-10-25. |
| Wiki packs | Each region has a small wiki pack: a ZIM of just the Wikipedia and Wikivoyage articles for places in that region (text and a lead image), built by a recorded recipe from Kiwix's official full ZIMs (never from Wikipedia's servers) and hosted with the other built data. "Read about it" opens the article from the full Wikipedia or Wikivoyage ZIM when installed, else from the region's wiki pack, else online. When a full ZIM is installed, the region wiki packs are not downloaded, so nothing is duplicated. Downloading a region also sets up its weather (forecasts for its towns) and alerts (for its area), refreshed on the schedule and shown with their age offline. Decided 2026-10-25. |
| Chat history | Like the Claude and ChatGPT mobile apps: every conversation is kept on the device and survives restarts, in a list with New chat, search over titles and text, pinned chats, and grouping by date; rename, pin and delete (with undo). A new chat is titled from its first question, then retitled by the model after the first answer. Reopening a chat shows it as it was, with working citations, and continues it with the same source numbering (the core saves and restores each conversation's numbering). Export a chat as Markdown. Delete all conversations sits under Advanced. Decided 2026-10-26. |
| Journal | A personal log module, fully offline: dated entries with text, photos and the phone's position (and place name from the offline places data), for things like where supplies are cached, trip logs and incident notes. Entries show on the map as pins and are searchable. Kept on the device; included in setup exports only when the user chooses. Decided 2026-10-26. |
| Offline tools and games | Proposed — not approved for 1.0 timing: after the core works end to end on a phone, a Tools module (the small utilities together, in one module) that replaces apps people forget to install (compass, torch and SOS strobe, level, ruler, unit converter, sun and moon times, altitude, stopwatch and timer, QR scanner, first-aid, knot and Morse reference cards, checklists), and a small Games set: chess against a bot (with Cache coaching) or pass-the-phone two-player, tic-tac-toe (bot or pass-the-phone), solitaire and 2048. Emulators for legally owned games are parked. Cache's own licence must be decided before any GPL component (for example Stockfish or some emulator cores) is added. The owner's idea, 2026-10-26: Cache stands in for small apps a person forgot to install. |
| Region packs and hosting | No paid storage beyond a few dollars a month, and nothing served from owner-run machines. Layers from public hosts are used straight from them: base map from OpenFreeMap (online streaming, and "Save this area" offline downloads within its terms: each download at most 3,000 tiles or 50 MB, at most 4 parallel requests, with an app User-Agent), elevation from Mapterhorn (tile endpoint for streaming, PMTiles area extracts for offline, as its Data Access page documents), land cover from ESA WorldCover's public files. Layers Cache must build go to a Cloudflare R2 bucket as PMTiles, read by the app with byte-range requests (free downloads; storage $0.015/GB-month, first 10 GB free). Prepared files that are downloaded whole (road routing tiles, the off-road file, places) go to GitHub Releases in the public cache-packs repository (free; each file under 2 GiB, split where larger; no limit on total size or bandwidth). Where each layer and pack lives is just an address in its definition, so anyone can host their own. Builds run on GitHub Actions; continent-sized ones run on the owner's machines and are only uploaded. OSM data needs ODbL attribution in the app's credits, as do other sources' licences. Decided 2026-10-25. |
| Map data sources | Starter catalogue, each entry from its original public source: base map, OpenFreeMap (OpenMapTiles layout, from OpenStreetMap); elevation, hillshade and contours, Mapterhorn (Terrarium-encoded tiles: worldwide at 30 m, USA at 10 m; open data from many national sources, attribution "© Mapterhorn"); land cover, ESA WorldCover 2021 (CC BY 4.0); public lands, USGS PAD-US; Forest Service trails and roads, USFS official data downloads; MVUM, USFS official MVUM downloads; BLM trails and roads, BLM's official download (to be found, since the reference server's source was not recorded); satellite, Esri World Imagery (online only, terms to check); traffic, TomTom with the user's own key (online only); places, Overture Maps and OSM; roads, routing and geocoder, OSM regional extracts (Geofabrik). No public host offers ready-made Valhalla tiles, so the packs carry them. |
| Coordinates | Offline, for any point (with copy) and accepted in map search: latitude/longitude (decimal and degrees-minutes-seconds), USNG/MGRS, and Plus Codes (Open Location Code). what3words through its official API (Flutter package `what3words`) when online: words for a point, words accepted in search with autosuggest; words for saved places are cached for offline. The what3words offline SDK is a paid licence and is not planned. The API key is never committed to the repo. Decided 2026-10-24. |
| Live sources | An on-device source engine for online data the app pulls before going offline, modelled on a self-hosted API broker. A source is a definition file (data, never code): URL template, API key alias, static headers, refresh interval and validity (when the data expires), quota caps per minute, day and month, and a field mapping that says which JSON fields are name, value, place and time. Fetch once and share across the map, Home cards and assistant tools; concurrent requests coalesce into one fetch; keys live in the phone's secure storage (Android Keystore, iOS Keychain), entered once and never shown again. When an upstream fails, the last good copy is shown "as of" its time; once past its end date the app and assistant say it has expired and needs a connection. When online, sources for saved places refresh on a schedule. Source definitions are added or shared like other sources; a starter catalogue is offered like the ZIM catalogue, never built in. Each source definition states whether it needs an API key. Sources that need no key (for example NWS, SWPC, USGS, WFIGS, Celestrak, Open-Meteo) work out of the box after setup; sources that need a key are opt-in, with step-by-step setup instructions in the app, and each user brings their own key. A Conduit server can itself be a source. The assistant reaches every source through the one `live_data` tool, citing its source and age. Decided 2026-10-24. |
| Weather | Cached forecasts from Open-Meteo, as a live source. When online, the app downloads forecasts for saved places and the current area (hourly for a few days, daily up to about 16 days); offline it shows the cached forecast with its age stated plainly. The weather source, through the `live_data` tool, returns the cached forecast as a numbered source, so the assistant can answer and cite it, and says so when a question is past the cached range or nothing is cached. Once the cached forecast has run out, it says plainly that it no longer has weather data and needs to go online for more. Source: Open-Meteo's public API by default (free for non-commercial apps without subscriptions or ads; limits per IP of 10,000 calls a day, 5,000 an hour, 600 a minute; data under CC BY 4.0, attribution in the app's credits), or a self-hosted Open-Meteo added as a source. No weather model runs on the phone. Weather alerts are online-only and the last ones are shown "as of". Decided 2026-10-24. |
| Fuel prices | Live sources, in the US EIA format only. The app has one fuel-price source built against EIA's official API (weekly retail prices by area and grade, with period and series ID; free key), and that format is Cache's fuel-price format. The source's address can be changed to any EIA-compatible endpoint, so other providers are added by a translator that serves their data in the EIA format; translators live outside the app (for example next to a Conduit server) and nothing about them is in this repo or any store build. Online per-station prices from third-party place services were dropped on 2026-11-23: Cache uses only its own open data for places. Prices carry their period and expire like weather; they are cited through the `live_data` tool. Decided 2026-10-25. |
| Starter emergency catalogue | Source definitions offered in the catalogue, based on the feeds a self-hosted API broker already serves: NWS alerts, SWPC space weather, wildfires (WFIGS incidents, FIRMS hotspots), avalanche forecasts, USGS river gauges, USGS earthquakes, road conditions (511 / WZDx), TomTom traffic, satellite passes (Celestrak), utility outages (Idaho Power), Open-Meteo weather, EIA fuel prices. Users elsewhere add their own region's feeds. |
| Alerts | The alerts source refreshes while online; each alert's area is matched against the current location and saved places, and a match raises a notification (for example "Wildfire near Home: prepare to evacuate", with its time). "Ask about this alert" opens Ask with the alert attached as a numbered source; the assistant then searches the library and ZIMs (evacuation checklists, wildfire preparation, go-bag lists) and can use weather (wind) and maps (routes, shelters) to build a cited, alert-specific answer such as what to grab. New alerts arrive only while connected; offline the last alerts show with their age and expire like other dated data. Decided 2026-10-25. |
| Repeaters | Users import repeater lists they already have (for example a CHIRP CSV or a radio programming file); imported repeaters show on the map and in nearby, and the assistant can cite them through the `live_data` tool. The RepeaterBook API is not used: its terms forbid apps from working as repeater directories, maps or nearby finders, and forbid offline bundling, without written permission. Decided 2026-10-25. |
| Distribution | Android: APK sideload. iPhone: TestFlight, through the Apple Developer Program (no device IDs to register). |
| Build machine | Android and Windows: a Windows build machine (Flutter, Android SDK, phone over USB). Release builds run in GitHub Actions. |
| iPhone builds | GitHub Actions macOS runners: the workflow runs `flutter build ipa`, signs with a distribution certificate and provisioning profile kept in the repo's Actions secrets, and uploads to TestFlight with an App Store Connect API key. No Mac needed: the signing request is made with openssl. The iPhone job runs only on demand (manual trigger), not on every push, because macOS runner minutes cost about 10x Linux. Decided 2026-10-24. |
| Licence | AGPL-3.0-or-later for Cache's code (GPL-3 is the floor because of libzim and Xapian, GPL-2.0-or-later, plus Apache-2.0 components; AGPL chosen because Cache will have network roles: the Windows household model server and possible off-grid relays). Data keeps its own licences; OSM-derived packs are ODbL. iPhone App Store compatibility to be checked before the first iPhone build. Copyright held by Happy Little LLC. Decided 2026-10-26. |

## Device tiers

| Model | Q4 GGUF | Who gets it |
|---|---|---|
| E2B (recommended) | 3.4 GB | phones with 6-8 GB RAM |
| E4B | 5.3 GB | 8 GB phones (at the edge), 12 GB phones |
| Qwen3 8B | 5.0 GB | 12 GB phones, laptops |
| Gemma 4 12B | about 6.7 GB | 12-16 GB phones, Windows and Mac computers |

Test phones: Pixel 8 (8 GB, Tensor G3, weakest), iPhone 15 Pro Max (8 GB, A17 Pro). Context on 8 GB phones: 4-8k tokens. Until a phone is at hand, Android is tested on an emulator (`cache_test`, Pixel 8 profile).

## Cache 1.0

Everything in this plan stays in it, but the work is ordered so a usable app reaches the family's phones first. Cache 1.0 is the line; everything else is labelled 1.x and comes after. Decided 2026-10-25. PeerTube moved into 1.0 on 2026-10-25 at the owner's request.

**In 1.0**
- Step 1: chat with the tool loop and citation check.
- Step 2: libraries (Qdrant collections through Qdrant Edge), updates and update settings.
- Step 3: Browse (ZIMs and library items, Kiwix catalogue, import).
- Step 4: one search across ZIMs and libraries.
- Step 5: model library (Hugging Face, Cached models, tool check). The network model connector is 1.x.
- Step 6: the assistant's brain (training for tool use and citations).
- Step 7: region packs for a baseline set of regions chosen by the owner. The worldwide pack pipeline is 1.x.
- Step 8: the live source engine with weather and alerts (including the alert flow), with expiry. Fuel prices and the rest of the emergency catalogue are 1.x.
- Step 9: maps at full parity with the reference server (every kind of layer and feature the reference server has, online and offline as the Maps row says), place search, nearby (hospital, ER, fuel, water and the rest), latitude and longitude. USNG/MGRS, Plus Codes, what3words and imported repeaters are 1.x.
- Step 10: road and off-road routing, and turn-by-turn navigation.
- Step 11: iPhone.
- Step 12: Videos, PeerTube part: connect to an instance (login where needed), browse and search, stream when online, offline downloads with resolution choice, offline player, and citations of transcript points that open the video at the cited time. The YouTube connector is 1.x.
- Step 13: sharing and sync (identity, share tree, QR-linked peers, chunked peer-to-peer transfer over Wi-Fi, internet and BLE).

**1.x (after 1.0)**
- Network models (local Wi-Fi or internet), including Windows Cache as a household model server.
- Fuel prices (EIA, translators).
- The rest of the starter emergency catalogue (earthquakes, river gauges, avalanche, space weather, wildfire hotspots, road conditions, traffic, satellite passes, outages).
- Coordinates beyond latitude and longitude: USNG/MGRS, Plus Codes, what3words.
- Imported repeater lists.
- The worldwide region pack pipeline.
- The optional YouTube connector (step 12).
- The Windows version.

## Build order

Each step ends with something usable on a phone. Riskiest first. Updated 2026-10-24.

1. **Chat on the phone.** Flutter app with a chat screen running uncensored E2B in llama.cpp, fully offline. Proves the model on the Pixel 8 and the iPhone 15 Pro Max. Built inside the app shell from the mockups (four tabs; tabs other than Ask are placeholders). It includes the tool loop and citation check: the model calls a search tool, results come back tagged with numbered IDs, the model cites them, and the app shows only citations that match a real result (others are dropped and the answer is marked as not from your sources). Citations always open local content: each result's ID maps to its local address (ZIM article, library page, map point), and the model never writes the links. A small test-only search tool with test data proves this; nothing ships with it. The chat engine has a pluggable model backend (llama.cpp now, remote connectors later) so the tool loop and citations work the same with either. Code and builds on the owner's desktop in `C:\src\cache`.
2. **Library.** Open a library (Qdrant collection) through Qdrant Edge: add it from a Qdrant server, a link or a file; read the library's settings file (field mapping, leave-out rules, embedding model as a GGUF in llama.cpp), with the Advanced section to change them; answers cite from each point's payload. Proven first with a small collection, then with one bigger than the phone's memory. Updates (partial snapshots from a Qdrant server, newer files from links, Replace for imported files) and the update settings and scheduler are built here and reused by every later source.
3. **Browse.** The offline browser: ZIMs open like websites and library items open as pages. Kiwix's public catalogue (showing mini, no-pictures and full variants with sizes), added catalogues (OPDS), import from a file; start page, tabs, bookmarks, history. Web links the model writes (for example Wikipedia URLs) open the local ZIM copy when one exists, otherwise they are marked not available offline.
4. **Search.** One search box: Tantivy (Rust) keyword indexes built on the device for ZIMs and for libraries (from the mapped text field, unless the library has a scored full-text index of its own), merged with meaning search through Qdrant Edge in the same Rust core. Background indexing on the device; ready-made indexes for large ZIMs published with the region packs.
5. **Model library.** Hugging Face search and download inside the app, with size and RAM fit. Cached models (the owner's trained models) listed at the top. Also the optional network model connector (OpenAI-compatible, local Wi-Fi or internet; mDNS discovery or IP address and port), picked here as on-device or network. Tool check for every model (on-device and network); only models that pass can be used.
6. **The assistant's brain.** Train E2B on a Cache version of the reference assistant's training course (same tool use, complete answers), quiz it, then wire its tools to the library, Kiwix and search. Then E4B, 12B, and last Qwen (needs the course converted to ChatML). Published on Hugging Face as Cached models.
7. **Region packs.** The build pipeline from public open data (see Map data sources) and publishing to Hugging Face datasets. Baseline regions chosen by the owner.
8. **Live sources.** The on-device source engine (definition files, fetch once and share, coalescing, quotas, secure key storage, validity and expiry, scheduled refresh when online, field mapping), the starter emergency catalogue, Home status cards for live data, and the `live_data` tool with the weather source (cached Open-Meteo forecasts per place, with their age) and the alerts source. Alert matching against location and saved places, notifications, and "Ask about this alert".
9. **Maps.** Offline maps from region packs at full parity with the reference server: basemap, hillshade and terrain, land cover, land ownership, places, geocoder, nearby (MapLibre + PMTiles). Coordinates: lat/long, USNG/MGRS and Plus Codes offline; what3words online with cached words for saved places. Imported repeater lists on the map and in nearby.
10. **Routing and navigation.** Valhalla road routing on the device (Valhalla 3.7.0 behind a small C shim in the core); the reference server's off-road Auto search ported to Rust, with the region pack builder and parity tests against the reference server; then turn-by-turn navigation from the phone's GPS (progress, spoken prompts, off-route recalculation, background service). Maps uses the on-device route engine. Ask names and cites the destination so the person can open it in Maps.
11. **iPhone.** Same app on iOS, built and sent to TestFlight by a GitHub Actions macOS workflow.
12. **Videos.** PeerTube connector (official API, login), browse and search an instance, streaming, offline downloads with resolution choice, offline player, optional YouTube connector (online only: search, play, bookmark; user's own API key with in-app setup instructions), citations of transcript points that open the video at the cited time.

## Size and compression

- Measure each layer's size per region in step 7 and choose compression per layer; show sizes per layer in the download screen.
- Terrain: LERC within about 1 m of error, 30 m resolution, fewer tiles over flat ground.
- Land cover: 30 m for off-road routing, run-length or zstd compression.
- Basemap: build to zoom 14 and overzoom beyond it; drop fields the app never shows.
- Places: only the columns the app uses, columnar with zstd.
- Valhalla: leave out transit and other unused data.
- ZIMs: offer the mini, no-pictures and full variants with their sizes.
- Libraries: used as they are. Any compression (for example Qdrant's own vector quantization) is set by whoever builds the collection.
- Tantivy: no word positions on fields that never need phrase search.
- Large files (ZIMs, libraries, region packs) can live on an SD card where the phone has one.
- Videos: download at a chosen resolution or audio only; show the size before downloading.

## Known facts from testing

- Gemma 4 E2B, E4B and both E2B uncensored variants train cleanly on the reference assistant's training course with the box's pinned env (2026-10-21): same token ids as the 12B tokenizer, assistant-only masking correct, llama.cpp converts to Q6_K. On one H100: E2B about 2.35 h, E4B about 2.7 h for 881 steps. Prep files: `/mnt/mesh-train/export/recorded-training-candidates-20261020-v25b/small-gemma-prep/`.
- Gradient offload is hard-coded in the trainer (`train_gemma_trajectory.py:465`, `use_gradient_checkpointing='unsloth'`); worth testing off on a machine with spare GPU memory.
- Trained Josiefied Qwen3 8B models exist (`mesh-8b-tuned` r1-r3), but on the older passages course, not the current tool course.
- Stock E2B on an iPhone (PocketPal, 2048 context): a well-organised answer with confident factual slips. Library grounding is the fix.
- The build machine (2026-10-24): Windows 11 Pro, Ryzen 7 3700X, 64 GB RAM. Flutter 3.44.8, Android Studio 2026.2.1, Android SDK 37, NDK 28.2, CMake 3.22; `flutter doctor` clean; emulator acceleration (WHPX) works.

## To check before the step that needs it

- Whether Open WebUI's OpenAI-compatible API passes the phone's tool definitions through to the model; if not, Open WebUI does not qualify (step 5).
- Protomaps' terms for downloading regions from their planet builds (step 7).
- Overture places size per region, to keep packs a sensible size (step 7).
- Open-Meteo's terms for app-store distribution (their terms name free apps without subscriptions or ads as non-commercial but don't mention app stores), and the licence of the self-hosted Open-Meteo software (step 8).
- EIA API terms (step 8).
- Qdrant Edge: opening a collection bigger than the phone's memory (vectors and indexes read from storage, not RAM), loading snapshots from current Qdrant server versions, and API changes while it is in beta (step 2).
- Whether sparse query vectors (for example bge-m3's sparse vectors) can be made on the device through llama.cpp; if not, libraries are searched with dense vectors only (step 2).
- Tantivy index build time and size on a phone for a large library (millions of points), and whether building it on a computer and copying it over should be offered (step 4).

## Planned: standalone offline web app from a local server (not started)

Added 2026-12-26 at the owner's request. Planned only. No work starts until the owner says go, and it has no release slot yet.

**Goal.** Someone with a stock iPhone, iPad or Android phone, who has never installed Cache, connects to any running copy of Cache that offers its emergency deployment option, over Wi-Fi or a hotspot with no internet. That host can be an Android phone or iPhone running a hotspot, or a Linux device such as a Raspberry Pi. Every Cache install can be the place people connect to. Android visitors install the full app straight from the host (APK). iPhone and iPad visitors install Cache to the Home Screen as a web app (PWA). Either way they download the offline content they choose, and leave. From then on Cache works on its own: hundreds of miles away, after the app is closed, and after the phone restarts. The server plays no part after the download.

**Scenario.**
1. Join the hotspot.
2. Scan a QR code or open the local site.
3. Install to the Home Screen.
4. Open the installed app.
5. Choose content packages.
6. Download them.
7. Cache checks that everything it needs is stored on the phone.
8. Cache says it is safe to disconnect.
9. The person leaves.

There is no internet at any point.

**Architecture.**
- A new deployment target, the standalone PWA. It sits alongside native Android, native iOS, the Linux server with browser client, and the Raspberry Pi server.
- Today's browser client hands much of its work to the Linux host: the API, the Dart helper and the native core. The standalone PWA runs the supported features inside the browser instead.
- It reuses the existing Flutter code, branding, themes, logic and data formats, with platform abstractions where needed. It is not a separate app.
- Native and Linux features must not get worse.

**The web app itself.**
- Installable, opens standalone, with Cache's icons, themes and phone and tablet layouts.
- A complete offline shell with its own service worker. The Flutter runtime, fonts, icons, JavaScript and WASM are all hosted locally: no CDN, no required network calls, no login, no telemetry.
- Cold starts offline after the browser is killed and after a reboot.
- Missing capabilities handled gracefully.
- Versioned updates that keep downloaded content.
- Flutter's default web build is not assumed to be enough offline.

**Storage on the phone.**
- Evaluate Cache Storage, IndexedDB, OPFS, WebAssembly, Web Workers, and the StorageManager persistence and quota APIs.
- Packages of several gigabytes where the browser allows.
- Space estimate, a persistent-storage request, and low-space warnings.
- Downloads: chunked, resumable, using HTTP Range, checked with SHA-256, recovering from interruptions, with bounded memory (a large archive is never loaded whole into RAM).
- Packages: switched in atomically, removable one at a time, versioned. Evicted data is detected and recovered.
- Export and re-import through the Files app, evaluated as a backup.
- No promise of permanent storage where the operating system can't guarantee it.

**Features, in priority order.** Every current feature is checked for whether it can run in the browser alone.
1. Shell, library browsing, local full-text search, PDF, EPUB and text reading, first aid, notebooks, bookmarks, download and storage management, preparedness guides.
2. Kiwix ZIMs (Wikipedia, Wikivoyage), offline vector maps and downloaded regions, GPS, saved places, offline place search, offline routing where feasible, and downloaded audio and video. Look at Kiwix JS, libzim WASM, SQLite WASM, MapLibre and PMTiles. Prefer today's package formats; where the browser can't read them, the server prepares browser-ready packages.
3. Local LLM (WebGPU or WASM), document question answering, offline embeddings, peer-to-peer exchange, local messaging, and Reticulum gateways when one is in reach. Each is investigated separately and none blocks priority 1.

Every feature is labelled as either running on the phone or needing a server, a radio gateway or the internet.

**Emergency deployment mode on every Cache install.** Every copy of Cache can switch on an optional public mode and become a distribution point: the Linux and Pi server, Android, iPhone and iPad, and the desktop versions.
- What each visitor gets:
  - **Android visitors get the full native app**: the host serves the Cache APK for direct install (sideloading), with simple steps for allowing installs from the browser. The PWA stays as a fallback where sideloading is blocked.
  - **iPhone and iPad visitors get the PWA**, because iOS allows no app install outside the App Store.
- Any host can serve both. An Android host carries its own APK. An iPhone or Linux host carries the APK as a package so it can hand it to Android visitors. The APK is signed with the normal release key, so the copy is checked before install.
- Each host also serves the content packages it already holds, from the same catalogue format.
- Where the platform allows, it runs its own hotspot or uses the current Wi-Fi.
- To research per platform:
  - running a local web server and hotspot on Android, including in the background and on battery;
  - what iOS allows (a server only while Cache is open in the foreground, Personal Hotspot limits);
  - how many clients a phone can serve at once.
- The mode is off by default, and it shows clearly while it is on.

The mode is kept separate from any existing authenticated interface. It provides:
- an onboarding page with a QR code and per-platform install steps;
- the PWA itself;
- a content catalogue with descriptions, versions and sizes, plus integrity manifests;
- resumable downloads for many clients at once, with bandwidth limits;
- admin control over what is published;
- working with no WAN at all.

Only explicitly published packages are served. Private notebooks, chats, credentials, personal libraries and admin APIs are never exposed.

**HTTPS: the hard problem.** Service workers need a secure context, and the phone has never seen this network. Plain HTTP, self-signed certificates and clicking through warnings are not assumed to work. Trust certificates are never installed silently, and device security is never weakened. Options to research:
- a publicly trusted certificate issued before the outage;
- local DNS pointing an owned domain at the server;
- the certificate expiring during a long outage;
- how phones validate certificates offline;
- optional, explicit local trust;
- iOS and Android differences;
- captive-portal browser limits;
- no external DNS or NTP.

The outcome is the most practical answer for short outages and for years offline, with the limits written down honestly.

**Onboarding.** For a non-technical person in an emergency, six steps: install, open from the Home Screen, choose content, download, verify, ready to disconnect.
- On iOS, Safari and Home Screen apps keep separate storage, so big downloads run inside the installed app.
- A clear offline-readiness indicator. It shows ready only after checking the shell, the runtime, the chosen packages and the local indexes.
- A way to test offline before leaving.

**Acceptance.** The main test:
1. Start with a stock device that has never had Cache, and a server cut off from the internet.
2. Join its Wi-Fi, install the PWA and download packages.
3. Turn off Wi-Fi and cellular, kill the app, and reopen it. Search and read documents, open maps where supported, and create and read notebook entries.
4. Restart the device and repeat step 3.
5. Reconnect and update a package without losing user data.

Also tested: interrupted downloads, insufficient storage, corrupted packages, storage eviction, the server vanishing mid-download, app updates, several clients at once, long offline periods, certificate expiry, and no external network calls. Full iOS acceptance needs a physical iPhone and iPad. Automated browser results are reported separately from device checks.

**First deliverable when it starts.** An assessment covering:
- browser dependencies;
- a feature compatibility matrix;
- the recommended architecture;
- the storage and data-format strategy;
- the HTTPS and onboarding strategy;
- phases;
- limits and risks.

Then a vertical slice: install, package download, local search, reading, and a fully disconnected cold start. After that, the remaining feasible phases.

## Open questions

- Which E2B variant (huihui-ai or TrevorJS) becomes the recommended model: decided by the quiz.
- When the Windows version (and its model server for phones on the same Wi-Fi) gets its own build step.

## Proposed — not approved

- "Lighter model, longer battery" switch in settings.
- Custom-area (draw a box) map packs, after the standard region packs.
- Voice conversations in Ask (the owner wants to look into this).
- Import your own video files from the phone or SD card, to play offline.
- "My supplies": a list of what the user has on hand, so alert checklists can say what is missing (the owner considers it scope creep for now).
- A tick-off checklist saved with an alert.
- Point family phones at a self-hosted API broker for sources that need keys, so the keys stay on the server and quotas are shared.
- Build road routing on the phone from an OSM file (Advanced), for people who want their own region without a computer.
- One shared Rust implementation of the off-road search for both the reference server and Cache, so the two never drift apart.
- Community modules: a module template, a developer pipeline and a module store, so anyone can build modules and install them from a git link, with module signing and a trust mark. Data-only modules (definition files) install from a link on every platform. Modules that run code run as separate programs talking to Cache through a documented local interface (this keeps licences separate and is the permission boundary); they install from a link on Android and desktop, and are built in at build time on iPhone, since Apple forbids downloading executable code. A Reticulum module is a candidate: the official RNS package, unmodified, run as its own process, never ported or rewritten. Not approved; the owner to decide how. (The owner's idea, 2026-10-26.)
- NFC sharing: tap two devices to share a setup or start a device-to-device transfer; on iPhone, NFC would likely only start it, with the data over Wi-Fi. (The owner's idea, 2026-10-26.)
