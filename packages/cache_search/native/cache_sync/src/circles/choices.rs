//! The local, proof-gated transaction for editing one group's sharing choices.

use super::*;
use crate::{group_sync::RosterHead, SyncEngine};
use cache_groups::GroupState;
use cache_notebook::ShareNotebook;
use serde_json::{json, Value};
use std::sync::atomic::Ordering;

#[derive(Debug, Clone, Copy)]
pub(crate) enum ChoiceError {
    ExchangeOff,
    GroupsOff,
    NotMember,
    InvalidDraft,
    UnknownItem,
    Stale,
    ProofRequired,
    Widening,
    Unavailable,
}

impl ChoiceError {
    pub(crate) fn json(self) -> Value {
        let (kind, message) = match self {
            Self::ExchangeOff => ("exchange_off", "Group exchange is unavailable"),
            Self::GroupsOff => ("groups_off", "Groups is switched off"),
            Self::NotMember => (
                "not_member",
                "This device is not a current member of the group",
            ),
            Self::InvalidDraft => ("invalid_draft", "Invalid share choices"),
            Self::UnknownItem => ("unknown_item", "The item is unknown in this kind"),
            Self::Stale => ("stale", "Preview the current choices again"),
            Self::ProofRequired => ("proof_required", "Confirm the owner check to widen sharing"),
            Self::Widening => ("widening", "Preview and confirm to widen sharing"),
            Self::Unavailable => ("unavailable", "Share choices are unavailable"),
        };
        json!({"error": message, "kind": kind})
    }
}

impl std::fmt::Display for ChoiceError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{self:?}")
    }
}

impl std::error::Error for ChoiceError {}

type ChoiceResult<T> = std::result::Result<T, ChoiceError>;

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Draft {
    enabled: bool,
    #[serde(default)]
    items: BTreeMap<ItemId, bool>,
    #[serde(default)]
    include_private: BTreeSet<ItemId>,
    #[serde(default)]
    settings_mode: SettingsMode,
    #[serde(default)]
    settings: BTreeSet<String>,
    #[serde(default)]
    key_names: BTreeSet<String>,
}

#[derive(Default, PartialEq, Eq)]
pub(super) struct NotebookChoices {
    pub(super) choices: BTreeMap<String, bool>,
    pub(super) public: BTreeSet<String>,
}

impl NotebookChoices {
    fn from_scope(scope: &CircleState) -> Self {
        Self {
            choices: scope.notebook_choices.clone(),
            public: scope.notebook_public_choices.clone(),
        }
    }

    fn as_draft(&self) -> (BTreeMap<ItemId, bool>, BTreeSet<ItemId>) {
        let items = self
            .choices
            .iter()
            .filter(|(_, on)| !**on)
            .map(|(id, on)| (ItemId(id.clone()), *on))
            .chain(self.public.iter().map(|id| (ItemId(id.clone()), true)))
            .collect();
        let include_private = self
            .choices
            .iter()
            .filter(|(_, on)| **on)
            .map(|(id, _)| ItemId(id.clone()))
            .collect();
        (items, include_private)
    }
}

#[derive(Serialize)]
struct Row {
    id: ItemId,
    name: String,
    size: u64,
    size_estimated: bool,
    private: bool,
    private_included: bool,
    saved_places: bool,
    selected: bool,
    would_send: bool,
}

struct FileChoice {
    name: String,
    size: u64,
    automatic: bool,
    sendable: bool,
    manifest: blake3::Hash,
}

enum Inventory<'a> {
    Files(BTreeMap<ItemId, FileChoice>),
    Notebooks(&'a [ShareNotebook]),
}

fn digest(value: &impl Serialize) -> blake3::Hash {
    blake3::hash(&serde_json::to_vec(value).expect("share choice data serializes"))
}

