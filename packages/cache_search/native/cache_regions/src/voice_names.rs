//! Shared, version 1 voice-name key and geographic cell helpers.
use unicode_normalization::UnicodeNormalization;

/// Normalize typographic apostrophes, NFC, case, and whitespace for dictionary keys.
pub fn key(text: &str) -> String {
    let apostrophes: String = text.chars().map(|c| match c {
        '\u{2018}' | '\u{2019}' | '\u{02bc}' | '\u{FF07}' => '\'',
        c => c,
    }).collect();
    apostrophes.nfc().flat_map(char::to_lowercase).collect::<String>().split_whitespace().collect::<Vec<_>>().join(" ")
}

/// Return sorted unique level-1 cells for a point or the vertices of a line.
pub fn cells_for_points(points: &[(f64, f64)]) -> Vec<u64> {
    let mut cells: Vec<u64> = points.iter().filter(|(lat, lon)| lat.is_finite() && lon.is_finite())
        .map(|(lat, lon)| super::geo::tile_id(1, *lon, *lat)).collect();
    cells.sort_unstable();
    cells.dedup();
    cells
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn normalizes_nfc_apostrophes_and_spacing() {
        assert_eq!(key("  COEUR D’ALÈNE  "), "coeur d'alène");
        assert_eq!(key("Cafe\u{301}"), "café");
    }
    #[test]
    fn cells_are_sorted_unique() {
        assert_eq!(cells_for_points(&[(43.6, -116.2), (43.61, -116.2)]).len(), 1);
    }
}
