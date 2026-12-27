use super::*;

fn bytes<const N: usize>(value: &serde_json::Value) -> [u8; N] {
    let hex = value.as_str().unwrap();
    assert_eq!(hex.len(), N * 2);
    let mut result = [0; N];
    for (byte, pair) in result.iter_mut().zip(hex.as_bytes().chunks_exact(2)) {
        *byte = u8::from_str_radix(std::str::from_utf8(pair).unwrap(), 16).unwrap();
    }
    result
}

#[test]
fn nist_acvp_ml_kem_1024() {
    let vectors: serde_json::Value =
        serde_json::from_str(include_str!("../vectors/ml-kem-1024-acvp.json")).unwrap();
    let kg = &vectors["keygen"];
    let mut seed = [0; 64];
    seed[..32].copy_from_slice(&bytes::<32>(&kg["d"]));
    seed[32..].copy_from_slice(&bytes::<32>(&kg["z"]));
    let keypair = portable::generate_key_pair(seed);
    assert_eq!(keypair.pk(), &bytes::<PUBLIC_KEY_SIZE>(&kg["ek"]));
    assert_eq!(keypair.private_key().as_slice(), &bytes::<3168>(&kg["dk"]));

    let enc = &vectors["encapsulation"];
    let public = MlKem1024PublicKey::from(bytes::<PUBLIC_KEY_SIZE>(&enc["ek"]));
    let (ciphertext, shared) = portable::encapsulate(&public, bytes::<32>(&enc["m"]));
    assert_eq!(ciphertext.as_slice(), &bytes::<CIPHERTEXT_SIZE>(&enc["c"]));
    assert_eq!(shared, bytes::<32>(&enc["k"]));

    let dec = &vectors["decapsulation"];
    let private = libcrux_ml_kem::mlkem1024::MlKem1024PrivateKey::from(bytes::<3168>(&dec["dk"]));
    let ciphertext = MlKem1024Ciphertext::from(bytes::<CIPHERTEXT_SIZE>(&dec["c"]));
    assert_eq!(
        portable::decapsulate(&private, &ciphertext),
        bytes::<32>(&dec["k"])
    );
}

#[test]
fn hybrid_derivation_binds_every_input() {
    let x = [1; 32];
    let k = [2; 32];
    let ct = [3; CIPHERTEXT_SIZE];
    let ek = [4; PUBLIC_KEY_SIZE];
    let ephemeral = [5; 32];
    let address = [6; 32];
    let expected = seal_key(&x, &k, &ct, &ek, &ephemeral, &address);
    let mut changed_ct = ct;
    changed_ct[0] ^= 1;
    let mut changed_ek = ek;
    changed_ek[0] ^= 1;
    for changed in [
        seal_key(&[0; 32], &k, &ct, &ek, &ephemeral, &address),
        seal_key(&x, &[0; 32], &ct, &ek, &ephemeral, &address),
        seal_key(&x, &k, &changed_ct, &ek, &ephemeral, &address),
        seal_key(&x, &k, &ct, &changed_ek, &ephemeral, &address),
        seal_key(&x, &k, &ct, &ek, &[0; 32], &address),
        seal_key(&x, &k, &ct, &ek, &ephemeral, &[0; 32]),
    ] {
        assert_ne!(*expected, *changed);
    }
}

#[test]
fn hybrid_roundtrip_and_tampering() {
    let identity = Identity::from_secret_bytes(&[1; 32]);
    let other = Identity::from_secret_bytes(&[2; 32]);
    let prekey = KemPreKey::derive(&identity, 4);
    let other_prekey = KemPreKey::derive(&identity, 5);
    assert_eq!(
        prekey.public_key(),
        KemPreKey::derive(&identity, 4).public_key()
    );
    let sealed = seal(&identity.address(), prekey.public_key(), b"hello").unwrap();
    assert_eq!(open(&identity, &prekey, &sealed).unwrap(), b"hello");
    assert!(open(&other, &prekey, &sealed).is_err());
    assert!(open(&identity, &other_prekey, &sealed).is_err());
    let mut changed = sealed.clone();
    changed.ciphertext[0] ^= 1;
    assert!(open(&identity, &prekey, &changed).is_err());
    let mut changed = sealed.clone();
    changed.ephemeral_pub[0] ^= 1;
    assert!(open(&identity, &prekey, &changed).is_err());
    let mut changed = sealed.clone();
    changed.ciphertext[CIPHERTEXT_SIZE] ^= 1;
    assert!(open(&identity, &prekey, &changed).is_err());
}
