//! Pull scoped views and install complete packages from current group offers.

use super::*;
use crate::{
    circles::{Audience, Circle, DeleteActor, Folder, GroupTransfer, MemberStamp, RootRetirement},
    group_serving::{Cursor, PageOptions, Publication, Query, Record, RecordOperation, Reply, ViewRevision, WindowLimits, WindowRequest, VIEW_CHANGED},
    group_sync::{Asker, Compatibility, Operation, Refused, Request, Resource, ScopeGeneration},
};
use anyhow::{ensure, Context};
use cache_rns::{blobs::CHUNK, GroupRoute};
use cache_store::{keys::PublicKey, ChunkRanges, Status};
use std::ops::{Bound, RangeBounds};

const MAX_PARALLEL_PEERS: usize = 4;

#[derive(Clone, Copy)]
struct Target {
    peer: PublicKey,
    request: Request,
    member: MemberStamp,
}

pub(crate) struct ReceivedView {
    pub peer: PublicKey,
    pub request: Request,
    pub generation: ScopeGeneration,
    pub member: MemberStamp,
    pub view: ViewRevision,
    pub fresh: bool,
    pub linked: bool,
    pub actor: DeleteActor,
    pub inline_cap: Option<u64>,
    pub publications: BTreeMap<Publication, Vec<Record>>,
}

struct CurrentView {
    target: Target,
    generation: ScopeGeneration,
    view: ViewRevision,
    route: GroupRoute,
    provider_limits: WindowLimits,
    notice: u64,
}

impl Target {
    fn authorize(self, engine: &Inner, operation: Operation<'_>, bound: Option<ScopeGeneration>) -> Result<ScopeGeneration> {
        Ok(engine.authorize_group_sync(Asker::Member(self.peer), self.request, operation, bound)?)
    }

    async fn ask(self, engine: &Inner, generation: ScopeGeneration, query: Query) -> Result<(Reply, GroupRoute, Option<WindowLimits>)> {
        engine.request_group_data(self.peer, self.request, generation, query).await
    }
}

impl CurrentView {
    async fn confirm(&self, engine: &Inner) -> Result<GroupRoute> {
        let (Reply::Summary(view), route, _) = self.target.ask(engine, self.generation, Query::Summary).await? else {
            bail!(Refused)
        };
        ensure!(view == self.view, VIEW_CHANGED);
        Ok(route)
    }
}

impl Inner {
    pub(crate) async fn group_transfer_loop(self: Arc<Self>) {
        #[cfg(feature = "test-hooks")]
        if self.dir.join("no-group-auto").exists() {
            return;
        }
        if !self.group_inventory_ready.load(Ordering::Acquire) {
            self.group_inventory_start.notified().await;
        }
        let mut notices = BTreeMap::new();
        while !self.stop.load(Ordering::Relaxed) {
            if let Err(error) = self.group_transfer_round(&mut notices).await {
                self.note(format!("Group sync could not save its local view: {error:#}"));
            }
            tokio::select! {
                _ = tokio::time::sleep(self.every) => (),
                _ = self.circles.group_wake.notified() => (),
                _ = self.wake.notified(), if self.group_only => (),
            }
        }
    }

