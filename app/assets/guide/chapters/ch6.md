# 6. When something doesn't work

## When part of Cache is not available

These messages mean one part of Cache couldn't start. The rest keeps working.

- "Search is not available on this device" or "Not available" in "Settings": Library, libraries and place search won't work. Close Cache fully and open it again.
- "Search is not ready yet": Cache is still starting. Wait and try again.
- "Layers are not available on this device": close Cache and open it again.
- "Videos are not available on this device": close Cache and open it again.
- "Road routing downloads are not available: [reason]": close Cache and open it again. Check your connection.
- "Sharing could not start: [reason]": tap "Try again" in ["Settings" > "Sharing and sync"](cache://settings/sharing). If it keeps failing, restart Cache.
- "Sharing is not set up": tap "Set up sharing" in "Settings" > "Sharing and sync".

If one keeps coming back, note the exact words for whoever supports your copy.

## Home weather card messages

- "Not set up yet": no weather source is on. Tap "Turn on weather".
- "Weather is off": every source is off. Tap "Turn on".
- "Waiting for your position": the device doesn't know where it is. Wait, or go outdoors.
- "forecast expired, needs a connection": connect, open "Weather" and tap "Update now".
- "no forecast yet": open "Weather" and tap "Update now".
- "No alerts known, data expired": alert data is too old to trust. Connect and update.
- "No alerts nearby": none for your places when last checked.

## Home search and shortcut messages

- "Nothing found" or "Nothing found on this device." means the search has no match. Edit your words to search again. To ask a question, tap the separate "Ask Cache:" row.
- For your first question, tap "Ask on this device", or "Ask on this server" in the browser. Check the model name and size before downloading. If you close Cache during the download, your words come back in Home search for you to edit or ask again.
- `Still making [library]'s PDFs searchable (340 of 5,768)`: at the foot of the results. That library's PDFs are not all searchable yet. Tap it for the status, or tap "Hide".
- "That chat is gone": the chat was deleted. Tap and hold the shortcut, then "Remove from Home".
- "Wikipedia is not on this device.": tap "Get Wikipedia" on the place card.
- "That article is not in your Wikipedia. Update Wikipedia in Library.": tap "Open Library".
- "That page is not on this device any more": the ZIM was removed. Remove the shortcut, or download it again.
- "Finish or end the route first": you're being guided. Tap "End" in "Maps".

## Ask messages

- "Choose a model at the top to start.": tap "Choose a model" or "Get a model", then load one.
- "No model" in the title: tap the title, then "Manage models".
- "Starting…": Cache is starting. Your question waits.
- "Cache's search couldn't start, so this wasn't answered.": tap "Try again". If it repeats, restart Cache.
- "No answer was produced." or "The model stopped without an answer": ask again in other words, or tap "New chat". Try another model if it repeats.
- "Not from your sources": the answer isn't from your device or a search. Check it.
- "Searched your sources, but cites none of them": Cache searched, but the answer doesn't name a source. Check it.
- "Navigation unavailable: this route snapshot is no longer available.": open the destination in Maps and tap "Directions".
- "Report saved on this device. Find it in the Ask settings." Open "Reported answers" in the Ask settings to read your report.
- "Ask needs a model on this device.": you have no model. Tap "Choose a model". See Use Cache with no model in chapter 2.
- "A model is downloading. Ask turns on when it is ready.": wait, or tap "See download".
- "Ask is off. Choose a model to carry on.": you opened a saved chat and have no model. It is read-only. Tap "Choose a model".
- "Ask is off. You can add a model any time.": you tapped "Not now" on "Set up Cache". Tap "Undo" to take it back.
- "Ask is on.": the first model arrived. Tap "Open".
- "Ask will turn off. Saved chats stay readable.": in the pop-up to delete your last chat model.
- `[model] did not load. It is too big for this device.`: tap "Choose a smaller model".
- `[model] did not load. The file may be damaged.`: tap "Delete and download again".
- `[model] did not load.`: tap "Choose a model".
- "No model is loaded.": tap the button, which reads `Load [model]`, or "Choose a model".

## Location messages in Ask

Cache uses your location in "Ask" when the device allows it. The "Use my location" switch is in the + menu and in ["Ask" > "Ask settings"](cache://settings/assistant). It's the same switch.

- "Blocked in the device's settings": tap "Open the device's settings" in the + menu, or "Device settings" in "Settings". Allow location.
- "The device's location is switched off": the same buttons. Turn location on.
- Answers ignore where you are: check that the switch is on, and "Show my position" in "Maps" > "Layers" is on.

If Cache can't get a position yet, chat still works. Go outdoors or near a window and try again.

## Models messages

On the Models screen (tap the model name in "Ask", then "Manage models"):
- "Not supported: Cache needs a model that can use tools": pick another. Your current model stays loaded.
- "Too large for device RAM": choose a smaller one. "May be tight on RAM" may be slow or fail to load.
- "Can't read the models folder": restart Cache. Check free space.
- "Could not copy the file: [reason]": check free space and try again.

## Hugging Face messages

- "Could not search Hugging Face. Check the connection and try again."
- "Could not list the files. Check the connection and try again."
- "No GGUF models match.": try the model's family name.
- "This repository has no single-file GGUF models.": choose another.
- `This model needs a Hugging Face account to download. Get it in a browser, then use "Choose a file".`: do that.
- "The download stopped: [reason]": check the connection and download again. It continues.

## Search model messages

The search model (605 MB) lets Cache search by meaning.

- "Waiting for [name] to finish": the search model starts when that download is done.
- "Also downloads: Search model, 605 MB": it comes with the model you're downloading.
- The search model's row on the Models screen says Stopped, with the reason: tap "Resume". If it says "Waiting for Wi-Fi", connect to Wi-Fi or tap "Download now".
- "Meaning search needs the model [name].": shown under search results in the reader when a library wants a different model. It has no button. Cache can't download that model and searches by keywords.
- "Matching words only: the meaning search is not available": places search by words only.

## Search indexing messages

Cache makes PDFs, EPUBs and captions searchable in the background, only while Cache is open. See Search inside PDFs, EPUBs and captions in chapter 2.

On a library's menu (press and hold it in "Library"):
- "PDFs: searching ready": done. Nothing to do.
- `PDFs: searching ready` with a small line `12 could not be read`: a few files could not be read. The rest work.
- "Waiting to make PDFs searchable": another library goes first. It starts by itself.
- "Making PDFs searchable…": starting.
- `Making PDFs searchable · 340 of 5,768`: working. Tap "Pause" to stop it yourself.
- "Making PDFs searchable · finishing": nearly done.
- "Pausing…": stopping because you asked.
- `Paused by you · Resume · 340 of 5,768`: you paused it. Tap "Resume".
- `Paused · Cache is in the background · 340 of 5,768`: Cache was closed while it worked. It goes on when you open Cache.
- `Waits for charging (long job) · 340 of 5,768`: a long job waits for charge or more than half a battery.
- `Paused · battery low (12%) · plug in to continue`: under 20% and not plugged in. It goes on when you charge.
- `Slowed down · device is warm · 340 of 5,768`: it eases off until the device cools.
- `Slowed down · keeping the device cool · 340 of 5,768`: it eases off before the device gets warm.
- "Paused · while Ask answers": it goes on when the answer is written.
- "Stuck · skipped for now · Retry": it made no progress for 5 minutes and Cache went on with the rest. Tap the bar at the top of the Library, then tap the item to try again. A PDF that takes over 2 minutes to open or to read one page is skipped as one that could not be read.
- `Needs 1.2 GB free · Free space` or "Needs more free space · Free space": tap "Free space".
- "Stopped: the library could not be read": tap "Resume". If it repeats, delete the library and add it again.
- `Making EPUBs searchable · 40 of 85`, "Waiting to make EPUBs searchable" or "EPUBs: searching ready": the same, for EPUB books. Captions say the same with "captions".

On a library's row, after its size: what runs on it now with its progress, else why it waits, else "Waiting to make PDFs searchable". Only one library at a time says it is making something searchable. "PDFs stopped" means it could not be read.

At the top of "Library" and the foot of "Settings": a bar with `Getting search ready · 3 of 12 done`, and why it waits when it does. Tap it for the queue. It goes away by itself, after `Search ready · 12 of 12`.

"Another device finished this. Using its index.": a linked device built the index first, and this device took it. See Search indexes on linked devices in chapter 3.

## PDF reader messages

- "Opening..." or "Getting the PDF ready...": wait. "Still opening. This file is 312 MB." has "Cancel".
- "This PDF is locked. Enter its password.": type it in "Password" and tap "Open". "That password is not right.": try again.
- "Not enough space to open this PDF on this device. It needs 340 MB.": tap "Open Storage" and free space.
- "This PDF can't be opened. The file may be damaged.": tap "Try again". For a file from Storage, "Show in Storage".
- "This file is no longer on this device.": tap "Open Storage", or "Open Library" for a PDF in a library.
- "Zoom limited on this device.": the page can't be drawn larger.
- "Pages 1 to 340": the page number is out of range.
- "No matches": the words are not in the PDF. "No searchable text in this PDF." means it is scanned pictures.
- "Scanned pages skipped": some pages are pictures, so search skipped them.
- "Cited passage": the highlight is the passage that was cited.
- "Page 47. The exact passage was not found on this page.": tap "Find on other pages".
- "This PDF has 340 pages. Cited page 400 is not here.": the citation names a page the PDF doesn't have.
- "Page 12. Scanned page, nothing to highlight.": the page is a picture.
- "This PDF is scanned pictures. Search can't read it.": find can't search it. You can still read it.
- "Open this link in your browser? It needs a connection.": tap "Open" or "Cancel".

## Download pop-up messages

In Discover, a single item can show its source and size beside "Download". Tap once to start it on an allowed connection. When the size is uncertain or your data or storage setting needs a choice, Cache opens the download details. An activity with several items shows what it will add before you start.

- "Not enough space": the download won't fit. The pop-up says "[Name] needs [X]. You have [Y] to use; Cache keeps [Z] free for the device." Tap "Free up space" to open "Storage", or "Cancel".
- "You're on mobile data, and mobile data downloads are off. It can wait for Wi-Fi.": tap "Wait for Wi-Fi", or "Download now" to go ahead once.
- "Device storage": the free space before and after. The bar shows the same.
- "Download anyway": goes ahead on mobile data when a carry-on was blocked.
- "[name] will carry on on Wi-Fi" or "[names] will download on Wi-Fi": it was queued for Wi-Fi.

Delete pop-ups say "Frees" and a size, and "You can download it again later." Tap "Delete" or "Cancel".

## Library messages

- "Nothing in your library yet. Add Wikipedia, medical guides, survival manuals or your own library, and read them with no signal.": tap "Add to Library".
- "Update ready" means a new edition is available. A ZIM you chose from the catalogue updates when the connection and storage settings allow. Keep reading the installed edition while its replacement downloads and indexes.
- "That source is not on this device any more.": download it again.
- "Indexing", "Waiting to index" or "Building index": see An index still building.
- `Making PDFs searchable · 340 of 5,768`, "Waiting to make PDFs searchable" or "PDFs: searching ready": see Search indexing messages.
- "Nothing found. Try another word, language or category.": change the search or chips.

## Kiwix catalog messages

When the catalog in ["Library" > "Add to Library"](cache://library/add) can't load:
- "Cannot reach the Kiwix library. Check the connection.": connect and tap "Try again".
- "Cannot make a secure connection to the Kiwix library.": the network may block it, or the device's date is wrong. Try another network.
- "The Kiwix library took too long to answer.": try later.
- "The library answered [code].", "The library redirected too many times.", "The library sent a redirect with no address.", "The library answered with something that is not a catalog." or "The library could not be read: [reason]": try later or on another network.

## ZIM download messages

Seen while a Library item downloads. After most, tap "Try again". It continues where it stopped.

- "Not enough free space: [size] needed, [size] free." or "The device is out of space. Free some and try again.": free space in ["Settings" > "Storage"](cache://settings/storage), or pick a smaller version ("Mini" or "No pictures").
- "The download stopped early ([a] of [b]). Try again to continue."
- "The file did not match its published checksum, so it was thrown away. Try again.": it was damaged on the way.
- "The connection failed: [reason]": check the connection.
- "Could not make a secure connection to the download server.": try another network.
- "The download server took too long to answer.": try later.
- "That file is no longer on the download server.": search the catalog again.
- "The download server answered [code].", "The download server did not say how big the file is.", "The download server redirected too many times.", "The download server sent a redirect with no address." or "The download server continued from the wrong place. Try again.": try later.
- "Could not write the file: [reason]": check free space.
- "Could not finish the download: [reason]": tap "Try again".

## Download status messages

Models, regions, Library items and videos show their progress the same way.

- "Starting…": you tapped it and it has not begun yet.
- "1.7 of 4.6 GB · 6.2 MB/s · about 8 min left": the size so far, the speed and the time left. The speed and time appear after about 2 seconds; if nothing arrives for a while, the line says "Waiting for the server". The time reads "less than a minute", "about 8 min" or "about 2 hr". If the size is not known, the line reads "1.7 GB so far".
- "Pausing…": it is stopping because you asked.
- "Paused", then how much is downloaded and the full size: tap "Resume" to carry on.
- "Stopped: [reason] · [done] of [total]": the reason is "no connection", "this device is full", "server did not answer" or "download was cut off". A model that needs an account says "this model needs a Hugging Face account". On a region the line ends with its places instead of the size. Fix the cause, then tap "Resume".
- "Waiting for [name] to finish": it starts when that download is done.
- "Waiting for Wi-Fi": it starts on Wi-Fi. Tap "Download now" to use mobile data.
- "Checking the file…" and "Unpacking…": it has arrived. Cache is checking it and putting it in place.
- "On this device · 4.6 GB": it is here and its size.

A region shows its name and how much is done, for example Idaho and 41%, above its parts. A part that is done reads "Ready · 107 MB".

Controls on a row: "Pause" while it downloads, "Resume" when it is paused or stopped, and "Remove" on a row that is paused, stopped or waiting. Press and hold a row for "Pause", "Resume" or "Remove download".

"Remove" asks "Remove the 1.7 GB already downloaded?" Tap "Keep" to leave it, or "Remove" to delete it. "Removed." appears with "Undo".

## Reader messages

- "This ZIM could not be opened.": it may be damaged. Delete it and add it again.
- "This ZIM is still being indexed. Text search works when that is done.": read now, search later.
- "That link is on the web. It is not available offline.": the link leaves the ZIM.

The assistant may say sources are still being indexed, or none are added. Wait, or tap "Add to Library".

## Your own library messages

On the "Your own library" screen (["Library" > "Add to Library" > "Your own library"](cache://library/add)):
- "Use a link that starts with https://": paste a full https link.
- "This file isn't a Cache library.": pick a .cache-library file or snapshot.
- "This is an empty library template. Fill it with your own entries first (see the README inside).": fill the template first.
- "Could not read or write the file." or "The file could not be found.": pick it again. Check it's complete.
- "Its settings file could not be read." or "That settings file could not be read: [reason]": cache-library.json is damaged. Get a fresh copy.
- "Not enough free space on this device for the library.": free space.
- "The search index could not be built": delete the library and add it again.
- "Could not write the library: [reason]" or "Could not remove the library: [reason]": check free space. Restart Cache.
- "The new copy could not be opened, so the library was kept as it was.": the old copy still works.

States are "Getting ready", "Waiting to index", "Building index" and "Not available". Steps while adding are "Checking…" and "Putting it in place…", with percentages. Adding the same link again continues a cut-off download.

## Map and layer messages

In "Maps":
- "No base map yet. Connect once to get the catalog.": connect once.
- "[layer] needs a connection here" or "[layer] needs a connection or a download here": connect, or download the region.
- "Maps need network access": tap "Allow". If it still fails, tap "Open settings".

In the layer definition editor (["Maps" > "Maps settings" > "Advanced"](cache://settings/maps)):
- "A layer needs an id of lower-case letters, digits, - and _", "A layer needs a title" or "A layer definition is a JSON object": fix it and tap "Save".

## Map search messages

Under "Search places and pins":
- `Nothing found for "[words]"`: try other words, a nearby town or coordinates.
- "No places on this device.": tap "Get a region".
- "No places downloaded here.": tap "Get this area".
- "Getting places for this area…": wait. Results appear by themselves.
- "No longer available": the selected item is no longer in the search source.

## Directions messages

In the directions panel:
- "Your position is not known yet. Turn on location to get directions from where you are.": tap "Find me" and allow location. Go outdoors for a GPS fix.
- "No way found between these places": try another way of travel, or a point on a road.
- "These places are too far apart for one trip": plan it in parts.
- "One of these places is outside the downloaded maps": download the region, or connect.
- "Off-road needs off-road data for this area": download the region, or choose "Walk" or "Drive".
- "The off-road part of this trip is too long to work out": move the end nearer a road.
- "Working out the route took too long. Try again"
- "Could not get directions" or "Directions are not available in this build yet": try "Drive" or "Walk", or try later.
- "Emergency routing ignores land-access rules. The route may cross private or closed land.": shown with "Emergency". Use only in an emergency.
- "Cache has no land rules for this area. Check local access before you go.": the off-road data for this area has no land rules, so "Standard" and "Emergency" route the same. Find out who allows access before you go.

## Guidance messages

- "Getting your position": waiting for the first GPS fix. Go where the device sees the sky.
- "Rerouting": you left the route. A new one is being worked out.
- "Arriving", then "You have arrived".

## Region list messages

On the "Regions" sheet (["Maps" > "Layers" > "Download a region"](cache://maps/regions)):
- "Couldn't read the list of regions. It needs a connection the first time.": connect and try again.
- "The list of regions needs a connection the first time. After that it works offline.": connect and tap "Try again".
- "This country's regions need a connection the first time." or "Search needs a connection the first time.": connect once.
- "This region could not be read. Connect and try again."
- `No region called "[name]".`: try another spelling, or browse "Countries".
- "No region here in the catalog. Search for one in Regions.": search by name.
- "Nothing downloaded yet": pick a region under "Downloads".
- "Size unknown" means Cache has no byte count yet. Check the estimate in the download details when one is available.
- "Waiting for Wi-Fi": it will download on Wi-Fi.
- "On this device": already here.

## Region action messages

When a region action fails, Cache says what happened and what to do. [action] is what you tried, for example "carry on with Idaho".
- "Couldn't [action]: no connection. Connect, then try again."
- "Couldn't [action]: there is not enough free space. Free some space in Settings > Storage, then try again.": free space in ["Settings" > "Storage"](cache://settings/storage).
- "Couldn't [action] just now: another download is starting. Try again in a moment."
- "Couldn't [action]: part of it is no longer on this device. Remove it and download it again."
- "Couldn't [action]. Try again; if it happens again, remove it and download it again."

The message has a "Try again" button where it can.

## Region download messages

In Discover, "Added" means the region is ready. For a stopped transfer, tap "Carry on". If it failed, tap "Try again". If an activity could not start its region, open its progress and tap "Try again" on that item. The other items keep their progress.

On the "Local" tab, a region shows its parts. A part that is ready already works.
- "Resume": the download stopped, or a part couldn't finish. Tap it.
- `Map stopped at 80%`: the map download stopped. Tap "Resume".
- "Couldn't finish": open the region and tap "Resume".
- "Not on this device" with "Add": off-road isn't here. Tap "Add".
- "Download anyway": goes ahead on mobile data.

## Region data messages

Texts you may see on a part:
- "Couldn't be downloaded. Try again later."
- "The download server couldn't send it just now. Try again later."
- "Off-road data couldn't be downloaded. Try again later."
- "Places not available yet" means places have not been published for this area. Cache checks installed regions again when the data policy allows.
- "Not available yet for this area": the same, on the region's page. Tap the row for the reason.

## Weather status messages

The top line of ["Weather" > "Weather settings"](cache://settings/weather) says how fresh data is, for example "Updated 1 hour ago". It warns when old, for example "Updated 3 days ago". The top card of "Weather" has one line with the age and "Update now".

- "Nothing is switched on yet." on "Weather", or "Nothing switched on yet" in settings: turn on a source.
- "Not updated yet": tap the refresh button, or "Update now".
- "Updated [when]": fresh. "No connection since [day]" means you've been offline.
- "Updates when you tap Update now, and when you ask the assistant": background updates couldn't be scheduled. Tap "Update now".

## Weather screen messages

- "Waiting for your position." with "The forecast and alerts for where you are show here once the device knows where it is.": nothing is wrong. Wait.
- "No forecast yet": the forecast hasn't been downloaded yet. Tap "Update now".
- "Forecast expired, needs a connection": connect and tap "Update now".
- "No forecast is switched on": no forecast source is on. Tap the line to open the settings.
- "Not downloaded yet. Update now to get it.": tap "Update now".
- "Expired · [age] · needs a connection for more": connect and update.
- "Every day of this forecast has passed." or "No forecast.": update when online.
- "Not checked yet": alerts and fires haven't been checked for this place yet. Tap "Update now".
- "Last checked [when].": alert and fire data is too old to trust. Connect and update. Offline, it adds "Needs a connection for anything newer."
- "That alert has ended or is no longer in the data.": the alert is over.
- "No active emergency alerts": none are listed for the place right now. Nothing is wrong.

One line under the top card says what needs attention. Tap it to open the settings.

- "[source] has not updated since [when]": that source didn't update. Its page in the settings shows why.
- "Alerts and fires are not switched on": no alert or fire source is on. Turn one on in the settings.

## Update messages

After "Update now" or the refresh button, a short message says how it went.

- "Updated" or "Already up to date": all good.
- "Already updating": wait.
- "Switch on a source to update it.": turn on a source.
- "Waiting for your position.": try again soon.
- "No place is being watched.": turn on "Your location" or a place under "What weather watches" in ["Weather" > "Weather settings"](cache://settings/weather).
- "No connection. Update when you are online."
- "Updated, but [problem]": one source didn't update.

Weather and alerts update on any connection, even with "Mobile data downloads" off.

## Source failure messages

When a source fails the message reads "[provider] for [place] failed: [why]".

- "reached its limit for now": wait and try later.
- "sent something Cache could not read": the provider had a problem. Try later.
- "the service answered HTTP [code]": if it's 401 or 403, replace the key.
- "couldn't be reached": check your connection.
- "couldn't update": try later.

A source's page (tap its row) shows its "Last problem".

## Turn on weather messages

When you tap "Turn on weather":
- "Use your location?": tap "Continue", or "Not now" to choose a place.
- "Location is off. Choose a place instead." or "Cache could not use your location. Choose a place instead.": pick a place in the sheet.

In the "Choose a place" sheet:
- "No places match.": try another spelling or a nearby town.
- "Could not search for places.": check places or the connection, then try again.
- "Could not save the place.": try again.

## Data source messages

On a source's page (tap its row in ["Weather" > "Weather settings"](cache://settings/weather)):
- "Data" "Out of date": update when online.
- "Last update" "Nothing downloaded yet": tap "Update now" on "Weather".
- "This source is no longer offered.": the source list dropped it.

In the source list:
- "Loading…": wait.
- "No sources downloaded yet. Connect to the internet and they load by themselves."
- "No source matches your search.": try other words.

## Data engine messages

Shown as a source's "Last problem" or in the status:
- "[source] has reached its limit of [n] downloads per [day]": Cache stops asking so you aren't blocked. It resumes later.
- HTTP 401 or HTTP 403, key or login refused: replace the key.
- HTTP 429, rate limited: wait and try later.
- The response has no [part]: the provider changed its data. Wait for an updated source.

## Web search key messages

In the Kagi key sheet ("Settings" > "Advanced" > "API keys" > "Kagi API key" > "Add key" or "Replace"):
- "Paste your key first." (the field is empty) or "Kagi didn't accept this key. Check you copied all of it.": copy the whole key again.
- "Kagi says this account has no search credit left, or has reached its limit. Check your balance, then try again.": add credit.
- "Can't reach Kagi. Check your connection.": tap "Save without checking" to keep the key and check it later with "Test key".
- "Kagi had a problem (HTTP [code]). Try again in a moment."
- "Kagi answered with an error (HTTP [code])." or "Kagi answered with something Cache couldn't read. Try again later."
- "The key was accepted but couldn't be saved on this device.": try again. Restart Cache if it repeats.
- "Couldn't open the page. Go to [address]": open that address in your browser.
- "Web search is on": it worked.
- "Key removed": web search has no key, so it stays silent. The switch is unchanged.

## Data source key messages

In the key sheet in "Settings" > "Advanced" > "API keys". [Provider] is the company that gives the key.

- "Paste your key first.": the field is empty.
- "[Provider] didn't accept this key. Check you copied all of it.": copy it again.
- "[Provider] didn't accept this key, or answered with something Cache couldn't read. Check you copied all of it."
- "[Provider] says this key has no credit or has reached its limit.": tap "Save anyway" to keep it.
- "Can't reach [provider]. Check your connection.": tap "Save without checking".
- "[Provider] had a problem. Try again in a moment."
- "[Provider] answered with an error." or "[Provider] answered with something Cache couldn't read. Try again later."
- "This source needs no key.": nothing to add.
- "That key wasn't accepted." or "Couldn't check the key. Try again."
- "The key was accepted but couldn't be saved on this device.": try again.
- "[source] is on" or "Key replaced": it worked.
- "Key removed": the key is gone from this device. Its sources keep their switches.

## Your own source messages

In ["Weather" > "Weather settings" > "More sources" > "Add your own source"](cache://settings/weather):
- "Give the source a name." or "Enter the web address of the service."
- "Enter an address that starts with https://": paste the full address.
- "The address has { } in it that Cache doesn't fill in. Use the Latitude and Longitude buttons for the place."
- "Put your key in the web address where the service asks for it." or "This address needs your key. Type it under Key."
- "No connection. Connect to the internet and try again."
- "[site] answered with an error (HTTP [code]).": check the address, or try later.
- "[site] answered, but not with JSON. This version of Cache only reads JSON.": this kind of service can't be added yet.
- "[site] answered, but there are no values in it.", "[site] didn't answer in time.", "Couldn't reach [site]. Check the address and your connection.": check the address and tap "Try again".
- "Couldn't find [site]. Check the web address.": check the address and tap "Try again".
- "Tick at least one value to show."
- "Cache can't use this source: [reason]": the source was not saved.

When you import a source file:
- "This isn't a source file." or "This isn't a source file: it is neither a source nor a list of sources.": ask whoever gave it to you.
- "None of its sources can be added. [reason]"
- "This source list is in a newer format than this version of Cache can read. Update Cache to use it."
- "Left out ([n])": some sources couldn't be used, or you have them already. The reason is under each.
- "Couldn't load the list of sources.": the last good copy is kept.

## Notification messages

- `[alert] near [A] and [B]` or `[alert] near [A], [B] and [C]`: one pop-up for one alert, near all the places it covers. The same alert from the Weather Service and IPAWS pops up once.
- "No pop-ups at all?": you chose "None" under "Pop up for". Cache won't interrupt you, even for an evacuation. Tap "Keep pop-ups" or "Turn off". Alerts stay listed in "Weather".

If alerts don't pop up, check:
- "Pop up for" in ["Settings" > "Notifications"](cache://settings/notifications) is not "None";
- your device allows notifications for Cache;
- you're not in quiet hours. Serious alerts still ring.

Location isn't set in Notifications. Use "Use my location" in "Ask" > "Ask settings".

## Video messages

In "Videos":
- "Can't reach the video site. Check the connection and try again."
- "That address doesn't look like a PeerTube site.": check it, for example tube.example.org.
- "The video site asked us to slow down. Try again in a minute."
- "The video site needs you to sign in again.": tap the account button on the site, then "Sign in".
- "This account needs its two-factor code." or "Enter the two-factor code.": type the code from your authenticator in "Two-factor code".
- "The user name or password is wrong."
- "That video site is not in the list." or "Not found on the video site.": the site, video or channel was removed.
- "This video site is not on your list.": the site was removed, and nothing is saved from it.
- "Nothing on this device yet. Find a video on a site and choose Download.": open a site and find a video.
- "This site has no videos": the site has none to show.

## Video sign-in messages

In the sheet from the account button on a site:
- "Sign-in with [name] was canceled.": you closed the site's page. Tap the button again.
- "[site] couldn't sign you in with [name]. Try again."
- "That sign-in took too long or was already used. Try again.": start the sign-in again.
- "Sign in to [site] to play this video": a private video. Tap "Sign in".

## Video download and play messages

- "Not enough free space on this device.": free space.
- "Not enough room on this device.": in the "Download" sheet. Tap "Open Storage".
- "The file did not arrive intact. Try again."
- "Download stopped.": tap "Resume" (on the video or in "Videos").
- "Wait for Wi-Fi": you're on mobile data and "Mobile data downloads" is off.
- "This video has no file to download yet.": try later.
- "A live stream can't be played here." or "A live stream can't be saved.": live streams are not supported.
- "This video has no stream to play yet.": try later.
- "[site] doesn't allow downloading this video. You can still watch it online.": watch it online.
- "Spanish captions did not save.": tap "Try again". If it says "Check the connection and try again.", connect first.
- "This video can't be played.": tap "Try again". If you have a saved copy, tap "Saved copy".
- "This file can't be played.": tap "Delete it and download again".
- "This video isn't saved on this device and can't be reached right now.": connect, or save it first.

## Sharing and sync messages

In ["Settings" > "Sharing and sync"](cache://settings/sharing):
- "Paused: no network it may use": connect to Wi-Fi, or turn on "Mobile data downloads" in "Settings" > "Storage".
- "Local network only": only devices on the same Wi-Fi are reachable now.
- "Not reachable": the other device is off, asleep or offline. Open Cache on it.
- "Connected directly": working.
- "Works once, for 15 minutes": make a new code with "Show my link code" if it expired.

If a device's files are bigger than your space, Cache fetches what fits and pauses. Free space and it carries on.

## Link code messages

When linking fails, the sharing engine says why:
- "this is not a Cache link code" or "the link code is damaged": copy the whole code again.
- "This link code is from a newer Cache. Update Cache here, then try again.": the code starts with a number above 1 (CACHE2-, CACHE3-), made by a newer version of Cache. Update Cache on this device.
- "that is this device's own code": enter it on the other device.
- "the other device did not answer" or "could not reach the other device: [reason]": open Cache on both, make sure both are online, and try a new code.
- "the other device refused the link": make a fresh code on the other device.
- "could not start networking: [reason]": restart Cache.

## Storage messages

In ["Settings" > "Storage"](cache://settings/storage):
- "free space unknown": the device didn't say. Downloads still check first.
- "Wait for the downloads to finish, then clean up.": wait, then try again.
- "Nothing to clean up": nothing to remove.
- "Freed [size]": "Clean up" finished.

In ["Library" > "Cache Documentation" > "Credits and licenses"](cache://settings/credits):
- "Couldn't load the credits.": restart Cache.

## Notebook messages

In "Notebooks":
- "Notebooks could not open. Your entries are still on this device.": tap "Try again". If it repeats, restart Cache.
- "Could not make it: [reason]": check free space and try again.
- "No notebooks yet. Make one with New notebook.": tap the + button ("Add"), then "New notebook".
- "Reading file…": a file is being read. Wait.
- "Could not read that file. It needs to be a RepeaterBook KML or a CHIRP CSV.": pick another file.
- "No repeaters found in that file.": tap "Choose another file".
- "This list could not be read.": use "Update from a file".
- "Not saved. Your device may be out of space.": free space and tap "Try again". Your text is kept.
- "This notebook is gone": remove its shortcut from "Home".
- "You already have a notebook with this name.": choose another.
- "Could not attach the file: [reason]": try again.

For a connected Obsidian or Logseq folder (see Import notes by tag in chapter 5):
- "1 note not added: Cache cannot change it.": the folder is read-only. Make it writable, or tag nothing there.
- "Use a tag like #cachesync. No spaces.": fix the tag in the "Import tag" sheet.
- "Cache cannot reach Obsidian right now. Try again when it is connected.": in the "Stop syncing this note?" pop-up. Try later.
- "Stopped syncing. The note stays in both.": done.
- "Not syncing with Obsidian": the mark on an entry that stopped syncing. Delete `cachesync: off` from the note to start again.
- "On phones, Obsidian sends and receives changes only while the Obsidian app is open. Open it to sync.": open Obsidian on the phone.

## Offline: what still works

With no connection, these work:
- "Ask", with your model, Library, libraries and downloaded places (not web search);
- "Maps" for downloaded regions, place search, and road directions (GPS works offline);
- "Library" and the reader;
- "Notebooks";
- saved "Videos" (tap the picture on its page);
- "Weather", showing the last data with its age (old data is marked expired);
- your chats, saved places and settings.

These need a connection:
- weather, alerts and fire updates;
- downloads;
- map layers that "Streams when online" or "Needs a connection" outside downloaded areas;
- web search;
- the first look at the region list and Kiwix catalog;
- linking devices over the internet.

## Mobile data: why a download did not start

One switch controls this: "Mobile data downloads" in ["Settings" > "Storage"](cache://settings/storage).

- Off (at first): big downloads wait for Wi-Fi. This covers models, regions, Library items, libraries, videos and sharing.
- On: they also use mobile data.

If a download waits because of it, the pop-up offered "Wait for Wi-Fi" and the row shows "Waiting for Wi-Fi".

To fix it:
1. Connect to Wi-Fi, or
2. tap "Download now" to use mobile data this once, or
3. turn "Mobile data downloads" on.

Weather and alerts always update. If weather is old, see Weather status messages.

## Storage full

When the device is low on space, the download pop-up is titled "Not enough space". It says "[Name] needs [X]. You have [Y] to use; Cache keeps [Z] free for the device." Cache keeps 10% of storage free, at least 5 GB and at most 20 GB, and you can't change that.

![The Storage page](shot:settings-storage)

To free space:
1. Tap "Free up space" in the pop-up, or go to ["Settings" > "Storage"](cache://settings/storage).
2. Tap "Clean up" first. It never touches what you saved.
3. Open the row that uses the most: "Library", "Models", "Regions", "Notebooks" or "Videos and weather".
4. Remove items you don't need, and confirm.

Then continue the download.

## A download stopped

Most downloads continue where they stopped. Fix the cause first: the connection dropped, mobile data is off, the device is full, or Cache was closed.

![A region that stopped](shot:region-row)

- Models: tap "Resume" on its row on the Models screen.
- Regions: in Discover, tap "Carry on" for a stopped region or "Try again" for a failed one. If the region belonged to an activity, you can use "Try again" on its progress row.
- Library items: tap "Try again" in "Add to Library", or "Resume" on its row.
- Libraries from a link: add the same link again.
- Videos: tap "Resume".

## An index still building

After you add a ZIM or library, Cache builds a search index in the background. Large ones take a long time. Its PDFs, EPUBs and video captions are made searchable after the pages, a little at a time. It works only while Cache is open.

While it builds:
- the Library row says "Indexing" with a percentage, or "Waiting to index";
- a library's row says "Building the search index";
- a ZIM opens, but search inside it says "This ZIM is still being indexed. Text search works when that is done.";
- the assistant may say sources are still being indexed.

Leave Cache open and keep the device charged for big ones. Long jobs wait for charging when the battery is at half or less. See Search indexing messages for each line you may see.

If it is slow, go to ["Settings" > "Storage"](cache://settings/storage) > "Advanced" and choose "Normal". See Background indexing speed in chapter 3.

If you have linked devices with the same library, one may finish first. The others then use its index. See Search indexes on linked devices in chapter 3.

- If indexing fails ("Indexing failed" or "The search index could not be built"), delete the item and add it again.
- An updated ZIM keeps the old copy working until the new one is indexed.
