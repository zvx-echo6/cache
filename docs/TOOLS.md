# Cache Ask tools

Ask exposes these tools in order when their data and capabilities are available: `search`, `read`, `nearby`, `locate`, `live_data`, `calculate`, `act`, `web_search`.

## Conventions (all tools)

**Numbering.** The app numbers every source the assistant sees across the whole conversation: the first
search's results are [1]..[5], the next tool's sources continue from [6], and a source seen before keeps its
number. Tools never number anything themselves; the numbers shown below are what the model sees after the app
has numbered them. The model cites with [n]; citations that don't match a number shown in this conversation are
dropped by the app.

**Two result shapes.**
- `search`, `read` and `web_search` return plain text (cheapest in tokens).
- Every other tool returns one JSON object. Each citable item in it carries `"n"`.

**Availability.** `nearby` lists categories from the installed places data and the user's point lists. `live_data` lists downloaded source definitions. `act` appears after the app publishes actions. `calculate` needs no installed data. `web_search` appears only when a key is configured and the phone is online.

**Directions.** Ask finds a place with `locate` or `nearby` and cites it. The user taps the citation, then taps Directions in Maps. Ask gives no route, turns, road distance or travel time.

**Errors (every tool).** `{"ok": false, "error": {"type": "<code>", "detail": "<short text>"}}`. Shared codes:
`bad_arguments`, `no_location` (the tool needs a place and none was given or known), `not_set_up` (the needed
data, such as a map region or the alerts source, isn't on the phone), `internal`, and these, added with the
tool framework:
- `fetch_failed`: a download or network request failed (no connection, timeout, the server refused);
- `quota`: the provider's usage limit is reached;
- `key_missing`: an API key the tool needs is not set;
- `bad_response`: the provider answered with something the tool cannot use.

A tool may also put fields at the top level beside `error`. For example, `live_data` adds `not_refreshed`. `detail` is left out when empty.

**Dated data (live sources).** Every `live_data` result carries, once at its top level (not on each item):
- `fetched_at`: local time it was downloaded, ISO 8601 with offset;
- `valid_until`: local time after which it must not be used;
- `age`: plain words, e.g. "2 hours old", "3 days old";
- `expired`: true once `valid_until` has passed.
When everything requested has expired or nothing was ever downloaded, the tool returns
`{"ok": false, "error": {"type": "expired" | "no_data", "detail": ...}}` and the assistant says so plainly,
e.g. "I no longer have weather data. We need to go online for more." It never answers from the stale data or
from memory. When due data was not refreshed, `not_refreshed` says why (see live_data).

**System prompt context.** The app puts the current local date and time, and whether the phone's location is
known, into the system prompt. When the location is known, tools that take a place default to it.

**Limits.** At most 3 tool rounds per answer. Context is 8,192 tokens, so results are kept short.

---

## Tool contracts

### search

```json
{"type": "function", "function": {
  "name": "search",
  "description": "Search the offline library and reference articles (encyclopedias, manuals, medical and how-to guides) on this phone. Returns up to 5 numbered results. Use it before answering any question about facts or how to do something.",
  "parameters": {"type": "object", "properties": {
    "query": {"type": "string", "minLength": 1,
              "description": "What to search for, in plain words."}},
    "required": ["query"], "additionalProperties": false}}}
```

Result (text, one line per result, up to 5; snippets up to ~400 characters):

```
[1] FM 4-25.11 First Aid, p. 42: Controlling bleeding — Apply firm, direct pressure to the wound with a clean dressing and keep the pressure on...
[2] WikiMed: Bleeding — Bleeding is the loss of blood. First aid is direct pressure on the wound; a tourniquet is used for life-threatening limb bleeding...
```

Titles: library hit `<book title, up to ~60 chars>, p. <page>: <concept title>` (no ", p." when the page is
unknown); reference article `<ZIM title>: <article title>`; video concept `<video title> at <mm:ss>: <concept title>`.

Nothing found: `No results found.`

A weak library match gives the same text: a library whose settings carry `strong_match_min` (see LIBRARY-FORMAT.md) shows nothing for a query whose best cosine to it is under that value, so the answer is `No results found.` when nothing else matches. The text, the numbering and the number of results are otherwise unchanged.

What it searches: every installed source except a saved video's captions, which the app's own search (Home, Videos)
finds and the assistant does not (decided for 1.1). Captions inside a ZIM are searched.

### read

```json
{"type": "function", "function": {
  "name": "read",
  "description": "Open the full text of one numbered result when its snippet is not enough.",
  "parameters": {"type": "object", "properties": {
    "n": {"type": "integer", "minimum": 1,
          "description": "The number of a result shown earlier in this conversation, e.g. 2 for [2]."}},
    "required": ["n"], "additionalProperties": false}}}
```

Result (text; the same number; up to ~6,000 characters, cut at a paragraph end):

```
[2] WikiMed: Bleeding
<article text, headings kept, HTML removed; the page's main content only: menus, banners, sidebars and footers are left out>
[truncated]
```

For a library concept, the author and the page follow the title line, one line each and only when known, then a blank
line and the text:

```
[3] Field First Aid
Author: A. Writer
Page: 112

<the concept's text>
```

Unknown number:
`{"ok": false, "error": {"type": "not_found", "detail": "no result [9] in this conversation"}}`.

A number whose result is not text to open (a place, saved route, live-data item or location, shown in full by the tool that
gave it) is `bad_arguments`:
`{"ok": false, "error": {"type": "bad_arguments", "detail": "[4] is a place result; everything about it is already shown above"}}`.
The kind comes from the result's address: `place`, `town`, `addr`, `layer` and `pack` say "a place", `nav` from older conversations says "a route",
`live` "a live-data", `loc` "a location", `repeater` "a repeater", `app` "a setup"; any other result that is not a library, ZIM
or web result (such as an `act` module's) says "an app".

**A place's Wikipedia article (S14).** A nearby row or locate result that shows `wikipedia` (see
**Place summary and article**, under nearby) is the exception: `read` of its number opens that article from the phone's
Wikipedia ZIM, in exactly the format of reading a Wikipedia search result (`[n] <article title>`, the text, `[truncated]`).
The phone's Wikipedia is every installed ZIM whose Kiwix name (`Name` metadata) starts with `wikipedia_en` (the full one or
a subset such as medicine), in source order; the article's path is the title with spaces written as `_`, redirects
followed, and the first ZIM that has it is used. The conversation keeps each number's title (in its export as
`wiki_titles`, by address).
- None of them has the article (an older or smaller ZIM):
  `{"ok": false, "error": {"type": "no_data", "detail": "the installed Wikipedia has no article called \"Shoshone Falls\""}}`.
- No Wikipedia ZIM installed:
  `{"ok": false, "error": {"type": "not_set_up", "detail": "Wikipedia is not installed on this phone; the place's summary above is all there is"}}`.
- A place without `wikipedia` keeps the `bad_arguments` error above.

### nearby