    async fn group_transfer_round(self: &Arc<Self>, sent: &mut BTreeMap<(Circle, PublicKey), ViewRevision>) -> Result<()> {
        {
            let _writer = self.round.lock().await;
            if self.stop.load(Ordering::Relaxed) {
                return Ok(());
            }
            if self.group_only && self.store_ready.load(Ordering::SeqCst) {
                // The regular Linked round is absent, so refresh group inventory here.
                if let Err(error) = self.rescan_circle_items().await {
                    self.note(format!("Group inventory roots could not be refreshed: {error:#}"));
                }
            } else {
                let engine = self.clone();
                tokio::task::spawn_blocking(move || {
                    if let Err(error) = engine.circles.rescan_rooted_groups(&engine.stop) {
                        engine.note(format!("Group inventory roots could not be refreshed: {error:#}"));
                    }
                    for note in engine.circles.take_root_notes() { engine.note(note); }
                }).await?;
            }
        }
        if self.stop.load(Ordering::Relaxed) {
            return Ok(());
        }
        let engine = self.clone();
        if let Err(error) = tokio::task::spawn_blocking(move || engine.circles.refresh_package_indexes()).await? {
            self.note(format!("Group package indexes could not be refreshed: {error:#}"));
        }
        let circles = self.circles.group_exchange_circles();
        if circles.is_empty() || !self.may_use_network() || !self.store_ready.load(Ordering::SeqCst) || self.net.group_rid().is_none() {
            let _one = self.round.lock().await;
            self.finish_group_deletes().await;
            return Ok(());
        }
        let members = self.reconcile_group_routes()?;
        sent.retain(|(circle, peer), _| match circle.audience {
            Audience::Group(group) => members.get(&group).is_some_and(|roster| roster.contains_key(&peer.to_string())),
            Audience::Linked => false,
        });
        let mut jobs = Vec::new();
        for (circle, receive) in circles {
            let Audience::Group(group) = circle.audience else { continue };
            let Some(roster) = members.get(&group) else { continue };
            let Some((head, peers)) = self.group_sync_status(group) else { continue };
            for row in peers {
                let Some(member) = roster.get(&row.device.to_string()) else { continue };
                jobs.push((group, circle, receive, head, row, *member));
            }
        }

        // Slow or offline peers cannot hold up all the other circle views.
        let mut waiting = jobs.into_iter();
        let mut batch = tokio::task::JoinSet::new();
        let mut current = Vec::new();
        loop {
            while batch.len() < MAX_PARALLEL_PEERS {
                let Some((group, circle, receive, head, row, member)) = waiting.next() else { break };
                let engine = self.clone();
                let prior_notice = sent.get(&(circle, row.device)).copied();
                batch.spawn(async move {
                    let compatibility = match row.compatibility {
                        Compatibility::Unknown => engine.probe_group_sync(group, row.device).await,
                        known => known,
                    };
                    let Compatibility::Compatible { version } = compatibility else { return None };
                    let target = Target { peer: row.device, member, request: Request { circle, head, version } };
                    let notice = engine.send_group_hint(target, prior_notice).await.ok().flatten();
                    let offer = if receive {
                        match engine.pull_group_view(target).await {
                            Ok(view) => Some(view),
                            Err(error) => {
                                engine.trace_group_attempt("pull", &error);
                                None
                            }
                        }
                    } else { None };
                    Some((target, notice, offer))
                });
            }
            let Some(result) = batch.join_next().await else { break };
            if let Ok(Some((target, notice, offer))) = result {
                if let Some(view) = notice {
                    sent.insert((target.request.circle, target.peer), view);
                }
                if let Some(view) = offer {
                    current.push(view);
                }
            }
        }

        current.sort_by_key(|view| (view.target.request.circle, view.target.peer));
        {
            let _one = self.round.lock().await;
            self.finish_group_deletes().await;
        }
        let linked = self.active_linked_folders();
        for view in &current {
            if !self.may_use_network() { break; }
            for transfer in self.circles.group_transfers(view.target.request.circle, view.target.peer, view.generation, view.view, &linked) {
                if let Err(error) = self.install_group_item(view, &transfer).await {
                    self.trace_group_attempt("install", &error);
                    // Keep the mirror and any verified ranges. A later round
                    // makes a new scoped request to an admitted provider.
                }
            }
        }
        let _one = self.round.lock().await;
        self.finish_group_root_writes().await;
        Ok(())
    }

    fn trace_group_attempt(&self, operation: &str, error: &anyhow::Error) {
        #[cfg(feature = "test-hooks")]
        if self.dir.join("trace-group-transfer").exists() {
            self.note(format!("Group {operation} deferred: {error:#}"));
        }
        #[cfg(not(feature = "test-hooks"))]
        let _ = (operation, error);
    }

    async fn send_group_hint(&self, target: Target, prior: Option<ViewRevision>) -> Result<Option<ViewRevision>> {
        let (view, generation) = self.sending_view(target.peer, target.request)?;
        if prior == Some(view) {
            return Ok(None);
        }
        let (Reply::Notice, _, _) = target.ask(self, generation, Query::Notice { view }).await? else {
            bail!(Refused);
        };
        Ok(Some(view))
    }

