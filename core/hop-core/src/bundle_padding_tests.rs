use super::*;
use crate::link::{BearerEvent, LinkHandshake, Role};
use crate::node::Node;
use crate::wire_emit::{encode_link_auth, LinkPacket, Wire, MAX_RECORD_PLAINTEXT, STREAM_CHUNK};

fn message(size: usize) -> Payload {
    Payload::PeerMessage {
        content_type: "text/plain".into(),
        body: vec![42; size],
    }
}

#[test]
fn padding_buckets_cover_boundaries() {
    for (n, expected) in [
        (0, 256),
        (256, 256),
        (257, 512),
        (4096, 4096),
        (4097, 4352),
        (49153, 51200),
        (983040, 983040),
        (983041, 983041),
    ] {
        assert_eq!(padded_len(n), expected, "{n}");
    }
}

#[test]
fn both_bundle_types_bucket_and_open() {
    let sender = Identity::generate();
    let recipient = Identity::generate();
    let address = recipient.address();
    let prekey = recipient.generate_prekey();
    let mut lengths = [Vec::new(), Vec::new()];
    for size in [1, 60] {
        let payload = message(size);
        let bundles = [
            Bundle::create(
                &sender,
                Destination::Broadcast,
                &address,
                &payload,
                BundleOpts::default(),
            )
            .unwrap(),
            Bundle::create_private(
                &address,
                &prekey.public,
                &payload,
                None,
                BundleOpts::default(),
            )
            .unwrap(),
        ];
        for (i, bundle) in bundles.iter().enumerate() {
            lengths[i].push(bundle.inner.payload.ciphertext.len());
            bundle.verify().unwrap();
            assert_eq!(bundle.open(&recipient).unwrap(), payload);
        }
    }
    assert_eq!(lengths[0][0], lengths[0][1]);
    assert_eq!(lengths[1][0], lengths[1][1]);
}

#[test]
fn trailing_bytes_do_not_require_canonical_padding() {
    let sender = Identity::generate();
    let recipient = Identity::generate();
    let payload = message(1);
    let mut bundle = Bundle::create(
        &sender,
        Destination::Broadcast,
        &recipient.address(),
        &payload,
        BundleOpts::default(),
    )
    .unwrap();
    let mut encoded = postcard::to_allocvec(&payload).unwrap();
    encoded.extend_from_slice(&[1, 2, 3]);
    bundle.inner.payload = crypto::seal(&recipient.address(), &encoded).unwrap();
    bundle.inner.id = compute_id(&sender.address(), &bundle.inner.payload);
    bundle.sig = sender
        .sign(&postcard::to_allocvec(&bundle.inner).unwrap())
        .to_vec();
    let decoded = crate::canonical::decode_bundle(&bundle.to_bytes().unwrap()).unwrap();
    decoded.verify().unwrap();
    assert_eq!(decoded.open(&recipient).unwrap(), payload);
}

#[test]
fn large_bundle_and_full_carrier_fit() {
    let sender = Identity::generate();
    let recipient = Identity::generate();
    let address = recipient.address();
    let prekey = recipient.generate_prekey();
    let large = message(MAX_BUNDLE_WIRE_BYTES - 512);
    let bundle = Bundle::create(
        &sender,
        Destination::Broadcast,
        &address,
        &large,
        BundleOpts::default(),
    )
    .unwrap();
    let bytes = bundle.to_bytes().unwrap();
    assert!(bytes.len() <= MAX_BUNDLE_WIRE_BYTES);
    assert_eq!(
        Bundle::from_bytes(&bytes)
            .unwrap()
            .open(&recipient)
            .unwrap(),
        large
    );
    let carrier = Payload::Carrier {
        stream_id: [0; 16],
        seq: 0,
        bytes: vec![1; STREAM_CHUNK],
        fin: false,
    };
    for bundle in [
        Bundle::create(
            &sender,
            Destination::Broadcast,
            &address,
            &carrier,
            BundleOpts::default(),
        )
        .unwrap(),
        Bundle::create_private(
            &address,
            &prekey.public,
            &carrier,
            None,
            BundleOpts::default(),
        )
        .unwrap(),
    ] {
        let wire = postcard::to_allocvec(&Wire::Bundle(bundle)).unwrap();
        assert!(wire.len() <= MAX_RECORD_PLAINTEXT, "{}", wire.len());
    }
}

#[test]
fn first_noise_packet_does_not_expose_address() {
    let identity = Identity::generate();
    let address = identity.address();
    let mut old = LinkHandshake::initiator(&identity).unwrap();
    let old_packet = old.write(&encode_link_auth(address)).unwrap();
    assert!(old_packet
        .windows(address.len())
        .any(|window| window == address));

    let mut node = Node::new(identity);
    node.handle(BearerEvent::Connected(1, Role::Initiator));
    let outgoing = node.drain_outgoing();
    assert_eq!(outgoing.len(), 1);
    let packet: LinkPacket = postcard::from_bytes(&outgoing[0].1).unwrap();
    let LinkPacket::Handshake(first) = packet else {
        panic!("expected handshake")
    };
    assert!(!first.windows(address.len()).any(|window| window == address));
    // The ephemeral key and the hybrid offer byte.
    assert_eq!(first.len(), 33);
}
