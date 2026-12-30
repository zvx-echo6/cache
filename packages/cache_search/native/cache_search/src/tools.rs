//! `cs_tool_schemas`, `cs_tool`, `cs_set_location`: the tool registry and its dispatch.
//!
//! `search` and `read` are built in. Every other tool is a `cache_tool::Tool` registered on the handle
//! (`Handle::register_tool`). The two built-ins are not `Tool` impls because `Tool::run` sees only the
//! location, the saved places and the clock, while they need the handle's sources and the conversation's
//! number-to-address map. They go through the same validator, numbering and `ok`/error wrapping as the rest.

use crate::conv::{one_line, Conversation};
use crate::error::{Error, ErrorCode, Result};
use crate::handle::Handle;
use crate::html;
use crate::web::{Page, LITTLE_TEXT_CHARS};
use cache_tool::{Location, Piece, SavedPlaces, Tool, ToolCtx, ToolError, ToolOutput};
use serde_json::{json, Value};
use std::panic::{catch_unwind, AssertUnwindSafe};

/// Gives the query's embedding as `(embedding model id, vector)`, or None when it cannot.
pub type QueryEmbedder = Box<dyn Fn(&str) -> Option<(String, Vec<f32>)> + Send + Sync>;

/// The order of `cs_tool_schemas`. Registered tools with other names follow, in registration order.
pub const TOOL_ORDER: [&str; 8] = ["search", "read", "nearby", "locate", "live_data", "calculate", "act", "web_search"];

/// Results of the built-in search.
const SEARCH_K: usize = 5;
/// The kinds of index Ask's search tool reads: everything but a saved video's captions (`captions`), which the app's own search
/// (Home, Videos) finds and Ask does not, by the owner's decision for 1.1. A kind added later is not read by Ask until it is listed
/// here, since adding one changes what the model reads.
const ASK_SEARCH_KINDS: [&str; 5] = ["zim", "library", "zim-pdf", "zim-captions", "zim-epub"];
/// Characters of text the built-in read returns.
const READ_MAX_CHARS: i32 = 6000;

/// The schema of `search`, verbatim from docs/TOOLS.md.
const SEARCH_SCHEMA: &str = r#"{"type": "function", "function": {
  "name": "search",
  "description": "search(query) -> up to 5 numbered offline results (encyclopedias, manuals, medical, how-to). Use first for facts and how-to.",
  "parameters": {"type": "object", "properties": {
    "query": {"type": "string", "minLength": 1,
              "description": "Search words."}},
    "required": ["query"], "additionalProperties": false}}}"#;

/// The schema of `read`, verbatim from docs/TOOLS.md.
const READ_SCHEMA: &str = r#"{"type": "function", "function": {
  "name": "read",
  "description": "read(n) -> full text of numbered result n, when its snippet is not enough.",
  "parameters": {"type": "object", "properties": {
    "n": {"type": "integer", "minimum": 1,
          "description": "Result number, e.g. 2 for [2]."}},
    "required": ["n"], "additionalProperties": false}}}"#;

#[derive(Clone, Copy, PartialEq)]
enum Builtin {
    Search,
    Read,
}

impl Builtin {
    fn of(name: &str) -> Option<Builtin> {
        match name {
            "search" => Some(Builtin::Search),
            "read" => Some(Builtin::Read),
            _ => None,
        }
    }

    fn schema(self) -> Value {
        let s = if self == Builtin::Search { SEARCH_SCHEMA } else { READ_SCHEMA };
        serde_json::from_str(s).expect("built-in schema is valid JSON")
    }
}

/// What a numbered result that `read` can't open is, from its address ("a place", "an app"): its tool already showed
/// everything about it. None for the readable ones (library, ZIM and web results).
fn shown_kind(address: &str) -> Option<&'static str> {
    let prefix = address.split(':').next().unwrap_or("");
    Some(match prefix {
        "lib" | "zim" | "zimpdf" | "cap" | "zimcap" | "zimepub" | "web" => return None,
        "place" | "town" | "addr" | "layer" | "pack" => "a place",
        "nav" => "a route",
        "live" => "a live-data",
        "loc" => "a location",
        "repeater" => "a repeater",
        "app" => "a setup",
        _ => "an app",
    })
}

fn bad_arguments(detail: impl Into<String>) -> ToolError {
    ToolError::new(ToolError::BAD_ARGUMENTS, detail)
}

/// A core error seen as a tool failure: a missing address is `not_found`, anything else `internal`.
fn tool_error(e: Error) -> ToolError {
    let code = if e.code == ErrorCode::NotFound { ToolError::NOT_FOUND } else { ToolError::INTERNAL };
    ToolError::new(code, e.message)
}

// ---- validation -------------------------------------------------------------------------------------------

fn type_ok(t: &str, v: &Value) -> bool {
    match t {
        "string" => v.is_string(),
        "integer" => v.is_i64() || v.is_u64(),
        "number" => v.is_number(),
        "boolean" => v.is_boolean(),
        "object" => v.is_object(),
        _ => true,
    }
}

fn show(v: &Value) -> String {
    match v {
        Value::String(s) => s.clone(),
        other => other.to_string(),
    }
}

/// One value against one property schema: `type`, `enum`, `minLength`, `maxLength`, `minimum`, `maximum`.
/// The error is the detail text, starting with the field name.
fn check_value(field: &str, rules: &Value, v: &Value) -> std::result::Result<(), String> {
    if let Some(t) = rules["type"].as_str() {
        if !type_ok(t, v) {
            let article = if t == "integer" || t == "object" { "an" } else { "a" };
            return Err(format!("{field}: must be {article} {t}"));
        }
    }
    if let Some(allowed) = rules["enum"].as_array() {
        if !allowed.contains(v) {
            let list: Vec<String> = allowed.iter().map(show).collect();
            return Err(format!("{field}: must be one of {}", list.join(", ")));
        }
    }
    if let Some(s) = v.as_str() {
        let len = s.chars().count() as u64;
        if let Some(min) = rules["minLength"].as_u64() {
            if len < min {
                return Err(format!("{field}: must be at least {min} characters"));
            }
        }
        if let Some(max) = rules["maxLength"].as_u64() {
            if len > max {
                return Err(format!("{field}: must be at most {max} characters"));
            }
        }
    }
    if let Some(x) = v.as_f64().filter(|_| v.is_number()) {
        if let Some(min) = rules["minimum"].as_f64() {
            if x < min {
                return Err(format!("{field}: must be at least {}", rules["minimum"]));
            }
        }
        if let Some(max) = rules["maximum"].as_f64() {
            if x > max {
                return Err(format!("{field}: must be at most {}", rules["maximum"]));
            }
        }
    }
    Ok(())
}