impl Inventory<'_> {
    fn rows(&self, scope: &CircleState) -> Vec<Row> {
        match self {
            Self::Files(items) => items
                .iter()
                .map(|(id, item)| {
                    let selected = scope.selection.enabled
                        && scope
                            .selection
                            .items
                            .get(id)
                            .copied()
                            .unwrap_or(item.automatic);
                    Row {
                        id: id.clone(),
                        name: item.name.clone(),
                        size: item.size,
                        size_estimated: false,
                        private: false,
                        private_included: false,
                        saved_places: false,
                        selected,
                        would_send: selected && item.sendable,
                    }
                })
                .collect(),
            Self::Notebooks(books) => {
                let Audience::Group(group) = scope.circle.audience else {
                    unreachable!()
                };
                let group = data_encoding::HEXLOWER.encode(&group);
                books
                    .iter()
                    .map(|book| {
                        let uuid = notebook_id(book, &group);
                        let choice = scope.notebook_choice(&uuid);
                        let private_included = choice == Some(true);
                        let public_included = scope.explicitly_shares_public_notebook(&uuid);
                        let eligible_origin =
                            |origin: Option<&str>| origin.is_none_or(|origin| origin == group);
                        let selected = scope.selection.enabled
                            && choice != Some(false)
                            && (private_included
                                || !book.private
                                    && (public_included
                                        || eligible_origin(book.origin.as_deref())));
                        let size = book
                            .entries
                            .iter()
                            .filter(|entry| {
                                (private_included || book.private || !entry.private)
                                    && (private_included
                                        || public_included
                                        || eligible_origin(entry.origin.as_deref()))
                            })
                            .fold(book.definition_bytes, |sum, entry| {
                                sum.saturating_add(entry.bytes)
                            });
                        Row {
                            id: ItemId(uuid),
                            name: book.name.clone(),
                            size,
                            size_estimated: true,
                            private: book.private,
                            private_included,
                            saved_places: book.places,
                            selected,
                            would_send: selected,
                        }
                    })
                    .collect()
            }
        }
    }

    fn fingerprint(&self) -> blake3::Hash {
        match self {
            Self::Files(items) => digest(
                &items
                    .iter()
                    .map(|(id, item)| {
                        (
                            id,
                            &item.name,
                            item.size,
                            item.automatic,
                            item.sendable,
                            item.manifest.as_bytes(),
                        )
                    })
                    .collect::<Vec<_>>(),
            ),
            Self::Notebooks(books) => digest(&books),
        }
    }
}

fn notebook_id(book: &ShareNotebook, group: &str) -> String {
    if book.places {
        cache_notebook::group_places_uuid(group)
    } else {
        book.id.clone()
    }
}

