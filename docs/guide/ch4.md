# 4. Services and keys

## Web search with Kagi

Kagi lets the assistant search the web when you're online. Without it, Cache answers from your offline sources and says when it can't search the web.

![Ask settings](shot:settings-assistant)

Kagi is paid. You need your own key. It costs $12 for every 1,000 searches (Kagi's API pricing page, checked 2026-10-29).

To get a key:
1. Sign in at kagi.com, or create an account.
2. Open https://kagi.com/api/keys, set up billing and add search credit.
3. Create a key and copy all of it.

To add it to Cache:
1. Go to ["Ask" > "Ask settings"](cache://settings/assistant).
2. Under "Web search", tap "Kagi API key". It opens "Settings" > "Advanced" > "API keys" at Kagi.
3. Tap "Add key", paste the key into "Key" and tap "Check and save".
4. Back on "Ask settings", turn on "Search the web when online".

Cache checks the key with one real search and says "Key saved". Saving a key turns nothing on: the switch does. The key stays on this device and is never shown again.

- If saving fails, Cache says why and keeps what you typed. For example, "Kagi didn't accept this key. Check you copied all of it." or "Can't reach Kagi. Check your connection." With no connection, "Save without checking" keeps the key anyway."
- If it says "Kagi says this account has no search credit left, or has reached its limit. Check your balance, then try again.", add credit.

Kagi's API terms: https://kagi.com/privacy/api

## Change or turn off web search

1. Go to ["Ask" > "Ask settings"](cache://settings/assistant).
2. To stop searching, turn off "Search the web when online". The switch works with or without a key; with no key, Ask quietly uses your offline sources.
3. To replace or remove the key, tap "Kagi API key", then "Replace" or "Remove the key". Removing the key turns nothing off.

## Satellite fire hotspots with NASA FIRMS

NASA FIRMS reports possible fires seen by satellites, often hours before ground reports. Cache's "Satellite fire detections near the place (NASA FIRMS)" source shows detections from the last day near your place, with time, confidence and fire power.

It's free. You need a free FIRMS map key.

To get a key:
1. Go to https://firms.modaps.eosdis.nasa.gov/api/map_key/ and choose Get MAP_KEY.
2. Enter your email address. NASA emails you the key.

One email address gets one key. To resend or change it, log in at the FIRMS download page.

To add it to Cache:
1. Go to ["Maps" > "Maps settings"](cache://settings/maps) and tap "NASA FIRMS API key". It opens "Settings" > "Advanced" > "API keys" at NASA FIRMS.
2. Tap "Add key", paste the key and tap "Check and save". Saving turns nothing on.
3. Turn on "Satellite fire detections near the place (NASA FIRMS)" in ["Weather" > "Weather settings"](cache://settings/weather).

Limits: 5,000 transactions in any 10 minutes (NASA FIRMS, checked 2026-10-29). Cache stays far below that.

Detections are possible fires, not confirmed ones. Never wait for one before leaving if officials or what you see tell you to go.

## Idaho roads with Idaho 511

Idaho 511 is one of the 511 sites Cache reads for road events. One Cache source covers it: closures, crashes, incidents and roadwork on the map and in the Weather screen's "Happening nearby" list, plus Idaho's winter road conditions (dry, wet, snow, ice or closed). One key serves both. A key you already saved for Idaho 511 keeps working.

To add it, to get the key and to see the other 511 sites, see "Road events and road work on the map" in this chapter. Limit: ten calls every 60 seconds (Idaho 511 developer page, checked 2026-10-29). The page states no price.

## Traffic at a place with TomTom

TomTom's traffic data gives the current and normal speed on the road nearest a place, travel times, and whether the road is closed. Cache's "Traffic flow at the place (TomTom)" source uses it.

It's free up to 20,000 traffic flow requests a month, with no credit card. Beyond that TomTom charges per use (TomTom pricing page, checked 2026-10-29).

To get a key:
1. Sign up at https://my.tomtom.com/.
2. Create an API key and copy it.

To add it to Cache:
1. Go to ["Maps" > "Maps settings"](cache://settings/maps) and tap "TomTom API key". It opens "Settings" > "Advanced" > "API keys" at TomTom.
2. Tap "Add key", paste the key and tap "Check and save". Saving turns nothing on.
3. Turn on "Traffic flow at the place (TomTom)" in ["Weather" > "Weather settings"](cache://settings/weather).

## Weather forecasts with Open-Meteo

Open-Meteo provides Cache's forecast: current conditions, tonight, and up to 16 days for any place in the world. No account or key is needed.

To switch it on:
1. Go to ["Weather" > "Weather settings"](cache://settings/weather).
2. Turn on "Weather forecast".
3. Choose the places to watch under "What weather watches" on that page.

Forecasts download while online and stay for offline use until they expire. Cache says how old they are.

Terms (Open-Meteo terms page, checked 2026-10-29): the free service is for non-commercial use, such as personal apps without subscriptions or ads. Limits are under 10,000 calls a day, 5,000 an hour, 600 a minute and 300,000 a month per device or application. The data is CC BY 4.0, so Cache credits Open-Meteo. Cache updates each place about every three hours, far below those limits.

## Weather alerts with the National Weather Service

The National Weather Service (NWS) gives active watches, warnings and advisories for a place in the United States. That includes civil emergency and evacuation messages it sends. It's free with no key (NWS API documentation, checked 2026-10-29). Cache identifies itself to the service as the NWS asks.

To switch it on:
1. Go to ["Weather" > "Weather settings"](cache://settings/weather).
2. Turn on "Weather alerts".

An empty list means only that the Weather Service lists none for that place. It doesn't cover local evacuation orders posted elsewhere, fires or road closures.

## Emergency alerts from FEMA (IPAWS)

IPAWS is FEMA's public alert feed. The device reads it directly from FEMA. It is free and needs no key.

Cache shows it as the "Emergency alerts" source. Its provider is FEMA IPAWS.

To switch it on:
1. Tap "Turn on weather". It switches on "Emergency alerts" with "Weather alerts".
2. Or go to ["Weather" > "Weather settings"](cache://settings/weather) and turn on "Emergency alerts".

If "Weather alerts" was already on, Cache switches it on once when the source list offers it. After that it is your switch.

The same alert can come from the Weather Service and from IPAWS. Cache shows and pops it up once.

Each alert shows "Event", "Severity", "Issued by", "Area" and "Expires". It also shows "Instructions" when the alert carries them, or "Details" when it carries only a description.

An alert matches your place, or a region's whole area.

An empty list means only that no active emergency alerts are listed for that place.

## Wildfires with WFIGS

The Wildland Fire Interagency Geospatial Services (WFIGS) group publishes current US wildfire incidents and perimeters through the National Interagency Fire Center's open data site. No account or key is needed.

The "Wildfires" switch turns on both:
- incidents near your place, largest first;
- perimeters, the fire's mapped edge.

To switch it on:
1. Go to ["Weather" > "Weather settings"](cache://settings/weather).
2. Turn on "Wildfires".

Fire data lags the fire. A perimeter is the last mapped edge, and fast fires can move miles between updates. If officials order you out or you see fire or heavy smoke, leave. Don't wait for the map.

## Earthquakes with the USGS

The U.S. Geological Survey's feeds list recent earthquakes worldwide. Cache has two sources: magnitude 2 or more near your place (300 km by default), and a past-day feed of magnitude 2.5 or more. No account or key is needed. The USGS asks automated apps to use its real-time feeds (USGS event service page, checked 2026-10-29).

To switch it on:
1. Go to ["Weather" > "Weather settings" > "More sources"](cache://settings/weather).
2. Turn on the earthquake source.

These report earthquakes that already happened. They are not warnings. After strong shaking, drop, cover and hold on until it stops. Then check for damage and gas leaks. Near a coast, move to high ground if the shaking was long or strong.

## Space weather with NOAA SWPC

NOAA's Space Weather Prediction Center publishes alerts, watches and warnings for solar flares, radiation storms and geomagnetic storms. It also gives the R, S and G scales, the planetary Kp index and the 10.7 cm solar flux, which sets HF radio conditions.

Cache has four sources for these. They aren't tied to a place. No account or key is needed (SWPC data service: services.swpc.noaa.gov, checked 2026-10-29).

To switch them on:
1. Go to ["Weather" > "Weather settings" > "More sources"](cache://settings/weather).
2. Turn on each SWPC source.

## River levels with NOAA NWPS and the USGS

NOAA's National Water Prediction Service (NWPS) gives river forecast gauges: the latest stage and flow, the next forecast and the flood category. None of these sources needs a key.

Cache has three sources:
- "River levels": gauges within 40 miles of your place, nearest first;
- a full forecast for one gauge, chosen by its id (for example BIGI1);
- for Idaho only, the latest flow and gage height from USGS stream gages within 60 miles.

To switch them on:
1. Go to ["Weather" > "Weather settings" > "More sources"](cache://settings/weather).
2. Turn on each river source.

Flow is in cubic feet per second (cfs; kcfs is thousands). Never judge a crossing safe from a gauge. Six inches of moving water can knock a person down and a foot can carry a car away. Turn around.

## Road work zones in Idaho (WZDx)

Idaho publishes road work zones and lane closures in the Work Zone Data Exchange (WZDx) format. Add the Idaho DOT feed under "WZDx road work"; no key is needed. It shows the most restrictive first, then the nearest. See "Road events and road work on the map" in this chapter.

## Road events and road work on the map

Two sources draw closures, crashes and road work on the map. They also feed the Weather screen's "Happening nearby" list and what the assistant can tell you about the road.

- "511 road events" works with 16 state and provincial 511 sites. It shows closures, crashes, incidents and planned road work, with the closed stretch and a detour when the site gives one. 10 of the sites also give winter road conditions, and one source covers both.
- "WZDx road work" reads the US Department of Transportation's work zone feeds. It shows planned work zones and lane closures. 30 feeds work today and 5 of them need a key. 2 more are available by request from the publisher, and 4 need a key whose instructions are not verified yet, so they are not supported yet.

Some places have both. A 511 site reports what is happening now; a WZDx feed reports planned work. When both describe the same work zone, the map draws it once, from the 511 site.

What the map draws is what Cache has already downloaded for the places it watches and the maps on your device. Moving the map downloads nothing. Tap a closure, a crash or a work zone for its card. An event whose data is out of date is drawn faded, with its age on the card.

### Add a 511 site

1. Go to ["Maps" > "Maps settings"](cache://settings/maps).
2. Under "Road events", tap "Add a 511 site", then tap your state or province. Use the search box, or "Enter another site" for a 511 site that is not listed.
3. In "Maps", tap the key row named for the site, for example "511 key (511.idaho.gov)", or open "Settings" > "Advanced" > "API keys". Tap "Add key".
4. Create an account on the site, or sign in.
5. Open the site's developer page.
6. Request a Developer API key.
7. Copy the key shown on that page.

Every site needs its own key. Each site allows ten calls every 60 seconds, and Cache stays under that. Adding a key does not turn anything on: switch the source on under "Road events".

### Add road work (WZDx)

1. Under "Road events" in ["Maps" > "Maps settings"](cache://settings/maps), tap "Add a road work feed".
2. Tap a feed from the list, or tap "Paste a feed URL". Cache removes any key or token from a pasted address; a feed that needs a key gets its own key row in "Maps", for example "WZDx key (Ohio DOT)".

Feeds that are by request or not supported yet are listed but cannot be added. The list in Cache can be longer than the tables here.

### Supported 511 sites

| Site | Covers | Winter road conditions | Link |
|---|---|---|---|
| 511.idaho.gov | Idaho | Yes | [Key page](https://511.idaho.gov/developers/doc) |
| 511wi.gov | Wisconsin | Yes | [Key page](https://511wi.gov/developers/doc) |
| az511.com | Arizona | No | [Key page](https://az511.com/developers/doc) |
| 511ga.org | Georgia | No | [Key page](https://511ga.org/developers/doc) |
| 511.alaska.gov | Alaska | Yes | [Key page](https://511.alaska.gov/developers/doc) |
| ctroads.org | Connecticut | No | [Key page](https://ctroads.org/developers/doc) |
| 511la.org | Louisiana | No | [Key page](https://511la.org/developers/doc) |
| nvroads.com | Nevada | Yes | [Key page](https://www.nvroads.com/developers/doc) |
| udottraffic.utah.gov | Utah | No | [Key page](https://www.udottraffic.utah.gov/developers/doc) |
| drivenc.gov | North Carolina | Yes | [Key page](https://www.drivenc.gov/developers/doc) |
| 511.alberta.ca | Alberta (Canada) | Yes | [Key page](https://511.alberta.ca/developers/doc) |
| 511on.ca | Ontario (Canada) | Yes | [Key page](https://511on.ca/developers/doc) |
| manitoba511.ca | Manitoba (Canada) | No | [Key page](https://www.manitoba511.ca/developers/doc) |
| 511.gnb.ca | New Brunswick (Canada) | Yes | [Key page](https://511.gnb.ca/developers/doc) |
| 511nl.ca | Newfoundland and Labrador (Canada) | Yes | [Key page](https://511nl.ca/developers/doc) |
| 511yukon.ca | Yukon (Canada) | Yes | [Key page](https://511yukon.ca/developers/doc) |

### Supported road work feeds

| Feed | Covers | Key needed | Link |
|---|---|---|---|
| Maricopa County DOT | Arizona | No | - |
| Metropolitan Transportation Commission San Francisco | California | Yes | [Key page](https://511.org/open-data/token) |
| Colorado DOT | Colorado | Yes | [Key page](https://maps.cotrip.org/help/section/for-developers.html) |
| Delaware DOT | Delaware | No | - |
| Florida DOT | Florida | No | - |
| Florida DOT (second feed) | Florida | No | - |
| Hawaii DOT | Hawaii | No | - |
| Idaho DOT | Idaho | No | - |
| Indiana DOT | Indiana | No | - |
| Iowa DOT | Iowa | No | - |
| Kansas DOT | Kansas | No | - |
| Kentucky Transportation Cabinet | Kentucky | No | - |
| Louisiana DOTD | Louisiana | No | - |
| Maryland DOT | Maryland | No | - |
| Michigan DOT | Michigan | By request | [Key page](https://www.michigan.gov/mdot/travel/safety/efforts/its/its-data) |
| Minnesota DOT | Minnesota | No | - |
| Mississippi DOT | Mississippi | No | - |
| Missouri DOT | Missouri | No | - |
| St. Charles County | Missouri | No | - |
| CivicLink | United States (other) | No | - |
| NHDOT, VTrans and MaineDOT | New Hampshire, Vermont, Maine | No | - |
| New Jersey Institute of Technology | New Jersey | No | - |
| New York DOT | New York | No | - |
| North Carolina DOT | North Carolina | Yes | [Key page](https://www.drivenc.gov/developers/doc) |
| North Dakota DOT | North Dakota | No | - |
| National Park Service | National Park Service | Yes | [Key page](https://www.nps.gov/subjects/developer/get-started.htm) |
| Ohio DOT | Ohio | Yes | [Key page](https://publicapi.ohgo.com/accounts/registration) |
| Oklahoma DOT | Oklahoma | No | - |
| Pennsylvania Turnpike Commission | Pennsylvania | By request | [Key page](https://datahub.transportation.gov/api/views/69qe-yiui/files/de6330ba-7e11-4335-9a3f-caf24015dc1a) |
| City of Austin | Texas | No | - |
| Washington State DOT | Washington | No | - |
| Wisconsin DOT | Wisconsin | No | - |

## Adding more sources

Every source comes from Cache's source list, which the app downloads when online. Nothing is on until you choose it.

- Featured sources are first in ["Weather" > "Weather settings"](cache://settings/weather). The rest are under "More sources".
- A source that needs a key says "Needs a key" on its row. Its page has a key row, for example "NASA FIRMS API key", that opens "Settings" > "Advanced" > "API keys" at that key. Add the key there.
- To add a web service of your own, tap "Add your own source" at the bottom of "More sources". See chapter 3, Add your own source.
- To add a source file or a list someone gives you, tap "Or import a source file" on that page. Cache checks every source and adds nothing until you say so.

## Libraries from Kiwix

Kiwix publishes free offline copies of Wikipedia, medical guides and how-to sites as ZIM files.

1. [Open "Library" and tap "Add to Library"](cache://library/add).
2. Search the catalog, or use the language and category chips such as "Medicine" or "Preparedness".
3. Download from "Ready-made collections · free from Kiwix".

In Discover, check the source and size on a library's row. Tap "Download" to get that edition. When it is ready, tap its title to read it. Cache keeps catalogue editions up to date under your data settings. An imported ZIM stays as you added it.

Large files can be several gigabytes. Wikipedia comes with pictures (maxi) or without (nopic). The versions without pictures are much smaller.

Each new ZIM is indexed in the background, which can take a while. Its PDFs, EPUBs and video captions are made searchable too, a little at a time.

- If you're on mobile data, it waits for Wi-Fi unless you allow mobile data.

## Models from Hugging Face

Cache's assistant runs a model on your device. Models download from Hugging Face.

1. Tap the model name at the top of "Ask" and choose "Manage models".
2. Tap "Search Hugging Face", or "Choose a file" for a .gguf file you already have.

Cache shows each file's size and whether it fits this device. It lists single-file GGUF models only.

- If a model is marked "Not supported: Cache needs a model that can use tools", pick another.
- If a model needs a Hugging Face account, get it in a browser, then use "Choose a file".

## Videos from PeerTube

Cache's Videos module plays videos from PeerTube sites, which anyone can run.

1. Open "Videos" and tap "Add a video site".
2. Type the site's address, for example tube.example.org.

Signing in is optional. You only need it for videos the site keeps behind a sign-in. You can save videos for offline viewing. Smaller sizes save space. See Videos in chapter 2.
