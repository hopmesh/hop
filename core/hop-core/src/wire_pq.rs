//! Versioned wire records for the hybrid link upgrade.

use serde::{Deserialize, Serialize};

/// Version of the separately frozen post-quantum wire corpus.
pub const PQ_WIRE_VERSION: u8 = 1;

/// Records exchanged after the classical link handshake.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum LinkPq {
    Offer { ek: Vec<u8>, salt: [u8; 32] },
    Accept { ct: Vec<u8>, salt: [u8; 32] },
    Done,
}

#[cfg(test)]
#[path = "wire_pq_tests.rs"]
mod tests;
