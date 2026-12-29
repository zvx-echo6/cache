//! The Wi-Fi discovery groups of this device (group-only links, step 3).
//!
//! Wi-Fi auto discovery finds a device only when both are in the same discovery group. A device is never in Prns's default group:
//! it joins one group per circle, named from the circle's secret and the day (`cache_store::meet::wifi_group_id`), so a stranger on
//! the same network is never in a group with it and never becomes a peer. A device with no circles joins no group, and its Wi-Fi
//! interface is switched off.
//!
//! - Today's group, plus the next or the last day's group for the 10 minutes either side of midnight UTC (23:50 to 00:10), so two
//!   devices whose clocks differ a little still meet.
//! - At most [`MAX_DISCOVERY_GROUPS`] groups (Prns's limit): the circles most recently active come first, and every circle gets
//!   today's group before any circle gets a second one.
//! - While the Nearby page is open the fixed Nearby group ([`nearby_group_name`]) is joined first (so Wi-Fi runs even with no circles), and
//!   a peer found in it is a one-at-a-time stranger with no transport (the Prns patch); it is left when the page closes.
//! - The groups are worked out again whenever the circles change and every 15 seconds ([`crate::RnsNode`] runs that), which is
//!   what turns the day.
//!
//! "Most recently active" is the order the circles last changed in ([`WifiGroups::set_circles`]): a circle that is new or has a new
//! secret (a new member, a removed member's new epoch, a newly linked device) goes first. cache_sync does not track the last link or
//! sync per circle, so the order of the last roster or peer change stands in for it.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};

use anyhow::{anyhow, Result};
use cache_store::meet::{day, wifi_group_id};
use personal_rns::wifi_auto::{AutoWifi, AutoWifiSettings, AutoWifiStatus};
use prns_core::interfaces::{DiscoveryGroupId, DiscoveryGroupSet, MAX_DISCOVERY_GROUPS};

use crate::circles::{CircleId, Clock, NearbyState};

/// How long either side of midnight UTC the neighbouring day's group is joined too, in seconds.
pub const OVERLAP_SECS: u64 = 600;

/// How often the groups are worked out again, so a turning day is noticed.
pub const REFRESH_EVERY: std::time::Duration = std::time::Duration::from_secs(15);

const DAY_SECS: u64 = 86_400;

/// The Prns discovery group name of a circle on one day: the 16-byte group id as 32 hex characters (a Prns group id is UTF-8 of 1 to 32
/// bytes, so the raw bytes cannot be used).
pub fn group_name(secret: &[u8; 32], day: u64) -> String {
    wifi_group_id(secret, day).iter().map(|b| format!("{b:02x}")).collect()
}

/// The groups to join at `now` (unix seconds) for circles with these secrets, most recently active first: today's group of each
/// circle, then (in the 10 minutes either side of midnight) the neighbouring day's group of each circle, no more than
/// [`MAX_DISCOVERY_GROUPS`] in all.
pub fn wanted(secrets: &[[u8; 32]], now: u64) -> Vec<String> {
    let today = day(now);
    let into_day = now % DAY_SECS;
    let neighbour = if into_day < OVERLAP_SECS {
        today.checked_sub(1)
    } else if into_day >= DAY_SECS - OVERLAP_SECS {
        today.checked_add(1)
    } else {
        None
    };
    let mut out: Vec<String> = Vec::new();
    for d in std::iter::once(today).chain(neighbour) {
        for secret in secrets {
            let name = group_name(secret, d);
            if !out.contains(&name) {
                out.push(name);
            }
        }
    }
    out.truncate(MAX_DISCOVERY_GROUPS);
    out
}

/// The fixed Nearby Wi-Fi group (Nearby over Wi-Fi has parity with Bluetooth): the first 16 bytes of `blake3("cache nearby wifi v1")` as
/// 32 hex characters. It is joined only while the Nearby page is open; a peer found in it is one stranger, with no transport.
pub fn nearby_group_name() -> String {
    let d = blake3::hash(b"cache nearby wifi v1");
    d.as_bytes()[..16].iter().map(|b| format!("{b:02x}")).collect()
}

/// The groups to join: the Nearby group first while the page is open, then the circles' groups, no more than [`MAX_DISCOVERY_GROUPS`].
pub fn wanted_with_nearby(secrets: &[[u8; 32]], now: u64, nearby_open: bool) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    if nearby_open {
        out.push(nearby_group_name());
    }
    for name in wanted(secrets, now) {
        if !out.contains(&name) {
            out.push(name);
        }
    }
    out.truncate(MAX_DISCOVERY_GROUPS);
    out
}

