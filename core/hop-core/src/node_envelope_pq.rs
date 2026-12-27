//! The hybrid private envelope (DESIGN.md §39).
//!
//! A classical private bundle is sealed to the recipient's address key, so breaking X25519 later
//! names both ends of every message recorded today. Before the peer answers, a private bundle is
//! sealed with the hybrid construction and recognized by a token that mixes in its ML-KEM secret.
//! Once both ends of a hybrid session hold the envelope key, the bundle is recognized and sealed
//! under that key instead, at the classical size. Relays treat all three the same way.

use super::*;
use crate::pq;

/// A private bundle recognized by a hybrid form of the envelope.
#[derive(Clone)]
pub(super) struct EnvelopeMatch {
    /// The session's peer and envelope key; `None` for a hybrid first contact.
    pub(super) session: Option<(PubKeyBytes, [u8; 32])>,
    /// The revealable token: what a delivery vaccine or ACK proof carries.
    pub(super) shared: [u8; 32],
}

impl<S: Store> Node<S> {
    /// Seal a private payload to `to`: under the session's envelope key when both ends hold it,
    /// otherwise hybrid to their ML-KEM prekey. A peer known to support that is never sent a
    /// classical envelope.
    pub(super) fn seal_private(
        &mut self,
        to: &PubKeyBytes,
        spk_pub: &XPubKeyBytes,
        payload: &Payload,
        mailbox: Option<crate::crypto::MailboxRoute>,
        opts: BundleOpts,
    ) -> Result<Bundle> {
        if let Some(key) = self.envelope_send_key(to) {
            return Bundle::create_private_enveloped(&key, &self.address(), payload, mailbox, opts);
        }
        if self.pq_sessions_enabled {
            if let Some(ek) = self.kem_key_for(to)? {
                return Bundle::create_private_hybrid(to, spk_pub, &ek, payload, mailbox, opts);
            }
            if self.peer_supports_pq(to) {
                return Err(Error::Other("hybrid peer key unavailable".into()));
            }
        }
        Bundle::create_private(to, spk_pub, payload, mailbox, opts)
    }

    /// Whether a session or a KEM prekey of ours recognizes this private bundle.
    pub(super) fn envelope_match(&self, bundle: &Bundle) -> Option<EnvelopeMatch> {
        if let Some((id, cached)) = self.pq_recognition.borrow().as_ref() {
            if *id == bundle.id() {
                return cached.clone();
            }
        }
        let found = self.find_envelope_match(bundle);
        if self.pq_receive_link.get().is_some() {
            *self.pq_recognition.borrow_mut() = Some((bundle.id(), found.clone()));
        }
        found
    }

    fn find_envelope_match(&self, bundle: &Bundle) -> Option<EnvelopeMatch> {
        let header = bundle.inner.private.as_ref()?;
        let content_id = bundle.private_content_id()?;
        let matches = |shared: &[u8; 32]| {
            crypto::recognition_tag_from_shared(shared, &content_id) == header.tag
        };
        // Established sessions first: two hashes per held key.
        for (peer, keys) in &self.envelope_keys {
            for key in keys {
                let shared = pq::envelope_shared(key, peer, &header.ephemeral);
                if matches(&shared) {
                    return Some(EnvelopeMatch {
                        session: Some((*peer, *key)),
                        shared,
                    });
                }
            }
        }
        // A hybrid first contact is longer than its ML-KEM ciphertext: one decapsulation per
        // retained prekey, then one hash per signed prekey.
        let ct: &[u8; pq::CIPHERTEXT_SIZE] = bundle
            .inner
            .payload
            .ciphertext
            .get(..pq::CIPHERTEXT_SIZE)?
            .try_into()
            .ok()?;
        let classical: Vec<[u8; 32]> = std::iter::once(crypto::recognition_shared(
            &self.identity.link_secret(),
            &header.ephemeral,
        ))
        .chain(
            self.spk_secrets
                .values()
                .map(|secret| crypto::recognition_shared(secret, &header.ephemeral)),
        )
        .collect();
        self.find_kem_prekey(|key| {
            let secret = key.decapsulate(ct);
            classical.iter().find_map(|classical| {
                let shared = pq::hybrid_recognition(classical, &secret);
                matches(&shared).then_some(EnvelopeMatch {
                    session: None,
                    shared,
                })
            })
        })
    }

    /// Open a recognized envelope. Under a session key the inner sender must be that peer.
    pub(super) fn open_enveloped(&self, bundle: &Bundle, found: &EnvelopeMatch) -> Result<Payload> {
        let Some((peer, key)) = found.session else {
            let plaintext = self
                .find_kem_prekey(|prekey| {
                    pq::open(&self.identity, prekey, &bundle.inner.payload).ok()
                })
                .ok_or(Error::Crypto("decrypt failed"))?;
            return Ok(postcard::from_bytes(&plaintext)?);
        };
        let plaintext = pq::open_envelope(&key, &peer, &bundle.inner.payload)?;
        match postcard::from_bytes(&plaintext)? {
            payload @ Payload::Private { sender, .. } if sender == peer => Ok(payload),
            _ => Err(Error::Crypto("envelope sender mismatch")),
        }
    }
}
