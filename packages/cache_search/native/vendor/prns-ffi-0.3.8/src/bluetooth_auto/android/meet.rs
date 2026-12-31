// cache: group-only-links
//! Group-only links on Android: the two byte formats that cross the Kotlin boundary.
//!
//! - **Scan results in.** Android hands Rust the raw scan record of a result (`ScanRecord.getBytes()`: the main advert followed by the
//!   scan response, when the stack merged one). [`parse_scan_record`] reads its AD structures into a [`MeetSighting`], and the bridge
//!   decides with the same `admit_sighting` as the Linux backend. Kotlin never computes or compares a code.
//! - **The advert out.** [`encode_advert_blob`] puts the current advert in a flat layout Kotlin builds its `AdvertiseData` from:
//!   `uuid (16, big-endian) | main_len (1) | main manufacturer payload | scan_len (1) | scan-response manufacturer payload | [nearby uuid (16)]`.
//!   A payload is what follows the `0xFFFF` company id: the version byte, then codes (or, version 5, the Nearby marker). The payloads come
//!   from the core encoders. The trailing Nearby UUID (cache: group-only-links, step 5) is there only when the scan response is the
//!   Nearby advert: the platform adds it as a service UUID of the scan response. With no circles and the Nearby page open, `uuid` is the
//!   Nearby UUID itself, the main payload is the version-5 record, and the scan response is empty.

use prns_core::interfaces::bluetooth_auto::{
    encode_meet_scan_response, meet_manufacturer_data, MeetAdvert, MeetSighting,
};

/// The AD type of an incomplete 128-bit service UUID list.
const AD_INCOMPLETE_UUID128: u8 = 0x06;
/// The AD type of a complete 128-bit service UUID list.
const AD_UUID128: u8 = 0x07;
/// The AD type of manufacturer specific data.
const AD_MANUFACTURER: u8 = 0xff;
/// The most UUIDs and manufacturer records read from one record; a longer list is not a Cache advert.
const MAX_ENTRIES: usize = 8;
/// The largest advert blob: 16 + 1 + 5 + 1 + 25 (codes), or 16 + 1 + 5 + 1 + 5 + 16 (Nearby with circles).
pub const ADVERT_BLOB_MAX: usize = 48;

/// Reads the 128-bit service UUIDs (in their usual big-endian order) and the manufacturer data (by company id, without it) of a raw
/// scan record. Stops at a zero length byte or a structure that runs past the end, as Android's own parser does.
pub fn parse_scan_record(record: &[u8]) -> MeetSighting {
    let mut out = MeetSighting::default();
    let mut at = 0;
    while at < record.len() {
        let len = usize::from(record[at]);
        if len == 0 {
            break;
        }
        let end = at + 1 + len;
        let Some(body) = record.get(at + 2..end) else {
            break;
        };
        match record[at + 1] {
            AD_INCOMPLETE_UUID128 | AD_UUID128 => {
                let mut rest = body;
                while let Some((chunk, tail)) = rest.split_first_chunk::<16>() {
                    if out.service_uuids.len() < MAX_ENTRIES {
                        let mut uuid = *chunk;
                        uuid.reverse();
                        out.service_uuids.push(uuid);
                    }
                    rest = tail;
                }
            }
            AD_MANUFACTURER if body.len() >= 2 && out.manufacturer_data.len() < MAX_ENTRIES => {
                out.manufacturer_data.push((u16::from_le_bytes([body[0], body[1]]), body[2..].to_vec()));
            }
            _ => {}
        }
        at = end;
    }
    out
}