fn system_clock() -> Clock {
    Arc::new(|| SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs()))
}

/// The Wi-Fi groups of one node: the circles it was given, the clock, and the Wi-Fi interface they are applied to.
pub struct WifiGroups {
    /// The node's Wi-Fi status slot (shared with the node and Nearby); `None` while Wi-Fi is not attached.
    wifi: Arc<Mutex<Option<AutoWifiStatus>>>,
    /// The circles, the most recently active first.
    circles: Mutex<Vec<(CircleId, [u8; 32])>>,
    clock: Mutex<Clock>,
    /// Whether the person has Wi-Fi discovery switched on ([`crate::RnsNode::set_wifi_enabled`]); on until told otherwise.
    on: AtomicBool,
    /// An explicit group ([`crate::Config::wifi_group`]): used as it is, whatever the circles are. Nearby and tests only; the app gives none.
    fixed: Option<DiscoveryGroupSet>,
    /// A group nobody can be in: a random name that is held only while no circle gives a real one.
    nowhere: DiscoveryGroupId,
    /// Whether the Nearby page is open (cache: group-only-links, Nearby over Wi-Fi): then the Nearby group is joined too.
    nearby: Arc<NearbyState>,
}

impl WifiGroups {
    /// `fixed` is [`crate::Config::wifi_group`]. It fails when that is not a valid group name. `nearby` is the node's Nearby page state.
    pub fn new(wifi: Arc<Mutex<Option<AutoWifiStatus>>>, fixed: Option<&[u8]>, nearby: Arc<NearbyState>) -> Result<Self> {
        let fixed = match fixed {
            None => None,
            Some(group) => {
                let id = DiscoveryGroupId::from_bytes(group).map_err(|_| anyhow!("the Wi-Fi discovery group is not valid"))?;
                Some(DiscoveryGroupSet::singleton(id).map_err(|_| anyhow!("the Wi-Fi discovery group is not valid"))?)
            }
        };
        let random: [u8; 16] = rand::random();
        let name: String = random.iter().map(|b| format!("{b:02x}")).collect();
        let nowhere = DiscoveryGroupId::parse(&name).map_err(|_| anyhow!("no Wi-Fi placeholder group"))?;
        Ok(Self { wifi, circles: Mutex::new(Vec::new()), clock: Mutex::new(system_clock()), on: AtomicBool::new(true), fixed, nowhere, nearby })
    }

    /// A Wi-Fi interface to attach to the node. It starts in the group it is going to keep (a fixed one) or in a group nobody is in, and
    /// switched off until [`WifiGroups::apply`] gives it real groups: it is never in Prns's default group, not even for a moment.
    pub fn interface(&self) -> Result<AutoWifi> {
        let groups = self.fixed.unwrap_or_else(|| DiscoveryGroupSet::from_singleton(self.nowhere));
        let default = AutoWifiSettings::default();
        let settings = AutoWifiSettings::with_discovery_groups(
            groups,
            default.discovery_scope(),
            default.multicast_address_type(),
            default.discovery_port(),
            default.data_port(),
            default.devices().clone(),
        )
        .map_err(|e| anyhow!("the Wi-Fi settings are not valid: {e}"))?;
        let policy = prns_core::interfaces::wifi_auto::configured_policy(Default::default());
        let interface = AutoWifi::with_policy_and_settings(policy, settings);
        if self.fixed.is_none() || !self.on.load(Ordering::Acquire) {
            interface.status().disable();
        }
        Ok(interface)
    }

    /// Replaces the circles. The ones that are new or have a new secret go first (they are the most recently active), then the others
    /// in the order they had.
    pub fn set_circles(&self, circles: &[(CircleId, [u8; 32])]) {
        {
            let mut held = self.circles.lock().unwrap();
            let mut next: Vec<(CircleId, [u8; 32])> = Vec::new();
            for c in circles.iter().filter(|c| !held.contains(c)) {
                if !next.contains(c) {
                    next.push(*c);
                }
            }
            for c in held.iter().filter(|c| circles.contains(c)) {
                if !next.contains(c) {
                    next.push(*c);
                }
            }
            *held = next;
        }
        self.apply();
    }

    /// Switches Wi-Fi discovery on or off for the person (it only runs with a group to be in).
    pub fn set_enabled(&self, on: bool) {
        self.on.store(on, Ordering::Release);
        self.apply();
    }