    async fn pull_group_view(&self, target: Target) -> Result<CurrentView> {
        let generation = target.authorize(self, Operation::Receive(Resource::View), None)?;
        for _ in 0..3 {
            let notice = self.circles.group_hint(target.request.circle, target.peer);
            let (Reply::Summary(view), route, limits) = target.ask(self, generation, Query::Summary).await.context("reading the group summary")? else {
                bail!(Refused);
            };
            let provider_limits = limits.unwrap_or(WindowLimits { chunks: cache_rns::speed::BLE_MIN_WINDOW_CHUNKS, byte_cap: None });
            let known = self.circles.received_view(target.request.circle, target.peer, generation);
            if known == Some(view) {
                return Ok(CurrentView { target, generation, view, route, provider_limits, notice });
            }
            let known = known.filter(|known| known.epoch == view.epoch && known.fp == view.fp
                && known.revision <= view.revision);
            let Audience::Group(group) = target.request.circle.audience else { bail!(Refused) };
            let mut snapshot = ReceivedView {
                peer: target.peer, request: target.request, generation, member: target.member, view,
                fresh: known.is_none(), linked: !self.group_only && self.contact_allowed(&target.peer.to_string()),
                actor: self.group_delete_actor(group, &target.peer.to_string()),
                inline_cap: None, publications: BTreeMap::new(),
            };
            match self.read_group_pages(target, route, known, &mut snapshot).await {
                Err(error) if error.to_string() == VIEW_CHANGED => continue,
                result => result?,
            }
            self.with_group_sync(Asker::Member(target.peer), target.request, Operation::Receive(Resource::View), Some(generation), |_| {
                self.circles.accept_group_view(snapshot)
            })?;
            return Ok(CurrentView { target, generation, view, route, provider_limits, notice });
        }
        bail!(VIEW_CHANGED)
    }

    async fn read_group_pages(&self, target: Target, route: GroupRoute, prior: Option<ViewRevision>, snapshot: &mut ReceivedView) -> Result<()> {
        let view = snapshot.view;
        let generation = snapshot.generation;
        let max = self.page_ask(crate::rns_transport::speed_of(route.speed));
        if prior.is_none() {
            let mut cursor = Cursor::default();
            loop {
                let query = Query::List { view: Some(view), page: PageOptions { cursor, max, inline: true } };
                let (Reply::List(_, page), route, _) = target.ask(self, generation, query).await? else { bail!(Refused) };
                self.collect_group_records(snapshot, route, page.records, false);
                let Some(next) = page.next else { break };
                cursor = next;
            }
        }
        // A fresh list has no retirement markers. Replay the current epoch's
        // retained markers from the beginning without collecting the files twice.
        let mut cursor = prior.map_or_else(|| Cursor { epoch: Some(view.epoch), ..Default::default() }, ViewRevision::cursor);
        loop {
            let query = Query::Changes { view, page: PageOptions { cursor, max, inline: prior.is_some() } };
            let (Reply::Changes(_, page), route, _) = target.ask(self, generation, query).await? else { bail!(Refused) };
            self.collect_group_records(snapshot, route, page.records, prior.is_none());
            let Some(next) = page.next else { return Ok(()) };
            cursor = next;
        }
    }

    fn collect_group_records(&self, snapshot: &mut ReceivedView, route: GroupRoute, records: Vec<Record>, markers_only: bool) {
        if let Some(cap) = route.byte_cap {
            snapshot.inline_cap = Some(snapshot.inline_cap.map_or(cap, |old| old.min(cap)));
        }
        for mut record in records {
            if markers_only && record.operation == RecordOperation::Upsert {
                continue;
            }
            if record.file.as_ref().is_some_and(|file| !self.group_inline_allowed(route, file)
                || excluded(self.skip(file.component.folder().name()), &file.relative_path))
            {
                record.inline = None;
            }
            snapshot.publications.entry(record.publication.clone()).or_default().push(record);
        }
    }

    fn validate_transfer(&self, view: &CurrentView, transfer: &GroupTransfer) -> Result<()> {
        ensure!(self.may_use_network(), Refused);
        view.target.authorize(self, Operation::Receive(Resource::View), Some(view.generation))?;
        ensure!(self.circles.group_view_current(transfer.circle, transfer.peer, view.notice, transfer.view), VIEW_CHANGED);
        Ok(self.circles.validate_group_transfer(transfer)?)
    }

