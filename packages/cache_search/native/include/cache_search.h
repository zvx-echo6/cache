/* cache_search.h — C ABI of Cache's search core. Draft, interface only.
 *
 * All structured data crosses the boundary as UTF-8 JSON strings.
 * Every char* returned by this library is owned by the caller and is freed with cs_free_string();
 * byte buffers from cs_zim_get() are freed with cs_free_bytes().
 * NULL (or a negative return) means an error; cs_last_error() then describes it.
 * A cs_handle and a cs_conv are used from one thread at a time. Jobs run on internal threads and are polled.
 * A source whose index is being built by a job is not searched by any handle until that job is done
 * (cs_status shows "indexed":false,"building":true for it).
 *
 * Error codes (the "code" field of cs_last_error and of job errors), stable across versions:
 *   "bad_json"       input JSON is malformed or missing a required field
 *   "not_found"      address, source or entry does not exist
 *   "index_missing"  a source has no index yet
 *   "index_stale"    a source's index was built by an older index format and must be rebuilt
 *   "busy"           the source's index is being built by a job
 *   "unsupported"    the file or feature is not supported (e.g. an unknown ZIM compression)
 *   "io"             a file could not be read or written
 *   "cancelled"      a job was cancelled
 *   "no_space"       not enough free disk space for an update_library or video_download job; the job error also has the
 *                    numbers "needed" and "available" (bytes)
 *   "damaged"        a library's files are incomplete; nothing was changed
 *   "not_configured" the cs_open config has no "user" section (saved places), "live" section (live data), "video"
 *                    section (videos), "layers" section (map layers) or "notebook" section (the Notebook)
 *   "fetch_failed"   a live-source download failed (network, HTTP status); the last good copy is kept
 *   "quota"          a live source reached its per-minute, per-day or per-month download cap
 *   "key_missing"    a live source needs an API key and the request gave none
 *   "bad_response"   a live-source response was not what its definition expects; the last good copy is kept
 *   "auth_failed"    a video instance refused the login or the access token (wrong password, expired or revoked token,
 *                    a video that needs a login)
 *   "otp_required"   the video account has two-factor login on: repeat the login with the "otp" code
 *   "limit_exceeded" a layer download is over the layer's limit (tiles or bytes per download)
 *   "offline"        a layer or action needs a connection and the engine is offline (or the layer is online only)
 *   "not_pdf"        (cs_ingest_*) the file is not a PDF
 *   "locked"         (cs_ingest_*) the PDF is password-protected
 *   "embed"          (cs_ingest_*) the embedder failed or is not configured
 *   "no_text"        (cs_ingest_*) no page of the PDF has any text (OCR off, or every OCR'd page empty)
 *   "internal"       anything else (a bug); message has detail
 */
#ifndef CACHE_SEARCH_H
#define CACHE_SEARCH_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct cs_handle cs_handle;
typedef struct cs_conv cs_conv;
typedef struct cs_job cs_job;

/* App-owned root only. Flags: bit 0 deletes (otherwise measures), bit 1 excludes
 * the retired packs child, which the caller measures/removes as one directory;
 * bit 2 selects only the known Prns socket families (no recursive traversal).
 * bit 3 identifies the root as the app export scratch parent.
 * Returns bytes or -1 on error (cs_last_error(NULL)); no core handle needed. */
int64_t cs_temp_cleanup(const char *root, int32_t delete_outputs);

/* {"version":"0.1.0","index_format":3} */
char *cs_version(void);

/* --- handle and sources --- */

/* config_json: {
 *   "sources": [
 *     {"kind":"zim",     "path":"/.../wikimed.zim",  "index_dir":"/.../wikimed.idx"},
 *     {"kind":"library", "path":"<shard dir>",       "index_dir":"<tantivy dir>",
 *      "settings":{"format":1,"library_id":"...","version":"..."?,"title":"...","fields":{"text":"content",...},
 *                  "leave_out":[...],"embedding":{"vector":"","model":"...","sha256":"...","dims":1024},
 *                  "keyword_index":"auto"}}
 *   ],
 *   "snippet_chars": 400,          optional, default 400
 *   "candidates_per_list": 50,     optional, default 50
 *   "user": {"db_path": ".../user.sqlite"},          optional: where saved places (cs_places_*), map layers and repeater
 *                                                     lists (cs_userlayer*) are stored
 *   "video": {"dir": ".../videos"},                 optional: PeerTube instances, offline downloads (cs_video_*, job
 *                                                   kind video_download); holds instances.json and downloads/
 *   "live": {"db_path": ".../live.sqlite",           optional: the live data engine (cs_live_*); sources_dir holds
 *            "sources_dir": ".../sources",           the source definition files (*.json, see DESIGN.md)
 *            "live_radius_km": 30},                  optional, default 30: live_data uses the nearest stored place's data
 *                                                    within this distance of the place asked about
 *   "places": {"packs": [".../idaho/places.sqlite"],  optional: registers the nearby and locate tools over these places
 *              "merged_dir": ".../regions/places"}, packs (docs/TOOLS.md). Packs are opened on demand: nearby is left out of
 *                                  cs_tool_schemas until a pack exists; locate with a GPS fix needs no pack. "merged_dir"
 *                                  (optional) is the folder of the downloaded regions' merged places database (its CURRENT
 *                                  file, docs/PLACES-TILES.md), searched before the packs; with a "regions" section and no
 *                                  "merged_dir" the regions engine's folder is used, and that engine fetches the places
 *                                  tiles around a map search (waiting up to 3 s), nearby and navigate's to_type (20 s)
 *                                  first when the network may be used. A tile merged while the handle is open is searched
 *                                  by the next call; cs_places_refresh makes the next call check everything again
 *   "routing": {"valhalla": {"tiles": ".../tiles.tar", "shim": ".../valhalla_shim.dll"},   optional: the navigate tool
 *               "offroad": {"pack": ".../offroad.sqlite", "elevation": ".../elevation.pmtiles"}},  (see DESIGN.md)
 *                                  "tiles" may also be a folder of tiles (<level>/<aaa>/<bbb>/<ccc>.gph), named by
 *                                  "region" (e.g. "Southern Idaho, Utah"), or left out with a "regions" section; a
 *                                  tiles.tar that exists is used as before
 *   "regions": {"dir": ".../regions",                optional: road tiles by region (cs_regions_*, docs/REGIONS.md). The
 *               "base_url": "https://..."},          navigate tool routes on its folder (when no tiles.tar is given) and has it
 *                                                    fetch the tiles near a trip's points first; it is the process's one engine
 *                                                    for that folder, the same one cs_regions_open gives
 *   "layers": {"dir": ".../layers",                  optional: the map layer engine (cs_layers_*, DESIGN-LAYERS.md);
 *              "defs_dirs": [".../layer-defs"],      read-only folders of definition files (the starter ones)
 *              "catalogue_urls": ["https://..."],    optional; JSON lists of definitions fetched by cs_layers_refresh and merged with
 *                                                    the starter ones. Default ["https://data.cached.info/catalogue.json"]; [] = none
 *              "cache_max_bytes": 268435456,         optional cap of the viewed-tile cache (default 256 MiB)
 *              "online": true}                       optional, default true; false = never use the network
 *   "notebook": {"db_path": ".../notebook/notebook.sqlite",  optional: the Notebook (cs_notebook); photos are files in
 *                "media_dir": ".../notebook"},               media_dir/photos/<id>.jpg (thumbnails in thumbs/<id>.jpg)
 *   "min_term_coverage": 0.5       optional, default 0.5: keyword hits matching fewer than this fraction of the
 *                                  query terms are
 *                                  dropped unless that leaves fewer than k+offset results
 *   "min_relevance": 0.5           optional, default 0.5: keyword hits scoring below this fraction of their source's
 *                                  best hit are dropped on the same terms
 *   "prewarm": true                optional, default true (false on Android): open libzim on the ZIMs with a built-in index
 *                                  on background threads as soon as the sources are set, so the first search does not pay
 *                                  for it; only as many as fit in zim_budget_mb, smallest first
 *   "zim_budget_mb": 1024          optional, default 384 on Android and 1024 elsewhere: memory budget in MiB for the open
 *                                  libzim archives together with their searchers and caches, which also serve cs_read and cs_zim_get (the old name of this key,
 *                                  "searcher_budget_mb", is still read when "zim_budget_mb" is absent). Each ZIM costs an
 *                                  estimate of about 10 MiB plus ~11 bytes per entry plus its searchers; when opening one
 *                                  would go over the budget the least recently used archives are closed first (they reopen
 *                                  on their next query); an archive over the whole budget is opened for the query and closed
 *                                  after it; 0 does that for every query. Changes speed only, never the results. See DESIGN.md
 *   "zim_cluster_cache_mb": 4      optional, default 4 (libzim's own default is 16): limit in MiB of compressed data of
 *                                  libzim's cluster cache, shared by all archives in the process (the last cs_open or
 *                                  cs_set_sources in the process sets it). What it holds is about 8 times larger once
 *                                  decompressed, and that is taken off the top of zim_budget_mb
 *   "zim_dirent_cache": 512        optional, default 512 (libzim's own default): dirents each open archive's dirent cache holds
 *   "indexes_dir": "<path>"        optional: the folder of the app's syncable indexes. Every index kind lives in
 *                                  <indexes_dir>/<kind>/<source id>/ (.build/ while building, snap/<build-id>/ once published):
 *                                    zim            a ZIM's own keyword index          (jobs index_zim, index_seal; source id the ZIM uuid)
 *                                    library        a library's device keyword index   (index_library, index_seal; library_id[@version])
 *                                    zim-pdf        the PDFs inside a ZIM              (cs_pdfindex_*, pdfindex_finish; ZIM uuid)
 *                                    captions       a saved video's caption files      (index_source; <host>/<video uuid>)
 *                                    zim-captions   a ZIM's standalone caption entries (index_source; ZIM uuid)
 *                                    zim-epub       a ZIM's EPUB entries               (index_source; ZIM uuid)
 *                                    region-index   routing tile index per build       (cache_regions; see cs_regions_open)
 *                                    places-index   places tile index per build        (cache_regions)
 *                                  These are also the "kind" of every manifest.json, of cs_status's "index" and, for the
 *                                  searchable ones, of cs_search's "kinds". A ZIM whose PDF index has a published
 *                                  snapshot at <indexes_dir>/zim-pdf/<its uuid>/snap/<build-id>/ is searched together with
 *                                  that snapshot (see "PDF indexes" below); without indexes_dir no PDF index is attached.
 *                                  Each cs_set_sources replaces it. A snapshot of a ZIM that is not loaded is never attached.
 *                                  The handle looks for snapshots on every call, so one published or synced later is used
 *                                  without another cs_set_sources (see "Caption and EPUB indexes" below).
 * }
 * A library is a Qdrant collection's shard opened read-only with Qdrant Edge; opening never modifies its files.
 * "settings" is the library settings file's JSON (see DESIGN.md; the app reads cache-library.json and passes it
 * here, the core never looks for the file); it is optional, and without it the core guesses from payload field
 * names and vector size.
 * cs_open returns at once. A ZIM is opened before it returns; each library is opened on a background thread
 * inside the core and is listed by cs_status with "opening":true until it is ready. Search skips a library
 * that is still opening, as it skips a source that is being built; cs_read for it fails with code "busy". A
 * library that fails to open is recorded on its source in cs_status like any other source error ("opening"
 * false, "id":null, "error" set), not as a failure of cs_open; a library whose segments_manifest.json lists
 * segments that are missing is reported with code "damaged" and is neither used nor changed. A malformed settings object is a failure of
 * cs_open ("bad_json"). Closing the handle while a library is still opening is safe.
 * Each source gets a stable id: the ZIM's UUID, or the library's library_id. A source with a missing, stale or
 * building index is reported by cs_status() and skipped by search; it is not an error for cs_open. */
cs_handle *cs_open(const char *config_json);

/* Replace the source list (a ZIM or library was added or removed). Same JSON as cs_open, and like cs_open it
 * returns at once: a newly added library opens on a background thread ("opening":true in cs_status until
 * ready); libraries already open (or opening) at the same path are kept. 0 on success. */
int32_t cs_set_sources(cs_handle *h, const char *config_json);

/* {"sources":[{"id","kind","path","title","language","indexed":bool,"building":bool,"stale":bool,
 *              "opening":bool,"updating":bool,"docs":N,"embedding_model":"..."|null,
 *              "library_id":"..."|null,"keyword_source":"own"|"device"|"none"|null,
 *              "whole_library_only":bool|null (libraries: true when its points lack the payload fields doc_id and
 *                                  doc_version, judged on a sample of its first 20 points, so it can only be replaced
 *                                  as a whole; null while opening; see docs/LIBRARY-FORMAT.md),
 *              "settings":{...}|null (libraries: the settings in use, with "guessed":bool),
 *              "error":null|{"code","message"}}]}
 * "opening" is true for a library whose background open (see cs_open) has not finished: until then it has no
 * docs, no embedding_model unless settings were given, "indexed" false, and "keyword_source" null; search
 * skips it. "opening" is false for everything else, and always for ZIMs. "keyword_source" is null for a library that
 * is still opening. A ZIM that carries its own Xapian index (builds with the "xapian" feature: Windows, Android) is
 * searched through it with no index_dir: it is "indexed":true, "building":false, "stale":false, "docs" its entry
 * count, and has "keyword_source":"own" (placed after "embedding_model"); other ZIMs have no "keyword_source" field. A library that finished opening is reported as before.
 * Every source entry also has "source_id" (the id sync filters by: the ZIM's lowercase UUID; a library's library_id, with
 * "@<version>" when its settings give a version; null for a source that failed to open) and "index":{"kind":"zim"|"library",
 * "location":"snapshot"|"legacy"|"none","snapshot":<build id in use, or null>,"format":N,"dir":<folder in use, or null>,
 * "needs_seal":true?}. "snapshot" means the keyword index is a published snapshot under "indexes_dir"; "legacy" an index in the
 * source's "index_dir" and no snapshot (it keeps being used); "none" neither. "needs_seal" is present (true) only when
 * "indexes_dir" is set and only a legacy index exists: the app starts an "index_seal" job for it. While a snapshot is being
 * verified on a background thread the source keeps its legacy index (or has none).
 * A ZIM with a published PDF index snapshot has "pdfindex":{"state":"opening"|"ready"|"none","kind":"zim-pdf","snapshot":
 * "<build-id>","format":N,"pdfs":N,"pieces":N,"created":"..."} (the state-only forms for "opening" and "none"); other
 * sources have no "pdfindex" key.
 * With an indexes_dir, a ZIM that holds standalone caption files (text/vtt, .srt) has "captionsindex" and one that holds EPUBs has
 * "epubindex", each {"state":"opening"|"ready"|"none","kind":"zim-captions"|"zim-epub","snapshot","format","files"|"epubs":N,
 * "pieces":N,"created", "source_id":"<zim uuid>","entries":N (how many such entries the ZIM has),"needs_build":bool (entries
 * and no published snapshot)} (the state-only forms for "opening" and "none"). The core looks at the ZIM's entries once, on a
 * low-priority background thread, the first time cs_status is asked, and only for a ZIM that its header makes
 * worth it: the MIME list has text/vtt, a SubRip type or application/epub+zip, or it has application/octet-stream or text/plain
 * and at most 500,000 entries (ready.gov's SRTs are octet-stream; Wikipedia and iFixit are never walked). Any other ZIM is not
 * walked and has no keys; in a walk a .srt/.vtt path counts whatever its type. The index_source job uses the same rule; until it is done these keys are absent (a ZIM that has an index but not
 * been looked at yet shows the index without "entries" and "needs_build"). Without an indexes_dir there are none of these keys.
 * "error" codes of a library source include "damaged" (see above) as well as "not_found" and "io".
 * "updating" is true for a library an update_library job owns (see cs_job_start): its shard is closed, search skips
 * it, cs_read for it fails with code "busy", and when the job has ended the core opens it again on a background
 * thread ("opening":true until ready). "updating" is false for everything else.
 * A ZIM that could not be opened (file missing, SD card removed, unsupported) is listed with "id":null,
 * "indexed":false and its "error"; the other sources work normally.
 * With an indexes_dir the object also has "rejected_snapshots":[{"kind","source_id","build_id","reason","at","path"}]: the
 * snapshots this device removed or refused, read from its own file <indexes_dir>/.local/rejected.json. "path" is the folder
 * relative to indexes_dir ("<kind>/<source id>/snap/<build id>"). The app adds these paths to the receiver's exclude list of
 * the indexes share, so sync does not fetch a snapshot back from a peer that still has it (deletions do not sync).
 * <indexes_dir>/.local/ is device-local and must never be synced (add it to the share's exclusions). The core writes to it
 * when, with a usable snapshot of a source in use, it removes (on this device only): a usable duplicate or older snapshot
 * (reason "superseded: ..."), a snapshot it cannot use (reason "incompatible: ..." for another format, Tantivy version,
 * tokenizer or chunker; "failed verify: ..."; "is the <kind> snapshot of <id>"), or one that never completed: a snapshot that
 * is still arriving (no manifest yet, a listed file missing or short) stays until it is complete, or until nothing in it has
 * changed for 24 hours (reason "incomplete, unchanged for N s"). The list keeps the latest 2000 entries. */