```json
{"type": "function", "function": {
  "name": "nearby",
  "description": "List the nearest places or natural features of one kind, with straight-line distance and compass direction. It gives no routes or travel times. A row may include elevation_ft, about (a short summary) and wikipedia (its article title); read its number to open the article.",
  "parameters": {"type": "object", "properties": {
    "category": {"type": "string",
                 "enum": ["emergency_room", "hospital", "urgent_care", "pharmacy", "fuel", "police", "fire_station", "campground", "trailhead", "water", "shelter", "town", "peak", "river_stream", "lake", "trail"],
                 "description": "Kind of place. <category ids and descriptions from the profile>."},
    "near": {"type": "string", "minLength": 1, "maxLength": 200,
             "description": "Town and state, or a place name, to search around. Omit to search around the phone's current location."},
    "limit": {"type": "integer", "minimum": 1, "maximum": 10, "default": 5}},
    "required": ["category"], "additionalProperties": false}}}
```

The `category` enum, and a one-line description of each category appended to the property's description, are
filled at runtime from the category tables of the installed map packs and the user's points. The values above illustrate the updated places pack. `town` is available when a pack is installed and searches its cities, towns and villages. `peak`, `river_stream`, `lake` and `trail` appear when the installed data has rows for them.
The pack's description of `emergency_room` is "for a hospital in an emergency use emergency_room".

Result:

```json
{"ok": true, "category": "pharmacy", "center": "current location", "ranked_by": "distance",
 "places": [
  {"n": 7, "name": "Walgreens", "kind": "pharmacy", "kind_label": "Pharmacy", "street": "1414 Overland Ave", "locality": "Burley", "state": "ID", "distance_mi": 0.8, "direction": "SE", "phone": "+1 208 ...", "website": "https://www.walgreens.com", "hours": "Mo-Fr 08:00-18:00; Sa 09:00-12:00", "open_status": "Open now (closes 18:00)"},
  {"n": 8, "name": "Smith's Pharmacy", "kind": "pharmacy", "kind_label": "Pharmacy", "locality": "Burley", "state": "ID", "distance_mi": 1.6, "direction": "S", "open_status": "Hours not known"}],
 "distance_note": "Distances are straight-line to the nearest mapped point of each place, not travel distance.",
 "hours_note": "Opening hours come from the map data (12 days old) and can be wrong, especially on holidays.",
 "map_region": "Idaho", "map_region_age": "12 days old"}
```

Outdoor search groups same-name, same-kind mapped points linked by gaps of up to 5 km for rivers, streams and trails, or up to 1 km for lakes. River and stream segments can link to each other. Results show the closest mapped point of each connected group. Separate groups with the same name and individual peaks each keep their own row. `distance_note` follows `places` in successful results.

A row with a valid OSM elevation includes `elevation_ft` and `elevation_m`, rounded to whole units. Its `elevation_source` identifies mapped elevation or, for a summit, surveyed summit elevation. Lake results include `"coverage_note": "Very large lakes and reservoirs can be missing from this list."`

`town`, `peak`, `river_stream`, `lake` and `trail` omit opening hours and `open_status`. On `emergency_room` rows, `er_tier` is `"confirmed"` for a recorded emergency department or `"likely"` for a hospital with a pack note indicating a likely emergency room.

**Place summary and article (S14).** A place from the places data with an entry in the wiki place index has two more keys,
each left out entirely when it has none (never `null` or `""`), as the last two keys of its row (after `open_status`, and
after `er_tier` / `note`): `about` then `wikipedia`. Layer points and repeaters never have them.
- `about`: the place's summary as the data build stored it in the pack's `about` column (`places_pack about`), shown as it
  is; the app never cuts it. The build collapses white space (every run is one space, ends trimmed); a summary of at most
  400 characters (Unicode scalar values) is stored whole. A longer one is cut by a local model at a sentence end, and the
  cut is kept only when it is an exact prefix of the summary, at most 400 characters, ending in `.`, `!` or `?` (optionally
  followed by one closing quote or bracket); otherwise the place has no `about`. See RECIPE.md (places_pack), "The about step".
- `wikipedia`: the English Wikipedia article title, exactly as the pack's `wikipedia_title` column has it
  (`"Shoshone Falls"`). `read` of the row's number opens the article (see read).

Packs, tiles and the phone's merged database carry `about TEXT` in `places` and `localities`
(`cache_places/src/schema.rs`). It was added after the first layout without a `tile_schema` change: a reader checks for it,
and a pack or tile built before it shows no `about` (its `wikipedia` still shows).

**Place details.** Nearby rows show phone, website and, where applicable, opening hours from the installed places data.
- `phone`, `website`: as the map data has them. `hours`: the raw OSM `opening_hours` string.
- `open_status`, worked out from `hours` at the tool's `now` (the phone's local time; the place is taken to be in the
  phone's time zone). Times are 24-hour; a day other than today (tomorrow included) is named `Mon`..`Sun`:
  `"Open now (closes 18:00)"`, `"Open now (closes Fri 02:00)"`, `"Open now (closes at midnight)"` (closing at 24:00
  tonight, or 00:00 tomorrow), `"Open now (closes at midnight, Fri night)"` (a later midnight, named by the day whose
  night it is; opening at 00:00 keeps the normal form, "Closed now (opens Fri 00:00)"),
  `"Open now (open 24 hours)"` (`24/7`, or open without
  a break for the next 7 days), `"Closed now (opens 18:00)"`, `"Closed now (opens Fri 08:00)"`, `"Closed now"` (no
  opening in the next 7 days), `"Hours not known"` (no `hours`), `"Hours not understood"` (`hours` outside the rules
  below; the raw string is still shown).
- `hours_note`: `"Opening hours come from the map data (<map_region_age>) and can be wrong, especially on holidays."`,
  with the same words as `map_region_age`; without the parenthesis when the age is missing or "unknown".

The hours read are a subset of OSM `opening_hours`: `24/7`, or rules separated by `;`, each an optional day selector
(`Mo Tu We Th Fr Sa Su`, ranges such as `Mo-Fr` or `Sa-Mo`, lists such as `Mo,We,Fr`, mixes such as `Mo-Fr,Su`; none means
every day) then `off`/`closed` or time spans `HH:MM-HH:MM` separated by `,`. A later rule replaces earlier ones for the
days it names. An end past midnight (`22:00-02:00`, `24:00`) runs into the next day and belongs to the day it starts on
(`Mo-Su 17:00-02:00; Fr off` is open Fri 00:00-02:00, closed Fri evening). Touching spans are joined. Whitespace around
tokens is ignored; day names are case-sensitive. Anything else (`PH`, `SH`, months, weeks, dates, `sunrise`/`sunset`,
`+`, quoted comments, unknown tokens) is "Hours not understood".

At Thu 2026-10-29 14:30: `Mo-Fr 08:00-18:00; Sa 09:00-12:00` is "Open now (closes 18:00)"; at Thu 19:00 "Closed now
(opens Fri 08:00)", at Thu 06:00 "Closed now (opens 08:00)", at Sat 13:00 "Closed now (opens Mon 08:00)".
`Mo-Su 17:00-02:00` at Fri 01:00 is "Open now (closes 02:00)", at Thu 23:00 "Open now (closes Fri 02:00)".
`Mo-Fr 08:00-17:00; PH off` is "Hours not understood".