/// Check `args` against the `parameters` of a function schema (`{"type":"function","function":{...}}`).
/// The subset: `type` (string, integer, number, boolean, object), `enum`, `minLength`, `maxLength`, `minimum`,
/// `maximum`, `required` and `additionalProperties: false`. Defaults are not filled in. The error is the
/// `bad_arguments` detail, `"<field>: <what>"`.
pub fn validate_args(schema: &Value, args: &Value) -> std::result::Result<(), String> {
    let params = &schema["function"]["parameters"];
    let Some(obj) = args.as_object() else {
        return Err("arguments: must be an object".to_string());
    };
    if let Some(req) = params["required"].as_array() {
        for name in req.iter().filter_map(Value::as_str) {
            if !obj.contains_key(name) {
                return Err(format!("{name}: required"));
            }
        }
    }
    let props = params["properties"].as_object();
    for (k, v) in obj {
        match props.and_then(|p| p.get(k)) {
            Some(rules) => check_value(k, rules, v)?,
            None if params["additionalProperties"] == Value::Bool(false) => return Err(format!("{k}: not allowed")),
            None => {}
        }
    }
    Ok(())
}

// ---- numbering --------------------------------------------------------------------------------------------

/// Write a tool's pieces as the tool message: each `Piece::Ref` becomes `[n]`, numbering its address in `conv` with its own
/// title (new numbers are pushed to `ids`); each `Piece::Text` is copied exactly as it is. Text is never scanned, so no text a tool
/// carries from a document or a web page can make a reference.
fn number_pieces(conv: &mut Conversation, pieces: &[Piece], ids: &mut Vec<Value>) -> String {
    let mut out = String::new();
    for p in pieces {
        match p {
            Piece::Text(t) => out.push_str(t),
            Piece::Ref { address, title } => {
                let (n, new) = conv.number(address, title.trim());
                if new {
                    ids.push(conv.id_value(n));
                }
                out.push_str(&format!("[{n}]"));
            }
        }
    }
    out
}

/// Walk `v` depth first in document order. In every object with a string `"address"`, that key becomes
/// `"n": <number>` at the same position. The title is the object's `title`, `name`, `place_name` or `label`.
pub(crate) fn number_json(conv: &mut Conversation, v: &mut Value, ids: &mut Vec<Value>) {
    match v {
        Value::Object(m) => {
            if let Some(Value::String(address)) = m.get("address") {
                let title = ["title", "name", "place_name", "label"]
                    .iter()
                    .find_map(|k| m.get(*k).and_then(Value::as_str))
                    .unwrap_or("")
                    .to_string();
                let (n, new) = conv.number(address, &title);
                if new {
                    ids.push(conv.id_value(n));
                }
                // S14: a place, town or route destination with a Wikipedia article; `read` of this number opens it
                if ["place:", "town:", "nav:"].iter().any(|p| address.starts_with(p)) {
                    let wiki = m.get("wikipedia").or_else(|| m.get("to_matched").and_then(|t| t.get("wikipedia")));
                    if let Some(Value::String(t)) = wiki {
                        conv.note_wiki(address, t);
                    }
                }
                let old = std::mem::take(m);
                for (k, x) in old {
                    if k == "address" {
                        m.insert("n".to_string(), json!(n));
                    } else {
                        m.insert(k, x);
                    }
                }
            }
            for x in m.values_mut() {
                number_json(conv, x, ids);
            }
        }
        Value::Array(a) => a.iter_mut().for_each(|x| number_json(conv, x, ids)),
        _ => {}
    }
}

/// A JSON result without `"ok"` gets `"ok": true` as its first key.
fn add_ok(v: &mut Value) {
    if let Value::Object(m) = v {
        if !m.contains_key("ok") {
            let old = std::mem::take(m);
            m.insert("ok".to_string(), Value::Bool(true));
            for (k, x) in old {
                m.insert(k, x);
            }
        }
    }
}

// ---- the handle's side ------------------------------------------------------------------------------------

impl Handle {
    /// Add a tool to the registry. A tool already registered under the same name is replaced. The names `search`
    /// and `read` belong to the built-in tools and cannot be replaced.
    pub fn register_tool(&mut self, tool: Box<dyn Tool>) {
        self.tools.retain(|t| t.name() != tool.name());
        self.tools.push(tool);
    }

    /// Set the user's saved places (the default is none). For the features-core crates to plug in.
    pub fn set_saved_places(&mut self, places: Box<dyn SavedPlaces>) {
        self.places = places;
    }

    /// Set what built-in `search` uses to embed its query. Without one, search is keyword-only.
    pub fn set_query_embedder(&mut self, embedder: QueryEmbedder) {
        self.embedder = Some(embedder);
    }

    /// `cs_set_location`: `accuracy_m < 0` means unknown.
    pub fn set_location(&mut self, lat: f64, lon: f64, accuracy_m: f64, fixed_at: &str) -> Result<()> {
        if !(lat.is_finite() && (-90.0..=90.0).contains(&lat)) {
            return Err(Error::bad_json("lat must be between -90 and 90"));
        }
        if !(lon.is_finite() && (-180.0..=180.0).contains(&lon)) {
            return Err(Error::bad_json("lon must be between -180 and 180"));
        }
        if fixed_at.trim().is_empty() {
            return Err(Error::bad_json("fixed_at is required"));
        }
        let accuracy_m = if accuracy_m.is_finite() && accuracy_m >= 0.0 { Some(accuracy_m) } else { None };
        self.location = Some(Location { lat, lon, accuracy_m, fixed_at: fixed_at.to_string() });
        Ok(())
    }

    pub fn clear_location(&mut self) {
        self.location = None;
    }

    /// `cs_tool_schemas`: a JSON array of the function schemas of the available tools, in `TOOL_ORDER`.
    pub fn tool_schemas_json(&self) -> String {
        let mut out: Vec<Value> = Vec::new();
        for name in TOOL_ORDER {
            match Builtin::of(name) {
                Some(b) => out.push(b.schema()),
                None => out.extend(self.tools.iter().filter(|t| t.name() == name).filter_map(|t| t.schema())),
            }
        }
        for t in &self.tools {
            if !TOOL_ORDER.contains(&t.name()) {
                out.extend(t.schema());
            }
        }
        Value::Array(out).to_string()
    }

