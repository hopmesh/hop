//! The WS front door answers every request it turns away.
//!
//! Behind Cloud Run a request that is closed with nothing written takes the whole relay out of
//! service: the platform sends the instance nothing more and answers every later request with 429
//! until the instance's last open link ends. On 2026-12-26 and 2026-12-27 an internet scan filled
//! the log viewer pool with sixty-four stray requests, the next one was dropped, and the hosted
//! relay refused new connections for 40 and for 8 minutes. These tests pin the two halves of the
//! repair: a stray request no longer takes a log slot, and no refusal is a bare close.
use super::*;
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::atomic::Ordering;
use std::time::{Duration, Instant};

const UPGRADE: &[u8] = b"GET / HTTP/1.1\r\nHost: relay.test\r\nUpgrade: websocket\r\n\
Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n";

/// What a client got back, read until the server closed its side.
struct Answer {
    bytes: Vec<u8>,
    /// The server closed the connection cleanly: the read ended in end of file, not an error.
    closed_cleanly: bool,
}

impl Answer {
    fn text(&self) -> String {
        String::from_utf8_lossy(&self.bytes).into_owned()
    }

    fn status_line(&self) -> String {
        self.text().lines().next().unwrap_or_default().to_string()
    }

    fn header(&self, name: &str) -> Option<String> {
        let text = self.text();
        let head = text.split("\r\n\r\n").next().unwrap_or_default();
        head.lines().skip(1).find_map(|line| {
            let (key, value) = line.split_once(':')?;
            key.eq_ignore_ascii_case(name)
                .then(|| value.trim().to_string())
        })
    }

    fn body(&self) -> String {
        self.text()
            .split_once("\r\n\r\n")
            .map(|(_, body)| body.to_string())
            .unwrap_or_default()
    }

    /// A complete HTTP answer: a status line, a body of exactly the declared length, and a close.
    fn assert_complete(&self, what: &str) {
        let declared: usize = self
            .header("Content-Length")
            .unwrap_or_else(|| panic!("{what}: no Content-Length in {:?}", self.text()))
            .parse()
            .unwrap();
        assert_eq!(
            self.body().len(),
            declared,
            "{what}: the body is as long as the answer says: {:?}",
            self.text()
        );
        assert_eq!(
            self.header("Connection").as_deref(),
            Some("close"),
            "{what}: the answer says the connection closes"
        );
        assert!(
            self.closed_cleanly,
            "{what}: the server closed without a reset"
        );
    }
}

/// Send `request` to a loopback socket served by `serve`, and read the whole answer.
fn ask(request: &[u8], serve: impl FnOnce(TcpStream) + Send + 'static) -> Answer {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let request = request.to_vec();
    let client = std::thread::spawn(move || {
        let mut client = TcpStream::connect(addr).unwrap();
        client
            .set_read_timeout(Some(Duration::from_secs(10)))
            .unwrap();
        client.write_all(&request).unwrap();
        let mut bytes = Vec::new();
        let closed_cleanly = client.read_to_end(&mut bytes).is_ok();
        Answer {
            bytes,
            closed_cleanly,
        }
    });
    let (sock, _) = listener.accept().unwrap();
    std::thread::sleep(Duration::from_millis(20)); // let the request arrive before the peek
    std::thread::spawn(move || serve(sock)).join().unwrap();
    client.join().unwrap()
}

/// The same, through the whole worker path: classify, admit, serve or refuse.
fn ask_front_door(request: &[u8], ev_tx: EventTx) -> Answer {
    let pending = admit_ws_pending().expect("a pending slot");
    ask(request, move |sock| {
        admit_and_serve_ws(sock, pending, &ev_tx)
    })
}

fn counters() -> (usize, usize, usize) {
    (
        ACTIVE_CONNS.load(Ordering::SeqCst),
        ACTIVE_LOG_CONNS.load(Ordering::SeqCst),
        ACTIVE_WS_PENDING.load(Ordering::SeqCst),
    )
}

