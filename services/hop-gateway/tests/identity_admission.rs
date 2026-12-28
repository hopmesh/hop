use hop_core::prelude::*;
use hop_gateway::{EgressPolicy, Gateway, HttpCall, HttpClient, HttpResult};
use std::sync::{
    atomic::{AtomicUsize, Ordering},
    Arc,
};
use url::Url;

struct Client(Arc<AtomicUsize>);
impl HttpClient for Client {
    fn perform(&self, _: HttpCall) -> HttpResult {
        self.0.fetch_add(1, Ordering::SeqCst);
        HttpResult {
            status: 200,
            headers: vec![],
            body: vec![],
        }
    }
}
struct Allow;
impl EgressPolicy for Allow {
    fn allows(&self, _: &str, _: &Url) -> bool {
        true
    }
}

fn pump(nodes: &mut [Node; 3]) {
    for _ in 0..1000 {
        let mut packets = Vec::new();
        for (index, node) in nodes.iter_mut().enumerate() {
            packets.extend(
                node.drain_outgoing()
                    .into_iter()
                    .map(|(link, bytes)| (index, link, bytes)),
            );
        }
        if packets.is_empty() {
            break;
        }
        for (source, link, bytes) in packets {
            let dest = match (source, link) {
                (0, 1) => Some((1, 1)),
                (1, 1) => Some((0, 1)),
                (1, 2) => Some((2, 2)),
                (2, 2) => Some((1, 2)),
                _ => None,
            };
            if let Some((index, link)) = dest {
                nodes[index].handle(BearerEvent::Data(link, bytes));
            }
        }
    }
}

#[test]
fn pinned_client_request_is_admitted() {
    let gateway_identity = Identity::generate();
    let mut nodes = [
        Node::new(Identity::generate()),
        Node::new(Identity::generate()),
        Node::new(Identity::from_secret_bytes(
            &gateway_identity.to_secret_bytes(),
        )),
    ];
    let calls = Arc::new(AtomicUsize::new(0));
    let mut gateway = Gateway::new(gateway_identity, Client(calls.clone()), Allow);
    for node in &mut nodes {
        node.tick(1000);
    }
    let client = nodes[0].address();
    let server = nodes[2].address();
    let client_code = nodes[0].contact_code().unwrap();
    let server_code = nodes[2].contact_code().unwrap();
    nodes[0].learn_contact_code(&server_code).unwrap();
    nodes[2].learn_contact_code(&client_code).unwrap();
    nodes[0].handle(BearerEvent::Connected(1, Role::Initiator));
    nodes[1].handle(BearerEvent::Connected(1, Role::Responder));
    pump(&mut nodes);
    nodes[1].handle(BearerEvent::Connected(2, Role::Initiator));
    nodes[2].handle(BearerEvent::Connected(2, Role::Responder));
    pump(&mut nodes);
    nodes[0]
        .send_message(server, "text/plain".into(), b"hello".to_vec(), true)
        .unwrap();
    nodes[2]
        .send_message(client, "text/plain".into(), b"hello".to_vec(), true)
        .unwrap();
    for tick in 1..=20 {
        for node in &mut nodes {
            node.tick(1000 + tick * 1000);
        }
        pump(&mut nodes);
        if nodes[0].session_is_proven(&server) && nodes[2].session_is_proven(&client) {
            break;
        }
    }
    assert!(nodes[0].session_is_proven(&server));
    assert!(nodes[2].session_is_proven(&client));
    let id = nodes[0]
        .send_hops_request(
            server,
            String::new(),
            "GET".into(),
            "https://example.com/".into(),
            vec![],
            vec![],
            100,
        )
        .unwrap();
    let bytes = nodes[0]
        .undeliverable_device_bundles()
        .into_iter()
        .find(|(candidate, _, _, _)| *candidate == id)
        .unwrap()
        .2;
    let request = Bundle::from_bytes(&bytes).unwrap();
    let response = gateway.fulfill(&mut nodes[2], &request, 21_000).unwrap();
    let hop_gateway::FulfillOutcome::Response(response) = response else {
        panic!("expected response")
    };
    let (_, payload) = nodes[0].admit_addressed(&response).unwrap();
    assert!(matches!(payload, Payload::HttpResponse { status: 200, .. }));
    assert_eq!(calls.load(Ordering::SeqCst), 1);
}

#[test]
fn pinned_unsigned_and_classical_first_calls_are_refused() {
    let gateway_identity = Identity::generate();
    let mut node = Node::new(Identity::from_secret_bytes(
        &gateway_identity.to_secret_bytes(),
    ));
    let calls = Arc::new(AtomicUsize::new(0));
    let mut gateway = Gateway::new(gateway_identity, Client(calls.clone()), Allow);
    let client = Identity::generate();
    let gateway_address = gateway.address();
    let make_request = || {
        Bundle::create(
            &client,
            Destination::Device(gateway_address),
            &gateway_address,
            &Payload::HttpRequest {
                host: String::new(),
                method: "GET".into(),
                url: "https://example.com/".into(),
                headers: vec![],
                body: vec![],
                max_resp_bytes: 100,
            },
            BundleOpts::default(),
        )
        .unwrap()
    };
    let classical = make_request();
    assert!(gateway.fulfill(&mut node, &classical, 1).is_err());
    let client_node = Node::new(Identity::from_secret_bytes(&client.to_secret_bytes()));
    node.learn_contact_code(&client_node.contact_code().unwrap())
        .unwrap();
    let unsigned = make_request();
    assert!(gateway.fulfill(&mut node, &unsigned, 2).is_err());
    assert_eq!(calls.load(Ordering::SeqCst), 0);
}