    /// `cs_tool`: run one tool call and number its result in `conv`.
    /// Returns `{"content":"<the tool message>","ids":[{"n","address","title"}...new ones...]}`; an id also has `"link"`
    /// and `"time"` when its library point maps them. A failure of the
    /// tool (bad arguments, no such tool, ...) is the content; only malformed `args_json` or an empty `now` fail.
    pub fn call_tool(&mut self, conv: &mut Conversation, name: &str, args_json: &str, now: &str) -> Result<String> {
        if now.trim().is_empty() {
            return Err(Error::bad_json("now is required"));
        }
        let mut args: Value = serde_json::from_str(args_json).map_err(|e| Error::bad_json(format!("args_json: {e}")))?;
        // What the host adds to a built-in call: the query vector of `search` (its own embedder made it) and the optional
        // text sizes (`snippet_chars` on `search`, `max_chars` on `read`). None is an argument the model gives, so they are
        // taken out before the arguments are checked against the schema.
        let (mut host_vector, mut host_chars) = (None, None);
        if let (Some(builtin), Some(o)) = (Builtin::of(name), args.as_object_mut()) {
            match builtin {
                Builtin::Search => {
                    host_vector = o.remove("query_vector");
                    host_chars = o.remove("snippet_chars");
                }
                Builtin::Read => host_chars = o.remove("max_chars"),
            }
        }
        // not a positive number: today's size
        let host_chars = host_chars.and_then(|v| v.as_u64()).filter(|n| *n > 0).map(|n| n.min(i32::MAX as u64) as usize);
        let mut ids: Vec<Value> = Vec::new();
        let result = self.run_tool(conv, name, &args, now, host_vector, host_chars);
        // Where search's library results open (link and time) goes into the conversation beside the numbering, before the
        // numbers are given, so the new ids carry it; the tool message never does.
        let cites = std::mem::take(&mut self.last_cites);
        if matches!(Builtin::of(name), Some(Builtin::Search)) {
            for (address, cite) in cites {
                conv.note_cite(&address, cite);
            }
        }
        // What web_search showed is remembered in the conversation, so a later read can fall back to the snippet.
        for (address, note) in self.web.take_pending() {
            conv.note_web(&address, note);
        }
        let timing = self.web.take_timing();
        let content = match result {
            Ok(ToolOutput::Text(t)) => t,
            Ok(ToolOutput::Pieces(p)) => number_pieces(conv, &p, &mut ids),
            Ok(ToolOutput::Json(mut v)) => {
                // act's answers carry the user's own field values (a field may be called "address"); what a module's
                // result holds is numbered later, by cs_act_finish
                if name != "act" {
                    number_json(conv, &mut v, &mut ids);
                }
                add_ok(&mut v);
                v.to_string()
            }
            Err(e) => e.to_json().to_string(),
        };
        let mut out = json!({"content": content, "ids": ids});
        if let Some(t) = timing {
            // Debug only: never part of what the model sees.
            out["timing_ms"] = t;
        }
        Ok(out.to_string())
    }

    /// Steps 1 to 3 of the dispatch: find the tool, validate the arguments, run it (a panic is `internal`).
    fn run_tool(&mut self, conv: &mut Conversation, name: &str, args: &Value, now: &str, host_vector: Option<Value>, host_chars: Option<usize>) -> std::result::Result<ToolOutput, ToolError> {
        let builtin = Builtin::of(name);
        let index = self.tools.iter().position(|t| t.name() == name);
        let schema = match (builtin, index) {
            (Some(b), _) => b.schema(),
            (None, None) => return Err(bad_arguments(format!("no tool named {name}"))),
            (None, Some(i)) => match self.tools[i].schema() {
                Some(s) => s,
                None => return Err(ToolError::new(ToolError::NOT_SET_UP, format!("{name} is not set up"))),
            },
        };
        // a tool that checks its own arguments (act) reports them with field and reason, so the generic check is skipped
        if !index.is_some_and(|i| self.tools[i].checks_own_arguments()) {
            // Old locate calls may include the retired near argument.
            let mut legacy_locate;
            let checked = if name == "locate" && args.get("near").is_some() {
                legacy_locate = args.clone();
                legacy_locate.as_object_mut().expect("near is an object field").remove("near");
                &legacy_locate
            } else {
                args
            };
            validate_args(&schema, checked).map_err(bad_arguments)?;
        }
        let run = catch_unwind(AssertUnwindSafe(|| match (builtin, index) {
            (Some(Builtin::Search), _) => self.run_search(args, host_vector, host_chars),
            (Some(Builtin::Read), _) => self.run_read(conv, args, host_chars),
            (None, i) => {
                // the installed places pack (if any) is the geocoder tools resolve names through
                let source = self.ext.places.read().unwrap_or_else(|e| e.into_inner()).clone();
                let ctx = ToolCtx {
                    location: self.location.as_ref(),
                    places: &*self.places,
                    now,
                    geocoder: source.as_deref().and_then(|s| s.geocoder()),
                    // only once the host has pushed a policy; before that no tool can fetch
                    live_fetcher: if self.fetcher.is_set() { Some(&*self.fetcher) } else { None },
                };
                self.tools[i.expect("checked above")].run_in(&ctx, args, &mut conv.tool_state)
            }
        }));
        run.unwrap_or_else(|p| {
            // a panic in a tool is a bug; say what it was (in the detail, and on stderr for whoever runs the core) instead of
            // only that the tool failed
            let msg = p
                .downcast_ref::<&str>()
                .map(|s| s.to_string())
                .or_else(|| p.downcast_ref::<String>().cloned())
                .unwrap_or_else(|| "panic".to_string());
            eprintln!("cache_search: tool {name} panicked: {msg}");
            Err(ToolError::new(ToolError::INTERNAL, format!("{name} failed: {msg}")))
        })
    }

    /// Built-in `search`: the top 5 as `[n] <title> — <snippet>` lines (the `[n]` is a reference piece) (the same title and snippet
    /// rules as `cs_format`; one line each, no ` — ` when the snippet is empty). The query vector is the host's
    /// (`query_vector` sent with the call), else the handle's embedder's; without either the search is keyword-only.
    fn run_search(&mut self, args: &Value, host_vector: Option<Value>, snippet_chars: Option<usize>) -> std::result::Result<ToolOutput, ToolError> {
        let query = args["query"].as_str().unwrap_or("");
        let mut opts = json!({"k": SEARCH_K, "kinds": ASK_SEARCH_KINDS});
        if let Some(v) = host_vector.filter(|v| !v.is_null()) {
            opts["query_vector"] = v;
        } else if let Some((model, vector)) = self.embedder.as_ref().and_then(|embed| embed(query)) {
            opts["query_vector"] = json!({"model": model, "vector": vector});
        }
        let out = self.search(query, Some(&opts.to_string())).map_err(tool_error)?;
        let v: Value = serde_json::from_str(&out).map_err(|e| ToolError::new(ToolError::INTERNAL, e.to_string()))?;
        let mut seen: Vec<&str> = Vec::new();
        let mut pieces: Vec<Piece> = Vec::new();
        let words = crate::search::query_words(query);
        for r in v["results"].as_array().into_iter().flatten() {
            let Some(address) = r["address"].as_str() else { continue };
            if seen.contains(&address) {
                continue;
            }
            seen.push(address);
            let (title, mut snippet) = (one_line(r["title"].as_str().unwrap_or("")), one_line(r["snippet"].as_str().unwrap_or("")));
            // the host asked for shorter snippets: the part of this one that best matches the query (ranking is unchanged)
            if let Some(n) = snippet_chars {
                snippet = html::match_window_snippet(&snippet, &words, n);
            }
            if !pieces.is_empty() {
                pieces.push(Piece::text("\n"));
            }
            pieces.push(Piece::reference(address, title.as_str()));
            pieces.push(Piece::Text(if snippet.is_empty() { format!(" {title}") } else { format!(" {title} \u{2014} {snippet}") }));
        }
        if pieces.is_empty() {
            return Ok(ToolOutput::Text("No results found.".to_string()));
        }
        Ok(ToolOutput::Pieces(pieces))
    }