char *cs_status(cs_handle *h);

/* Last error on this handle: {"code","message"}, or NULL if none.
 * cs_last_error(NULL) returns the calling thread's last handle-less error (a failed cs_open or cs_job_start,
 * or a call made with a NULL handle), or NULL if there is none. */
char *cs_last_error(cs_handle *h);

void cs_close(cs_handle *h);

/* --- search and read --- */

/* options_json: {
 *   "k": 5, "offset": 0,                      paging for Browse "See all"
 *   "sources": ["<id>", ...] | null,          null = all sources
 *   "query_vector": {"model":"<embedding model id>","vector":[...],"keyword_cosines"?:{"<address>":<cosine>}} | null
 *   "keyword_only": false,                    the first step of the check below
 *   "kinds": ["zim","library","zim-pdf","captions","zim-captions","zim-epub"] | null   null = all kinds; else only these
 * }
 * The vector is used only for libraries whose settings embedding.model matches this model id; other sources
 * are keyword-only.
 * A list fused from keyword and meaning search keeps its 3rd and 5th of every 5 positions for hits of keyword-only sources,
 * but only for a hit that is close to the query in meaning. A host that embeds itself does it in two calls: (1) the same
 * search with "keyword_only":true returns "reserve_candidates":[{"address","text"}]; (2) it embeds each "text" with the
 * query's model and searches with "keyword_cosines" (each candidate's cosine to the query). Without "keyword_cosines" no
 * position is reserved. A handle with a query embedder does both steps itself.
 * Caption and EPUB passages (see "Caption and EPUB indexes") take part like any other: the address is "cap:<host>/<video uuid>/
 * <piece>" (a saved video), "zimcap:<zim uuid>/<piece>" or "zimepub:<zim uuid>/<piece>"; the title the model sees is
 * "<video name>, at mm:ss" (h:mm:ss from an hour) for captions and "<book title>, <chapter heading>" for EPUBs (the chapter's file
 * name without the heading); source_kind is "video" for a saved video's captions, else "zim"; source_id is "<host>/<uuid>" or the
 * ZIM's id and a "sources" filter on the ZIM includes its indexes. cs_tool's "ids" entries for them carry:
 *   caption:  "link":"https://<host>/w/<video uuid>" (a ZIM caption: "zim:<uuid>/<video entry path>", else the caption entry's path),
 *             "time":<start, seconds>,"time_end":<seconds>,"quote":"<the passage>","lang":"<code>"
 *   EPUB:     "link":"zim:<uuid>/<epub path>!/<chapter path>#cache-b<block>","quote":"<the piece, at most 300 words>"
 * (whole seconds are integers). cs_read of a caption address returns the passages from 60 s before to 60 s after, one
 * "[mm:ss] text" line each; of an EPUB address the chapter's text from a few blocks before the passage, after "Chapter: <heading>".
 * Returns {"results":[{"address","title","snippet","source_id","source_kind","source_title","page"}],
 *          (a result from a ZIM's PDF index, address "zimpdf:...", also has "pdf_page": the real 1-based PDF page, next to
 *          "page", the printed label, and "link" (the PDF at that page) and "quote" (the passage's first words, for the reader to
 *          mark); no other result has "pdf_page")
 *          (a caption or EPUB result, address "cap:", "zimcap:" or "zimepub:", also has where it opens, as its citation:
 *          "link" (the video, or the EPUB chapter with its "#cache-b<n>" anchor), "quote" (the passage's first words), and for
 *          a caption "time" and "time_end" (seconds) and "lang" when known; never shown to the model)
 *          (the snippet of a PDF, caption or EPUB result is cut around the part of the piece that matches the query best, from the
 *          start of its sentence where that fits, at most the same length as before; the start of the piece when nothing
 *          matches or when the piece is short. Results with the same title and the same snippet are one, the first, across
 *          all sources; the dropped ones do not count toward "k" or "offset", so paging continues where it ended)
 *          "total_estimate":N, "vector_sources":["<id>",...], "keyword_only_sources":["<id>",...]} */
char *cs_search(cs_handle *h, const char *query, const char *options_json);

/* Text for an address ("zim:<uuid>/<path>" or "lib:<library-id>/<point-id>", the point id as Qdrant gives it:
 * an integer or a UUID string), cut to max_chars at a paragraph end. An address not in the current file (e.g.
 * a library replaced by a newer snapshot) returns NULL with code "not_found".
 * ZIM:     {"address","title","text","truncated":bool}
 * Library: {"address","title","text","truncated":bool,"author","page","source_type"}
 *          (fields are null when the library's settings do not map them) */
char *cs_read(cs_handle *h, const char *address, int32_t max_chars);

/* A library document read whole, page by page: "lib:<library-id>/<point-id>" only (any other address returns NULL with code
 * "bad_json"; not_found and busy as for cs_read). The document is every point of the library whose mapped document field
 * equals the opened point's (at most 5000 points, points matching a leave-out rule dropped). Order: by the payload field
 * "piece" (whole number from 0) when every point has one, otherwise by the mapped page (numbers in numeric order, else
 * as text), then by point id. Consecutive passages with the same page are one page; a page's text is its passages' texts
 * joined with a blank line. The opened passage is always in the answer (even when the 5000-point scroll did not reach it).
 * Around it the answer takes a window of whole passages, grown one at a time after, then before, while the text (with
 * 2 characters per joined passage) stays within max_chars; a window that does not reach the start or the end of the
 * document says so in "more_before" / "more_after". When the opened passage alone is over max_chars it is cut at a paragraph
 * end. With no mapped document field, or no value for it on the opened point, the document is the one passage as a
 * single page ("more_after" is true when it was cut).
 * {"address","title","at_page":N,"more_before":bool,"more_after":bool,
 *  "pages":[{"page":null|number|"text","text","addresses":["lib:<id>/<point-id>",...]}]}
 * (title is the opened point's title without a page suffix; at_page is the index in "pages" of the page holding the opened point, in the window) */
char *cs_read_document(cs_handle *h, const char *address, int32_t max_chars);

/* --- Browse: raw ZIM entries --- */

/* Raw bytes of a ZIM entry (HTML, CSS, image, ...), following redirects.
 * Path lookup order (paths copied from links in ZIM HTML work as they are): 1. a "#fragment" is stripped;
 * 2. the percent-decoded path (UTF-8) is looked up; 3. then the path as given; 4. if it contains "?", steps 2-3
 * are repeated with the "?query" removed. Each lookup tries namespace 'C', then 'A', 'I' and '-' (old ZIMs).
 * cs_read uses the same lookup. Relative links must be made absolute by the caller.
 * With libzim built in (the xapian feature) cs_read, cs_zim_get and cs_zim_main_page read through the same open libzim archive
 * the searches use, so they count against zim_budget_mb and keep that archive recently used; a ZIM libzim cannot open, and a
 * build without the feature, use the Rust zim crate reader. The bytes, MIME type, title and errors are identical either way.
 * address: "zim:<uuid>/<path>". *mime_out is set to a string freed with cs_free_string.
 * Inside an EPUB: "zim:<uuid>/<epub path>!/<inner path>" (when no entry has that whole path) returns that file from the EPUB with
 * a media type from its extension (XHTML application/xhtml+xml, CSS, images, fonts); an XHTML or HTML file has id="cache-b<n>"
 * added to every p, li, h1-h6 and td start tag, numbered 0, 1, 2... in document order (an element that has an id keeps it and
 * gets an empty <a id="cache-b<n>"></a> right after its start tag), the numbering the zim-epub index uses for a citation's
 * "#cache-b<n>". "not_found" when the EPUB or the file is not there.
 * Returns NULL on error (cs_last_error). Free the buffer with cs_free_bytes. */
uint8_t *cs_zim_get(cs_handle *h, const char *address, char **mime_out, int64_t *len_out);

/* cs_captions_search: {"query","k"?:10,"lang"?:"<code>"} -> {"videos":[{"source_id","link","title","host","saved":bool,
 * "hits":[{"start_s","end_s","text","lang"}]}]}: the videos whose captions match, best video first, up to 3 hits each (best
 * first), grouped per video; a saved video has source_id "<host>/<uuid>", link the PeerTube watch link, host its instance and
 * saved true; a video in a ZIM has source_id the ZIM's uuid, link "zim:<uuid>/<video entry path>" (the caption entry's path
 * when no video was found), host null and saved false. "lang" keeps one language's captions. NULL on bad input (cs_last_error). */
char *cs_captions_search(cs_handle *h, const char *request_json);

/* --- Caption and EPUB indexes ---
 *
 * Keyword-only snapshot indexes (same model as the PDF indexes above: .build/ and snap/<build-id>/ with manifest.json last,
 * verified, never written to, deterministic pick, local-only clean-up), built entirely by the core with the job "index_source":
 *   <indexes_dir>/captions/<host>%2F<video uuid>/      the caption files (captions-<lang>.vtt) of one saved PeerTube video
 *   <indexes_dir>/zim-captions/<zim uuid>/             the standalone caption entries (text/vtt, .srt) of one ZIM; HLS segment
 *                                                       captions (a .vtt in a folder that also holds .ts entries) are skipped
 *   <indexes_dir>/zim-epub/<zim uuid>/                 the EPUB entries (application/epub+zip, .epub) of one ZIM
 * A snapshot holds items.tsv (epubs.tsv for zim-epub): path, size, sha256, pieces, status per caption file or EPUB.
 * A caption passage is consecutive cues of one file joined to about 40-80 words, never over 45 s, never across a language;
 * it starts at a cue. A caption's language comes from its file name (captions-<lang>.vtt, <name>_<lang>.srt, <name>.<lang>.vtt).
 * A caption entry is paired with the video entry of the same folder and base name (FEMA_x_en.srt -> FEMA_x.mp4). */

/* {"address":"zim:<uuid>/<main page path>"} */
char *cs_zim_main_page(cs_handle *h, const char *zim_id);

/* cs_zim_illustration: {"png_base64"} - the ZIM's own icon, its "Illustration_48x48@1" metadata (a PNG), base64 encoded. NULL
 * (cs_last_error, code "not_found") for an unknown id or a ZIM without an illustration (or one that is not a PNG, or over 1 MiB).
 * Read through the Rust zim crate, never libzim. */
char *cs_zim_illustration(cs_handle *h, const char *zim_id);

/* --- PDF indexes of ZIMs ---
 *
 * A ZIM's PDFs are searched by keyword like the rest of the ZIM: one Tantivy index per ZIM, no vectors, one document per piece
 * (about 200 words) with its text, title, printed page label and 1-based PDF page. It is kept as an immutable, syncable snapshot:
 *   <indexes_dir>/zim-pdf/<zim uuid>/.build/           the working index while it is being built (never synced)
 *   <indexes_dir>/zim-pdf/<zim uuid>/snap/<build-id>/  published: Tantivy files and manifest.json, written last
 * A snapshot is used only when manifest.json is there, every listed file has the listed size and sha256, its kind and source id
 * match, and its format, Tantivy version, tokenizer and chunker are ones this core reads. Of several usable snapshots every device
 * uses the earliest "created", then the lowest build id; the core removes, on this device only, the usable ones other than that
 * one and the newest usable one older than it (the rollback). A published snapshot is never written to (not even by opening it). Attach happens in cs_open and
 * cs_set_sources (snapshots are checked and opened on a background thread; cs_status shows "pdfindex"); call cs_set_sources
 * again after a snapshot is published or arrives by sync.
 * Search results from it have the address "zimpdf:<zim uuid>/<pdf path>@<piece>", title "<title>, p. <printed page label>"
 * (the model sees exactly that and the snippet, nothing else), source_id the ZIM's id, and honour a "sources" filter on the ZIM.
 * cs_tool's "ids" entries for such a result also carry "link":"zim:<uuid>/<pdf path>#page=<pdf page>", "pdf_page":N and
 * "quote":"<the piece's text verbatim, at most 300 words>"; ids of other results have none of these three keys. A piece that
 * runs over several PDF pages is cited at the page, inside its range, whose text matches the query best (the first page when none
 * does): that page is the result's "pdf_page" (cs_search results from a PDF index carry "pdf_page" next to "page", the
 * printed label; no other result has the key), the "#page=" of the link and the page "read" opens. The index stores every
 * PDF page's text as a document of its own (not searched, not counted in "pieces"). cs_read of such an address returns the
 * piece's first page; cs_tool "read" [n] returns the whole text of the page [n] was cited at, from the stored page, under the
 * same title and "Page:" header. In a result list a PDF contributes at most 2 pieces, a piece whose text another PDF of the ZIM
 * already showed is left out (ZIMs keep copies of the same document), and the PDF list of a ZIM is scored together with the
 * ZIM's own keyword list (both BM25), not against its own best hit.
 *
 * cs_zim_pdfs: {"zim_uuid","zim_name" (the ZIM's metadata Name),"pdfs":[{"path","title","size"}]} for the entries whose mime type
 * is application/pdf, by path; their bytes are read with cs_zim_get("zim:<uuid>/<path>"). NULL (cs_last_error) for an unknown id.
 * A ZIM whose mime list has no application/pdf answers at once; otherwise it is a pass over every directory entry (reading
 * each one's mime type through bounded mapping windows, a few MiB mapped at a time), which for a large ZIM takes seconds on
 * the caller's thread: the job kind "zim_pdfs" (cs_job_start) makes the same list on a thread of its own. */
char *cs_zim_pdfs(cs_handle *h, const char *zim_id);

/* cs_pdf_chunk: pure (no handle, nothing read or written): the shared passage chunker (packages/cache_chunk) on the text of a
 * PDF's pages. {"pages":[{"index" (0-based),"label" (printed page label, may be ""),"text"}]} ->
 * {"pieces":[{"i","text","page" (label, or the 1-based PDF page as text without one),"pdf_page" (1-based),"pdf_page_end"? (only
 * when the piece crosses a page break),"heading_path":[]}],"empty_pages":[0-based indexes with no text],
 * "pages":[{"pdf_page" (1-based),"label","text"}] (the pages with text, to hand to cs_pdfindex_add as is),"chunker":N}. Pieces are
 * verbatim and about 200 words. "chunker" is the rule's version; an index built with another is not used. NULL on bad input. */
char *cs_pdf_chunk(const char *request_json);