    async fn install_group_item(self: &Arc<Self>, view: &CurrentView, transfer: &GroupTransfer) -> Result<()> {
        self.validate_transfer(view, transfer).context("initial admission")?;
        for file in &transfer.manifest.files {
            // Inventory and linked exclusions also protect the usual native
            // destinations of these file kinds.
            ensure!(!excluded(self.skip(file.folder.name()), &file.path), Refused);
        }
        let hashes = transfer.offer.rows.iter().filter_map(|row| row.file.as_ref().map(|file| file.hash));
        let _keep = WantedGroupFiles::new(&self.group_wanted, hashes);
        let space_path = self.dir.join("store");
        let destination = self.circles.group_stage_root(&transfer.manifest);
        let stage_path = destination.clone().unwrap_or_else(|| self.dir.join(circles::PRIVATE_ITEMS).join("items"));
        let same_volume = space::same_volume(&space_path, &stage_path);
        let (download, staging) = self.group_remaining_bytes(transfer, same_volume)?;
        let mut reservation = self.reserve_group_volume(transfer, &space_path, download)?;
        let mut stage_reservation = self.reserve_group_volume(transfer, &stage_path, staging)?;
        let mut root_reservations = Vec::new();
        if let Some(root) = &destination {
            for (path, bytes) in self.circles.group_stage_sizes(&transfer.manifest, root) {
                if path != stage_path {
                    let reservation = self.reserve_group_volume(transfer, &path, bytes)?;
                    root_reservations.push((path, reservation));
                }
            }
        }
        self.circles.set_group_waiting(transfer, false)?;
        let mut route = view.route;
        for row in &transfer.offer.rows {
            self.fetch_group_file(view, transfer, row, &mut route, &mut reservation).await.context("fetching an admitted file")?;
        }
        view.confirm(self).await?;
        self.validate_transfer(view, transfer)?;
        self.check_group_space(transfer)?;
        self.check_group_volume(transfer, &stage_path)?;
        let stage = match destination {
            Some(root) => self.circles.begin_group_root_install(&root)?,
            None => self.circles.begin_group_install()?,
        };
        let engine = self.clone();
        let transfer = transfer.clone();
        let target = view.target;
        let generation = view.generation;
        let notice = view.notice;
        let check_stage = stage_path.clone();
        let (transfer, stage) = tokio::task::spawn_blocking(move || {
            let files = transfer.manifest.files.iter();
            let last = |file: &&crate::circles::ManifestFile| {
                crate::circles::packages::published_last(file.folder, &file.path)
            };
            for file in files.clone().filter(|file| !last(file)).chain(files.filter(last)) {
                target.authorize(&engine, Operation::Receive(Resource::View), Some(generation))?;
                engine.circles.validate_group_transfer(&transfer)?;
                ensure!(engine.circles.group_view_current(transfer.circle, transfer.peer, notice, transfer.view), VIEW_CHANGED);
                engine.check_group_volume(&transfer, &stage_path)?;
                let hash = file.entry.hash.parse()?;
                let movable = same_volume && engine.store.raw().file_path(&hash).is_some_and(|(_, owned)| owned);
                engine.circles.stage_group_file(&stage, file, hash, engine.store.raw())?;
                if !movable {
                    stage_reservation.consume(file.entry.size);
                }
                #[cfg(feature = "test-hooks")]
                if engine.dir.join("fail-group-install").exists() {
                    std::fs::write(engine.dir.join("group-install-interrupted"), b"staged")?;
                    // Model a process stop that cannot run StagedItem::drop.
                    std::mem::forget(stage);
                    bail!("test: group install stopped during staging");
                }
            }
            engine.check_group_volume(&transfer, &stage_path)?;
            engine.check_group_space(&transfer)?;
            let sealed = engine.circles.seal_group_install(&transfer, stage)?;
            Ok((transfer, sealed))
        }).await??;
        view.confirm(self).await?;
        let engine = self.clone();
        // Rotate the catalogue and repair any linked root under the same
        // writer lock its own scan and apply code uses.
        let _one = self.round.lock().await;
        tokio::task::spawn_blocking(move || {
            ensure!(engine.may_use_network(), Refused);
            engine.check_group_volume(&transfer, &check_stage)?;
            for (path, _) in &root_reservations {
                engine.check_group_volume(&transfer, path)?;
            }
            engine.check_group_space(&transfer)?;
            engine.with_group_sync(Asker::Member(target.peer), target.request, Operation::Receive(Resource::View), Some(generation), |_| {
                ensure!(engine.circles.group_view_current(transfer.circle, transfer.peer, notice, transfer.view), VIEW_CHANGED);
                let _update = engine.linked_offer_updates.lock().unwrap();
                let attached = engine.attached_roots();
                engine.circles.commit_group_install(&transfer, stage, &engine.active_linked_folders(), &attached)?;
                Ok(())
            })
        }).await??;
        Ok(())
    }

