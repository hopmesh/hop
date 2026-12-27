//! The private envelope for an established hybrid session (DESIGN.md §39).
//!
//! A classical private bundle is sealed to the recipient's address key, so breaking X25519 later
//! names both ends of every message recorded today. Once both ends of a hybrid session hold its
//! envelope key, the bundle is recognized and sealed under that key instead. It keeps the same
//! shape and size on the wire, and relays treat it the same way.

use super::*;
use crate::pq;

/// A private bundle matched to the session that sent it.
pub(super) struct EnvelopeMatch {
    peer: PubKeyBytes,
    key: [u8; 32],
    /// The revealable token: what a delivery vaccine or ACK proof carries.
    pub(super) shared: [u8; 32],
}

impl<S: Store> Node<S> {
    /// Seal a private payload to `to`, under the session's envelope key when both ends hold it.
    pub(super) fn seal_private(
        &self,
        to: &PubKeyBytes,
        spk_pub: &XPubKeyBytes,
        payload: &Payload,
        mailbox: Option<crate::crypto::MailboxRoute>,
        opts: BundleOpts,
    ) -> Result<Bundle> {
        match self.envelope_send_key(to) {
            Some(key) => {
                Bundle::create_private_enveloped(&key, &self.address(), payload, mailbox, opts)
            }
            None => Bundle::create_private(to, spk_pub, payload, mailbox, opts),
        }
    }

    /// Which hybrid session, if any, this private bundle is recognized by. Two hashes per held key.
    pub(super) fn envelope_match(&self, bundle: &Bundle) -> Option<EnvelopeMatch> {
        if self.envelope_keys.is_empty() {
            return None;
        }
        let header = bundle.inner.private.as_ref()?;
        let content_id = bundle.private_content_id()?;
        self.envelope_keys.iter().find_map(|(peer, keys)| {
            keys.iter().find_map(|key| {
                let shared = pq::envelope_shared(key, peer, &header.ephemeral);
                (crypto::recognition_tag_from_shared(&shared, &content_id) == header.tag).then_some(
                    EnvelopeMatch {
                        peer: *peer,
                        key: *key,
                        shared,
                    },
                )
            })
        })
    }

    /// Open a matched envelope. The inner sender must be the peer whose key opened it.
    pub(super) fn open_enveloped(bundle: &Bundle, found: &EnvelopeMatch) -> Result<Payload> {
        let plaintext = pq::open_envelope(&found.key, &found.peer, &bundle.inner.payload)?;
        match postcard::from_bytes(&plaintext)? {
            payload @ Payload::Private { sender, .. } if sender == found.peer => Ok(payload),
            _ => Err(Error::Crypto("envelope sender mismatch")),
        }
    }
}