/* The build session (handle-less; resumable across kills). Every call takes {"indexes_dir","zim_uuid"} (or a session from open).
 * cs_pdfindex_open({"indexes_dir","zim_uuid","zim_name","language"?,"previous"?:{"zim_uuid"}}) -> {"session":N,"done":[paths
 *   added],"skipped":[{"path","reason"}],"pieces":N,"reusable":[{"path","size","sha256"}]}. Opens or creates .build/ (zim_name is
 *   the ZIM's metadata Name; language is the ZIM's Language, which picks the stemmer; English when absent). A .build made for
 *   another uuid, format, chunker or tokenizer is discarded and restarted. "busy" while another session or the finish job has
 *   it. "previous" names an older edition of the ZIM: when it has a usable snapshot of the same zim_name, "reusable" lists the
 *   PDFs added there (with the size and sha256 of their bytes), else it is [].
 * cs_pdfindex_add(session, {"path","title","pieces":[{"i","text","page","pdf_page","pdf_page_end"?,"heading_path"}],
 *   "pages":[{"pdf_page","label"?,"text"}]?,"size"?,"sha256"?}) -> {"pieces":total,"committed":n}. "pages" is the text of each
 *   PDF page (cs_pdf_chunk returns it); without it the PDF is indexed but cited at its pieces' first pages and read from
 *   its pieces. An empty "title", or one equal to the path, is replaced by a readable one from the file name (folder and .pdf
 *   dropped, _ and - turned into spaces): the model never sees a raw path. size and sha256 are those of the PDF's bytes (they are recorded in the
 *   snapshot's pdfs.tsv). Replaces any pieces of that path, then adds. All or nothing per PDF. Durable in batches:
 *   the core commits about every 20 PDFs or 30 s and records a path as done only after the commit that holds it, so a kill
 *   redoes at most the PDFs after the last commit. "committed" counts the PDFs durably recorded, added and skipped.
 * cs_pdfindex_reuse(session, {"path","sha256"}) -> {"reused":true,"pieces":n} | {"reused":false}: when the "previous" snapshot holds
 *   that PDF with that sha256, its stored pieces are copied into this build (no extraction, no chunking) and the PDF is
 *   recorded like an add; otherwise nothing changes and the app extracts as usual.
 * cs_pdfindex_skip(session, {"path","reason":"no_text"|"locked"|"damaged","size"?,"sha256"?}) -> {"skipped":N}
 * cs_pdfindex_close(session) -> {"pieces","committed"}: commits and keeps .build for resume.
 * cs_pdfindex_discard({"indexes_dir","zim_uuid"}) -> {"discarded":bool}: deletes .build ("busy" while it is in use).
 * Publishing is the job kind "pdfindex_finish" (cs_job_start) below. All of these return NULL with cs_last_error(NULL) on failure. */
char *cs_pdfindex_open(const char *params_json);
char *cs_pdfindex_add(uint64_t session, const char *params_json);
char *cs_pdfindex_reuse(uint64_t session, const char *params_json);
char *cs_pdfindex_skip(uint64_t session, const char *params_json);
char *cs_pdfindex_close(uint64_t session);
char *cs_pdfindex_discard(const char *params_json);

/* Title suggestions for the address bar.
 * options_json: {"k":10,"sources":[ids]|null}. Returns {"suggestions":[{"title","address","source_id"}]}
 * A ZIM with a title index is answered from it (builds with the "xapian" feature), the others from their Tantivy index. */
char *cs_suggest(cs_handle *h, const char *prefix, const char *options_json);

/* --- [n] numbering, one cs_conv per chat --- */

cs_conv *cs_conversation_new(void);

/* results_json: the "results" array from cs_search, or any list of {"address","title","snippet"} (e.g. a
 * live-source tool's results). Returns {"tool_message":"[1] Title — snippet\n...","ids":[{"n","address","title"}]}.
 * Numbers continue across calls; an address already numbered keeps its number. */
char *cs_format(cs_conv *c, const char *results_json);

/* The id map so far: {"ids":[{"n","address","title"}]}, for the citation check. */
char *cs_conversation_ids(cs_conv *c);

/* The conversation's whole state as JSON, so a chat can be saved and continued later (or in another process) with the
 * same numbering and the same `read` fallback. Format 1, keys in this order:
 *   {"format":1,
 *    "next_n":N,                                   the number the next new address gets (last id + 1; 1 when empty)
 *    "ids":[{"n","address","title"}, ...],         every number given, ascending
 *    "web_hits":{"<address>":{"title","snippet","fetched"}, ...}
 *    ,"confirms":N}                                what web_search showed per web:<url> address (keys sorted), the
 *                                                  stored title/snippet `read` falls back to when the page fetch fails;
 *                                                  "confirms" (last, and only when N > 0) is the number of confirm cards the act
 *                                                  tool has issued, so confirm ids continue (c4 after c3) in a saved chat.
 *                                                  Pending act runs (cs_tool "host_run" not yet finished) are not exported.
 * The same state always gives the same bytes. NULL on error (cs_last_error(NULL)). */
char *cs_conversation_export(cs_conv *c);

/* A new conversation from cs_conversation_export's output; continuing on it gives byte-identical cs_format / cs_tool
 * results to continuing the original. NULL on error, with cs_last_error(NULL): "bad_json" for malformed JSON or an
 * export whose ids/next_n disagree, "unsupported" for a "format" other than 1. Free it with cs_conversation_free. */
cs_conv *cs_conversation_import(const char *json);

void cs_conversation_free(cs_conv *c);

/* --- tools --- */

/* The tools the model can call. search and read are built in; the host registers the others in Rust
 * (Handle::register_tool: navigate, nearby, locate, live_data, ...; calculate, act and web_search are registered by cs_open; calculate is always
 * available, act is offered once cs_act_set_definitions installs actions, and web_search is switched on with cs_set_web). See docs/TOOLS.md for the
 * schemas and results, and DESIGN.md, Tools, for the dispatch. */

/* The phone's GPS fix, for the tools that default to "where I am". accuracy_m < 0 means unknown. fixed_at is the
 * time of the fix, ISO 8601 with offset, e.g. "2026-10-25T14:20:05-06:00". lat must be in -90..90 and lon in
 * -180..180. Returns 0; -1 with code "bad_json" for a value out of range or a missing fixed_at.
 * cs_clear_location removes the fix (the tools then answer no_location). Returns 0. */
int32_t cs_set_location(cs_handle *h, double lat, double lon, double accuracy_m, const char *fixed_at);
int32_t cs_clear_location(cs_handle *h);

/* Web search settings. provider is "kagi", or NULL for web search off; key is the provider's API key, or NULL for none;
 * online is 0 or 1, the app's own view of whether the phone has a connection. web_search is offered in
 * cs_tool_schemas only while a provider, a key and online=1 are all set; without them cs_tool answers it with
 * not_set_up. Each call replaces all three settings. The key is kept in memory only: it is never written to disk,
 * logged, or put in any result or error. Returns 0; -1 with code "bad_json" for an unknown provider or an online
 * value other than 0 or 1 (nothing changes). Web results exist only in the conversation: nothing from the web is
 * stored or added to a library. A cs_tool result for a web search or a read of a web result also carries a
 * "timing_ms" field ({"search": ms} or {"fetch": ms}) for measurement; it is not part of what the model sees. */
int32_t cs_set_web(cs_handle *h, const char *provider, const char *key, int32_t online);

/* Live fetch policy and keys. The host decides when the core may fetch live data and holds the API keys; it pushes both in
 * (no callbacks). The handle keeps them in a built-in cache_tool::LiveFetcher that tools see as ToolCtx.live_fetcher.
 *
 * cs_live_set_fetch_policy: policy_json is {"online":bool,"allow_metered":bool,"metered":bool,"enabled_sources":[ids]}
 * ("online" and "enabled_sources" are required; "allow_metered" and "metered" default to false; "states" is optional; no
 * other field). can_fetch(source) = online && source in enabled_sources && (!metered || allow_metered); when it is false,
 * live_data's not_refreshed says why (switched off, then offline, then metered). "states" (captures, cs serve --live-state)
 * is {"<source_id>" | "*": "normal" | "off" | "offline" | "metered" | "fail:<fetch_failed|quota|key_missing|bad_response>"}:
 * a source's own state, else "*", replaces the rule above for it ("normal": no fetch, no reason; "fail:<code>": the download
 * fails with that code and nothing is sent). The app never sends it. Each call replaces the
 * policy; NULL policy_json clears it. With no policy set can_fetch is false for every source and ToolCtx.live_fetcher
 * is None, so a capture or a test never fetches. Returns 0; -1 with code "bad_json" for a malformed policy (the old one
 * stays).
 * cs_live_set_key: the API key of one source (source_id is a live source id, e.g. "alerts"); NULL key_or_null (or an empty
 * one) clears it. The key is kept in memory only: it is never written to disk, logged, or put in any result, error,
 * status or debug output; it is cleared by NULL and on cs_close. Returns 0; -1 with code "bad_json" for a NULL source_id.
 * Both only store state: a fetch itself is made by cs_live_fetch (which uses the source's key when its request has none) or by
 * a tool built on the fetcher. */
int32_t cs_live_set_fetch_policy(cs_handle *h, const char *policy_json);
int32_t cs_live_set_key(cs_handle *h, const char *source_id, const char *key_or_null);

/* A JSON array of the function schemas ({"type":"function","function":{...}}) of the tools available now, in this
 * order where present: search, read, navigate, nearby, locate, live_data, calculate, act, web_search (any other registered tool
 * after them). A tool that is registered but has nothing installed to work with (its schema is None) is left out. */
char *cs_tool_schemas(cs_handle *h);

/* Run one tool call. name is the tool's name; args_json the call's arguments (a JSON object); now the local
 * date and time of the call, ISO 8601 with offset (required, not empty).
 * Returns {"content":"<exactly the tool message the model sees>","ids":[{"n","address","title"}]}.
 *   - content of search and read is their plain text; of every other tool the result JSON, compact.
 *   - The call's sources are numbered in c like cs_format does: a source already numbered keeps its number, and
 *     "ids" holds only the numbers this call gave, in order. The tool never numbers anything itself.
 *   - A failure of the tool is not an error of this function: content is the error JSON
 *     {"ok":false,"error":{"type","detail",...}}, with type one of bad_arguments (also an unknown tool name or
 *     arguments that break the tool's schema: the detail names the field), no_location, not_set_up (the tool is
 *     registered but its data is not installed), not_found (read of a number not in c), internal (the tool
 *     failed), expired, no_data, unknown_source, not_configured, fetch_failed, quota, key_missing, bad_response, and for act
 *     unknown_action and place_not_found (see "actions" below).
 *   - NULL (cs_last_error) only for a NULL or invalid handle or conv, an args_json that is not JSON, or an empty
 *     now.
 * The arguments are checked against the tool's schema before it runs: type (string, integer, number, boolean,
 * object), enum, minLength, maxLength, minimum, maximum, required and additionalProperties:false. Defaults are not
 * filled in.
 * search: the host may add "query_vector": {"model","vector":[...]} to args_json, the query as its own embedder made it
 * (the app's search model). It is not an argument the model gives (not in the schema) and is taken out before the check;
 * libraries whose settings name that model are then also searched by meaning. Without it the handle's query embedder is
 * used, when it has one; otherwise the search is keyword-only. */
char *cs_tool(cs_handle *h, cs_conv *c, const char *name, const char *args_json, const char *now);

/* --- actions (the act tool; docs/ACTIONS.md is the contract, docs/TOOLS.md has the tool) ---
 *
 * Modules publish what they can do as data. The model sees one tool, act, whose description lists the installed actions; a call
 * is checked against its definition, and nothing that changes data runs from it: a "change" action comes back as a confirm card
 * for the host to show, and a "read" or "open" action is handed to the host to run. The core never runs an action. The host
 * pushes the definitions in and plays the exchanges below (no callbacks). */

/* Installs the actions, REPLACING the earlier set. defs_json is a JSON array of action definitions (docs/ACTIONS.md, "Action
 * definition"), in module order and then each module's own order: that is the order the model reads them in. Each definition is
 * checked alone: a bad one is rejected and the rest still load. Unknown keys in a definition are ignored.
 * Returns {"accepted":N,"rejected":[{"index":I,"id"?:"...","field"?:"...","reason":"...","detail":"..."}],"not_listed":["id",...]}.
 * reason is one of: not_object, bad_id, module_mismatch, duplicate_id (the first of an id stays), bad_title, bad_description,
 * bad_effect, bad_fields, too_many_fields, bad_field_name, bad_field_type, bad_field_key, bad_enum, bad_limit,
 * bad_field_description, bad_required. not_listed holds the ids beyond the 40 the tool description shows; they stay installed
 * and callable. The act tool is in cs_tool_schemas only while at least one action is listed. The set is kept in memory only:
 * push it again after cs_open. NULL (cs_last_error) for a NULL handle or defs_json, or JSON that is not an array. */
char *cs_act_set_definitions(cs_handle *h, const char *defs_json);

/* The modules that are switched off, as a JSON array of module ids (NULL or "[]" = none). Replaces the earlier list. Actions of an
 * off module are left out of the tool description, and a call to one (and cs_act_resolve) answers not_set_up. Returns 0; -1 with
 * code "bad_json" for a value that is not an array of strings (nothing changes). */
int32_t cs_act_set_modules_off(cs_handle *h, const char *modules_json);

/* What cs_tool answers to an act call (content of the {"content","ids"} reply; an act result is never numbered by cs_tool):
 *   - read or open action, call passed the checks (the model never sees this):
 *       {"ok":true,"status":"host_run","run_id":"r1","action":"places.list","fields":{...}}
 *     fields are resolved as cs_act_resolve gives them. run_ids are r1, r2, ... per conversation. The host runs the action and
 *     calls cs_act_finish with the run_id; the core's answer to that call is the tool result for the model.
 *   - change action:
 *       {"ok":true,"status":"needs_confirmation","confirm_id":"c1","action":"places.save","title":"Save a place",
 *        "summary":{"name":"Elk camp","place":"44.21000, -114.93000 (12 mi NE of Stanley)"}}
 *     confirm_ids are c1, c2, ... per conversation (kept in cs_conversation_export). The host shows a card; only a tap decides.
 *     A place is shown as "<lat>, <lon> (<n> mi <compass> of <town>)" (the town part only when the places data names one), or
 *     "<name> (<lat>, <lon>)" for a saved place or a place found by name; lat and lon have five decimals.
 *   - a failure is the content, the shared error shape {"ok":false,"error":{"type","detail",...}}:
 *       unknown_action; bad_arguments with "field" and "reason" (missing, unknown_field, wrong_type, not_allowed, too_long,
 *       out_of_range, bad_format); place_not_found with "field" and "query"; not_set_up (the module is off, or no action is
 *       installed). "action" missing is bad_arguments field "action" reason "missing"; "fields" that is not an object is field
 *       "fields" reason "wrong_type"; "fields" may be left out; null for an optional field counts as left out. */

/* The same checks and place resolution as an act call, for the host to keep with a confirm card: nothing runs, no confirm_id or
 * run_id is taken, no conversation is needed. fields_json is the call's "fields" object (NULL = {}). Returns, as content:
 *   {"ok":true,"action":"places.save","fields":{"name":"Elk camp","place":{"lat":44.21,"lon":-114.93,"name":"Elk camp","label":"home"}}}
 * Fields are in the definition's order and only those given; a place field is {"lat","lon","name"?,"label"?} at full precision
 * ("name" and "label" only when known), every other field is as given. A failure is the same error JSON as the act call.
 * NULL only for a NULL or invalid handle, a NULL action, or a fields_json that is not JSON. */
char *cs_act_resolve(cs_handle *h, const char *action, const char *fields_json);

/* The host's reply to a host_run. reply_json is {"ok":true,"result":{...}} or {"ok":false,"error":{"type","detail"?}}. Returns the
 * tool result for the model, which the host adds to the conversation as the act call's tool message:
 *   {"ok":true,"status":"done","action":"places.list","result":{...}}      objects in result with an "address" key are numbered
 *                                                                          in c like any tool result ("address" becomes "n")
 *   {"ok":false,"error":{"type":...,"detail":...}}                         the host's failure, as the shared error shape
 * Each run_id can be finished once. NULL with cs_last_error(NULL): "not_found" for a run_id that is unknown, finished, or from
 * another conversation; "bad_json" for a NULL argument or a malformed reply. Nothing changes on NULL, so the run stays pending. */
char *cs_act_finish(cs_conv *c, const char *run_id, const char *reply_json);

