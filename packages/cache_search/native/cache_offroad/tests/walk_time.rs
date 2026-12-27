//! The time a walk is shown to take (the route's `step_s`) against the speed a person really walks, and the guarantee that fixing the
//! shown time left the choice of route alone. On a trail, path or road a walker goes at Tobler's own speed (about 5 km/h on the flat);
//! only on open ground does the 0.6 off-path factor apply (about 3 km/h). The search's preferences (a trail's friction, the land-cost
//! multiplier, a barrier's 5x, the penalty on a steep step) steer the choice of route and are not time.
use cache_offroad::astar::*;
use cache_offroad::cost::{Mode, Variant};
use cache_offroad::pack::MemPack;
use cache_offroad::router::{Boundary, RequestMode, RouteOptions, Router, RouteRequest};
use cache_offroad::valhalla::*;
use std::sync::Mutex;

const FROM: (f64, f64) = (42.5558, -114.4701);
/// 1.7 km due north of FROM.
const TO_17KM: (f64, f64) = (42.5558 + 0.015322, -114.4701);
/// The same corner as the other route tests: about 1.3 km across.
const TO_DIAG: (f64, f64) = (42.565, -114.46);

/// Finds no road.
struct NoRoad(Mutex<()>);
impl Valhalla for NoRoad {
    fn locate(&self, _: f64, _: f64, _: &str) -> Option<LocateSnap> {
        None
    }
    fn route(&self, f: (f64, f64), t: (f64, f64), c: &str) -> Result<Trip, ValhallaError> {
        self.route_with(&RouteEnd::at(f), &RouteEnd::at(t), c, &CostingOpts::default())
    }
    fn route_with(&self, f: &RouteEnd, t: &RouteEnd, _: &str, _: &CostingOpts) -> Result<Trip, ValhallaError> {
        let shape = vec![f.point(), t.point()];
        Ok(Trip { shape_encoded: encode_polyline6(&shape), shape, maneuvers: vec![Maneuver::default()], length_km: 1.0, time_s: 100.0 })
    }
    fn trace_attributes(&self, _: &str) -> Result<Trace, ValhallaError> {
        Err(ValhallaError::msg("none"))
    }
}

fn world_between(a: (f64, f64), b: (f64, f64)) -> MemPack {
    let (gr, gc) = cache_offroad::grid::global_pixel((a.0 + b.0) / 2.0, (a.1 + b.1) / 2.0).unwrap();
    let mut p = MemPack::blank(600, 600, 1300.0);
    p.row0 = gr - 300;
    p.col0 = gc - 300;
    p
}

/// (shown seconds, route km) of a foot route over `world`.
fn shown(world: &MemPack, to: (f64, f64), mode: Mode, variant: Variant) -> (f64, f64) {
    let v = NoRoad(Mutex::new(()));
    let mut rr = RouteRequest::new(FROM, to, RequestMode::Single(mode), Boundary::Pragmatic);
    rr.variant = variant;
    rr.collect_detail = true;
    let r = Router { pack: world, elevation: world, valhalla: &v, opts: RouteOptions::default() }.route(&rr).expect("a route");
    (r.detail.as_ref().expect("detail").step_s.iter().sum::<f64>(), r.total_distance_km)
}

fn kmh(world: &MemPack, to: (f64, f64)) -> f64 {
    let (s, km) = shown(world, to, Mode::Foot, Variant::Standard);
    km / (s / 3600.0)
}

/// Tobler's speed on the flat (the walking speed the shown time must give on a trail): 6 km/h * exp(-3.5 * 0.05).
fn tobler_flat() -> f64 {
    6.0 * (-3.5f64 * 0.05).exp()
}

#[test]
fn a_flat_trail_walk_of_1_7_km_shows_about_20_minutes() {
    for trail in [5u8, 15, 25] {
        let mut world = world_between(FROM, TO_17KM);
        world.trails = vec![trail; world.rows * world.cols];
        let (s, km) = shown(&world, TO_17KM, Mode::Foot, Variant::Standard);
        assert!((1.6..=1.9).contains(&km), "trail {trail}: {km} km");
        let minutes = s / 60.0;
        println!("trail value {trail}: shown {minutes:.1} min over {km:.2} km");
        // 1.7 km at Tobler's 5.04 km/h is 20.2 min; the route may be a few per cent longer than the straight line
        assert!((18.0..=22.0).contains(&minutes), "trail value {trail}: shown {minutes:.1} min over {km:.2} km");
        let k = kmh(&world, TO_17KM);
        assert!((k - tobler_flat()).abs() / tobler_flat() < 0.02, "trail value {trail}: {k:.2} km/h");
    }
}