#[test]
fn only_the_bare_name_and_status_are_log_stream_requests() {
    for head in [
        "get / http/1.1\r\nhost: x\r\n\r\n",
        "get /status http/1.1\r\nhost: x\r\n\r\n",
        "get /?watch=1 http/1.1\r\n\r\n",
        "get /status?since=10 http/1.1\r\n\r\n",
    ] {
        assert!(
            is_log_stream_request(head),
            "a log stream request: {head:?}"
        );
    }
    for head in [
        "post / http/1.1\r\ncontent-length: 4\r\n\r\nabcd",
        "head / http/1.1\r\n\r\n",
        "propfind / http/1.1\r\n\r\n",
        "get /statusx http/1.1\r\n\r\n",
        "get /status/all http/1.1\r\n\r\n",
        "get /.env http/1.1\r\n\r\n",
        "get /favicon.ico http/1.1\r\n\r\n",
        "get /cgi-bin/luci/;stok=/locale?form=country http/1.1\r\n\r\n",
        "post /goform/set_prohibiting http/1.1\r\n\r\n",
        "get",
        "",
        "\r\n\r\n",
        "\u{16}\u{3}\u{1}\u{2}",
    ] {
        assert!(!is_log_stream_request(head), "not ours: {head:?}");
    }
    assert_eq!(
        request_line("get /status?x=1#top http/1.1\r\nhost: x"),
        Some(("get", "/status"))
    );
}

#[test]
fn a_stray_request_is_classified_as_not_found_and_an_upgrade_still_as_an_upgrade() {
    fn classify(request: &'static [u8]) -> WsKind {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let client = std::thread::spawn(move || {
            let mut client = TcpStream::connect(addr).unwrap();
            client.write_all(request).unwrap();
            std::thread::sleep(Duration::from_millis(150)); // stay open past the peek
        });
        let (sock, _) = listener.accept().unwrap();
        std::thread::sleep(Duration::from_millis(30));
        let kind = classify_ws_peek(&sock);
        client.join().unwrap();
        kind
    }
    assert_eq!(
        classify(
            b"POST /containers/create?name=netd HTTP/1.1\r\nHost: x\r\nContent-Length: 2\r\n\r\n{}"
        ),
        WsKind::NotFound
    );
    assert_eq!(
        classify(b"GET /goform/formSysCmd HTTP/1.1\r\nHost: x\r\n\r\n"),
        WsKind::NotFound
    );
    assert_eq!(
        classify(b"GET /status HTTP/1.1\r\nHost: x\r\n\r\n"),
        WsKind::LogStream
    );
    // A link may be opened on any path: the upgrade header decides, as it did before.
    assert_eq!(
        classify(
            b"GET /link HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n"
        ),
        WsKind::Upgrade
    );
}

#[test]
fn seventy_stray_requests_each_get_a_404_and_leave_the_log_pool_empty() {
    // The outage in one test. Sixty-four of these used to fill the log viewer pool for ten minutes
    // and the sixty-fifth was dropped with nothing written.
    let _lock = lock_conn_tests();
    assert_eq!(counters(), (0, 0, 0), "clean start");
    let strays: [&[u8]; 7] = [
        b"POST /goform/set_prohibiting HTTP/1.1\r\nHost: x\r\nContent-Length: 11\r\n\r\nhello=world",
        b"POST /GponForm/diag_Form?images/ HTTP/1.1\r\nHost: x\r\nContent-Length: 0\r\n\r\n",
        b"GET /cgi-bin/luci/;stok=/locale?form=country HTTP/1.1\r\nHost: x\r\n\r\n",
        b"GET /.env HTTP/1.1\r\nHost: x\r\n\r\n",
        b"GET /favicon.ico HTTP/1.1\r\nHost: x\r\n\r\n",
        b"PROPFIND / HTTP/1.1\r\nHost: x\r\nDepth: 1\r\n\r\n",
        b"HEAD / HTTP/1.1\r\nHost: x\r\n\r\n",
    ];
    const STRAYS: usize = 70;
    const _: () = assert!(
        STRAYS > MAX_LOG_CONNS,
        "more requests than the pool has slots"
    );
    for round in 0..STRAYS {
        let request = strays[round % strays.len()];
        let (ev_tx, ev_rx) = event_channel();
        let answer = ask_front_door(request, ev_tx);
        let what = format!("stray request {round}");
        assert_eq!(answer.status_line(), "HTTP/1.1 404 Not Found", "{what}");
        answer.assert_complete(&what);
        assert_eq!(answer.body(), "not found\n", "{what}");
        assert!(ev_rx.try_recv().is_err(), "{what}: no link was opened");
        assert_eq!(counters(), (0, 0, 0), "{what}: no slot is held afterwards");
    }

    // The whole pool is still there for people who want the log.
    let viewers: Vec<_> = (0..MAX_LOG_CONNS).map(|_| admit_log_conn()).collect();
    assert!(
        viewers.iter().all(Option::is_some),
        "every log viewer slot is free after the strays"
    );
    drop(viewers);
    assert_eq!(counters(), (0, 0, 0));
}

