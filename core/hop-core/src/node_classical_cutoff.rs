use super::*;
use rand_core::{OsRng, RngCore};

const PENDING_MAGIC: &[u8] = b"hop-pending-v2\0";
const MAX_PENDING_REQUESTS: usize = 1024;
const MAX_PENDING_REQUEST_BYTES: usize = 8 * 1024 * 1024;

#[cfg(test)]
#[path = "node_classical_cutoff_tests.rs"]
mod tests;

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
        if self.session_is_proven(peer) && self.envelope_send_key(peer).is_some() {
            return Ok(true);
        }
        if !self.pq_sessions_enabled {
            return Ok(false);
        }
        Ok(self.kem_key_for(peer)?.is_some())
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
        let body = postcard::to_allocvec(&payload)?;
        let pending_count = self
            .pending_content
            .iter()
            .filter(|item| matches!(item.kind, PendingContentKind::Request { .. }))
            .count();
        let pending_bytes: usize = self
            .pending_content
            .iter()
            .filter(|item| matches!(item.kind, PendingContentKind::Request { .. }))
            .map(|item| item.body.len())
            .sum();
        if pending_count >= MAX_PENDING_REQUESTS
            || pending_bytes.saturating_add(body.len()) > MAX_PENDING_REQUEST_BYTES
        {
            return Err(Error::Other("deferred request capacity reached".into()));
        }
        let mut id = [0u8; 32];
        OsRng.fill_bytes(&mut id);
        let pending = PendingContent {
            display_id: id,
            dst,
            content_type: String::new(),
            body,
            request_ack: false,
            private: false,
            kind: PendingContentKind::Request {
                kind,
                expires_at_ms: self
                    .now_ms
                    .saturating_add(BundleOpts::default().lifetime_ms as u64),
            },
        };
        let mut candidate = self.pending_content.clone();
        candidate.push(pending);
        self.persist_pending_content(&candidate)?;
        self.pending_content = candidate;
        self.tx.entry(id).or_default();
        self.ask_private_prekey(dst);
        Ok(id)
    }

    pub(super) fn report_outdated_peer(&mut self, peer: PubKeyBytes) {
        let _ =
            self.push_identity_event(identity::IdentityEvent::OutdatedPeer { routing_key: peer });
    }
}
