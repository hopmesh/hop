//! Hybrid X25519 and ML-KEM-1024 primitives. This module does not change the wire format.

use chacha20poly1305::{aead::Aead, ChaCha20Poly1305, Key, KeyInit, Nonce};
use libcrux_ml_kem::mlkem1024::{
    portable, MlKem1024Ciphertext, MlKem1024KeyPair, MlKem1024PublicKey,
};
use rand_core::{OsRng, RngCore};
use x25519_dalek::{PublicKey, StaticSecret};
use zeroize::Zeroizing;

use crate::crypto::{address_to_x, Identity, Sealed};
use crate::error::{Error, Result};

/// ML-KEM-1024 public key length.
pub const PUBLIC_KEY_SIZE: usize = 1568;
/// ML-KEM-1024 ciphertext length.
pub const CIPHERTEXT_SIZE: usize = 1568;

/// A deterministic, rotating KEM prekey. The library erases its private key on drop.
pub struct KemPreKey(MlKem1024KeyPair);

impl KemPreKey {
    /// Reconstruct a prekey for an identity and epoch.
    pub fn derive(identity: &Identity, epoch: u64) -> Self {
        let mut input = Zeroizing::new([0u8; 40]);
        let identity_seed = Zeroizing::new(identity.to_secret_bytes());
        input[..32].copy_from_slice(identity_seed.as_ref());
        input[32..].copy_from_slice(&epoch.to_le_bytes());
        let mut seed = Zeroizing::new([0u8; 64]);
        let mut hasher = blake3::Hasher::new_derive_key("hop kem prekey v1");
        hasher.update(input.as_ref());
        hasher.finalize_xof().fill(seed.as_mut());
        Self(portable::generate_key_pair(*seed))
    }

    /// The public encapsulation key.
    pub fn public_key(&self) -> &[u8; PUBLIC_KEY_SIZE] {
        self.0.pk()
    }

    /// The first eight bytes of the public key's BLAKE3 hash.
    pub fn id(&self) -> [u8; 8] {
        kem_id(self.public_key())
    }

    /// Decapsulate with this prekey. Invalid ciphertexts produce implicit rejection secrets.
    pub fn decapsulate(&self, ciphertext: &[u8; CIPHERTEXT_SIZE]) -> Zeroizing<[u8; 32]> {
        let ciphertext = MlKem1024Ciphertext::from(*ciphertext);
        Zeroizing::new(portable::decapsulate(self.0.private_key(), &ciphertext))
    }
}

/// Compute a prekey identifier from its public key.
pub fn kem_id(ek: &[u8; PUBLIC_KEY_SIZE]) -> [u8; 8] {
    let mut id = [0; 8];
    id.copy_from_slice(&blake3::hash(ek).as_bytes()[..8]);
    id
}

/// Encapsulate to a validated public prekey using fresh operating system randomness.
pub fn encapsulate(
    ek: &[u8; PUBLIC_KEY_SIZE],
) -> Result<([u8; CIPHERTEXT_SIZE], Zeroizing<[u8; 32]>)> {
    let public = MlKem1024PublicKey::from(*ek);
    if !portable::validate_public_key(&public) {
        return Err(Error::InvalidKey);
    }
    let mut randomness = Zeroizing::new([0u8; 32]);
    OsRng.fill_bytes(randomness.as_mut());
    let (ciphertext, secret) = portable::encapsulate(&public, *randomness);
    Ok((*ciphertext.as_slice(), Zeroizing::new(secret)))
}

/// Mix the X3DH root and KEM secret with the transcript and ordered peer addresses.
pub fn session_root(
    x3dh_root: &[u8; 32],
    kem_secret: &[u8; 32],
    ct: &[u8; CIPHERTEXT_SIZE],
    ek: &[u8; PUBLIC_KEY_SIZE],
    initiator: &[u8; 32],
    responder: &[u8; 32],
) -> [u8; 32] {
    derive(
        "hop session pqxdh v1",
        &[
            x3dh_root,
            kem_secret,
            blake3::hash(ct).as_bytes(),
            blake3::hash(ek).as_bytes(),
            initiator,
            responder,
        ],
    )
}

