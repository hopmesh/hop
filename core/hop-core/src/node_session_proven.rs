use super::*;
use crate::pq_identity::{self, MldsaPublicKey};
use crate::wire_pq::HybridSignature;

const PROVEN_DOMAIN: &[u8] = b"hop proven v1";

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
        let inner = postcard::to_allocvec(&payload)?;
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
    ) -> Result<Payload> {
        let pin = self
            .identity_pin(sender)?
            .ok_or(Error::Crypto("peer identity card unavailable"))?;
        let key: MldsaPublicKey = pin
            .mldsa_pk
            .as_deref()
            .ok_or(Error::InvalidKey)?
            .try_into()
            .map_err(|_| Error::InvalidKey)?;
        if pq_identity::address(sender, &pin.commit)? != signer {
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
        if !remainder.is_empty()
            || matches!(payload, Payload::Proven { .. } | Payload::Private { .. })
        {
            return Err(Error::Crypto("invalid proven payload"));
        }
        Ok(payload)
    }
}