impl State {
    /// Caller holds the catalogue lock until the change is persisted. The
    /// native setter and the local JSON transaction share these side effects.
    pub(super) fn set_selection(
        &mut self,
        circle: Circle,
        selection: Selection,
        notebooks: Option<NotebookChoices>,
        consume_preview: bool,
    ) -> Result<bool> {
        ensure!(
            circle.is_group(),
            "legacy linked selections use the linked share settings"
        );
        ensure!(
            circle.kind == Kind::ApiKeys || selection.key_names.is_empty(),
            "key names need an API keys circle"
        );
        ensure!(
            circle.kind == Kind::Settings
                || (selection.settings_mode == SettingsMode::Off && selection.settings.is_empty()),
            "settings choices need a Settings circle"
        );
        ensure!(
            selection.items.iter().all(|(id, on)| self
                .items
                .get(id)
                .is_some_and(|i| i.kind == circle.kind)
                || self
                    .get(circle)
                    .is_some_and(|scope| scope.selection.items.get(id) == Some(on))),
            "selection contains an unknown item or a different kind"
        );
        let scope = self.get_or_insert(circle);
        let notebook_changed = notebooks
            .as_ref()
            .is_some_and(|new| *new != NotebookChoices::from_scope(scope));
        let changed = scope.selection != selection || notebook_changed;
        if !changed && !consume_preview {
            return Ok(false);
        }
        let settings_direction_changed = circle.kind == Kind::Settings
            && (scope.selection.enabled, scope.selection.settings_mode)
                != (selection.enabled, selection.settings_mode);
        let notebook_projection_changed = circle.kind == Kind::Notebooks
            && (scope.selection.enabled != selection.enabled || notebook_changed);
        scope.restrict_received(&selection);
        scope.selection = selection;
        scope.selection_generation = rand::random();
        if let Some(notebooks) = notebooks {
            scope.notebook_choices = notebooks.choices;
            scope.notebook_public_choices = notebooks.public;
        }
        if notebook_projection_changed {
            // Old signed projections can include rows allowed by the former
            // choice. Rebuild them before offering any affected bytes again.
            for item in self.items.values_mut().filter(|item| {
                !item.incoming
                    && matches!(&item.origin, Origin::Group(src) if src.circle == circle)
                    && notebooks::unit(&item.manifest.files).is_some()
            }) {
                item.available = false;
            }
        }
        self.release_root_origins(|state, id, source| {
            source.circle == circle
                && state.get(circle).is_some_and(|scope| {
                    !scope.selection.enabled || scope.selection.items.get(id) == Some(&false)
                })
        });
        if let (true, Audience::Group(group)) = (settings_direction_changed, circle.audience) {
            self.get_or_insert(Circle::group(group, Kind::ApiKeys))
                .selection_generation = rand::random();
        }
        self.refresh(Some(circle));
        Ok(notebook_projection_changed)
    }
}

impl SyncEngine {
    /// Attach the app's own store from the trusted engine-open config.
    pub fn with_group_notebook_db(self, path: Option<PathBuf>) -> Self {
        if self.inner.group_exchange {
            if let Some(path) = path {
                let _ = self.inner.circles.group_notebook_db.set(path);
            }
        }
        self
    }
}

impl Catalogue {
    pub(super) fn selection_committed(&self, circle: Circle, notebook_projection_changed: bool) {
        if notebook_projection_changed {
            self.notebook_projected.lock().unwrap().remove(&circle);
            self.notebook_revision.fetch_add(1, Ordering::Relaxed);
            self.group_wake.notify_one();
        }
    }

    fn notebook_inventory(&self) -> ChoiceResult<Vec<ShareNotebook>> {
        let mut books = self.group_notebook_db.get().map_or_else(
            || Ok(Vec::new()),
            |path| cache_notebook::share_inventory(path).map_err(|_| ChoiceError::Unavailable),
        )?;
        books.sort_by(|a, b| a.id.cmp(&b.id));
        Ok(books)
    }