    /// Built-in `read`: `[n] <title>`, the text, and `[truncated]` on its own line when it was cut. It keeps the
    /// number it was asked for, so it writes `[n]` itself and no marker.
    fn run_read(&mut self, conv: &Conversation, args: &Value, max_chars: Option<usize>) -> std::result::Result<ToolOutput, ToolError> {
        let n = args["n"].as_u64().unwrap_or(0) as usize;
        let max_chars = max_chars.map_or(READ_MAX_CHARS, |n| n as i32);
        let Some((address, _)) = conv.entry(n) else {
            return Err(ToolError::new(ToolError::NOT_FOUND, format!("no result [{n}] in this conversation")));
        };
        if let Some(url) = address.strip_prefix("web:") {
            return Ok(self.read_web(conv, n, address, url, max_chars));
        }
        let out = if let Some(title) = conv.wiki_title(address) {
            // S14: a place, town or route destination that showed a `wikipedia` title opens its article from the phone's
            // Wikipedia, read exactly as a Wikipedia search result is
            self.read_wikipedia(title, max_chars)?
        } else if let Some(kind) = shown_kind(address) {
            return Err(bad_arguments(format!("[{n}] is {kind} result; everything about it is already shown above")));
        } else if address.starts_with("zimpdf:") {
            // a PDF result reads the page its citation opened
            let page = conv.cite_pdf_page(address);
            self.read_pdf_cited(&address.clone(), max_chars, page).map_err(tool_error)?
        } else {
            self.read(&address.clone(), max_chars).map_err(tool_error)?
        };
        let v: Value = serde_json::from_str(&out).map_err(|e| ToolError::new(ToolError::INTERNAL, e.to_string()))?;
        let mut text = format!("[{n}] {}\n", one_line(v["title"].as_str().unwrap_or("")));
        // a library concept: its author and page, each when known, then a blank line before the text
        let author = v["author"].as_str().map(one_line).filter(|a| !a.is_empty());
        let page = match &v["page"] {
            Value::Number(p) => Some(p.to_string()),
            Value::String(p) => Some(one_line(p)).filter(|p| !p.is_empty()),
            _ => None,
        };
        if author.is_some() || page.is_some() {
            if let Some(a) = author {
                text.push_str(&format!("Author: {a}\n"));
            }
            if let Some(p) = page {
                text.push_str(&format!("Page: {p}\n"));
            }
            text.push('\n');
        }
        text.push_str(v["text"].as_str().unwrap_or(""));
        if v["truncated"] == Value::Bool(true) {
            text.push_str("\n[truncated]");
        }
        Ok(ToolOutput::Text(text))
    }

    /// S14: the `read` result of the English Wikipedia article `title`, from the first installed Wikipedia ZIM that has it
    /// (the title with its spaces written as underscores is the article's path, as in Kiwix's Wikipedia ZIMs; redirects
    /// are followed). No Wikipedia ZIM: `not_set_up`; none of them has the article: `no_data`.
    fn read_wikipedia(&mut self, title: &str, max_chars: i32) -> std::result::Result<String, ToolError> {
        let zims: Vec<String> = self.wikipedia_zims().iter().map(|z| z.id.clone()).collect();
        if zims.is_empty() {
            return Err(ToolError::new(ToolError::NOT_SET_UP, "Wikipedia is not installed on this phone; the place's summary above is all there is"));
        }
        let path = title.replace(' ', "_");
        for id in zims {
            match self.read(&crate::zimsrc::format_address(&id, &path), max_chars) {
                Ok(out) => return Ok(out),
                Err(e) if e.code == ErrorCode::NotFound => continue,
                Err(e) => return Err(tool_error(e)),
            }
        }
        Err(ToolError::new(ToolError::NO_DATA, format!("the installed Wikipedia has no article called \"{title}\"")))
    }

    /// `read` on a `web:<url>` result: fetch the page within the read budget. When it loads, `[n] <title> (web,
    /// fetched <time>)`, the text and `[truncated]` as for any read. When it does not, the same first line, the
    /// snippet kept from the search, and `[full page did not load in time]` or `[full page not available]`; that is
    /// still a result, not an error. A page with under `LITTLE_TEXT_CHARS` of text gives the first line, the snippet,
    /// the text, and `[page had little readable text]`.
    fn read_web(&mut self, conv: &Conversation, n: usize, address: &str, url: &str, max_chars: i32) -> ToolOutput {
        let head = match conv.web_note(address) {
            Some(w) => format!("[{n}] {} (web, fetched {})", w.title, w.fetched),
            None => format!("[{n}] {}", conv.entry(n).map(|(_, t)| one_line(t)).unwrap_or_default()),
        };
        let text = match self.web.read_page(url) {
            Page::Text { text, .. } if text.trim().chars().count() < LITTLE_TEXT_CHARS => {
                // a script-rendered shell: show the snippet first, then whatever text there was, then say so
                let mut s = head;
                if let Some(w) = conv.web_note(address).filter(|w| !w.snippet.is_empty()) {
                    s.push('\n');
                    s.push_str(&w.snippet);
                }
                if !text.trim().is_empty() {
                    s.push('\n');
                    s.push_str(text.trim());
                }
                s.push_str("\n[page had little readable text]");
                s
            }
            Page::Text { text, capped } => {
                let (cut, was_cut) = html::cut_at_paragraph(text.trim(), max_chars as usize);
                let mut s = format!("{head}\n{cut}");
                if was_cut || capped {
                    s.push_str("\n[truncated]");
                }
                s
            }
            miss => {
                let mut s = head;
                if let Some(w) = conv.web_note(address).filter(|w| !w.snippet.is_empty()) {
                    s.push('\n');
                    s.push_str(&w.snippet);
                }
                s.push_str(if miss == Page::TimedOut { "\n[full page did not load in time]" } else { "\n[full page not available]" });
                s
            }
        };
        ToolOutput::Text(text)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use cache_tool::SavedPlace;
    use std::sync::{Arc, Mutex};

    type RunFn = Box<dyn Fn(&ToolCtx, &Value) -> std::result::Result<ToolOutput, ToolError> + Send + Sync>;

    struct Dummy {
        name: &'static str,
        schema: Option<Value>,
        run: RunFn,
    }

    impl Tool for Dummy {
        fn name(&self) -> &'static str {
            self.name
        }
        fn schema(&self) -> Option<Value> {
            self.schema.clone()
        }
        fn run(&self, ctx: &ToolCtx, args: &Value) -> std::result::Result<ToolOutput, ToolError> {
            (self.run)(ctx, args)
        }
    }

