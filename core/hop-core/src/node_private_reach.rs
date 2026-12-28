use super::*;

#[cfg(test)]
#[path = "node_private_reach_tests.rs"]
mod tests;

/// The address a bundle is directed at, if it is addressed to one node.
pub(super) fn addressed_to(bundle: &Bundle) -> Option<PubKeyBytes> {
    match bundle.inner.dst {
        Destination::Device(dst) | Destination::AckTo(dst, _) => Some(dst),
        _ => None,
    }
}

/// A relay link's throwaway identity may be reused only inside this window after its last link
/// dropped. Longer than that and the relay forgets it, so a fresh one costs nothing.
const THROWAWAY_REUSE_MS: u64 = 600_000;
/// A throwaway identity is never reused past this age, whatever the reconnect pattern.
const THROWAWAY_MAX_AGE_MS: u64 = 86_400_000;
/// Most keyed throwaway identities held at once. The oldest is dropped.
const THROWAWAY_CAP: usize = 16;

struct Throwaway {
    identity: Identity,
    created_ms: u64,
    dropped_ms: Option<u64>,
}

/// Throwaway identities for private relay links, memory only, keyed by the relay's identity string.
#[derive(Default)]
pub(super) struct PrivateLinks {
    by_relay: HashMap<String, Throwaway>,
    link_relay: HashMap<LinkId, String>,
}

impl PrivateLinks {
    /// The identity for a new private link. A relay with a live link gets a one-off identity, so
    /// two links to one relay never share an address.
    pub(super) fn claim(&mut self, link: LinkId, relay: Option<String>, now: u64) -> Identity {
        let Some(relay) = relay else {
            return Identity::generate();
        };
        if self.link_relay.values().any(|live| *live == relay) {
            return Identity::generate();
        }
        let reusable = self.by_relay.get(&relay).is_some_and(|slot| {
            slot.dropped_ms
                .is_some_and(|dropped| now.saturating_sub(dropped) < THROWAWAY_REUSE_MS)
                && now.saturating_sub(slot.created_ms) < THROWAWAY_MAX_AGE_MS
        });
        if !reusable {
            self.by_relay.remove(&relay);
            if self.by_relay.len() >= THROWAWAY_CAP {
                let oldest = self
                    .by_relay
                    .iter()
                    .min_by_key(|(_, slot)| slot.created_ms)
                    .map(|(name, _)| name.clone());
                if let Some(oldest) = oldest {
                    self.by_relay.remove(&oldest);
                }
            }
            self.by_relay.insert(
                relay.clone(),
                Throwaway {
                    identity: Identity::generate(),
                    created_ms: now,
                    dropped_ms: None,
                },
            );
        }
        let slot = self.by_relay.get(&relay).expect("slot just ensured");
        let identity = Identity::from_secret_bytes(&slot.identity.to_secret_bytes());
        self.link_relay.insert(link, relay);
        identity
    }

    /// A link went away. If it was private, its relay's identity may be reused shortly.
    pub(super) fn release(&mut self, link: LinkId, now: u64) {
        if let Some(relay) = self.link_relay.remove(&link) {
            if let Some(slot) = self.by_relay.get_mut(&relay) {
                slot.dropped_ms = Some(now);
            }
        }
    }
}

#[derive(Default)]
pub(super) struct PrivateReach {
    pub(super) identity: super::identity::IdentityState,
    pub(super) links: PrivateLinks,
    peers: HashMap<PubKeyBytes, u64>,
    wrappers: HashMap<BundleId, Bundle>,
    pub(super) private_adverts: HashSet<AdvertId>,
    pub(super) last_ask: HashMap<PubKeyBytes, u64>,
    last_answer: HashMap<PubKeyBytes, u64>,
    answer_window: VecDeque<u64>,
    verification_window: (u64, u32),
    verified_adverts: VecDeque<(PubKeyBytes, [u8; 32])>,
}

impl<S: Store> Node<S> {
    /// Where the wrapper for the bundle `id` is kept. A relay holds a wrapper until its inner
    /// bundle expires, so sealing a new one after a restart would leave it one more copy of every
    /// bundle we still hold, each time we start.
    fn wrapper_key(id: &BundleId) -> String {
        format!("private-wrapper/{}", bs58::encode(id).into_string())
    }