/* What a tap on a confirm card came to. outcome_json is {"ok":bool,"status":"done"|"declined"|"failed","confirm_id":"c1",
 * "action":"places.save","result":{...} (done) | "error":{"type","detail"?} (failed)}; ok is true for done and declined, false
 * for failed. Returns the exact content of the system message the host adds to the conversation, keys in this order:
 *   {"host_event":"act_outcome","ok":true,"status":"done","confirm_id":"c1","action":"places.save","result":{...}}
 *   {"host_event":"act_outcome","ok":true,"status":"declined","confirm_id":"c1","action":"places.save","note":"The person tapped Cancel. Nothing was done or saved."}
 *   {"host_event":"act_outcome","ok":false,"status":"failed","confirm_id":"c1","action":"places.save","error":{"type":...,"detail":...}}
 * "address" objects in a done result are numbered in c, so they are citable. NULL with cs_last_error(NULL), code "bad_json", for a
 * NULL argument, a status other than the three, a missing key, an ok that does not go with the status, a done without a result or
 * a failed without an error type. */
char *cs_act_outcome(cs_conv *c, const char *outcome_json);

/* --- saved places (user.sqlite; logic in the cache_user crate) ---
 *
 * Tools and live data resolve a place name against saved places first (by key, then by name, ignoring case).
 * All three fail with "not_configured" when the cs_open config has no "user" section. */

/* {"places":[{"key","name","lat","lon","label"?}]}, oldest first. */
char *cs_places_list(cs_handle *h);

/* place_json: {"key"?:"home","name":"Home","lat":42.536,"lon":-113.792,"label"?:"home"}. Inserts, or updates the
 * place with that key. Without a key one is made from the name ("home", then "home-2", ...); a key is letters,
 * digits and _ - . : , + (it is used inside addresses). Returns the saved place, same shape as above. */
char *cs_place_save(cs_handle *h, const char *place_json);

/* Deletes the saved place and the live data downloaded for it. {"deleted":"<key>"}, or "not_found". */
char *cs_place_delete(cs_handle *h, const char *key);

/* --- Notebooks (notebook.sqlite; logic in the cache_notebook crate) ---
 *
 * The user keeps several notebooks, each made of one kind of entry. An entry can have a title, text, a date ("occurred_at"),
 * a place, photos, attached files and values for the notebook's fields. A notebook's template (an id such as "journal",
 * "log", "notes", "places" or one the user made; templates are data in the app) only sets its starting definition:
 * {"id"?,"version"?,"author"?,"group"?,"name","due_every","shape"?,"fields":[{"fid","label","type","unit"?,"choices"?,
 * "hidden"?}]}. "shape" is how the app lists and fills it: {"sort":"date"|"recent"|"distance"?,"quick_add":bool?}. Field
 * types: text, number (optional unit, a label), yes_no, choice (choices, the first is the default), place, photo; at most 12
 * visible fields; each field gets a stable "fid" ("f1", "f2", ...) when it is made, and values are stored by it, so a label
 * rename keeps them. Once a notebook has entries a field's type cannot change; a field taken out that holds values is kept
 * with "hidden": true. due_every: null, "day", "week", "month", "year" or "<n> days|weeks|months|years" (n 2-999).
 * Names are unique, ignoring case. A Journal notebook (template "journal") is made the first time the database is opened;
 * deleted, it stays deleted.
 * "private" (an entry's own, or its notebook's) is stored only: it is what sharing, sync and export leave out by default.
 * Private items are searched like the rest. "map": the notebook's entries with a place are drawn on the map (default true).
 * Photos and files: the app writes media_dir/photos/<id>.jpg (and thumbs/<id>.jpg) or media_dir/files/<id> before saving the
 * entry that names them. A recoverable deletion holds them in place until purge. Editing attachments out still removes them.
 *
 * A place: {"lat","lon","label"?,"key"?} (key = a saved place). occurred_at: local ISO 8601 with its offset
 * ("2026-10-25T16:12:00-06:00"); lists are by its instant, newest first.
 * An entry: {"id","notebook_id","occurred_at","title"?,"body"?,"values":{fid: value},"place"?,
 *            "photos":[{"id","width"?,"height"?,"bytes"?}],"files":[{"id","name","mime"?,"bytes"?}],"props"?,"draft",
 *            "private","created","updated","rev"} (created/updated in Unix ms; rev counts changes; private = its own or its
 *            notebook's). A value is a number, true/false, text, a place, or a list of photo ids (a photo field). "props":
 *            {"color"?: a marker colour's name (lower-case letters), "icon"?: a map icon's id (lower-case letters, digits, _), "on_map"?: false = not drawn on the map}.
 * A notebook: {"id","template","def","private","map","template_ref","created","updated","last_used","rev","entries":n,
 *            "files":n,"places":n,"last_entry":entry|null} (counts of entries, attached files and entries with a place;
 *            counts and last_entry leave drafts out; last_used = when an entry was last
 *            saved to it, null before). The saved-places notebook also has "saved_places": true.
 *
 * Places notebooks (template "places") and the user's map data are one store:
 *   - The saved places (cs_places_*, what the assistant's places.list and place names read) are the entries of the
 *     saved-places notebook: each entry is one saved place, its place's "key" the saved place's key. Saving an entry of that
 *     notebook (not a draft; it must have a place) saves the saved place (named by the title, else the place's label); deleting
 *     the entry deletes it and its live data. cs_place_save and cs_place_delete make, update or delete the entry. On the first
 *     call the two are brought in step (an entry wins; a saved place without an entry gets one). That notebook is not deleted.
 *   - Every other Places notebook is a map layer of the user's map data (cs_userlayers_list shows it with "notebook_id"),
 *     named after the notebook, with its entries' places as points (title = name, text = notes) in entry order, private and
 *     shown on the map as the notebook is; the tools see it exactly as an imported layer. cs_userlayer_delete refuses it.
 *
 * op and args_json:
 *   "notebooks"       {}                                {"notebooks":[notebook...]}, most recently used first, then newest made
 *   "notebook"        {"id"}                            notebook
 *   "notebook_save"   {"id"?,"template"?,"def","private"?,"map"?,"template_ref"?}   makes a notebook (no id, or a new id;
 *                                                     "template" required) or replaces its definition and switches (a
 *                                                     switch left out keeps its value); fields without fid are new
 *   "notebook_delete" {"id","retention_days"?,"effects"?}   {"deleted":"<id>","entries":n,"batch":batch}
 *   "entries"         {"notebook_id","limit"? (default 1000)}   {"entries":[entry...]}, drafts included
 *   "entry"           {"id"}                            entry
 *   "entry_save"      the whole entry: {"id"?,"notebook_id","occurred_at","title"?,"body"?,"values"?,"place"?,"photos"?,
 *                     "files"?,"props"?,"draft"?,"private"?}. A new entry (no id, or a new id) or a replacement (rev + 1). One that is
 *                     not a draft makes its notebook the most recently used. Returns the entry
 *   "entry_delete"    {"id","retention_days"?,"effects"?}   {"deleted":"<id>","entries":1,"batch":batch}
 *   "place_delete"    {"id":place_key,"retention_days"?,"effects"?}   {"deleted":place_key,"entries":n,"batch":batch}
 *   "recovery_list"   {}                                 {"batches":[batch...],"files_pending":n} newest first
 *   "recovery_place_keys" {}                            {"keys":[place_key...]} for held saved places
 *   "recovery_effects" {}                               {"effects":[{"id":batch_id,"action":"delete"|"restore","payload":object}...]}
 *   "recovery_ack_effect" {"id":batch_id,"action"}         {"acknowledged":bool}, after the caller durably saves the effect
 *   "recovery_capture_effect" {"id":batch_id,"payload"}    {"captured":bool}, save shortcuts captured after layout loads
 *   "recovery_sync_ids" {}                              reserved IDs, held notebook definitions, and shared photos due for cleanup
 *   "recovery_sync_entry" {"id":entry_id}                {entry,notebook,batch_id,expires_at} snapshot, or {}
 *   "recovery_ack_shared_photo" {"id":attachment_id}     {} after an expired photo is removed from the share
 *     "entry_save" may carry "held_sync_edit": {"id":entry_id,"batch_id","title"?,"full_content","complete_photos"} on a
 *     new private draft. It records the draft and its recovery link in the same transaction. Its optional
 *     "sync_extra": {"format","lines"} preserves other file properties separately from the entry body.
 *   "recovery_restore" {"id":batch_id}                   {"restored":batch,"effects":object|null}; batch includes with_later_edit
 *   "recovery_purge"  {"id":batch_id}                    {"purged":n,"files_pending":n}
 *   "recovery_purge_all" / "recovery_purge_expired" {}     same result, for all held or all due
 *   "search"          {"query","notebook_id"?,"limit"? (default 50)}   {"hits":[{"entry","notebook","snippet"}]}: every word
 *                                                     must match (the last also as a prefix) in a title, text, a value with its
 *                                                     label, a place, a file name or the notebook's name; drafts are not
 *                                                     searched. The snippet marks the matched words with U+0002 ... U+0003
 *   "pins"            {"notebook_id"?}                  {"entries":[...]}: the entries with a place (not drafts, not
 *                                                     "on_map": false) of the notebooks on the map, or of that one notebook
 *   "saved_places"    {}                                the saved-places notebook (named "Places", or "Saved places" when that
 *                                                     name is taken), made the first time
 *   "import"          {"path","notebook_id"?,"name"?,"now"?}   a map layer file (.kml, .kmz, .gpx, .geojson, .json) into a
 *                                                     Places notebook (that one, else a new one named "name", else the file's
 *                                                     own layer name, else the file name; " 2" when taken): each point is an
 *                                                     entry (name = title, notes = text, "When" = "now", default now in UTC),
 *                                                     lines and areas stay with the notebook's map layer.
 *                                                     {"notebook","places":n,"lines":n,"areas":n,"skipped":n}
 * A batch describes an entry, notebook or saved place: {"id","kind","object_id","parent_id","title","parent_title","private",
 * "deleted_at","expires_at","entry_count","bytes"}. Timestamps are Unix ms in UTC; retention_days is 7, 30 (default) or 90.
 * Effects are local preferences carried by the app. An unresolved restore returns "conflict" or "expired" and keeps the batch.
 * Errors also include "not_configured" without a "notebook" section, "not_found", "bad_json" (the message says what is wrong),
 * "unsupported" for an unknown op or a notebook.sqlite made by a newer Cache, "io". */
char *cs_notebook(cs_handle *h, const char *op, const char *args_json);

/* --- the Bookshelves log (logic in packages/cache_shelves; format in server/builder/LIBRARY-LOG.md) ---
 *
 * The person's own shelves, call numbers, same-book groups and linked-folder locations, as events in one log file per device
 * (<dir>/log/<dev>.jsonl). All four calls are handle-less (nothing is opened; the arguments name the folders) and take one JSON
 * object. They return JSON, or NULL with cs_last_error(NULL) ("bad_json" for a bad request, "io" for a file problem).
 *
 * cs_shelves_detect({"copy": facts, "against": [facts], "tuning"?}) -> [{"with": copy key, "how": "blake3" | "text", "score"}]
 *   Pure. facts = {"copy": key, "blake3"?: content hash, "minhash"?: [128 numbers] or base64, "mean_vector"?: base64 f16 as in the pack
 *   or a list of numbers, "words"?: n}; the pack header's book.original_blake3 (else source.blake3), samebook.minhash and
 *   samebook.mean_vector. A match is the same content hash, or MinHash Jaccard >= 0.85 with mean-vector cosine >= 0.95 (the
 *   build service's thresholds, "tuning" overrides {"same_jaccard","same_cosine","edition_jaccard","min_length_ratio"}). A new
 *   edition is not a match. score is 1.0 for blake3, else the Jaccard. Copies with the same key as "copy" are skipped.
 * cs_shelves_detect({"libraries": [{"library_id","dir","packs_dir"?}], "copies"?: [copy keys to check, default all],
 *   "known"?: [copy keys already detected], "tuning"?}) -> [{"copy","with","how","score"}]
 *   The batch form (used when the request has "libraries"). It reads the features itself from each library's copies.jsonl, else
 *   its packs, and returns every match between a checked copy and any other visible copy, checked ones included. Each unordered
 *   pair appears once, "copy" the greater key and "with" the lesser, sorted by ("copy","with"). A pair with both copies in
 *   "known" is skipped. Same rule and thresholds as the single form; a copy in two libraries is one copy.
 * cs_shelves_append({"dir": <bookshelves folder>, "dev", "events": [event]}) -> {"written": n, "last_at": ms}
 *   Appends to <dir>/log/<dev>.jsonl in one write, fsynced. An event is a log line's object ({"ev": "place", "copy", "div", "by"},
 *   "assign", "retire", "unsort", "title", "remove", "restore", "same" {"with","by","how","score"?}, "notsame" {"with","by"},
 *   "prefer", "folder", "locate", "unlocate"; an optional "loc": "<library_id>/<doc_id>"); "v" and "at" (now) and "dev" may be
 *   left out. A clock set back is held at the device's last "at". An event the log does not take, or one from another device,
 *   fails the whole call and writes nothing.
 * cs_shelves_resolve({"dir", "libraries": [{"library_id", "dir", "packs_dir"?}]}) -> the view (format 1): {"format","built_from",
 *   "books": {<id>: {"title","title_from","aka","reading","copies","shelf","shelved","by","call","removed","suggested"}},
 *   "retired","next","folders"}. Reads every log in <dir>/log/ and, per library, <library dir>/copies.jsonl when it has one, else
 *   its packs (<library dir>/packs unless "packs_dir"), and the seed log (<library dir>/log/builder-*.jsonl). The same inputs give
 *   the same bytes. Also writes the view to <dir>/.local/view.json (a temporary file in that folder, then a rename), and fails if
 *   it cannot.
 * cs_shelves_import({"dir", "dev", "libraries": [...]}) -> {"events","files":[{"library_id","file","size","events","unmapped","already"}]}
 *   Once per library log: this device's own events from <library dir>/log/<dev>.jsonl go into <dir>/log/<dev>.jsonl with "doc"
 *   mapped to the copy key (through the library's copies.jsonl, else its packs); recorded in <dir>/.local/migrated.json. */
char *cs_shelves_detect(const char *args_json);
char *cs_shelves_append(const char *args_json);
char *cs_shelves_resolve(const char *args_json);
char *cs_shelves_import(const char *args_json);

