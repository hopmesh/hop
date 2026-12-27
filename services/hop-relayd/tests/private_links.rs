//! Exercise private phone links through the actual relay process and SQLite store.
use std::fs::{self, OpenOptions};
use std::io::ErrorKind;
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use hop_core::prelude::*;
use tungstenite::{Message, WebSocket};

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_millis() as u64
}

struct Relay {
    child: Child,
}

impl Relay {
    fn start(dir: PathBuf, port: u16) -> Self {
        fs::create_dir_all(&dir).unwrap();
        let log = OpenOptions::new()
            .create(true)
            .append(true)
            .open(dir.join("relay.log"))
            .unwrap();
        let child = Command::new(env!("CARGO_BIN_EXE_hop-relayd"))
            .args(["--ws", &format!("127.0.0.1:{port}"), "--db"])
            .arg(dir.join("relay.db"))
            .stdout(Stdio::from(log.try_clone().unwrap()))
            .stderr(Stdio::from(log))
            .spawn()
            .unwrap();
        Self { child }
    }

    fn stop(&mut self) {
        // Graceful shutdown checkpoints the SQLite WAL before inspection or restart.
        unsafe {
            libc::kill(self.child.id() as i32, libc::SIGTERM);
        }
        self.child.wait().unwrap();
    }
}

impl Drop for Relay {
    fn drop(&mut self) {
        if self.child.try_wait().ok().flatten().is_none() {
            let _ = self.child.kill();
            let _ = self.child.wait();
        }
    }
}

struct Client {
    node: Node<MemoryStore>,
    ws: Option<WebSocket<TcpStream>>,
    private: bool,
}

impl Client {
    fn new(private: bool) -> Self {
        let mut node = Node::new(Identity::generate());
        node.tick(now_ms());
        Self {
            node,
            ws: None,
            private,
        }
    }

    fn connect(&mut self, port: u16) {
        let deadline = Instant::now() + Duration::from_secs(10);
        let stream = loop {
            match TcpStream::connect(("127.0.0.1", port)) {
                Ok(stream) => break stream,
                Err(error) if Instant::now() < deadline => {
                    let _ = error;
                    std::thread::sleep(Duration::from_millis(20));
                }
                Err(error) => panic!("relay did not listen: {error}"),
            }
        };
        stream.set_nodelay(true).unwrap();
        let (mut ws, _) = tungstenite::client(format!("ws://127.0.0.1:{port}/"), stream).unwrap();
        ws.get_mut()
            .set_read_timeout(Some(Duration::from_millis(2)))
            .unwrap();
        self.node.handle(if self.private {
            BearerEvent::ConnectedPrivately(1, Some(format!("ws://127.0.0.1:{port}")))
        } else {
            BearerEvent::Connected(1, Role::Initiator)
        });
        self.ws = Some(ws);
    }

    fn disconnect(&mut self) {
        self.ws.take();
        self.node.handle(BearerEvent::Disconnected(1));
    }

    fn pump(&mut self) {
        let Some(ws) = self.ws.as_mut() else { return };
        for (_, bytes) in self.node.drain_outgoing() {
            ws.write(Message::Binary(bytes.into())).unwrap();
        }
        ws.flush().unwrap();
        match ws.read() {
            Ok(Message::Binary(bytes)) => self.node.handle(BearerEvent::Data(1, bytes.to_vec())),
            Ok(_) => (),
            Err(tungstenite::Error::Io(error))
                if matches!(error.kind(), ErrorKind::WouldBlock | ErrorKind::TimedOut) => {}
            Err(error) => panic!("relay websocket: {error}"),
        }
        self.node.tick(now_ms());
    }
}

fn until(clients: &mut [Client], mut done: impl FnMut(&mut [Client]) -> bool) {
    let deadline = Instant::now() + Duration::from_secs(15);
    loop {
        for client in clients.iter_mut() {
            client.pump();
        }
        if done(clients) {
            return;
        }
        assert!(
            Instant::now() < deadline,
            "timed out waiting for relay delivery"
        );
    }
}

fn contains(haystack: &[u8], needle: &[u8]) -> bool {
    haystack
        .windows(needle.len())
        .any(|window| window == needle)
}