    pub(super) fn restore_private_wrappers(&mut self) {
        for (key, bytes) in self.store.list_kv("private-wrapper/") {
            let id = key
                .strip_prefix("private-wrapper/")
                .and_then(|name| bs58::decode(name).into_vec().ok())
                .and_then(|id| BundleId::try_from(id).ok())
                .filter(|id| self.store.contains(id));
            match (id, Bundle::from_bytes(&bytes)) {
                (Some(id), Ok(wrapper)) => {
                    self.private_reach.wrappers.insert(id, wrapper);
                }
                _ => self.store.remove_kv(&key),
            }
        }
    }

    /// Forget the wrappers `keep` turns down, in memory and in the store.
    fn retain_wrappers(&mut self, keep: impl Fn(&S, &BundleId) -> bool) {
        let dropped: Vec<BundleId> = self
            .private_reach
            .wrappers
            .keys()
            .filter(|id| !keep(&self.store, id))
            .copied()
            .collect();
        for id in dropped {
            self.private_reach.wrappers.remove(&id);
            self.store.remove_kv(&Self::wrapper_key(&id));
        }
    }

    pub(super) fn restore_private_peers(&mut self) {
        let Some(bytes) = self.store.get_kv("private-reach-peers") else {
            return;
        };
        if bytes.len() > 4096 * 48 + 16 {
            return;
        }
        if let Ok(peers) = postcard::from_bytes::<HashMap<PubKeyBytes, u64>>(&bytes) {
            if peers.len() <= 4096 {
                self.private_reach.peers = peers;
            }
        }
    }

    pub(super) fn ask_private_prekey(&mut self, peer: PubKeyBytes) {
        if self
            .private_reach
            .last_ask
            .get(&peer)
            .is_some_and(|last| self.now_ms.saturating_sub(*last) < 600_000)
        {
            return;
        }
        self.private_reach
            .last_ask
            .retain(|_, last| self.now_ms.saturating_sub(*last) < 600_000);
        if self.private_reach.last_ask.len() >= 4096 {
            return;
        }
        if !self.note_private_peer(peer) {
            return;
        }
        if self.send_private_prekey(peer, "ask").is_ok() {
            self.private_reach.last_ask.insert(peer, self.now_ms);
        }
    }

    pub(super) fn tell_private_prekey(&mut self, peer: PubKeyBytes) {
        self.private_reach
            .last_answer
            .retain(|_, at| self.now_ms.saturating_sub(*at) < 30_000);
        while self
            .private_reach
            .answer_window
            .front()
            .is_some_and(|at| self.now_ms.saturating_sub(*at) >= 60_000)
        {
            self.private_reach.answer_window.pop_front();
        }
        if !self.private_reach.last_answer.contains_key(&peer)
            && self.private_reach.answer_window.len() < 64
            && self.send_private_prekey(peer, "tell").is_ok()
        {
            self.private_reach.last_answer.insert(peer, self.now_ms);
            self.private_reach.answer_window.push_back(self.now_ms);
        }
    }

    fn send_private_prekey(&mut self, peer: PubKeyBytes, method: &str) -> Result<()> {
        self.advert_seq = self.advert_seq.saturating_add(1);
        let advert = Advert::publish(
            &self.identity,
            AdvertKind::PreKey {
                spk_pub: self.prekey.public,
                spk_sig: self.prekey.sig.to_vec(),
                opks: self.opk_batch.publics.clone(),
                opk_sig: self.opk_batch.sig.to_vec(),
            },
            self.now_ms,
            PREKEY_TTL_MS,
            self.advert_seq,
        )?;
        let kem = if self.pq_sessions_enabled {
            self.advert_seq = self.advert_seq.saturating_add(1);
            let key = crate::pq::KemPreKey::derive(&self.identity, self.prekey_epoch);
            Some(Advert::publish(
                &self.identity,
                AdvertKind::KemPreKey {
                    ek: key.public_key().to_vec(),
                },
                self.now_ms,
                PREKEY_TTL_MS,
                self.advert_seq,
            )?)
        } else {
            None
        };
        let args = if let Some(kem_advert) = &kem {
            let AdvertKind::KemPreKey { ek } = &kem_advert.body.kind else {
                return Err(Error::InvalidKey);
            };
            let card = self.make_identity_card(ek)?;
            postcard::to_allocvec(&(advert, kem, card))?
        } else {
            postcard::to_allocvec(&(advert, kem))?
        };
        let bundle = Bundle::create(
            &self.identity,
            Destination::Device(peer),
            &peer,
            &Payload::ServiceRequest {
                service: crate::wire_emit::SERVICE_PREKEY.to_string(),
                method: method.to_string(),
                args,
            },
            BundleOpts {
                created_at: self.now_ms,
                ..Default::default()
            },
        )?;
        let bundle = if self.identity_pin(&peer)?.is_some()
            && self.identity_kem(&peer).is_none()
            && self.envelope_send_key(&peer).is_none()
        {
            self.wrap_identity_bootstrap(peer, &bundle)?
        } else {
            bundle
        };
        self.submit_checked(bundle)?;
        Ok(())
    }