#[test]
fn a_full_log_pool_answers_503_and_does_not_drop_the_request() {
    let _lock = lock_conn_tests();
    assert_eq!(counters(), (0, 0, 0), "clean start");
    let viewers: Vec<_> = (0..MAX_LOG_CONNS)
        .map(|_| admit_log_conn().expect("a log slot"))
        .collect();
    for path in ["/", "/status"] {
        let (ev_tx, ev_rx) = event_channel();
        let request = format!("GET {path} HTTP/1.1\r\nHost: x\r\n\r\n");
        let answer = ask_front_door(request.as_bytes(), ev_tx);
        let what = format!("GET {path} at a full log pool");
        assert_eq!(
            answer.status_line(),
            "HTTP/1.1 503 Service Unavailable",
            "{what}"
        );
        answer.assert_complete(&what);
        assert_eq!(
            answer.header("Retry-After").as_deref(),
            Some("60"),
            "{what}"
        );
        assert_eq!(answer.body(), "log viewers are at their limit\n", "{what}");
        assert!(ev_rx.try_recv().is_err(), "{what}: no link was opened");
        assert_eq!(
            counters(),
            (0, MAX_LOG_CONNS, 0),
            "{what}: the refusal neither took nor leaked a slot"
        );
    }
    drop(viewers);
    assert_eq!(counters(), (0, 0, 0));
}

#[test]
fn an_upgrade_at_a_full_mesh_cap_answers_503() {
    let _lock = lock_conn_tests();
    assert_eq!(counters(), (0, 0, 0), "clean start");
    let links: Vec<_> = (0..MAX_CONNS)
        .map(|_| admit_conn().expect("a mesh slot"))
        .collect();
    let (ev_tx, ev_rx) = event_channel();
    let answer = ask_front_door(UPGRADE, ev_tx);
    assert_eq!(answer.status_line(), "HTTP/1.1 503 Service Unavailable");
    answer.assert_complete("an upgrade at a full mesh cap");
    assert_eq!(answer.header("Retry-After").as_deref(), Some("30"));
    assert!(ev_rx.try_recv().is_err(), "no link was opened");
    assert_eq!(counters(), (MAX_CONNS, 0, 0), "no slot taken or leaked");
    drop(links);
    assert_eq!(counters(), (0, 0, 0));
}

#[test]
fn an_upgrade_before_the_driver_is_ready_answers_503() {
    let _lock = lock_conn_tests();
    assert_eq!(counters(), (0, 0, 0), "clean start");
    let (ev_tx, ev_rx) = event_channel_with_durability(DurabilityHandle::not_ready());
    let answer = ask_front_door(UPGRADE, ev_tx);
    assert_eq!(answer.status_line(), "HTTP/1.1 503 Service Unavailable");
    answer.assert_complete("an upgrade before the driver is ready");
    assert_eq!(answer.header("Retry-After").as_deref(), Some("5"));
    assert_eq!(answer.body(), "the relay is starting\n");
    assert!(ev_rx.try_recv().is_err(), "no link was opened");
    assert_eq!(counters(), (0, 0, 0), "no slot is held afterwards");
}

#[test]
fn an_upgrade_that_is_not_a_valid_handshake_answers_400_and_frees_its_slot() {
    // The upgrade header is there, the key is not. tungstenite refuses it and writes nothing.
    let _lock = lock_conn_tests();
    assert_eq!(counters(), (0, 0, 0), "clean start");
    let (ev_tx, ev_rx) = event_channel();
    let answer = ask_front_door(
        b"GET / HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n",
        ev_tx,
    );
    assert_eq!(answer.status_line(), "HTTP/1.1 400 Bad Request");
    answer.assert_complete("a bad upgrade");
    assert!(ev_rx.try_recv().is_err(), "no link was opened");
    assert_eq!(
        counters(),
        (0, 0, 0),
        "the mesh slot it was charged came back"
    );
}

