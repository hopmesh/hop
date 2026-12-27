use super::*;
use crate::pq::{self, KemPreKey};

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(super) struct PqInit {
    pub(super) ephemeral: XPubKeyBytes,
    pub(super) id: [u8; 8],
    pub(super) ciphertext: Vec<u8>,
}

#[derive(Clone, Serialize, Deserialize)]
pub(super) struct PqFallback {
    session: PeerSession,
    expires_at_ms: u64,
}

#[derive(Default, Serialize, Deserialize)]
struct PqPeerState {
    init: Option<PqInit>,
    active: bool,
    incoming: Option<PqInit>,
    fallback: Option<PqFallback>,
}

impl<S: Store> Node<S> {
    fn pq_state(&self, peer: &PubKeyBytes) -> PqPeerState {
        self.store
            .get_kv(&Self::pq_peer_key(peer))
            .and_then(|bytes| postcard::from_bytes(&bytes).ok())
            .unwrap_or_default()
    }

    pub(super) fn current_session_is_pq(&self, peer: &PubKeyBytes) -> bool {
        let Some(ephemeral) = self
            .sessions
            .get(peer)
            .and_then(|session| session.established_by)
        else {
            return false;
        };
        let state = self.pq_state(peer);
        state.active
            && (state
                .init
                .as_ref()
                .is_some_and(|init| init.ephemeral == ephemeral)
                || state
                    .incoming
                    .as_ref()
                    .is_some_and(|init| init.ephemeral == ephemeral))
    }

    pub(super) fn pq_fallback(&self, peer: &PubKeyBytes) -> Option<PqFallback> {
        self.pq_state(peer)
            .fallback
            .filter(|fallback| self.now_ms <= fallback.expires_at_ms)
    }

    pub(super) fn fallback_session(fallback: &PqFallback) -> &PeerSession {
        &fallback.session
    }

    pub(super) fn fallback_with_session(
        mut fallback: PqFallback,
        session: PeerSession,
    ) -> PqFallback {
        fallback.session = session;
        fallback
    }

    pub(super) fn pq_fallback_mutation(
        &self,
        peer: &PubKeyBytes,
        fallback: PqFallback,
    ) -> Result<KvMutation> {
        let mut state = self.pq_state(peer);
        state.fallback = Some(fallback);
        Ok(KvMutation::Put {
            key: Self::pq_peer_key(peer),
            value: postcard::to_allocvec(&state)?,
        })
    }

    fn preserve_classical_session(&self, peer: &PubKeyBytes, state: &mut PqPeerState) {
        if !self.current_session_is_pq(peer) {
            if let Some(session) = self.sessions.get(peer) {
                state.fallback = Some(PqFallback {
                    session: session.clone(),
                    expires_at_ms: self.now_ms.saturating_add(PREKEY_EPOCH_MS),
                });
            }
        }
    }

    pub(super) fn schedule_pq_expiry(&mut self) {
        let expiry = self
            .now_ms
            .saturating_add(PREKEY_EPOCH_MS)
            .saturating_add(1);
        self.pq_next_expiry = Some(self.pq_next_expiry.map_or(expiry, |old| old.min(expiry)));
    }

    pub(super) fn refresh_pq_expiry(&mut self) {
        let mut next: Option<u64> = None;
        for (key, bytes) in self.store.list_kv("session-pq/") {
            let Ok(mut state) = postcard::from_bytes::<PqPeerState>(&bytes) else {
                continue;
            };
            let Some(fallback) = &state.fallback else {
                continue;
            };
            let expires = fallback.expires_at_ms.saturating_add(1);
            if self.now_ms >= expires {
                state.fallback = None;
                let saved = postcard::to_allocvec(&state)
                    .ok()
                    .is_some_and(|value| self.store.put_kv_critical(&key, value).is_ok());
                if !saved {
                    next = Some(next.map_or(self.now_ms, |old| old.min(self.now_ms)));
                }
            } else {
                next = Some(next.map_or(expires, |old| old.min(expires)));
            }
        }
        self.pq_next_expiry = next;
    }

    pub(super) fn pq_init(&self, peer: &PubKeyBytes, ephemeral: &XPubKeyBytes) -> Option<PqInit> {
        self.pq_state(peer)
            .init
            .filter(|init| init.ephemeral == *ephemeral)
    }

    pub(super) fn pq_incoming_matches(&self, peer: &PubKeyBytes, init: &PqInit) -> bool {
        self.pq_state(peer).incoming.as_ref() == Some(init)
    }

    pub(super) fn pq_inbound_mutation(
        &self,
        peer: &PubKeyBytes,
        init: PqInit,
        active: bool,
    ) -> Result<KvMutation> {
        let mut state = self.pq_state(peer);
        if active {
            self.preserve_classical_session(peer, &mut state);
            state.incoming = Some(init);
            state.active = true;
        }
        Ok(KvMutation::Put {
            key: Self::pq_peer_key(peer),
            value: postcard::to_allocvec(&state)?,
        })
    }

