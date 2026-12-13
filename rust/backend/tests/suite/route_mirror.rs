//! `backend::route_mirror`: a route tile's queue key and kind.

use backend::lean::{MirrorTile, tile_key};
use backend::route_mirror::{mode_of, parse_queue_key, queue_key, queue_kind};

/// The key gives back the very tile, bit for bit: the device is asked for the
/// box the plan made, and its rows land under the plan's tile key.
#[test]
fn a_tile_key_reads_back_exactly() {
    let t = MirrorTile {
        min_lat: 51.283_335_117_281_76,
        max_lat: 51.420_001_8,
        min_lon: -0.510_375_1,
        max_lon: -0.3,
    };
    let back = parse_queue_key(&queue_key(&t)).expect("reads back");
    assert_eq!(
        [back.min_lat, back.max_lat, back.min_lon, back.max_lon].map(f64::to_bits),
        [t.min_lat, t.max_lat, t.min_lon, t.max_lon].map(f64::to_bits)
    );
    assert_eq!(tile_key(&back), tile_key(&t));
    // Not a tile: too few bounds, too many, a word, or an empty box.
    for bad in [
        "51.2,-0.5,51.4",
        "1,2,3,4,5",
        "a,b,c,d",
        "51.4,-0.3,51.2,-0.5",
        "",
    ] {
        assert!(parse_queue_key(bad).is_none(), "{bad:?}");
    }
}

/// Each mode has its own kind, and no other kind reads as a route tile.
#[test]
fn a_route_kind_names_its_mode() {
    for m in ["bus", "rail"] {
        assert_eq!(mode_of(&queue_kind(m)), Some(m));
    }
    for other in ["routes_tram", "osm_railway", "nominatim_18", "routes_"] {
        assert_eq!(mode_of(other), None, "{other}");
    }
}
