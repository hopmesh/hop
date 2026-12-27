use super::*;
use rand_core::{OsRng, RngCore};

const PENDING_MAGIC: &[u8] = b"hop-pending-v2\0";
const MAX_PENDING_REQUESTS: usize = 1024;
const MAX_PENDING_REQUEST_BYTES: usize = 8 * 1024 * 1024;

#[cfg(test)]
#[path = "node_classical_cutoff_tests.rs"]
mod tests;

#[cfg(test)]
impl<S: Store> Node<S> {
    /// A test premise: this node has heard `peer`'s ML-KEM advert, as any two hosts that publish
    /// at startup have once their adverts have gossiped.
    pub(crate) fn hear_kem_of<T: Store>(&mut self, peer: &Node<T>) {
        let key = crate::pq::KemPreKey::derive(&peer.identity, peer.prekey_epoch);
        let advert = Advert::publish(
            &peer.identity,
            AdvertKind::KemPreKey {
                ek: key.public_key().to_vec(),
            },
            self.now_ms.max(peer.now_ms),
            PREKEY_TTL_MS,
            1,
        )
        .unwrap();
        self.directory
            .ingest(advert, self.now_ms.max(peer.now_ms))
            .unwrap();
    }
}

impl<S: Store> Node<S> {
    pub(super) fn encode_pending_content(pending: &[PendingContent]) -> Result<Vec<u8>> {
        let mut bytes = PENDING_MAGIC.to_vec();
        bytes.extend_from_slice(&postcard::to_allocvec(pending)?);
        Ok(bytes)
    }

    pub(super) fn decode_pending_content(bytes: &[u8]) -> Result<Vec<PendingContent>> {
        if let Some(encoded) = bytes.strip_prefix(PENDING_MAGIC) {
            return Ok(postcard::from_bytes(encoded)?);
        }
        let old: Vec<LegacyPendingContent> = postcard::from_bytes(bytes)?;
        Ok(old
            .into_iter()
            .map(|item| PendingContent {
                display_id: item.display_id,
                dst: item.dst,
                content_type: item.content_type,
                body: item.body,
                request_ack: item.request_ack,
                private: item.private,
                kind: PendingContentKind::Message,
            })
            .collect())
    }

    /// Always false outside tests, which use it to build the state an older app left behind.
    pub(super) fn is_old_build(&self) -> bool {
        #[cfg(test)]
        {
            self.predates_cutoff
        }
        #[cfg(not(test))]
        {
            false
        }
    }

    pub(super) fn durable_alias_key(id: &BundleId) -> String {
        format!("tx-alias/{}", bs58::encode(id).into_string())
    }

    pub(super) fn restore_durable_aliases(&mut self) {
        for (key, value) in self.store.list_kv("tx-alias/") {
            let Some(id) = key
                .strip_prefix("tx-alias/")
                .and_then(|s| bs58::decode(s).into_vec().ok())
                .and_then(|bytes| BundleId::try_from(bytes).ok())
            else {
                continue;
            };
            let Ok(display) = BundleId::try_from(value) else {
                continue;
            };
            self.tx_alias.insert(id, display);
            self.tx.entry(display).or_default();
        }
    }

    pub(super) fn cleanup_finished_request_aliases(&mut self) {
        let removable: Vec<_> = self
            .tx_alias
            .iter()
            .filter(|(real, display)| {
                !self.outstanding_requests.contains_key(*real)
                    && !self
                        .pending_content
                        .iter()
                        .any(|item| item.display_id == **display)
                    && self.store.get_kv(&Self::durable_alias_key(real)).is_some()
            })
            .map(|(real, _)| *real)
            .collect();
        let mutations: Vec<_> = removable
            .iter()
            .map(|real| KvMutation::Remove {
                key: Self::durable_alias_key(real),
            })
            .collect();
        if !mutations.is_empty() && self.store.apply_kv_batch(&mutations).is_ok() {
            for real in removable {
                self.tx_alias.remove(&real);
            }
        }
    }

    pub(super) fn can_send_addressed(&mut self, peer: &PubKeyBytes) -> Result<bool> {
        if self.is_old_build()
            || self.session_is_proven(peer) && self.envelope_send_key(peer).is_some()
        {
            return Ok(true);
        }
        if self.awaits_identity_card(peer) {
            return Ok(false);
        }
        if !self.pq_sessions_enabled {
            return Ok(false);
        }
        Ok(self.kem_key_for(peer)?.is_some())
    }

