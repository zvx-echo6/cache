# 3. Settings, page by page

## Opening Settings

Open Settings for choices that apply across Cache. Ask, Maps and Weather have their own settings controls inside each module.

![The Settings page](shot:settings)

1. Tap the gear at the top right of "Home" on a phone, or open "Settings" from "Modules". On a Linux desktop, use "Settings" in the sidebar.
2. Choose "Appearance", "Notifications", "Storage" or "Sharing and sync". "More modules" has the switches for Ask, Groups and Videos. "Help" opens the guide or runs setup again. "Advanced" has API keys, background indexing speed and logs.

The status lines show the state without opening the row. For example, "Storage" shows how much Cache uses and what is free.

There is no Library or Videos page here. Open them from "Modules". "What's new in [version]" and "Credits and licenses" are in "Library" > "Cache Documentation". See Cache Documentation in chapter 2.

At the foot of the page, a bar shows while Cache makes search ready in the background, for example `Getting search ready · 3 of 12 done`. It adds why it waits, for example `Paused · battery low (12%) · plug in to continue` or "Waits for charging (long job)". Tap it to see the queue. It goes away when the work is done. You do not need to do anything. See Background indexing speed, and Search inside PDFs, EPUBs and captions in chapter 2.

- If a row says "Not available", that part of Cache couldn't start. Restart Cache. See When part of Cache is not available in chapter 6.

## Ask settings

This page sets your model, web search, location and chats.

![Ask settings](shot:settings-assistant)

