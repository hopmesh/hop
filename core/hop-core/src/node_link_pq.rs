//! Post-handshake hybrid link key exchange.

use super::*;
use crate::pq::{self, CIPHERTEXT_SIZE, PUBLIC_KEY_SIZE};
use crate::wire_pq::LinkPq;
use libcrux_ml_kem::mlkem1024::{portable, MlKem1024Ciphertext, MlKem1024KeyPair};
use rand_core::{OsRng, RngCore};
use zeroize::Zeroizing;

const UPGRADE_TIMEOUT_MS: u64 = 120_000;
const MAX_PENDING_BYTES: usize = 16 * 1024 * 1024;

#[cfg(test)]
#[path = "node_link_pq_tests.rs"]
mod tests;

enum Phase {
    InitiatorStart,
    AwaitOffer,
    AwaitAccept {
        keypair: Box<MlKem1024KeyPair>,
        salt: [u8; 32],
    },
    AwaitInitiatorDone {
        initiator: Zeroizing<[u8; 32]>,
        responder: Zeroizing<[u8; 32]>,
    },
    AwaitResponderDone {
        responder: Zeroizing<[u8; 32]>,
    },
}

pub(super) struct Upgrade {
    phase: Phase,
    hash: [u8; 32],
    started_ms: Option<u64>,
    pending: Vec<Vec<u8>>,
    pending_bytes: usize,
}

impl Upgrade {
    pub(super) fn new(role: Role, hash: [u8; 32], started_ms: u64) -> Self {
        Self {
            phase: match role {
                Role::Initiator => Phase::InitiatorStart,
                Role::Responder => Phase::AwaitOffer,
            },
            hash,
            started_ms: (started_ms != 0).then_some(started_ms),
            pending: Vec::new(),
            pending_bytes: 0,
        }
    }

    pub(super) fn queue(&mut self, bytes: Vec<u8>) -> bool {
        if bytes.len() > MAX_PENDING_BYTES.saturating_sub(self.pending_bytes) {
            return false;
        }
        self.pending_bytes += bytes.len();
        self.pending.push(bytes);
        true
    }
}