    /// The deferred queue with one more addressed payload in it, not yet written, and the handle
    /// the caller knows that payload by until it has been sealed.
    pub(super) fn queue_addressed(
        &self,
        dst: PubKeyBytes,
        payload: &Payload,
        kind: PendingContentKind,
    ) -> Result<(Vec<PendingContent>, BundleId)> {
        let body = postcard::to_allocvec(payload)?;
        let queued = self
            .pending_content
            .iter()
            .filter(|item| !matches!(item.kind, PendingContentKind::Message));
        let (count, bytes) = queued.fold((0usize, 0usize), |(count, bytes), item| {
            (count + 1, bytes.saturating_add(item.body.len()))
        });
        if count >= MAX_PENDING_REQUESTS
            || bytes.saturating_add(body.len()) > MAX_PENDING_REQUEST_BYTES
        {
            return Err(Error::Other("deferred request capacity reached".into()));
        }
        let mut id = [0u8; 32];
        OsRng.fill_bytes(&mut id);
        let mut candidate = self.pending_content.clone();
        candidate.push(PendingContent {
            display_id: id,
            dst,
            content_type: String::new(),
            body,
            request_ack: false,
            private: false,
            kind,
        });
        Ok((candidate, id))
    }

    fn defer_addressed(
        &mut self,
        dst: PubKeyBytes,
        payload: &Payload,
        kind: PendingContentKind,
    ) -> Result<BundleId> {
        let (candidate, id) = self.queue_addressed(dst, payload, kind)?;
        self.persist_pending_content(&candidate)?;
        self.pending_content = candidate;
        self.tx.entry(id).or_default();
        self.ask_private_prekey(dst);
        Ok(id)
    }

    pub(super) fn defer_addressed_request(
        &mut self,
        dst: PubKeyBytes,
        payload: Payload,
        kind: RequestKind,
    ) -> Result<BundleId> {
        if !self.clock_anchored {
            return Err(Error::Other(
                "response-bearing request requires a real clock anchor".into(),
            ));
        }
        let expires_at_ms = self.deferred_expiry();
        self.defer_addressed(
            dst,
            &payload,
            PendingContentKind::Request {
                kind,
                expires_at_ms,
            },
        )
    }

    pub(super) fn deferred_expiry(&self) -> u64 {
        self.now_ms
            .saturating_add(BundleOpts::default().lifetime_ms as u64)
    }

    /// Send a one-way addressed payload, or hold it until the peer's ML-KEM key is known.
    pub(super) fn send_or_defer_addressed(
        &mut self,
        dst: PubKeyBytes,
        payload: &Payload,
        app: AppId,
    ) -> Result<(BundleId, Option<Bundle>)> {
        if !self.can_send_addressed(&dst)? {
            let kind = PendingContentKind::Control {
                app,
                expires_at_ms: self.deferred_expiry(),
            };
            return Ok((self.defer_addressed(dst, payload, kind)?, None));
        }
        let bundle = self.create_addressed(
            dst,
            payload,
            BundleOpts {
                app,
                created_at: self.now_ms,
                ..Default::default()
            },
        )?;
        self.ensure_delivery_within_limits(&bundle)?;
        Ok((bundle.id(), Some(bundle)))
    }

    /// Whether an incoming unsigned payload would open a classical session or call. A chat this
    /// node already holds a session for continues, however old the peer, and a peer known to have
    /// ML-KEM is not a classical one.
    pub(super) fn refuses_classical(
        &self,
        src: &PubKeyBytes,
        bundle: &Bundle,
        payload: &Payload,
    ) -> bool {
        let continuing = matches!(
            payload,
            Payload::SessionInit { .. } | Payload::SessionMessage { .. }
        ) && (self.sessions.contains_key(src) || self.pq_fallback(src).is_some());
        if continuing
            || self.is_old_build()
            || self.peer_supports_pq(src)
            || matches!(payload, Payload::Carrier { .. })
            || super::session_proven::provenance_exempt(payload)
        {
            return false;
        }
        matches!(payload, Payload::SessionInit { .. }) || bundle.open(&self.identity).is_ok()
    }

    /// Whether an unsigned payload from a pinned peer must be refused. A session start is held to
    /// the looser rule above; everything else from a pinned peer is signed or enveloped.
    pub(super) fn refuses_unsigned(&self, src: &PubKeyBytes, payload: &Payload) -> Result<bool> {
        let Some(pin) = self.identity_pin(src)? else {
            return Ok(false);
        };
        Ok(match payload {
            Payload::SessionInit { .. } | Payload::SessionInitPq { .. } => {
                self.must_sign_sessions(src, &pin)
            }
            Payload::Carrier { .. } => false,
            other => !super::session_proven::provenance_exempt(other),
        })
    }

    pub(super) fn report_outdated_peer(&mut self, peer: PubKeyBytes) {
        let _ =
            self.push_identity_event(identity::IdentityEvent::OutdatedPeer { routing_key: peer });
    }
}