    fn inventory<'a>(
        &self,
        state: &State,
        circle: Circle,
        books: &'a [ShareNotebook],
    ) -> Inventory<'a> {
        if circle.kind == Kind::Notebooks {
            return Inventory::Notebooks(books);
        }
        let rejected = packages::package_rejections(state);
        let files = state
            .items
            .iter()
            .filter(|(_, item)| item.kind == circle.kind && !item.deleted)
            .map(|(id, item)| {
                let manifest = item.group_manifest();
                let name = self.choice_title(state, id, item, &rejected);
                let mut files = serving::files(item).map(|(file, _)| file).peekable();
                let sendable = item.group_available()
                    && !state.root_issues.contains_key(id)
                    && !(item.incoming
                        && matches!(&item.origin, Origin::Group(source) if source.circle == circle))
                    && !packages::manifest_rejected_at(
                        manifest,
                        &rejected,
                        state.root_component_paths.get(id),
                    )
                    && files.peek().is_some();
                let size = files.fold(0u64, |sum, file| sum.saturating_add(file.entry.size));
                (
                    id.clone(),
                    FileChoice {
                        name,
                        size,
                        automatic: item.selected_by_default(circle),
                        sendable,
                        manifest: digest(manifest),
                    },
                )
            })
            .collect();
        Inventory::Files(files)
    }

    fn share_state(
        &self,
        state: &State,
        group: &GroupState,
        books: ChoiceResult<&[ShareNotebook]>,
    ) -> Value {
        let kinds: Vec<_> = bridge::KINDS.into_iter().map(|kind| {
            let circle = Circle::group(group.id(), kind);
            let empty = CircleState::new(circle);
            let scope = state.get(circle).unwrap_or(&empty);
            let (items, include_private) = if kind == Kind::Notebooks {
                NotebookChoices::from_scope(scope).as_draft()
            } else {
                (scope.selection.items.clone(), BTreeSet::new())
            };
            let rows: Vec<_> = self.inventory(state, circle, books.unwrap_or_default()).rows(scope)
                .into_iter().filter(|row| row.selected).collect();
            json!({
                "kind": bridge::kind_name(kind), "enabled": scope.selection.enabled,
                "selection_generation": data_encoding::HEXLOWER.encode(&scope.selection_generation),
                "items": rows, "item_choices": items, "include_private": include_private,
                "settings_mode": scope.selection.settings_mode, "settings": scope.selection.settings, "key_names": scope.selection.key_names,
                "inventory_available": kind != Kind::Notebooks || books.is_ok(),
            })
        }).collect();
        json!({"group": data_encoding::HEXLOWER.encode(&group.id()), "roster_version": group.chain.head().version, "kinds": kinds})
    }

    fn preview_token(
        &self,
        state: &State,
        group: &GroupState,
        kind: Kind,
        draft: &Draft,
        inventory: &Inventory<'_>,
    ) -> blake3::Hasher {
        let mut token = blake3::Hasher::new_keyed(&self.share_preview_key);
        token.update(b"Cache group share choices v1\0");
        let generations = bridge::KINDS.map(|k| {
            state
                .get(Circle::group(group.id(), k))
                .map_or([0; 16], |scope| scope.selection_generation)
        });
        token.update(
            digest(&(
                group.id(),
                RosterHead::from(group.chain.head()),
                group.sync_generation(),
                generations,
                kind,
                draft,
            ))
            .as_bytes(),
        );
        if let Some(scope) = state.get(Circle::group(group.id(), kind)) {
            token.update(digest(&scope.notebook_aliases).as_bytes());
        }
        token.update(inventory.fingerprint().as_bytes());
        token
    }
}

impl Draft {
    fn policy(
        &self,
        scope: &CircleState,
        inventory: &Inventory<'_>,
    ) -> ChoiceResult<(Selection, Option<NotebookChoices>)> {
        let kind = scope.circle.kind;
        if (kind != Kind::Settings
            && (self.settings_mode != SettingsMode::Off || !self.settings.is_empty()))
            || (kind != Kind::ApiKeys && !self.key_names.is_empty())
            || (kind != Kind::Notebooks && !self.include_private.is_empty())
        {
            return Err(ChoiceError::InvalidDraft);
        }
        let mut selection = Selection {
            enabled: self.enabled,
            items: self.items.clone(),
            settings_mode: self.settings_mode,
            settings: self.settings.clone(),
            key_names: self.key_names.clone(),
        };
        match inventory {
            Inventory::Files(items) => {
                if !self.items.iter().all(|(id, on)| {
                    items.contains_key(id) || scope.selection.items.get(id) == Some(on)
                }) {
                    return Err(ChoiceError::UnknownItem);
                }
                if !self.enabled {
                    selection = Selection {
                        enabled: false,
                        ..scope.selection.clone()
                    };
                }
                Ok((selection, None))
            }
            Inventory::Notebooks(books) => {
                let Audience::Group(group) = scope.circle.audience else {
                    unreachable!()
                };
                let group = data_encoding::HEXLOWER.encode(&group);
                let known: BTreeSet<_> =
                    books.iter().map(|book| notebook_id(book, &group)).collect();
                if !self.items.keys().chain(&self.include_private).all(|id| {
                    known.contains(id.as_str())
                        || scope.notebook_choices.contains_key(id.as_str())
                        || scope.notebook_public_choices.contains(id.as_str())
                }) {
                    return Err(ChoiceError::UnknownItem);
                }
                if !self.enabled {
                    let selection = Selection {
                        enabled: false,
                        ..scope.selection.clone()
                    };
                    return Ok((selection, Some(NotebookChoices::from_scope(scope))));
                }
                let mut notebooks = NotebookChoices::default();
                for (id, on) in &self.items {
                    if *on {
                        // An ordinary public book already participates by default.
                        // Keep an explicit tick for books introduced by another group.
                        if books.iter().any(|book| {
                            notebook_id(book, &group) == id.0
                                && book.origin.as_ref().is_some_and(|origin| *origin != group)
                        }) || scope.notebook_public_choices.contains(id.as_str())
                        {
                            notebooks.public.insert(id.0.clone());
                        }
                    } else {
                        notebooks.choices.insert(id.0.clone(), false);
                    }
                }
                for id in &self.include_private {
                    if self.items.get(id) != Some(&false) {
                        notebooks.choices.insert(id.0.clone(), true);
                    }
                }
                selection.items.clear();
                Ok((selection, Some(notebooks)))
            }
        }
    }
}