    pub(super) fn receive_private_prekey(
        &mut self,
        from: PubKeyBytes,
        method: &str,
        args: &[u8],
    ) -> bool {
        if method != "ask" && method != "tell" || self.is_old_build() {
            return false;
        }
        if method == "tell"
            && !self
                .private_reach
                .last_ask
                .get(&from)
                .is_some_and(|at| self.now_ms.saturating_sub(*at) < 600_000)
        {
            return false;
        }
        let window = &mut self.private_reach.verification_window;
        if self.now_ms.saturating_sub(window.0) >= 1_000 {
            *window = (self.now_ms, 0);
        }
        let (advert, kem, card) =
            match postcard::from_bytes::<(Advert, Option<Advert>, crate::wire_pq::IdentityCard)>(
                args,
            ) {
                Ok((advert, kem, card)) => (advert, kem, Some(card)),
                Err(_) => match postcard::from_bytes::<(Advert, Option<Advert>)>(args) {
                    Ok((advert, kem)) => (advert, kem, None),
                    Err(_) => match postcard::from_bytes::<Advert>(args) {
                        Ok(advert) => (advert, None, None),
                        Err(_) => return false,
                    },
                },
            };
        let count = 1 + u32::from(kem.is_some());
        if window.1.saturating_add(count) > 64 {
            return false;
        }
        window.1 += count;
        if !matches!(advert.body.kind, AdvertKind::PreKey { .. })
            || kem
                .as_ref()
                .is_some_and(|a| !matches!(a.body.kind, AdvertKind::KemPreKey { .. }))
        {
            return false;
        }
        if let Some(card) = &card {
            let Some(Advert {
                body:
                    crate::discover::AdvertBody {
                        kind: AdvertKind::KemPreKey { ek },
                        ..
                    },
                ..
            }) = &kem
            else {
                return false;
            };
            if self.check_identity_card(&from, card, ek).is_err() {
                return false;
            }
        }
        let was_asked = self
            .private_reach
            .last_ask
            .get(&from)
            .is_some_and(|at| self.now_ms.saturating_sub(*at) < 600_000);
        let peer_has_kem = kem.is_some();
        let adverts = std::iter::once(advert).chain(kem);
        let mut accepted_any = false;
        let mut accepted_kem = false;
        for advert in adverts {
            if advert.body.publisher != from
                || advert.body.created_at
                    > self
                        .now_ms
                        .saturating_add(crate::discover::MAX_ADVERT_FUTURE_SKEW_MS)
                || self.now_ms
                    > advert
                        .body
                        .created_at
                        .saturating_add(advert.body.ttl_ms as u64)
            {
                return false;
            }
            let Ok(bytes) = postcard::to_allocvec(&advert) else {
                return false;
            };
            let digest = *blake3::hash(&bytes).as_bytes();
            let verified = self
                .private_reach
                .verified_adverts
                .contains(&(from, digest));
            let id = advert.id;
            let is_kem = matches!(advert.body.kind, AdvertKind::KemPreKey { .. });
            let accepted = if verified && self.directory.contains(&id) {
                false
            } else {
                let Ok(accepted) = self.directory.ingest(advert, self.now_ms) else {
                    return false;
                };
                if !verified {
                    if self.private_reach.verified_adverts.len() >= 256 {
                        self.private_reach.verified_adverts.pop_front();
                    }
                    self.private_reach
                        .verified_adverts
                        .push_back((from, digest));
                }
                accepted
            };
            if accepted {
                self.private_reach
                    .private_adverts
                    .retain(|id| self.directory.contains(id));
                self.private_reach.private_adverts.insert(id);
                accepted_any = true;
                accepted_kem |= is_kem;
            }
        }
        let had_card = card.is_some();
        if let Some(card) = card {
            if self.admit_identity_card(card, was_asked).is_err() {
                return false;
            }
        }
        if !accepted_any && had_card {
            self.flush_pending_content();
            self.rotate_ready_pq_channels();
        }
        if accepted_any {
            self.forget_evicted_adverts();
            if accepted_kem {
                self.retain_wrappers(|store, id| {
                    store.get(id).and_then(|bundle| addressed_to(&bundle)) != Some(from)
                });
            }
            self.heal_session_against_fresh_prekey(from);
            self.flush_pending_content();
            if accepted_kem {
                self.rotate_ready_pq_channels();
            }
        }
        if !self.note_private_peer(from) {
            return false;
        }
        if method == "tell" {
            self.private_reach.last_ask.remove(&from);
            if !peer_has_kem {
                self.report_outdated_peer(from);
            }
        }
        if method == "ask" {
            self.tell_private_prekey(from);
        }
        true
    }