/// Writes the advert blob (layout above) to `out` and returns its length; 0 when `out` is too small.
pub fn encode_advert_blob(advert: &MeetAdvert, out: &mut [u8]) -> usize {
    let main = meet_manufacturer_data(advert);
    let mut scan = [0u8; 31];
    let Some(scan_len) = encode_meet_scan_response(&mut scan, advert) else {
        return 0;
    };
    // The scan response structure is `len, 0xff, company (2), payload`. cache: group-only-links (step 5): with the Nearby page open and
    // circles set, it is the Nearby UUID's structure (18 bytes) first, and its payload is the version-5 record; with no circles the
    // Nearby advert is the main advert and there is no scan response.
    let (scan_uuid, scan) = match advert.nearby {
        Some(_) if advert.nearby_only() => (None, &scan[..0]),
        Some(nearby) => (Some(nearby.uuid), &scan[18 + 4..scan_len]),
        None => (None, &scan[4..scan_len]),
    };
    let main = &main[2..];
    let tail = if scan_uuid.is_some() { 16 } else { 0 };
    let total = 16 + 1 + main.len() + 1 + scan.len() + tail;
    let (Some(slot), Ok(main_len), Ok(scan_len)) = (out.get_mut(..total), u8::try_from(main.len()), u8::try_from(scan.len())) else {
        return 0;
    };
    slot[..16].copy_from_slice(&advert.uuid);
    slot[16] = main_len;
    slot[17..17 + main.len()].copy_from_slice(main);
    slot[17 + main.len()] = scan_len;
    slot[18 + main.len()..18 + main.len() + scan.len()].copy_from_slice(scan);
    if let Some(uuid) = scan_uuid {
        slot[18 + main.len() + scan.len()..].copy_from_slice(&uuid);
    }
    total
}

#[cfg(test)]
pub(super) mod tests {
    use super::*;
    use prns_core::interfaces::bluetooth_auto::{
        admit_sighting, encode_meet_advertisement, sighting_nearby_marker, Meet, MeetCode, MeetNearby, MEET_ADVERT_VERSION,
        MEET_NEARBY_VERSION, MEET_NONCE_LEN,
    };
    use std::sync::Arc;

    pub(in super::super) const PREFIX: [u8; 12] = [0xca; 12];

    /// A circle set for tests: a circle is one secret byte, and its code is that byte repeated (the window does not matter here).
    pub(in super::super) struct StubMeet {
        pub circles: Vec<u8>,
        /// cache: group-only-links (step 5). The Nearby marker while the page is open.
        pub page: Option<[u8; 4]>,
    }

    /// The Nearby UUID the tests use.
    pub(in super::super) const NEARBY: [u8; 16] = [0x4e; 16];

    impl StubMeet {
        pub fn new(circles: &[u8]) -> Arc<Self> {
            Arc::new(Self { circles: circles.to_vec(), page: None })
        }
        /// A device with its Nearby page open.
        pub fn with_page(circles: &[u8], marker: [u8; 4]) -> Arc<Self> {
            Arc::new(Self { circles: circles.to_vec(), page: Some(marker) })
        }
        pub fn code(circle: u8) -> MeetCode {
            [circle; 4]
        }
        pub fn uuid(circle: u8) -> [u8; 16] {
            let mut uuid = [0u8; 16];
            uuid[..12].copy_from_slice(&PREFIX);
            uuid[12..].copy_from_slice(&Self::code(circle));
            uuid
        }
    }

    impl Meet for StubMeet {
        fn uuid_code(&self, uuid: &[u8; 16]) -> Option<MeetCode> {
            (uuid[..12] == PREFIX).then(|| uuid[12..].try_into().unwrap())
        }
        fn matching_code(&self, seen: &[MeetCode]) -> Option<MeetCode> {
            seen.iter().copied().find(|code| self.circles.iter().any(|c| Self::code(*c) == *code))
        }
        fn prove(&self, _: &MeetCode, _: &[u8; MEET_NONCE_LEN], _: &[u8; MEET_NONCE_LEN], _: u8) -> Option<[u8; 32]> {
            None
        }
        fn id_pad(&self, _: &MeetCode, _: &[u8; MEET_NONCE_LEN], _: &[u8; MEET_NONCE_LEN], _: u8) -> Option<[u8; 16]> {
            None
        }
        fn nonce(&self) -> [u8; MEET_NONCE_LEN] {
            [7; MEET_NONCE_LEN]
        }
        fn identity(&self) -> [u8; 16] {
            [0x55; 16]
        }
        fn advertised(&self) -> Option<MeetAdvert> {
            let codes: Vec<MeetCode> = self.circles.iter().map(|c| Self::code(*c)).collect();
            let nearby = self.nearby_marker().map(|marker| MeetNearby { uuid: NEARBY, marker });
            let Some(primary) = codes.first().copied() else {
                return nearby.map(|n| MeetAdvert { uuid: n.uuid, second: None, scan_response: Vec::new(), nearby: Some(n) });
            };
            let mut uuid = [0u8; 16];
            uuid[..12].copy_from_slice(&PREFIX);
            uuid[12..].copy_from_slice(&primary);
            Some(MeetAdvert { uuid, second: codes.get(1).copied(), scan_response: codes, nearby })
        }
        fn nearby_exception(&self, sighting: &MeetSighting) -> bool {
            let (Some(own), Some(theirs)) = (self.nearby_marker(), sighting_nearby_marker(&NEARBY, sighting)) else {
                return false;
            };
            own < theirs
        }
        fn nearby_marker(&self) -> Option<[u8; 4]> {
            self.page
        }
    }