**Kinds.** Every place says what it is: `kind` is a stable id from the pack's kind table (`drinking_water`, `spring`, `water_well`,
`water_point`, `emergency_shelter`, `picnic_shelter`, `trail_shelter`, `wilderness_hut`, `hospital`, `urgent_care`, `pharmacy`, `fuel`, ...)
and `kind_label` is how to say it ("Drinking water tap", "Picnic shelter"). The kinds are derived from the source's own tags by data
rules (`places_pack/categories.json`), never from names. A category can hold several kinds (`water` holds taps, springs and wells;
`shelter` holds emergency shelters, picnic shelters, trail shelters and huts), so the answer reads `kind_label` to say which. A place
the map data gives no name is called by its kind label and has `"unnamed": true` (`{"name": "Drinking water tap", "kind": "drinking_water",
"kind_label": "Drinking water tap", "unnamed": true, ...}`): the model says "an unnamed drinking water tap", never a bare "Water" or
"Shelter". A pack of the older format (1) has no kinds: those fields are absent.

Errors: `nearby_empty` (with `category` and `searched_within_km`), `no_location`, `not_set_up`, `geocode_empty` (no place
matches `near`; `error` has `query`), and `bad_arguments` (no `category`, a category with no places of that kind
installed, a `layer_...` category no longer on the phone, an empty `near`, or a `limit` outside 1 to 10).