fn directions(mode: SettingsMode) -> (bool, bool) {
    match mode {
        SettingsMode::Off => (false, false),
        SettingsMode::Match => (true, true),
        SettingsMode::SendMine => (true, false),
        SettingsMode::TakeTheirs => (false, true),
    }
}

fn widens(before: &CircleState, after: &CircleState, inventory: &Inventory<'_>) -> bool {
    let prior = &before.selection;
    let next = &after.selection;
    if !next.enabled {
        return false;
    }
    let (sent, received) = directions(prior.settings_mode);
    let (send, receive) = directions(next.settings_mode);
    !prior.enabled
        || (send && !sent)
        || (receive && !received)
        || !next.settings.is_subset(&prior.settings)
        || !next.key_names.is_subset(&prior.key_names)
        || prior
            .items
            .iter()
            .any(|(id, on)| !*on && next.items.get(id) != Some(&false))
        || before
            .notebook_choices
            .iter()
            .any(|(id, on)| !*on && after.notebook_choices.get(id) != Some(&false))
        || after
            .notebook_choices
            .iter()
            .any(|(id, on)| *on && before.notebook_choices.get(id) != Some(&true))
        || !after
            .notebook_public_choices
            .is_subset(&before.notebook_public_choices)
        || inventory
            .rows(before)
            .iter()
            .zip(inventory.rows(after))
            .any(|(a, b)| b.selected && !a.selected)
}

