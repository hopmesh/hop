use super::*;
use crate::pq::{self, KemPreKey};

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(super) struct PqInit {
    pub(super) ephemeral: XPubKeyBytes,
    pub(super) id: [u8; 8],
    pub(super) ciphertext: Vec<u8>,
    /// The private-envelope key this handshake gives both ends (`pq::envelope_key`).
    pub(super) envelope: Option<[u8; 32]>,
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
    /// Envelope keys of replaced handshakes, kept to open what was already in flight:
    /// `(key, expires_at_ms)`.
    prior: Vec<([u8; 32], u64)>,
    /// The peer's ML-KEM key we last sealed to, so a reply can still be sealed once its advert
    /// has left the directory.
    key: Option<Vec<u8>>,
    /// Signed creation time of the recipient KEM advert used by `init`.
    made_ms: u64,
}

impl PqInit {
    /// Whether two copies are the same handshake on the wire, whatever each side could derive.
    fn same_handshake(&self, other: &Self) -> bool {
        self.ephemeral == other.ephemeral
            && self.id == other.id
            && self.ciphertext == other.ciphertext
    }
}

/// Replaced envelope keys kept per peer.
const MAX_PRIOR_ENVELOPE_KEYS: usize = 4;

impl PqPeerState {
    /// Keep the key of a handshake that `next` replaces.
    fn retire(&mut self, old: Option<PqInit>, next: &PqInit, now_ms: u64) {
        let Some(key) = old
            .filter(|old| old.envelope != next.envelope)
            .and_then(|o| o.envelope)
        else {
            return;
        };
        self.prior.retain(|(_, expires)| now_ms <= *expires);
        self.prior
            .push((key, now_ms.saturating_add(PREKEY_EPOCH_MS)));
        let excess = self.prior.len().saturating_sub(MAX_PRIOR_ENVELOPE_KEYS);
        self.prior.drain(..excess);
    }

    fn envelope_keys(&self, now_ms: u64) -> Vec<[u8; 32]> {
        [&self.init, &self.incoming]
            .into_iter()
            .flatten()
            .filter_map(|init| init.envelope)
            .chain(
                self.prior
                    .iter()
                    .filter(|(_, expires)| now_ms <= *expires)
                    .map(|(key, _)| *key),
            )
            .collect()
    }
}

const MAX_INBOUND_PQ_ROWS: usize = 1024;