/* --- Add PDF: the ingest job (packages/cache_ingest/INGEST-API.md; logic in the cache_ingest crate, wired in ingest.rs) ---
 *
 * One PDF becomes one book in a library: pack, shard points, keyword index, a copies.jsonl line and (optionally) Bookshelves
 * events, as the Linux builder makes them. The app drives it: there are no core threads and no callbacks. Each cs_ingest_step does a
 * bounded amount of work and returns; to pause, stop calling. The job is checkpointed in "job_dir" after every page and every embed
 * batch, so cs_ingest_start with the same "job_dir" after a kill carries on (same BLAKE3 of the file) or starts fresh (another file).
 * One job per "job_dir"; several jobs may run with different job_dirs, but only one writes a given library at a time. All four calls
 * are handle-less, take one JSON object and return JSON, or NULL with cs_last_error(NULL): "bad_json", "io", "not_found" (no such
 * job), "busy", "cancelled", "not_pdf", "locked", "damaged", "no_space" (with "needed" and "available"), "embed", "no_text" (a failed status only).
 *
 * cs_ingest_start({"library_dir","pdf_path","job_dir","bookshelves"?:{"dir","dev","libraries"?:[{"library_id","dir","packs_dir"?}]},"opts"?:{"title","ocr":"host"|"off","ocr_batch":8,
 *   "ocr_dpi":300,"embed_batch":8,"embed_threads":2},"engines"?:{...}}) -> {"job","resumed","copy","pages"}
 *   "library_dir" is the library's folder (its shard/, index/, packs/, copies.jsonl). Without "bookshelves" no Bookshelves events are
 *   written. "bookshelves.libraries" (the shape cs_shelves_resolve takes) lists the libraries whose copies the new book is compared with, besides
 *   the target library; without it only the target library is compared. Defaults: title = the PDF's metadata title, else the file name without ".pdf"; ocr "host" (the app does the OCR; "off":
 *   pages without text are skipped and counted); ocr_batch pages per needs_ocr; ocr_dpi the resolution of the page images;
 *   embed_batch passages per embed call; embed_threads for the model. "copy" is the file's BLAKE3 (the copy key). The PDF is never
 *   modified. The library gets the pack, points, keyword index, a copies.jsonl line, a documents.tsv row and SHA256SUMS (source-identities.json
 *   is not touched). Errors at start: "not_pdf", "locked", "damaged" (cannot be read, or no pages), "io".
 *   "engines" (optional, not part of INGEST-API.md): where the host's engines are. {"pdfium_lib": path of libpdfium (default: the
 *   usual library name, then this process), "pdfium_version": text recorded in the pack, "embed_lib": the built libcache_llama,
 *   "embed_model": the bge-m3 GGUF, "embed_sha256"?: its expected sha256, "classifier"?: a cache-classifier-N.bin}. Without embed_lib and embed_model the embedding step
 *   fails with "embed".
 * cs_ingest_step({"job","budget_ms"}) -> status
 *   Works for about budget_ms (the smallest unit is one page, one embed batch or the write, so a step can run over by one unit),
 *   checkpoints and returns {"state","progress":{"pages","pages_done","pieces","pieces_done"}, ...}. "state": "reading", "needs_ocr"
 *   (plus "needs_ocr":[{"page","image_path","width","height","dpi"}]: grayscale PNGs of the pages with fewer than 20 non-space
 *   characters; stepping again returns the same list until cs_ingest_ocr has taken them), "embedding", "writing", "done" (plus
 *   "result":{"doc_id","copy","title","pieces","pages_without_text","ocr":{"engine","version","pages_ocrd"}|null, and with
 *   "bookshelves" "same":[{"with","how","score"}],"shelf":{"div","by"}|null}; the job_dir is then removed and later calls return
 *   "not_found") or "failed" (plus "error":{"code","message"}; the job_dir is kept). "pieces" is 0 until reading is finished.
 *   The library is written in one step, all or nothing: it is "updating" (search skips it, as during update_library) while it
 *   writes, then reopens. If another job is writing the same library the step returns NULL with "busy": step again later.
 *   With "bookshelves": a copy of a book already on the shelves gets "same" (by auto) events; a new book gets "place" and "assign"
 *   when the sorter (the Linux builder's, from "engines.classifier") is confident; otherwise the book is in Unsorted ("shelf" null).
 *   "result.suggested" is the sorter's best guess ({"div","score","second_div","classifier_version"}, also kept in the pack and copies.jsonl), null
 *   without a usable classifier or for a same-book match. A classifier trained on another embedding model than "embed_sha256" is refused.
 * cs_ingest_ocr({"job","engine","version","pages":[{"page","text","confidence"?}]}) -> {"accepted","remaining"}
 *   The text of pages the last needs_ocr asked for (an empty text is a blank page; confidence is 0 to 1 and is averaged into the
 *   pack's book.ocr.confidence). Each page's PNG is deleted once its text is accepted. A page that was not asked for, or a
 *   different engine or version than an earlier call of the job, is "bad_json". The OCR text goes into the pieces and indexes only.
 * cs_ingest_cancel({"job"}) -> {"cancelled":true}
 *   Stops the job and deletes its job_dir (a folder the job did not mark as its own is never removed; start fails with "bad_json" on one). A
 *   cancel that loses the race to "done" returns {"cancelled":false,"done":true}; a job whose book is already in the library is kept
 *   ({"cancelled":false,"done":false,"committed":true}). "cancelled":true is never returned for a book that was added. Nothing is in the library before "writing", so there is nothing else to undo; after
 *   "done" the job is gone ("not_found"). The pack records its text extractor ("pdfium"). */
char *cs_ingest_start(const char *params_json);
char *cs_ingest_step(const char *params_json);
char *cs_ingest_ocr(const char *params_json);
char *cs_ingest_cancel(const char *params_json);
/* cs_ingest_probe({"engines":{...as cs_ingest_start...},"hash_model"?:true}) -> {"pdfium":{"ok","version","from":"path"|"name"|"process"|null,"error"?},
 *   "embedder":{"ok","error"?},"model":{"ok","sha256","expected","matches","error"?},"classifier":{"ok","version","error"?}}
 *   Tries to load PDFium and the embedder (the model is loaded, then released) with those paths; writes nothing and keeps nothing
 *   loaded. A missing engine is reported in the result, never an error: only malformed JSON returns NULL ("bad_json"). "model"
 *   reads the whole GGUF file (about 600 MB) to give its sha256 (reported even without "embed_sha256"; "matches" is null then),
 *   which takes seconds on a phone: pass "hash_model":false at app start to skip it (sha256 and matches are then null). */
char *cs_ingest_probe(const char *params_json);

/* --- the user's map layers and repeater lists (user.sqlite; logic in cache_user's mapdata) ---
 *
 * A map layer (id "y<n>") holds pins, lines and areas with a name and notes, imported from KML, KMZ, GPX, GeoJSON or a layer
 * JSON (a GeoJSON FeatureCollection with "name" and "private": true|false). A repeater list (id "l<n>") is a RepeaterBook-style
 * KML and/or a CHIRP CSV of the same export, merged: a pin and a CSV row are one repeater when they have the same frequency
 * and town (the CSV's Comment is the town, or the town then ", " and the site). Items are numbered from 1 in file order.
 * Only points reach the assistant: nearby offers "repeater" (repeaters with a position) and one "layer_<slug>" category per
 * layer with points (at most 10, most recently used first; used = imported, or its visibility changed), and navigate and
 * locate match a layer point by its exact name. Hidden and private layers reach it too (private = left out of sync and
 * sharing). All fail with "not_configured" when the cs_open config has no "user" section, "not_found" for an unknown id,
 * "bad_json" for bad arguments or an unreadable file (the message names the file and, for a CSV, the line), "io" when a file
 * cannot be read or written. */

/* import_json: {"kind":"layer"|"repeaters","paths":["/path/file",...],"name"?:"...","private"?:bool,"replace"?:bool}.
 * A layer is one file; its name is "name", else the file's own (KML Document, GPX metadata, layer JSON), else the file name
 * without its extension; "private" (layers only) is "private", else the layer JSON's, else false. A repeater list is one or
 * more .kml/.kmz and CHIRP .csv files; its name is "name", else the first KML's file name, else the first CSV's. "replace":
 * the layers or lists of this kind imported from the same file names are deleted first.
 * Returns the new layer or list as cs_userlayers_list shows it; a list also has "skipped" (pins that are not repeaters). */
char *cs_userlayers_import(cs_handle *h, const char *import_json);

/* {"layers":[{"id","kind":"layer","name","files","private","visible","points","lines","areas","category"}],
 *  "repeater_lists":[{"id","kind":"repeaters","name","files","visible","repeaters","with_position","merged","without_position"}]},
 * most recently used first. "category" is the layer's nearby category id (null without points). */
char *cs_userlayers_list(cs_handle *h);

/* What the map draws. A layer: its layer JSON with "id" first (each feature's "id" is its item number, properties "name" and
 * "notes"?). A list: {"id","name","repeaters":[{"item","address","name","town","lat","lon","frequency","offset","tone",
 * "mode"?,"on_air"?,"list","details"?,"details_link"}]} (lat/lon null for a CSV row no pin paired with; details_link is the
 * pin's RepeaterBook page, opened by the app). */
char *cs_userlayer_get(cs_handle *h, const char *id);

/* visible_json: {"id","visible":bool}. On the map or not (the assistant sees it either way); counts as a use. Returns the
 * summary as in cs_userlayers_list. */
char *cs_userlayer_set_visible(cs_handle *h, const char *visible_json);

/* {"deleted":"<id>"}, or "not_found". */
char *cs_userlayer_delete(cs_handle *h, const char *id);

/* export_json: {"id","format":"kml"|"gpx","path":"/path/out.kml"}. Writes the file and returns {"id","format","path","bytes"}.
 * A layer as KML or GPX (GPX has no areas: an area is a closed track). A repeater list as KML only: each pin with a position
 * carries every known setting as readable description lines and as ExtendedData, so Google Earth shows them offline and an
 * import of the file gives the same list. */
char *cs_userlayer_export(cs_handle *h, const char *export_json);

/* --- live data (live.sqlite; logic in the cache_live crate) ---
 *
 * One general engine: a source is a definition file (data, never code; format in DESIGN.md, "Live sources"). The
 * core has no scheduler: the app calls cs_live_fetch when it is online. All three fail with "not_configured" when
 * the cs_open config has no "live" section. */

/* {"sources":[{"id","title","provider","description","attribution","refresh_minutes",
 *              "api_key":null|{"alias","required"},"basic_auth":null|{"user_alias","password_alias","required"},
 *              "params":[{"name","label"?,"type"?,"default"?,"required","choices","min"?,"max"?,"help"?}],
 *              "quota":{"per_minute","per_day","per_month"}}],
 *  "errors":[{"file","message"}]}   (definition files that could not be read) */
char *cs_live_sources(cs_handle *h);

/* request_json: {"source":"weather","place":<place>,"params"?:{"<name>":value},"api_key"?:"...","secrets"?:{"<alias>":"..."},
 *                "force"?:false,"now"?:"<ISO 8601 with offset>"}
 * <place> is a saved place's key or name (a string) or {"key","name","lat","lon"} (the app passes the phone's
 * position this way; for "where the phone is" use the key "at:<lat>,<lon>" rounded to 2 decimals, which is the key the
 * live_data tool looks for). An object place may also carry "state","state_name","county","county_fips","country",
 * "country_name" (from the app's geocoder) for sources whose request needs them ({state} in the definition); a source
 * that needs one the place lacks fails with "fetch_failed" saying which. "params" are the user's values for the source's
 * "params" (cs_live_sources lists them; a missing one takes its default). With parameters other than the defaults the
 * row is stored under the place key "<key>~<8 hex>" (reported in the result's "place"). "secrets" gives other
 * secrets by alias (a Basic login: both of its aliases); "api_key" is the value for the source's api_key alias, and without it
 * the key set for the source with cs_live_set_key is used (a key in the request comes first). "now" defaults to the system clock. Downloads (HTTPS; User-Agent "Cache/<version>")
 * unless the stored copy is younger than the source's refresh interval and still valid (then "fetched":false and no
 * network); maps the response with the definition and stores it with the raw response. The API key is used for this
 * call only and never stored. A failed download returns NULL (codes fetch_failed, quota, key_missing, bad_response,
 * not_found, bad_json) and keeps the last good copy; cs_live_get then shows it with "last_error" (an upstream 4xx/5xx reads
 * like "HTTP 404: No such site"; a rate limit is waited for as the provider asks, inside the quotas).
 * Returns what cs_live_get returns plus "fetched":true|false. */
char *cs_live_fetch(cs_handle *h, const char *request_json);

/* cs_live_fetch as a job, on a thread of its own: the download never holds the caller (the app's one core worker), and several
 * run at once. Poll cs_job_progress: when "done", "result" is what cs_live_fetch returns; a failed fetch is "failed" with
 * cs_live_fetch's error. Free it with cs_job_free. NULL on error (cs_last_error(h)): "not_configured" without "live". */
cs_job *cs_live_fetch_start(cs_handle *h, const char *request_json);

/* request_json: {"source","place","params"?,"now"?}. The stored data for Home cards and map layers, expired or not:
 * {"source":{"id","title","provider","description","attribution"},"place":{"key","name","lat","lon"},
 *  "fetched_at","valid_until","age":"2 hours old","age_seconds","expired":bool,"not_covered_after":null|"<date>",
 *  "last_error":null|{"code","message","at"},"truncated"?:true (a paged result was cut at the definition's page cap),
 *  "missing_requests"?:n (repeated requests that failed and are missing),"params"?:{...} (the values it was fetched with),
 *  "items":[{"address":"live:<source>/<place-key>/<item-key>","label","time"?,"fields":{"<label>":"<value with unit>"},
 *            "point"?:{"lat","lon"},"area"?:<GeoJSON geometry>,"app"?:{"<name>":<value>}}]}
 * ("app": the values the definition names for the app alone, as the response has them: an alert's message type, references and
 * VTEC. The live_data tool never includes them. An item with a distance field also has "distances":{"<field label>":
 * {"km":n,"inside":bool}}: the same distance as a number (km 0 and inside true when the place is inside the item's area), also
 * for the app alone, so it never reads "inside the area" out of the field's text.)
 * Times are ISO 8601 in the place's local offset (the zone comes from the response, else from an offline lookup of the
 * place's position; daylight saving is applied). Items that have ended are left out. This is the same data the live_data tool gives the model, from the same code. "not_found" when nothing
 * was ever downloaded for that source and place. */
char *cs_live_get(cs_handle *h, const char *request_json);

/* For writing a connector (the future in-app builder, and `cs live-check` / `cs live-preview`). No handle: nothing is
 * opened, stored or counted against a quota. request_json:
 *   {"definition": <the source definition as a JSON object, or its text>,
 *    "place"?: {"lat","lon","name"?,"state"?,"state_name"?,"county"?,"county_fips"?,"country"?,"country_name"?},
 *    "params"?: {"<name>": value}, "api_key"?: "...", "secrets"?: {"<alias>": "..."}, "now"?: "<ISO 8601 with offset>",
 *    "check_only"?: false, "raw_chars"?: 12000, "max_items"?: 20}
 * With "check_only": parses and validates only (no network, no place needed) and returns
 *   {"valid":true,"source":{"id","title","provider","format","refresh_minutes","needs_key","needs_login","params","items"},
 *    "requests":[{"step","method","url"}],"warnings":["..."]}.
 * Otherwise downloads once (every step and page; the definition's own timeout and size limit apply) and returns
 *   {"valid":true,"source":{...},"place":{...},"params":{...},"requests":[{"step","method","url"(secrets removed),"status","bytes","ms"}],
 *    "truncated":bool,"missing_requests"?:n,"raw":<the response tree, long lists and text cut so it can be read>,
 *    "paths":["features  (list of 25)","features[0].properties.name = \"...\"", ...],   (paths in the mapping's syntax)
 *    "zone","valid_until","not_covered_after"?,"item_count":n,"items":[<as cs_live_get items, without address>],
 *    "mapping_error"?:{"code","message"},"warnings":[...]}
 * A definition the mapping cannot read still returns the raw tree, with "mapping_error". An invalid definition is
 * "bad_json" with every problem in the message, each naming its field (items[0].fields[2].time.in: ...); a failed
 * download is "fetch_failed"/"bad_response"/"key_missing" as cs_live_fetch. NULL on error: cs_last_error(NULL). */
char *cs_live_preview(const char *request_json);

