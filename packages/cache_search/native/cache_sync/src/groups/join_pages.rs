//! Continuation for a large, anchored admission. Each request signs its exact range with
//! the joining device's existing join signature. No state is installed until the complete
//! admission passes the same invite, membership, approval and epoch checks as a short one.
use super::*;

#[derive(Serialize, Deserialize, Clone)]
pub(super) struct JoinPage {
    group: GroupId,
    have: RosterCursor,
    through: RosterCursor,
    since: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    oldest: Option<u64>,
}

impl JoinPage {
    fn request_id(&self) -> Result<String> {
        let hash = blake3::hash(&serde_json::to_vec(self)?);
        // Real request ids are 32 hex characters. Domain-separate continuation signatures
        // from all existing join polls and commit the exact cursors into the signed id.
        Ok(format!("join-page-{hash}"))
    }
}

#[derive(Deserialize)]
struct Envelope {
    #[serde(default)]
    join_pages: Option<JoinPage>,
    #[serde(default)]
    join_paging: bool,
}

/// Write at most the negotiated number of bytes, including the proofs, key and names.
/// A short reply allocates only its own size.
struct Bounded {
    bytes: Vec<u8>,
    limit: usize,
}
impl std::io::Write for Bounded {
    fn write(&mut self, data: &[u8]) -> std::io::Result<usize> {
        if data.len() > self.limit - self.bytes.len() {
            return Err(std::io::ErrorKind::WriteZero.into());
        }
        self.bytes.extend_from_slice(data);
        Ok(data.len())
    }
    fn flush(&mut self) -> std::io::Result<()> { Ok(()) }
}

fn encode_limited<T: Serialize>(value: &T, limit: usize) -> Result<Option<Vec<u8>>> {
    let mut out = Bounded { bytes: Vec::new(), limit };
    match serde_json::to_writer(&mut out, value) {
        Ok(()) => Ok(Some(out.bytes)),
        Err(e) if e.io_error_kind() == Some(std::io::ErrorKind::WriteZero) => Ok(None),
        Err(e) => Err(e.into()),
    }
}

impl AddBody {
    #[cfg(feature = "test-hooks")]
    pub(super) fn linked(rosters: &[Roster], key: GroupKey) -> Result<Vec<u8>> {
        let mut body = Self { rosters: rosters.to_vec(), key, by: None, proofs: Proofs::default(), names: BTreeMap::new() };
        body.bind_key(rosters);
        encode_limited(&body, SINGLE_ROSTER_BYTES)?.ok_or_else(|| anyhow!("the linked admission exceeds the transfer limit"))
    }

    fn bind_key(&mut self, rs: &[Roster]) {
        // The caller verified the key against the host's canonical history. Older joiners
        // check its exact binding. Keep the epoch and key bytes when only the reference moves.
        if !rs.iter().rev().any(|r| r.epoch == self.key.epoch && r.hash() == self.key.roster_hash) {
            self.key.roster_hash = rs.last().expect("nonempty admission").hash();
        }
    }
}

pub(super) fn reply(g: &GroupState, dev: &PublicKey, range: JoinRange, key: GroupKey, by: Option<String>, names: BTreeMap<String, String>, addition: Option<&(Roster, Proofs)>) -> Result<Vec<u8>> {
    let rs = g.chain.rosters();
    let start = join_start(g, dev, range.anchor)?;
    let head = addition.map_or(g.chain.head(), |(next, _)| next);
    // Only approvals within one window of the start can require an earlier base roster.
    let proof_end = rs.len().min(start.saturating_add(cache_groups::approval::APPROVAL_SPAN as usize + 1));
    let earliest = g.proofs_for(&rs[start + 1..proof_end]).approvals.into_iter().map(|a| a.base).min();
    let pending = addition.and_then(|(_, p)| p.approvals.iter().map(|a| a.base).min());
    let first_base = earliest.into_iter().chain(pending).min().unwrap_or(rs[start].version);
    let first = start.min(rs.partition_point(|r| r.version < first_base));
    let suffix = &rs[first..];
    let mut body = AddBody { rosters: Vec::new(), key, by, proofs: Proofs::default(), names };
    body.bind_key(suffix);
    // A new admission's signed parent is in the suffix, so binding to it also works
    // on an old receiver and remains stable if only the new admission is rolled back.
    // The minimum JSON roster includes at least one vouched identity, hashes and a
    // signature. This conservative floor avoids materializing a plainly oversized body.
    let limit = if range.paged { ROSTER_PAGE_BYTES } else { SINGLE_ROSTER_BYTES };
    if suffix.len() + usize::from(addition.is_some()) <= limit / 256 {
        body.rosters = suffix.to_vec();
        let already_in = suffix[0].member(dev).is_some();
        body.proofs = g.proofs_for(if already_in { suffix } else { &suffix[1..] });
        if let Some((next, proof)) = addition {
            body.rosters.push(next.clone());
            body.proofs.append(proof.clone());
        }
        #[derive(Serialize)]
        struct Inline<'a> {
            #[serde(flatten)]
            add: &'a AddBody,
            #[serde(skip_serializing_if = "std::ops::Not::not")]
            join_paging: bool,
        }
        if let Some(bytes) = encode_limited(&Inline { add: &body, join_paging: range.paged && already_in }, limit)? {
            return Ok(bytes);
        }
    }
    if !range.paged { bail!("this invite needs more history than this version can receive; use a fresh invite"); }
    body.rosters.clear();
    body.proofs = Proofs::default();
    let since = head.member(dev).ok_or_else(|| anyhow!("the admission is no longer current"))?.added_at;
    let proof = JoinPage {
        group: head.group, since, through: RosterCursor::of(head), oldest: None,
        have: RosterCursor { version: suffix[0].version - 1, hash: hex(&suffix[0].parent) },
    };
    #[derive(Serialize)]
    struct Start<'a> {
        #[serde(flatten)]
        add: &'a AddBody,
        join_pages: &'a JoinPage,
    }
    // Display names are advisory. Even very populous groups leave the first message small.
    if let Some(bytes) = encode_limited(&Start { add: &body, join_pages: &proof }, ROSTER_PAGE_BYTES)? { return Ok(bytes); }
    body.names.clear();
    Ok(serde_json::to_vec(&Start { add: &body, join_pages: &proof })?)
}

