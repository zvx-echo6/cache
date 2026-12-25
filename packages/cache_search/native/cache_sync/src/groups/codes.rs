//! Live group codes are local credentials. Save replacement, expiry and strike changes under one lock.

use super::{code_tag, Anchor, CODE_REFUSED, CODE_STRIKES, CODE_WINDOW_MS, INVITE_STRIKES};
use anyhow::{anyhow, bail, Result};
use cache_groups::{roster::Hash, GroupId, Saved};
use cache_store::keys::PublicKey;
use serde::{Deserialize, Serialize};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

#[derive(Clone, Serialize, Deserialize)]
pub(super) struct Code {
    pub group: GroupId,
    pub roster: Hash,
    pub secret: [u8; 3],
    pub expires_ms: u64,
    pub gen: u64,
    /// Wrong proofs in all, from anyone ([`CODE_STRIKES`] drops the code).
    strikes: u8,
    /// Wrong proofs per requester (the verified device key), at most [`INVITE_STRIKES`] each.
    #[serde(default)]
    by: Vec<([u8; 32], u8)>,
}

impl Code {
    pub fn anchor(&self) -> Anchor {
        Anchor::Full { group: self.group, roster: self.roster }
    }

    pub fn tag(&self) -> u32 {
        code_tag(&self.group, &self.roster)
    }

    fn live_at(&self, now: u64) -> bool {
        now < self.expires_ms && self.strikes < CODE_STRIKES
    }

    fn matches_anchor(&self, anchor: Option<Anchor>) -> bool {
        match anchor {
            Some(Anchor::Full { group, .. } | Anchor::Group(group)) => self.group == group,
            Some(Anchor::Tag(tag)) => self.tag() == tag,
            None => true,
        }
    }
}

#[derive(Default)]
struct Live {
    generation: u64,
    codes: Vec<Code>,
    dirty: bool,
}

pub(super) struct Codes {
    file: PathBuf,
    live: Mutex<Live>,
    me: PublicKey,
}

impl Codes {
    pub fn open(dir: &Path, groups: &Saved, me: PublicKey, now: u64) -> Self {
        let file = dir.join("group-codes.json");
        let mut codes: Vec<Code> = std::fs::read(&file).ok()
            .and_then(|bytes| serde_json::from_slice(&bytes).ok()).unwrap_or_default();
        let generation = codes.iter().map(|code| code.gen).max().unwrap_or(0);
        let before = codes.len();
        codes.sort_unstable_by_key(|code| (code.group, std::cmp::Reverse(code.gen)));
        codes.dedup_by_key(|code| code.group);
        let dirty = codes.len() != before;
        let store = Self { file, live: Mutex::new(Live { generation, codes, dirty }), me };
        let _ = store.prune(groups, now);
        store
    }

    fn eligible(&self, code: &Code, groups: &Saved, now: u64) -> bool {
        !groups.off && code.live_at(now)
            && groups.get(&code.group).is_some_and(|g| g.chain.head().is_admin(&self.me))
    }

    fn write(&self, codes: &[Code]) -> Result<()> {
        let bytes = serde_json::to_vec(codes)?;
        let guard = cache_temp::Writer::new(&self.file)?;
        guard.legacy("group-codes.", ".tmp", false)?;
        let temp = guard.path();
        let result = (|| -> std::io::Result<()> {
            let mut options = std::fs::OpenOptions::new();
            options.write(true).create_new(true);
            #[cfg(unix)]
            {
                use std::os::unix::fs::OpenOptionsExt;
                options.mode(0o600);
            }
            let mut writer = options.open(temp)?;
            writer.write_all(&bytes)?;
            writer.sync_all()?;
            drop(writer);
            std::fs::rename(temp, &self.file)?;
            #[cfg(unix)]
            if let Some(parent) = self.file.parent() {
                let _ = std::fs::File::open(parent).and_then(|dir| dir.sync_all());
            }
            Ok(())
        })();
        if result.is_err() {
            let _ = std::fs::remove_file(temp);
        }
        result.map_err(|_| anyhow!("group invites could not be saved"))
    }

    pub fn issue(&self, group: GroupId, roster: Hash, now: u64) -> Result<Code> {
        let mut live = self.live.lock().unwrap();
        let old = live.codes.iter().find(|code| code.group == group).map(|code| code.secret);
        let mut rng = rand::rng();
        let secret = loop {
            let secret = rand::Rng::random::<[u8; 3]>(&mut rng);
            if Some(secret) != old {
                break secret;
            }
        };
        let gen = live.generation.checked_add(1).ok_or_else(|| anyhow!("group invite generation is exhausted"))?;
        let code = Code { group, roster, secret, expires_ms: now + CODE_WINDOW_MS, gen, strikes: 0, by: Vec::new() };
        let mut next = live.codes.clone();
        next.retain(|other| other.group != group && other.live_at(now));
        next.push(code.clone());
        self.write(&next)?;
        live.codes = next;
        live.generation = gen;
        live.dirty = false;
        Ok(code)
    }

