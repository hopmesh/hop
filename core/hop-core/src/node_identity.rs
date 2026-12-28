use super::*;
use crate::pq_identity::{self, ContactCode, MldsaPublicKey};
use crate::wire_pq::IdentityCard;

#[cfg(test)]
#[path = "node_identity_tests.rs"]
mod tests;

const MAX_REMOTE_PINS: usize = 1024;
const MAX_PENDING_CARDS: usize = 1024;
const MAX_IDENTITY_EVENTS: usize = 1024;
const MAX_ACCEPTED_SENDERS: usize = 4096;

/// Drop one entry when a full tracker is about to take a new peer, so abandoned waits cannot
/// hold every slot.
fn make_room(set: &mut HashSet<PubKeyBytes>, peer: &PubKeyBytes, cap: usize) {
    if set.len() >= cap && !set.contains(peer) {
        if let Some(old) = set.iter().next().copied() {
            set.remove(&old);
        }
    }
}
const CARD_DOMAIN: &[u8] = b"hop identity card v1";

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum IdentitySource {
    Code,
    FirstSeen,
}

/// A missing public key means a code was learned but its owner's card has not arrived.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct IdentityPin {
    pub commit: [u8; 32],
    pub source: IdentitySource,
    pub mldsa_pk: Option<Vec<u8>>,
    pub ek_hash: Option<[u8; 32]>,
    pub made_ms: u64,
    pub expires_ms: u64,
    pub pinned_ms: u64,
    /// Remotely triggered first-seen pins count against the remote admission limit.
    pub remote: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum IdentityEvent {
    Conflict {
        routing_key: PubKeyBytes,
        expected: [u8; 32],
        received: [u8; 32],
    },
    Moved {
        routing_key: PubKeyBytes,
        old_address: PubKeyBytes,
        new_address: PubKeyBytes,
    },
    OutdatedPeer {
        routing_key: PubKeyBytes,
    },
    RequestExpired {
        routing_key: PubKeyBytes,
        id: BundleId,
    },
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct IdentityEventItem {
    pub id: [u8; 32],
    pub event: IdentityEvent,
}

#[derive(Default)]
pub(super) struct IdentityState {
    pending: HashMap<PubKeyBytes, IdentityCard>,
    user_sends: HashSet<PubKeyBytes>,
    /// Peers that signed to us before we held their card. They pin us, so they refuse an
    /// unsigned answer: it waits for their card.
    awaiting_card: HashSet<PubKeyBytes>,
}

pub(crate) fn card_bytes(card: &IdentityCard) -> Result<Vec<u8>> {
    Ok(postcard::to_allocvec(&(
        CARD_DOMAIN,
        card.ed_pk,
        &card.mldsa_pk,
        card.ek_hash,
        card.made_ms,
        card.ttl_ms,
    ))?)
}

impl<S: Store> Node<S> {
    pub(super) fn identity_key(peer: &PubKeyBytes) -> String {
        format!("identity/{}", bs58::encode(peer).into_string())
    }

    fn identity_accepted_key(peer: &PubKeyBytes) -> String {
        format!("identity-accepted/{}", bs58::encode(peer).into_string())
    }

    pub(super) fn identity_session_key(peer: &PubKeyBytes) -> String {
        format!("identity-session/{}", bs58::encode(peer).into_string())
    }

    fn identity_event_key(id: &[u8; 32]) -> String {
        format!("identity-event/{}", bs58::encode(id).into_string())
    }

    fn identity_event_mutation(&self, event: &IdentityEvent) -> Result<KvMutation> {
        let value = postcard::to_allocvec(event)?;
        let id = *blake3::hash(&value).as_bytes();
        let key = Self::identity_event_key(&id);
        // A move is one per pin, so the pins already bound it, and a full inbox must not stop one.
        if !matches!(event, IdentityEvent::Moved { .. })
            && self.store.get_kv(&key).is_none()
            && self.store.list_kv("identity-event/").len() >= MAX_IDENTITY_EVENTS
        {
            return Err(Error::Other("identity event capacity reached".into()));
        }
        Ok(KvMutation::Put { key, value })
    }

    pub(super) fn push_identity_event(&mut self, event: IdentityEvent) -> Result<()> {
        let mutation = self.identity_event_mutation(&event)?;
        self.store
            .apply_kv_batch(&[mutation])
            .map_err(|e| Error::Other(format!("identity event persistence failed: {e}")))
    }

    /// Events remain available across restarts and polls until accepted by the host.
    pub fn poll_identity_events(&self) -> Result<Vec<IdentityEventItem>> {
        let mut events = Vec::new();
        for (key, value) in self.store.list_kv("identity-event/") {
            let id: [u8; 32] = bs58::decode(
                key.strip_prefix("identity-event/")
                    .ok_or(Error::InvalidKey)?,
            )
            .into_vec()
            .map_err(|_| Error::InvalidKey)?
            .try_into()
            .map_err(|_| Error::InvalidKey)?;
            if *blake3::hash(&value).as_bytes() != id {
                return Err(Error::InvalidKey);
            }
            events.push(IdentityEventItem {
                id,
                event: postcard::from_bytes(&value)?,
            });
        }
        events.sort_unstable_by_key(|item| item.id);
        Ok(events)
    }

    /// Remove an event only after the host has durably acted on it.
    pub fn accept_identity_event(&mut self, id: &[u8; 32]) -> Result<bool> {
        let key = Self::identity_event_key(id);
        if self.store.get_kv(&key).is_none() {
            return Ok(false);
        }
        self.store
            .apply_kv_batch(&[KvMutation::Remove { key }])
            .map_err(|e| Error::Other(format!("identity event acceptance failed: {e}")))?;
        Ok(true)
    }

    pub fn identity_pin(&self, peer: &PubKeyBytes) -> Result<Option<IdentityPin>> {
        self.store
            .get_kv(&Self::identity_key(peer))
            .map(|bytes| postcard::from_bytes(&bytes).map_err(Error::from))
            .transpose()
    }

    pub fn contact_code(&self) -> Result<String> {
        let public = pq_identity::public_key(&self.identity)?;
        Ok(ContactCode {
            routing_key: self.address(),
            commitment: pq_identity::commitment(&public),
        }
        .encode())
    }

    /// A code is explicit user authorization to replace a previously pinned commitment.
    pub fn learn_contact_code(&mut self, code: &str) -> Result<PubKeyBytes> {
        let code = ContactCode::decode(code)?;
        let peer = code.routing_key;
        let old = self.identity_pin(&peer)?;
        let mut pin = old
            .clone()
            .filter(|p| p.commit == code.commitment)
            .unwrap_or(IdentityPin {
                commit: code.commitment,
                source: IdentitySource::Code,
                mldsa_pk: None,
                ek_hash: None,
                made_ms: 0,
                expires_ms: 0,
                pinned_ms: self.now_ms,
                remote: false,
            });
        pin.source = IdentitySource::Code;
        pin.remote = false;
        let old_address = match old {
            None => Some(peer),
            Some(old) if old.commit != pin.commit => {
                Some(pq_identity::address(&peer, &old.commit)?)
            }
            Some(_) => None,
        };
        let mut mutations = vec![KvMutation::Put {
            key: Self::identity_key(&peer),
            value: postcard::to_allocvec(&pin)?,
        }];
        if let Some(old_address) = old_address {
            mutations.push(self.identity_event_mutation(&IdentityEvent::Moved {
                routing_key: peer,
                old_address,
                new_address: code.address()?,
            })?);
        }
        self.store
            .apply_kv_batch(&mutations)
            .map_err(|e| Error::Other(format!("identity persistence failed: {e}")))?;
        self.private_reach.identity.pending.remove(&peer);
        Ok(peer)
    }

    /// Resolve a known v2 address without changing the on-wire routing key.
    pub fn routing_for_address(&self, address: &PubKeyBytes) -> Option<PubKeyBytes> {
        self.store
            .list_kv("identity/")
            .into_iter()
            .find_map(|(key, value)| {
                let peer: PubKeyBytes = bs58::decode(key.strip_prefix("identity/")?)
                    .into_vec()
                    .ok()?
                    .try_into()
                    .ok()?;
                let pin: IdentityPin = postcard::from_bytes(&value).ok()?;
                (pq_identity::address(&peer, &pin.commit).ok()? == *address).then_some(peer)
            })
    }

    /// A marker is valid only for the current pinned identity and current session handshake.
    pub fn session_is_proven(&self, peer: &PubKeyBytes) -> bool {
        let Ok(Some(pin)) = self.identity_pin(peer) else {
            return false;
        };
        if pin.mldsa_pk.is_none() {
            return false;
        }
        let Some(handshake) = self.sessions.get(peer).and_then(|s| s.established_by) else {
            return false;
        };
        self.store
            .get_kv(&Self::identity_session_key(peer))
            .is_some_and(|value| {
                value.len() == 64 && value[..32] == pin.commit && value[32..] == handshake
            })
    }

    /// Commit this mutation atomically with the matching authenticated session state.
    pub fn proven_session_mutation(
        peer: &PubKeyBytes,
        commitment: &[u8; 32],
        handshake: &[u8; 32],
    ) -> KvMutation {
        KvMutation::Put {
            key: Self::identity_session_key(peer),
            value: [commitment.as_slice(), handshake.as_slice()].concat(),
        }
    }

    pub(super) fn kem_matches_identity(&self, peer: &PubKeyBytes, key: &[u8]) -> bool {
        match self.identity_pin(peer) {
            Ok(None) => true,
            Ok(Some(pin)) => {
                pin.mldsa_pk.is_some()
                    && self.now_ms <= pin.expires_ms
                    && pin.ek_hash == Some(*blake3::hash(key).as_bytes())
            }
            Err(_) => false,
        }
    }

    pub(super) fn identity_kem_with_time(&self, peer: &PubKeyBytes) -> Option<(&[u8], u64)> {
        let (key, made_ms) = self.directory.kem_prekey_with_time(peer, self.now_ms)?;
        self.kem_matches_identity(peer, key)
            .then_some((key, made_ms))
    }

    pub(super) fn identity_kem(&self, peer: &PubKeyBytes) -> Option<&[u8]> {
        let key = self.directory.kem_prekey(peer, self.now_ms)?;
        self.kem_matches_identity(peer, key).then_some(key)
    }

    pub(super) fn note_identity_user_send(&mut self, peer: PubKeyBytes) {
        make_room(&mut self.private_reach.identity.user_sends, &peer, 4096);
        self.private_reach.identity.user_sends.insert(peer);
    }

    /// The card a peer sent that nothing has yet given us reason to pin.
    pub(super) fn pending_identity_card(&self, peer: &PubKeyBytes) -> Option<&IdentityCard> {
        self.private_reach
            .identity
            .pending
            .get(peer)
            .filter(|card| card.made_ms.saturating_add(card.ttl_ms) >= self.now_ms)
    }

    fn identity_signed_key(peer: &PubKeyBytes) -> String {
        format!("identity-signed/{}", bs58::encode(peer).into_string())
    }

    /// Remember that this peer has signed to us with its ML-DSA key.
    pub(super) fn note_signed_peer(&mut self, peer: &PubKeyBytes) {
        if matches!(self.identity_pin(peer), Ok(None)) {
            if let Some(card) = self.pending_identity_card(peer).cloned() {
                if self.persist_identity_card(&card, true).is_ok() {
                    self.private_reach.identity.pending.remove(peer);
                }
            }
        }
        let key = Self::identity_signed_key(peer);
        if self.identity_pin(peer).ok().flatten().is_some() && self.store.get_kv(&key).is_none() {
            let _ = self.store.apply_kv_batch(&[KvMutation::Put {
                key,
                value: vec![1],
            }]);
        }
    }

    /// Whether something unsigned from this pinned peer is a downgrade. A scanned code binds at
    /// once. A card merely seen binds once its owner has signed to us: before that, a handshake or
    /// channel key it sealed without our card may still be on its way.
    pub(super) fn must_sign(&self, peer: &PubKeyBytes, pin: &IdentityPin) -> bool {
        pin.source == IdentitySource::Code
            || self
                .store
                .get_kv(&Self::identity_signed_key(peer))
                .is_some()
    }

    pub(super) fn holds_identity_card(&self, peer: &PubKeyBytes) -> Result<bool> {
        Ok(match self.identity_pin(peer)? {
            Some(pin) => pin.mldsa_pk.is_some(),
            None => self.pending_identity_card(peer).is_some(),
        })
    }

    /// The commitment to sign towards: the pinned one, else that of the card the peer sent.
    pub(super) fn recipient_commit(&self, peer: &PubKeyBytes) -> Result<[u8; 32]> {
        if let Some(pin) = self.identity_pin(peer)? {
            return match pin.mldsa_pk {
                Some(_) => Ok(pin.commit),
                None => Err(Error::Crypto("peer identity card unavailable")),
            };
        }
        let card = self.pending_identity_card(peer).ok_or(Error::InvalidKey)?;
        let key: MldsaPublicKey = card
            .mldsa_pk
            .as_slice()
            .try_into()
            .map_err(|_| Error::InvalidKey)?;
        Ok(pq_identity::commitment(&key))
    }

    pub(super) fn await_identity_card(&mut self, peer: PubKeyBytes) {
        make_room(
            &mut self.private_reach.identity.awaiting_card,
            &peer,
            MAX_PENDING_CARDS,
        );
        self.private_reach.identity.awaiting_card.insert(peer);
        self.ask_private_prekey(peer);
    }

    pub(super) fn awaits_identity_card(&self, peer: &PubKeyBytes) -> bool {
        self.private_reach.identity.awaiting_card.contains(peer)
    }

    /// Whether accepting an inbox item should record that we want this sender's card. A pinned
    /// peer needs no marker, and the table is bounded so strangers cannot grow it.
    pub(super) fn wants_acceptance_marker(&self, peer: &PubKeyBytes) -> bool {
        matches!(self.identity_pin(peer), Ok(None))
            && self.store.list_kv("identity-accepted/").len() < MAX_ACCEPTED_SENDERS
    }

    pub(super) fn identity_acceptance_mutation(peer: &PubKeyBytes) -> KvMutation {
        KvMutation::Put {
            key: Self::identity_accepted_key(peer),
            value: vec![1],
        }
    }

    pub(super) fn pin_pending_after_acceptance(&mut self, peer: &PubKeyBytes) {
        if let Some(card) = self.private_reach.identity.pending.get(peer).cloned() {
            if card.made_ms.saturating_add(card.ttl_ms) < self.now_ms {
                self.private_reach.identity.pending.remove(peer);
            } else if self.persist_identity_card(&card, true).is_ok() {
                self.private_reach.identity.pending.remove(peer);
                self.flush_pending_content();
                self.rotate_ready_pq_channels();
            }
        }
    }

    pub(super) fn make_identity_card(&self, ek: &[u8]) -> Result<IdentityCard> {
        let public = pq_identity::public_key(&self.identity)?;
        let mut card = IdentityCard {
            ed_pk: self.address(),
            mldsa_pk: public.to_vec(),
            ek_hash: *blake3::hash(ek).as_bytes(),
            made_ms: self.now_ms,
            ttl_ms: PREKEY_TTL_MS as u64,
            ed_sig: Vec::new(),
            mldsa_sig: Vec::new(),
        };
        let sig = pq_identity::sign(&self.identity, &card_bytes(&card)?)?;
        card.ed_sig = sig.ed25519.to_vec();
        card.mldsa_sig = sig.mldsa.to_vec();
        Ok(card)
    }

    /// Validate before ingesting either advert so a conflicting card cannot change the directory.
    pub(super) fn check_identity_card(
        &mut self,
        peer: &PubKeyBytes,
        card: &IdentityCard,
        ek: &[u8],
    ) -> Result<()> {
        let public: MldsaPublicKey = card
            .mldsa_pk
            .as_slice()
            .try_into()
            .map_err(|_| Error::InvalidKey)?;
        let signature = pq_identity::HybridSignature {
            ed25519: card
                .ed_sig
                .as_slice()
                .try_into()
                .map_err(|_| Error::InvalidKey)?,
            mldsa: card
                .mldsa_sig
                .as_slice()
                .try_into()
                .map_err(|_| Error::InvalidKey)?,
        };
        if card.ed_pk != *peer
            || card.ek_hash != *blake3::hash(ek).as_bytes()
            || card.made_ms
                > self
                    .now_ms
                    .saturating_add(crate::discover::MAX_ADVERT_FUTURE_SKEW_MS)
            || self.now_ms > card.made_ms.saturating_add(card.ttl_ms)
            || card.ttl_ms == 0
            || card.ttl_ms > PREKEY_TTL_MS as u64
            || !pq_identity::verify_hybrid(peer, &public, &card_bytes(card)?, &signature)
        {
            return Err(Error::InvalidKey);
        }
        let commit = pq_identity::commitment(&public);
        if let Some(pin) = self.identity_pin(peer)? {
            if pin.commit != commit {
                self.push_identity_event(IdentityEvent::Conflict {
                    routing_key: *peer,
                    expected: pin.commit,
                    received: commit,
                })?;
                return Err(Error::InvalidKey);
            }
            if pin.mldsa_pk.is_some()
                && (card.made_ms < pin.made_ms
                    || (card.made_ms == pin.made_ms && pin.ek_hash != Some(card.ek_hash)))
            {
                return Err(Error::InvalidKey);
            }
        }
        Ok(())
    }

    fn persist_identity_card(&mut self, card: &IdentityCard, remote: bool) -> Result<()> {
        let peer = card.ed_pk;
        let public: MldsaPublicKey = card
            .mldsa_pk
            .as_slice()
            .try_into()
            .map_err(|_| Error::InvalidKey)?;
        let commit = pq_identity::commitment(&public);
        let existing = self.identity_pin(&peer)?;
        if existing.as_ref().is_some_and(|pin| pin.commit != commit) {
            return Err(Error::InvalidKey);
        }
        if existing.is_none() && remote {
            let count = self
                .store
                .list_kv("identity/")
                .into_iter()
                .filter(|(_, value)| {
                    postcard::from_bytes::<IdentityPin>(value)
                        .is_ok_and(|pin| pin.source == IdentitySource::FirstSeen && pin.remote)
                })
                .take(MAX_REMOTE_PINS)
                .count();
            if count >= MAX_REMOTE_PINS {
                return Err(Error::Other("remote identity pin capacity reached".into()));
            }
        }
        let pin = IdentityPin {
            commit,
            source: existing
                .as_ref()
                .map_or(IdentitySource::FirstSeen, |pin| pin.source),
            mldsa_pk: Some(card.mldsa_pk.clone()),
            ek_hash: Some(card.ek_hash),
            made_ms: card.made_ms,
            expires_ms: card.made_ms.saturating_add(card.ttl_ms),
            pinned_ms: existing.as_ref().map_or(self.now_ms, |pin| pin.pinned_ms),
            remote: existing.as_ref().map_or(remote, |pin| pin.remote && remote),
        };
        let mut mutations = vec![KvMutation::Put {
            key: Self::identity_key(&peer),
            value: postcard::to_allocvec(&pin)?,
        }];
        if existing.is_none() {
            mutations.push(self.identity_event_mutation(&IdentityEvent::Moved {
                routing_key: peer,
                old_address: peer,
                new_address: pq_identity::address(&peer, &pin.commit)?,
            })?);
        }
        self.store
            .apply_kv_batch(&mutations)
            .map_err(|e| Error::Other(format!("identity persistence failed: {e}")))?;
        self.private_reach.identity.awaiting_card.remove(&peer);
        Ok(())
    }

    pub(super) fn admit_identity_card(
        &mut self,
        card: IdentityCard,
        was_asked: bool,
    ) -> Result<()> {
        let peer = card.ed_pk;
        let user_send = self.private_reach.identity.user_sends.contains(&peer);
        let allowed = self.identity_pin(&peer)?.is_some()
            || was_asked
            || self
                .store
                .get_kv(&Self::identity_accepted_key(&peer))
                .is_some();
        if allowed {
            self.persist_identity_card(&card, !user_send)?;
            self.private_reach.identity.user_sends.remove(&peer);
            self.private_reach.identity.pending.remove(&peer);
        } else {
            let now = self.now_ms;
            let pending = &mut self.private_reach.identity.pending;
            if pending.len() >= MAX_PENDING_CARDS {
                pending.retain(|_, held| held.made_ms.saturating_add(held.ttl_ms) >= now);
            }
            if pending.len() < MAX_PENDING_CARDS || pending.contains_key(&peer) {
                pending.insert(peer, card);
            }
        }
        Ok(())
    }
}
