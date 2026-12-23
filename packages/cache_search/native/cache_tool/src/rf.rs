//! Constants and first Fresnel radius shared by the calculator and terrain profile.

pub const SPEED_OF_LIGHT_M_S: f64 = 299_792_458.0;
pub const EARTH_RADIUS_M: f64 = 6_371_008.8;
pub const EFFECTIVE_EARTH_RADIUS_M: f64 = EARTH_RADIUS_M * (4.0 / 3.0);

/// First Fresnel radius in metres at distances d1 and d2 from the two ends.
pub fn fresnel_radius_m(d1_m: f64, d2_m: f64, frequency_hz: f64) -> f64 {
    if d1_m == 0.0 || d2_m == 0.0 {
        return 0.0;
    }
    (SPEED_OF_LIGHT_M_S * (d1_m / (d1_m + d2_m)) * d2_m).sqrt() / frequency_hz.sqrt()
}
