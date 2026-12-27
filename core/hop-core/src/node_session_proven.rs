use super::*;
use crate::pq_identity::{self, MldsaPublicKey};
use crate::wire_pq::HybridSignature;

const PROVEN_DOMAIN: &[u8] = b"hop proven v1";

pub(super) fn is_service_grant(payload: &Payload) -> bool {
    matches!(
        payload,
        Payload::HpsKeys {
            service_pubkey: Some(_),
            ..
        } | Payload::HpsRekey {
            service_pubkey: Some(_),
            ..
        }
    )
}

pub(super) fn provenance_exempt(payload: &Payload) -> bool {
    matches!(payload, Payload::Ack { .. } | Payload::SessionReset)
        || matches!(payload, Payload::ServiceRequest { service, .. } if service == crate::wire_emit::SERVICE_PREKEY)
}

impl<S: Store> Node<S> {
    /// Bootstrap must remain reachable before a scanned peer's KEM card is known.
    pub(super) fn wrap_identity_bootstrap(
        &self,
        peer: PubKeyBytes,
        inner: &Bundle,
    ) -> Result<Bundle> {
        let key = crypto::address_to_x(&peer).ok_or(Error::InvalidKey)?;
        let mut stream_id = [0u8; 16];
        stream_id.copy_from_slice(&inner.id()[..16]);
        let payload = Payload::Private {
            sender: self.address(),
            inner: Box::new(Payload::Carrier {
                stream_id,
                seq: 0,
                bytes: inner.to_bytes()?,
                fin: true,
            }),
        };
        Bundle::create_private(
            &peer,
            &key,
            &payload,
            Some(crypto::mailbox_route(&crypto::mailbox_tag(
                &peer,
                MAILBOX_EPOCH,
            ))),
            BundleOpts {
                created_at: inner.inner.created_at,
                lifetime_ms: inner.inner.lifetime_ms,
                hop_limit: inner.env.hop_limit,
                priority: inner.inner.priority,
                ..Default::default()
            },
        )
    }

    pub(crate) fn proven_bytes(
        signer: &PubKeyBytes,
        recipient: &PubKeyBytes,
        created_at: u64,
        lifetime_ms: u32,
        inner: &[u8],
    ) -> Vec<u8> {
        let mut bytes = Vec::with_capacity(PROVEN_DOMAIN.len() + 32 + 32 + 8 + 4 + 32);
        bytes.extend_from_slice(PROVEN_DOMAIN);
        bytes.extend_from_slice(signer);
        bytes.extend_from_slice(recipient);
        bytes.extend_from_slice(&created_at.to_le_bytes());
        bytes.extend_from_slice(&lifetime_ms.to_le_bytes());
        bytes.extend_from_slice(blake3::hash(inner).as_bytes());
        bytes
    }

    pub(super) fn own_v2_address(&self) -> Result<PubKeyBytes> {
        let public = pq_identity::public_key(&self.identity)?;
        pq_identity::address(&self.address(), &pq_identity::commitment(&public))
    }

    pub(super) fn wrap_proven(
        &self,
        peer: &PubKeyBytes,
        payload: Payload,
        created_at: u64,
        lifetime_ms: u32,
    ) -> Result<Payload> {
        if matches!(payload, Payload::Proven { .. } | Payload::Private { .. }) {
            return Err(Error::Crypto("nested proven payload"));
        }
        let pin = self.identity_pin(peer)?.ok_or(Error::InvalidKey)?;
        if pin.mldsa_pk.is_none() {
            return Err(Error::Crypto("peer identity card unavailable"));
        }
        let recipient = pq_identity::address(peer, &pin.commit)?;
        let signer = self.own_v2_address()?;
        let mut inner = postcard::to_allocvec(&payload)?;
        let service_key = match &payload {
            Payload::HpsKeys {
                service_pubkey: Some(key),
                ..
            }
            | Payload::HpsRekey {
                service_pubkey: Some(key),
                ..
            } => Some(key),
            _ => None,
        };
        if let Some(service_key) = service_key {
            if let Some(seed) = self
                .services
                .values()
                .find(|config| config.service_pubkey().as_ref() == Some(service_key))
                .and_then(|config| config.signing_seed)
            {
                let seed = zeroize::Zeroizing::new(seed);
                let service_seed = zeroize::Zeroizing::new(blake3::derive_key(
                    "hop service identity v1",
                    seed.as_ref(),
                ));
                let identity = Identity::from_secret_bytes(&service_seed);
                let public = pq_identity::public_key(&identity)?;
                inner.extend_from_slice(&postcard::to_allocvec(&Some(public.as_slice()))?);
            }
        }
        let bytes = Self::proven_bytes(&signer, &recipient, created_at, lifetime_ms, &inner);
        let sig = pq_identity::sign(&self.identity, &bytes)?;
        Ok(Payload::Proven {
            signer,
            sig: HybridSignature {
                ed25519: sig.ed25519.to_vec(),
                mldsa: sig.mldsa.to_vec(),
            },
            inner,
        })
    }