A `near` counts only when the places data finds a place the query actually names (the geocoder's own name-match bar); a weaker match, such as one shared word, is not used. When the phone's location is known, `nearby` then centres on it and `center` reads `current location (nothing found named "<near>")`; when it is not, the answer is `geocode_empty`.

**The user's own points.** After the pack's categories the enum has `repeater` (described "repeater = amateur radio repeaters
from the user's imported lists") while at least one imported repeater has a position, then one category per map layer with
points, `layer_<slug of the layer name>` (the Notebook actions' slug, the whole id at most 32 characters, a repeated id
`_2`, `_3`, ...), described "`<id>` = `<layer name>`: points in the user's own map layer", at most 10 layers, most recently
used first (used: imported, edited or its visibility changed). Hidden layers and private layers are offered like the rest
(private means left out of sync and sharing). The tool is offered with only these categories when no pack is installed;
`near` then takes a saved place only, and `map_region`/`map_region_age` are left out when no installed region covers the
centre. Both kinds rank by straight-line distance within 300 km.

A repeater row, in this order: `n`, `name` (the callsign), `kind: "repeater"`, `kind_label: "Repeater"`, `locality` (the
list's town), `distance_mi`, `direction`, then

- `frequency`: `"927.1625 MHz"` (at least three decimals: `"147.360 MHz"`)
- `offset`: `"-25 MHz"`, `"+600 kHz"`, `"none"` (simplex), `"split: transmit 147.45 MHz"`, `"transmit off"`, or, from a KML alone,
  `"- (amount not in the imported list)"` and `"split (transmit frequency not in the imported list)"`
- `tone`: `"151.4 Hz to transmit"` (CHIRP Tone), `"151.4 Hz to transmit and receive"` (TSQL), `"DCS 432"` (DTCS, or a KML
  `D432`), `"cross tone (see the imported list)"`, `"none"`, or, from a KML alone, `"151.4 Hz (use not stated in the imported list)"`
- `mode`: CHIRP's Mode as it is (`"FM"`, `"DMR"`, `"DIG"`, `"DV"`); left out when unknown (a KML alone) or `Auto`
- `on_air`: `"yes"` / `"no"` from the KML; left out when unknown
- `list`: the list's name (the imported KML's file name unless the user named it), e.g. `"repeaters_2610290107.kml"`
- `details`: `"full page on RepeaterBook (opens in the browser; needs a connection)"` when the pin had a details link. The
  link itself stays with the repeater and is opened by the app (map card, the answer's source row); the model never writes it.

Since 1.1 a repeater list is a notebook of the Repeaters template (one entry per repeater, seven fixed text fields holding the words
above), and `nearby` reads those notebooks: a row has the same keys, in the same order, with the same words as before. Exactly four
things differ for a list that was converted: `list` is the notebook's name ("Repeaters"); the address is `repeater:<entry id>`;
repeaters the person made or edited by hand appear (an edited setting is shown as written); and repeaters the latest file no longer
lists ("Not in the latest file") still appear. A repeater list the app could not convert stays as it was and keeps the address
`repeater:<list id>/<row>` (`repeater:l1/3`). A result with a repeater row ends with
`"repeater_note": "From the user's imported repeater list; check the settings before transmitting."`. The model never fills
in a missing offset or tone from band conventions; it says the list does not state it.

```json
{"ok": true, "category": "repeater", "center": "Burley, ID", "ranked_by": "distance",
 "places": [
  {"n": 3, "name": "TEST1", "kind": "repeater", "kind_label": "Repeater", "locality": "Burley", "distance_mi": 0.5, "direction": "NW",
   "frequency": "927.1625 MHz", "offset": "-25 MHz", "tone": "151.4 Hz to transmit", "mode": "FM", "on_air": "yes",
   "list": "repeaters-fixture.kml", "details": "full page on RepeaterBook (opens in the browser; needs a connection)"},
  {"n": 4, "name": "TEST3", "kind": "repeater", "kind_label": "Repeater", "locality": "Burley", "distance_mi": 1.6, "direction": "SE",
   "frequency": "147.360 MHz", "offset": "+600 kHz", "tone": "100.0 Hz to transmit and receive", "mode": "FM", "on_air": "no",
   "list": "repeaters-fixture.kml"}],
 "distance_note": "Distances are straight-line to the nearest mapped point of each place, not travel distance.",
 "map_region": "Idaho", "map_region_age": "12 days old",
 "repeater_note": "From the user's imported repeater list; check the settings before transmitting."}
```

Where the settings come from: a RepeaterBook-style KML gives the position, callsign, on-air and the details link, but only
the sign of the offset and a bare tone; a CHIRP CSV gives the offset amount, the tone type and the mode, but no position.
When both come from one export they are merged: a pin and a CSV row are the same repeater when they have the same frequency
and town (the CSV's `Comment` is the town, or the town then ", " and the site), never by guessing. A CSV row no pin pairs
with has no position and is never shown.

A layer point row: `n`, `name`, `kind: "layer_point"`, `kind_label` (the layer's name), `locality` (the nearest town, when
known), `distance_mi`, `direction`, `notes` (the point's notes, whitespace collapsed, cut to 200 characters; left out when
empty). The address is `layer:<layer id>/<point id>` (`layer:y2/1`). Only points reach the model; lines and areas are map-only.

```json
{"ok": true, "category": "layer_rally_points", "center": "current location", "ranked_by": "distance",
 "places": [
  {"n": 5, "name": "Canal bridge", "kind": "layer_point", "kind_label": "Rally Points", "locality": "Burley", "distance_mi": 1.0, "direction": "SW"},
  {"n": 6, "name": "North gate", "kind": "layer_point", "kind_label": "Rally Points", "locality": "Burley", "distance_mi": 1.0, "direction": "N",
   "notes": "Meet here at dawn. Bring water and the radio."}],
 "distance_note": "Distances are straight-line to the nearest mapped point of each place, not travel distance.",
 "map_region": "Idaho", "map_region_age": "12 days old"}
```

Errors for these categories: `repeater` with no list imported is `not_set_up` ("no repeater list is imported"); a
`layer_...` category that is no longer on the phone is `bad_arguments` ("category: no such layer on this phone: ..."; the
enum check reports a value that was never offered first); none within 300 km is `nearby_empty` ("no repeaters within 300 km
of ...", "no points of the layer \"Rally Points\" within ...").

For captures, `cs serve --layers <file>` (repeatable; KML, KMZ, GPX, GeoJSON, or a layer JSON: a GeoJSON FeatureCollection
with `"name"` and `"private": true|false`) imports each file as one layer at start, and `--repeaters <file>` (repeatable;
RepeaterBook-style KML and/or CHIRP CSV) imports all the files given as one merged list, through the same import path as the
app (`cs_userlayers_import`, with the config's `"user"` store). A later start replaces what an earlier one imported from the
same files. Private layers are shown like the rest.

### locate

```json
{"type": "function", "function": {
  "name": "locate",
  "description": "Facts about one place, or about where the phone is now: coordinates, elevation, nearest town, and for a named place its straight-line distance and direction from the phone. Use for \"where am I\", \"what is my elevation\", \"how high is X\", \"where is X\" and \"how far is X\". Converts grids and estimates dead reckoning. It gives no routes or travel times. A place may include about (a short summary) and wikipedia (its article title); read its number to open the article.",
  "parameters": {"type": "object", "properties": {
    "place": {"type": "string", "minLength": 1, "maxLength": 300,
              "description": "Place name or coordinates (lat/lon, UTM, MGRS, Maidenhead). Omit for the phone's current location."},
    "from": {"type": "string", "minLength": 1, "maxLength": 300,
             "description": "Starting place for distance and direction. Omit for distance from the phone."},
    "line_of_sight": {"type": "boolean", "description": "With from, request radio terrain sampling. Report direct and Fresnel clearance separately."},
    "from_height_m": {"type": "number", "minimum": 0, "description": "Start antenna metres above ground (default 2)."},
    "to_height_m": {"type": "number", "minimum": 0, "description": "Destination antenna metres above ground (default 2)."},
    "frequency_mhz": {"type": "number", "minimum": 0, "description": "Positive MHz for 60% first Fresnel clearance."},
    "grid": {"type": "string", "enum": ["utm", "mgrs", "maidenhead"], "description": "Requested output grid."},
    "bearing_deg": {"type": "number", "minimum": 0, "exclusiveMaximum": 360, "description": "True bearing for dead reckoning from place or phone."},
    "distance_m": {"type": "number", "minimum": 0, "description": "Dead-reckoning distance in metres. Requires bearing_deg."}},
    "required": [], "additionalProperties": false}}}
```

A result has a numbered citation, `place_name`, `lat`, `lon`, `lat_lon_dms`, and coordinate codes where available. The current-position result includes the fix time and its accuracy when known. A named place may have `kind` and `kind_label`. A town includes `population` when known. The closest town and its straight-line distance appear when the installed pack can identify one.

The place's OSM `ele` takes precedence. The local elevation layer or the configured desktop PMTiles supplies terrain elevation when no OSM value exists. `elevation_ft` and `elevation_m` are whole numbers. The source is one of:

- `map data (surveyed summit elevation)` for an OSM summit value and `map data (mapped elevation)` for other OSM elevations.
- `terrain data (about 15 m grid)` for the terrain layer.
- `terrain data (about 15 m grid); a summit can read low` for a peak, volcano or saddle sampled from terrain.

Without a sample, the result includes `"elevation_unavailable": "terrain data for this area is not on this phone"`.

For a destination, `distance_mi` (one decimal), `distance_m`, `bearing_deg` (true north), `direction` (N, NE, E, SE, S, SW, W or NW) and `distance_note` describe the great-circle line from the phone's fix or the `from` place. The retired `near` argument is ignored.

Set `grid` to `utm`, `mgrs` or `maidenhead` to include that grid in the answer. The phone, a named point, and an input coordinate all work. Maidenhead input uses the centre of the four- or six-character grid cell. UTM and MGRS cover the UTM latitude bands. Give both `bearing_deg` and `distance_m` to estimate a destination from `place` or the phone's fix. Dead reckoning assumes one great-circle leg along the initial true bearing and cannot be combined with `from`.

For a radio path, give `from` and set `line_of_sight` to true. An antenna height or frequency also requests sampling unless `line_of_sight` is false. A plain distance call with `from` does no path sampling. The radio check samples the installed terrain at intervals of up to 10 m over at most 200 km, with a 4/3 effective Earth radius. `direct_path_status` is `clear_at_sampled_points` or `blocked`. A frequency adds `fresnel_60.fresnel_clearance_status` using the separate test for 60% of the first Fresnel zone. Report both statuses distinctly. Each check gives `worst_at_m` from the start and `shortfall_m`, and the path result gives sampled ground elevations and antenna heights. A clear status covers the sampled points only. Missing samples give `assessment_status: terrain_missing`. A request above the limit gives `assessment_status: path_too_long`.

`place` and `from` resolve saved places first, then exact names of user layer points, coordinates, and the places data. A name from the places data counts only when its name match is 40 or more (100 whole name, 90 another name of the place, 70 to 90 a town with a typing slip, up to 45 a name that starts with the whole words typed, less one for each word left over); a place that has the words only inside a longer name, or shares some of them (at most 39), is a different place and gives `geocode_empty`. A state or area after the name must match too. The map's search box is not affected and still lists partial names. `nearby`'s `near` uses the same rule.

A name match under 50 that still passes (the place's name starts with the words asked, such as "West Yellowstone" for "West Yellowstone/Mountainside KOA") is the closest match, not a place with that name. The result then adds `"match": "partial"` and `"match_note": "closest match, not a place named '<query>'"`, next to the `kind` and `kind_label` it already has. Quote the note and do not present the place as the one asked for. A whole name, another name of the place, a town with a typing slip, a saved place, a layer point and coordinates carry neither field. The destination citation opens Maps. `about` and `wikipedia` follow the same rules as nearby. Errors include `geocode_empty`, `no_location` and `not_set_up`. Sending `from` without `place` gives `bad_arguments`.

### live_data (one generic tool for every live source)

Live sources (weather, alerts, and later fuel prices, repeaters, earthquakes, river levels, avalanche, space
weather, wildfires, road conditions, satellite passes, outages, or anything a user adds) are all reached
through this one tool. The app fills the `source` enum at runtime from the source definitions installed on that
phone, with each source's one-line description appended to the tool description. Adding a source never needs
retraining: the model picks a source from the list and answers from the labelled fields it gets back.

Schema as the app builds it (example with three installed sources):

```json
{"type": "function", "function": {
  "name": "live_data",
  "description": "Current conditions that change with time, downloaded for a place: weather, alerts and the other sources listed here. Not for general facts or how-to questions, and only when a listed source covers the subject. Data is downloaded while online and expires. Sources on this phone: weather = weather forecast, current conditions, hourly and daily; alerts = active emergency alerts and evacuation levels; fuel_prices = fuel prices by area and station. Set when to read one period: today, tonight, tomorrow, a weekday name, a date YYYY-MM-DD, or next_days (with days).",
  "parameters": {"type": "object", "properties": {
    "source": {"type": "string", "enum": ["weather", "alerts", "fuel_prices"],
               "description": "Which source to read."},
    "place": {"type": "string", "minLength": 1, "maxLength": 200,
              "description": "A saved place or town. Omit for the phone's current location."},
    "when": {"type": "string", "minLength": 1, "maxLength": 20, "description": "Which period. Omit for everything saved."},
    "days": {"type": "integer", "minimum": 1, "maximum": 16,
             "description": "With when=next_days: how many days, today included."}},
    "required": ["source"], "additionalProperties": false}}}
```

The description ends with one sentence on `when`: "Set when to read one period: today, tonight, tomorrow, a weekday name,
a date YYYY-MM-DD, or next_days (with days)." The tool does the date arithmetic in the place's own time zone, never the model:

| `when` | Period |
|---|---|
| omitted | everything saved (the output is exactly what it was before `when`) |
| `today` | now to local midnight |
| `tonight` | 18:00 (or now, if later) to 07:00 tomorrow; before 07:00, the rest of the night in progress |
| `tomorrow`, a weekday name, `YYYY-MM-DD` | that local day; a weekday is the next time it comes, today's own name is today |
| `next_days` with `days` N | now to the end of day N, today being day 1 (all 16 without `days`) |

Items in effect now (current conditions, an alert already running) are always kept, so "is it raining now, and tomorrow?"
needs one call. Dated items (forecast days, an alert starting later) are kept when they overlap the period. A period the saved
forecast does not reach, or a day that is over, is one numbered item saying so, never an empty list:
`{"n": 11, "label": "No weather forecast for Sat Nov 14 in the saved data", "fields": {"Status": "not in the saved data",
"Saved data runs to": "2026-11-09"}, "not_covered": true}`. A forecast day's low is the day's minimum, which comes in the early
morning: its field says "Low (early morning)". For the night ahead the weather source has its own item from the next 36 hours
of hourly data (`"label": "Tonight (Wed Oct 28)"`, fields "Overnight low", "Chance of rain", "Wind max", "Worst conditions",
taken over 18:00 to 07:00 only); `when: "tonight"` answers with it and the Now item, not the two days it falls across. A
definition makes such an item with `window` (a part of the day ahead over a time series) and `agg` values (min, max, sum, first,
last over the series inside it).

The `place` text is a saved place, a town or other place the places pack knows, or latitude and longitude (`"44.42,-111.37"`).
It may be written any way the pack understands ("Island Park, Idaho", "Island Park ID", "island park") and a town name with one
typing slip in it ("Islnd Park") still finds the town. Data is looked up by distance: it is the data of the nearest place that
was downloaded for, within `live_radius_km` (phone setting, default 30), so a town with no data of its own gets the nearest
stored town's, and the result says so (below). The schema is unchanged.

Result (one self-describing shape for every source):

```json
{"ok": true,
 "source": {"id": "weather", "title": "Weather forecast", "provider": "Open-Meteo"},
 "place": "Burley, ID",
 "fetched_at": "2026-10-24T06:00:00-06:00", "valid_until": "2026-11-01T00:00:00-06:00", "age": "1 day old", "expired": false,
 "items": [
  {"n": 10, "label": "Now", "time": "2026-10-25T14:00-06:00",
   "fields": {"Temperature": "54 °F", "Feels like": "51 °F", "Wind": "12 mph NW, gusts 20 mph", "Conditions": "partly cloudy"}},
  {"n": 11, "label": "Sun Oct 26", "time": "2026-10-26",
   "fields": {"Daytime high": "58 °F", "Low (early morning)": "31 °F", "Chance of rain": "10%", "Precipitation": "0.0 in over 0 h", "Snow": "0.0 in", "Wind max": "18 mph"}}],
 "not_covered_after": "2026-11-01"}
```

The same shape for alerts:

```json
{"ok": true,
 "source": {"id": "alerts", "title": "Emergency alerts", "provider": "NWS"},
 "place": "Home (Burley, ID)",
 "fetched_at": "2026-10-25T13:55:00-06:00", "valid_until": "2026-10-25T22:00:00-06:00", "age": "25 minutes old", "expired": false,
 "items": [
  {"n": 12, "label": "Wildfire evacuation: SET (prepare to leave)", "time": "2026-10-25T13:40:00-06:00",
   "fields": {"Severity": "severe", "Area": "Cassia County south of I-84", "Distance": "6.2 mi S",
              "Expires": "2026-10-25 22:00", "Headline": "Prepare to evacuate due to the Rock Creek fire.",
              "Instructions": "Prepare to leave at a moment's notice. Gather medications, documents and pets."}}]}
```

When the data is for another place than the one asked about (and 1 km or more away), `place` is the place the data is for, and
two fields follow it: `asked_place`, the place that was asked about (the name the pack resolved, the coordinates as given, or
`current location`), and `distance_from_asked_km`, whole km, at least 1. The assistant says which place the data is for and how
far it is. Without them the data is for the place asked about.

```json
{"ok": true,
 "source": {"id": "weather", "title": "Weather forecast", "provider": "Open-Meteo"},
 "place": "Ashton, ID", "asked_place": "Island Park, ID", "distance_from_asked_km": 40,
 "fetched_at": "2026-10-24T06:00:00-06:00", "valid_until": "2026-11-01T00:00:00-06:00", "age": "1 day old", "expired": false,
 "items": [{"n": 10, "label": "Now", "time": "2026-10-25T14:00-06:00", "fields": {"Temperature": "41 °F", "Conditions": "overcast"}}]}
```

When the data was due for a refresh (none stored, expired, or older than the source's refresh interval) and it was not
refreshed, `not_refreshed` says why, as one string placed right after `expired`; project decision (2026-10-29). Expired or
missing data is downloaded during the call when the phone allows it, so a failed download is said too. Data past its refresh
interval but still valid is never downloaded during the call (the background refresh handles it): it is returned as stored,
with `not_refreshed` only when something blocks that refresh (the first three reasons), and without it when the phone is online
and allowed. The highest-priority reason wins:

| `not_refreshed` | When |
|---|---|
| `this source is switched off` | the source is not among the ones switched on |
| `no connection` | the phone is offline |
| `mobile data updates are off` | the phone is on mobile data and updates on mobile data are off |
| `refresh failed: couldn't reach the source` | expired or missing data only: the download failed (`fetch_failed`) |
| `refresh failed: daily limit reached` | the source's usage limit is reached (`quota`) |
| `refresh failed: API key missing` | the source needs a key and none is set (`key_missing`) |
| `refresh failed: the source sent bad data` | the provider answered with something the tool cannot use (`bad_response`) |

It never holds an address, a status code or error text, and it is absent on fresh data, after a good download, on valid data
past its interval while online and allowed, and when the host has given no fetch policy (tests and captures without
`cs serve --live-state`). Valid data past its interval on mobile data with updates off:

```json
{"ok": true,
 "source": {"id": "alerts", "title": "Emergency alerts", "provider": "NWS"},
 "place": "current location",
 "fetched_at": "2026-10-25T10:50:00-06:00", "valid_until": "2026-10-25T16:50:00-06:00", "age": "30 minutes old", "expired": false,
 "not_refreshed": "mobile data updates are off",
 "items": [
  {"n": 1, "label": "No active emergency alerts", "time": "2026-10-25T10:50:00-06:00",
   "fields": {"Status": "none active", "Checked": "2026-10-25 10:50", "Age": "30 minutes old"}, "none_active": true}],
 "none": true}
```

On `expired` and `no_data` it is a top-level field beside `error`, and it is the only place a failed refresh is said (it replaced
the `expired` error's earlier `refresh_failed` code); a failed download with nothing stored is `no_data`:

```json
{"ok": false, "error": {"type": "expired", "detail": "alerts data expired 2026-10-25"},
 "not_refreshed": "refresh failed: daily limit reached"}
{"ok": false, "error": {"type": "no_data", "detail": "no alerts data has been downloaded for current location"},
 "not_refreshed": "no connection"}
```

For captures, `cs serve --live-state` stands in for the phone's connection (repeatable): one state for every source and/or
`<source_id>=<state>` for one, a state being `normal` (the default: no download, no reason), `off`, `offline`, `metered` or
`fail:<fetch_failed|quota|key_missing|bad_response>` (the download of expired or missing data fails and nothing is sent). The state only decides what
happens to a refresh; whether the data is due comes from the stored `fetched_at` and `valid_until` against the call's pinned
`now`. So one serve with `--live-state metered --live-state alerts=offline` gives weather `expired` + `mobile data updates are
off` for a `now` past its `valid_until`, and alerts `no_data` + `no connection` for a place never downloaded. It never changes the
tool list: `web_search` is offered from the web-search configuration only.

Rules:
- `fields` keys are plain labels and values carry their units, so no source needs special handling by the model.
- Items are capped (about 12 per result) to fit the 8k context; `"more": N` says how many were left out.
- Nothing to report (for example no active alerts) is still a result with one numbered entry, so it can be cited like any
  item: `"none": true` stays at the top level, and `items` holds one entry in an item's shape with `"none_active": true`
  (its label is the definition's `none_label`, or its `title` when it has none; `Checked` is the time of the download in the
  place's zone; the assistant states the age). The same entry is returned for as long as the download is valid:

```json
{"ok": true,
 "source": {"id": "alerts", "title": "Emergency alerts", "provider": "NWS"},
 "place": "Boise, ID",
 "fetched_at": "2026-10-26T09:53:25-06:00", "valid_until": "2026-10-26T15:53:25-06:00", "age": "6 minutes old", "expired": false,
 "items": [
  {"n": 3, "label": "No active emergency alerts", "time": "2026-10-26T09:53:25-06:00",
   "fields": {"Status": "none active", "Checked": "2026-10-26 09:53", "Age": "6 minutes old"}, "none_active": true}],
 "none": true}
```

  Before this change the same result was `"items": []` with `"none": true`, which gave the model nothing to cite.
- All downloaded data expired: `{"ok": false, "error": {"type": "expired", "detail": "weather data expired 2026-11-01"}}`;
  nothing ever downloaded: type `no_data`; source not installed: type `unknown_source`. Data exists, but none within
  `live_radius_km` of the place asked about: type `no_data` with the nearest place named in the detail
  (`"no weather data within 30 km of Island Park, ID; the nearest place with data is Ashton, ID, 40 km away"`). A place text
  that no saved place and no places pack entry matches: type `geocode_empty`. Without a places pack only saved places and
  coordinates are matched. The assistant says plainly
  that it needs to go online (for example "I no longer have weather data. We need to go online for more.").
- "Ask about this alert" starts a chat whose first user turn carries the alert as source [1] in this shape.

Sources planned for 1.0: `weather`, `alerts`. Sources for 1.x (installed as source definitions): fuel prices,
repeaters (from imported lists), earthquakes, river levels, avalanche, space weather, wildfires, road conditions,
satellite passes, outages. Training uses a deliberately varied mix of sources, including made-up ones, so the
behaviour generalises to sources added later.

### calculate (always present; needs no installed data)

```json
{"type": "function", "function": {
  "name": "calculate",
  "description": "Exact arithmetic, formulas, unit conversions and dates. Quote the result with its conditions and cautions. Use drip with the actual IV set factor. Write a formal expression with units. Dates use YYYY-MM-DD or today. Add days or weeks to a date, or subtract two dates. Water: rain, tank, water, head, snow_water, ram_pump, boil, bleach, shock, iodine, latrine. Mixing: mix, dilute, percent. Food: canning, cure, cups, food_stock, calories, year_supply, cooked, game_yield, fridge. Growing: plant, garden, fertilizer, animal_weight, due, feed, livestock_water. Heat: firewood, cords, heatloss, insulation, burn_time, propane_left, snowload. Power: inverter, battery, solar, hydro, wind_power. Travel: tire, recovery, stopping, pace, offcourse, map_scale, optical, angle_height, slope, twelfths. Loads: rope, sling, pulley, concrete, boardfeet, rafter, sandbags, ice, material_weight. Weather: wind_chill, frostbite, heat_index, heat_water, dewpoint, lapse, sun, moon, utc, morse. Medical: dose, concentration, drip, burn_area, parkland, child_weight, maintenance, ors, oxygen, pregnancy_due, ascent. Radiation: fallout, fallout_dose, fallout_time, shelter_pf, radiation. Electrical: ohm, network, divider, led, rcode, smd, capcode, time_constant, reactance, resonance, coil, transformer, wire, fuse, pack, regulator, ac. Radio: fspl, fresnel, horizon, w_to_dbm, dbm_to_w, eirp, db, swr, link_margin, coax, stub, antenna, lora, offset.",
  "parameters": {"type": "object", "properties": {
    "expression": {"type": "string", "minLength": 1, "maxLength": 300,
                   "description": "Numbers, units, + - * / ^ and parentheses. Optional 'to <unit>'. Use name(arguments) for named formulas, e.g. fspl(1 km, 915 MHz)."}},
    "required": ["expression"], "additionalProperties": false}}}
```

Result (an exact answer, then an approximate one; there is no `n`, because the result is not a citable source):

```json
{"ok": true, "expression": "8 drops/gallon * 5 gallons", "result": "40 drops", "exact": true,
 "assumptions": ["1 drop = 0.05 mL", "US customary units (1 gallon = 3.785 L)"]}
{"ok": true, "expression": "1/3", "result": "0.333333", "exact": false, "assumptions": []}
```

`expression` is the input with surrounding spaces removed. `result` is the calculator's answer, to be quoted as given.
When the calculator marks the answer as approximate, `exact` is false and `result` is rounded to 6 significant digits;
otherwise `exact` is true and the answer is unchanged. The calculator is fend (fend-core, MIT). A fresh one serves every
call, so nothing carries over from an earlier call, and it has no exchange rates, random numbers or clock: currency
(`5 USD to EUR`) and dice (`roll d6`) fail. A calculation that runs longer than half a second is stopped.

RF calls take fend expressions with units, such as `fspl(1 km, 915 MHz)`, and return an approximate `result` and a `formula` the answer can quote. Use underscores or parentheses to group digits inside arguments because commas separate arguments.

| Call | Result |
| --- | --- |
| `fspl(distance, frequency)` | Free-space path loss in dB |
| `fresnel(distance, frequency[, from_start])` | First Fresnel radius in m at the midpoint or the given distance from the start |
| `horizon(height1, height2)` | Combined radio horizon in km using a 4/3 effective Earth radius |
| `w_to_dbm(power)`, `dbm_to_w(power)` | Power in dBm from watts, or watts from dBm |
| `eirp(power, gain, loss)` | EIRP in dBm from power in W or dBm, gain in dBi, and positive or zero loss in dB |

Other named calculations use the same formal syntax. A recognized call with missing or invalid arguments returns a
`Usage:` line in the error detail. The result includes the calculation or table in `formula`, and safety-critical
calculations include a fixed `caution`. Give the result with all applicable conditions and the caution, including in voice mode. Ask carries the caution into the answer even if the model omits it. Percent arguments take values such as `85%` or `0.85`.
Kinds such as `oak` and `dial` are arguments and may be double-quoted. For scalar results with a convertible unit, append `to <unit>` after the call.

| Area | Examples |
| --- | --- |
| Water | `rain(100 m^2, 10 mm, 85%)`, `tank(cylinder, 6 ft, 4 ft)`, `boil(6500 ft)`, `water(group, 8, 2 days)` |
| Food | `cups(all-purpose flour, 2 cups)`, `canning(5200 ft, dial)`, `canning(5200 ft, peaches_hot_quarts, yellow_flesh)` |
| Growing | `plant(tomato, indoors, 2026-05-20)`, `due(goat, 2026-11-03)`, `livestock_water(cow_calf_pair, 2, 3 days)` |
| Heat and power | `firewood(oak, 3 cords)`, `battery(runtime, 100 Ah, 12 V, 50%, 90%, 35 W)`, `solar(controller, 400 W, 12 V)` |
| Loads | `ice(5000 lb, clear, stationary)`, `rope(500 lbf, general, knotted)` |
| Travel and weather | `pace(800, 64, 100 m)`, `wind_chill(20 degF, 20 mph)`, `sun(times, 43.615, -116.202, today)`, `moon(times, 43.615, -116.202, today)` |
| Medical | `dose(20 kg, 10 mg/kg, 20 mg/mL, 100 mg)` uses supplied directions. `drip(100 mL, 30 min, 60 gtt/mL)` requires the factor from the actual IV set label. |
| Electrical and radio | `wire(20 A, 10 ft, 12 V)`, `rcode(yellow violet red gold)`, `antenna(dipole, 7.15 MHz)`, `coax(lmr-400, 50 ft, 915 MHz)` |

Sun and Moon times are in UTC and assume an unobstructed horizon. Medical dose calculations use the supplied prescription and label concentration.
Ordinary expressions still work. `12000 mAh / 0.8 A to hours` gives 15 hours, `8 Wh / 2 W` gives 4 hours, and
`1 liter to fluid ounces` uses US fluid ounces.

Dates. Before the expression goes to fend, a date layer answers these forms, and only these:

- a date is `YYYY-MM-DD` or `today`; `today` is the date part of the tool's `now` (the phone's local date, pinned in
  captures), never the system clock;
- `<date> - <date>` gives the days between, `"N days"` (N may be negative; `"1 day"` and `"-1 day"` are singular, `"0 days"`
  is plural);
- `<date> + <n> days|weeks` and `<date> - <n> days|weeks`, with `n` a whole number without a sign, give a date as
  `"YYYY-MM-DD (Thu)"` (the weekday as its three-letter English abbreviation);
- a lone `<date>` gives that date with its weekday.

`today`, `day(s)` and `week(s)` may be written in any case, and the spaces are optional (`today+30days`). The result is
always exact. `assumptions` is `["today is YYYY-MM-DD (the phone's local date)"]` when `today` was used, otherwise empty.

```json
{"ok": true, "expression": "today - 2026-10-20", "result": "9 days", "exact": true,
 "assumptions": ["today is 2026-10-29 (the phone's local date)"]}
{"ok": true, "expression": "2026-10-29 + 2 weeks", "result": "2026-11-12 (Thu)", "exact": true, "assumptions": []}
```

Any other expression containing a date or `today` (other arithmetic, a fraction or a signed `n`, other units, an
impossible date such as `2026-02-30`, or a result outside the years 0001-9999) fails with `calc_failed` and the detail
`dates work only as date - date, or date + or - a whole number of days or weeks; write dates as YYYY-MM-DD or today`.
`today` with no readable date in `now` fails with `unable to get the current date`.

Clock times. Before the expression goes to fend, a clock layer answers an expression that starts with a 24-hour clock time
`H:MM` or `HH:MM` (00:00 to 23:59), in these forms and only these:

- `<time> + <duration>` and `<time> - <duration>`, where a duration is a number (decimals allowed) and `h`, `hr`, `hrs`, `hour`
  or `hours`, or `min`, `mins`, `minute` or `minutes`; several durations may follow, each with its own sign
  (`09:00 + 1 h + 30 min`);
- `<time> - <time>`, the time from the second to the first (`17:30 - 09:00` is `08:30`).

`result` is `HH:MM`. A result past midnight wraps and ends with a day count in brackets: `22:00 + 6 h` is `04:00 (+1 day)`,
`01:00 - 2 h` is `23:00 (-1 day)`, and `06:15 - 22:00` (the first time is on the next day) is `08:15 (+1 day)`. A duration that
is not a whole number of minutes is rounded to the minute and `exact` is false. `assumptions` is
`["24-hour clock; no date, time zone or daylight saving is applied"]`. Any other expression that starts with a clock time
(a time with no duration, a duration without a unit, a sum of two times, a time not on the clock such as `25:00`) fails with
`calc_failed` and the detail `clock times work only as time +/- duration (a number with h or min, e.g. 09:00 + 6 h) or time - time (e.g. 17:30 - 09:00); write times as HH:MM on a 24-hour clock`
(or `a clock time is HH:MM from 00:00 to 23:59`). An expression that does not start with a clock time is not touched, so a
named formula with a time among its arguments is unchanged. The tool description text is unchanged: the model is told to write
a formal expression, and the call above is one.

`assumptions` has one line for each unit in the expression whose definition varies by country or convention, in order of
first appearance, each line once; it is empty when there are none. `drop` and `drops` give "1 drop = 0.05 mL". For IV tubing use `drip` with the actual labelled factor. General arithmetic has no `gtt` volume conversion.
`gallon`, `gal`, `quart`, `qt`, `pint`, `pt`, `cup`, `fluid_ounce`, `floz`, `tablespoon`, `tbsp`, `teaspoon` and `tsp`
(and their plurals) are US customary units and give "US customary units (1 gallon = 3.785 L)". For the imperial
gallon write `imperial_gallon` (or `ukgal`): 4.54609 L, no assumption line. fend has no plain `ton`; use `short_ton`,
`tonne` or `t`.

Temperature. `98.6 degF to degC` converts an absolute temperature (`37 °C`; `degF` and `degC` are the same as `°F` and `°C`,
and `100 °C to °F` gives `212 °F`). In a sum the second temperature is a difference, not an absolute temperature:
`1°C+1°F` gives `1.55556 °C` (approximate), the same as adding 1 °C and a 1 °F step of 5/9 °C. The tool does nothing special for
temperatures; this is how fend works.

Errors: `bad_arguments` (no expression, an empty one, not a string, or over 300 characters) and `calc_failed`, whose
`detail` is the calculator's message (`division by zero`, `exchange rates are not available`, `unknown identifier 'ton'`,
`cannot convert from drops to unitless: ...`), `took too long`, or one of the date or clock details above.

### act (present only while the app has installed at least one action)

Modules publish the things they can do as data; the model reaches them through this one tool, so a new module needs no new
tool definition or retraining. The contract with the app (definitions, the confirm card, running actions) is
[docs/ACTIONS.md](ACTIONS.md); this section is the tool as the model and the core see it.

```json
{"type": "function", "function": {
  "name": "act",
  "description": "Do something in this app when the person asks for it, such as saving a place or adding a note. Not for answering questions. Actions marked (confirm) show the user a confirm card; nothing changes until they tap it. * = required. Actions:\nplaces.save(name:string*, place:place*, note:string) - Save a place to the user's saved places. (confirm)\nplaces.list() - The user's saved places.",
  "parameters": {"type": "object", "properties": {
    "action": {"type": "string"},
    "fields": {"type": "object"}},
    "required": ["action"], "additionalProperties": false}}}
```

The description is built from the installed definitions (the two action lines above are an example): the header, then one line
per action in module order and then the module's own order, `id(field:type*, ...) - description`, with ` (confirm)` after a
`change` action. A field is `name:type`, an enum is its values joined by `|`, and `*` marks a required field. At most 40
actions are listed. The model is trained on this exact text.

Results. The model only ever sees these:

```json
{"ok": true, "status": "needs_confirmation", "confirm_id": "c1", "action": "places.save", "title": "Save a place",
 "summary": {"name": "Elk camp", "place": "44.21000, -114.93000 (12 mi NE of Stanley)"}}
{"ok": true, "status": "done", "action": "places.list", "result": {"places": [{"n": 1, "name": "Home"}]}}
{"ok": false, "error": {"type": "bad_arguments", "detail": "note: must be at most 500 characters", "field": "note", "reason": "too_long"}}
```

A `change` action never runs from the call: the result is a confirm card for the app to show, and the model tells the user what
the card will do and that nothing happens until they tap it. What the tap came to arrives later as a system message
(`{"host_event":"act_outcome","ok":true,"status":"done"|"declined"|"failed","confirm_id":"c1","action":"places.save",...}`),
not as a tool result. A `declined` outcome ends with `"note":"The person tapped Cancel. Nothing was done or saved."`. A `read` or `open` action is run by the app and its result comes straight back as `status` `done`;
objects in `result` with an `address` carry `n` like any other tool result.

Errors: `unknown_action`; `bad_arguments` with `field` and `reason` (`missing`, `unknown_field`, `wrong_type`, `not_allowed`,
`too_long`, `out_of_range`, `bad_format`); `place_not_found` with `field` and `query`; `not_set_up` (the module is switched off).
A `place` field takes a saved place name, a place name or address, or `lat,lon`, resolved by the place resolver.

How the core and the app run the exchange (not seen by the model):

| Step | Call | Result |
|---|---|---|
| install | `cs_act_set_definitions(defs)` | per-definition rejections and the actions not listed |
| a `change` call | `cs_tool` | `needs_confirmation` with `confirm_id` (`c1`, `c2`, ...) |
| the card is shown | `cs_act_resolve(action, fields)` | the machine values to run on a tap, places as `{"lat","lon","name"?,"label"?}` |
| a `read` or `open` call | `cs_tool` | `{"ok":true,"status":"host_run","run_id":"r1","action":...,"fields":{...}}`, for the app only |
| the app has run it | `cs_act_finish(conv, run_id, reply)` | the `done` result above (or the error), to add as the call's tool message |
| the user taps | `cs_act_outcome(conv, outcome)` | the exact system message content, to add to the conversation |

`cs serve` plays the app for captures: `--actions <defs.json>` installs definitions, and `--action-results <file>` scripts what
the app returns. The file is one JSON object with two tables keyed by action id, `run` (the reply to a `host_run`, as
`cs_act_finish` takes it) and `tap` (what a tap on that action's card comes to):

```json
{"run": {"places.list": {"ok": true, "result": {"places": [{"address": "place:home", "name": "Home"}]}},
         "places.open": {"ok": false, "error": {"type": "unavailable", "detail": "Maps is not installed"}}},
 "tap": {"places.save": {"status": "done", "result": {"saved": "Elk camp"}},
         "places.delete": {"status": "declined"},
         "home.source_switch": {"status": "failed", "error": {"type": "denied", "detail": "location is off"}}}}
```

`POST /conversations/{id}/act/finish` with `{"run_id":"r1"}` plays the scripted `run` reply (or give `{"run_id","reply"}`), and
`POST /conversations/{id}/act/outcome` with `{"confirm_id":"c1"}` plays the scripted `tap` (or give `{"outcome":{...}}`); both
return what the core returns. `POST /act/definitions`, `POST /act/modules-off` and `POST /act/resolve` mirror the other three
calls.

### web_search (present only with a web-search key configured and the phone online)

```json
{"type": "function", "function": {
  "name": "web_search",
  "description": "Search the web. Only for what the offline library cannot answer or for current information (news, prices, recent events). Search the offline library first.",
  "parameters": {"type": "object", "properties": {
    "query": {"type": "string", "minLength": 1,
              "description": "What to search for, in plain words."}},
    "required": ["query"], "additionalProperties": false}}}
```

Result (text, the same form as `search`: one line per result, up to 5). Every title ends with
` (web, fetched <local time>)`, the time the result was downloaded:

```
[3] Cassia County lifts burn ban (web, fetched 2026-10-25 14:20) — The county fire marshal ended the burn ban on Friday after two days of rain...
[4] Burley, ID weather this week (web, fetched 2026-10-25 14:20) — Highs near 58 with a chance of rain on Tuesday...
```

Nothing found: `No results found.`

`read` on a web result fetches the page within a time budget and returns, in the same shape as any `read`:

```
[3] Cassia County lifts burn ban (web, fetched 2026-10-25 14:20)
<page text>
```

If the budget runs out before the page loads, `read` returns the snippet instead, followed by the line
`[full page did not load in time]`. The first line is kept (`[3] <title> (web, fetched <time>)`), the snippet follows
it, and the marker is the last line. If the page cannot be had for another reason (the server refused, it is not an
HTML or text page, or it has no text), the same output ends with `[full page not available]`. Neither is an error.

If the page loads but its text is under 500 characters (a page drawn by JavaScript often gives only navigation or a
footer), `read` returns the first line, the snippet, the text that was found (if any), and the last line
`[page had little readable text]`. That is not an error either.

Errors: `key_missing`, `fetch_failed`, `quota`, `bad_response`. Without a key, or with the phone offline, the tool is
not in the tool list, so the model cannot call it.

Web results are never stored as library content: they exist only in this conversation, with the time they were
fetched.

## Not tools

- Videos: video concepts come through `search` and `read`; citing one opens the video at the time shown.
- Model switching, downloads and settings are app screens, not assistant tools.