/* --- the map: search, route, guidance (cache_places::map, cache_navigate::map) ---
 * The Maps tab's own calls, direct (no model in the loop). They need the "places" and "routing" sections of the cs_open config
 * (not_configured otherwise). Distances are metres, durations seconds, bearings degrees clockwise from north. A request with a
 * key the call does not know is bad_json.
 *
 * cs_map_search: {"query": "...", "near"?: {"lat","lon"}, "limit"?: 10 (1-30), "meaning"?: true, "query_vector"?: {"model","vector":[...]}, "map_items"?: false}
 *   One search box. The query is read as: coordinates (decimal, degrees and decimal minutes, degrees-minutes-seconds, UTM, USNG/MGRS, Plus Codes; a short Plus
 *   Code is completed from "near"), else a place name, a category ("pharmacy", "gas"), or a meaning ("somewhere to get water").
 *   A town named in the query anchors it ("pharmacy near Burley" ranks from Burley). "near" is the map centre or the GPS fix
 *   (default: the fix from cs_set_location); every result reports its distance and direction from it. "meaning" runs the
 *   vector step when the pack has vectors (places_pack embed) and a vector of the pack's model is given as "query_vector" or
 *   the handle has a query embedder; otherwise it is skipped and "meaning" in the answer says why. With a "regions" section
 *   the places tiles around "near" are fetched and merged first when the network may be used (waiting up to 3 s).
 *   Returns {"query","near","interpreted":{"kind":"coordinates"|"text"|"empty","anchor"?,"categories"?},
 *     "meaning":"used"|"off"|"no_embedder"|"no_vectors"|"model_mismatch","results":[...],
 *     "places":{"installed","covers","pending"},"warning_code"?,"warning"?}. "places" (a text search): "installed" is any
 *     places data on the phone, "covers" a tile or pack there holds "near", "pending" the tiles still on their way.
 *     "warning_code" is "no_places" (nothing installed, nothing could be fetched), "not_here" (nothing here holds "near",
 *     nothing could be fetched) or "fetching" (a tile for the area is still arriving), absent otherwise; "warning" is the
 *     older free text ("no places data is installed"). A result is
 *     {"id","type":"place"|"town"|"address"|"category"|"coordinates","name","kind","category","address","lat","lon","distance_m",
 *      "direction","bearing_deg","matched":"name"|"category"|"meaning"|"coordinates","score", and when known "phone","hours",
 *      "website","summary","wikipedia_title","wikidata_id"; when "hours" is a plain weekly pattern (no holidays, sun events,
 *      months or comments) also "hours_week" ([Mon..Sun], each day the open ranges that start that day as [start,end] minutes from
 *      its midnight; end > 1440 runs past midnight), and with it "timezone" (IANA) and "utc_offset_min" (now) when the zone of the
 *      position is known}; "kind" is the text for the card ("Drinking water tap"), "kind_id"
 *      and "kind_label" (after "kind", when the pack has kinds) are the stable id (drinking_water, picnic_shelter, town) and the
 *      label, and "unnamed":true marks a place that has no name (its "name" is then its kind label); a coordinates result also has "formats" (decimal, dms, ddm, utm, usng,
 *      plus_code), "format" and "precision_m"; a category result has no position (its nearest places follow it). "id" is what
 *      cs_map_route takes as an end: "place:<id>", "town:<id>", "addr:<uid>/<number>", "loc:<lat>,<lon>", "kind:<id>".
 *      An address result (a query that starts with a house number) has "type":"address","kind":"Address","kind_id":"address",
 *      "name" ("350 N State St"), "address" ("350 N State St, Salt Lake City, UT"), and "approximate":true when the number
 *      was placed between its neighbours rather than found. A kind of place matched by meaning is a category row with
 *      "id":"kind:<kind id>","matched":"meaning" and "category" (its category or null), followed by its nearest places; as a
 *      route end "kind:<id>" is the nearest place of that kind to the GPS fix.
 *   Interactive Maps sets "map_items": true. Personal rows can appear without an installed region. They carry "source":"mine",
 *   "ref" ("entry:<id>" or "item:<list id>/<ord>"), "detail" (notebook or layer), "hidden", optional "pin_color" and
 *   "bbox" ([south, west, north, east] for shapes), and type "entry", "repeater", "layer_pin", "line" or "area".
 *   A street without a house number has type "street" with its centre and "bbox". Route to these rows by "lat","lon","name".
 *
 * cs_map_route: {"from"?, "to", "via"?: [...], "mode"?: "drive"|"walk"|"bike"|"offroad_foot"|"offroad_vehicle", "land_access"?: "strict"|"pragmatic"|"emergency",
 *   "alternatives"?: 0-3 (default 2), "drive_choice"?: bool (default false), "base_route_id"?: string}
 *   An end is {"id"?, "lat"?, "lon"?, "name"?} (a result's id brings the place's own category) or a string (an id, coordinates,
 *   a saved place, a place name). No "from" is the last GPS fix. The complete route, built by the same code as the navigate
 *   tool: {"ok":true,"route_id","mode","land_access","routing":"road"|"offroad","from","via","to","distance_m","duration_s",
 *   "totals":{distance_m,duration_s,road_m,offroad_m,ascent_m,descent_m},"geometry":"<polyline6>","point_count",
 *   "segments":[{"kind":"road"|"offroad"|"follow","travel","start_index","end_index","distance_m"}],
 *   "maneuvers":[{"index","kind","type","instruction","street_names","distance_m","duration_s","lat","lon","begin_index",
 *     "end_index","bearing_deg","cardinal","travel", and for off-road legs "grade_class","elev_gain_m","elev_loss_m",
 *     "terrain","follow"}],"major_roads","warnings":[{"code":"offroad_unavailable",...}],"alternatives":[<route objects>]}.
 *   ALL maneuvers are returned. Indices point into the decoded geometry. Alternatives are Valhalla's, for a plain road route.
 *   A route that cannot be made is {"ok":false,"route_id","mode","from","to","errors":[{"code","message"}]} with code no_route,
 *   too_far, out_of_coverage, route_too_long, upstream_timeout or internal, or not_set_up for an off-road mode where no
 *   off-road data covers both ends. Ordinary routes and their alternatives are kept for cs_map_progress.
 *   "drive_choice":true uses installed data and seeks alternatives only to the next via point or the destination. It
 *   accepts "base_route_id" only in this mode. The ID names the active route in this handle. The requested via points
 *   must match the unvisited stops in order, and the destination must match. Every choice reuses that route's later
 *   legs. A missing or unsuitable base returns {"ok":false,"errors":[{"code":"no_choice","message":...}],...}.
 *   Choice snapshots use no progress-store entries. Follow one by sending its full snapshot with a fresh route_id to
 *   cs_map_progress. Keep the returned base_route_id in a multi-leg choice snapshot so its native legs can be inherited.
 *
 * cs_map_progress: {"route_id" | "route": <a route object>, "lat","lon","accuracy_m"?,"now"?,"reset"?,"off_route_m"?: 50,
 *   "off_route_fixes"?: 3,"arrive_m"?: 25}
 *   Where a GPS fix is on a route from cs_map_route (found by route_id; after a restart send the route object as "route"
 *   and it is loaded again). Fixes are matched near the last match first, so a route that passes itself is not confused.
 *   Returns {"route_id","fix","matched":{lat,lon,distance_along_m,offset_m,segment,route_bearing_deg},"on_route","off_route",
 *   "off_route_count","arrived","stops_reached","progress","remaining":{distance_m,duration_s,eta?},"total","current","next","then","leg"}.
 *   "off_route" is true once the fix has been more than off_route_m from the route (or the GPS accuracy if larger; twice
 *   as much on an off-road leg) for off_route_fixes fixes in a row: the app then calls cs_map_route from the fix. "current",
 *   "next" and "then" are maneuvers: {index,kind,type,instruction,street_names,travel,lat,lon,distance_m,length_m,cardinal,bearing_deg}
 *   (and follow, elev_gain_m, elev_loss_m, grade_class for off-road ones); "next" is the coming maneuver with the distance to
 *   it, "then" the one after (its distance is from "next"), "leg" (off-road only) the bearing, distance and climb to the
 *   next point: {kind,target:{lat,lon},bearing_deg,cardinal,distance_m,climb_m,descent_m,grade_class,travel}. "now" (ISO 8601) adds "eta". Free the result with cs_free_string. */
char *cs_map_search(cs_handle *h, const char *request_json);

/* The places changed (a region's places merged or removed, a pack copied in): args_json NULL or {"packs"?: ["..."]}.
 * "packs" replaces the single-region packs of the "places" section when given; either way the next search checks the
 * merged database (its CURRENT and its data) and every pack file again. Returns {"ok":true,"packs":n,"merged":bool}
 * ("packs": the single-region packs found, "merged": a merged database is open). Cheap, and safe to call often.
 * not_configured without a "places" section; bad_json for another key or a "packs" that is not a list of paths. */
char *cs_places_refresh(cs_handle *h, const char *args_json);
char *cs_map_route(cs_handle *h, const char *request_json);
/* Runs a drive_choice request on a short-lived router, independently of map progress.
 * Poll the route in the job's result. Freeing the job discards its result without waiting for the router.
 * NULL on error, including busy until the preceding probe has released its router. */
cs_job *cs_map_choice_start(cs_handle *h, const char *request_json);
char *cs_map_progress(cs_handle *h, const char *request_json);
/* cs_map_voice_notes: {"route": <a route object, as cs_map_route returns it>, "options": {"depart_epoch_s": <Unix seconds>, "travel"?:
 *   "drive"|"bike"|"walk"|"offroad_drive"|"offroad_foot", "hidden_place_ids"?: ["place:..."]}}
 *   The place worth naming at each turn and at the arrival, for the voice ("after the Shell, turn left"). Reads the places data of
 *   the "places" section (not_configured without it); an off-road route gets no notes. Returns {"version": 1, "notes": [{"id",
 *   "kind": "turn_landmark"|"arrival_landmark", "maneuver_index", "priority", "from_m", "to_m" (metres along the route between
 *   which the note may be used), "phrase" ("the Shell"), "relation": "after"|"at"|"before"|"past", "side": "left"|"right"|null,
 *   "daylight", "place": {"id","name","kind_id","brand","lat","lon"}}]}. At most one turn landmark per maneuver and one
 *   arrival landmark per route; none when nothing qualifies. Free the result with cs_free_string. */
char *cs_map_voice_notes(cs_handle *h, const char *request_json);

/* cs_map_release_router: lets go of the road router and its tile cache once guidance has ended and no route is on screen; the next
 * route opens it again (a route still running keeps its own). Answers {"released": true|false}. */
char *cs_map_release_router(cs_handle *h);

/* --- videos (PeerTube; logic in the cache_video crate) ---
 *
 * A generic PeerTube connector over PeerTube's official REST API only (no scraping): any instance, added by address.
 * All fail with "not_configured" when the cs_open config has no "video" section. Requests are JSON objects; unknown
 * fields are "bad_json". Every network request has the User-Agent "Cache/<version>". An instance must be https (http is
 * accepted only for 127.0.0.1/localhost). Access tokens are never stored by the core: the app keeps them in its secure
 * storage and passes "token" (the access token) in each request that needs a login; cs_video_login and
 * cs_video_refresh return the tokens to the caller. An instance is named by its "id" (its host, with ":" as "_" for a
 * port) or by its address. Network trouble is "fetch_failed", an instance rate limit "quota", 401/403 "auth_failed"
 * (two-factor: "otp_required"), a missing video/instance/channel "not_found".
 * A video is named by its uuid, short uuid or numeric id. Lists take "start" (default 0) and "count" (default 20, max 100).
 *
 * Shapes used below:
 *   <channel> = {"name","display_name","handle","host","avatar":null|url}      ("handle" is what cs_video_list takes)
 *   <video>   = {"uuid","short_uuid","id","title","duration_s","published_at","views","channel":<channel>,
 *                "thumbnail":null|url,"nsfw","is_live","downloaded":bool}
 *   <manifest> = {"version":1,"instance","instance_url","id","uuid","short_uuid","title","description","channel":<channel>,
 *                "duration_s","published_at","kind":"video"|"audio","resolution":"480"|"audio","resolution_label",
 *                "source":"web"|"hls"|"hls+audio","size","sha256","checksum_verified":null|"playlist","file",
 *                "thumbnail":null|name,"captions":[{"language","label","automatic","file"}],
 *                "missing_captions":[{"language","label","automatic"}] (captions the instance has that did not save),"warnings":[...],
 *                "downloaded_at", and, added when listed: "dir","path","thumbnail_path","captions"[i]."path"} */

/* {"instances":[{"id","url","name","version","added_at"}]} */
char *cs_video_instances(cs_handle *h);

/* request_json: {"url":"stream.example.org"} (https:// optional; anything after the host is ignored). Reads
 * GET /api/v1/config to confirm it is PeerTube and to take its display name. Returns the instance record
 * {"id","url","name","version","added_at"}; adding one that is there refreshes its name and version. */
char *cs_video_instance_add(cs_handle *h, const char *request_json);

/* request_json: {"instance":"<id|address>","delete_downloads"?:false}. Its downloaded videos are kept (they play
 * without it) unless delete_downloads is true. {"removed":"<id>","downloads_deleted":bool} */
char *cs_video_instance_remove(cs_handle *h, const char *request_json);

/* Login with PeerTube's OAuth password flow (GET /api/v1/oauth-clients/local, then POST /api/v1/users/token).
 * request_json: {"instance","username","password","otp"?}. Returns {"instance","token_type","access_token",
 * "refresh_token","expires_in","refresh_token_expires_in"}; the caller stores them. The password is used for this
 * call only and is never in an error message. Wrong credentials: "auth_failed"; "otp_required" when the account
 * has two-factor login and "otp" was not given.
 * External sign-in (an auth plugin such as OpenID Connect): {"instance","username","external_auth_token"} in place of the
 * password, with the one-time externalAuthToken and username the site's /login page receives when the plugin's auth page
 * (cs_video_auth_methods) finishes; traded with grant_type=password and externalAuthToken (PeerTube's documented flow).
 * The token lives 5 minutes and is used once: an expired or used one is "auth_failed". */
char *cs_video_login(cs_handle *h, const char *request_json);

/* request_json: {"instance"}. How the site lets people sign in, from its public GET /api/v1/config:
 * {"instance","password":bool,"external":[{"name","version","auth_name","display_name","url"}],"return_prefix"}.
 * "external" is plugin.registeredExternalAuths, each with its auth page /plugins/<name>/<version>/auth/<authName> (as the
 * site's web client builds it) and the site's own authDisplayName; "password" is false only when the site sends its users
 * straight to its single external method (client.menu.login.redirectOnSingleExternalAuth with exactly one), as its own
 * login page does; "return_prefix" is the site's /login page, where a finished external sign-in comes back with
 * ?externalAuthToken=...&username=... (or ?externalAuthError=true). */
char *cs_video_auth_methods(cs_handle *h, const char *request_json);

/* request_json: {"instance","refresh_token"}. Same answer as cs_video_login (the refresh token changes too). */
char *cs_video_refresh(cs_handle *h, const char *request_json);

/* request_json: {"instance","token"}. GET /api/v1/users/me: {"instance","username","display_name","role"}. */
char *cs_video_me(cs_handle *h, const char *request_json);

/* request_json: {"instance","search"?:"text","start"?,"count"?,"token"?}. Channels of the instance (newest first), or the
 * ones matching "search" (the instance's own, searchTarget=local).
 * {"instance","total","start","channels":[<channel> plus {"description","followers"}]} */
char *cs_video_channels(cs_handle *h, const char *request_json);

/* request_json: {"instance","channel"?:"<handle>","start"?,"count"?,"sort"?:"-publishedAt","token"?}. The instance's
 * latest videos, or a channel's. {"instance","total","start","videos":[<video>]} */
char *cs_video_list(cs_handle *h, const char *request_json);

/* request_json: {"instance","query","start"?,"count"?,"sort"?:"-match","token"?}. Search the instance's own videos.
 * Same answer as cs_video_list. */
char *cs_video_search(cs_handle *h, const char *request_json);

/* request_json: {"instance","video","token"?}. The video page:
 * {"instance","uuid","short_uuid","id","title","description","duration_s","published_at","views","privacy","is_live",
 *  "nsfw","tags","channel":<channel>,"thumbnail","preview","download_enabled":bool,
 *  "captions":[{"language","label","automatic","url"}],
 *  "options":[{"key","label","kind":"video"|"audio","size":null|bytes,"source":"web"|"hls"|"hls+audio"}],
 *  "stream":{"hls":null|url,"mp4":null|url,"needs_auth":bool,"qualities":[{"key":"720","label","url","format":"mp4"|"hls"}],
 *            "qualities_expire":null|"<ISO time>"},
 *  "downloaded":null|{"kind","resolution","size","downloaded_at"}}
 * "qualities" are the stream's resolutions with sound, high to low: the web video MP4, else the HLS file's own playlist of
 * that resolution when the instance gives one, else the HLS playlist's fragmented MP4. A video whose files need a token
 * (needs_auth) has them only when "token" is given: the core asks POST /api/v1/videos/{id}/token for PeerTube's file token
 * and adds videoFileToken (and reinjectVideoFileToken for a playlist) to each address; "qualities_expire" is when that file
 * token expires (ask cs_video_get again after it). Without a token such a video has none.
 * "options" are the download choices, resolutions high to low then "audio" (audio only, only when the instance has an
 * audio-only file), with the size to show before downloading. For one resolution the file is chosen like this: a web-video
 * MP4 if there is one; else the HLS playlist's fragmented MP4 (a downloadable file) when it has sound; else, on
 * instances that keep audio in its own file, the video-only HLS file joined with the audio-only file by the instance's
 * /download/videos/generate endpoint ("hls+audio": that download cannot be resumed). "download_enabled" false means the
 * video can only be streamed: a video_download job refuses it. */
