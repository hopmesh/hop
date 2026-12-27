//! Hybrid sealing for addressed payloads.
use super::*;
use crate::pq;

impl<S: Store> Node<S> {
    pub(super) fn hps_pq_rotation_key(path: &str) -> String {
        format!("hps/pq-rotation/{path}")
    }

    pub(super) fn maybe_rotate_pq_channel(&mut self, path: &str) -> Result<()> {
        if self
            .store
            .get_kv(&Self::hps_pq_rotation_key(path))
            .is_some()
        {
            self.retry_pq_channel_rotation(path)?;
            return Ok(());
        }
        if !self.pq_sessions_enabled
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
                .any(|member| self.identity_kem(member).is_none())
        {
            return Ok(());
        }
        self.hps_rekey_inner(path, None, &[], true)?;
        Ok(())
    }

    pub(super) fn retry_pq_channel_rotation(&mut self, path: &str) -> Result<Vec<BundleId>> {
        let key = Self::hps_pq_rotation_key(path);
        let Some(bytes) = self.store.get_kv(&key) else {
            return Ok(Vec::new());
        };
        if bytes == [1] {
            return Ok(Vec::new());
        }
        let members: Vec<PubKeyBytes> = postcard::from_bytes(&bytes)?;
        let cfg = self
            .services
            .get(path)
            .cloned()
            .ok_or_else(|| Error::Other("pending channel rotation has no service".into()))?;
        let mut pending = Vec::new();
        let mut ids = Vec::new();
        for member in members {
            let payload = Payload::HpsRekey {
                old_path: path.to_string(),
                new_path: path.to_string(),
                epoch: cfg.epoch,
                content_key: cfg.content_key,
                service_pubkey: cfg.service_pubkey(),
                proof: self.hps_proof(path, &self.address()),
            };
            match self.send_to_host(member, payload) {
                Ok(id) => ids.push(id),
                Err(_) => pending.push(member),
            }
        }
        let value = if pending.is_empty() {
            vec![1]
        } else {
            postcard::to_allocvec(&pending)?
        };
        self.store
            .put_kv_critical(&key, value)
            .map_err(|e| Error::Other(format!("recording a channel rotation failed: {e}")))?;
        Ok(ids)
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
        let session_key = if self.session_is_proven(&to) {
            self.envelope_send_key(&to)
        } else {
            None
        };
        // Sign for any peer whose card we hold, pinned or not: they may have pinned us first, and
        // would refuse an unsigned answer.
        let needs_proof = self.holds_identity_card(&to)?
            && !super::session_proven::provenance_exempt(payload)
            && (session_key.is_none() || super::session_proven::is_service_grant(payload));
        let protected = if needs_proof {
            Some(self.wrap_proven(&to, payload.clone(), opts.created_at, opts.lifetime_ms)?)
        } else {
            None
        };
        let payload = protected.as_ref().unwrap_or(payload);
        if let Some(key) = session_key {
            return Bundle::create_addressed_enveloped(
                &self.identity,
                Destination::Device(to),
                &key,
                payload,
                opts,
            );
        }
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
            self.ask_private_prekey(to);
            return Err(Error::Other("hybrid peer key unavailable".into()));
        }
        if super::session_proven::provenance_exempt(payload)
            || self.is_old_build()
            || (matches!(payload, Payload::SessionMessage { .. })
                && self.sessions.contains_key(&to))
        {
            return Bundle::create(&self.identity, Destination::Device(to), &to, payload, opts);
        }
        self.ask_private_prekey(to);
        Err(Error::Other("hybrid peer key unavailable".into()))
    }

    /// Open an addressed bundle through the same identity admission policy as normal delivery.
    /// The returned sender is the authenticated routing key.
    pub fn admit_addressed(&mut self, bundle: &Bundle) -> Result<(PubKeyBytes, Payload)> {
        let (payload, _, _) = self.admit_addressed_inner(bundle)?;
        Ok((bundle.inner.src, payload?))
    }

    pub(super) fn admit_addressed_inner(
        &mut self,
        bundle: &Bundle,
    ) -> Result<(Result<Payload>, bool, Option<Vec<u8>>)> {
        bundle.verify()?;
        if bundle.is_private() || !is_for(bundle, &self.address()) {
            return Err(Error::InvalidKey);
        }
        let session_opened = self.open_addressed_session(bundle);
        let enveloped = session_opened.is_some();
        let (opened, proven, service_key) = match session_opened
            .map(Ok)
            .unwrap_or_else(|| self.open_addressed(bundle))
        {
            Ok(Payload::Proven { signer, sig, inner }) => {
                match self.open_proven(&bundle.inner.src, bundle, signer, sig, inner) {
                    Ok((payload, service_key, proven)) => {
                        if !proven {
                            self.await_identity_card(bundle.inner.src);
                        }
                        (Ok(payload), proven, service_key)
                    }
                    Err(error) => {
                        self.ask_private_prekey(bundle.inner.src);
                        return Err(error);
                    }
                }
            }
            other => (other, false, None),
        };
        if proven {
            self.note_signed_peer(&bundle.inner.src);
        }
        if let Ok(payload) = &opened {
            if matches!(payload, Payload::PeerMessage { .. }) {
                return Err(Error::Crypto("bare peer message refused"));
            }
            let old_ratchet = matches!(payload, Payload::SessionMessage { .. })
                && (self.pq_fallback(&bundle.inner.src).is_some()
                    || self.sessions.contains_key(&bundle.inner.src));
            if !enveloped && !proven && self.refuses_classical(&bundle.inner.src, bundle, payload) {
                self.tell_private_prekey(bundle.inner.src);
                self.report_outdated_peer(bundle.inner.src);
                return Err(Error::Crypto("classical peer refused"));
            }
            if !proven
                && !enveloped
                && !old_ratchet
                && self
                    .refuses_unsigned(&bundle.inner.src, payload)
                    .unwrap_or(true)
            {
                self.tell_private_prekey(bundle.inner.src);
                return Err(Error::Crypto("unsigned pinned peer refused"));
            }
        }
        Ok((opened, proven, service_key))
    }

    /// An authenticated addressed session envelope, if this bundle is one.
    pub(super) fn open_addressed_session(&self, bundle: &Bundle) -> Option<Payload> {
        if bundle.is_private()
            || !is_for(bundle, &self.address())
            || !self.session_is_proven(&bundle.inner.src)
        {
            return None;
        }
        let key = self.envelope_current_key(&bundle.inner.src)?;
        let aad = crate::wire_pq::addressed_aad(
            &bundle.inner.app,
            &bundle.inner.dst,
            bundle.inner.created_at,
            bundle.inner.lifetime_ms,
            &bundle.inner.flags,
            bundle.inner.priority,
        )
        .ok()?;
        let plaintext =
            pq::open_addressed(&key, &bundle.inner.src, &aad, &bundle.inner.payload).ok()?;
        postcard::from_bytes(&plaintext).ok()
    }

    pub(super) fn open_addressed(&self, bundle: &Bundle) -> Result<Payload> {
        if let Some(payload) = self.open_addressed_session(bundle) {
            return Ok(payload);
        }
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