    #[cfg(test)]
    pub(super) fn tap_record(&mut self, plaintext: &[u8]) {
        self.tap.push(plaintext.to_vec());
    }

    #[cfg(not(test))]
    pub(super) fn tap_record(&mut self, _plaintext: &[u8]) {}

    pub(super) fn note_private_peer(&mut self, peer: PubKeyBytes) -> bool {
        let now = self.now_ms;
        let mut peers = self.private_reach.peers.clone();
        peers.retain(|_, seen| now.saturating_sub(*seen) < 86_400_000);
        if peers.len() >= 4096 && !peers.contains_key(&peer) {
            if let Some(oldest) = peers
                .iter()
                .min_by_key(|(_, seen)| *seen)
                .map(|(address, _)| *address)
            {
                peers.remove(&oldest);
            }
        }
        peers.insert(peer, now);
        let Ok(bytes) = postcard::to_allocvec(&peers) else {
            return false;
        };
        if self
            .store
            .put_kv_critical("private-reach-peers", bytes)
            .is_err()
        {
            return false;
        }
        self.private_reach.peers = peers;
        true
    }

    pub(super) fn wrap_for_private_peer(
        &mut self,
        inner: &Bundle,
        dst: PubKeyBytes,
    ) -> Option<Bundle> {
        let id = inner.id();
        if let Some(wrapper) = self.private_reach.wrappers.get(&id) {
            return Some(wrapper.clone());
        }
        let key = crypto::address_to_x(&dst)?;
        let mut stream_id = [0; 16];
        stream_id.copy_from_slice(&id[..16]);
        let payload = Payload::Private {
            sender: self.address(),
            inner: Box::new(Payload::Carrier {
                stream_id,
                seq: 0,
                bytes: inner.to_bytes().ok()?,
                fin: true,
            }),
        };
        let mut wrapper = self
            .seal_private(
                &dst,
                &key,
                &payload,
                Some(crypto::mailbox_route(&crypto::mailbox_tag(
                    &dst,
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
            .ok()?;
        if wrapper.to_bytes().ok()?.len() > MAX_BUNDLE_WIRE_BYTES {
            return None;
        }
        self.stamp_originated_bundle(&mut wrapper);
        self.retain_wrappers(|store, id| store.contains(id));
        // Best effort: a failed write costs a relay one extra copy after a restart, not privacy.
        if let Ok(bytes) = wrapper.to_bytes() {
            let _ = self.store.put_kv_critical(&Self::wrapper_key(&id), bytes);
        }
        self.private_reach.wrappers.insert(id, wrapper.clone());
        Some(wrapper)
    }

    pub(super) fn is_private_peer(&self, peer: &PubKeyBytes) -> bool {
        self.private_reach
            .peers
            .get(peer)
            .is_some_and(|seen| self.now_ms.saturating_sub(*seen) < 86_400_000)
    }

    pub(super) fn make_advert_public(&mut self, id: &AdvertId) -> bool {
        self.private_reach.private_adverts.remove(id)
    }

    /// A wrapper is unsigned, so authenticate the entire carried bundle before trusting its
    /// claimed sender. Unlike a reconstructed carrier stream, its inner bundle may itself be
    /// a carrier chunk.
    pub(super) fn process_private_carried_bundle(
        &mut self,
        sender: PubKeyBytes,
        bytes: &[u8],
    ) -> bool {
        let Ok(bundle) = crate::canonical::decode_bundle(bytes) else {
            return false;
        };
        if bundle.verify().is_err()
            || bundle.inner.src != sender
            || !is_for(&bundle, &self.address())
            || bundle.is_private()
        {
            return false;
        }
        if !self.note_private_peer(sender) {
            return false;
        }
        self.process_bundle(LOCAL_LINK, bundle)
    }
}