#[test]
fn an_off_trail_flat_walk_still_shows_the_slower_off_path_time() {
    let world = world_between(FROM, TO_17KM);
    let (s, km) = shown(&world, TO_17KM, Mode::Foot, Variant::Standard);
    let k = km / (s / 3600.0);
    let want = 0.6 * tobler_flat();
    assert!((k - want).abs() / want < 0.02, "{k:.2} km/h, want {want:.2}");
    println!("off trail: shown {:.1} min over {km:.2} km ({k:.2} km/h)", s / 60.0);
    // so 1.7 km takes about 34 minutes off trail
    assert!((30.0..=38.0).contains(&(s / 60.0)), "{:.1} min", s / 60.0);
}

#[test]
fn the_land_cost_of_open_ground_is_not_time() {
    // dense land cover and a high friction layer make the search dislike the ground (and avoid it where it can); the shown time of the walk
    // across it is still the walker's speed, not the speed times the dislike
    let mut world = world_between(FROM, TO_17KM);
    world.friction = vec![90; world.rows * world.cols];
    world.class = Some(vec![10; world.rows * world.cols]);
    let k = kmh(&world, TO_17KM);
    let want = 0.6 * tobler_flat();
    assert!((k - want).abs() / want < 0.02, "{k:.2} km/h, want {want:.2}");
}

#[test]
fn other_machines_show_the_machines_speed_not_the_searchs_dislike_of_the_ground() {
    // open flat ground with a land-cost layer: bicycle (Herzog 12), dirt bike (30), quad (25), car (Linear 40, which the search also
    // penalises 5x on flat open ground)
    let mut world = world_between(FROM, TO_17KM);
    world.friction = vec![60; world.rows * world.cols];
    world.class = Some(vec![30; world.rows * world.cols]);
    for (mode, variant, lo, hi) in [
        (Mode::TwoW, Variant::Standard, 6.0, 14.0),
        (Mode::TwoW, Variant::Moto, 14.0, 34.0),
        (Mode::FourW, Variant::Standard, 12.0, 30.0),
    ] {
        let (s, km) = shown(&world, TO_17KM, mode, variant);
        let k = km / (s / 3600.0);
        assert!((lo..=hi).contains(&k), "{mode:?} {variant:?}: {k:.1} km/h, plausible is {lo} to {hi}");
    }
}

// ---- the kernel: the search's edge cost is what it was, the shown time leaves the preferences out --------------------------------

fn flat_params<'a>(mult: &'a [f32], friction: &'a [f64]) -> ModeParams<'a> {
    ModeParams {
        cost_mult: mult, stride: 1, mode: 0, trail_friction: friction, max_grade: 40.0f64.to_radians().tan(),
        speed_function_id: 0, base_speed_kmh: 6.0,
    }
}

#[test]
fn the_search_edge_cost_is_unchanged_and_the_shown_time_leaves_the_preferences_out() {
    let inf = f64::INFINITY;
    let (cell, dist) = (30.0, 30.0);
    let flat = vec![0f32; 4];
    let mult = vec![2f32; 4];
    let mut friction = vec![inf; 256];
    friction[15] = 0.3;
    let mp = flat_params(&mult, &friction);
    let off_path = 0.6 * 6.0 * (-3.5f64 * 0.05).exp();
    let on_path = 6.0 * (-3.5f64 * 0.05).exp();
    let t = |trails: &[u8], barr: &[u8], b: i64, travel: bool| {
        let f = if travel { movement_travel_time } else { movement_edge_time };
        f(0, 0, 0, 1, 0, 1, 2, &flat, &mp, trails, barr, b, cell, cell)
    };
    let none = [0u8; 4];
    let trail = [15u8, 15, 0, 0];
    let wall = [0u8, 255, 0, 0];
    let close = |a: f64, b: f64| (a - b).abs() < 1e-9 * b.abs().max(1.0);
    // the search (travel = false): open ground costs time * the land multiplier, a trail costs time * friction, a barrier 5x
    assert!(close(t(&none, &none, 2, false), dist * 3.6 / off_path * 2.0));
    assert!(close(t(&trail, &none, 2, false), dist * 3.6 / off_path * 0.3));
    assert!(close(t(&none, &wall, 1, false), dist * 3.6 / off_path * 2.0 * 5.0));
    assert!(t(&none, &wall, 0, false).is_infinite());
    // the shown time: the walker's speed, none of those
    assert!(close(t(&none, &none, 2, true), dist * 3.6 / off_path));
    assert!(close(t(&trail, &none, 2, true), dist * 3.6 / on_path));
    assert!(close(t(&none, &wall, 1, true), dist * 3.6 / off_path));
    // a step that is not allowed stays not allowed
    assert!(t(&none, &wall, 0, true).is_infinite());
    let blocked = vec![f32::INFINITY; 4];
    let mpb = flat_params(&blocked, &friction);
    assert!(movement_travel_time(0, 0, 0, 1, 0, 1, 2, &flat, &mpb, &none, &none, 2, cell, cell).is_infinite());
    let mut steep = flat.clone();
    steep[1] = 1000.0;
    assert!(movement_travel_time(0, 0, 0, 1, 0, 1, 2, &steep, &mp, &none, &none, 2, cell, cell).is_infinite());
    assert!(movement_edge_time(0, 0, 0, 1, 0, 1, 2, &steep, &mp, &none, &none, 2, cell, cell).is_infinite());
}

