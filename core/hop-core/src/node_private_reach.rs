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
    pub(super) links: PrivateLinks,
    peers: HashMap<PubKeyBytes, u64>,
    wrappers: HashMap<BundleId, Bundle>,
    pub(super) private_adverts: HashSet<AdvertId>,
    pub(super) last_ask: HashMap<PubKeyBytes, u64>,
    last_answer: HashMap<PubKeyBytes, u64>,
    answer_window: VecDeque<u64>,
}

impl<S: Store> Node<S> {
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
        self.note_private_peer(peer);
        if self.send_private_prekey(peer, "ask").is_ok() {
            self.private_reach.last_ask.insert(peer, self.now_ms);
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
        let bundle = Bundle::create(
            &self.identity,
            Destination::Device(peer),
            &peer,
            &Payload::ServiceRequest {
                service: crate::wire_emit::SERVICE_PREKEY.to_string(),
                method: method.to_string(),
                args: postcard::to_allocvec(&advert)?,
            },
            BundleOpts {
                created_at: self.now_ms,
                ..Default::default()
            },
        )?;
        self.submit_checked(bundle)?;
        Ok(())
    }

    pub(super) fn receive_private_prekey(
        &mut self,
        from: PubKeyBytes,
        method: &str,
        args: &[u8],
    ) -> bool {
        if method != "ask" && method != "tell" {
            return false;
        }
        let Ok(advert) = postcard::from_bytes::<Advert>(args) else {
            return false;
        };
        if advert.body.publisher != from
            || !matches!(advert.body.kind, AdvertKind::PreKey { .. })
            || advert.verify().is_err()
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
        let id = advert.id;
        let Ok(accepted) = self.directory.ingest(advert, self.now_ms) else {
            return false;
        };
        if accepted {
            self.private_reach
                .private_adverts
                .retain(|id| self.directory.contains(id));
            self.private_reach.private_adverts.insert(id);
            self.forget_evicted_adverts();
            self.heal_session_against_fresh_prekey(from);
            self.flush_pending_content();
        }
        self.note_private_peer(from);
        if method == "ask" {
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
            if !self.private_reach.last_answer.contains_key(&from)
                && self.private_reach.answer_window.len() < 64
                && self.send_private_prekey(from, "tell").is_ok()
            {
                self.private_reach.last_answer.insert(from, self.now_ms);
                self.private_reach.answer_window.push_back(self.now_ms);
            }
        }
        true
    }

    #[cfg(test)]
    pub(super) fn tap_record(&mut self, plaintext: &[u8]) {
        self.tap.push(plaintext.to_vec());
    }

    #[cfg(not(test))]
    pub(super) fn tap_record(&mut self, _plaintext: &[u8]) {}

    pub(super) fn note_private_peer(&mut self, peer: PubKeyBytes) {
        let now = self.now_ms;
        self.private_reach
            .peers
            .retain(|_, seen| now.saturating_sub(*seen) < 86_400_000);
        if self.private_reach.peers.len() >= 4096 && !self.private_reach.peers.contains_key(&peer) {
            if let Some(oldest) = self
                .private_reach
                .peers
                .iter()
                .min_by_key(|(_, seen)| *seen)
                .map(|(address, _)| *address)
            {
                self.private_reach.peers.remove(&oldest);
            }
        }
        self.private_reach.peers.insert(peer, now);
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
        let mut wrapper = Bundle::create_private(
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
        self.private_reach
            .wrappers
            .retain(|key, _| self.store.contains(key));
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
        self.note_private_peer(sender);
        self.process_bundle(LOCAL_LINK, bundle)
    }
}
