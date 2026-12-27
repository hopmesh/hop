//! Hybrid key exchange inside the link handshake.
//!
//! Noise XX gives each link X25519 keys. Peers that both support it also run ML-KEM-1024 over the
//! same three messages and replace the transport keys before the first record:
//!
//! 1. initiator to responder: [`OFFER`] alone. Released peers ignore this payload.
//! 2. responder to initiator: identity, [`OFFER`], encapsulation key, salt.
//! 3. initiator to responder: identity, [`OFFER`], ciphertext, salt.
//!
//! Only a peer that asked is sent the large messages, so released peers, which reject handshake
//! messages over 1024 bytes, never see one. The new keys bind the handshake hash, the KEM secret
//! and both salts. The salts travel encrypted under the X25519 handshake keys, so reading the
//! traffic takes breaking both. Removing the offer changes the handshake hash and fails the
//! handshake.

use super::*;
use crate::pq::{self, CIPHERTEXT_SIZE, PUBLIC_KEY_SIZE};
use libcrux_ml_kem::mlkem1024::{portable, MlKem1024Ciphertext, MlKem1024KeyPair};
use rand_core::{OsRng, RngCore};
use zeroize::Zeroizing;

/// The capability byte: alone in the first message, after the identity in the other two.
pub(super) const OFFER: u8 = 1;
/// Where key material starts in messages two and three: after the identity and the byte.
const MATERIAL_AT: usize = 33;
const SALT_SIZE: usize = 32;

#[cfg(test)]
#[path = "node_link_pq_tests.rs"]
mod tests;

pub(super) struct Agreed {
    secret: Zeroizing<[u8; 32]>,
    responder_salt: [u8; SALT_SIZE],
    initiator_salt: [u8; SALT_SIZE],
}

/// One side's progress through the exchange.
#[derive(Default)]
pub(super) enum Exchange {
    /// X25519 only: the peer did not ask, or cannot.
    #[default]
    Off,
    /// Responder: the initiator asked.
    Asked,
    /// Responder: our key is sent and the ciphertext is due.
    Waiting {
        keypair: Box<MlKem1024KeyPair>,
        salt: [u8; SALT_SIZE],
    },
    /// Initiator: the ciphertext still has to be sent.
    Answer {
        ct: Box<[u8; CIPHERTEXT_SIZE]>,
        agreed: Agreed,
    },
    Agreed(Agreed),
}

fn salt() -> [u8; SALT_SIZE] {
    let mut salt = [0u8; SALT_SIZE];
    OsRng.fill_bytes(&mut salt);
    salt
}

/// A fixed-size value and the salt behind it, starting at [`MATERIAL_AT`].
fn material<const N: usize>(payload: &[u8]) -> Option<([u8; N], [u8; SALT_SIZE])> {
    let value = payload.get(MATERIAL_AT..MATERIAL_AT + N)?.try_into().ok()?;
    let salt = payload
        .get(MATERIAL_AT + N..MATERIAL_AT + N + SALT_SIZE)?
        .try_into()
        .ok()?;
    Some((value, salt))
}

impl Exchange {
    /// Take in the peer's handshake payload. `None` means a peer that agreed to the exchange
    /// sent it wrong, and the link must not come up.
    pub(super) fn read(self, role: Role, payload: &[u8]) -> Option<Self> {
        match (self, role) {
            // Message one is shorter than any identity, so it cannot be mistaken for three.
            (Exchange::Off, Role::Responder) if payload == [OFFER] => Some(Exchange::Asked),
            // An identity with no key behind it is a peer that chose not to.
            (Exchange::Off, Role::Initiator)
                if payload.len() > MATERIAL_AT && payload.get(MATERIAL_AT - 1) == Some(&OFFER) =>
            {
                let (ek, responder_salt) = material::<PUBLIC_KEY_SIZE>(payload)?;
                let (ct, secret) = pq::encapsulate(&ek).ok()?;
                Some(Exchange::Answer {
                    ct: Box::new(ct),
                    agreed: Agreed {
                        secret,
                        responder_salt,
                        initiator_salt: salt(),
                    },
                })
            }
            (
                Exchange::Waiting {
                    keypair,
                    salt: responder_salt,
                },
                _,
            ) => {
                if payload.get(MATERIAL_AT - 1) != Some(&OFFER) {
                    return None;
                }
                let (ct, initiator_salt) = material::<CIPHERTEXT_SIZE>(payload)?;
                let secret = Zeroizing::new(portable::decapsulate(
                    keypair.private_key(),
                    &MlKem1024Ciphertext::from(ct),
                ));
                Some(Exchange::Agreed(Agreed {
                    secret,
                    responder_salt,
                    initiator_salt,
                }))
            }
            (unchanged, _) => Some(unchanged),
        }
    }

    /// Append what we owe to the identity in the handshake message about to be written.
    pub(super) fn write(&mut self, payload: &mut Vec<u8>) {
        *self = match std::mem::take(self) {
            Exchange::Asked => {
                let mut random = Zeroizing::new([0u8; 64]);
                OsRng.fill_bytes(random.as_mut());
                let keypair = Box::new(portable::generate_key_pair(*random));
                let salt = salt();
                payload.extend_from_slice(keypair.pk());
                payload.extend_from_slice(&salt);
                Exchange::Waiting { keypair, salt }
            }
            Exchange::Answer { ct, agreed } => {
                payload.extend_from_slice(ct.as_ref());
                payload.extend_from_slice(&agreed.initiator_salt);
                Exchange::Agreed(agreed)
            }
            unchanged => unchanged,
        };
    }

    /// Move a finished session onto the hybrid keys, if the exchange completed.
    pub(super) fn apply(self, session: &mut LinkSession, handshake_hash: &[u8; 32]) {
        if let Exchange::Agreed(agreed) = self {
            let (initiator, responder) = keys(
                handshake_hash,
                &agreed.secret,
                &agreed.responder_salt,
                &agreed.initiator_salt,
            );
            session.set_directional_keys(Some(&initiator), Some(&responder));
        }
    }
}

fn keys(
    hash: &[u8; 32],
    secret: &[u8; 32],
    responder_salt: &[u8; SALT_SIZE],
    initiator_salt: &[u8; SALT_SIZE],
) -> (Zeroizing<[u8; 32]>, Zeroizing<[u8; 32]>) {
    let mut material = Zeroizing::new([0u8; 128]);
    material[..32].copy_from_slice(hash);
    material[32..64].copy_from_slice(secret);
    material[64..96].copy_from_slice(responder_salt);
    material[96..].copy_from_slice(initiator_salt);
    (
        Zeroizing::new(blake3::derive_key(
            "hop link pq initiator v1",
            material.as_ref(),
        )),
        Zeroizing::new(blake3::derive_key(
            "hop link pq responder v1",
            material.as_ref(),
        )),
    )
}