    pub fn generation(&self) -> u64 {
        self.live.lock().unwrap().generation
    }

    fn retain(&self, live: &mut Live, keep: impl FnMut(&Code) -> bool) -> Result<()> {
        let before = live.codes.len();
        live.codes.retain(keep);
        live.dirty |= live.codes.len() != before;
        if live.dirty {
            self.write(&live.codes)?;
            live.dirty = false;
        }
        Ok(())
    }

    pub fn prune(&self, groups: &Saved, now: u64) -> Result<()> {
        self.retain(&mut self.live.lock().unwrap(), |code| self.eligible(code, groups, now))
    }

    pub fn clear(&self) -> Result<()> {
        self.retain(&mut self.live.lock().unwrap(), |_| false)
    }

    /// Discard expired codes and codes whose issuer can no longer invite.
    pub fn announcing(&self, generation: u64, groups: &Saved, now: u64) -> bool {
        let mut live = self.live.lock().unwrap();
        if live.generation != generation {
            return false;
        }
        let _ = self.retain(&mut live, |code| self.eligible(code, groups, now));
        !live.codes.is_empty()
    }

    pub fn forget(&self, group: GroupId) -> Result<()> {
        self.retain(&mut self.live.lock().unwrap(), |code| code.group != group)
    }

    /// One proof for a code, from the device `requester` (already verified as the signer of the request). Strikes are kept per requester
    /// (at most [`INVITE_STRIKES`] wrong proofs from one device) and in total ([`CODE_STRIKES`], so new identities cannot buy
    /// unlimited guesses); both are saved before any reply. Every refusal reads the same ([`CODE_REFUSED`]) except a proof with no
    /// anchor that matches several codes, which costs nothing.
    pub fn authorize(&self, anchor: Option<Anchor>, groups: &Saved, now: u64, requester: &PublicKey, check: impl Fn(&[u8; 3]) -> bool) -> Result<Code> {
        if groups.sharing_off() {
            bail!(CODE_REFUSED);
        }
        let mut live = self.live.lock().unwrap();
        self.retain(&mut live, |code| self.eligible(code, groups, now))?;
        let mut next = live.codes.clone();
        let mut candidates = next.iter_mut().filter(|code| code.matches_anchor(anchor));
        let code = candidates.next().ok_or_else(|| anyhow!(CODE_REFUSED))?;
        if candidates.next().is_some() {
            bail!("this code matches more than one group; use the full invite link");
        }
        let who = *requester.as_bytes();
        let spent = code.by.iter().find(|(dev, _)| *dev == who).map_or(0, |(_, n)| *n);
        if spent >= INVITE_STRIKES {
            // This device used its tries: its proof is not even looked at.
            bail!(CODE_REFUSED);
        }
        if check(&code.secret) {
            return Ok(code.clone());
        }
        code.strikes += 1;
        match code.by.iter_mut().find(|(dev, _)| *dev == who) {
            Some((_, n)) => *n += 1,
            None => code.by.push((who, 1)),
        }
        next.retain(|code| code.live_at(now));
        // A disk failure gives the same temporary error for either proof result.
        self.write(&next)?;
        live.codes = next;
        bail!(CODE_REFUSED)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use cache_groups::{GroupState, Member, Roster};
    use cache_store::keys::SecretKey;

    #[test]
    fn loss_of_admin_prunes_a_live_code_before_an_announce_or_proof() {
        let tmp = tempfile::tempdir().unwrap();
        let me = SecretKey::generate();
        let other = SecretKey::generate();
        let group = [7; 16];
        let first = Roster::create(group, "Family", &me, [0; 64], 1);
        let mut members = first.members.clone();
        members[0].admin = false;
        members.push(Member::new(&other, [1; 64], true, 2, 1));
        let demoted = first.next(&first.name, first.epoch, members, &me, 2);
        let mut groups = Saved { groups: vec![GroupState::new(first.clone()).unwrap()], ..Saved::default() };
        std::fs::create_dir_all(tmp.path().join("announce")).unwrap();
        std::fs::create_dir_all(tmp.path().join("verify")).unwrap();
        let announcing = Codes::open(&tmp.path().join("announce"), &groups, me.public(), 1);
        let verifying = Codes::open(&tmp.path().join("verify"), &groups, me.public(), 1);
        let before = announcing.issue(group, first.hash(), 1).unwrap();
        let proof = verifying.issue(group, first.hash(), 1).unwrap();
        assert!(announcing.announcing(before.gen, &groups, 1));
        groups.groups[0].push_roster(demoted).unwrap();
        assert!(!announcing.announcing(before.gen, &groups, 2));
        assert!(verifying.authorize(Some(proof.anchor()), &groups, 2, &other.public(), |_| {
            panic!("a demoted inviter must not check a proof");
        }).is_err());
        assert_eq!(std::fs::read_to_string(tmp.path().join("verify/group-codes.json")).unwrap(), "[]");
    }
}

#[cfg(test)]
mod strike_tests {
    use super::*;
    use cache_groups::{GroupState, Roster};
    use cache_store::keys::SecretKey;

