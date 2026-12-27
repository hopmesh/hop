//! Version of the post-quantum wire additions: the KEM advert and the hybrid session payload.

/// Version of the separately frozen post-quantum wire corpus.
pub const PQ_WIRE_VERSION: u8 = 1;

#[cfg(test)]
#[path = "wire_pq_tests.rs"]
mod tests;