    pub(super) fn pq_state_mutation(
        &self,
        peer: &PubKeyBytes,
        init: Option<PqInit>,
        active: bool,
    ) -> Result<KvMutation> {
        let mut state = self.pq_state(peer);
        if active {
            self.preserve_classical_session(peer, &mut state);
        }
        if let Some(init) = init {
            state.init = Some(init);
        }
        state.active |= active;
        Ok(KvMutation::Put {
            key: Self::pq_peer_key(peer),
            value: postcard::to_allocvec(&state)?,
        })
    }

    pub(super) fn make_pq_init(
        &self,
        peer: &PubKeyBytes,
        ephemeral: XPubKeyBytes,
        root: &mut [u8; 32],
        spare: &mut Option<[u8; 32]>,
    ) -> Result<Option<PqInit>> {
        if !self.pq_sessions_enabled {
            return Ok(None);
        }
        let Some(ek) = self.directory.kem_prekey(peer, self.now_ms) else {
            return Ok(None);
        };
        let ek: &[u8; pq::PUBLIC_KEY_SIZE] = ek.try_into().map_err(|_| Error::InvalidKey)?;
        let (ct, secret) = pq::encapsulate(ek)?;
        *root = pq::session_root(root, &secret, &ct, ek, &self.address(), peer);
        if let Some(spare) = spare {
            *spare = pq::session_root(spare, &secret, &ct, ek, &self.address(), peer);
        }
        Ok(Some(PqInit {
            ephemeral,
            id: pq::kem_id(ek),
            ciphertext: ct.to_vec(),
        }))
    }

    pub(super) fn pq_payload(
        init: Option<&PqInit>,
        ek_pub: XPubKeyBytes,
        spk_pub: XPubKeyBytes,
        opk_id: Option<u32>,
        msg: crate::session::RatchetMessage,
    ) -> Payload {
        match init {
            Some(init) => Payload::SessionInitPq {
                ek_pub,
                spk_pub,
                opk_id,
                kem_id: init.id,
                kem_ct: init.ciphertext.clone(),
                msg,
            },
            None => Payload::SessionInit {
                ek_pub,
                spk_pub,
                opk_id,
                msg,
            },
        }
    }

    pub(super) fn respond_pq_root(
        &self,
        root: &[u8; 32],
        from: &PubKeyBytes,
        id: &[u8; 8],
        ciphertext: &[u8],
    ) -> Result<[u8; 32]> {
        let ct: &[u8; pq::CIPHERTEXT_SIZE] =
            ciphertext.try_into().map_err(|_| Error::InvalidKey)?;
        let key = self
            .kem_prekey_for_id(id)
            .ok_or(Error::Crypto("unknown KEM prekey"))?;
        let secret = key.decapsulate(ct);
        Ok(pq::session_root(
            root,
            &secret,
            ct,
            key.public_key(),
            from,
            &self.address(),
        ))
    }
    pub(super) fn publish_kem_prekey(&mut self) -> Result<()> {
        let key = KemPreKey::derive(&self.identity, self.prekey_epoch);
        self.advert_seq += 1;
        let advert = Advert::publish(
            &self.identity,
            AdvertKind::KemPreKey {
                ek: key.public_key().to_vec(),
            },
            self.now_ms,
            PREKEY_TTL_MS,
            self.advert_seq,
        )?;
        self.publish(advert);
        Ok(())
    }

    /// Reconstruct only the same epochs retained for signed prekeys, including epoch zero.
    #[allow(dead_code)]
    pub(super) fn kem_prekey_for_id(&self, id: &[u8; 8]) -> Option<KemPreKey> {
        for back in 0..=PREKEY_EPOCH_WINDOW {
            let key = KemPreKey::derive(&self.identity, self.prekey_epoch.saturating_sub(back));
            if key.id() == *id {
                return Some(key);
            }
        }
        let base = KemPreKey::derive(&self.identity, 0);
        (base.id() == *id).then_some(base)
    }

    pub(super) fn pq_peer_key(peer: &PubKeyBytes) -> String {
        format!("session-pq/{}", bs58::encode(peer).into_string())
    }

    #[allow(dead_code)]
    pub(super) fn peer_supports_pq(&self, peer: &PubKeyBytes) -> bool {
        self.store.get_kv(&Self::pq_peer_key(peer)).is_some()
    }

    /// Record capability before accepting its advert, so a failed durable write cannot leave a
    /// usable KEM key without its downgrade guard. No key material is copied into the store.
    pub(super) fn remember_kem_advert(&mut self, advert: &Advert) -> bool {
        if !matches!(advert.body.kind, AdvertKind::KemPreKey { .. })
            || advert.body.publisher == self.address()
        {
            return true;
        }
        if advert.body.ttl_ms > crate::discover::MAX_ADVERT_TTL_MS
            || advert.body.created_at
                > self
                    .now_ms
                    .saturating_add(crate::discover::MAX_ADVERT_FUTURE_SKEW_MS)
            || self.now_ms
                > advert
                    .body
                    .created_at
                    .saturating_add(advert.body.ttl_ms as u64)
            || advert.verify().is_err()
        {
            return false;
        }
        let key = Self::pq_peer_key(&advert.body.publisher);
        self.store.get_kv(&key).is_some() || self.store.put_kv_critical(&key, vec![1]).is_ok()
    }
}