fn keys(
    hash: &[u8; 32],
    secret: &[u8; 32],
    offer: &[u8; 32],
    accept: &[u8; 32],
) -> (Zeroizing<[u8; 32]>, Zeroizing<[u8; 32]>) {
    let mut material = Zeroizing::new([0u8; 128]);
    material[..32].copy_from_slice(hash);
    material[32..64].copy_from_slice(secret);
    material[64..96].copy_from_slice(offer);
    material[96..].copy_from_slice(accept);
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

impl<S: Store> Node<S> {
    pub(super) fn start_pq_link(&mut self, link: LinkId) {
        let Some(LinkState::Up(est)) = self.links.get_mut(&link) else {
            return;
        };
        let Some(upgrade) = est.pq.as_mut() else {
            return;
        };
        if !matches!(upgrade.phase, Phase::InitiatorStart) {
            return;
        }
        let mut random = Zeroizing::new([0u8; 64]);
        OsRng.fill_bytes(random.as_mut());
        let keypair = Box::new(portable::generate_key_pair(*random));
        let mut salt = [0u8; 32];
        OsRng.fill_bytes(&mut salt);
        let ek = keypair.pk().to_vec();
        upgrade.phase = Phase::AwaitAccept { keypair, salt };
        self.send_record(link, &Wire::LinkPq(LinkPq::Offer { ek, salt }));
    }

    pub(super) fn expire_pq_links(&mut self) {
        let expired: Vec<_> = self
            .links
            .iter_mut()
            .filter_map(|(&id, state)| match state {
                LinkState::Up(est) => {
                    let pq = est.pq.as_mut()?;
                    let start = *pq.started_ms.get_or_insert(self.now_ms);
                    (self.now_ms.saturating_sub(start) >= UPGRADE_TIMEOUT_MS).then_some(id)
                }
                _ => None,
            })
            .collect();
        for id in expired {
            self.teardown_link(id);
        }
    }

    /// Returns true when the record was consumed or the link was closed. Only a link that is still
    /// upgrading is inspected, so an established link never decodes a record twice.
    pub(super) fn handle_pq_plaintext(&mut self, link: LinkId, plaintext: &[u8]) -> bool {
        if !matches!(self.links.get(&link), Some(LinkState::Up(est)) if est.pq.is_some()) {
            return false;
        }
        let closed = match postcard::from_bytes::<Wire>(plaintext) {
            Ok(Wire::LinkPq(message)) => !self.process_pq_message(link, message),
            _ => true,
        };
        if closed {
            self.teardown_link(link);
        }
        true
    }

    fn process_pq_message(&mut self, link: LinkId, message: LinkPq) -> bool {
        let Some(LinkState::Up(est)) = self.links.get_mut(&link) else {
            return false;
        };
        let Some(mut upgrade) = est.pq.take() else {
            return false;
        };
        let phase = std::mem::replace(&mut upgrade.phase, Phase::InitiatorStart);
        match (phase, message) {
            (Phase::AwaitOffer, LinkPq::Offer { ek, salt }) => {
                let Ok(ek): std::result::Result<[u8; PUBLIC_KEY_SIZE], _> = ek.try_into() else {
                    return false;
                };
                let Ok((ct, secret)) = pq::encapsulate(&ek) else {
                    return false;
                };
                let mut response_salt = [0u8; 32];
                OsRng.fill_bytes(&mut response_salt);
                let (initiator, responder) = keys(&upgrade.hash, &secret, &salt, &response_salt);
                upgrade.phase = Phase::AwaitInitiatorDone {
                    initiator,
                    responder,
                };
                est.pq = Some(upgrade);
                self.send_record(
                    link,
                    &Wire::LinkPq(LinkPq::Accept {
                        ct: ct.to_vec(),
                        salt: response_salt,
                    }),
                );
            }
            (
                Phase::AwaitAccept { keypair, salt },
                LinkPq::Accept {
                    ct,
                    salt: response_salt,
                },
            ) => {
                let Ok(ct): std::result::Result<[u8; CIPHERTEXT_SIZE], _> = ct.try_into() else {
                    return false;
                };
                let secret = Zeroizing::new(portable::decapsulate(
                    keypair.private_key(),
                    &MlKem1024Ciphertext::from(ct),
                ));
                let (initiator, responder) = keys(&upgrade.hash, &secret, &salt, &response_salt);
                upgrade.phase = Phase::AwaitResponderDone { responder };
                est.pq = Some(upgrade);
                self.send_record(link, &Wire::LinkPq(LinkPq::Done));
                if let Some(LinkState::Up(est)) = self.links.get_mut(&link) {
                    est.session.set_directional_keys(Some(&initiator), None);
                }
            }
            (
                Phase::AwaitInitiatorDone {
                    initiator,
                    responder,
                },
                LinkPq::Done,
            ) => {
                est.session.set_directional_keys(Some(&initiator), None);
                est.pq = Some(upgrade);
                self.send_record(link, &Wire::LinkPq(LinkPq::Done));
                if let Some(LinkState::Up(est)) = self.links.get_mut(&link) {
                    est.session.set_directional_keys(None, Some(&responder));
                }
                self.finish_pq_link(link);
            }
            (Phase::AwaitResponderDone { responder }, LinkPq::Done) => {
                est.session.set_directional_keys(None, Some(&responder));
                est.pq = Some(upgrade);
                self.finish_pq_link(link);
            }
            _ => return false,
        }
        true
    }

    fn finish_pq_link(&mut self, link: LinkId) {
        let Some(LinkState::Up(est)) = self.links.get_mut(&link) else {
            return;
        };
        let Some(upgrade) = est.pq.take() else { return };
        for bytes in upgrade.pending {
            if let Ok(record) = postcard::from_bytes::<Wire>(&bytes) {
                self.send_record(link, &record);
            }
        }
    }
}