    fn group_remaining_bytes(&self, transfer: &GroupTransfer, same_volume: bool) -> Result<(u64, u64)> {
        let mut unique = BTreeMap::<_, (u64, u64, bool, u64)>::new();
        for row in &transfer.offer.rows {
            let Some(file) = &row.file else { continue };
            if let Some((_, _, _, copies)) = unique.get_mut(&file.hash) {
                *copies += 1;
                continue;
            }
            let (available, movable) = match self.store.raw().status(&file.hash)? {
                Status::Complete { size } if size == file.size => {
                    (file.size, self.store.raw().file_path(&file.hash).is_some_and(|(_, owned)| owned))
                }
                Status::Partial { size, have } if size == file.size => (have.iter().map(|range| {
                    let start = match range.start_bound() {
                        Bound::Included(chunk) => chunk.0,
                        Bound::Excluded(chunk) => chunk.0.saturating_add(1),
                        Bound::Unbounded => 0,
                    };
                    let end = match range.end_bound() {
                        Bound::Included(chunk) => chunk.0.saturating_add(1),
                        Bound::Excluded(chunk) => chunk.0,
                        Bound::Unbounded => file.size.div_ceil(CHUNK),
                    };
                    end.saturating_sub(start).saturating_mul(CHUNK)
                }).sum::<u64>().min(file.size), file.size > cache_store::INLINE_MAX),
                _ => (0, file.size > cache_store::INLINE_MAX),
            };
            unique.insert(file.hash, (file.size, available, movable, 1));
        }
        Ok(unique.into_values().fold((0u64, 0u64), |(download, stage), (size, available, movable, copies)| {
            let copies = copies - u64::from(same_volume && movable);
            (download.saturating_add(space::remaining(size, available)), stage.saturating_add(size.saturating_mul(copies)))
        }))
    }

    async fn fetch_group_file(&self, view: &CurrentView, transfer: &GroupTransfer, row: &Record, route: &mut GroupRoute, reservation: &mut space::Reservation) -> Result<()> {
        let file = row.file.as_ref().ok_or(Refused)?;
        self.validate_transfer(view, transfer)?;
        let store = self.store.raw();
        let have = match store.status(&file.hash)? {
            Status::Complete { size } => {
                ensure!(size == file.size, Refused);
                return Ok(());
            }
            Status::Partial { size, have } if size == file.size => have,
            _ => ChunkRanges::empty(),
        };
        self.check_group_space(transfer)?;
        if let Some(bytes) = row.inline_bytes()? {
            *route = view.confirm(self).await?;
            if self.group_inline_allowed(*route, file) && transfer.offer.inline_cap.is_none_or(|cap| file.size <= cap) {
                let _writer = self.round.lock().await;
                self.validate_transfer(view, transfer)?;
                self.check_group_space(transfer)?;
                ensure!(store.add_bytes(&bytes)?.hash == file.hash, Refused);
                reservation.consume(file.size);
                return Ok(());
            }
        }

        let mut start = 0;
        let mut bootstrap = true;
        let mut ramp = cache_rns::speed::RAMP_START_CHUNKS;
        let end = file.size.div_ceil(CHUNK).max(1);
        while start < end {
            self.validate_transfer(view, transfer)?;
            let request_class = crate::rns_transport::speed_of(route.speed);
            ensure!(self.class_allows(request_class, file.bulk_share(), file.size),
                "group file held by the {} route class", route.speed.as_str());
            ensure!(route.byte_cap.is_none_or(|cap| file.size <= cap), "group file held by its entry cap");
            ensure!(view.provider_limits.byte_cap.is_none_or(|cap| file.size <= cap), "group file held by the provider's entry cap");
            let local_max = if route.bluetooth { cache_rns::speed::BLE_MIN_WINDOW_CHUNKS }
                else { route.speed.window_chunks().ok_or(Refused)? };
            let chunks = local_max.min(view.provider_limits.chunks).min(ramp);
            ensure!(chunks > 0, "group file held by the provider's route class");
            let (count, held) = cache_rns::blobs::planned_window(&have, start, chunks, bootstrap);
            let next = start.saturating_add(count).min(end);
            if !held {
                let want = WindowRequest {
                    publication: row.publication.clone(), revision: row.revision, file: file.clone(),
                    start_chunk: start, end_chunk: next,
                };
                let ranges = want.ranges()?;
                self.check_group_space(transfer)?;
                let (Reply::Window(bytes), used, _) = view.target.ask(self, view.generation, Query::Window { view: view.view, file: want })
                    .await.context("asking for a group window")? else {
                    bail!(Refused)
                };
                *route = used;
                let _writer = self.round.lock().await;
                self.validate_transfer(view, transfer).context("checking the received window")?;
                self.check_group_space(transfer)?;
                store.import_ranges(&file.hash, &ranges, &bytes).context("saving a verified group window")?;
                reservation.consume((next - start).saturating_mul(CHUNK).min(file.size));
                bootstrap = false;
                ramp = ramp.saturating_mul(2);
            }
            start = next;
        }
        ensure!(matches!(store.status(&file.hash)?, Status::Complete { size } if size == file.size), "the group file is incomplete");
        Ok(())
    }

