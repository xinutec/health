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

#[test]
fn a_mode_this_version_does_not_name_reads_as_other() {
    use health_api::v1::Doing;
    let d: Doing = serde_json::from_value(serde_json::json!("cycling")).unwrap();
    assert_eq!(d, Doing::Other);
    let t: Doing = serde_json::from_value(serde_json::json!("train")).unwrap();
    assert_eq!(t, Doing::Train);
}