    /// The time source (tests give a fixed one).
    pub fn set_clock(&self, clock: Clock) {
        *self.clock.lock().unwrap() = clock;
        self.apply();
    }

    /// The groups the Wi-Fi interface is in now, as names.
    pub fn groups(&self) -> Vec<String> {
        self.wifi.lock().unwrap().as_ref().map_or_else(Vec::new, |s| s.discovery_groups().iter().map(|g| g.as_str().to_owned()).collect())
    }

    /// Whether the Wi-Fi interface is attached and switched on.
    pub fn is_on(&self) -> bool {
        self.wifi.lock().unwrap().as_ref().is_some_and(AutoWifiStatus::is_enabled)
    }

    /// Joins the groups of the circles for the time now, or none (and switches Wi-Fi discovery off) when there are no circles. Does
    /// nothing while Wi-Fi is not attached.
    pub fn apply(&self) {
        let secrets: Vec<[u8; 32]> = self.circles.lock().unwrap().iter().map(|(_, secret)| *secret).collect();
        let now = (self.clock.lock().unwrap().clone())();
        let slot = self.wifi.lock().unwrap();
        let Some(status) = slot.as_ref() else { return };
        let on = self.on.load(Ordering::Acquire);
        if self.fixed.is_some() {
            if on {
                status.enable();
            } else {
                status.disable();
            }
            return;
        }
        // cache: group-only-links (Nearby over Wi-Fi). While the page is open the Nearby group is joined first, and a peer found in it is a
        // one-at-a-time, no-transport stranger; when the page closes the group is left and the stranger is dropped with it.
        let nearby_open = self.nearby.marker().is_some();
        let ids: Vec<DiscoveryGroupId> = wanted_with_nearby(&secrets, now, nearby_open).iter().filter_map(|name| DiscoveryGroupId::parse(name).ok()).collect();
        status.set_nearby_group(if nearby_open { DiscoveryGroupId::parse(&nearby_group_name()).ok() } else { None });
        match DiscoveryGroupSet::try_from_slice(&ids) {
            Ok(set) => {
                status.replace_discovery_groups(set);
                if on {
                    status.enable();
                } else {
                    status.disable();
                }
            }
            // No circle and no Nearby page: no group, and the interface is off.
            Err(_) => {
                status.disable();
                status.replace_discovery_groups(DiscoveryGroupSet::from_singleton(self.nowhere));
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use cache_store::meet::group_circle_secret;
    use std::sync::atomic::AtomicU64;

    /// Midnight UTC of some day.
    const D: u64 = 20_450 * DAY_SECS;
    /// Noon: far from the 10-minute overlap either side of midnight, so a day has one group.
    const NOON: u64 = 12 * 3600;

    fn secret(n: u8) -> [u8; 32] {
        group_circle_secret(&[n; 32])
    }

    fn circle(n: u8) -> (CircleId, [u8; 32]) {
        (CircleId::Group([n; 16]), secret(n))
    }

    fn clock(at: &Arc<AtomicU64>) -> Clock {
        let at = at.clone();
        Arc::new(move || at.load(Ordering::SeqCst))
    }

    fn attached(fixed: Option<&[u8]>, now: u64) -> (WifiGroups, Arc<AtomicU64>, AutoWifiStatus) {
        let (groups, at, status, _page) = attached_with_page(fixed, now);
        (groups, at, status)
    }

    fn attached_with_page(fixed: Option<&[u8]>, now: u64) -> (WifiGroups, Arc<AtomicU64>, AutoWifiStatus, Arc<NearbyState>) {
        let slot = Arc::new(Mutex::new(None));
        let page = NearbyState::new();
        let groups = WifiGroups::new(slot.clone(), fixed, page.clone()).unwrap();
        let at = Arc::new(AtomicU64::new(now));
        *groups.clock.lock().unwrap() = clock(&at);
        let status = groups.interface().unwrap().status();
        *slot.lock().unwrap() = Some(status.clone());
        (groups, at, status, page)
    }

    fn names(status: &AutoWifiStatus) -> Vec<String> {
        status.discovery_groups().iter().map(|g| g.as_str().to_owned()).collect()
    }

    fn sorted_names(status: &AutoWifiStatus) -> Vec<String> {
        sorted_names_of(&names(status))
    }

    fn sorted_names_of(names: &[String]) -> Vec<String> {
        let mut v = names.to_vec();
        v.sort();
        v
    }

    #[test]
    fn a_group_name_is_32_hex_characters_that_prns_accepts_and_it_turns_with_the_day() {
        let name = group_name(&secret(1), 5);
        assert_eq!(name.len(), 32);
        assert!(name.bytes().all(|b| b.is_ascii_hexdigit()));
        assert!(DiscoveryGroupId::parse(&name).is_ok());
        assert_ne!(name, group_name(&secret(1), 6), "a new day, a new group");
        assert_ne!(name, group_name(&secret(2), 5), "a new circle, a new group");
        assert_ne!(name.as_bytes(), prns_core::interfaces::DEFAULT_DISCOVERY_GROUP_NAME.as_bytes());
    }

    #[test]
    fn only_todays_group_in_the_middle_of_the_day_and_two_in_the_overlap() {
        let s = [secret(1)];
        let today = group_name(&s[0], day(D));
        for t in [D + OVERLAP_SECS, D + 12 * 3600, D + DAY_SECS - OVERLAP_SECS - 1] {
            assert_eq!(wanted(&s, t), vec![today.clone()], "t = {}", t - D);
        }
        // 23:50 to midnight: tomorrow's group too.
        let tomorrow = group_name(&s[0], day(D) + 1);
        for t in [D + DAY_SECS - OVERLAP_SECS, D + DAY_SECS - 1] {
            assert_eq!(wanted(&s, t), vec![today.clone(), tomorrow.clone()], "t = {}", t - D);
        }
        // Midnight to 00:10: yesterday's too.
        let next_day = D + DAY_SECS;
        let yesterday = today.clone();
        for t in [next_day, next_day + OVERLAP_SECS - 1] {
            assert_eq!(wanted(&s, t), vec![tomorrow.clone(), yesterday.clone()], "t = {}", t - next_day);
        }
        assert_eq!(wanted(&s, next_day + OVERLAP_SECS), vec![tomorrow]);
    }

    #[test]
    fn five_circles_join_four_groups_the_most_recent_first_and_the_overlap_counts_toward_the_four() {
        let five: Vec<[u8; 32]> = (1..=5).map(secret).collect();
        let noon = wanted(&five, D + 12 * 3600);
        let expected: Vec<String> = five[..4].iter().map(|s| group_name(s, day(D))).collect();
        assert_eq!(noon, expected);
        // In the overlap, today's group of every circle (up to four) comes before any second group.
        let three = &five[..3];
        let overlap = wanted(three, D + DAY_SECS - 60);
        assert_eq!(overlap.len(), 4, "3 circles with 2 days is 6 wanted, 4 joined");
        for (i, s) in three.iter().enumerate() {
            assert_eq!(overlap[i], group_name(s, day(D)), "every circle has today's group");
        }
        assert_eq!(overlap[3], group_name(&three[0], day(D) + 1), "the most recent circle gets the fourth place");
        assert_eq!(wanted(&five, D + DAY_SECS - 60), expected, "five circles fill the four with today's groups");
        assert!(wanted(&[], D).is_empty());
    }

    #[test]
    fn two_circles_with_one_secret_join_one_group() {
        let s = secret(1);
        assert_eq!(wanted(&[s, s], D + NOON).len(), 1);
    }

    #[test]
    fn the_wifi_interface_starts_off_in_a_group_nobody_is_in_and_never_in_the_default_group() {
        let (_groups, _at, status) = attached(None, D + NOON);
        assert!(!status.is_enabled(), "switched off until a circle gives a group");
        let held = names(&status);
        assert_eq!(held.len(), 1);
        assert_ne!(held[0], prns_core::interfaces::DEFAULT_DISCOVERY_GROUP_NAME);
        assert_eq!(held[0].len(), 32);
    }

    #[test]
    fn no_circles_means_no_group_and_wifi_off_and_circles_switch_it_on() {
        let (groups, _at, status) = attached(None, D + NOON);
        groups.set_circles(&[]);
        assert!(!status.is_enabled());
        groups.set_circles(&[circle(1)]);
        assert!(status.is_enabled());
        assert_eq!(names(&status), vec![group_name(&secret(1), day(D))]);
        assert!(groups.is_on());
        // The last circle goes (the person left the group): off again, and in nobody's group.
        groups.set_circles(&[]);
        assert!(!status.is_enabled());
        assert_ne!(names(&status), vec![group_name(&secret(1), day(D))]);
        assert!(!groups.is_on());
    }

    #[test]
    fn a_removed_member_leaves_the_wifi_group_when_the_secret_changes() {
        let (groups, _at, status) = attached(None, D + NOON);
        groups.set_circles(&[(CircleId::Group([1; 16]), secret(1))]);
        let before = names(&status);
        // The next epoch: the group's secret is new, so its Wi-Fi group is new, and the old one is no longer joined.
        groups.set_circles(&[(CircleId::Group([1; 16]), secret(9))]);
        let after = names(&status);
        assert_eq!(after, vec![group_name(&secret(9), day(D))]);
        assert_ne!(before, after);
        assert!(!after.contains(&before[0]));
    }

    #[test]
    fn five_circles_join_only_four_groups_on_the_interface() {
        let (groups, _at, status) = attached(None, D + NOON);
        groups.set_circles(&(1..=5).map(circle).collect::<Vec<_>>());
        assert_eq!(names(&status).len(), 4);
        assert!(status.is_enabled());
        // The fifth circle changed last, so it takes a place: it goes first and the one that was last of the four drops out.
        groups.set_circles(&(1..=4).map(circle).chain([(CircleId::Group([5; 16]), secret(50))]).collect::<Vec<_>>());
        let joined = names(&status);
        assert_eq!(joined.len(), 4);
        assert!(joined.contains(&group_name(&secret(50), day(D))), "a changed circle is the most recent");
    }

    #[test]
    fn the_midnight_overlap_joins_two_groups_and_then_drops_back_to_one() {
        let (groups, at, status) = attached(None, D + 12 * 3600);
        groups.set_circles(&[circle(1)]);
        let (d0, d1) = (group_name(&secret(1), day(D)), group_name(&secret(1), day(D) + 1));
        assert_eq!(names(&status), vec![d0.clone()]);
        // 23:55: today's and tomorrow's.
        at.store(D + DAY_SECS - 300, Ordering::SeqCst);
        groups.apply();
        let mut two = names(&status);
        two.sort();
        let mut want = vec![d0.clone(), d1.clone()];
        want.sort();
        assert_eq!(two, want);
        // 00:05 the next day: the new day's and the last one's.
        at.store(D + DAY_SECS + 300, Ordering::SeqCst);
        groups.apply();
        let mut two = names(&status);
        two.sort();
        assert_eq!(two, want);
        // 00:10: only the new day's.
        at.store(D + DAY_SECS + OVERLAP_SECS, Ordering::SeqCst);
        groups.apply();
        assert_eq!(names(&status), vec![d1]);
    }

    #[test]
    fn the_circles_most_recently_changed_come_first() {
        let (groups, _at, _status) = attached(None, D + NOON);
        groups.set_circles(&[circle(1), circle(2), circle(3)]);
        let order = |g: &WifiGroups| g.circles.lock().unwrap().iter().map(|(_, s)| *s).collect::<Vec<_>>();
        assert_eq!(order(&groups), vec![secret(1), secret(2), secret(3)], "the first call keeps the given order");
        groups.set_circles(&[circle(1), circle(2), circle(3), circle(4)]);
        assert_eq!(order(&groups), vec![secret(4), secret(1), secret(2), secret(3)], "a new circle is the most recent");
        groups.set_circles(&[circle(1), (CircleId::Group([3; 16]), secret(33)), circle(4)]);
        assert_eq!(order(&groups), vec![secret(33), secret(4), secret(1)], "a changed secret is the most recent, a left circle is gone");
    }

    #[test]
    fn the_person_switching_wifi_off_holds_while_circles_change() {
        let (groups, _at, status) = attached(None, D + NOON);
        groups.set_circles(&[circle(1)]);
        assert!(status.is_enabled());
        groups.set_enabled(false);
        assert!(!status.is_enabled());
        groups.set_circles(&[circle(1), circle(2)]);
        assert!(!status.is_enabled(), "a circle change does not switch it back on");
        groups.set_enabled(true);
        assert!(status.is_enabled());
    }

    #[test]
    fn an_explicit_group_is_kept_whatever_the_circles_are() {
        let (groups, _at, status) = attached(Some(b"cache-fixed-test"), D + NOON);
        assert!(status.is_enabled());
        assert_eq!(names(&status), vec!["cache-fixed-test".to_owned()]);
        groups.set_circles(&[circle(1)]);
        assert_eq!(names(&status), vec!["cache-fixed-test".to_owned()]);
        groups.set_circles(&[]);
        assert!(status.is_enabled());
        assert!(WifiGroups::new(Arc::default(), Some(b""), NearbyState::new()).is_err(), "an empty group name is not valid");
        assert!(WifiGroups::new(Arc::default(), Some(&[b'x'; 33]), NearbyState::new()).is_err(), "more than 32 bytes is not valid");
    }

    /// The fixed Nearby Wi-Fi group, pinned: the first 16 bytes of blake3("cache nearby wifi v1") in hex (value from the Sherman run).
    #[test]
    fn the_nearby_group_name_is_pinned() {
        let name = nearby_group_name();
        assert_eq!(name, "1f4264c17c9dc1e29e3a36f6037d9558", "the Nearby Wi-Fi group name");
        assert!(DiscoveryGroupId::parse(&name).is_ok());
        assert_ne!(name, prns_core::interfaces::DEFAULT_DISCOVERY_GROUP_NAME);
        assert!(wanted(&[secret(1)], D + NOON).iter().all(|g| *g != name), "a circle's group is never the Nearby group");
    }

    #[test]
    fn the_nearby_group_comes_first_and_the_four_group_limit_still_holds() {
        let five: Vec<[u8; 32]> = (1..=5).map(secret).collect();
        let n = nearby_group_name();
        assert_eq!(wanted_with_nearby(&five, D + NOON, false), wanted(&five, D + NOON), "page closed: only the circles");
        let open = wanted_with_nearby(&five, D + NOON, true);
        assert_eq!(open.len(), 4);
        assert_eq!(open[0], n);
        assert_eq!(open[1..], wanted(&five, D + NOON)[..3], "the circles follow, the last one drops out");
        assert_eq!(wanted_with_nearby(&[], D + NOON, true), vec![n.clone()], "no circles: the Nearby group alone");
        assert!(wanted_with_nearby(&[], D + NOON, false).is_empty());
        // In the midnight overlap too: at most 4 in all.
        let overlap = wanted_with_nearby(&five[..3], D + DAY_SECS - 60, true);
        assert_eq!(overlap.len(), 4);
        assert_eq!(overlap[0], n);
    }

    #[test]
    fn an_open_page_runs_wifi_in_the_nearby_group_alone_with_no_circles_and_closing_stops_it() {
        let (groups, _at, status, page) = attached_with_page(None, D + NOON);
        groups.set_circles(&[]);
        assert!(!status.is_enabled());
        assert_eq!(status.nearby_group(), None);
        // Wire it as the node does: the page tells the groups.
        let groups = Arc::new(groups);
        let w = Arc::downgrade(&groups);
        page.set_on_change(Arc::new(move || {
            if let Some(g) = w.upgrade() {
                g.apply();
            }
        }));
        page.open();
        assert!(status.is_enabled(), "Wi-Fi runs while the page is open");
        assert_eq!(names(&status), vec![nearby_group_name()], "in the Nearby group only, never the default group");
        assert_eq!(status.nearby_group(), DiscoveryGroupId::parse(&nearby_group_name()).ok());
        page.close();
        assert!(!status.is_enabled(), "off again with the page closed and no circles");
        assert_eq!(status.nearby_group(), None, "the Nearby group is cleared");
        assert_ne!(names(&status), vec![nearby_group_name()]);
    }

    #[test]
    fn an_open_page_adds_the_nearby_group_to_the_circles_and_closing_leaves_it() {
        let (groups, _at, status, page) = attached_with_page(None, D + NOON);
        groups.set_circles(&[circle(1), circle(2)]);
        let circles_only = names(&status);
        assert_eq!(circles_only.len(), 2);
        page.open();
        groups.apply();
        let with_page = names(&status);
        assert_eq!(with_page.len(), 3);
        assert!(with_page.contains(&nearby_group_name()), "the Nearby group is joined (the set has no order)");
        for c in &circles_only {
            assert!(with_page.contains(c), "the circles stay joined");
        }
        page.close();
        groups.apply();
        assert_eq!(sorted_names(&status), sorted_names_of(&circles_only));
        assert_eq!(status.nearby_group(), None);
        // The person switching Wi-Fi off holds with the page open too.
        page.open();
        groups.set_enabled(false);
        assert!(!status.is_enabled());
    }

    #[test]
    fn an_explicit_group_ignores_the_page() {
        let (groups, _at, status, page) = attached_with_page(Some(b"cache-fixed-test"), D + NOON);
        page.open();
        groups.apply();
        assert_eq!(names(&status), vec!["cache-fixed-test".to_owned()]);
        assert_eq!(status.nearby_group(), None);
    }

    #[test]
    fn the_limit_is_the_prns_limit() {
        assert_eq!(MAX_DISCOVERY_GROUPS, 4);
    }
}
