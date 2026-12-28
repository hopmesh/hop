use super::*;

impl<S: Store> Node<S> {
    pub(super) fn hps_service_pq_key(path: &str) -> String {
        format!("hps/service-pq/{path}")
    }

    pub(super) fn hps_service_pq_public(
        &self,
        path: &str,
        signing_key: &PubKeyBytes,
    ) -> Result<Option<Vec<u8>>> {
        let Some(bytes) = self.store.get_kv(&Self::hps_service_pq_key(path)) else {
            return Ok(None);
        };
        let (ed, public): (PubKeyBytes, Vec<u8>) = postcard::from_bytes(&bytes)?;
        if &ed != signing_key || public.len() != crate::pq_identity::MLDSA_PUBLIC_KEY_SIZE {
            return Err(Error::InvalidKey);
        }
        Ok(Some(public))
    }

    /// Keep a service's PQ identity in the same transaction as its subscription.
    pub(super) fn hps_service_pq_mutations(
        &self,
        old_path: &str,
        new_path: &str,
        service_key: Option<PubKeyBytes>,
        public: Option<Vec<u8>>,
    ) -> Result<Vec<KvMutation>> {
        let old_key = Self::hps_service_pq_key(old_path);
        let new_key = Self::hps_service_pq_key(new_path);
        let existing = self
            .store
            .get_kv(&old_key)
            .map(|bytes| postcard::from_bytes::<(PubKeyBytes, Vec<u8>)>(&bytes))
            .transpose()?;
        let next = match (service_key, public, existing) {
            (Some(ed), Some(public), Some((old_ed, old_public)))
                if old_ed == ed && old_public != public =>
            {
                return Err(Error::InvalidKey)
            }
            (Some(ed), Some(public), _)
                if public.len() == crate::pq_identity::MLDSA_PUBLIC_KEY_SIZE =>
            {
                Some((ed, public))
            }
            (Some(ed), None, Some((old_ed, old_public))) if old_ed == ed => Some((ed, old_public)),
            (None, None, _) | (Some(_), None, _) => None,
            _ => return Err(Error::InvalidKey),
        };
        let mut mutations = Vec::new();
        if old_path != new_path {
            mutations.push(KvMutation::Remove { key: old_key });
        }
        if let Some(value) = next {
            mutations.push(KvMutation::Put {
                key: new_key,
                value: postcard::to_allocvec(&value)?,
            });
        } else {
            mutations.push(KvMutation::Remove { key: new_key });
        }
        Ok(mutations)
    }
}