char *cs_video_get(cs_handle *h, const char *request_json);

/* Downloaded videos, newest first: {"downloads":[<manifest>],"total_bytes"} (works without any network or instance).
 * With an indexes_dir in the cs_open config, a downloaded video that has caption files also has
 * "captions_index":{"source_id":"<instance>/<video uuid>","kind":"captions","files":N,"built":bool,"needs_build":bool}:
 * the source id the index_source job takes, and whether a snapshot of its captions is published. */
char *cs_video_downloads(cs_handle *h);

/* request_json: {"instance","video"}. Deletes the downloaded video's files (and a half-finished download of it).
 * {"deleted":"<uuid>","instance","freed_bytes"}, or "not_found". */
char *cs_video_delete(cs_handle *h, const char *request_json);

/* request_json: {"instance","video","token"?}. Fetches again only the caption files a downloaded video is missing (a caption
 * that failed to save is a "caption <lang> not saved: ..." warning in its manifest); the video file is not fetched. The
 * manifest is rewritten with the captions it now has, the warnings of the ones that saved dropped and a new warning for one
 * that failed again. Answers the <manifest> as cs_video_downloads lists it, or "not_found" when it is not downloaded. */
char *cs_video_captions_fetch(cs_handle *h, const char *request_json);

/* Citations: where to open a video at a time. request_json: {"video":"<link|uuid|short uuid>","instance"?:"<id|address>",
 * "offset_s"?:12.5,"token"?}. "video" may be a PeerTube link (/w/<id>, /videos/watch/<id>, /videos/embed/<id>; a start= or t=
 * in it such as 1m30s is the offset when offset_s is absent; the link's host is the instance, even one that was never
 * added); a bare id looks in the downloads of every instance, then asks "instance" or each added instance in turn.
 * A downloaded video is answered from disk with no network:
 *   {"kind":"local","instance","uuid","title","media":"video"|"audio","path","offset_s","duration_s","resolution",
 *    "captions":[{"language","label","path"}],"thumbnail_path"}
 * otherwise the instance is asked and the answer is a stream:
 *   {"kind":"stream","instance","uuid","title","url","format":"hls"|"mp4","offset_s","duration_s","needs_auth","thumbnail"}
 * "url" is the HLS master playlist when the instance has HLS, else an MP4 file (the highest resolution up to 720 with
 * sound). For a video that needs a login a short-lived file token is added to the URL (token required, else
 * "auth_failed"). offset_s is clamped to the duration. Live streams are "unsupported". */
char *cs_video_resolve(cs_handle *h, const char *request_json);

/* --- map layers (DESIGN-LAYERS.md) ---
 *
 * A layer is a definition file (data, never code). The core keeps the catalogue, serves tiles to the map on
 * 127.0.0.1 and downloads areas for offline use. Needs "layers" in the cs_open config ("not_configured" otherwise).
 * Returned strings are freed with cs_free_string. Errors: see cs_last_error. */

/* Every layer with its installed state:
 * {"layers":[{"definition":{...format 1...},"origin":"folder"|"catalogue"|"user","download_layer":"<id>",
 *             "downloadable":bool,"needs_connection":bool,
 *             "installed":{"downloaded":bool,"bytes":N (the layer's tile store),"areas":[{"id","name","layer","bbox","polygon",
 *                          "minzoom","maxzoom","version","tiles_requested","tiles_present","bytes" (of its cover, shared
 *                          tiles included),"created","source"}] (finished areas),
 *                          "partial":[{"area","name","tiles_total","version"}]},
 *             "update_available":bool,"latest_version":null|"..","viewed_cache_bytes":N,
 *             "health":{"state":"unknown"|"ok"|"degraded"|"unreachable","recent_requests","recent_failures",
 *                       "recent_timeouts","last_success_at","last_failure":null|{"at","message"}}}],
 *  "invalid":[{"file","id"?,"error"}],"online":bool,"viewed_cache":{"bytes","max_bytes"},"catalogue_urls":[".."]}
 * hillshade and contours list the elevation layer's installed areas ("download_layer"). */
char *cs_layers_list(cs_handle *h);

/* Fetch every catalogue in "catalogue_urls" (valid definitions are stored and merged with the starter ones, a later
 * catalogue wins by id; invalid ones are reported) and each layer's update.check_url ({"version":".."}). Needs a
 * connection ("offline"); fails with "fetch_failed" only if no catalogue could be fetched. Returns
 * {"catalogues":[{"url","layers":N,"invalid":[...]}|{"url","error":{"code","message"}}],"updates":{"<id>":"<version>"|{"error"}}}. */
char *cs_layers_refresh(cs_handle *h);

/* cs_layers_refresh as a job, on a thread of its own: the catalogue's network wait never holds the caller (the app's one core
 * worker). Poll cs_job_progress: when "done", "result" is what cs_layers_refresh returns; a failed refresh is "failed" with
 * cs_layers_refresh's error. The handle's catalogue is updated when it is done. Free it with cs_job_free. NULL on error
 * (cs_last_error(h)): "not_configured" without "layers". */
cs_job *cs_layers_refresh_start(cs_handle *h);

/* Add or edit a user definition (the Advanced section): the JSON of one definition, validated ("bad_json" lists every
 * problem). A user definition overrides one with the same id. Returns {"id","saved":true}. */
char *cs_layers_save(cs_handle *h, const char *definition_json);

/* Remove a user definition ("not_found" for ids from folders or the catalogue). Returns {"id","removed":true}. */
char *cs_layers_remove(cs_handle *h, const char *id);

/* Start the local tile server (once per handle; later calls return the same port) and optionally set whether the
 * engine may use the network: options_json NULL or {"online"?:bool,"definitions"?:bool}. Returns
 * {"port":N,"base_url":"http://127.0.0.1:N","tilejson":"http://127.0.0.1:N/layers/{id}/tilejson.json","online":bool}.
 * With definitions:true, "layers" contains definition and style metadata without reading installed areas or byte totals.
 * The server is the one place the map reads tiles from: GET /layers/{id}/{z}/{x}/{y} answers, in order, from tiles
 * downloaded for offline use, from the cache of tiles viewed before, then (online, if the definition allows) from the
 * source, which is cached. 200 with the tile (header X-Cache-Status: downloaded|cache|network|generated); 204 where
 * the source has no tile; 404 with X-Cache-Status: miss when it is not on the device and there is no connection;
 * 503 "needs a connection" (X-Cache-Status: needs-connection) for an online-only layer; JSON {"code","message"}
 * errors otherwise. GET /layers/{id}/tilejson.json is a TileJSON 3.0 (tiles, minzoom, maxzoom, bounds, attribution,
 * "type": vector|raster|raster-dem, "encoding":"terrarium" and "tileSize" for elevation, vector_layers, style_hints).
 * Vector tiles are sent uncompressed. The server stops when the handle is closed. */
char *cs_layers_server(cs_handle *h, const char *options_json);

/* The dry run of a download. request_json: {"layer","area"?:"<id>","name"?,"bbox":[w,s,e,n] | "polygon":[[lon,lat],..] or [[[lon,lat],..],..] (rings, even-odd),
 * "minzoom"?,"maxzoom"?,"update"?:bool}. Downloaded tiles are kept once per layer in one merged store, so the plan counts
 * only the tiles NOT already on the device. Returns {"layer","download_layer","area","mode":"new"|"extend"|"resume"|"update",
 * "tiles" (the area's cover),"tiles_to_download","tiles_already","already_bytes","tiles_present"?,"per_zoom",
 * "minzoom","maxzoom","estimated_bytes" (of the tiles to download),"estimate_method":"directory"|"sample of N tiles"|"none",
 * "limits":{...},"free_bytes","version","exists","resumable","ok_to_start":bool,
 * "problems":[{"code":"limit_exceeded"|"no_space","message"}]}. The layer's limits apply to the tiles to download.
 * Online-only layers fail with "offline"; the size needs a connection. An area id already used for another shape or
 * zoom range fails with "bad_json". */
char *cs_layers_plan(cs_handle *h, const char *request_json);

/* Delete a downloaded area ({"layer","area"}): only the tiles no other area covers are removed. Or all of a layer's areas,
 * unfinished downloads and tiles ({"layer"}). Returns {"layer","removed":["<area>",..],"tiles_removed","tiles_kept",
 * "freed_bytes","file_bytes_before","file_bytes_after"}. */
char *cs_layers_delete(cs_handle *h, const char *request_json);

/* Empty the viewed-tile cache of one layer, or of all layers (layer NULL). Returns {"cleared":N}. */
char *cs_layers_clear_cache(cs_handle *h, const char *layer);

/* One tile through the server's own path (for tests and headless use). Returns the bytes and sets *mime_out (free with
 * cs_free_string) and *len_out; an empty tile is a non-NULL pointer, length 0 and an empty MIME. NULL on error:
 * "not_found" (miss: not on the device, no connection), "offline" (online-only layer), others as above.
 * Free the bytes with cs_free_bytes. */
uint8_t *cs_layers_tile(cs_handle *h, const char *layer, int32_t z, int32_t x, int32_t y, char **mime_out, int64_t *len_out);

/* --- long jobs --- */