    fn check_group_space(&self, transfer: &GroupTransfer) -> Result<()> {
        self.check_group_volume(transfer, &self.dir.join("store"))
    }

    fn group_free_bytes(&self, path: &Path) -> Option<u64> {
        #[cfg(feature = "test-hooks")]
        if let Ok(value) = std::fs::read_to_string(self.dir.join("group-test-free-bytes")) {
            return value.trim().parse().ok();
        }
        Inner::free_bytes(path)
    }

    pub(crate) fn reserve_group_stage(&self, path: &Path, required: u64) -> Option<space::Reservation> {
        let free = self.group_free_bytes(path);
        if let Some(reservation) = self.group_space.reserve(path, required, free) {
            return Some(reservation);
        }
        if let Some(free) = free {
            let available = free.saturating_sub(self.group_space.reserved(path));
            let need = required.saturating_add(space::GROUP_RESERVE).saturating_sub(available);
            if let Ok(result) = self.circles.expire_held_for_space(need, path, now_ms()) {
                self.note_abandoned_recovery_rollbacks(&result);
                for key in result["early_removed_keys"].as_array().into_iter().flatten().filter_map(Value::as_str) {
                    self.note(circles::early_expiry_log(key));
                }
            }
            return self.group_space.reserve(path, required, self.group_free_bytes(path));
        }
        None
    }

    fn reserve_group_volume(&self, transfer: &GroupTransfer, path: &Path, required: u64) -> Result<space::Reservation> {
        let Some(reservation) = self.reserve_group_stage(path, required) else {
            self.circles.set_group_waiting(transfer, true)?;
            bail!("Waiting for space");
        };
        Ok(reservation)
    }

    fn check_group_volume(&self, transfer: &GroupTransfer, path: &Path) -> Result<()> {
        let free = self.group_free_bytes(path);
        if free.is_none_or(|free| free < space::GROUP_RESERVE.saturating_add(self.group_space.reserved(path))) {
            self.circles.set_group_waiting(transfer, true)?;
            bail!("Waiting for space");
        }
        Ok(())
    }

    pub(crate) fn active_linked_folders(&self) -> BTreeSet<Folder> {
        if self.group_only { return BTreeSet::new(); }
        let (shares, peers) = {
            let saved = self.saved.lock().unwrap();
            (saved.shares.clone(), saved.peers.clone())
        };
        shares.iter().filter(|share| peers.iter().any(|peer| !peer.unconfirmed && self.shares_with(&share.id, &peer.id)))
            .filter_map(|share| Folder::from_share(&share.id)).collect()
    }

