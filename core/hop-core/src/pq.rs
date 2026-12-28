//! Hybrid X25519 and ML-KEM-1024 primitives. This module does not change the wire format.

use chacha20poly1305::{
    aead::{Aead, Payload as AeadPayload},
    ChaCha20Poly1305, Key, KeyInit, Nonce,
};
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

/// The private recognition token of a hybrid first contact: the classical prekey agreement mixed
/// with the seal's ML-KEM secret, so breaking X25519 alone does not name the recipient. It is what a
/// vaccine reveals, and it gives away neither input.
pub fn hybrid_recognition(classical: &[u8; 32], kem_secret: &[u8; 32]) -> [u8; 32] {
    derive("hop hybrid recognition v1", &[classical, kem_secret])
}

/// Seal to an address and its authenticated ML-KEM public key.
pub fn seal(address: &[u8; 32], ek: &[u8; PUBLIC_KEY_SIZE], plaintext: &[u8]) -> Result<Sealed> {
    Ok(seal_with_secret(address, ek, plaintext)?.0)
}

/// [`seal`], also returning the ML-KEM secret for [`hybrid_recognition`].
pub(crate) fn seal_with_secret(
    address: &[u8; 32],
    ek: &[u8; PUBLIC_KEY_SIZE],
    plaintext: &[u8],
) -> Result<(Sealed, Zeroizing<[u8; 32]>)> {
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
    let sealed = Sealed {
        ephemeral_pub,
        nonce,
        ciphertext,
    };
    Ok((sealed, secret))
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

/// The key both ends of a hybrid session share for the private envelope (DESIGN.md §39).
///
/// It mixes the X25519 agreement of the two address keys with the handshake's ML-KEM secret, so it
/// stays secret while either holds. It deliberately does not come from the X3DH root: a first contact
/// travels in two forms with two roots, and this is the same for both.
pub fn envelope_key(
    static_shared: &[u8; 32],
    kem_secret: &[u8; 32],
    ct: &[u8; CIPHERTEXT_SIZE],
    initiator: &[u8; 32],
    responder: &[u8; 32],
) -> [u8; 32] {
    derive(
        "hop session envelope v1",
        &[
            static_shared,
            kem_secret,
            blake3::hash(ct).as_bytes(),
            initiator,
            responder,
        ],
    )
}

/// The per-bundle token a relay may learn (it is what a vaccine or an ACK proof reveals). The sender
/// address gives it a direction. It never opens the envelope: see [`envelope_cipher`].
pub fn envelope_shared(key: &[u8; 32], sender: &[u8; 32], ephemeral: &[u8; 32]) -> [u8; 32] {
    let mut input = [0; 64];
    input[..32].copy_from_slice(sender);
    input[32..].copy_from_slice(ephemeral);
    *blake3::keyed_hash(key, &input).as_bytes()
}

/// The AEAD for one envelope, keyed apart from [`envelope_shared`] so a revealed token opens nothing.
fn envelope_cipher(key: &[u8; 32], sender: &[u8; 32], ephemeral: &[u8; 32]) -> ChaCha20Poly1305 {
    let seal_root = Zeroizing::new(blake3::derive_key("hop session envelope seal v1", key));
    let key = Zeroizing::new(envelope_shared(&seal_root, sender, ephemeral));
    ChaCha20Poly1305::new(&Key::from(*key))
}

/// A fresh real X25519 public key with no private half kept, for a header slot that must look like one.
pub fn random_x25519_public() -> [u8; 32] {
    let mut bytes = Zeroizing::new([0u8; 32]);
    OsRng.fill_bytes(bytes.as_mut());
    PublicKey::from(&StaticSecret::from(*bytes)).to_bytes()
}

/// Seal under a session's envelope key. The ephemeral is a real X25519 public key, so the result has
/// the same shape and size as a classical private seal.
pub fn seal_envelope(key: &[u8; 32], sender: &[u8; 32], plaintext: &[u8]) -> Result<Sealed> {
    let ephemeral_pub = random_x25519_public();
    let mut nonce = [0u8; 12];
    OsRng.fill_bytes(&mut nonce);
    let ciphertext = envelope_cipher(key, sender, &ephemeral_pub)
        .encrypt(&Nonce::from(nonce), plaintext)
        .map_err(|_| Error::Crypto("encrypt failed"))?;
    Ok(Sealed {
        ephemeral_pub,
        nonce,
        ciphertext,
    })
}

/// Seal an addressed payload under the session key and bind its immutable header.
pub fn seal_addressed(
    key: &[u8; 32],
    sender: &[u8; 32],
    aad: &[u8],
    plaintext: &[u8],
) -> Result<Sealed> {
    let ephemeral_pub = random_x25519_public();
    let mut nonce = [0u8; 12];
    OsRng.fill_bytes(&mut nonce);
    let ciphertext = envelope_cipher(key, sender, &ephemeral_pub)
        .encrypt(
            &Nonce::from(nonce),
            AeadPayload {
                msg: plaintext,
                aad,
            },
        )
        .map_err(|_| Error::Crypto("encrypt failed"))?;
    Ok(Sealed {
        ephemeral_pub,
        nonce,
        ciphertext,
    })
}

/// Open an addressed payload only under the same immutable header.
pub fn open_addressed(
    key: &[u8; 32],
    sender: &[u8; 32],
    aad: &[u8],
    sealed: &Sealed,
) -> Result<Vec<u8>> {
    envelope_cipher(key, sender, &sealed.ephemeral_pub)
        .decrypt(
            &Nonce::from(sealed.nonce),
            AeadPayload {
                msg: sealed.ciphertext.as_slice(),
                aad,
            },
        )
        .map_err(|_| Error::Crypto("decrypt failed"))
}

/// Open an envelope sent by `sender` under `key`.
pub fn open_envelope(key: &[u8; 32], sender: &[u8; 32], sealed: &Sealed) -> Result<Vec<u8>> {
    envelope_cipher(key, sender, &sealed.ephemeral_pub)
        .decrypt(&Nonce::from(sealed.nonce), sealed.ciphertext.as_slice())
        .map_err(|_| Error::Crypto("decrypt failed"))
}

#[cfg(test)]
#[path = "pq_tests.rs"]
mod tests;
