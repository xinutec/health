//! What goes over the wire: camelCase, and back again unchanged.

use health_api::v1::Position;

#[test]
fn the_wire_is_camel_case() {
    let p = Position {
        lat: 51.5,
        lon: -0.1,
        accuracy_m: Some(8.0),
        taken_at: 1_900_000_000,
    };
    let j = serde_json::to_value(&p).unwrap();
    assert_eq!(j["accuracyM"], 8.0);
    assert_eq!(j["takenAt"], 1_900_000_000);
    let back: Position = serde_json::from_value(j).unwrap();
    assert_eq!(back, p);
}