    /// A raw scan record as Android returns it: AD structures, then zero padding.
    pub(in super::super) fn record(uuids: &[[u8; 16]], manufacturer: &[(u16, Vec<u8>)]) -> Vec<u8> {
        let mut out = vec![2, 0x01, 0x06];
        for uuid in uuids {
            let mut little = *uuid;
            little.reverse();
            out.extend_from_slice(&[17, AD_UUID128]);
            out.extend_from_slice(&little);
        }
        for (company, data) in manufacturer {
            out.extend_from_slice(&[u8::try_from(3 + data.len()).unwrap(), AD_MANUFACTURER]);
            out.extend_from_slice(&company.to_le_bytes());
            out.extend_from_slice(data);
        }
        out.extend_from_slice(&[0; 9]);
        out
    }

    #[test]
    fn the_scan_record_parser_reads_uuids_and_manufacturer_data() {
        let mfr = [MEET_ADVERT_VERSION, 1, 2, 3, 4];
        let parsed = parse_scan_record(&record(&[StubMeet::uuid(5)], &[(0xffff, mfr.to_vec()), (0x004c, vec![9])]));
        assert_eq!(parsed.service_uuids, vec![StubMeet::uuid(5)]);
        assert_eq!(parsed.manufacturer_data, vec![(0xffff, mfr.to_vec()), (0x004c, vec![9])]);
        // A structure that runs past the end is dropped, and the parse stops there.
        let mut cut = record(&[StubMeet::uuid(5)], &[]);
        cut.truncate(cut.len() - 9 - 3);
        assert!(parse_scan_record(&cut).service_uuids.is_empty());
        assert_eq!(parse_scan_record(&[]), MeetSighting::default());
    }

    #[test]
    fn the_advert_blob_carries_the_uuid_and_the_core_encoders_payloads() {
        let meet = StubMeet::new(&[1, 2, 3, 4, 5, 6, 7]);
        let advert = meet.advertised().unwrap();
        let mut blob = [0u8; ADVERT_BLOB_MAX];
        let n = encode_advert_blob(&advert, &mut blob);
        assert_eq!(n, 16 + 1 + 5 + 1 + 25);
        assert_eq!(&blob[..16], &StubMeet::uuid(1));
        // Main manufacturer payload: the version byte and the second code.
        assert_eq!(blob[16], 5);
        assert_eq!(&blob[17..22], &[MEET_ADVERT_VERSION, 2, 2, 2, 2]);
        // Scan response payload: the version byte and the first six codes (a seventh circle is not advertised).
        assert_eq!(blob[22], 25);
        let mut want = vec![MEET_ADVERT_VERSION];
        for circle in 1u8..=6 {
            want.extend_from_slice(&StubMeet::code(circle));
        }
        assert_eq!(&blob[23..n], &want[..]);
        // The same bytes the core scan-response encoder writes, after its length, type and company id.
        let mut scan = [0u8; 31];
        let scan_len = encode_meet_scan_response(&mut scan, &advert).unwrap();
        assert_eq!(&scan[4..scan_len], &blob[23..n]);
        // The public Prns UUID is nowhere in it, and the main advert encoder agrees on the UUID.
        let mut main = [0u8; 31];
        let main_len = encode_meet_advertisement(&mut main, &advert).unwrap();
        let mut little = advert.uuid;
        little.reverse();
        assert_eq!(&main[5..21], &little);
        assert!(main_len <= 31);
        // One circle: no second code.
        let one = StubMeet::new(&[9]).advertised().unwrap();
        let n = encode_advert_blob(&one, &mut blob);
        assert_eq!((blob[16], blob[17], blob[18]), (1, MEET_ADVERT_VERSION, 5));
        assert_eq!(n, 16 + 1 + 1 + 1 + 5);
        // A buffer that is too small gets nothing.
        assert_eq!(encode_advert_blob(&advert, &mut [0u8; 20]), 0);
    }