/// Derive the outer-envelope key from a hybrid session root.
pub fn outer_key(root: &[u8; 32]) -> [u8; 32] {
    blake3::derive_key("hop session outer v1", root)
}

fn derive(label: &'static str, inputs: &[&[u8]]) -> [u8; 32] {
    let mut hasher = blake3::Hasher::new_derive_key(label);
    for input in inputs {
        hasher.update(input);
    }
    *hasher.finalize().as_bytes()
}

fn seal_key(
    x_secret: &[u8; 32],
    kem_secret: &[u8; 32],
    ct: &[u8; CIPHERTEXT_SIZE],
    ek: &[u8; PUBLIC_KEY_SIZE],
    ephemeral: &[u8; 32],
    address: &[u8; 32],
) -> Zeroizing<[u8; 32]> {
    Zeroizing::new(derive(
        "hop hybrid seal v1",
        &[
            x_secret,
            kem_secret,
            blake3::hash(ct).as_bytes(),
            blake3::hash(ek).as_bytes(),
            ephemeral,
            address,
        ],
    ))
}

/// Seal to an address and its authenticated ML-KEM public key.
pub fn seal(address: &[u8; 32], ek: &[u8; PUBLIC_KEY_SIZE], plaintext: &[u8]) -> Result<Sealed> {
    let recipient = address_to_x(address).ok_or(Error::InvalidKey)?;
    let mut x_bytes = Zeroizing::new([0u8; 32]);
    OsRng.fill_bytes(x_bytes.as_mut());
    let ephemeral = StaticSecret::from(*x_bytes);
    let ephemeral_pub = PublicKey::from(&ephemeral).to_bytes();
    let shared = ephemeral.diffie_hellman(&PublicKey::from(recipient));
    if !shared.was_contributory() {
        return Err(Error::InvalidKey);
    }
    let (ct, secret) = encapsulate(ek)?;
    let key = seal_key(shared.as_bytes(), &secret, &ct, ek, &ephemeral_pub, address);
    let cipher = ChaCha20Poly1305::new(&Key::from(*key));
    let mut nonce = [0u8; 12];
    OsRng.fill_bytes(&mut nonce);
    let encrypted = cipher
        .encrypt(&Nonce::from(nonce), plaintext)
        .map_err(|_| Error::Crypto("encrypt failed"))?;
    let mut ciphertext = Vec::with_capacity(CIPHERTEXT_SIZE + encrypted.len());
    ciphertext.extend_from_slice(&ct);
    ciphertext.extend_from_slice(&encrypted);
    Ok(Sealed {
        ephemeral_pub,
        nonce,
        ciphertext,
    })
}

/// Open a hybrid seal with the matching identity and KEM prekey.
pub fn open(identity: &Identity, prekey: &KemPreKey, sealed: &Sealed) -> Result<Vec<u8>> {
    if sealed.ciphertext.len() < CIPHERTEXT_SIZE + 16 {
        return Err(Error::Crypto("decrypt failed"));
    }
    let (ct, encrypted) = sealed.ciphertext.split_at(CIPHERTEXT_SIZE);
    let ct_bytes: [u8; CIPHERTEXT_SIZE] =
        ct.try_into().map_err(|_| Error::Crypto("decrypt failed"))?;
    let secret = prekey.decapsulate(&ct_bytes);
    let x_bytes = Zeroizing::new(identity.link_secret());
    let x_secret = StaticSecret::from(*x_bytes);
    let shared = x_secret.diffie_hellman(&PublicKey::from(sealed.ephemeral_pub));
    if !shared.was_contributory() {
        return Err(Error::Crypto("decrypt failed"));
    }
    let key = seal_key(
        shared.as_bytes(),
        &secret,
        &ct_bytes,
        prekey.public_key(),
        &sealed.ephemeral_pub,
        &identity.address(),
    );
    ChaCha20Poly1305::new(&Key::from(*key))
        .decrypt(&Nonce::from(sealed.nonce), encrypted)
        .map_err(|_| Error::Crypto("decrypt failed"))
}

#[cfg(test)]
#[path = "pq_tests.rs"]
mod tests;