pub(crate) fn call(
    catalogue: &Catalogue,
    group: &GroupState,
    method: &str,
    args: &Value,
) -> ChoiceResult<Value> {
    if !catalogue.bridge_available() {
        return Err(ChoiceError::Unavailable);
    }
    if method == "group_share_state" {
        let state = catalogue.state.lock().unwrap();
        let books = catalogue.notebook_inventory();
        return Ok(catalogue.share_state(&state, group, books.as_deref().map_err(|e| *e)));
    }
    let name = args["kind"].as_str().ok_or(ChoiceError::InvalidDraft)?;
    let kind = bridge::KINDS
        .into_iter()
        .find(|kind| bridge::kind_name(*kind) == name)
        .ok_or(ChoiceError::InvalidDraft)?;
    let draft: Draft =
        serde_json::from_value(args["draft"].clone()).map_err(|_| ChoiceError::InvalidDraft)?;
    let circle = Circle::group(group.id(), kind);
    let previewing = method == "group_share_preview";
    let committing = method == "group_share_commit";
    let evaluate = |state: &State, inventory: &Inventory<'_>| {
        if committing {
            let mut token = [0; 48];
            let decoded = args["preview"]
                .as_str()
                .filter(|hex| hex.len() == token.len() * 2)
                .and_then(|hex| {
                    data_encoding::HEXLOWER
                        .decode_mut(hex.as_bytes(), &mut token)
                        .ok()
                });
            if decoded != Some(token.len()) {
                return Err(ChoiceError::Stale);
            }
            let mut expected = catalogue.preview_token(state, group, kind, &draft, inventory);
            expected.update(&token[..16]);
            if !crate::ct_eq(&token[16..], expected.finalize().as_bytes()) {
                return Err(ChoiceError::Stale);
            }
        }
        let empty = CircleState::new(circle);
        let current = state.get(circle).unwrap_or(&empty);
        let (selection, notebooks) = draft.policy(current, inventory)?;
        let mut proposed = CircleState::new(circle);
        proposed.selection = selection;
        proposed
            .notebook_aliases
            .clone_from(&current.notebook_aliases);
        if let Some(choices) = &notebooks {
            proposed.notebook_choices.clone_from(&choices.choices);
            proposed.notebook_public_choices.clone_from(&choices.public);
        }
        let widening = widens(current, &proposed, inventory);
        if widening && !previewing {
            if !committing {
                return Err(ChoiceError::Widening);
            }
            if args["owner_checked"].as_bool() != Some(true) {
                return Err(ChoiceError::ProofRequired);
            }
        }
        Ok((proposed, notebooks, widening))
    };
    if previewing {
        let state = catalogue.state.lock().unwrap();
        let books = if kind == Kind::Notebooks {
            catalogue.notebook_inventory()?
        } else {
            Vec::new()
        };
        let inventory = catalogue.inventory(&state, circle, &books);
        let (proposed, _, widening) = evaluate(&state, &inventory)?;
        let mut rows = inventory.rows(&proposed);
        rows.sort_by(|a, b| a.id.cmp(&b.id));
        let total = rows
            .iter()
            .filter(|row| row.would_send)
            .fold(0u64, |sum, row| sum.saturating_add(row.size));
        let generation = state
            .get(circle)
            .map_or([0; 16], |scope| scope.selection_generation);
        let nonce: [u8; 16] = rand::random();
        let mut preview = catalogue.preview_token(&state, group, kind, &draft, &inventory);
        preview.update(&nonce);
        let preview = format!(
            "{}{}",
            data_encoding::HEXLOWER.encode(&nonce),
            preview.finalize().to_hex()
        );
        return Ok(json!({
            "group": data_encoding::HEXLOWER.encode(&group.id()), "kind": name, "enabled": draft.enabled,
            "roster_version": group.chain.head().version, "selection_generation": data_encoding::HEXLOWER.encode(&generation),
            "items": rows, "total_bytes": total, "new_items_included": draft.enabled && crate::group_serving::serves_kind(kind),
            "places_warning": rows.iter().any(|row| row.would_send && row.saved_places),
            "settings_mode": proposed.selection.settings_mode, "settings": proposed.selection.settings, "key_names": proposed.selection.key_names,
            "widening": widening, "preview": preview,
        }));
    }
    let (reply, projection_changed) = catalogue
        .change(|state| {
            let books = catalogue.notebook_inventory();
            let book_rows = books.as_deref().map_err(|e| *e);
            if kind == Kind::Notebooks && draft.enabled {
                book_rows?;
            }
            let inventory = catalogue.inventory(state, circle, book_rows.unwrap_or_default());
            let (proposed, notebooks, _) = evaluate(state, &inventory)?;
            let changed = state.set_selection(circle, proposed.selection, notebooks, committing)?;
            Ok((catalogue.share_state(state, group, book_rows), changed))
        })
        .map_err(|error| {
            error
                .downcast_ref::<ChoiceError>()
                .copied()
                .unwrap_or(ChoiceError::Unavailable)
        })?;
    catalogue.selection_committed(circle, projection_changed);
    Ok(reply)
}