    // cache: group-only-links (step 5)
    #[test]
    fn the_nearby_advert_blob_has_the_marker_in_the_scan_response_or_in_the_main_advert() {
        let mut blob = [0u8; ADVERT_BLOB_MAX];
        // With circles the codes stay in the main advert; the scan response carries the version-5 record and the Nearby UUID.
        let with_circles = StubMeet::with_page(&[1, 2], [9, 8, 7, 6]).advertised().unwrap();
        let n = encode_advert_blob(&with_circles, &mut blob);
        assert_eq!(n, 16 + 1 + 5 + 1 + 5 + 16);
        assert_eq!(&blob[..16], &StubMeet::uuid(1));
        assert_eq!(&blob[16..22], &[5, MEET_ADVERT_VERSION, 2, 2, 2, 2]);
        assert_eq!(&blob[22..28], &[5, MEET_NEARBY_VERSION, 9, 8, 7, 6]);
        assert_eq!(&blob[28..n], &NEARBY);
        // With no circles the Nearby advert is the main advert: its UUID, the version-5 record, and nothing else.
        let alone = StubMeet::with_page(&[], [9, 8, 7, 6]).advertised().unwrap();
        let n = encode_advert_blob(&alone, &mut blob);
        assert_eq!(&blob[..n], &[&NEARBY[..], &[5, MEET_NEARBY_VERSION, 9, 8, 7, 6][..], &[0u8][..]].concat()[..]);
        // The record parses back as a Nearby sighting, and as no circle code.
        let seen = parse_scan_record(&record(&[NEARBY], &[(0xffff, vec![MEET_NEARBY_VERSION, 9, 8, 7, 6])]));
        assert_eq!(sighting_nearby_marker(&NEARBY, &seen), Some([9, 8, 7, 6]));
        assert_eq!(admit_sighting(&*StubMeet::new(&[1]), &seen), None);
        // No page: no advert without circles.
        assert!(StubMeet::new(&[]).advertised().is_none());
    }

    #[test]
    fn a_parsed_record_is_admitted_only_with_a_matching_code() {
        let meet = StubMeet::new(&[1, 2]);
        let member = StubMeet::code(2);
        let stranger = StubMeet::code(99);
        // The scan response's codes, the main advert's circle UUID or its second code: any one matching admits the device.
        let in_response = record(&[StubMeet::uuid(99)], &[(0xffff, [&[MEET_ADVERT_VERSION][..], &stranger[..], &member[..]].concat())]);
        assert_eq!(admit_sighting(&*meet, &parse_scan_record(&in_response)), Some(member));
        let in_uuid = record(&[StubMeet::uuid(2)], &[]);
        assert_eq!(admit_sighting(&*meet, &parse_scan_record(&in_uuid)), Some(member));
        // No code, the public Prns advert of a stranger, a stranger's code or an old version byte: not admitted.
        for none in [
            record(&[], &[]),
            record(&[[0x37; 16]], &[(0xffff, vec![3, 0])]),
            record(&[StubMeet::uuid(99)], &[(0xffff, [&[MEET_ADVERT_VERSION][..], &stranger[..]].concat())]),
            record(&[], &[(0xffff, [&[3u8][..], &member[..]].concat())]),
        ] {
            assert_eq!(admit_sighting(&*meet, &parse_scan_record(&none)), None);
        }
    }
}
