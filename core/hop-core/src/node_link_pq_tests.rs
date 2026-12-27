use super::*;
use crate::wire_emit::{encode_link_auth, LinkPacket};

/// What released nodes accept.
const RELEASED_HANDSHAKE_LIMIT: usize = 1024;

fn node(enabled: bool) -> Node {
    let mut node = Node::new(Identity::generate());
    node.pq_link_enabled = enabled;
    node.set_time(1_000);
    node.publish_prekey().unwrap();
    node
}

/// Deliver what `from` queued, returning the size of each handshake message.
fn transfer_sizes(from: &mut Node, to: &mut Node) -> (usize, Vec<usize>) {
    let packets = from.drain_outgoing();
    let count = packets.len();
    let mut handshakes = Vec::new();
    for (_, bytes) in packets {
        if let Ok(LinkPacket::Handshake(message)) = postcard::from_bytes::<LinkPacket>(&bytes) {
            handshakes.push(message.len());
        }
        to.handle(BearerEvent::Data(1, bytes));
    }
    (count, handshakes)
}

fn transfer(from: &mut Node, to: &mut Node) -> usize {
    transfer_sizes(from, to).0
}

/// Link `a` as initiator to `b` and settle, returning the handshake message sizes in order.
fn connect(a: &mut Node, b: &mut Node) -> Vec<usize> {
    a.handle(BearerEvent::Connected(1, Role::Initiator));
    b.handle(BearerEvent::Connected(1, Role::Responder));
    let mut handshakes = Vec::new();
    for _ in 0..20 {
        let (from_a, sizes_a) = transfer_sizes(a, b);
        handshakes.extend(sizes_a);
        let (from_b, sizes_b) = transfer_sizes(b, a);
        handshakes.extend(sizes_b);
        if from_a + from_b == 0 {
            break;
        }
    }
    handshakes
}

fn handshake_packet(message: Vec<u8>) -> BearerEvent {
    BearerEvent::Data(
        1,
        postcard::to_allocvec(&LinkPacket::Handshake(message)).unwrap(),
    )
}

fn handshake_reply(node: &mut Node) -> Vec<u8> {
    let (_, bytes) = node.drain_outgoing().remove(0);
    match postcard::from_bytes(&bytes).unwrap() {
        LinkPacket::Handshake(message) => message,
        other => panic!("expected a handshake message, got {other:?}"),
    }
}

/// Drive a responder node by hand with an initiator that only ever does X25519. Returns the node
/// and whether its first record opened under the X25519 keys alone.
fn x25519_only_reader(offer: &[u8], third_extra: &[u8]) -> (Node, Option<bool>) {
    let mut responder = node(true);
    let identity = Identity::generate();
    let mut peer = LinkHandshake::initiator(&identity).unwrap();
    responder.handle(BearerEvent::Connected(1, Role::Responder));
    responder.handle(handshake_packet(peer.write(offer).unwrap()));
    peer.read(&handshake_reply(&mut responder)).unwrap();
    let mut third = encode_link_auth(identity.address());
    third.extend_from_slice(third_extra);
    responder.handle(handshake_packet(peer.write(&third).unwrap()));
    let mut session = peer.into_session().unwrap();
    let opened = responder.drain_outgoing().first().map(|(_, bytes)| {
        let ciphertext = match postcard::from_bytes(bytes).unwrap() {
            LinkPacket::Data(ciphertext) => ciphertext,
            LinkPacket::DataFrag { ct, .. } => ct,
            other => panic!("expected a record, got {other:?}"),
        };
        session.decrypt(&ciphertext).is_ok()
    });
    (responder, opened)
}

#[test]
fn a_hybrid_links_records_do_not_open_with_the_x25519_keys_alone() {
    // Control: a peer that never asks gets a classical link it can read.
    let (_, classical) = x25519_only_reader(&[], &[]);
    assert_eq!(classical, Some(true));

    let mut answer = vec![OFFER];
    answer.extend_from_slice(&[7; CIPHERTEXT_SIZE]);
    answer.extend_from_slice(&[8; SALT_SIZE]);
    let (_, hybrid) = x25519_only_reader(&[OFFER], &answer);
    assert_eq!(hybrid, Some(false));
}

#[test]
fn a_peer_that_asked_and_sends_no_ciphertext_gets_no_link() {
    let (responder, _) = x25519_only_reader(&[OFFER], &[OFFER]);
    assert!(!responder.is_link_up(1));
}

