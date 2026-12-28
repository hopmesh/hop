//! Hybrid Ed25519 and ML-DSA-65 identity primitives.
//!
//! The routing key remains the Ed25519 public key. The v2 address is a separate
//! commitment and must not be substituted into a legacy routing field.

use crate::crypto::{verify, Identity, PubKeyBytes};
use crate::error::{Error, Result};
use ed25519_dalek::VerifyingKey;
use libcrux_ml_dsa::ml_dsa_65::{
    self, MLDSA65Signature, MLDSA65SigningKey, MLDSA65VerificationKey,
};
use rand_core::{OsRng, RngCore};
use zeroize::{Zeroize, Zeroizing};

pub const MLDSA_PUBLIC_KEY_SIZE: usize = 1952;
pub const MLDSA_SIGNATURE_SIZE: usize = 3309;
pub type MldsaPublicKey = [u8; MLDSA_PUBLIC_KEY_SIZE];
pub type MldsaSignature = [u8; MLDSA_SIGNATURE_SIZE];

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct HybridSignature {
    pub ed25519: [u8; 64],
    pub mldsa: MldsaSignature,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ContactCode {
    pub routing_key: PubKeyBytes,
    pub commitment: [u8; 32],
}

/// Clear the library-owned expanded signing key, including on unwind.
struct WipedSigningKey(MLDSA65SigningKey);
impl Drop for WipedSigningKey {
    fn drop(&mut self) {
        self.0.as_mut_slice().zeroize();
    }
}

fn key_pair(identity: &Identity) -> (WipedSigningKey, MldsaPublicKey) {
    let seed = Zeroizing::new(identity.to_secret_bytes());
    let derived = Zeroizing::new(blake3::derive_key(
        "hop identity ml-dsa-65 v1",
        seed.as_ref(),
    ));
    let pair = ml_dsa_65::generate_key_pair(*derived);
    (
        WipedSigningKey(pair.signing_key),
        *pair.verification_key.as_ref(),
    )
}

// libcrux signing uses more stack than common mobile worker threads provide.
#[cfg(all(not(target_arch = "wasm32"), not(target_os = "espidf")))]
const SIGNING_STACK: usize = 1024 * 1024;
// An ESP32 allocates thread stacks from its heap. Signing used 136 KiB on a Mac; the figure on a
// real chip is not measured.
#[cfg(target_os = "espidf")]
const SIGNING_STACK: usize = 160 * 1024;

#[cfg(not(target_arch = "wasm32"))]
fn with_signing_stack<T: Send>(f: impl FnOnce() -> T + Send) -> Result<T> {
    std::thread::scope(|scope| {
        let handle = std::thread::Builder::new()
            .stack_size(SIGNING_STACK)
            .spawn_scoped(scope, f)
            .map_err(|_| Error::Crypto("unable to start ML-DSA worker"))?;
        handle
            .join()
            .map_err(|_| Error::Crypto("ML-DSA worker panicked"))
    })
}

#[cfg(target_arch = "wasm32")]
fn with_signing_stack<T>(f: impl FnOnce() -> T) -> Result<T> {
    Ok(f())
}

pub fn public_key(identity: &Identity) -> Result<MldsaPublicKey> {
    with_signing_stack(|| key_pair(identity).1)
}

pub fn commitment(public_key: &MldsaPublicKey) -> [u8; 32] {
    blake3::derive_key("hop identity key v2", public_key)
}

/// The smallest one-byte counter producing a value that is not an Ed25519 point.
pub fn address(routing_key: &PubKeyBytes, commitment: &[u8; 32]) -> Result<PubKeyBytes> {
    let mut input = [0u8; 65];
    input[..32].copy_from_slice(routing_key);
    input[32..64].copy_from_slice(commitment);
    for counter in 0..=u8::MAX {
        input[64] = counter;
        let address = blake3::derive_key("hop address v2", &input);
        if VerifyingKey::from_bytes(&address).is_err() {
            return Ok(address);
        }
    }
    Err(Error::Crypto("no v2 address counter"))
}

impl ContactCode {
    pub fn address(&self) -> Result<PubKeyBytes> {
        address(&self.routing_key, &self.commitment)
    }

    pub fn encode(&self) -> String {
        let mut data = [0u8; 69];
        data[0] = 2;
        data[1..33].copy_from_slice(&self.routing_key);
        data[33..65].copy_from_slice(&self.commitment);
        let hash = blake3::hash(&data[..65]);
        data[65..].copy_from_slice(&hash.as_bytes()[..4]);
        format!("hop2:{}", bs58::encode(data).into_string())
    }

    pub fn decode(code: &str) -> Result<Self> {
        let encoded = code.strip_prefix("hop2:").ok_or(Error::InvalidKey)?;
        // The encoding of 69 bytes is at most 95 base58 digits.
        if encoded.len() > 95 {
            return Err(Error::InvalidKey);
        }
        let bytes = bs58::decode(encoded)
            .into_vec()
            .map_err(|_| Error::InvalidKey)?;
        if bytes.len() != 69
            || bytes[0] != 2
            || blake3::hash(&bytes[..65]).as_bytes()[..4] != bytes[65..]
        {
            return Err(Error::InvalidKey);
        }
        let routing_key = bytes[1..33].try_into().map_err(|_| Error::InvalidKey)?;
        VerifyingKey::from_bytes(&routing_key).map_err(|_| Error::InvalidKey)?;
        Ok(Self {
            routing_key,
            commitment: bytes[33..65].try_into().map_err(|_| Error::InvalidKey)?,
        })
    }
}

pub fn sign(identity: &Identity, message: &[u8]) -> Result<HybridSignature> {
    with_signing_stack(|| {
        let (key, _) = key_pair(identity);
        let mut randomness = Zeroizing::new([0u8; 32]);
        OsRng.fill_bytes(randomness.as_mut());
        let signature = ml_dsa_65::sign(&key.0, message, b"", *randomness)
            .map_err(|_| Error::Crypto("ML-DSA signing failed"))?;
        Ok(HybridSignature {
            ed25519: identity.sign(message),
            mldsa: *signature.as_ref(),
        })
    })?
}

pub fn verify_hybrid(
    routing_key: &PubKeyBytes,
    public_key: &MldsaPublicKey,
    message: &[u8],
    signature: &HybridSignature,
) -> bool {
    if !verify(routing_key, message, &signature.ed25519) {
        return false;
    }
    with_signing_stack(|| {
        ml_dsa_65::verify(
            &MLDSA65VerificationKey::new(*public_key),
            message,
            b"",
            &MLDSA65Signature::new(signature.mldsa),
        )
        .is_ok()
    })
    .unwrap_or(false)
}