    fn attached_roots(&self) -> BTreeMap<Folder, PathBuf> {
        self.canonical_shares().into_iter().filter_map(|(id, path)| {
            Some((Folder::from_share(&id)?, path))
        }).collect()
    }

    pub(crate) fn canonical_shares(&self) -> BTreeMap<String, PathBuf> {
        let shares = self.saved.lock().unwrap().shares.clone();
        shares.into_iter().filter_map(|share| Some((share.id, std::fs::canonicalize(share.path).ok()?))).collect()
    }

    async fn finish_group_deletes(self: &Arc<Self>) {
        let pending = self.circles.pending_recovery();
        if pending.is_empty() && self.circles.recovered_deletions_to_announce(true).is_empty() { return; }
        let engine = self.clone();
        let _ = tokio::task::spawn_blocking(move || {
            for (id, author, binding) in pending {
                let Ok(peer) = author.parse::<PublicKey>() else { continue };
                let request = binding.request();
                let result: Result<_> = (|| {
                    let operation = Operation::Receive(Resource::View);
                    engine.with_group_sync(Asker::Member(peer), request, operation, Some(binding), |_| Ok::<_, anyhow::Error>(()))?;
                    let shares = engine.canonical_shares();
                    let attached = shares.iter().filter_map(|(id, path)| Some((Folder::from_share(id)?, path.clone()))).collect();
                    let roots = shares.into_values().collect::<Vec<_>>();
                    let Some(verified) = engine.circles.verify_group_hold(&id, binding, &attached, &roots)? else { return Ok(()) };
                    engine.with_group_sync(Asker::Member(peer), request, operation, Some(binding), |_| {
                        let _update = engine.linked_offer_updates.lock().unwrap();
                        engine.circles.commit_group_hold(verified, &engine.attached_roots())
                    })
                })();
                match result {
                    Ok(_) => (),
                    Err(error) if error.downcast_ref::<Refused>().is_some() => {
                        let stale = !engine.group_hold_binding_is_current(peer, binding);
                        let _update = engine.linked_offer_updates.lock().unwrap();
                        if let Err(error) = engine.circles.settle_disallowed_hold(&id, binding, &engine.attached_roots(), stale) {
                            engine.note(format!("Could not settle a stopped synced deletion: {error:#}"));
                        }
                    }
                    Err(error) => {
                        if let Err(settle) = engine.circles.settle_failed_group_hold(&id, binding, &error) {
                            engine.note(format!("Could not settle an interrupted synced deletion: {settle:#}"));
                        }
                        engine.note(format!("Could not safely hold a synced deletion: {error:#}"));
                    }
                }
            }
            for held in engine.circles.recovered_deletions_to_announce(true) {
                if let Err(error) = engine.announce_group_deletion(&held) {
                    engine.note(format!("Could not confirm the deletion alert: {error:#}"));
                }
            }
        }).await;
    }

    pub(crate) fn announce_group_deletion(&self, held: &crate::circles::AppliedDeletion) -> Result<()> {
        if let Audience::Group(group) = held.circle().audience {
            let event = json!({"id":held.id(), "message":held.notice(), "recoveryKey":held.key(), "by":held.author(), "by_name":held.name(),
                "title":held.item(), "deleted_at":held.at(), "self":held.author() == self.me});
            self.group_delete_activity(group, held.id(), now_ms(), event)?;
        }
        self.announce_held_delete(held)
    }

    pub(crate) async fn sweep_sync_recovery(self: Arc<Self>) {
        while !self.stop.load(Ordering::Relaxed) {
            let now = now_ms();
            if self.circles.held_expiry_due(now) {
                let _one = self.round.lock().await;
                match self.circles.purge_held(None, now, true) {
                    Ok(result) => {
                        self.note_abandoned_recovery_rollbacks(&result);
                        if result["count"].as_u64().unwrap_or_default() > 0 || result["rollback_abandoned"].as_u64().unwrap_or_default() > 0 {
                            self.circles.group_wake.notify_one();
                        }
                    }
                    Err(error) => self.note(format!("Could not expire held sync files: {error:#}")),
                }
            }
            tokio::time::sleep(Duration::from_secs(60)).await;
        }
    }

