use super::*;
use crate::discover::{Advert, ADVERT_VERSION};
use serde::Deserialize;

#[derive(Deserialize)]
struct StableWire {
    release: String,
    bundle_version: u8,
    advert_version: u8,
    bundles: Vec<Vector>,
    adverts: Vec<Vector>,
}

#[derive(Deserialize)]
struct Vector {
    name: String,
    bytes_hex: String,
}

fn bytes(hex: &str) -> Vec<u8> {
    assert_eq!(hex.len() % 2, 0, "odd-length wire vector");
    hex.as_bytes()
        .chunks_exact(2)
        .map(|pair| u8::from_str_radix(std::str::from_utf8(pair).unwrap(), 16).unwrap())
        .collect()
}

#[test]
fn previous_stable_wire_is_accepted() {
    let stable: StableWire = serde_json::from_str(include_str!("../vectors/stable-wire.json"))
        .expect("stable wire corpus parses");
    assert!(!stable.release.is_empty());
    assert!(is_supported_bundle_version(stable.bundle_version));
    assert_eq!(ADVERT_VERSION, stable.advert_version);
    assert!(!stable.bundles.is_empty());
    assert!(!stable.adverts.is_empty());
    for vector in &stable.bundles {
        let raw = bytes(&vector.bytes_hex);
        assert_eq!(raw.first(), Some(&stable.bundle_version), "{}", vector.name);
        let bundle = Bundle::from_bytes(&raw).expect(&vector.name);
        bundle.verify().expect(&vector.name);
    }
    for vector in &stable.adverts {
        let advert: Advert = postcard::from_bytes(&bytes(&vector.bytes_hex)).expect(&vector.name);
        assert_eq!(
            advert.body.version, stable.advert_version,
            "{}",
            vector.name
        );
        advert.verify().expect(&vector.name);
    }
}