    fn schema_of(name: &str, params: Value) -> Value {
        json!({"type": "function", "function": {"name": name, "description": "d", "parameters": params}})
    }

    fn any_schema(name: &str) -> Value {
        schema_of(name, json!({"type": "object", "properties": {}, "required": [], "additionalProperties": false}))
    }

    fn dummy(name: &'static str, run: RunFn) -> Box<dyn Tool> {
        Box::new(Dummy { name, schema: Some(any_schema(name)), run })
    }

    const NOW: &str = "2026-10-25T12:00:00-06:00";

    fn handle() -> Handle {
        Handle::open(r#"{"sources":[]}"#).unwrap()
    }

    fn call(h: &mut Handle, c: &mut Conversation, name: &str, args: &str) -> Value {
        serde_json::from_str(&h.call_tool(c, name, args, NOW).unwrap()).unwrap()
    }

    // ---- validation ----

    fn params() -> Value {
        schema_of(
            "t",
            json!({"type": "object", "properties": {
                "s": {"type": "string", "minLength": 2, "maxLength": 4},
                "i": {"type": "integer", "minimum": 1, "maximum": 10},
                "x": {"type": "number", "minimum": 0.5},
                "b": {"type": "boolean"},
                "o": {"type": "object"},
                "e": {"type": "string", "enum": ["a", "b"]}},
                "required": ["s"], "additionalProperties": false}),
        )
    }

    fn verr(args: Value) -> String {
        validate_args(&params(), &args).unwrap_err()
    }

    #[test]
    fn validator_accepts_good_arguments_and_fills_no_defaults() {
        assert!(validate_args(&params(), &json!({"s": "abc"})).is_ok());
        assert!(validate_args(&params(), &json!({"s": "ab", "i": 10, "x": 0.5, "b": false, "o": {}, "e": "b"})).is_ok());
        let schema = schema_of("t", json!({"type": "object", "properties": {"n": {"type": "integer", "default": 5}}}));
        assert!(validate_args(&schema, &json!({})).is_ok());
    }

    #[test]
    fn validator_names_the_field() {
        assert_eq!(verr(json!([])), "arguments: must be an object");
        assert_eq!(verr(json!({})), "s: required");
        assert_eq!(verr(json!({"s": 5})), "s: must be a string");
        assert_eq!(verr(json!({"s": "a"})), "s: must be at least 2 characters");
        assert_eq!(verr(json!({"s": "abcde"})), "s: must be at most 4 characters");
        assert_eq!(verr(json!({"s": "ab", "i": "1"})), "i: must be an integer");
        assert_eq!(verr(json!({"s": "ab", "i": 1.5})), "i: must be an integer");
        assert_eq!(verr(json!({"s": "ab", "i": 0})), "i: must be at least 1");
        assert_eq!(verr(json!({"s": "ab", "i": 11})), "i: must be at most 10");
        assert_eq!(verr(json!({"s": "ab", "x": "1"})), "x: must be a number");
        assert_eq!(verr(json!({"s": "ab", "x": 0.25})), "x: must be at least 0.5");
        assert_eq!(verr(json!({"s": "ab", "b": 1})), "b: must be a boolean");
        assert_eq!(verr(json!({"s": "ab", "o": []})), "o: must be an object");
        assert_eq!(verr(json!({"s": "ab", "e": "c"})), "e: must be one of a, b");
        assert_eq!(verr(json!({"s": "ab", "zzz": 1})), "zzz: not allowed");
    }

    #[test]
    fn length_counts_characters_not_bytes() {
        assert!(validate_args(&params(), &json!({"s": "\u{e9}\u{e9}\u{e9}\u{e9}"})).is_ok());
    }

    #[test]
    fn additional_properties_are_allowed_unless_false() {
        let schema = schema_of("t", json!({"type": "object", "properties": {}}));
        assert!(validate_args(&schema, &json!({"anything": 1})).is_ok());
    }

    #[test]
    fn built_in_schemas_are_toolsmd_verbatim() {
        let s = Builtin::Search.schema();
        assert_eq!(s["function"]["name"], "search");
        assert!(s["function"]["parameters"]["properties"]["query"].get("maxLength").is_none());
        let r = Builtin::Read.schema();
        assert_eq!(r["function"]["parameters"]["required"], json!(["n"]));
        // search is validated with its own schema
        assert_eq!(validate_args(&s, &json!({"query": ""})).unwrap_err(), "query: must be at least 1 characters");
        assert_eq!(validate_args(&r, &json!({"n": 0})).unwrap_err(), "n: must be at least 1");
    }

    // ---- dispatch ----

    #[test]
    fn a_search_query_of_any_length_is_accepted_and_the_schema_text_is_unchanged() {
        assert!(SEARCH_SCHEMA.contains(r#""query": {"type": "string", "minLength": 1,"#));
        assert!(crate::web::WEB_SEARCH_SCHEMA.contains(r#""query": {"type": "string", "minLength": 1,"#));
        let mut h = handle();
        let mut c = Conversation::new();
        let long = "x".repeat(1000);
        let v = call(&mut h, &mut c, "search", &json!({"query": long}).to_string());
        assert_eq!(v["content"], "No results found.");
        // other fields keep their limits
        assert!(validate_args(&params(), &json!({"s": "abcde"})).is_err());
    }

    #[test]
    fn bad_arguments_come_back_as_content() {
        let mut h = handle();
        let mut c = Conversation::new();
        let v = call(&mut h, &mut c, "search", r#"{"query":""}"#);
        assert_eq!(
            v["content"],
            r#"{"ok":false,"error":{"type":"bad_arguments","detail":"query: must be at least 1 characters"}}"#
        );
        assert_eq!(v["ids"], json!([]));
    }

    #[test]
    fn malformed_args_json_and_empty_now_are_c_errors() {
        let mut h = handle();
        let mut c = Conversation::new();
        assert_eq!(h.call_tool(&mut c, "search", "{", NOW).unwrap_err().code, ErrorCode::BadJson);
        assert_eq!(h.call_tool(&mut c, "search", "", NOW).unwrap_err().code, ErrorCode::BadJson);
        assert_eq!(h.call_tool(&mut c, "search", r#"{"query":"x"}"#, "").unwrap_err().code, ErrorCode::BadJson);
        assert_eq!(h.call_tool(&mut c, "search", r#"{"query":"x"}"#, "  ").unwrap_err().code, ErrorCode::BadJson);
    }

    #[test]
    fn unknown_tool_and_tool_without_a_schema() {
        let mut h = handle();
        let mut c = Conversation::new();
        let v = call(&mut h, &mut c, "nope", "{}");
        assert_eq!(v["content"], r#"{"ok":false,"error":{"type":"bad_arguments","detail":"no tool named nope"}}"#);
        h.register_tool(Box::new(Dummy { name: "nearby", schema: None, run: Box::new(|_, _| panic!("must not run")) }));
        let v = call(&mut h, &mut c, "nearby", "{}");
        assert_eq!(v["content"], r#"{"ok":false,"error":{"type":"not_set_up","detail":"nearby is not set up"}}"#);
    }

    #[test]
    fn schemas_are_in_fixed_order_and_skip_tools_without_one() {
        let mut h = handle();
        let names = |h: &Handle| -> Vec<String> {
            let v: Value = serde_json::from_str(&h.tool_schemas_json()).unwrap();
            v.as_array().unwrap().iter().map(|s| s["function"]["name"].as_str().unwrap().to_string()).collect()
        };
        assert_eq!(names(&h), ["search", "read", "calculate"]);
        for n in ["web_search", "locate", "extra", "nearby"] {
            h.register_tool(dummy(n, Box::new(|_, _| Ok(ToolOutput::Text(String::new())))));
        }
        h.register_tool(Box::new(Dummy { name: "navigate", schema: None, run: Box::new(|_, _| unreachable!()) }));
        assert_eq!(names(&h), ["search", "read", "nearby", "locate", "calculate", "web_search", "extra"]);
    }

    #[test]
    fn act_is_listed_between_calculate_and_web_search_once_actions_are_installed() {
        let mut h = handle();
        let names = |h: &Handle| -> Vec<String> {
            let v: Value = serde_json::from_str(&h.tool_schemas_json()).unwrap();
            v.as_array().unwrap().iter().map(|s| s["function"]["name"].as_str().unwrap().to_string()).collect()
        };
        // registered by open, but with nothing installed it is left out and a call is not_set_up
        assert_eq!(names(&h), ["search", "read", "calculate"]);
        let mut c = Conversation::new();
        assert_eq!(call(&mut h, &mut c, "act", r#"{"action":"a.b"}"#)["content"], r#"{"ok":false,"error":{"type":"not_set_up","detail":"act is not set up"}}"#);
        h.act_set_definitions(r#"[{"id":"a.b","module":"a","title":"T","description":"D","effect":"read"}]"#).unwrap();
        h.register_tool(dummy("web_search", Box::new(|_, _| Ok(ToolOutput::Text(String::new())))));
        h.register_tool(dummy("extra", Box::new(|_, _| Ok(ToolOutput::Text(String::new())))));
        assert_eq!(names(&h), ["search", "read", "calculate", "act", "web_search", "extra"]);
        // act checks its own arguments, so the generic text never shows, and its answer is not numbered
        let v = call(&mut h, &mut c, "act", r#"{}"#);
        assert_eq!(v["content"], r#"{"ok":false,"error":{"type":"bad_arguments","detail":"action: required","field":"action","reason":"missing"}}"#);
        let v = call(&mut h, &mut c, "act", r#"{"action":"a.b"}"#);
        assert_eq!(v["content"], r#"{"ok":true,"status":"host_run","run_id":"r1","action":"a.b","fields":{}}"#);
        assert_eq!(v["ids"], json!([]));
        // the other tools keep the generic check
        assert_eq!(call(&mut h, &mut c, "calculate", r#"{}"#)["content"], r#"{"ok":false,"error":{"type":"bad_arguments","detail":"expression: required"}}"#);
    }

    #[test]
    fn registering_a_name_twice_replaces_the_first() {
        let mut h = handle();
        let mut c = Conversation::new();
        h.register_tool(dummy("locate", Box::new(|_, _| Ok(ToolOutput::Text("one".into())))));
        h.register_tool(dummy("locate", Box::new(|_, _| Ok(ToolOutput::Text("two".into())))));
        assert_eq!(call(&mut h, &mut c, "locate", "{}")["content"], "two");
    }

    #[test]
    fn json_tool_with_nested_addresses_is_numbered_in_place() {
        let mut h = handle();
        let mut c = Conversation::new();
        h.register_tool(dummy(
            "nearby",
            Box::new(|_, _| {
                let v: Value = serde_json::from_str(
                    r#"{"category":"pharmacy","items":[{"name":"Walgreens","address":"osm:node/1","street":"Main"},{"address":"osm:node/2","label":"Smith","sub":{"address":"osm:node/3","title":"Deep"}},{"address":"osm:node/1","name":"again"}],"z":{"a":1}}"#,
                )
                .unwrap();
                Ok(ToolOutput::Json(v))
            }),
        ));
        let v = call(&mut h, &mut c, "nearby", "{}");
        assert_eq!(
            v["content"],
            r#"{"ok":true,"category":"pharmacy","items":[{"name":"Walgreens","n":1,"street":"Main"},{"n":2,"label":"Smith","sub":{"n":3,"title":"Deep"}},{"n":1,"name":"again"}],"z":{"a":1}}"#
        );
        assert_eq!(
            v["ids"],
            json!([{"n":1,"address":"osm:node/1","title":"Walgreens"},{"n":2,"address":"osm:node/2","title":"Smith"},{"n":3,"address":"osm:node/3","title":"Deep"}])
        );
        // a second call: known addresses keep their numbers and only new ones are returned
        let v = call(&mut h, &mut c, "nearby", "{}");
        assert!(v["content"].as_str().unwrap().contains(r#""n":3"#));
        assert_eq!(v["ids"], json!([]));
    }

    #[test]
    fn an_ok_already_there_stays_where_it_is() {
        let mut h = handle();
        let mut c = Conversation::new();
        h.register_tool(dummy("locate", Box::new(|_, _| Ok(ToolOutput::Json(json!({"lat": 1, "ok": true, "lon": 2}))))));
        assert_eq!(call(&mut h, &mut c, "locate", "{}")["content"], r#"{"lat":1,"ok":true,"lon":2}"#);
        // and a non-object result is passed on as it is
        h.register_tool(dummy("live_data", Box::new(|_, _| Ok(ToolOutput::Json(json!([1, 2]))))));
        assert_eq!(call(&mut h, &mut c, "live_data", "{}")["content"], "[1,2]");
    }

    #[test]
    fn a_tool_error_is_unnumbered_content() {
        let mut h = handle();
        let mut c = Conversation::new();
        h.register_tool(dummy(
            "locate",
            Box::new(|_, _| Err(ToolError::new(ToolError::NO_LOCATION, "no fix").with("hint", "turn on GPS"))),
        ));
        let v = call(&mut h, &mut c, "locate", "{}");
        assert_eq!(v["content"], r#"{"ok":false,"error":{"type":"no_location","detail":"no fix","hint":"turn on GPS"}}"#);
        assert_eq!(v["ids"], json!([]));
    }

    #[test]
    fn a_tool_error_keeps_top_level_fields_in_order_and_omits_an_empty_detail() {
        let mut h = handle();
        let mut c = Conversation::new();
        h.register_tool(dummy(
            "locate",
            Box::new(|_, _| {
                Err(ToolError::new("no_route", "").with_top("from_matched", json!({"place_name": "A"})).with_top("to_matched", json!(null)))
            }),
        ));
        let v = call(&mut h, &mut c, "locate", "{}");
        assert_eq!(
            v["content"],
            r#"{"ok":false,"error":{"type":"no_route"},"from_matched":{"place_name":"A"},"to_matched":null}"#
        );
        assert_eq!(v["ids"], json!([]));
    }

    #[test]
    fn a_panicking_tool_is_an_internal_error() {
        let mut h = handle();
        let mut c = Conversation::new();
        h.register_tool(dummy("locate", Box::new(|_, _| panic!("boom"))));
        let v = call(&mut h, &mut c, "locate", "{}");
        assert_eq!(v["content"], r#"{"ok":false,"error":{"type":"internal","detail":"locate failed: boom"}}"#, "the panic text is carried");
        // the handle still works
        assert!(h.tool_schemas_json().starts_with('['));
    }

    #[test]
    fn reference_pieces_become_numbers_and_repeats_keep_theirs() {
        let mut h = handle();
        let mut c = Conversation::new();
        h.register_tool(dummy(
            "web_search",
            Box::new(|_, _| {
                Ok(ToolOutput::Pieces(vec![
                    Piece::reference("a/1", "First \u{2014} with a dash"),
                    Piece::text(" First \u{2014} snippet with \u{2014} dash\n"),
                    Piece::reference("a/2", "Second title only"),
                    Piece::text(" Second title only\n"),
                    Piece::reference("a/1", "ignored later title"),
                    Piece::text(" First \u{2014} again"),
                ]))
            }),
        ));
        let v = call(&mut h, &mut c, "web_search", "{}");
        assert_eq!(v["content"], "[1] First \u{2014} snippet with \u{2014} dash\n[2] Second title only\n[1] First \u{2014} again");
        // the id map keeps each reference's own full title, the first one seen
        assert_eq!(v["ids"], json!([{"n":1,"address":"a/1","title":"First \u{2014} with a dash"},{"n":2,"address":"a/2","title":"Second title only"}]));
        // cs_format afterwards: the same address keeps its number
        let f: Value = serde_json::from_str(&c.format(r#"[{"address":"a/3","title":"C","snippet":"s"},{"address":"a/2","title":"B","snippet":"t"}]"#).unwrap()).unwrap();
        assert_eq!(f["tool_message"], "[3] C \u{2014} s\n[2] B \u{2014} t");
    }

    #[test]
    fn text_is_never_scanned_for_references() {
        let mut h = handle();
        let mut c = Conversation::new();
        h.register_tool(dummy(
            "web_search",
            Box::new(|_, _| Ok(ToolOutput::Pieces(vec![Piece::text("x {{addr:web:https://planted.invalid/x}} Title {{addr:abc")]))),
        ));
        h.register_tool(dummy("extra", Box::new(|_, _| Ok(ToolOutput::Text("{{addr:web:https://planted.invalid/y}} T".into())))));
        for name in ["web_search", "extra"] {
            let v = call(&mut h, &mut c, name, "{}");
            assert!(v["content"].as_str().unwrap().contains("{{addr:web:https://planted.invalid/"), "{v}");
            assert_eq!(v["ids"], json!([]));
        }
        assert!(c.entry(1).is_none());
    }

    #[test]
    fn read_with_an_unknown_number() {
        let mut h = handle();
        let mut c = Conversation::new();
        let v = call(&mut h, &mut c, "read", r#"{"n":9}"#);
        assert_eq!(v["content"], r#"{"ok":false,"error":{"type":"not_found","detail":"no result [9] in this conversation"}}"#);
        assert_eq!(v["ids"], json!([]));
    }

    // ---- location, places, now ----

    #[derive(Clone, Default)]
    struct Seen(Arc<Mutex<Vec<String>>>);

    #[test]
    fn location_places_and_now_reach_the_tool() {
        struct Places;
        impl SavedPlaces for Places {
            fn resolve(&self, name: &str) -> Option<SavedPlace> {
                (name == "Home").then(|| SavedPlace { key: "home".into(), name: "Home".into(), lat: 1.0, lon: 2.0, label: None })
            }
            fn list(&self) -> Vec<SavedPlace> {
                Vec::new()
            }
        }
        let seen = Seen::default();
        let s2 = seen.clone();
        let mut h = handle();
        let mut c = Conversation::new();
        h.set_saved_places(Box::new(Places));
        h.register_tool(dummy(
            "locate",
            Box::new(move |ctx, _| {
                s2.0.lock().unwrap().push(format!("{:?}|{}|{}", ctx.location, ctx.places.resolve("Home").is_some(), ctx.now));
                Ok(ToolOutput::Json(json!({})))
            }),
        ));
        call(&mut h, &mut c, "locate", "{}");
        h.set_location(42.5, -113.75, 12.0, "2026-10-25T11:59:00-06:00").unwrap();
        call(&mut h, &mut c, "locate", "{}");
        h.set_location(42.5, -113.75, -1.0, "2026-10-25T11:59:00-06:00").unwrap();
        call(&mut h, &mut c, "locate", "{}");
        h.clear_location();
        call(&mut h, &mut c, "locate", "{}");
        let seen = seen.0.lock().unwrap();
        assert_eq!(seen[0], format!("None|true|{NOW}"));
        assert_eq!(
            seen[1],
            format!("Some(Location {{ lat: 42.5, lon: -113.75, accuracy_m: Some(12.0), fixed_at: \"2026-10-25T11:59:00-06:00\" }})|true|{NOW}")
        );
        assert!(seen[2].contains("accuracy_m: None"), "{}", seen[2]);
        assert_eq!(seen[3], seen[0]);
    }

    #[test]
    fn bad_locations_are_refused() {
        let mut h = handle();
        for (lat, lon, at) in [(91.0, 0.0, "x"), (0.0, 181.0, "x"), (f64::NAN, 0.0, "x"), (0.0, 0.0, " ")] {
            assert_eq!(h.set_location(lat, lon, 5.0, at).unwrap_err().code, ErrorCode::BadJson);
        }
        assert!(h.location.is_none());
    }

    #[test]
    fn default_places_are_empty() {
        let h = handle();
        assert!(h.places.list().is_empty());
        assert!(h.places.resolve("Home").is_none());
    }

    // ---- S14: read of a place's Wikipedia article ----

    /// nearby (two places, one with a Wikipedia title), locate (a town with one) and navigate (one destination with one,
    /// one without), as the tools give them.
    fn s14_tools(h: &mut Handle) {
        h.register_tool(dummy("nearby", Box::new(|_, _| {
            Ok(ToolOutput::Json(json!({"category": "waterfall", "places": [
                {"address": "place:osm:w1", "name": "Shoshone Falls", "open_status": "Hours not known", "about": "Shoshone Falls is a waterfall.", "wikipedia": "Shoshone Falls"},
                {"address": "place:osm:w2", "name": "Pillar Falls", "open_status": "Hours not known"}]})))
        })));
        h.register_tool(dummy("locate", Box::new(|_, _| {
            Ok(ToolOutput::Json(json!({"address": "town:t1", "place_name": "Twin Falls, ID", "plus_code": "85GVH2W2+XX", "wikipedia": "Twin Falls, Idaho"})))
        })));
        for (name, address, wiki) in [("navigate", "nav:r1", true), ("navigate_other", "nav:r2", false)] {
            h.register_tool(dummy(name, Box::new(move |_, _| {
                let mut to = json!({"place_name": "Shoshone Falls", "state": "ID"});
                if wiki {
                    to["wikipedia"] = json!("Shoshone Falls");
                }
                Ok(ToolOutput::Json(json!({"address": address, "to_matched": to})))
            })));
        }
    }

    fn s14_numbers(h: &mut Handle, c: &mut Conversation) {
        call(h, c, "nearby", "{}"); // [1] Shoshone Falls, [2] Pillar Falls
        call(h, c, "locate", "{}"); // [3] Twin Falls
        call(h, c, "navigate", "{}"); // [4]
        call(h, c, "navigate_other", "{}"); // [5]
    }

    #[test]
    fn s14_read_of_a_place_without_a_wikipedia_zim_is_not_set_up_and_places_without_a_title_keep_the_s5_error() {
        let mut h = handle();
        s14_tools(&mut h);
        let mut c = Conversation::new();
        s14_numbers(&mut h, &mut c);
        let not_set_up = r#"{"ok":false,"error":{"type":"not_set_up","detail":"Wikipedia is not installed on this phone; the place's summary above is all there is"}}"#;
        for n in [1, 3, 4] {
            assert_eq!(call(&mut h, &mut c, "read", &format!(r#"{{"n":{n}}}"#))["content"], not_set_up, "[{n}]");
        }
        assert_eq!(
            call(&mut h, &mut c, "read", r#"{"n":2}"#)["content"],
            r#"{"ok":false,"error":{"type":"bad_arguments","detail":"[2] is a place result; everything about it is already shown above"}}"#
        );
        assert_eq!(
            call(&mut h, &mut c, "read", r#"{"n":5}"#)["content"],
            r#"{"ok":false,"error":{"type":"bad_arguments","detail":"[5] is a route result; everything about it is already shown above"}}"#
        );
        // the titles live with the conversation: an export carries them, an import reads them back
        let e = c.export_json();
        assert!(e.ends_with(r#","wiki_titles":{"nav:r1":"Shoshone Falls","place:osm:w1":"Shoshone Falls","town:t1":"Twin Falls, Idaho"}}"#), "{e}");
        let mut back = Conversation::import_json(&e).unwrap();
        assert_eq!(back.export_json(), e);
        assert_eq!(call(&mut h, &mut back, "read", r#"{"n":3}"#)["content"], not_set_up);
        // a conversation that never showed a title exports as it always did
        let mut plain = Conversation::new();
        call(&mut h, &mut plain, "navigate_other", "{}");
        assert!(!plain.export_json().contains("wiki_titles"));
    }

    /// The real Wikipedia ZIMs (CS_TEST_ZIM_DIR, e.g. E:\cache-data\zims: wikipedia_en_all_maxi_2026-02.zim,
    /// wikipedia_en_medicine_mini_2026-10.zim, www.ready.gov_en_2024-12.zim); skips without them.
    #[test]
    fn s14_read_opens_the_article_from_the_installed_wikipedia() {
        let Some(dir) = std::env::var("CS_TEST_ZIM_DIR").ok().filter(|d| !d.is_empty()) else {
            eprintln!("CS_TEST_ZIM_DIR not set: skipping");
            return;
        };
        let zim = |f: &str| json!({"kind": "zim", "path": format!("{dir}/{f}"), "builtin_index": false, "index_dir": std::env::temp_dir().join(format!("none-s14-{f}.idx")).to_string_lossy()});
        let open = |files: &[&str]| Handle::open(&json!({"sources": files.iter().map(|f| zim(f)).collect::<Vec<_>>()}).to_string()).unwrap();

        // the full Wikipedia: the article, in exactly the format of reading that article as a search result
        let mut h = open(&["www.ready.gov_en_2024-12.zim", "wikipedia_en_all_maxi_2026-02.zim"]);
        s14_tools(&mut h);
        let mut c = Conversation::new();
        s14_numbers(&mut h, &mut c);
        let wiki_id = h.wikipedia_zims()[0].id.clone();
        assert_eq!(h.wikipedia_zims().len(), 1, "ready.gov is not a Wikipedia");
        let place = call(&mut h, &mut c, "read", r#"{"n":1}"#)["content"].as_str().unwrap().to_string();
        assert!(place.starts_with("[1] Shoshone Falls\n"), "{place}");
        let mut d = Conversation::new();
        d.format(&json!([{"address": format!("zim:{wiki_id}/Shoshone_Falls"), "title": "Shoshone Falls", "snippet": ""}]).to_string()).unwrap();
        let hit = call(&mut h, &mut d, "read", r#"{"n":1}"#)["content"].as_str().unwrap().to_string();
        assert_eq!(place, hit);
        assert!(place.len() > 500 && place.contains("Snake River"), "{place}");
        // a town and a route destination open theirs the same way
        assert!(call(&mut h, &mut c, "read", r#"{"n":3}"#)["content"].as_str().unwrap().starts_with("[3] Twin Falls, Idaho\n"));
        assert!(call(&mut h, &mut c, "read", r#"{"n":4}"#)["content"].as_str().unwrap().starts_with("[4] Shoshone Falls\n"));

        // a smaller Wikipedia without the article: no_data with the title
        let mut h = open(&["wikipedia_en_medicine_mini_2026-10.zim"]);
        s14_tools(&mut h);
        let mut c = Conversation::new();
        s14_numbers(&mut h, &mut c);
        assert_eq!(
            call(&mut h, &mut c, "read", r#"{"n":1}"#)["content"],
            r#"{"ok":false,"error":{"type":"no_data","detail":"the installed Wikipedia has no article called \"Shoshone Falls\""}}"#
        );
        // ZIMs that are not Wikipedia: not_set_up
        let mut h = open(&["www.ready.gov_en_2024-12.zim"]);
        s14_tools(&mut h);
        let mut c = Conversation::new();
        s14_numbers(&mut h, &mut c);
        assert!(call(&mut h, &mut c, "read", r#"{"n":1}"#)["content"].as_str().unwrap().contains(r#""type":"not_set_up""#));
    }
}
