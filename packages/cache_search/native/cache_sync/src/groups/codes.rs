//! Live group codes are local credentials. Save replacement, expiry and strike changes under one lock.

use super::{code_tag, Anchor, CODE_WINDOW_MS, INVITE_STRIKES};
use anyhow::{anyhow, bail, Result};
use cache_groups::{roster::Hash, GroupId, Saved};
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
    strikes: u8,
}

impl Code {
    pub fn anchor(&self) -> Anchor {
        Anchor::Full { group: self.group, roster: self.roster }
    }

    pub fn tag(&self) -> u32 {
        code_tag(&self.group, &self.roster)
    }

    fn live_at(&self, now: u64) -> bool {
        now < self.expires_ms && self.strikes < INVITE_STRIKES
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
}

pub(super) struct Codes {
    file: PathBuf,
    live: Mutex<Live>,
}

impl Codes {
    pub fn open(dir: &Path, groups: &Saved, now: u64) -> Self {
        let file = dir.join("group-codes.json");
        let mut codes: Vec<Code> = std::fs::read(&file).ok()
            .and_then(|bytes| serde_json::from_slice(&bytes).ok()).unwrap_or_default();
        let generation = codes.iter().map(|code| code.gen).max().unwrap_or(0);
        let before = codes.len();
        codes.sort_unstable_by_key(|code| (code.group, std::cmp::Reverse(code.gen)));
        codes.dedup_by_key(|code| code.group);
        codes.retain(|code| code.live_at(now) && groups.get(&code.group).is_some());
        let clean = codes.len() != before;
        let store = Self { file, live: Mutex::new(Live { generation, codes }) };
        if clean {
            let _ = store.write(&store.live.lock().unwrap().codes);
        }
        store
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
        let code = Code { group, roster, secret, expires_ms: now + CODE_WINDOW_MS, gen, strikes: 0 };
        let mut next = live.codes.clone();
        next.retain(|other| other.group != group && other.live_at(now));
        next.push(code.clone());
        self.write(&next)?;
        live.codes = next;
        live.generation = gen;
        Ok(code)
    }

    pub fn generation(&self) -> u64 {
        self.live.lock().unwrap().generation
    }

    /// Prune expired secrets while the shared announce task is alive.
    pub fn announcing(&self, generation: u64, now: u64) -> bool {
        let mut live = self.live.lock().unwrap();
        if live.generation != generation {
            return false;
        }
        if live.codes.iter().any(|code| !code.live_at(now)) {
            live.codes.retain(|code| code.live_at(now));
            let _ = self.write(&live.codes);
        }
        !live.codes.is_empty()
    }

    pub fn forget(&self, group: GroupId) -> Result<()> {
        let mut live = self.live.lock().unwrap();
        let before = live.codes.len();
        live.codes.retain(|code| code.group != group);
        if live.codes.len() != before {
            self.write(&live.codes)?;
        }
        Ok(())
    }

    pub fn authorize(&self, anchor: Option<Anchor>, now: u64, check: impl Fn(&[u8; 3]) -> bool) -> Result<Code> {
        let mut live = self.live.lock().unwrap();
        let mut next = live.codes.clone();
        next.retain(|code| code.live_at(now));
        let mut candidates = next.iter_mut().filter(|code| code.matches_anchor(anchor)).peekable();
        if candidates.peek().is_none() {
            bail!("that code is not being shown any more");
        }

        let mut matched = None;
        let mut ambiguous = false;
        for code in candidates {
            if check(&code.secret) {
                ambiguous |= matched.is_some();
                matched = Some(code.clone());
            }
        }
        if matched.is_none() || ambiguous {
            for code in next.iter_mut().filter(|code| code.matches_anchor(anchor)) {
                code.strikes += 1;
            }
            next.retain(|code| code.live_at(now));
        }
        // A disk failure gives the same temporary error for correct and incorrect proofs. A guess can be answered only
        // once its strike budget is durable, including when an older unanchored request matches more than one code.
        self.write(&next)?;
        live.codes = next;
        if ambiguous {
            bail!("this code matches more than one group; use the full invite link");
        }
        matched.ok_or_else(|| anyhow!("that code is not right"))
    }
}