#[test]
fn the_pending_shed_answers_503_from_the_accept_loop_without_waiting() {
    let _lock = lock_conn_tests();
    assert_eq!(counters(), (0, 0, 0), "clean start");
    let pending: Vec<_> = (0..MAX_WS_PENDING)
        .map(|_| admit_ws_pending().expect("a pending slot"))
        .collect();
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    // The client sends nothing, so this is not the health fast path and there is nothing unread
    // on the socket when the relay closes it.
    let mut client = TcpStream::connect(addr).unwrap();
    client
        .set_read_timeout(Some(Duration::from_secs(10)))
        .unwrap();
    let (sock, _) = listener.accept().unwrap();
    let (ev_tx, ev_rx) = event_channel();
    let started = Instant::now();
    dispatch_ws_accept(sock, &ev_tx);
    assert!(
        started.elapsed() < Duration::from_millis(200),
        "the accept loop did not wait on the client"
    );
    let mut bytes = Vec::new();
    let closed_cleanly = client.read_to_end(&mut bytes).is_ok();
    let answer = Answer {
        bytes,
        closed_cleanly,
    };
    assert_eq!(answer.status_line(), "HTTP/1.1 503 Service Unavailable");
    answer.assert_complete("the pending shed");
    assert_eq!(answer.header("Retry-After").as_deref(), Some("5"));
    assert!(ev_rx.try_recv().is_err(), "no link was opened");
    assert_eq!(
        counters(),
        (0, 0, MAX_WS_PENDING),
        "no slot taken or leaked"
    );
    drop(pending);
    assert_eq!(counters(), (0, 0, 0));
}

#[test]
fn a_refused_client_that_never_closes_cannot_hold_the_thread() {
    // The answer is written, then the relay waits a bounded time for the client to close. A client
    // that keeps the connection open is let go of.
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let mut client = TcpStream::connect(addr).unwrap();
    client
        .write_all(b"POST /x HTTP/1.1\r\nHost: x\r\nContent-Length: 3\r\n\r\nabc")
        .unwrap();
    let (sock, _) = listener.accept().unwrap();
    let started = Instant::now();
    refuse_http(sock, HttpRefusal::NotFound);
    let took = started.elapsed();
    assert!(
        took < REFUSAL_LINGER + REFUSAL_LINGER_READ + Duration::from_millis(500),
        "refuse_http returned after {took:?} with the client still connected"
    );
    client
        .set_read_timeout(Some(Duration::from_secs(10)))
        .unwrap();
    let mut bytes = Vec::new();
    client.read_to_end(&mut bytes).unwrap();
    assert!(String::from_utf8_lossy(&bytes).starts_with("HTTP/1.1 404 Not Found\r\n"));
}

#[test]
fn every_refusal_is_a_complete_http_answer() {
    for refusal in [
        HttpRefusal::NotFound,
        HttpRefusal::LogViewersFull,
        HttpRefusal::MeshFull,
        HttpRefusal::NotReady,
        HttpRefusal::Busy,
        HttpRefusal::BadUpgrade,
    ] {
        let text = refusal_response(refusal);
        let (head, body) = text
            .split_once("\r\n\r\n")
            .expect("a blank line ends the head");
        assert!(head.starts_with("HTTP/1.1 "), "{refusal:?}: {head:?}");
        assert!(
            head.contains(&format!("\r\nContent-Length: {}\r\n", body.len())),
            "{refusal:?}: the declared length is the body's: {head:?}"
        );
        assert!(head.ends_with("\r\nConnection: close"), "{refusal:?}");
        assert_eq!(body, refusal.body(), "{refusal:?}");
        let unavailable = head.starts_with("HTTP/1.1 503 ");
        assert_eq!(
            head.contains("\r\nRetry-After: "),
            unavailable,
            "{refusal:?}: a 503 says when to come back, and nothing else does"
        );
    }
}