1. Go to ["Ask" > "Ask settings"](cache://settings/assistant).
2. Use a row:
   - Under "Model", tap the model's name or "Choose a model" to open the Models screen.
   - "Kagi API key": tap it to open "Settings" > "Advanced" > "API keys" at Kagi, where you add, replace or remove the key.
   - "Search the web when online": lets the assistant search the web. It works with or without a key; with no key, Ask uses your offline sources.
   - "Use my location": see below.

To get a Kagi key, see Web search with Kagi in chapter 4.

## Use my location in Settings

"Use my location" is the same switch as in the + menu in "Ask". The line under it says "Cache finds things near you".

- On Linux, Ask uses the browser's location. "How to allow" explains a blocked permission. If the page says "Needs a secure address", tap "Why?".
- If the phone blocks location, the row says "Blocked in the device's settings" or "The device's location is switched off". Tap "Device settings".

## Conversations in Settings

On ["Ask" > "Ask settings"](cache://settings/assistant), "Conversations" holds your chats.

- "Saved conversations": opens the list of chats.
- "Reported answers": your reports, each with "Share" and "Remove", and "Share all reports".
- "Delete all conversations": asks first, then removes every chat. This can't be undone.

## Maps

This page lists your regions and your map layers.

![Settings, Maps](shot:settings-maps)

1. Go to ["Maps" > "Maps settings"](cache://settings/maps).
2. Under "Regions", each region on the device has one row. A downloading region shows its parts, for example `Map stopped at 80% · Places 40% · Off-road waiting`, with "Resume".
3. Tap a region to open its page. Press and hold it for "Carry on", "Check for update" and "Delete".
4. Tap "Download a region" for your first region, or "Download another region" to add one. The package includes the map and directions, with off-road data where available. Installed regions update automatically under your data policy.
5. Under "Layers", tap "Layers" for the full list. It shows how many layers exist, how many are on, and the space they use.
6. Tap "Advanced" for layer definitions. Most people never need it.

- For the region page and the pop-up, see A region's own page in chapter 1.

## Layer definitions (Advanced)

A layer definition says how a map layer is drawn and where it comes from.

![Layer definitions](shot:settings-maps-advanced)

1. Go to ["Maps" > "Maps settings"](cache://settings/maps) and tap "Advanced" ("Layer definitions and source addresses").
2. Use the page:
   - the switch hides or shows a definition;
   - the edit button changes one, for example to use your own map server;
   - "Add a layer definition" adds a new layer, written as JSON. Tap "Save".
   - "Remove my version of this definition" puts a built-in one back.

- If a layer stops working after an edit, remove your version.

## Weather and alerts

This page turns weather sources on and off.

![The Weather and alerts settings](shot:settings-weather)

1. Go to ["Weather" > "Weather settings"](cache://settings/weather).
2. Check the top line, for example "Updated 1 hour ago". Tap the small round button next to it to refresh. It also looks for new sources in the source list. If data is old, the line warns, for example "Updated 3 days ago".
3. Under it, find a source. Featured ones come first, such as "Weather forecast", "Weather alerts" and "Wildfires". "Emergency alerts" (provider FEMA IPAWS) is a row too. It needs no key and comes on with "Weather alerts".
4. Turn its switch on or off.

Each row says what the source gives and who provides it. Tap a row to open the source's page. It has "Use this source".

The rest are under "More sources". Its row names the other sources and counts them. The count depends on what the source list offers and on what you have turned on, so it changes. Open it for a search box and sources such as earthquakes, river levels, avalanche danger, road conditions, space weather and "Satellite fire detections near the place (NASA FIRMS)". Under them is "Your own", with the sources you added, and at the bottom "Add your own source".

- A source that needs a key says "Needs a key" on its row until you add one. Its own page has a row for the key, for example "NASA FIRMS API key", that opens "Settings" > "Advanced" > "API keys" at that key. Turning the source on without a key is fine: it downloads nothing until you add the key. See Keys for data sources.
- If the list says "No sources downloaded yet. Connect to the internet and they load by themselves.", connect and come back.

Which places the data covers is set under "What weather watches" at the top of this page. See What weather watches.

## What weather watches

At the top of ["Weather" > "Weather settings"](cache://settings/weather), "What weather watches" says which places get weather.

1. Find the group "What weather watches".
2. Turn on "Your location" for "Updates while you move. Needs location."
3. Under "Regions", turn a region on or off.
4. Under "Saved places", turn a saved place on or off. It shows "None yet" if you have none. With more than 8 saved places, a "Search places" box shows.

- If "Your location" says "Location is blocked" in red, tap "Open settings" and allow location.
- If the device refuses when you turn on "Your location", the switch goes back. Cache says "Could not turn on. Location is blocked." with "Open settings".
- If nothing is on, the top line says "Nothing switched on yet".

A saved place's own page has the same "Weather and alerts" switch.

## Keys for data sources

Some sources need your own free key from the provider. Every key is added in one place, "Settings" > "Advanced" > "API keys".

![The key sheet](shot:key-sheet)

1. Go to "Settings" > "Advanced" > "API keys". "Your keys" are saved; "Keys Cache can use" are not set yet.
2. Tap the provider's row to open it, then tap "Add key". (A source's page, "Maps" > "Maps settings" and "Ask" > "Ask settings" have a plain row for the key, for example "NASA FIRMS API key" or "Kagi API key". Tap it to open the same list at that key.)
3. Tap "Get a key from [provider]" and follow the numbered steps.
4. Copy the key, come back, and paste it (or tap "Paste").
5. Tap "Check and save". Saving turns nothing on.

An open row also has "Replace", "Test key" (one request from your account), Used by, Shared with, About and "Remove the key". Removing a key turns nothing off: the sources keep their switches, and the features go back to the data on this device.

Cache checks the key with one real download. If it works, the key is saved. Saving turns nothing on.

- If it fails, the sheet says why and nothing is saved.

Keys stay on this device, in secure storage. They are never shown again. They go to a linked device only if you switch them on for it (see Sharing and sync: settings between devices). For where to get each key, see chapter 4.

## Replace or remove a key

1. Go to "Settings" > "Advanced" > "API keys". You can also tap the key's row on a source's page, in "Maps" > "Maps settings" or in "Ask settings".
2. Tap the key's row to open it.
3. Tap "Replace" for a new key, or "Remove the key". To remove it, tap "Remove" to confirm, or "Keep" to cancel.

![A source's page, with its key row](shot:source-page)

- Removing a key turns nothing off. The sources that use it keep their switches, and they go back to the data on this device until you add a key again.
- It removes the key on this device only.

## Add your own source

You can plug in any web service that answers with data in JSON, such as a sensor, a gauge or a club's own server. It then works like every other source: on "Weather", in Ask, and with its own switch.

1. Go to ["Weather" > "Weather settings" > "More sources"](cache://settings/weather).
2. At the bottom, tap "Add your own source".
3. Type a "Name" and the "Web address" of the service.
4. If the service answers for a location, put the place in the address: tap "Latitude" and "Longitude" where the address needs them. It then works for every place weather watches.
   For example, this address gives the temperature for each place weather watches: `https://api.open-meteo.com/v1/forecast?current=temperature_2m&latitude={lat}&longitude={lon}`
5. If the service needs a key, type it under "Key (if the service needs one)", and put it in the address where the service asks for it.
6. Choose "Check every": 15 minutes, 30 minutes, 1 hour or 6 hours.
7. Tap "Try it". Cache calls the address once. Nothing is saved yet.
8. On "Pick what to show", tick the values to show. Tap a name to rename it. The card at the bottom shows how it will look in "Weather and alerts".
9. Tap "Save source". It turns on and is listed under "Your own".

- If it did not work, Cache says why, for example "[site] answered with an error (HTTP [code]).", "[site] answered, but not with JSON. This version of Cache only reads JSON." or "[site] didn't answer in time." Check the address and tap "Try again".
- The key stays on this device, in secure storage. It is never part of the source.

## Import a source file

Someone may give you a source file: one source, or a list of sources. A link to a list of sources works too.

1. Go to ["Weather" > "Weather settings" > "More sources"](cache://settings/weather) and tap "Add your own source".
2. At the bottom, tap "Or import a source file".
3. Tap "Choose a file", or paste the link and tap "Check this link". Nothing is added yet.
4. Read the card: how many sources it adds, and any it left out with the reason.
5. Tap "Add these sources", or "Cancel".

The sources go under "Your own" and stay off until you switch them on. Only add files from people you trust.

## Edit or remove your own source

1. Go to ["Weather" > "Weather settings" > "More sources"](cache://settings/weather).
2. Under "Your own", tap the source.
3. Tap "Edit" to change it, then "Try it" and "Save source". A source from a file has no "Edit".
4. Or tap "Remove this source". Its key is removed too.

Sources added from a link in earlier versions are under "Your own" now, and keep their switches and keys.

## Source list address

The sources Cache offers come from its source list, which it downloads when online. You only change its address if someone gives you another one.

1. Open ["Weather" > "Weather settings"](cache://settings/weather).
2. Under "Advanced", tap "Source list address".
3. Paste the address and tap "Save", or tap "Use the default".

## Notifications

This page decides which alerts pop up.

![The Notifications page](shot:settings-notifications)

1. Go to ["Settings" > "Notifications"](cache://settings/notifications).
2. Under "Pop up for", choose one:
   - "Serious only": evacuations, severe warnings, and fires within 10 mi. This is the default.
   - "All alerts": adds watches and advisories.
   - "None": nothing pops up.
- A place set to "Custom for this place" overrides this. See Alerts for a place in chapter 5.

Emergency alerts from FEMA IPAWS follow the same choice. An extreme or severe one, or an evacuation order, is serious and pops up under "Serious only".

The same alert from the Weather Service and IPAWS pops up once. One alert near several of your places pops up once too.

Every alert is listed in "Weather" either way.

- If you choose "None", Cache asks "No pop-ups at all?". It won't interrupt you, even for an evacuation order. Tap "Turn off" or "Keep pop-ups".
- If you refused notifications, allow them for Cache in your device's settings.

## Quiet hours

Quiet hours make alerts arrive silently. Serious ones still ring.

![Quiet hours](shot:quiet-hours)

1. Go to ["Settings" > "Notifications" > "Quiet hours"](cache://settings/notifications).
2. Turn on the "Quiet hours" switch.
3. Tap "From" and choose the start.
4. Tap "To" and choose the end.

Quiet hours don't change what "Weather" lists.

## Storage

This page shows what Cache uses and lets you free space.

![The Storage page](shot:settings-storage)

1. Go to ["Settings" > "Storage"](cache://settings/storage).
2. Read the usage bar and the line such as "118 GB used by Cache · 103 GB free on this device".
3. Open a row to see its items: "Library", "Models", "Regions", "Notebooks" or "Videos and weather". "Videos and weather" opens the list "Saved videos".
4. Remove an item. A pop-up shows what it frees. Confirm.

The page also shows "Clean up" and the space kept free. On phones it also has "Mobile data downloads". Each has its own section below. For background indexing speed and the log, open "Settings" > "Advanced".

Your phone's automatic backup keeps Cache's settings only: theme, layout, weather choices and map layers. Your library, notebooks, chats, maps and linked devices are not in it. On an iPhone, API keys come back with an iCloud backup; on Android they must be entered again.

- If a download won't fit, the "Not enough space" pop-up has "Free up space". It opens this page.

## Clean up

"Clean up" removes unfinished downloads, damaged files and temporary files. It never touches what you saved.

![The Storage page](shot:settings-storage)

1. Go to ["Settings" > "Storage"](cache://settings/storage).
2. Tap "Clean up". It shows how much it will free.

- If there's nothing to remove, it says "Nothing to clean up".
- If a download is running, wait for it to finish first.

## Off-road data in Storage

Open "Regions" in ["Settings" > "Storage"](cache://settings/storage) to see an "Off-road data" group. It has a row for each state, with its size and `used by` the regions that use it. It says "Downloading" while it runs.

![Storage, Regions](shot:storage-regions)

A note explains: "Each state's off-road data is downloaded once and kept while a region that uses it is on this device."

## Background indexing speed

Cache makes your PDFs, EPUBs, captions and libraries searchable in the background. You choose how fast.

1. Go to ["Settings"](cache://settings) and open "Advanced".
2. Under "Background indexing speed", tap one:
   - "Gentle": "Keeps the device cool and the battery longer". This is the start setting;
   - "Normal": "Finishes sooner, uses more battery".

![Background indexing speed](shot:settings-indexing-speed)

Changes apply at once. Either way the work eases off when the device warms up, when the battery is low and when you are using Cache. It stops while the model writes an answer. It runs only while Cache is open.

On a Linux computer, "Gentle" leaves more time for other work. "Normal" uses more CPU to finish sooner.

The bar at the top of "Library" and at the foot of "Settings" shows the progress, for example `Getting search ready · 3 of 12 done`. Tap it for the queue. Each item there says the step it is on, for example "Reading page 12 of 300 · PDF 3 of 37 · 12 MB", and "Details" shows its last log lines. See Search inside PDFs, EPUBs and captions in chapter 2.

## The log

Cache keeps a log on this device: what it does, and what goes wrong. It helps find a problem. Nothing leaves the device unless you share it.

1. Go to ["Settings"](cache://settings) and tap "Advanced".
2. Under "Log level", tap one:
   - "Minimal": "Only what goes wrong";
   - "Standard (default)": "What Cache does, without names or content";
   - "Detailed": "Also file names, links and timings";
   - "Everything": "Also what you search, ask and write. For 24 hours". While it is on, a line at the top of every screen says so, with "Turn off". After 24 hours the level goes back to the one before.
3. To send the log, tap "Share log". Your phone's share sheet opens with the log files and a short note: the app version, the device, its free memory and storage. With "Everything" on, Cache first warns that the log holds what you searched, asked and wrote.
4. "Clear log" removes it.

On Linux, "Share log" opens sharing for the Cache Server log. A browser without a share sheet offers "Copy" and "Download".

The log takes at most about 10 MB. The oldest lines go first.

## Technical recording

In "Settings" > "Advanced", use "Start recording" under "Technical recording" to capture technical events. Use "Stop recording" to finish, then "Save recording" or "Share recording" to keep a copy. On Linux this records events on the Cache computer. Signed-in tabs share the same recording, which keeps running if you close a tab. Return to "Advanced" to stop it.

## Mobile data downloads

On phones, this switch decides whether large downloads may use mobile data. Linux uses the computer's network connection.

![The Storage page](shot:settings-storage)

1. Go to ["Settings" > "Storage"](cache://settings/storage).
2. Find "Mobile data downloads".
3. Turn it on to allow mobile data. Off is the start setting.

It covers models, Library items, regions, videos, libraries from a link, and sharing. Weather and alerts always update, on any connection. Changes apply at once, even to a download already running.

- If it's off and you're on mobile data, the pop-up offers "Wait for Wi-Fi". Tap "Download now" to go ahead once.

## Room kept free for the device

Cache never uses the last part of your storage, so the device keeps working. You can't change this.

The row "Kept free for the device" shows "10% of storage, 5 to 20 GB" and the current amount. On Linux it is called "Kept free on this computer".

- It keeps 10% of total storage free, never less than 5 GB and never more than 20 GB.
- On iPhone, Cache also stays within what iOS says is available. The stricter limit wins.

- If a download won't fit, the pop-up is titled "Not enough space". It says "[Name] needs [X]. You have [Y] to use; Cache keeps [Z] free for the device." Tap "Free up space".

## Create a group and invite people

1. Open "Groups" in "Modules". If you want to create a group and the tile is hidden, turn "Groups" on in "Settings" > "More modules".
2. Tap "Create a group". Fill in "Group name" and "Your name in groups", then tap "Create". Use a name the other members will recognize.
3. In the group, tap "Invite people". Choose "Show a code or QR" to show it in person, or "Send a link" to send the invitation. The typed code starts with `CACHE-` and has 20 characters in five blocks of four. The link and QR also carry the group name and an anchor that lets Cache check that the invitation leads to that group.
4. Keep the displayed expiry time in mind. Making a new code on this device ends its previous code. A code lets someone request admission. A member still has to approve it.

To change how you appear, open the group and tap "Change" beside your own row under "Members". In "Your name in groups", enter the name and tap "Save". The name applies to all your groups. Other members may see your previous name until their device receives the change.

## Join a group

Open "Modules" and tap "Join a group". This shortcut works even when the Groups tile is hidden. Opening it leaves Groups off until you go ahead with joining or start looking nearby.

- **Type a code or scan.** Type the member's code in the field, or tap "Scan a code" where a camera is available and point it at the member's QR. Opening a received invite link brings up the join page with the group named. Check the invitation, fill in "Your name in groups" and tap "Join". A member opens the request and chooses "Approve" or "Reject". You can close the waiting page and find the answer in "Groups". If the invitation has expired or Cache can't verify it, use "Ask for a fresh invite" when offered.
- **Join nearby.** Tap "Find a phone nearby" and keep that page open. In the group, the member chooses "Invite people" > "Invite a phone next to you", then "Invite" beside your device. Compare the three words on both screens. If they match, the member confirms with "Invite" and you tap "Join". Use "No thanks" to decline. If another member's approval is needed, Cache shows the waiting page. If Nearby is unavailable, use the code or QR.
- **Invite one of your linked devices.** The member chooses "Invite people" > "Your linked devices". Accept on the invited device itself. When other members are in the group, someone else must also approve. If the inviter is the only member, acceptance on the invited device completes the join.

## Share or pause your location in a group

Joining leaves your location off. If Cache asks about notifications, "Allow notifications" lets it tell you about group changes. You can also choose "Not now". On a phone, open the group and turn on "Share approximate location while Cache is open" to share a circle about a mile across. To show your position, choose "Exact". Each group has its own precision and background choice.

- For background sharing, turn on "Keep sharing when Cache is closed" in that group. Choose "Yes, keep sharing" and allow background location in the phone's settings when asked. "Only while Cache is open" keeps sharing in the foreground.
- On Linux, Groups uses a fixed position for the Cache computer. Open "Set this device's location", choose "Choose on the map" or enter latitude and longitude, then tap "Save". Turn on "Share approximate device location" for the group. Use "Change" when the computer moves. Until a position is set, the group receives no location from it.
- Under "Pause or stop", choose "1 hour" or "Until 8 AM tomorrow" to pause one group. "Share again now" resumes that group alone. When a pause covers every group, the action is "Resume all groups". It releases the pause for every paused group. "Stop" turns sharing off for the group.
- To stop location sharing with every group, turn "Groups" off in "Settings" > "More modules" and choose "Turn off". You keep your memberships. While it is off, Cache holds invitations and suppresses request and arrival notifications. Turning Groups back on restores each group's previous sharing choice and shows invitations still within their time limit.

## Sharing and sync: set up and link devices

Sharing keeps your own Cache devices the same. They talk to each other directly.

![Sharing and sync](shot:settings-sharing)

1. On each device, go to ["Settings" > "Sharing and sync"](cache://settings/sharing).
2. Tap "Set up sharing".
3. On the first device, tap "Show my link code". It works once, for 15 minutes.
4. On the other device, open "Enter a link code" and use "Scan a code" to read the QR. The Linux browser can show the server's pairing QR for a phone to scan. To scan with the browser's own camera, open Cache using HTTPS or localhost and allow camera access. You can also use "Copy code" on the first device and "Paste" on the second.
5. Tap "Link" on the receiving device. If someone sent you a link using "Share link", open it to fill in the code. On a Linux desktop, choose Cache if the desktop asks for an app. The link opens your configured Cache page in the browser. Sign in if asked, then confirm with "Link".
6. Each device then asks once, for example "Sync Cache settings with Desk?". It is one question for the pair, and the first answer from either device sets both. Choose:
   - "Match both ways": "Changes on either device go to both.";
   - send mine to the other device, for example "Desk follows my settings.";
   - take the other device's settings, for example "This device follows Desk.";
   - "Off": for example "Each keeps its own. You can change this on Desk's page."

When one device has answered, the other device's question becomes a short notice of what was chosen, with "OK". A later answer there does not change it. Closing the question is the same as "Off", except that it keeps the other device's answer if that device has already answered. Until one device answers, no settings go between the two.

Cache names the other device, for example "Linked with Android device". To rename this device, tap its name under "This device".

Under "Linked devices", each device says how it is connected now:
- "Same Wi-Fi": on the same network or phone hotspot as this device;
- "Bluetooth" when the peer connection uses Bluetooth;
- "Relay through rt.example.net": through an entry point you added (see Sharing and sync: ways to connect);
- "Connected, slow link: small items only": on a slow connection. Notes, places and other small items go now; bigger files wait (see
  Files that wait for a faster connection).

Tap a device to open its page:
- "Status": how it is connected, and its free space, if it says. When it is not connected, when it was last seen;
- "Waiting for Wi-Fi or a hotspot": what is held back, if anything (see below);
- "This link": whether settings go between the two. See Sharing and sync: settings between devices;
- "Activity": what Sharing and sync has done lately;
- "Rename" changes what this device calls it;
- "Sync now" syncs with that device only;
- "Unlink" stops it connecting. Files already here stay.

- If a device shows "Not reachable", open Cache on it.

## Sharing and sync: choose what to share

After linking, pick what to share.

![Sharing and sync](shot:settings-sharing)

1. On each device, go to ["Settings" > "Sharing and sync"](cache://settings/sharing).
2. Under "Shared with linked devices", switch on the kinds to share:
   - "Library": ZIM files and your own libraries;
   - "Maps": downloaded map layers, and the regions' directions, places and off-road;
   - "Models": chat models and the search model;
   - "Notebooks": notebooks, with their photos;
   - "Videos": saved videos (not where you left off in them).
3. Switch on the same kinds on both devices.

Each kind's line says how many of its items are shared and their size, or "Not shared".

To choose single items, tap the kind. Its page lists the items on this device, and on a phone the items on your linked devices too, each with its own switch:
- the switch at the top turns the whole kind on or off;
- new items you add follow that switch;
- private notebooks are listed, but start off. A computer lists only its own notebooks; switch on a phone's private notebook from that phone ("Settings" > "Sharing and sync" > "Notebooks");
- turning an item off keeps your copy and theirs.

Sync now works at three levels:
- "Sync all now" on "Sharing and sync": everything, with every device;
- "Sync all" on a kind's page: that kind only;
- the sync button on an item's row: that item only, for example to update one ZIM.

"Transfer" shows progress. "Activity" lists what happened.

Switching a kind or an item off stops sharing it. The files stay. Files whose names start with a dot are never shared.

The Shared folder of Cache 1.0 is gone. Its files stay where they were; they are just not shared any more.

- If sharing waits, "Mobile data downloads" may be off. Sync waits for Wi-Fi.
- If the other device offers more than fits, Cache fetches what fits and pauses.
- Private notebooks are left out by default. See Private notebooks in chapter 5.
- If a notebook entry changed on two devices, for example while one had "Notebooks" off, Cache combines the changes when they sync again. If both changed the same words, the other version is kept as a new entry, `<title> (other version)`. "Activity" says `Notebooks: <title>: both devices changed the same words; the other version is kept as a new entry`.

## Sharing and sync: settings between devices

Your linked devices can keep their settings the same. Each device's page has a "Settings" section.

1. Go to ["Settings" > "Sharing and sync"](cache://settings/sharing) and tap a device under "Linked devices".
2. Under "Settings", choose:
   - "Match both ways": "Changes on either device go to both."
   - send mine to the other device, for example "Desk follows my settings. Its own changes stay on Desk."
   - take the other device's settings, for example "Changes on Desk come here. Changes you make here stay here."
   - "Off": "Each keeps its own."

One choice sets both devices: when you send yours, the other device is set to take them. A device linked before this version starts on "Match both ways". A device linked since starts on "Off" until you answer the question after linking.

"What's included" has six groups. Each has its own switch, and each opens a page where you tick single settings:
- "Appearance": the theme, module icons and dark PDF pages;
- "Home screen": the bar, Home and its order, and the shortcuts;
- "Weather and alerts": the sources that are on, what weather watches, your own sources and source lists added from a link;
- "Notifications": which alerts pop up, and quiet hours;
- "Map layers": which layers are on;
- "Ask": the model and web search.

"Never synced" lists what always stays on each device: its name, mobile data downloads, indexing speed, the space kept free, the log level, Obsidian and Logseq connections, and the permissions each device asks for itself.

"API keys" lists each key saved on this device, each with its own switch. They all start off for a newly linked device. A key you switch on goes to that device alone, encrypted for it, and is kept in its secure storage. Keys are never written to a synced folder. Keys go the way settings go: both ways with "Match both ways", from you only when you send yours.

A setting changes on the other device at once. Nothing restarts.

- Each setting goes on its own. If both devices change the same setting, the later change wins.
- When settings go one way, a change made on the other device stays there until you change that setting again.
- If the other device uses a model this one doesn't have, "Model" says, for example, "Uses Gemma 4 E4B · Q4_K_M, not downloaded here". Tap "Download" to get it. Cache never downloads it on its own.
- A watched place whose saved place hasn't come to this device yet is not listed under "What weather watches". It is listed, and its weather loads, by itself when it comes with the notebooks.
- Your Bookshelves are kept the same only with devices set to "Match both ways".

## Sharing and sync: ways to connect

Cache uses every way that's on to reach your other devices. On the same Wi-Fi or phone hotspot, your devices find each other with no
internet needed. To reach them from anywhere, add an entry point.

An entry point is a Reticulum server that someone runs, at an address and port. Cache comes with one, the Cache relay (prns.cached.info), and
also uses ones you add. You can turn any of them off. Every one that's on is used at the same time.

![Ways to connect](shot:settings-ways-to-connect)

1. Go to "Settings" > "Sharing and sync" > "Ways to connect".
2. Under "Over the internet", tap "Add an entry point".
3. Enter its "Address" and "Port".
4. If it is a private network, switch on "Private network" and enter the "Network name" and "Passphrase". Ask whoever runs it.
5. Tap "Add and connect".

The entry point is added on all your linked devices.

If your device supports Bluetooth, "Ways to connect" has a "Bluetooth" switch. A phone can exchange small changes while Cache is open. On Linux the Cache service uses the computer's Bluetooth adapter, even with the browser closed. "Ready for nearby devices" means it is available. If you see "Bluetooth unavailable on this computer", read the reason below it. Check whether Bluetooth is powered on, the adapter and the BlueZ Bluetooth service are available, and the Cache service has permission to use them. Local network and internet routes can still work.

On Linux, the Cache installer turns off battery reading in the desktop Bluetooth service so phone connections stay up. The desktop stops showing battery levels for other Bluetooth devices too. To turn battery reading back on, follow these steps.

1. Delete `/etc/systemd/system/bluetooth.service.d/50-cache-no-battery.conf`.
2. Run `sudo systemctl daemon-reload`.
3. Run `sudo systemctl restart bluetooth`. Connected Bluetooth devices will reconnect.

Reinstalling Cache or running `install.sh --repair` writes the file again.

On systems with SELinux, such as Fedora, Cache runs in the `unconfined_t` security domain so the Bluetooth service accepts its connections, and removing the `SELinuxContext=` line from `/etc/systemd/system/cache.service` undoes this setting and breaks Bluetooth phone links.

Each row shows its address, "Private" if it has a passphrase, the port, and how it is doing:
- "Connected";
- "Connected, nothing heard yet": connected, but nothing has come through it yet. A quiet private network can stay like this;
- "Not answering": Cache keeps trying;
- "Off".

To stop using one for a while, switch it off on its row. Off keeps its settings. To change one, tap its row, change it and tap "Save".
To delete it, tap its row, then "Remove from all my devices". It is removed on all your linked devices.

### Files through an entry point

Each entry point lets files up to 50 MB each through. Bigger files wait for Wi-Fi. To change the limit, tap the entry point, then
"Files through this entry point", and pick a size.

### What an entry point's operator can see

The person who runs it can see when your devices are online and which ones use it. Other people on it can see when your devices are
online. No one can read what you send.

## Files that wait for a faster connection

On a slow connection, Cache sends notes, places and other small items, and holds bigger files back. A held-back file is not lost: it
waits and goes by itself the next time the devices are on the same Wi-Fi, or both use an entry point that allows files this big.

To see what is waiting, open the device's page. "Waiting for Wi-Fi or a hotspot" lists it, for example "Region map" or "2 photos", with
its size.

- If a transfer slows down part way, Cache stops it and keeps what has arrived. It goes on from there later.

## Search indexes on linked devices

When you build a search index on one device, your other devices can use it. Nothing to set and nothing to tick.

An index covers a ZIM's pages, PDFs, EPUBs and captions, a library of your own, the captions of your saved videos, and the places and routing data of a region. It reaches any linked device that has the same ZIM, library or region. The device does not need "Library" or "Maps" switched on. It only needs sharing set up.

1. Set up sharing and link the devices. See Sharing and sync: set up and link devices.
2. Have the same ZIM, library or region on both. Each can have downloaded it by itself.
3. Wait. When one device finishes its index, the other fetches it and uses it.

A device fetches only the indexes of what it has. It never gets one for a ZIM it doesn't hold. If the other device finishes first, a PDF status can say "Another device finished this. Using its index."

A device that has not got the index builds its own. The status lines and the line at the foot of "Settings" show that work.

- Sharing follows "Mobile data downloads". Indexes wait for Wi-Fi when it is off.
- To stop sharing indexes, unlink the device. See Stop sharing in chapter 7.

## Appearance

Appearance changes how Cache looks. Changes apply straight away.

![The Appearance page](shot:settings-appearance)

1. Go to ["Settings" > "Appearance"](cache://settings/appearance).
2. Under "Theme", choose:
   - "Dark": the default;
   - "Light": bright, for indoors;
   - "Parchment": warm paper, easy in daylight;
   - "Tactical": red on black, protects night vision.
3. Under "Module icons", choose "Small" (three across) or "Large" (bigger).
4. Under "PDF pages", turn "Dark pages" on or off.

"Dark pages" is for the PDF reader. Off: "Off: pages look as printed, dimmed in a dark theme". On: "On: in a dark theme, pages are light on dark. Pictures look wrong". It only matters in a dark theme.
