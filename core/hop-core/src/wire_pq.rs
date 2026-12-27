//! Version of the post-quantum wire additions: the KEM advert and the hybrid session payload.

/// Version of the separately frozen post-quantum wire corpus.
pub const PQ_WIRE_VERSION: u8 = 2;

/// Both signatures authenticate the same domain-separated message.
#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct HybridSignature {
    pub ed25519: Vec<u8>,
    pub mldsa: Vec<u8>,
}

/// Identity material exchanged privately as the third hop.prekey argument.
#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct IdentityCard {
    pub ed_pk: [u8; 32],
    pub mldsa_pk: Vec<u8>,
    pub ek_hash: [u8; 32],
    pub made_ms: u64,
    pub ttl_ms: u64,
    pub ed_sig: Vec<u8>,
    pub mldsa_sig: Vec<u8>,
}

#[cfg(test)]
#[path = "wire_pq_tests.rs"]
mod tests;