    const GROUP: GroupId = [9; 16];

    struct Fixture {
        dir: tempfile::TempDir,
        me: SecretKey,
        groups: Saved,
        roster: Hash,
    }

    fn fixture() -> Fixture {
        let me = SecretKey::generate();
        let first = Roster::create(GROUP, "Family", &me, [0; 64], 1);
        let roster = first.hash();
        let groups = Saved { groups: vec![GroupState::new(first).unwrap()], ..Saved::default() };
        Fixture { dir: tempfile::tempdir().unwrap(), me, groups, roster }
    }

    impl Fixture {
        fn open(&self) -> Codes {
            Codes::open(self.dir.path(), &self.groups, self.me.public(), 1)
        }

        fn file(&self) -> String {
            std::fs::read_to_string(self.dir.path().join("group-codes.json")).unwrap()
        }
    }

    /// One proof from `who`: `right` says whether the secret it sent is the real one.
    fn ask(codes: &Codes, f: &Fixture, who: &SecretKey, anchor: Option<Anchor>, right: bool) -> Result<Code> {
        codes.authorize(anchor, &f.groups, 2, &who.public(), |_| right)
    }

    fn msg(r: Result<Code>) -> String {
        format!("{:#}", r.err().expect("refused"))
    }

    #[test]
    fn three_wrong_proofs_from_one_stranger_do_not_kill_a_code_another_device_uses() {
        let f = fixture();
        let codes = f.open();
        let code = codes.issue(GROUP, f.roster, 1).unwrap();
        let (stranger, friend) = (SecretKey::generate(), SecretKey::generate());
        for _ in 0..3 {
            assert!(ask(&codes, &f, &stranger, Some(code.anchor()), false).is_err());
        }
        // The stranger is out: even the right proof from it is refused, and the proof is never checked.
        assert!(ask(&codes, &f, &stranger, Some(code.anchor()), true).is_err());
        // The strikes are on disk before any reply: a restart keeps them.
        drop(codes);
        let codes = f.open();
        assert!(ask(&codes, &f, &stranger, Some(code.anchor()), true).is_err());
        // Another device, with the right proof, is let in.
        assert_eq!(ask(&codes, &f, &friend, Some(code.anchor()), true).unwrap().secret, code.secret);
    }

    #[test]
    fn the_total_cap_of_ten_wrong_proofs_still_drops_the_code() {
        let f = fixture();
        let codes = f.open();
        let code = codes.issue(GROUP, f.roster, 1).unwrap();
        let ids: Vec<SecretKey> = (0..5).map(|_| SecretKey::generate()).collect();
        // Nine wrong proofs from three identities (three each): the code is still live for a fourth.
        for who in &ids[..3] {
            for _ in 0..3 {
                assert!(ask(&codes, &f, who, Some(code.anchor()), false).is_err());
            }
        }
        assert!(f.file().contains("secret"), "still saved after nine: {}", f.file());
        // The tenth, from a new identity, drops it for everyone.
        assert!(ask(&codes, &f, &ids[3], Some(code.anchor()), false).is_err());
        assert_eq!(f.file(), "[]");
        assert!(ask(&codes, &f, &ids[4], Some(code.anchor()), true).is_err());
    }

    #[test]
    fn every_refusal_that_is_not_the_full_link_case_reads_the_same() {
        let f = fixture();
        let codes = f.open();
        let code = codes.issue(GROUP, f.roster, 1).unwrap();
        let (a, b) = (SecretKey::generate(), SecretKey::generate());
        let wrong = msg(ask(&codes, &f, &a, Some(code.anchor()), false));
        // No live code for that group.
        let elsewhere = msg(ask(&codes, &f, &a, Some(Anchor::Group([1; 16])), true));
        // The requester's own strikes are used up.
        assert!(ask(&codes, &f, &a, Some(code.anchor()), false).is_err());
        let third = msg(ask(&codes, &f, &a, Some(code.anchor()), false));
        let blocked = msg(ask(&codes, &f, &a, Some(code.anchor()), true));
        // The code is dropped by the cap.
        for _ in 0..3 {
            let _ = ask(&codes, &f, &b, Some(code.anchor()), false);
        }
        for _ in 0..4 {
            let _ = ask(&codes, &f, &SecretKey::generate(), Some(code.anchor()), false);
        }
        let dropped = msg(ask(&codes, &f, &SecretKey::generate(), Some(code.anchor()), true));
        let none = msg(ask(&codes, &f, &SecretKey::generate(), None, true));
        for other in [&elsewhere, &third, &blocked, &dropped, &none] {
            assert_eq!(&wrong, other);
        }
    }
}
