//! Hybrid sealing for addressed payloads.
use super::*;
use crate::pq;

impl<S: Store> Node<S> {
    pub(super) fn hps_pq_rotation_key(path: &str) -> String {
        format!("hps/pq-rotation/{path}")
    }

    pub(super) fn maybe_rotate_pq_channel(&mut self, path: &str) -> Result<()> {
        if !self.pq_sessions_enabled
            || self
                .store
                .get_kv(&Self::hps_pq_rotation_key(path))
                .is_some()
            || !self
                .services
                .get(path)
                .is_some_and(|config| config.kind == hps::ServiceKind::Channel)
        {
            return Ok(());
        }
        let mut members = self.hps_members.get(path).cloned().unwrap_or_default();
        if let Some(reach) = self.hps_reach.get(path) {
            members.extend(reach.iter().copied());
        }
        members.remove(&self.address());
        if members.is_empty()
            || members
                .iter()
                .any(|member| self.directory.kem_prekey(member, self.now_ms).is_none())
        {
            return Ok(());
        }
        self.hps_rekey_inner(path, None, &[], true)?;
        Ok(())
    }

    pub(super) fn rotate_ready_pq_channels(&mut self) {
        if !self.pq_sessions_enabled {
            return;
        }
        let paths: Vec<String> = self.services.keys().cloned().collect();
        for path in paths {
            let _ = self.maybe_rotate_pq_channel(&path);
        }
    }

    pub(super) fn create_addressed(
        &mut self,
        to: PubKeyBytes,
        payload: &Payload,
        opts: BundleOpts,
    ) -> Result<Bundle> {
        if self.pq_sessions_enabled {
            if let Some(key) = self.kem_key_for(&to)? {
                return Bundle::create_hybrid(
                    &self.identity,
                    Destination::Device(to),
                    &to,
                    &key,
                    payload,
                    opts,
                );
            }
        }
        if self.peer_supports_pq(&to) {
            return Err(Error::Other("hybrid peer key unavailable".into()));
        }
        Bundle::create(&self.identity, Destination::Device(to), &to, payload, opts)
    }

    pub(super) fn open_addressed(&self, bundle: &Bundle) -> Result<Payload> {
        if let Some(found) = self.envelope_match(bundle) {
            return self.open_enveloped(bundle, &found);
        }
        // Classical first: it costs one Diffie-Hellman, and a traditional seal would otherwise pay
        // for a decapsulation per retained KEM prekey.
        let classical = bundle.open(&self.identity);
        if classical.is_err() && bundle.inner.payload.ciphertext.len() >= pq::CIPHERTEXT_SIZE + 16 {
            let hybrid = self
                .find_kem_prekey(|key| pq::open(&self.identity, key, &bundle.inner.payload).ok());
            if let Some(plaintext) = hybrid {
                return Ok(postcard::from_bytes(&plaintext)?);
            }
        }
        classical
    }
}