fn inspect(dir: &Path, addresses: &[[u8; 32]], expect: bool) {
    let files: Vec<_> = fs::read_dir(dir)
        .unwrap()
        .map(|entry| entry.unwrap().path())
        .filter(|path| {
            path.file_name()
                .unwrap()
                .to_string_lossy()
                .starts_with("relay.db")
                || path.ends_with("relay.log")
        })
        .collect();
    for address in addresses {
        let encoded = bs58::encode(address).into_string();
        let prefix = &encoded.as_bytes()[..10];
        let found = files.iter().any(|file| {
            let bytes = fs::read(file).unwrap();
            contains(&bytes, address)
                || contains(&bytes, encoded.as_bytes())
                || contains(&bytes, prefix)
        });
        if expect {
            let log = fs::read(dir.join("relay.log")).unwrap();
            assert!(
                contains(&log, prefix),
                "identified peer prefix missing from relay output"
            );
            assert!(found);
        } else {
            assert!(
                !found,
                "private address or prefix appears in relay database or output"
            );
        }
    }
}

fn run(private: bool) {
    let port = TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .port();
    let dir = std::env::temp_dir().join(format!("hop-private-links-{}-{port}", std::process::id()));
    let mut relay = Relay::start(dir.clone(), port);
    let mut clients = [
        Client::new(private),
        Client::new(private),
        Client::new(false),
    ];
    let addresses = [clients[0].node.address(), clients[1].node.address()];
    if !private {
        for client in &mut clients {
            client.node.publish_prekey().unwrap();
        }
    }
    for client in &mut clients {
        client.connect(port);
    }
    if private {
        assert!(!clients[0].node.knows_prekey(&addresses[1]));
        assert!(!clients[1].node.knows_prekey(&addresses[0]));
    }
    for (source, dest) in [(0, 1), (1, 0)] {
        let id = clients[source]
            .node
            .send_message(
                addresses[dest],
                "text/plain".into(),
                format!("hello-{source}").into_bytes(),
                true,
            )
            .unwrap();
        until(&mut clients, |clients| {
            if let Some(item) = clients[dest]
                .node
                .inbox_items()
                .into_iter()
                .find(|item| item.body == format!("hello-{source}").as_bytes())
            {
                clients[dest].node.accept_inbox(&item.id).unwrap();
            }
            clients[source]
                .node
                .message_status(&id)
                .is_some_and(|status| status.1)
        });
    }
    let service = clients[2].node.address();
    let request = clients[0]
        .node
        .send_service_request(service, "example".into(), "get".into(), vec![])
        .unwrap();
    let mut responded = false;
    until(&mut clients, |clients| {
        if !responded {
            if let Some(item) = clients[2]
                .node
                .take_service_requests()
                .into_iter()
                .find(|item| item.id == request)
            {
                clients[2].node.accept_service_request(&item.id);
                clients[2]
                    .node
                    .send_service_response(item.from, item.id, 0, b"response".to_vec())
                    .unwrap();
                responded = true;
            }
        }
        clients[0]
            .node
            .take_service_responses()
            .iter()
            .any(|item| item.body == b"response")
    });
    clients[1].disconnect();
    clients[0]
        .node
        .send_message(
            addresses[1],
            "text/plain".into(),
            b"offline".to_vec(),
            false,
        )
        .unwrap();
    let deadline = Instant::now() + Duration::from_secs(2);
    while Instant::now() < deadline {
        clients[0].pump();
        clients[2].pump();
    }
    for client in &mut clients {
        client.disconnect();
    }
    relay.stop();
    relay = Relay::start(dir.clone(), port);
    for client in &mut clients {
        client.connect(port);
    }
    until(&mut clients, |clients| {
        clients[1]
            .node
            .inbox_items()
            .iter()
            .any(|item| item.body == b"offline")
    });
    for client in &mut clients {
        client.disconnect();
    }
    relay.stop();
    inspect(&dir, &addresses, !private);
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn private_links_hide_phone_addresses_and_identified_links_expose_them() {
    run(true);
    run(false);
}