#[derive(Default)]
pub(super) struct PqTrialBudget {
    start_ms: u64,
    pub(super) total: usize,
    links: HashMap<LinkId, usize>,
    peers: HashMap<PubKeyBytes, usize>,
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
        if !self.current_session_is_pq(peer)
            || (self.identity_pin(peer).ok().flatten().is_some() && !self.session_is_proven(peer))
        {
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

    /// Drop expired fallbacks and replaced keys, rebuild the envelope recognition cache from the
    /// store, and remember when the next one expires. Runs at start-up and on expiry.
    pub(super) fn refresh_pq_expiry(&mut self) {
        let mut next: Option<u64> = None;
        let mut keys = HashMap::new();
        for (key, bytes) in self.store.list_kv("session-pq/") {
            let Ok(mut state) = postcard::from_bytes::<PqPeerState>(&bytes) else {
                continue;
            };
            let now_ms = self.now_ms;
            let held = state.prior.len();
            state.prior.retain(|(_, expires)| now_ms <= *expires);
            let mut changed = state.prior.len() != held;
            if state
                .fallback
                .as_ref()
                .is_some_and(|fallback| now_ms > fallback.expires_at_ms)
            {
                state.fallback = None;
                changed = true;
            }
            if changed {
                let saved = postcard::to_allocvec(&state)
                    .ok()
                    .is_some_and(|value| self.store.put_kv_critical(&key, value).is_ok());
                if !saved {
                    next = Some(next.map_or(now_ms, |old| old.min(now_ms)));
                }
            }
            let expiries = state
                .fallback
                .iter()
                .map(|fallback| fallback.expires_at_ms)
                .chain(state.prior.iter().map(|(_, expires)| *expires));
            for expires in expiries {
                let expires = expires.saturating_add(1);
                next = Some(next.map_or(expires, |old| old.min(expires)));
            }
            let peer = key
                .strip_prefix("session-pq/")
                .and_then(|text| bs58::decode(text).into_vec().ok())
                .and_then(|raw| <[u8; 32]>::try_from(raw).ok());
            if let Some(peer) = peer {
                let held = state.envelope_keys(now_ms);
                if !held.is_empty() {
                    keys.insert(peer, held);
                }
            }
        }
        self.pq_next_expiry = next;
        self.envelope_keys = keys;
    }

    /// Reload one peer's recognition keys after its row has been committed.
    pub(super) fn reload_envelope_keys(&mut self, peer: &PubKeyBytes) {
        let state = self.pq_state(peer);
        if !state.prior.is_empty() {
            self.schedule_pq_expiry();
        }
        let keys = state.envelope_keys(self.now_ms);
        if keys.is_empty() {
            self.envelope_keys.remove(peer);
        } else {
            self.envelope_keys.insert(*peer, keys);
        }
    }

    /// The key to seal a private bundle to `peer` under, once we know the peer holds it: the
    /// responder has it from the start, the initiator once the peer has answered.
    pub(super) fn envelope_current_key(&self, peer: &PubKeyBytes) -> Option<[u8; 32]> {
        let ephemeral = self.sessions.get(peer)?.established_by?;
        let state = self.pq_state(peer);
        [state.init, state.incoming]
            .into_iter()
            .flatten()
            .find(|init| init.ephemeral == ephemeral)?
            .envelope
    }

    pub(super) fn envelope_send_key(&self, peer: &PubKeyBytes) -> Option<[u8; 32]> {
        if !self.pq_sessions_enabled {
            return None;
        }
        let session = self.sessions.get(peer)?;
        if session.init_material.is_some() {
            return None;
        }
        let ephemeral = session.established_by?;
        let state = self.pq_state(peer);
        [state.init, state.incoming]
            .into_iter()
            .flatten()
            .find(|init| init.ephemeral == ephemeral)?
            .envelope
    }

    /// The envelope key for a handshake between `initiator` and `responder`, one of which is us.
    fn handshake_envelope(
        &self,
        peer: &PubKeyBytes,
        secret: &[u8; 32],
        ct: &[u8; pq::CIPHERTEXT_SIZE],
        initiator: &PubKeyBytes,
        responder: &PubKeyBytes,
    ) -> Option<[u8; 32]> {
        let peer = crate::crypto::address_to_x(peer)?;
        let shared = x25519_dalek::StaticSecret::from(self.identity.link_secret())
            .diffie_hellman(&x25519_dalek::PublicKey::from(peer));
        shared
            .was_contributory()
            .then(|| pq::envelope_key(shared.as_bytes(), secret, ct, initiator, responder))
    }

    /// The responder's copy of the envelope key for a received hybrid first contact.
    pub(super) fn respond_envelope(
        &self,
        from: &PubKeyBytes,
        id: &[u8; 8],
        ciphertext: &[u8],
    ) -> Option<[u8; 32]> {
        let ct: &[u8; pq::CIPHERTEXT_SIZE] = ciphertext.try_into().ok()?;
        let secret = self.find_kem_prekey(|key| (key.id() == *id).then(|| key.decapsulate(ct)))?;
        self.handshake_envelope(from, &secret, ct, from, &self.address())
    }

    pub(super) fn pq_init(&self, peer: &PubKeyBytes, ephemeral: &XPubKeyBytes) -> Option<PqInit> {
        self.pq_state(peer)
            .init
            .filter(|init| init.ephemeral == *ephemeral)
    }

    pub(super) fn pq_incoming_matches(&self, peer: &PubKeyBytes, init: &PqInit) -> bool {
        self.pq_state(peer)
            .incoming
            .as_ref()
            .is_some_and(|held| held.same_handshake(init))
    }

    fn pq_inbound_key(peer: &PubKeyBytes) -> String {
        format!("session-pq-inbound/{}", bs58::encode(peer).into_string())
    }

    pub(super) fn pq_local_key(peer: &PubKeyBytes) -> String {
        format!("session-pq-local/{}", bs58::encode(peer).into_string())
    }

    pub(super) fn pq_local_mutations(peer: &PubKeyBytes) -> Vec<KvMutation> {
        vec![
            KvMutation::Put {
                key: Self::pq_local_key(peer),
                value: vec![1],
            },
            KvMutation::Remove {
                key: Self::pq_inbound_key(peer),
            },
        ]
    }

    pub(super) fn pq_inbound_budget_mutations(
        &self,
        peer: &PubKeyBytes,
    ) -> Result<Vec<KvMutation>> {
        if self.store.get_kv(&Self::pq_local_key(peer)).is_some() {
            return Ok(Vec::new());
        }
        let key = Self::pq_inbound_key(peer);
        let rows = self.store.list_kv("session-pq-inbound/");
        if self.store.get_kv(&key).is_none() && rows.len() >= MAX_INBOUND_PQ_ROWS {
            return Err(Error::Other("inbound hybrid peer limit reached".into()));
        }
        Ok(vec![KvMutation::Put {
            key,
            value: postcard::to_allocvec(&self.now_ms)?,
        }])
    }

    pub(super) fn expire_inbound_pq_rows(&mut self) {
        if self.now_ms == 0 {
            return;
        }
        let mut removals = Vec::new();
        for (key, value) in self.store.list_kv("session-pq-inbound/") {
            let Ok(last_seen) = postcard::from_bytes::<u64>(&value) else {
                continue;
            };
            if self.now_ms.saturating_sub(last_seen) <= SESSION_MAX_IDLE_MS {
                continue;
            }
            let suffix = &key["session-pq-inbound/".len()..];
            if self
                .store
                .get_kv(&format!("session-pq-local/{suffix}"))
                .is_none()
            {
                removals.push(KvMutation::Remove {
                    key: format!("session-pq/{suffix}"),
                });
                removals.push(KvMutation::Remove {
                    key: format!("session-pq-deadline/{suffix}"),
                });
            }
            removals.push(KvMutation::Remove { key });
        }
        if !removals.is_empty() && self.store.apply_kv_batch(&removals).is_ok() {
            self.refresh_pq_expiry();
        }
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
            // A repeat of the handshake we hold keeps its envelope key: we may no longer have
            // the KEM prekey to derive it again.
            if !state
                .incoming
                .as_ref()
                .is_some_and(|held| held.same_handshake(&init))
            {
                let old = state.incoming.take();
                state.retire(old, &init, self.now_ms);
                state.incoming = Some(init);
            }
            if let Some(key) = self.identity_kem(peer) {
                state.key = Some(key.to_vec());
            }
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
            let same = state
                .init
                .as_ref()
                .is_some_and(|held| held.same_handshake(&init));
            let old = state.init.take();
            state.retire(old, &init, self.now_ms);
            state.init = Some(init);
            if !same {
                state.made_ms = self
                    .identity_kem_with_time(peer)
                    .map_or(self.now_ms, |(_, created_at)| created_at);
            }
            if let Some(key) = self.identity_kem(peer) {
                state.key = Some(key.to_vec());
            }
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
        let Some(ek) = self.identity_kem(peer) else {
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
            envelope: self.handshake_envelope(peer, &secret, &ct, &self.address(), peer),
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
        self.find_kem_prekey(|key| {
            (key.id() == *id).then(|| {
                pq::session_root(
                    root,
                    &key.decapsulate(ct),
                    ct,
                    key.public_key(),
                    from,
                    &self.address(),
                )
            })
        })
        .ok_or(Error::Crypto("unknown KEM prekey"))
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

    /// The link whose traffic a KEM trial is charged to, if it came from outside.
    fn kem_charged_link(&self) -> Option<LinkId> {
        self.pq_receive_link
            .get()
            .filter(|link| *link != LOCAL_LINK)
    }

    /// Whether this link, this peer and the node as a whole have misses left in this window.
    ///
    /// The bound sits above the private ingest limit on purpose: a private bundle that skips its
    /// trial is taken for someone else's and can miss its recipient until the next link-up, so
    /// this budget must not bind before [`MAX_PRIV_BUNDLES_PER_WINDOW`] does.
    fn allow_kem_trial(&self) -> bool {
        let Some(link) = self.kem_charged_link() else {
            return true;
        };
        let mut budget = self.pq_trials.borrow_mut();
        if self.now_ms.saturating_sub(budget.start_ms) >= PRIV_INGEST_WINDOW_MS {
            *budget = PqTrialBudget {
                start_ms: self.now_ms,
                ..Default::default()
            };
        }
        let peer = self.pq_receive_peer.get();
        let per_source = 2 * MAX_PRIV_BUNDLES_PER_WINDOW as usize;
        budget.total < 8 * MAX_PRIV_BUNDLES_PER_WINDOW as usize
            && budget.links.get(&link).copied().unwrap_or(0) < per_source
            && !peer.is_some_and(|peer| budget.peers.get(&peer).copied().unwrap_or(0) >= per_source)
    }

    /// Count a lookup that no retained key could use. A lookup that succeeds is never counted,
    /// so a long transfer of hybrid chunks is not throttled, while traffic we cannot open is.
    fn charge_kem_miss(&self) {
        let Some(link) = self.kem_charged_link() else {
            return;
        };
        let mut budget = self.pq_trials.borrow_mut();
        budget.total += 1;
        *budget.links.entry(link).or_default() += 1;
        if let Some(peer) = self.pq_receive_peer.get() {
            *budget.peers.entry(peer).or_default() += 1;
        }
    }

    /// Try `use_key` on each KEM prekey of the epochs retained for signed prekeys, including epoch
    /// zero, until one yields. Each pair is derived once and kept while its epoch is retained.
    pub(super) fn find_kem_prekey<T>(
        &self,
        mut use_key: impl FnMut(&KemPreKey) -> Option<T>,
    ) -> Option<T> {
        if !self.allow_kem_trial() {
            return None;
        }
        let newest = self.prekey_epoch;
        let mut cache = self.kem_cache.borrow_mut();
        cache.retain(|&epoch, _| {
            epoch == 0 || (epoch <= newest && newest - epoch <= PREKEY_EPOCH_WINDOW)
        });
        let found = (newest.saturating_sub(PREKEY_EPOCH_WINDOW)..=newest)
            .rev()
            .chain((newest > PREKEY_EPOCH_WINDOW).then_some(0))
            .find_map(|epoch| {
                use_key(
                    cache
                        .entry(epoch)
                        .or_insert_with(|| KemPreKey::derive(&self.identity, epoch)),
                )
            });
        if found.is_none() {
            self.charge_kem_miss();
        }
        found
    }

    pub(super) fn pq_peer_key(peer: &PubKeyBytes) -> String {
        format!("session-pq/{}", bs58::encode(peer).into_string())
    }

    /// Whether `peer` can read hybrid seals: it advertises a KEM key now, or we have used one.
    /// Such a peer is never sent a classical session or seal. Only our own traffic writes the
    /// durable mark, so gossiped adverts cannot fill the store.
    pub(super) fn peer_supports_pq(&self, peer: &PubKeyBytes) -> bool {
        !self.is_old_build()
            && (self.store.get_kv(&Self::identity_key(peer)).is_some()
                || self.identity_kem(peer).is_some()
                || self.store.get_kv(&Self::pq_peer_key(peer)).is_some())
    }

    pub(super) fn pq_key_deadline_mutation(
        &self,
        peer: &PubKeyBytes,
    ) -> Result<Option<KvMutation>> {
        let Some((_, created_at)) = self.identity_kem_with_time(peer) else {
            return Ok(None);
        };
        let deadline = prekey_epoch(created_at)
            .saturating_add(PREKEY_EPOCH_WINDOW + 1)
            .saturating_mul(PREKEY_EPOCH_MS)
            .saturating_sub(crate::discover::MAX_ADVERT_FUTURE_SKEW_MS);
        Ok(Some(KvMutation::Put {
            key: format!("session-pq-deadline/{}", bs58::encode(peer).into_string()),
            value: postcard::to_allocvec(&deadline)?,
        }))
    }

    /// The ML-KEM key to seal to `peer`: its current advert, else the one we last used. Using an
    /// advertised key records it, which also marks the peer.
    pub(super) fn kem_key_for(
        &mut self,
        peer: &PubKeyBytes,
    ) -> Result<Option<[u8; pq::PUBLIC_KEY_SIZE]>> {
        let mut state = self.pq_state(peer);
        let deadline_key = format!("session-pq-deadline/{}", bs58::encode(peer).into_string());
        let Some((advertised, created_at)) = self.identity_kem_with_time(peer) else {
            let deadline = self
                .store
                .get_kv(&deadline_key)
                .and_then(|bytes| postcard::from_bytes::<u64>(&bytes).ok());
            let cached = state
                .key
                .filter(|key| {
                    deadline.is_some_and(|end| self.now_ms < end)
                        && self.kem_matches_identity(peer, key)
                })
                .and_then(|key| key.try_into().ok());
            if cached.is_some()
                && self.pq_receive_link.get().is_none()
                && self.store.get_kv(&Self::pq_local_key(peer)).is_none()
            {
                self.store
                    .apply_kv_batch(&Self::pq_local_mutations(peer))
                    .map_err(|e| {
                        Error::Other(format!("recording a local hybrid peer failed: {e}"))
                    })?;
            }
            return Ok(cached);
        };
        let key: [u8; pq::PUBLIC_KEY_SIZE] =
            advertised.try_into().map_err(|_| Error::InvalidKey)?;
        let deadline = prekey_epoch(created_at)
            .saturating_add(PREKEY_EPOCH_WINDOW + 1)
            .saturating_mul(PREKEY_EPOCH_MS)
            .saturating_sub(crate::discover::MAX_ADVERT_FUTURE_SKEW_MS);
        if self.now_ms >= deadline {
            return Ok(None);
        }
        if state.key.as_deref() != Some(&key[..])
            || self
                .store
                .get_kv(&deadline_key)
                .and_then(|bytes| postcard::from_bytes::<u64>(&bytes).ok())
                != Some(deadline)
            || (self.pq_receive_link.get().is_none()
                && self.store.get_kv(&Self::pq_local_key(peer)).is_none())
        {
            state.key = Some(key.to_vec());
            let mut mutations = if self.pq_receive_link.get().is_some() {
                self.pq_inbound_budget_mutations(peer)?
            } else {
                Self::pq_local_mutations(peer)
            };
            mutations.extend([
                KvMutation::Put {
                    key: Self::pq_peer_key(peer),
                    value: postcard::to_allocvec(&state)?,
                },
                KvMutation::Put {
                    key: deadline_key,
                    value: postcard::to_allocvec(&deadline)?,
                },
            ]);
            self.store
                .apply_kv_batch(&mutations)
                .map_err(|e| Error::Other(format!("recording a peer's KEM key failed: {e}")))?;
        }
        Ok(Some(key))
    }

    /// The advertised ML-KEM key, else the one last used while it is still in date. Writes nothing,
    /// for a caller whose own batch records what it used.
    pub(super) fn known_kem_key(&self, peer: &PubKeyBytes) -> Option<[u8; pq::PUBLIC_KEY_SIZE]> {
        if let Some(key) = self.identity_kem(peer) {
            return key.try_into().ok();
        }
        let deadline: u64 = self
            .store
            .get_kv(&format!(
                "session-pq-deadline/{}",
                bs58::encode(peer).into_string()
            ))
            .and_then(|bytes| postcard::from_bytes(&bytes).ok())?;
        self.pq_state(peer)
            .key
            .filter(|key| self.now_ms < deadline && self.kem_matches_identity(peer, key))
            .and_then(|key| key.try_into().ok())
    }

    /// The row left behind when `peer`'s session is deleted: the mark and its key, no secrets.
    pub(super) fn pq_forget_mutation(&self, peer: &PubKeyBytes) -> Result<Option<KvMutation>> {
        let key = Self::pq_peer_key(peer);
        if self.store.get_kv(&key).is_none() {
            return Ok(None);
        }
        let state = PqPeerState {
            key: self.pq_state(peer).key,
            ..Default::default()
        };
        Ok(Some(KvMutation::Put {
            key,
            value: postcard::to_allocvec(&state)?,
        }))
    }

    /// An unanswered hybrid handshake so old that the peer no longer holds its KEM prekey.
    pub(super) fn pq_init_outlived(&self, peer: &PubKeyBytes) -> bool {
        let unanswered = self
            .sessions
            .get(peer)
            .is_some_and(|session| session.init_material.is_some());
        let state = self.pq_state(peer);
        unanswered
            && state.init.is_some()
            && prekey_epoch(self.now_ms)
                > prekey_epoch(state.made_ms).saturating_add(PREKEY_EPOCH_WINDOW)
    }
}