#[test]
fn a_steep_but_possible_step_costs_the_search_more_but_takes_only_the_walkers_time() {
    // 45 degrees on a 40 degree limit: the search's smooth penalty prefers to avoid it; the walk over it is Tobler's time
    let cell = 30.0;
    let mult = vec![1f32; 4];
    let friction = vec![f64::INFINITY; 256];
    let mp = flat_params(&mult, &friction);
    let none = [0u8; 4];
    let elev = vec![0f32, 30.0, 0.0, 0.0]; // 30 m up over 30 m: grade 1.0 (45 degrees)
    let search = movement_edge_time(0, 0, 0, 1, 0, 1, 2, &elev, &mp, &none, &none, 2, cell, cell);
    let shown = movement_travel_time(0, 0, 0, 1, 0, 1, 2, &elev, &mp, &none, &none, 2, cell, cell);
    let speed = 0.6 * 6.0 * (-3.5f64 * (1.0f64 + 0.05).abs()).exp();
    assert!((shown - cell * 3.6 / speed).abs() < 1e-9 * shown);
    assert!(search > shown * 1.5, "search {search}, shown {shown}");
}

// ---- the choice of route is unchanged --------------------------------------------------------------------------------------------

/// A world with a trail, a hill, a barrier band, forest and a friction layer, so the search has real choices.
fn mixed_world() -> MemPack {
    let mut w = world_between(FROM, TO_DIAG);
    let (rows, cols) = (w.rows, w.cols);
    for r in 0..rows {
        for c in 0..cols {
            let (dr, dc) = (r as i64 - 300, c as i64 - 300);
            let hill = (90 - (dr * dr + dc * dc) / 80).max(0);
            w.elev[r * cols + c] += hill as f32;
            if (r + c) % 97 < 9 && c > 150 && c < 450 {
                w.friction[r * cols + c] = 70;
            }
            if r > 240 && r < 360 && c > 330 && c < 380 {
                w.class.as_mut().unwrap()[r * cols + c] = 10;
            }
            if (r as i64 - 330).abs() < 3 && c < 260 {
                w.barriers[r * cols + c] = 255;
            }
            if (r as i64 - (c as i64 - 40)).abs() < 2 && c > 200 && c < 420 {
                w.trails[r * cols + c] = 15;
            }
        }
    }
    w
}

fn fnv(h: &mut u64, bytes: &[u8]) {
    for b in bytes {
        *h ^= *b as u64;
        *h = h.wrapping_mul(0x100000001b3);
    }
}

/// FNV-1a over the chosen path (every coordinate's bits) and the search cost's bits, per mode.
fn route_fingerprint(mode: Mode, variant: Variant, boundary: Boundary) -> (u64, usize) {
    let world = mixed_world();
    let v = NoRoad(Mutex::new(()));
    let mut rr = RouteRequest::new(FROM, TO_DIAG, RequestMode::Single(mode), boundary);
    rr.variant = variant;
    let r = Router { pack: &world, elevation: &world, valhalla: &v, opts: RouteOptions::default() }.route(&rr).expect("a route");
    let mut h = 0xcbf29ce484222325u64;
    for (lon, lat) in &r.combined {
        fnv(&mut h, &lon.to_bits().to_le_bytes());
        fnv(&mut h, &lat.to_bits().to_le_bytes());
    }
    fnv(&mut h, &r.cost_s.to_bits().to_le_bytes());
    (h, r.combined.len())
}

/// Recorded on the code before the shown-time change (origin/main 1807e0223): the path chosen and the search cost, bit for bit.
#[test]
fn the_route_chosen_and_the_search_cost_are_what_they_were() {
    let cases: [(Mode, Variant, Boundary, u64, usize); 4] = [
        (Mode::Foot, Variant::Standard, Boundary::Pragmatic, 0x8352a0305ff2a3ae, 74),
        (Mode::Foot, Variant::Standard, Boundary::Strict, 0x8352a0305ff2a3ae, 74),
        (Mode::TwoW, Variant::Moto, Boundary::Pragmatic, 0xf04b2c9ab9821be9, 107),
        (Mode::FourW, Variant::Standard, Boundary::Pragmatic, 0xe90ff84aabda60ce, 108),
    ];
    let mut wrong = vec![];
    for (mode, variant, boundary, want, want_len) in cases {
        let got = route_fingerprint(mode, variant, boundary);
        if got != (want, want_len) {
            wrong.push(format!("({mode:?}, {variant:?}, {boundary:?}, {:#x}, {})", got.0, got.1));
        }
    }
    assert!(wrong.is_empty(), "paths or search costs differ from the recorded ones: {}", wrong.join(" "));
}

