use hop_core::{
    crypto::Identity,
    pq_identity::{self, ContactCode},
};
use libcrux_ml_dsa::ml_dsa_65::{self, MLDSA65Signature, MLDSA65VerificationKey};
use serde_json::Value;

fn hex(s: &str) -> Vec<u8> {
    assert_eq!(s.len() % 2, 0);
    s.as_bytes()
        .chunks_exact(2)
        .map(|c| u8::from_str_radix(std::str::from_utf8(c).unwrap(), 16).unwrap())
        .collect()
}
fn bytes(v: &Value, field: &str) -> Vec<u8> {
    hex(v[field].as_str().unwrap())
}

#[test]
fn hybrid_signature_and_contact_code() {
    let identity = Identity::from_secret_bytes(&[42; 32]);
    let public = pq_identity::public_key(&identity).unwrap();
    let code = ContactCode {
        routing_key: identity.address(),
        commitment: pq_identity::commitment(&public),
    };
    let encoded = code.encode();
    assert_eq!(ContactCode::decode(&encoded).unwrap(), code);
    assert!(ed25519_dalek::VerifyingKey::from_bytes(&code.address().unwrap()).is_err());
    let mut corrupted = encoded.into_bytes();
    let last = corrupted.len() - 1;
    corrupted[last] = if corrupted[last] == b'1' { b'2' } else { b'1' };
    assert!(ContactCode::decode(std::str::from_utf8(&corrupted).unwrap()).is_err());
    let mut signature = pq_identity::sign(&identity, b"hello").unwrap();
    assert!(pq_identity::verify_hybrid(
        &identity.address(),
        &public,
        b"hello",
        &signature
    ));
    signature.ed25519[0] ^= 1;
    assert!(!pq_identity::verify_hybrid(
        &identity.address(),
        &public,
        b"hello",
        &signature
    ));
    signature.ed25519[0] ^= 1;
    signature.mldsa[0] ^= 1;
    assert!(!pq_identity::verify_hybrid(
        &identity.address(),
        &public,
        b"hello",
        &signature
    ));
}

// C2SP Wycheproof testvectors_v1/mldsa_65_verify_test.json.
#[test]
fn wycheproof_mldsa65_verify() {
    let root: Value =
        serde_json::from_str(include_str!("vectors/mldsa_65_wycheproof.json")).unwrap();
    for group in root["testGroups"].as_array().unwrap() {
        let pk: Result<[u8; 1952], _> = bytes(group, "publicKey").try_into();
        for test in group["tests"].as_array().unwrap() {
            let sig: Result<[u8; 3309], _> = bytes(test, "sig").try_into();
            let context = test["ctx"].as_str().map(hex).unwrap_or_default();
            let actual = match (pk.as_ref(), sig) {
                (Ok(pk), Ok(sig)) => ml_dsa_65::verify(
                    &MLDSA65VerificationKey::new(*pk),
                    &bytes(test, "msg"),
                    &context,
                    &MLDSA65Signature::new(sig),
                )
                .is_ok(),
                _ => false,
            };
            assert_eq!(
                actual,
                test["result"] == "valid",
                "Wycheproof {}",
                test["tcId"]
            );
        }
    }
}

// NIST ACVP-Server commit 975de31, ML-DSA-sigVer-FIPS204, pure signatures.
#[test]
fn nist_acvp_mldsa65_verify() {
    let prompt: Value =
        serde_json::from_str(include_str!("vectors/mldsa_nist_prompt.json")).unwrap();
    let expected: Value =
        serde_json::from_str(include_str!("vectors/mldsa_nist_expected.json")).unwrap();
    let mut count = 0;
    for group in prompt["testGroups"].as_array().unwrap() {
        if group["parameterSet"] != "ML-DSA-65"
            || group["preHash"] == "preHash"
            || group["externalMu"] == true
        {
            continue;
        }
        let result_group = expected["testGroups"]
            .as_array()
            .unwrap()
            .iter()
            .find(|g| g["tgId"] == group["tgId"])
            .unwrap();
        for test in group["tests"].as_array().unwrap() {
            let key = MLDSA65VerificationKey::new(bytes(test, "pk").try_into().unwrap());
            let sig = MLDSA65Signature::new(bytes(test, "signature").try_into().unwrap());
            let message = bytes(test, "message");
            let actual = if group["signatureInterface"] == "internal" {
                ml_dsa_65::verify_internal(&key, &message, &sig).is_ok()
            } else {
                ml_dsa_65::verify(&key, &message, &bytes(test, "context"), &sig).is_ok()
            };
            let result = result_group["tests"]
                .as_array()
                .unwrap()
                .iter()
                .find(|r| r["tcId"] == test["tcId"])
                .unwrap();
            assert_eq!(
                actual,
                result["testPassed"].as_bool().unwrap(),
                "NIST {}",
                test["tcId"]
            );
            count += 1;
        }
    }
    assert_eq!(count, 30);
}