/* kind "index_zim":  {"zim_path","index_dir","heap_mb":200}
 * kind "index_library": {"library_path","index_dir","heap_mb":200}
 *   builds the device Tantivy index from the library's mapped text field.
 * Both also take "indexes_dir" (the folder of cs_open's "indexes_dir"; "index_dir" is then not needed and not used). The index
 *   is then built in <indexes_dir>/zim/<zim uuid>/.build/ (index_zim) or <indexes_dir>/library/<library_id[@version]>/.build/
 *   (index_library; the source id is cs_status's "source_id", so a library update with a new version is a new source and a new
 *   snapshot), resumable as before, and published as snapshots/<build-id>/ with manifest.json written last (kind, source_id,
 *   format, tantivy, tokenizer, core, created, files [path,size,sha256]) by one rename; .build is then removed. If a usable
 *   snapshot of that source is already there (or arrives while building, synced from a peer) the job builds nothing more and
 *   ends done. When done, "result":{"adopted":bool,"snapshot":"<build-id>","bytes"?}.
 * kind "index_seal": {"indexes_dir","kind":"zim"|"library","source_id","index_dir"?}
 *   moves an index from its old location (cs_open's "index_dir" of that source; "index_dir" here names it when no handle has
 *   the source) into a snapshot without copying or merging: its files are HARD-LINKED into .build/publish-<id>/, hashed,
 *   an empty .tantivy-meta.lock is added, manifest.json is written last and the folder is renamed to snap/<id>/. If hard
 *   links fail the files are renamed instead, but only when no handle has the index open; otherwise the job fails "busy"
 *   (try again later). If a usable snapshot of the source already exists (for example synced from a peer) nothing is sealed:
 *   done with "result":{"adopted":true,"snapshot"}. An old index that is not finished or is of another format fails
 *   "index_stale" (run index_zim / index_library with "indexes_dir" instead); none at all fails "index_missing". Progress
 *   "phase":"link"|"verify"|"manifest"|"publish"; cs_job_cancel is honoured until "publish". When done "result":
 *   {"adopted":false,"snapshot","files","bytes","method":"link"|"rename"}. A handle with "indexes_dir" uses the snapshot once it
 *   has verified it (until then the old index, as before), and after its first successful open from a sealed snapshot removes
 *   the old index's files from the old folder.
 * kind "update_library": {"library_path","snapshot_path","snapshot_manifest_path"}
 *   closes the library, applies a partial snapshot to a REAL COPY of its shard directory
 *   (<library_path>.cs-stage, beside it, no hard links), rewrites the copy's segments_manifest.json, swaps the copy
 *   in with two renames (library -> <library_path>.cs-old, copy -> library, then deletes .cs-old) and opens the
 *   library read-only (see DESIGN.md, Libraries / Updates). The library folder is not written to until the
 *   swap: a job that fails before it deletes the copy and leaves the library exactly as it was (the handles open
 *   it again); a library can no longer be left half-merged, so there is no replace-from-a-full-snapshot remedy
 *   for a failed update. snapshot_manifest_path is the library's snapshot
 *   manifest JSON that was sent to the server when the partial snapshot was requested; it must list exactly the
 *   segments in library_path/segments. The job finds the library through its (canonical) path, not through a
 *   handle: every handle that has it open sees it as "updating" and opens it again afterwards. The library is
 *   marked updating before cs_job_start returns. cs_job_start fails with "busy" if another update or an
 *   index_library job is using that library, "not_found" if a path does not exist and "bad_json" for a manifest
 *   that is not valid or does not match the library.
 *   Free space: before it closes the library or creates anything the job needs library size + snapshot file size
 *   + a margin of max(5% of the library size, 256 MiB) free on the library's file system (the staging copy, the
 *   unpacked snapshot and the old library exist side by side at the end). If not, the job fails at once with code
 *   "no_space", {"code","message","needed","available"} (bytes), and has changed nothing on disk.
 *   Progress is in steps (done/total, total 5): closed, snapshot unpacked and checked, staging copy updated
 *   (copied, snapshot applied, segments_manifest.json rewritten), swapped, library opened once at its final path
 *   (checked). cs_job_cancel is honoured only before the staging copy starts (the library is then reopened
 *   unchanged); after that the job runs to the end. A failed job leaves the library as it was and the handles
 *   open it again (or, if that does not open, list it in cs_status with its error). If the last open fails the
 *   swap is undone. Freeing a running update_library job waits for it to finish.
 *   The last step opens the library read-only once; that shard is handed to every handle that had the library
 *   open (no second open).
 *   Crash leftovers beside the library are put right when a library is opened (cs_open) and when an update
 *   starts: a <library_path>.cs-stage folder is always deleted; <library_path>.cs-old is deleted if the library
 *   is complete (segments_manifest.json lists at least one segment, every listed segment folder exists, and the
 *   library opens read-only), renamed back to the library if the library is missing, and, if the library is there
 *   but not complete, the library is deleted and .cs-old renamed back.
 * kind "library_manifest": {"library_path","out_path"}
 *   writes the library's snapshot manifest (JSON, the body of the server's partial snapshot request) to
 *   out_path, which must not be inside the library folder. Like update_library it closes the library in every
 *   handle (marked updating, search skips it, cs_read says busy), does the read-write load that computing the
 *   manifest needs, rewrites segments_manifest.json, reopens the library read-only once and hands that shard to
 *   the handles. Progress is in steps (done/total, total 5): closed, loaded and manifest computed, manifest
 *   written, segments_manifest.json rewritten, library reopened (checked). cs_job_cancel is honoured only
 *   before the read-write load. cs_job_start fails with "busy" if an update, another library_manifest or an
 *   index_library job is using that library, "not_found" if library_path or the folder of out_path does not
 *   exist and "bad_json" for empty paths or an out_path inside the library.
 * kind "unpack_library": {"snapshot_path","dir","settings"?}
 *   adds a library: unpacks a Qdrant shard snapshot, or a .cache-library archive (the same snapshot with
 *   cache-library.json added at its root; docs/LIBRARY-FORMAT.md), into the new folder "dir" (it must not exist, or be
 *   empty; its parent must exist), writes segments_manifest.json, takes cache-library.json out of the folder and checks
 *   the library: it opens read-only once, its points are counted and its settings worked out ("settings" given here
 *   win over the archive's; without either they are guessed). cs_job_start fails at once with "bad_json" (empty paths,
 *   "dir" not empty, bad settings), "not_found", "io" (not a tar archive) or "no_space" ({"needed","available"}: the
 *   snapshot size + max(5% of it, 256 MiB) must be free). Progress is bytes of the snapshot read. When done, the
 *   progress JSON carries "detail": {"segments":N,"docs":N,"settings":{...}|null (the settings used: given or the
 *   archive's),"settings_source":"given"|"archive"|null,"resolved":{...}|null (the settings in use, as cs_status shows
 *   them),"settings_error":null|{"code","message"} (no settings could be worked out: choose a settings file and run
 *   check_library),"whole_library_only":bool,"own_text_index":bool (its own BM25-scored text index on the mapped text
 *   field: with keyword_index "auto" no index_library job is needed)}. A job that fails or is cancelled removes "dir" again.
 * kind "check_library": {"library_path","settings"?}
 *   the same check on a library folder that is already unpacked (for example with a settings file chosen afterwards);
 *   "detail" as for unpack_library, without "settings_source". Writes nothing but a missing segments_manifest.json.
 * kind "library_template": {"out_path"}
 *   writes the blank library template: a tar file holding README.md, cache-library.json (format 1, a placeholder
 *   library_id, version 1, the bge-m3 embedding model) and blank-library.snapshot (an empty shard snapshot: one unnamed
 *   dense vector of 1024 dimensions, Cosine). Made in a hidden folder beside out_path and renamed into place. Progress
 *   in steps, total 3.
 * kind "own_library_sync": {"library_dir"}
 *   a person's own library (My books: "own": true in its cache-library.json and a folder name starting with "my-books")
 *   made to match its packs on this device: sync conflict copies in it are removed, then, unless this device rebuilt it
 *   before (.local/own-shard.json) and its copies.jsonl, documents.tsv and shard hold exactly the packs, a new shard is
 *   made from the packs' own vectors and the lists from the packs, swapped in by the Add PDF commit journal (all or
 *   nothing); the device keyword index is removed for index_library to build again. Any other library is left alone.
 *   "detail": {"own","rebuilt","reason","books","points","conflicts_removed":[paths],"unreadable":[...]}. busy while an
 *   Add PDF or an update writes the library. See src/ownlib.rs.
 * kind "zim_pdfs": {"zim_path"}
 *   the list cs_zim_pdfs gives, made on the job's thread (the ZIM is opened by path; "zim_name" is its metadata Name, else the
 *   file name). Progress is directory entries looked at, of all; when done the progress JSON adds "result" (the list).
 *   Cancellable. The ZIM's list never changes (a ZIM file never does): the app keeps it per uuid and lists a ZIM once.
 * kind "pdfindex_finish": {"indexes_dir","zim_uuid"}
 *   publishes the PDF index build of a ZIM: merges .build/ to one segment, moves its files into
 *   .build/publish-<build-id>/ (hashing them with sha256 as they are read), writes manifest.json there last (kind "zim-pdf", source_id, format, tantivy, tokenizer, chunker,
 *   core, created, zim_uuid, zim_name, pdfs, pieces, skipped, files [path,size,sha256]; the files are MOVED, not copied, and
 *   include pdfs.tsv: path, size, sha256, pieces, status "added"|"skipped:<reason>" per PDF), renames the folder to
 *   snap/<build-id>/ in one step and removes .build. cs_job_start fails with "not_found" (no build) or "busy" (a session or
 *   another finish has it). The progress JSON adds "phase":"merge"|"manifest"|"publish" (done/total count within the phase);
 *   cs_job_cancel is honoured until "publish" (the build is kept and resumes); when done it adds
 *   "result":{"pdfs","pieces","skipped","bytes","snapshot":"<build-id>"}.
 * kind "index_source": {"indexes_dir","kind":"captions"|"zim-captions"|"zim-epub","source_id","previous"?:{"zim_uuid"}}
 *   builds a keyword index of a source and publishes it as a snapshot (see "Caption and EPUB indexes"). The core does the
 *   whole build. source_id: "<instance>/<video uuid>" for captions (a video saved on the device; its folder is found through
 *   the "video" section of the handles' config), the ZIM's uuid for the others (found through the ZIMs the handles have
 *   open). cs_job_start fails with "bad_json" (bad parameters), "not_found" (no such saved video, or no such ZIM open) or
 *   "busy" (another job builds it). The progress JSON has "phase":"read"|"index"|"merge"|"manifest"|"publish" (done/total
 *   count within the phase; "read" counts the source's items: caption files, caption entries, EPUBs). The build is resumable
 *   (.build/, a commit every 20 items or 30 s) and cs_job_cancel is honoured until "publish"; the work done is kept. A source
 *   that already has a usable snapshot (or gets one from sync while this runs) is not built: the job ends done with that
 *   snapshot. When done it adds "result":{"items","pieces","skipped","bytes","snapshot":"<build-id>","resumed":N (items
 *   found done from an earlier run),"reused":N (EPUBs copied from "previous")}. A caption file or EPUB that cannot be read, or
 *   has no text, is recorded as skipped and does not fail the job. "previous" (zim-epub only) is the uuid of an older
 *   edition of the ZIM: its snapshot, if usable and of the same ZIM Name, supplies the pieces of EPUBs with an unchanged
 *   sha256 (no extraction). Optional "video_dir" and "zim_path" override where the source is looked for.
 * kind "video_download": {"dir","instance","video","choice"?:"lowest","token"?}
 *   downloads one video for offline use. "dir" is the "video" folder of the cs_open config; "choice" is "audio",
 *   "lowest", "highest" or a resolution from cs_video_get's options (a resolution the video lacks gives the nearest one
 *   below it, else above); "token" is the access token for videos that need a login. cs_job_start fails at once with
 *   "bad_json" or "not_found" (unknown instance). On the job's thread it reads the video's details from the instance,
 *   refuses a live stream and a video with download_enabled false ("unsupported", nothing is downloaded), picks the file (see
 *   cs_video_get), then checks free space: file size + 16 MiB must fit ("no_space" with "needed" and "available",
 *   nothing downloaded). The file goes to <dir>/downloads/<instance>/<uuid>/video.part and is resumed with HTTP Range
 *   from what is there: a cancelled or failed job keeps it and a new job for the same file continues; network trouble
 *   is retried 3 times (1 s, 2 s, 4 s) before the job fails ("fetch_failed"). At most 2 downloads per instance and 4 in
 *   all run at once; the others wait ("running", done 0). The finished file's size must equal the size the instance gave
 *   and, when the instance publishes a checksum for it (HLS playlists' segments-sha256 list), its sha256 must match
 *   ("damaged": the file is deleted); the manifest always records the sha256 computed. Then the thumbnail and the
 *   captions (VTT) are saved and manifest.json is written last. A new download of a video replaces the earlier one.
 *   Progress: done/total in bytes of the video file (total 0 until known). Cancel keeps the partial file.
 * kind "layer_download": {"layers":<the "layers" section of the cs_open config>, "layer", "area"?, "name"?,
 *                         "bbox"|"polygon", "minzoom"?, "maxzoom"?, "update"?, "start_paused"?}   (see cs_layers_plan)
 *   downloads a layer for an area (a box or a polygon) and a zoom range into the layer's ONE merged tile store
 *   (<dir>/store/<layer>.sqlite): only tiles not already stored are fetched, so overlapping areas share tiles; the tile
 *   server serves them at once. cs_job_start fails at once with "not_found" (no such layer), "offline" (an online-only
 *   layer), "bad_json" (bad area, or an area id used for another shape) or "busy" (the same area is already being
 *   downloaded). The job checks the layer's limits (max_tiles_per_download, max_bytes_per_download, applied to the tiles
 *   to fetch; the bytes limit is also enforced on what is written) and the free disk space first and fails with
 *   "limit_exceeded" or "no_space" (with "needed" and "available") before downloading anything. Progress is tiles done
 *   over tiles to fetch, "detail":{"bytes"}. Tiles are fetched with the layer's max_parallel and the app User-Agent
 *   "Cache/<version>", retried with backoff. cs_job_cancel stops at the next batch; the area stays "partial" with its tiles
 *   in the store, and starting the same request again fetches only what is missing. "update":true re-fetches the area's
 *   tiles that are older than the layer's version into a staging table and swaps them in, with the new version, in one
 *   transaction when complete; until then the old tiles keep serving.
 *   "start_paused":true holds the worker before planning until cs_job_set with {"paused":false} or cancellation.
 * kind "layer_delete": {"layers":<the "layers" section of the cs_open config>, "layer", "area"}
 *   performs cs_layers_delete for one area on a background thread. The same answer is in the job's "result".
 * Resumes from the last checkpoint if index_dir holds an unfinished build. The index format version and the
 * tokenizer (from the ZIM or library language; English stemmer by default) are recorded in index_dir. */
cs_job *cs_job_start(const char *kind, const char *params_json);

/* {"state":"running"|"done"|"cancelled"|"failed","done":N,"total":N,"error":null|{"code","message"},
 *  "duty":{"work_ms","idle_ms","threads"},"effective":{"work_ms","idle_ms","threads"},"auto":bool,"paused":bool}
 * layer_download jobs add "detail":{"bytes":N} (bytes written so far). "duty" is what the app set, "effective" adds the
 * job's own back-off (see "Job pacing" below); "threads" is null when the job chooses its own. A job that reports "phase"
 * also has "phases":["read","index",...]: every phase it has entered, in order, so a poller that missed a short one still
 * sees it. */
char *cs_job_progress(cs_job *j);

/* --- Job pacing (duty) ---
 * Background work stays gentle on a phone. Every cs_job_start may carry "duty":{"work_ms","idle_ms","threads"?}: the job
 * idles idle_ms after each work_ms of work (checked between items: articles, points, files, batches), and "threads" caps the
 * Tantivy writer threads of an index build (default up to 4, by the cores). Fields left out keep the kind's default.
 * The default of the index kinds (index_zim, index_library, index_seal, index_source, pdfindex_finish) is gentle: work_ms 200, idle_ms 200,
 * threads 1 (duty.rs). The default of every other kind is unthrottled. "duty":{"work_ms":0} means
 * unthrottled (no idle). Job threads also lower their OS priority (Linux and Android: nice 10 on the thread; other platforms
 * leave it unchanged). "threads" is read when the build opens its writer, so cs_job_set cannot change it for a running job.
 * Self back-off ("auto", on by default, only while work_ms > 0): the job keeps a baseline of its time per item (the first 16
 * items); when recent items take more than twice the baseline for a sustained stretch (thermal throttling) it adds idle time on
 * top of idle_ms (doubling, up to 4000 ms added) and gives it back as times recover. It can only make the job slower than the
 * app's duty, never faster. */

/* Change a running job: {"work_ms"?,"idle_ms"?,"threads"?,"paused"?:bool,"auto"?:bool}. What is left out stays. Takes effect at
 * the job's next pace point; "paused":true blocks the job there (without holding any lock) until "paused":false; cancel and
 * cs_job_free still end a paused or idling job promptly. Every call resets the idle the back-off added, so the newest setting
 * always wins; "auto":false switches the back-off off, "auto":true on again. Returns {"duty","effective","auto","paused"} (as
 * in the progress JSON), or NULL with "bad_json" for a NULL job or bad JSON. Free the string with cs_free_string. */
char *cs_job_set(cs_job *j, const char *json);

/* Ask the job to stop at its next checkpoint. Returns 0. Poll cs_job_progress until "cancelled". */
int32_t cs_job_cancel(cs_job *j);

/* Free a job that is done, cancelled or failed (cancel first if running). */
void cs_job_free(cs_job *j);

/* --- sharing and sync (cache_sync) --- */

typedef struct cs_sync cs_sync;
typedef struct cs_sync_reservation cs_sync_reservation;

/* Starts the sync engine. config_json: {"dir": "<private folder>", "name": "<device name>", optional "mdns", "dht", "lookup",
 * "relay" (bools, default true), "lookup_url", "relay_urls", "reserve_bytes", "interval_secs", "port"}.
 * NULL on failure (reason in cs_last_error(NULL)). Independent of any cs_handle; runs on its own threads.
 * A configured lifetime counts from the start of the open. At expiry native code stops and drains
 * the session even if the caller disappears. The opaque token then accepts close as a no-op. */
cs_sync *cs_sync_open(const char *config_json);

/* Reserves the sync folder before caller-side install and identity checks. NULL on failure.
 * Open consumes the lease. Release frees the reservation handle even after open consumed it. */
cs_sync_reservation *cs_sync_reserve(const char *dir);
cs_sync *cs_sync_open_reserved(const char *config_json, cs_sync_reservation *reservation);
void cs_sync_release(cs_sync_reservation *reservation);

/* The lines cs_sync_open has said since the last call, as a JSON array of strings, oldest first (one short line per step, with the
 * time since the open began); they are cleared. "[]" when there are none. Free with cs_free_string. Thread-safe, also while an open is
 * running on another thread. The engine never calls into the app: the app asks. */
char *cs_sync_take_log(void);

/* One method with JSON args (NULL = {}): status, set_name, link_code, link, unlink, share_add, share_join, share_remove,
 * sync_now, set_policy, network_changed. share_remove takes an optional "keep_history" (bool, default false): true keeps the
 * share's index, seen file and stored tags, so adding the same id again reuses them. Always returns JSON: the answer or {"error": "..."}. Thread-safe. */
char *cs_sync_call(cs_sync *s, const char *method, const char *args_json);

/* Stops the engine and frees it. */
void cs_sync_close(cs_sync *s);

/* --- road tiles by region (cache_regions, docs/REGIONS.md) --- */

typedef struct cs_regions cs_regions;

/* Opens the regions engine. config_json: {"dir": "<private folder>", optional "base_url" (default
 * "https://data.cached.info/routing/"), "stream_cap_bytes" (default 2147483648), "user_agent" (default "Cache/<version>"),
 * "reserve_bytes" (default 1 GiB: downloads pause rather than leave less free), optional "indexes_dir" (the device's indexes
 * folder: each fetched tile index is then kept as a syncable snapshot, <indexes_dir>/region-index/<build>/snap/<id>/ and
 * places-index/..., a snapshot synced in from a peer is used before anything is fetched, and an index kept in "dir" by an
 * earlier version is sealed into one; without it the indexes stay in <dir>/index/)}. One engine per folder in the process: a
 * second open of the same folder, or a cs_open config whose "regions" section names it, shares it (its own config is not
 * used). NULL on failure (reason in cs_last_error(NULL)). Downloads run on its own thread and carry on after a restart. */
cs_regions *cs_regions_open(const char *config_json);

/* One method with JSON args (NULL = {}). Always returns JSON: the answer or {"error": "...", "code": "..."} (codes: bad_json,
 * not_found, offline, fetch_failed, bad_response, io, busy, internal). Thread-safe.
 *   status        {"build": null|"<build>", "tile_dir": null|"<folder>",
 *                  "regions": [{"id","name","state":"downloading"|"ready"|"paused"|"failed","tiles","bytes","done_tiles",
 *                               "done_bytes","error"}],
 *                  "stream": {"tiles","bytes","cap"}, "update": null|{"build","download_bytes","downloading"},
 *                  "paused": null|"<reason>",
 *                  "indexes"?: {"routing"|"places": [{"kind":"region-index"|"places-index","source_id":"<build>",
 *                               "location":"snapshot"|"legacy"|"none","snapshots":["<id>"]}]}}  (once a build is known)
 *   plan          {"id"?, "name"?, "geometry": <GeoJSON Feature, Polygon or MultiPolygon>}
 *                 -> {"tiles","bytes","download_bytes","shared_tiles"}; "offline" when the index is not on the device and
 *                    cannot be fetched
 *   add           {"id", "name"?, "geometry"} -> {"ok":true,"tiles","bytes","download_bytes"}; the download runs in the
 *                    background (status). Adding an id again replaces its outline and tries a failed region again
 *   remove        {"id"} -> {"ok":true,"deleted_tiles"}; tiles another region or the stream cache uses stay
 *   stream        {"points": [[lat, lon], ...], "timeout_ms": 20000} -> {"fetched","missing","ok"}; never an error
 *   set_policy    {"network": bool, "reserve_bytes"?} -> {"ok":true}; network false: no request at all
 *   check_update  -> {"build": "<server's>", "update": null|{"build","download_bytes"}}
 *   update        -> {"ok":true,"build","download_bytes"}; the device moves to the new build once all of it is here */
char *cs_regions_call(cs_regions *r, const char *method, const char *args_json);

/* Lets go of the engine; the last holder stops it. */
void cs_regions_close(cs_regions *r);

/* --- memory --- */

void cs_free_string(char *s);
void cs_free_bytes(uint8_t *p, int64_t len);

#ifdef __cplusplus
}
#endif

#endif /* CACHE_SEARCH_H */
