# 1. Getting started

## Set up Cache

On a fresh install, Cache opens "Maps". You can get your local offline map here. A device you have already set up opens "Home".

1. If Cache needs your position, tap "Use my location" and allow location in your device's prompt. To choose an area by name instead, type in "Search places, regions or coordinates" and tap a result marked "Offline region".
2. Check the region name, download size and available space. Tap "Download". On mobile data, the local offer lets you choose "Wait for Wi-Fi" or "Use mobile data". If it needs more room, free the amount shown and tap "Check again".
3. For your local offer, the percentage appears on the map. When it finishes, the same spot says "[region] is ready offline". A stopped download offers "Carry on". If it failed, tap "Try again".

You can leave Maps at any time. On "Home", tap "Discover" for activities, libraries and maps. You can add a model later for "Ask" or turn on weather from its own card. To hide the Discover card, tap "Hide". You can bring it back in "Edit Home".

## Choose a model

The model is the AI that answers in "Ask". Pick an on-device model for offline use, or connect to an OpenAI-compatible server you can reach. A model is optional. Without one, Cache is search only. See Use Cache with no model in chapter 2.

![The Models screen](shot:models-screen)

1. Tap the model name at the top of "Ask" to open "Models". You can also go to ["Ask" > "Ask settings"](cache://settings/assistant) and tap the model row.
2. Look under "Recommended". Each card says how well it fits your device: "Fits device RAM", "May be tight on RAM" or "Too large for device RAM".
3. Pick one that fits. If you're unsure, take the smallest.
4. Tap its download button, then "Download" in the pop-up.
5. When it finishes, tap the model under "On this device". Its line says "Loading…", then "Active".

When the first model reaches the device, Cache says "Ask is on." Tap "Open" to go to "Ask". Nothing opens by itself.

An on-device model is about 3 to 5 GB.

To use a network model, open "Models" and tap "Add a network model". Enter the server address (including its port when needed) and an optional API key, then tap "Connect". A bare address uses HTTPS for public servers and HTTP for local addresses. Public servers require HTTPS. The API path defaults to /v1; include /api for Open WebUI, or another API base path your provider supplies. Cache lists the server's models in this same picker. Tap a model to use it and return to Ask. From Ask, that takes five taps without a key or six with a key, counting field focus, plus typing. No extra screen or confirmation is needed.

Your questions and matching source snippets go to the selected server. Cache runs its own tools, searches and citation checks on your device; it does not use server knowledge bases or server tools. Each server model gets one test request to call a test tool. Models that fail are marked as unsupported and cannot be selected. API keys stay in secure storage and are excluded from sync and exports. Automatic local discovery is not included.

If the server cannot be reached, Ask uses an installed on-device model and shows a notice. If none is installed, it explains that an on-device model is needed for offline answers. A rejected API key or an unsupported model does not trigger a substitute model.

The models under "Recommended" are the default choice. Below them is a section called "Experimental". It says: "Not part of the standard set. Some are uncensored and not recommended." Each uncensored model there is marked "Uncensored".

- If you're on mobile data, the download waits for Wi-Fi. See Downloads, Wi-Fi and mobile data.
- If a model says "Not supported: Cache needs a model that can use tools", pick another.
- If there's no room, the pop-up is "Not enough space". Tap "Free up space".

## The search model

The search model is a small second model, 605 MB. Cache uses it to search by meaning in your libraries and places. It is not a chat model.

It comes with your first model. The download pop-up has the line "Search model (once, for searching by meaning)".

If its download stops:
1. Open the Models screen.
2. Find the search model's row. It says Stopped, then the reason and how much is downloaded.
3. Tap "Resume".

While another model is downloading, the search model's row says it is waiting for that model to finish. It starts by itself when that download is done.

- If a library needs a different model, a search in it says "Meaning search needs the model [name]." Cache can't download that model. It searches by keywords instead.

## Unload or delete a model

Unloading frees the memory a model uses. Deleting frees its storage.

![The Models screen](shot:models-screen)

1. Open the Models screen.
2. Tap "Unload" next to the active model, or "Delete" next to one you don't use.
3. For a delete, confirm in the pop-up.

If it is your last chat model, the pop-up adds "Ask will turn off. Saved chats stay readable." "Ask" then leaves the bar until you add a model. Your saved chats stay and open to read.

You can also hold the model name at the top of "Ask" to open its model menu.

## Find a model on Hugging Face

Use this when the model you want isn't under "Recommended".

![The Hugging Face search](shot:hf-search)

1. Open the Models screen and tap "Search Hugging Face".
2. Type a model name. Only single-file .gguf models are shown.
3. Tap a result to see its files and sizes. Each says whether it fits this device.
4. Tap "Download" next to the file you want, then confirm.

- If a model needs a Hugging Face account, Cache can't download it. Get the file in a browser, then use Use a model file you already have.
- If it is marked "Not supported: Cache needs a model that can use tools", pick another.

## Use a model file you already have

You can copy a .gguf file from your device into Cache.

![The Models screen](shot:models-screen)

1. Open the Models screen and tap "Choose a file".
2. Pick the .gguf file. Cache copies it into its models folder.
3. Tap the model under "On this device" to load it.

If the model can't use tools, it is marked "Not supported: Cache needs a model that can use tools".

## Downloads, Wi-Fi and mobile data

For a single map or library in "Discover", the row shows the source, download size and free space. Tap "Download" to start. Cache asks again if it needs a mobile-data choice, the cost or free space is uncertain, or the download won't fit. Models and bundles let you review their contents before you start.

![The download pop-up](shot:download-popup-new)

The pop-up shows each item's size and a storage bar, for example "103 GB free, 100.9 GB after". Tap "Download" to go ahead.

To allow mobile data for big downloads:
1. Go to ["Settings" > "Storage"](cache://settings/storage).
2. Turn on "Mobile data downloads".

Weather and alerts always update, on any connection.

- If you're on mobile data with that switch off, the pop-up offers "Wait for Wi-Fi". It is the default. The download starts when you're on Wi-Fi.
- If you want it now, tap "Download now".
- If it won't fit, the pop-up is "Not enough space". It says "[Name] needs [X]. You have [Y] to use; Cache keeps [Z] free for the device." Tap "Free up space" to open "Storage". See Storage full in chapter 6.
- If a download stops, it picks up where it left off. See A download stopped in chapter 6.

## Download a region

A region lets you use its map, directions and published places offline. Its directions package includes road routing, places for landmark prompts where available, road notes and terrain heights where published. On Android and iPhone it also gets Joe, the offline guidance voice. Cache keeps shared files such as Joe once for the regions that need them.

To get another area, open "Maps", type its name in "Search places, regions or coordinates" and tap the result marked "Offline region". Check its name and cost and tap "Download". In "Discover", a suggested region already shows its source, size and free space beside "Download".

To browse the list of regions:

1. Open "Maps", tap "Layers", then ["Download a region"](cache://maps/regions). You can also go to ["Maps" > "Maps settings"](cache://settings/maps) and tap "Download a region" or "Download another region".
2. Find your region. Each row shows its kind and size, for example `County · 19 MB`.
3. Tap its download button.
4. In the pop-up, check the size and storage, then tap "Download".

To get several at once:
1. Tap "Select" in the header.
2. Tick the regions.
3. Tap "Download N · size", then confirm.

If your area isn't listed, tap ["Draw your own area instead"](cache://maps/draw).

- If a row says `off-road shared with Idaho`, that state's off-road data is downloaded once for all its regions.
- "Size unknown" means Cache has no figure yet. The confirmation shows an estimate if one becomes available.
- On a Linux computer linked to your phone with Maps sharing on, the region list also includes the phone's shared regions. You can read the shared map and preview routes and turns.
- If the list won't load, connect once. It says "Couldn't read the list of regions. It needs a connection the first time."
- If you're on mobile data, see Downloads, Wi-Fi and mobile data.
- If a download stops, see A region's own page.

## The region download pop-up

When you choose a region from search or the regions list, the title tells you what Cache will download.

- For a new region, "Download [region]?" lists its packages, such as "Map, directions and off-road.", and the size. Directions includes published places for that area.
- Several regions: "Download 3 regions?" with each size.
- A region partly here: "Carry on with [region]?" It says how much is to go and how much is already here.
- Off-road missing: "Add off-road to [region]?" It says what is already here and what is to download.
- Not enough room: "Not enough space". It says "[Name] needs [X]. You have [Y] to use; Cache keeps [Z] free for the device." The buttons are "Cancel" and "Free up space".

When the size and free space are known, "Device storage" shows the free space before and after.

Tap "Download", "Carry on" or "Free up space" to go ahead, or "Cancel".

- If you're on mobile data with "Mobile data downloads" off, the pop-up offers "Wait for Wi-Fi" first. See Downloads, Wi-Fi and mobile data.
- If the state's off-road data is already here, the pop-up says only this area's terrain is new.

## Region download progress and off-road data

Open "Regions" and tap "Local". The row shows progress for the whole region. Tap the region for its parts. A part that is ready already works. "Directions" includes the local places and voice needed for guidance. If a download stops, tap "Resume" on its row. See A region's own page.

## Off-road data in regions

Off-road routing needs a state's off-road data and the terrain heights of your area. Cache shares the state's data between regions.

- A state's off-road data downloads once, for all that state's regions.
- Each region adds its own terrain heights.
- The "Local" tab lists it under "Off-road data", with `used by` the regions that use it.

It says "Each state's off-road data is downloaded once and kept while a region that uses it is on this device."

- If a region says `On this device · off-road not added`, open it and tap "Add".

## A region's own page

Tap a region on the "Local" tab, or in "Maps" > "Maps settings", to open its page. It shows the region's total size and each part with its state.

1. Open the region. Depending on what you downloaded, you may see "Map", "Directions" and "Off-road", or a separate "Places" entry for standalone places.
2. Read each state: "Ready", a percentage with `to go`, waiting, or "Stopped".
3. Fix a part right there. A stopped or failed part has "Resume", or "Free space" if the device is full. Missing off-road says "Not on this device", with "Add".

Below the parts, "Map layers in this region" lists each layer the same way.

To remove the region, tap "Delete [region]" at the bottom. The "Region options" menu is at the top right.

- In "Discover", a stopped region offers "Carry on", a failed one offers "Try again", and a complete region shows "Added".
- If you're offline, connect first.

If places are not published for the region yet:
- The region row says "Places not available yet" after its size. The "Regions" sheet row says the same.
- If its page lists "Places" separately, tap "Not available yet for this area" for the reason. Cache checks again automatically.

If a part failed because the device is full:
- The part's fix button is "Free space".

If "Resume" fails twice:
1. Tap "Delete and start again" on the region's page.
2. In the pop-up, read "What is on this device for [region] is deleted, then downloaded again."
3. Tap "Start again". Cache says "Starting [region] again".

## Press and hold a region

Press and hold a region for its quick menu. It is the same on the "Local" tab, in the Regions sheet and in "Maps" > "Maps settings".

1. Press and hold the region.
2. Choose "Carry on", "Check for update" or "Delete". A region with no off-road also has "Add off-road".

"Open" shows the region's page. Tapping the region does the same.

- "Delete" asks first. If Maps sharing is on and a device is linked, the confirmation explains that deleting the region removes it from all synced devices. Files another region still uses stay.

## Update or remove a region

Cache keeps the directions package, map, terrain and installed off-road data current for the regions you downloaded. Updates follow your data setting, available space and download pauses. You can keep using the installed data while its replacement downloads.

To remove a region, press and hold it and tap "Delete", then confirm. It says "[region] deleted".

## Check for region updates

Open "Regions" and tap "Updates" to see the status. "Directions" lists the package for each region. Tap a region for its details. A separate "Places" row can appear for places downloaded on their own.

Updates run automatically. To check immediately, tap "Check for updates". You can also press and hold a local region and tap "Check for update".

## Add to your Library

The Library holds offline copies of Wikipedia, medical guides and survival manuals from Kiwix. They are free and work with no signal.

1. Open "Discover" from "Home", or [open "Library" and tap "Add to Library"](cache://library/add).
2. Find an edition under "Libraries". Use "See all" to browse the full catalogue, or type in "Search Discover" ("Search resources" inside "Add to Library").
3. Read the source, size and free space beside the edition. Tap "Download". If the size is unknown or estimated, check the figure in the confirmation. If the device asks about mobile data or space, choose how to proceed.

When it finishes, Cache checks the file and adds it to "ZIM Collections". In "Discover", tap the title of an edition marked "Added" to open the reader. You can read while the row says "Indexing". Search inside it works when indexing ends.

A single download offers "Pause" while running, "Carry on" after a pause and "Try again" if it fails. For an activity with several items, tap "Get", review the items and changes together, then confirm. The tile shows progress while you browse. Tap the active tile for individual items and their retry controls.

If the library holds PDFs or EPUBs, or videos with captions, Cache makes those searchable too, in the background. Nothing to switch on. See Search inside PDFs, EPUBs and captions in chapter 2.

Versions without pictures are much smaller.

- If you're on mobile data, the pop-up may offer "Wait for Wi-Fi".
- If there's no room, the pop-up is "Not enough space". Tap "Free up space".
- If indexing seems slow, see An index still building in chapter 6.

## Add your own library

A library is a set of passages Cache searches and cites. You add one from a file or a link someone gave you.

1. [Open "Library" and tap "Add to Library"](cache://library/add).
2. Tap "Your own library".
3. Choose "From a file on this device" and pick the file. Or choose "From a download link", paste an https:// link and tap "Download".
4. Watch the card. It shows each step. "Cancel" stops it.
5. When it's done, the library appears in "Catalog" under "Your own". A library of books puts its books on "Bookshelves".

A .zim file you already have is added the same way.

- If Cache closes before it finishes, the unfinished part is cleared. Add the library again.
- If you add the same link again, a cut-off download continues.
- If it asks "Choose its settings file", tap "Choose file" and pick cache-library.json.

## Update a library you already have

Cache automatically checks for newer releases of the catalogue editions you chose. It downloads the same source and edition when your data setting allows and there is room. A paused or failed transfer stays under your control. The old edition stays readable until the replacement is indexed. Adding a new source or an optional collection is still your choice.

For your own library from a file or link:

1. Add the new copy as in Add your own library.
2. When Cache asks, tap "Update".

The new copy replaces the whole library once it opens.

- If the new copy can't be opened, the old one is kept.

## Make your own library

A blank template shows you how to build a library with your own tools.

![Your own library](shot:library-own)

1. [Open "Library" and tap "Add to Library"](cache://library/add).
2. Tap "Your own library".
3. Tap "Get a blank library template".

Cache says "Template saved. Its README says how to fill it."

A library searched by meaning uses the search model. Without it, Cache searches by keywords.

## Turn on weather and alerts

Weather comes on by itself. Cache switches on "Weather forecast", "Weather alerts" and "Wildfires" for where you are. "Emergency alerts" goes with the weather alerts. You don't have to turn anything on.

![The Weather screen](shot:weather)

1. On "Home", find the "Weather and alerts" card. You can also open "Weather" from "Modules".
2. Read the forecast, the warnings in force and the fires near you.

- If you're offline, Cache shows the last data and its age.
- If the card says "Not set up yet", tap "Turn on weather".
- If your location isn't watched and no other place is, the card and the "Weather" screen say "Weather is off: your location isn't watched". Tap "Watch my location" to turn it back on.

## Pick a place for weather

Use this if you'd rather not share your location, or you want the weather somewhere else.

![Choose a place for weather](shot:weather-choose-place)

1. On the "Weather" screen, tap the place's name at the top.
2. In "Places", tap "Add a place".
3. In "Find a town or place", type a town and tap it.

Cache watches that place and leaves your sources as they are.

If no place is watched, the "Weather" screen shows "Choose a place instead". It opens the same sheet. Cache watches the place and switches on the same three sources.

To keep a place for good, add it to the Places notebook. Each place has its own "Weather and alerts" switch. The same switch is under "Saved places" in ["Weather" > "Weather settings"](cache://settings/weather).

## Add more weather sources

More sources are in ["Weather" > "Weather settings"](cache://settings/weather). Featured ones come first. The rest are under "More sources", which names them and counts them.

![The Weather and alerts settings](shot:settings-weather)

1. Find the source.
2. Turn on its switch.

- If it needs a key, its row says "Needs a key", and its key row in "Settings" > "Advanced" > "API keys" says "Not set". Turning the source on without a key is fine.

You choose which alerts pop up in ["Settings" > "Notifications"](cache://settings/notifications).

## Let Cache use your location

Cache uses your location for the map, directions, nearby places, and weather where you are. It does this whenever your device allows it.

![The + menu in Ask](shot:ask-plus-menu)

To turn it off or on:
1. Go to ["Ask" > "Ask settings"](cache://settings/assistant). You can also tap the + button left of the box in "Ask".
2. Use the "Use my location" switch.

Cache doesn't ask for location in "Ask" and has no location button there.

- If you refuse, Cache keeps working. Chat goes on without your location, and you can choose a place by hand for weather.
- If the device blocks location, see If location is blocked.

## If location is blocked

When your device blocks location, "Use my location" says why.

![The Use my location row, blocked](shot:settings-location-blocked)

- "Blocked in the device's settings": location is blocked for Cache.
- "The device's location is switched off": the device's own location is off.

To fix it:
1. In "Settings", tap "Device settings" on the "Use my location" row. In "Ask", tap "Open the device's settings" in the + menu.
2. Allow location for Cache, or turn the device's location on.

## Location on the map

The map has its own location controls.

![The Maps screen](shot:maps-find-me)

1. Open "Maps" and tap the locate button ("Find me").
2. When Cache asks "Use your location?", tap "Continue".
3. Allow it in your device's prompt.

"Show my position" in "Maps" > "Layers" turns your dot on or off. When it is off, Cache doesn't read your position and forgets the last one.

"Your location" under "What weather watches" in ["Weather" > "Weather settings"](cache://settings/weather) decides whether Cache keeps weather for where you are. See What weather watches in chapter 3.