    pub(crate) fn note_abandoned_recovery_rollbacks(&self, result: &Value) {
        for key in result["rollback_abandoned_keys"].as_array().into_iter().flatten().filter_map(Value::as_str) {
            self.run.lock().unwrap().push_activity("Restore rollback abandoned. Files were kept.".into(), Some(key.into()), true);
        }
    }

    pub(crate) async fn finish_group_root_writes(self: &Arc<Self>) {
        let pending = self.circles.pending_root_retirements();
        if pending.is_empty() {
            return;
        }
        let engine = self.clone();
        let _ = tokio::task::spawn_blocking(move || {
            for (id, retirement) in pending {
                let result = engine.finish_group_root_write(&id, &retirement).and_then(|finished| {
                    if finished {
                        engine.circles.finish_root_retirement(&id)?;
                    }
                    Ok(())
                });
                if let Err(error) = result {
                    engine.note(format!("Could not retire the previous group copy: {error:#}"));
                }
            }
        }).await;
    }

    fn finish_group_root_write(&self, id: &circles::ItemId, retirement: &RootRetirement) -> Result<bool> {
        // E4 previously queued retirements from incoming deletes as well. Only
        // verifiable replacements from an install may finish on this version.
        if !retirement.follow_linked {
            return Ok(true);
        }
        let share = retirement.folder.name();
        let update = self.linked_offer_updates.lock().unwrap();
        let attached = self.saved.lock().unwrap().shares.iter().any(|sh| sh.id == share && sh.path == retirement.root);
        if (!attached && !self.circles.standalone_retirement_allowed(id, retirement))
            || !self.circles.root_retirement_is_pending(id, retirement)
        {
            return Ok(true);
        }
        let mut index = self.load_index(share);
        let Some(paths) = retirement.verified_paths(&index)? else { return Ok(false) };
        if paths.is_empty() {
            return Ok(true);
        }
        let mut seen = self.load_seen(share);
        for file in &retirement.files {
            if index.files.get(&file.path).is_some_and(|row| retirement.admits_linked_version(&file.entry, row)) {
                index.files.remove(&file.path);
                seen.remove(&file.path);
            }
        }
        // Removing older paths from a linked list changes its epoch.
        // The next linked scan cannot turn the group install into deletes.
        if attached { self.store_index_locked(&update, share, &index, &seen)?; }
        for path in paths {
            match std::fs::remove_file(path) {
                Ok(()) => (),
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => (),
                Err(error) => return Err(error.into()),
            }
        }
        Ok(true)
    }
}

struct WantedGroupFiles<'a> {
    wanted: &'a Mutex<HashMap<Hash, usize>>,
    hashes: HashSet<Hash>,
}

impl<'a> WantedGroupFiles<'a> {
    fn new(wanted: &'a Mutex<HashMap<Hash, usize>>, hashes: impl IntoIterator<Item = Hash>) -> Self {
        let hashes: HashSet<_> = hashes.into_iter().collect();
        {
            let mut counts = wanted.lock().unwrap();
            for hash in &hashes {
                *counts.entry(*hash).or_default() += 1;
            }
        }
        Self { wanted, hashes }
    }
}

impl Drop for WantedGroupFiles<'_> {
    fn drop(&mut self) {
        let mut counts = self.wanted.lock().unwrap();
        for hash in &self.hashes {
            if let std::collections::hash_map::Entry::Occupied(mut count) = counts.entry(*hash) {
                *count.get_mut() -= 1;
                if *count.get() == 0 {
                    count.remove();
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn releasing_one_transfer_keeps_other_partial_files_protected() {
        let wanted = Mutex::<HashMap<Hash, usize>>::default();
        let protected = || wanted.lock().unwrap().len();
        let first_only = Hash::new(b"first only");
        let second_only = Hash::new(b"second only");
        let shared = Hash::new(b"shared");
        let first = WantedGroupFiles::new(&wanted, [first_only, shared, shared]);
        let second = WantedGroupFiles::new(&wanted, [second_only, shared]);
        assert_eq!(protected(), 3);
        drop(first);
        assert_eq!(protected(), 2);
        let probe = WantedGroupFiles::new(&wanted, [second_only, shared]);
        assert_eq!(protected(), 2, "both of the remaining hashes are still protected");
        drop(probe);
        assert_eq!(protected(), 2);
        drop(second);
        assert_eq!(protected(), 0);
    }
}