    pub(super) fn open_proven(
        &self,
        sender: &PubKeyBytes,
        bundle: &Bundle,
        signer: PubKeyBytes,
        sig: HybridSignature,
        inner: Vec<u8>,
    ) -> Result<(Payload, Option<Vec<u8>>, bool)> {
        // The pinned key, or for a peer not yet pinned the key in the card it sent us.
        let (key, commit) = match self.identity_pin(sender)? {
            Some(pin) => (pin.mldsa_pk, pin.commit),
            None => match self.pending_identity_card(sender) {
                Some(card) => {
                    let key: MldsaPublicKey = card
                        .mldsa_pk
                        .as_slice()
                        .try_into()
                        .map_err(|_| Error::InvalidKey)?;
                    (Some(card.mldsa_pk.clone()), pq_identity::commitment(&key))
                }
                None => {
                    // Nothing to check the signature against, and nothing is gained by refusing:
                    // an unpinned peer may send unsigned. Read it as unsigned.
                    let (payload, _) = postcard::take_from_bytes(&inner)?;
                    if matches!(payload, Payload::Proven { .. } | Payload::Private { .. }) {
                        return Err(Error::Crypto("invalid proven payload"));
                    }
                    return Ok((payload, None, false));
                }
            },
        };
        let key: MldsaPublicKey = key
            .as_deref()
            .ok_or(Error::InvalidKey)?
            .try_into()
            .map_err(|_| Error::InvalidKey)?;
        if pq_identity::address(sender, &commit)? != signer {
            return Err(Error::InvalidKey);
        }
        let signature = pq_identity::HybridSignature {
            ed25519: sig
                .ed25519
                .as_slice()
                .try_into()
                .map_err(|_| Error::InvalidKey)?,
            mldsa: sig
                .mldsa
                .as_slice()
                .try_into()
                .map_err(|_| Error::InvalidKey)?,
        };
        let bytes = Self::proven_bytes(
            &signer,
            &self.own_v2_address()?,
            bundle.inner.created_at,
            bundle.inner.lifetime_ms,
            &inner,
        );
        if !pq_identity::verify_hybrid(sender, &key, &bytes, &signature) {
            return Err(Error::BadSignature);
        }
        let (payload, remainder) = postcard::take_from_bytes(&inner)?;
        if matches!(payload, Payload::Proven { .. } | Payload::Private { .. }) {
            return Err(Error::Crypto("invalid proven payload"));
        }
        let service_key = if remainder.is_empty() {
            None
        } else if is_service_grant(&payload) {
            let (key, rest): (Option<Vec<u8>>, &[u8]) = postcard::take_from_bytes(remainder)?;
            if !rest.is_empty()
                || key
                    .as_ref()
                    .is_some_and(|key| key.len() != pq_identity::MLDSA_PUBLIC_KEY_SIZE)
            {
                return Err(Error::InvalidKey);
            }
            key
        } else {
            return Err(Error::Crypto("invalid proven payload extension"));
        };
        Ok((payload, service_key, true))
    }
}