#[test]
fn capable_peers_agree_and_carry_messages_without_extra_round_trips() {
    let mut a = node(true);
    let mut b = node(true);
    let sizes = connect(&mut a, &mut b);
    assert_eq!(sizes.len(), 3);
    assert!(sizes[1] > PUBLIC_KEY_SIZE && sizes[2] > CIPHERTEXT_SIZE);
    let body = b"over hybrid keys".to_vec();
    a.send_message(b.address(), "text/plain".into(), body.clone(), false)
        .unwrap();
    for _ in 0..20 {
        if transfer(&mut a, &mut b) + transfer(&mut b, &mut a) == 0 {
            break;
        }
    }
    assert!(b.inbox_items().iter().any(|item| item.body == body));
    assert_eq!(a.link_decrypt_failures(1), Some(0));
    assert_eq!(b.link_decrypt_failures(1), Some(0));
}

#[test]
fn removing_the_offer_in_flight_fails_the_handshake() {
    let mut a = node(true);
    let mut b = node(true);
    a.handle(BearerEvent::Connected(1, Role::Initiator));
    b.handle(BearerEvent::Connected(1, Role::Responder));
    let offer = handshake_reply(&mut a);
    // Message one is the 32-byte ephemeral key, then the payload in the clear.
    b.handle(handshake_packet(offer[..offer.len() - 1].to_vec()));
    for _ in 0..4 {
        transfer(&mut b, &mut a);
        transfer(&mut a, &mut b);
    }
    assert!(!a.is_link_up(1));
    assert!(!b.is_link_up(1));
}

#[test]
fn first_message_over_a_fresh_link_starts_a_hybrid_session() {
    let mut sender = node(true);
    let mut receiver = node(true);
    connect(&mut sender, &mut receiver);
    sender
        .send_message_traced(
            receiver.address(),
            "text/plain".into(),
            b"hello".to_vec(),
            false,
        )
        .unwrap();
    for _ in 0..20 {
        if transfer(&mut sender, &mut receiver) + transfer(&mut receiver, &mut sender) == 0 {
            break;
        }
    }
    let inbox = receiver.take_inbox();
    assert_eq!(inbox.len(), 1);
    assert!(matches!(
        receiver.open(&inbox[0]).unwrap(),
        Payload::SessionInitPq { .. }
    ));
    assert_eq!(
        receiver.read_message(&inbox[0]).unwrap().unwrap().body,
        b"hello"
    );
}

#[test]
fn mixed_peers_link_in_both_roles_with_messages_released_peers_accept() {
    #[derive(serde::Deserialize)]
    struct LegacyAuth {
        address: [u8; 32],
    }
    for upgraded_initiates in [true, false] {
        let mut a = node(upgraded_initiates);
        let mut b = node(!upgraded_initiates);
        let upgraded = if upgraded_initiates { &a } else { &b };
        let payload = upgraded.auth_payload(upgraded.address());
        let legacy: LegacyAuth = postcard::from_bytes(&payload).unwrap();
        assert_eq!(legacy.address, upgraded.address());
        assert_eq!(payload.len(), 33);
        let sizes = connect(&mut a, &mut b);
        assert!(sizes.iter().all(|&size| size <= RELEASED_HANDSHAKE_LIMIT));
        assert!(a.is_link_up(1) && b.is_link_up(1));
        let (upgraded, legacy) = if upgraded_initiates {
            (&mut a, &mut b)
        } else {
            (&mut b, &mut a)
        };
        assert!(legacy
            .directory
            .kem_prekey(&upgraded.address(), 1_000)
            .is_none());
        upgraded.publish_prekey().unwrap();
        for _ in 0..20 {
            if transfer(upgraded, legacy) + transfer(legacy, upgraded) == 0 {
                break;
            }
        }
        assert!(legacy
            .directory
            .kem_prekey(&upgraded.address(), 1_000)
            .is_none());
        assert!(legacy.knows_prekey(&upgraded.address()));
    }
}

#[test]
fn key_derivation_binds_each_input_and_direction() {
    let (first, second) = keys(&[1; 32], &[2; 32], &[3; 32], &[4; 32]);
    assert_ne!(*first, *second);
    for (hash, secret, offer, accept) in [
        ([9; 32], [2; 32], [3; 32], [4; 32]),
        ([1; 32], [9; 32], [3; 32], [4; 32]),
        ([1; 32], [2; 32], [9; 32], [4; 32]),
        ([1; 32], [2; 32], [3; 32], [9; 32]),
    ] {
        let changed = keys(&hash, &secret, &offer, &accept);
        assert_ne!(*first, *changed.0);
        assert_ne!(*second, *changed.1);
    }
}

#[test]
fn a_half_sent_offer_is_refused_and_a_bare_identity_stays_classical() {
    let mut short = vec![0; MATERIAL_AT + 100];
    short[MATERIAL_AT - 1] = OFFER;
    assert!(Exchange::Off.read(Role::Initiator, &short).is_none());
    assert!(matches!(
        Exchange::Off.read(Role::Initiator, &short[..MATERIAL_AT]),
        Some(Exchange::Off)
    ));
}
