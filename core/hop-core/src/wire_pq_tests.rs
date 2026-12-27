use super::*;
use crate::bundle::Payload;
use crate::crypto::Identity;
use crate::discover::{Advert, AdvertKind};
use crate::session::{Header, RatchetMessage};
use crate::wire_emit::Wire;

#[test]
fn committed_pq_corpus_matches_wire_types() {
    let actual =
        serde_json::to_string_pretty(&crate::bundle::wire_vectors::pq_corpus()).unwrap() + "\n";
    assert_eq!(actual, include_str!("../vectors/pq-v1.json"));
}

#[test]
fn pq_records_round_trip() {
    let records = [
        LinkPq::Offer {
            ek: vec![3; crate::pq::PUBLIC_KEY_SIZE],
            salt: [4; 32],
        },
        LinkPq::Accept {
            ct: vec![5; crate::pq::CIPHERTEXT_SIZE],
            salt: [6; 32],
        },
        LinkPq::Done,
    ];
    for record in records {
        let bytes = postcard::to_allocvec(&Wire::LinkPq(record.clone())).unwrap();
        match postcard::from_bytes::<Wire>(&bytes).unwrap() {
            Wire::LinkPq(decoded) => assert_eq!(decoded, record),
            _ => panic!("wrong record"),
        }
    }
    let payload = Payload::SessionInitPq {
        ek_pub: [1; 32],
        spk_pub: [2; 32],
        opk_id: Some(3),
        kem_id: [4; 8],
        kem_ct: vec![5; crate::pq::CIPHERTEXT_SIZE],
        msg: RatchetMessage {
            header: Header {
                dh: [6; 32],
                pn: 7,
                n: 8,
            },
            ciphertext: vec![9],
        },
    };
    let bytes = postcard::to_allocvec(&payload).unwrap();
    assert_eq!(postcard::from_bytes::<Payload>(&bytes).unwrap(), payload);
}

#[test]
fn kem_advert_is_signed_and_rejects_wrong_lengths() {
    let identity = Identity::from_secret_bytes(&[42; 32]);
    for length in [
        0,
        crate::pq::PUBLIC_KEY_SIZE - 1,
        crate::pq::PUBLIC_KEY_SIZE + 1,
    ] {
        assert!(Advert::publish(
            &identity,
            AdvertKind::KemPreKey {
                ek: vec![1; length]
            },
            1,
            1000,
            1
        )
        .is_err());
    }
    let mut advert = Advert::publish(
        &identity,
        AdvertKind::KemPreKey {
            ek: vec![1; crate::pq::PUBLIC_KEY_SIZE],
        },
        1,
        1000,
        1,
    )
    .unwrap();
    assert_eq!(advert.topic(), "_keys");
    let bytes = postcard::to_allocvec(&advert).unwrap();
    let decoded: Advert = postcard::from_bytes(&bytes).unwrap();
    assert_eq!(decoded, advert);
    assert!(decoded.verify().is_ok());
    if let AdvertKind::KemPreKey { ek } = &mut advert.body.kind {
        ek[0] ^= 1;
    }
    advert.id = *blake3::hash(&postcard::to_allocvec(&advert.body).unwrap()).as_bytes();
    assert!(advert.verify().is_err());
}