impl Inner {
    /// Called only after the existing device signature covering `request` has been verified.
    pub(super) fn join_page(&self, dev: PublicKey, rid: [u8; 64], request: Option<&str>, page: &JoinPage) -> Result<Vec<u8>> {
        if request != Some(page.request_id()?.as_str()) { bail!("the signed join page does not match the requested history"); }
        let saved = self.groups.saved.lock().unwrap();
        let g = saved.get(&page.group).ok_or_else(|| anyhow!("the admission is no longer current"))?;
        let same_member = |r: &Roster| r.member(&dev).is_some_and(|m| m.added_at == page.since && m.rid == rid);
        let end = g.chain.at_version(page.through.version).filter(|r| hex(&r.hash()) == page.through.hash && same_member(r));
        if !same_member(g.chain.head()) || end.is_none() { bail!("the admission or its roster branch changed"); }
        let rs = g.chain.rosters();
        if page.have.version >= page.through.version { bail!("invalid admission proof cursor"); }
        let query = Query { group: hex(&page.group), have: Some(page.have.clone()), page: true, oldest: page.oldest, through: Some(page.through.clone()) };
        query.reply(g, rs, false, &HashMap::new(), &BTreeMap::new())
    }

    pub(super) async fn complete_join_reply(&self, dest_hex: &str, mut req: JoinReq, bytes: Vec<u8>) -> Result<Vec<u8>> {
        if bytes.len() > SINGLE_ROSTER_BYTES { bail!("the join reply exceeds the transfer limit"); }
        let Ok(envelope) = serde_json::from_slice::<Envelope>(&bytes) else { return Ok(bytes) };
        if !envelope.join_paging && envelope.join_pages.is_none() { return Ok(bytes); }
        let mut add: AddBody = serde_json::from_slice(&bytes)?;
        let inline = envelope.join_pages.is_none();
        let mut page = if let Some(page) = envelope.join_pages {
            if bytes.len() > ROSTER_PAGE_BYTES || !add.rosters.is_empty() || !add.proofs.is_empty() || page.have.version >= page.through.version { bail!("invalid join continuation"); }
            page
        } else {
            let first = add.rosters.first().ok_or_else(|| anyhow!("empty admission history"))?;
            let head = add.rosters.last().expect("nonempty");
            let since = head.member(&self.device.public()).ok_or_else(|| anyhow!("this device is not in that group"))?.added_at;
            JoinPage { group: head.group, have: RosterCursor { version: first.version.saturating_sub(1), hash: hex(&first.parent) },
                through: RosterCursor::of(head), since, oldest: None }
        };
        // A returning member may be behind the invite, or may hold a sibling at the same
        // version. Start no later than the invite's parent so every required anchor stays
        // in the final proof. Only trust a base that this device actually holds.
        let mut local_base = {
            let saved = self.groups.saved.lock().unwrap();
            let group = saved.get(&page.group);
            let base = group.and_then(|g| {
                page.oldest = Some(g.chain.rosters()[0].version);
                g.chain.at_version(page.have.version.min(g.chain.head().version))
            });
            if inline && base.is_none_or(|r| RosterCursor::of(r) == page.have) { return Ok(bytes); }
            base.cloned()
        };
        let anchor = req.anchor.as_deref().map(Anchor::parse).transpose()?;
        if anchor.and_then(|a| a.group()).is_some_and(|g| g != page.group) { bail!("that is not the group this device was invited to"); }
        if let Some(base) = &local_base { page.have = RosterCursor::of(base); }
        let mut saw_trust = local_base.is_some();
        let anchored = matches!(anchor, Some(Anchor::Full { .. } | Anchor::Tag(_)));
        add.rosters.clear();
        add.proofs = Proofs::default();
        let mut negotiated = false;
        let mut held_pages: Option<RosterPages> = None;
        let dest = rns_dest_bytes(dest_hex).ok_or_else(|| anyhow!("bad destination"))?;
        let (dev, rid, vouch) = (self.device.public(), unhex::<64>(&req.rid)?, unhex::<64>(&req.vouch)?);
        req.invite = None;
        req.decline = false;
        req.anchor = None;
        req.withdraw = None;
        req.consent = None;
        req.proof.clear();
        loop {
            if self.stop.load(Ordering::Relaxed) { bail!("group sync stopped"); }
            let id = page.request_id()?;
            let fields = JoinFields { dev: &dev, rid: &rid, vouch: &vouch, name: &req.name, invite: None, decline: false };
            req.sig = Some(hex(&self.device.sign(&join_sig_bytes(&dest, &fields, Some(&id))).to_bytes()));
            req.request = Some(id);
            req.join_page = Some(page.clone());
            let raw = self.net.group_open_request(dest_hex, PATH_GROUP_JOIN, serde_json::to_vec(&req)?).await?;
            if raw.len() > SINGLE_ROSTER_BYTES { bail!("the join proof page exceeds the transfer limit"); }
            let mut got: Rosters = serde_json::from_slice(&raw)?;
            if raw.len() > ROSTER_PAGE_BYTES && got.rosters.len() != 1 { bail!("the join proof page exceeds the page budget"); }
            if !got.bases.is_empty() {
                if local_base.is_none() || negotiated || held_pages.is_some() || !add.rosters.is_empty() || got.more ||
                    !got.rosters.is_empty() || got.bases.len() > MAX_ROSTER_BASE_HINTS {
                    bail!("inconsistent join history negotiation");
                }
                let saved = self.groups.saved.lock().unwrap();
                let group = saved.get(&page.group).ok_or_else(|| anyhow!("the returning membership is no longer held"))?;
                let common = got.bases.iter().filter(|c| c.version <= page.have.version)
                    .find_map(|c| group.chain.at_version(c.version).filter(|r| hex(&r.hash()) == c.hash))
                    .ok_or_else(|| anyhow!(STALE_INVITE))?;
                page.have = RosterCursor::of(common);
                local_base = Some(common.clone());
                negotiated = true;
                continue;
            }
            if got.rosters.is_empty() || (got.more && got.through.as_ref() != Some(&page.through)) { bail!("invalid join proof page"); }
            let first = got.rosters.first().expect("nonempty");
            let last = RosterCursor::of(got.rosters.last().expect("nonempty"));
            if page.have.version.checked_add(1) != Some(first.version) || page.have.hash != hex(&first.parent) ||
                last.version > page.through.version { bail!("the join proof changed while being read"); }
            if local_base.is_some() {
                // Use the normal fork verifier, including its known-revoked admins and its
                // selection of only the witnesses needed by each previously unseen change.
                let known = {
                    let saved = self.groups.saved.lock().unwrap();
                    let g = saved.get(&page.group).ok_or_else(|| anyhow!("the returning membership is no longer held"))?;
                    if held_pages.is_none() { held_pages = Some(RosterPages::new(g, first)?); }
                    held_pages.as_mut().expect("started").revoked.extend(g.revoked_admins_on_fork(&got.rosters));
                    got.rosters.iter().take_while(|r| g.chain.at_version(r.version).is_some_and(|held| held.hash() == r.hash())).count()
                };
                held_pages.as_mut().expect("started").take(&mut got, known, !self.approvals_lax())?;
            } else {
                for row in got.rosters {
                    if row.group != page.group { bail!("the join proof changed groups"); }
                    if let Some(parent) = add.rosters.last() {
                        row.verify(Some(parent))?;
                        match got.proofs.witnesses_in(&add.rosters, &row) {
                            Ok(witnesses) => add.proofs.append(witnesses),
                            Err(e) if saw_trust && !self.approvals_lax() => return Err(e.into()),
                            // A new receiver takes the prefix before its invite as supplied.
                            // The final receiver also checks starting at its own admission.
                            Err(_) => {}
                        }
                    } else { row.verify_alone()?; }
                    if !saw_trust && anchored {
                        let matches = match anchor {
                            Some(Anchor::Full { roster, .. }) => row.hash() == roster,
                            Some(Anchor::Tag(tag)) => code_tag(&row.group, &row.hash()) == tag,
                            _ => false,
                        };
                        if !matches && add.rosters.len() >= cache_groups::approval::APPROVAL_SPAN as usize {
                            bail!("the join proof does not begin at the invited roster");
                        }
                        saw_trust = matches;
                    }
                    add.rosters.push(row);
                }
            }
            page.have = last;
            if !got.more {
                if page.have != page.through || (anchored && !saw_trust) { bail!("incomplete join proof"); }
                if let Some(mut staged) = held_pages {
                    add.rosters = staged.history.split_off(staged.start);
                    add.proofs = staged.proofs;
                }
                return Ok(serde_json::to_vec(&add)?);
            }
            if page.have.version >= page.through.version { bail!("invalid join proof endpoint"); }
        }
    }
}
