//! The WS front door answers the requests it turns away.
//!
//! Behind Cloud Run a request that is closed with nothing written took the whole relay out of
//! service on 2026-12-26 and on 2026-12-27: the platform sent the instance nothing more and
//! answered every later request with 429 until the instance's last open link ended. Both times an
//! internet scan had filled the log viewer pool with sixty-four stray requests and the next one was
//! dropped. These tests pin the repair: a stray request takes no log slot, a request that arrived
//! is refused in HTTP, and a refusal in progress stays counted.
use super::*;
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::atomic::Ordering;
use std::time::{Duration, Instant};

const UPGRADE: &[u8] = b"GET / HTTP/1.1\r\nHost: relay.test\r\nUpgrade: websocket\r\n\
Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n";

const NOT_FOUND: WsKind = WsKind::Refuse {
    why: HttpRefusal::NotFound,
    head_only: false,
};

/// What a client got back, read until the server closed its side.
struct Answer {
    bytes: Vec<u8>,
    /// The server closed the connection cleanly: the read ended in end of file, not an error.
    closed_cleanly: bool,
}

impl Answer {
    fn read_from(client: &mut TcpStream) -> Self {
        client
            .set_read_timeout(Some(Duration::from_secs(10)))
            .unwrap();
        let mut bytes = Vec::new();
        let closed_cleanly = client.read_to_end(&mut bytes).is_ok();
        Answer {
            bytes,
            closed_cleanly,
        }
    }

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
        client.write_all(&request).unwrap();
        Answer::read_from(&mut client)
    });
    let (sock, _) = listener.accept().unwrap();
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

/// (mesh, log viewers, pending, shed answers)
fn counters() -> (usize, usize, usize, usize) {
    (
        ACTIVE_CONNS.load(Ordering::SeqCst),
        ACTIVE_LOG_CONNS.load(Ordering::SeqCst),
        ACTIVE_WS_PENDING.load(Ordering::SeqCst),
        ACTIVE_SHED_ANSWERS.load(Ordering::SeqCst),
    )
}

const IDLE: (usize, usize, usize, usize) = (0, 0, 0, 0);

#[test]
fn a_head_is_routed_by_its_method_and_path_as_written() {
    for head in [
        "GET / HTTP/1.1\r\nHost: x\r\n\r\n",
        "GET /status HTTP/1.1\r\nHost: x\r\n\r\n",
        "GET /?watch=1 HTTP/1.1\r\n\r\n",
        "GET /status?since=10#top HTTP/1.0\r\n\r\n",
        "GET http://relay.test/status HTTP/1.1\r\nHost: relay.test\r\n\r\n",
        "GET https://relay.test HTTP/1.1\r\nHost: relay.test\r\n\r\n",
    ] {
        assert_eq!(classify_head(head), WsKind::LogStream, "{head:?}");
    }
    assert_eq!(classify_head("GET /livez HTTP/1.1\r\n\r\n"), WsKind::Livez);
    for head in [
        "GET /healthz HTTP/1.1\r\n\r\n",
        "GET /readyz HTTP/1.1\r\nHost: x\r\n\r\n",
    ] {
        assert_eq!(classify_head(head), WsKind::Healthz, "{head:?}");
    }
    for head in [
        "POST / HTTP/1.1\r\nContent-Length: 4\r\n\r\n",
        "PROPFIND / HTTP/1.1\r\n\r\n",
        "get / HTTP/1.1\r\n\r\n",
        "GET /STATUS HTTP/1.1\r\n\r\n",
        "GET /statusx HTTP/1.1\r\n\r\n",
        "GET /status/all HTTP/1.1\r\n\r\n",
        "GET /healthz/x HTTP/1.1\r\n\r\n",
        "GET /.env HTTP/1.1\r\n\r\n",
        "GET /favicon.ico HTTP/1.1\r\n\r\n",
        "GET /cgi-bin/luci/;stok=/locale?form=country HTTP/1.1\r\n\r\n",
        "POST /goform/set_prohibiting HTTP/1.1\r\n\r\n",
        "OPTIONS * HTTP/1.1\r\n\r\n",
        // A body or a header value that only mentions a probe or an upgrade changes nothing.
        "POST /x HTTP/1.1\r\nX-Note: GET /healthz\r\nReferer: upgrade: websocket\r\n\r\n",
    ] {
        assert_eq!(classify_head(head), NOT_FOUND, "{head:?}");
    }
    assert_eq!(
        classify_head("HEAD / HTTP/1.1\r\nHost: x\r\n\r\n"),
        WsKind::Refuse {
            why: HttpRefusal::NotFound,
            head_only: true
        }
    );
    for head in [
        "\r\n\r\n",
        "GET\r\n\r\n",
        "GET /\r\n\r\n",
        "GET / HTTP/1.1 extra\r\n\r\n",
        "GET / FTP/1.1\r\n\r\n",
        "\u{16}\u{3}\u{1}\u{2}\r\n\r\n",
    ] {
        assert_eq!(
            classify_head(head),
            WsKind::Refuse {
                why: HttpRefusal::BadRequest,
                head_only: false
            },
            "{head:?}"
        );
    }
    // A link may be opened on any path, and the header's name and value may be in any case.
    for head in [
        "GET /link HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n",
        "GET / HTTP/1.1\r\nhost: x\r\nUPGRADE:   WebSocket  \r\n\r\n",
    ] {
        assert_eq!(classify_head(head), WsKind::Upgrade, "{head:?}");
    }
    // Another protocol's upgrade is not a link.
    assert_eq!(
        classify_head("GET / HTTP/1.1\r\nUpgrade: h2c\r\n\r\n"),
        WsKind::LogStream
    );
}

#[test]
fn what_was_seen_of_a_head_decides_between_an_answer_and_a_silent_close() {
    assert_eq!(kind_of(PeekedHead::Nothing), WsKind::Empty);
    assert_eq!(
        kind_of(PeekedHead::Partial),
        WsKind::Refuse {
            why: HttpRefusal::HeadTimeout,
            head_only: false
        }
    );
    assert_eq!(
        kind_of(PeekedHead::TooLarge),
        WsKind::Refuse {
            why: HttpRefusal::HeadTooLarge,
            head_only: false
        }
    );
    assert_eq!(
        kind_of(PeekedHead::Complete(
            "GET /nope HTTP/1.1\r\n\r\n".to_string()
        )),
        NOT_FOUND
    );
}

/// Run `peek_head_within` against a client that writes `parts` with a pause between them and
/// then keeps the connection open.
fn peek(parts: Vec<Vec<u8>>, pause: Duration, patience: Duration) -> PeekedHead {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let (done_tx, done_rx) = mpsc::channel::<()>();
    let client = std::thread::spawn(move || {
        let mut client = TcpStream::connect(addr).unwrap();
        for part in parts {
            client.write_all(&part).unwrap();
            client.flush().unwrap();
            std::thread::sleep(pause);
        }
        let _ = done_rx.recv_timeout(Duration::from_secs(10)); // stay open until the look is over
    });
    let (sock, _) = listener.accept().unwrap();
    let seen = peek_head_within(&sock, patience);
    let _ = done_tx.send(());
    client.join().unwrap();
    seen
}

#[test]
fn a_head_that_arrives_in_pieces_is_routed_whole() {
    // Split in the middle of the request line: half a line must not be routed as it stands.
    let seen = peek(
        vec![
            b"GET /sta".to_vec(),
            b"tus HTTP/1.1\r\nHo".to_vec(),
            b"st: x\r\n\r\n".to_vec(),
        ],
        Duration::from_millis(40),
        Duration::from_secs(5),
    );
    assert_eq!(
        seen,
        PeekedHead::Complete("GET /status HTTP/1.1\r\nHost: x\r\n\r\n".to_string())
    );
    assert_eq!(kind_of(seen), WsKind::LogStream);

    // The upgrade header in a later packet still makes it a link.
    let seen = peek(
        vec![
            b"GET /status HTTP/1.1\r\nHost: x\r\n".to_vec(),
            b"Upgrade: websocket\r\nConnection: Upgrade\r\n\r\n".to_vec(),
        ],
        Duration::from_millis(40),
        Duration::from_secs(5),
    );
    assert_eq!(kind_of(seen), WsKind::Upgrade);

    // The head ends at its blank line. A body that came with it is not part of it.
    let seen = peek(
        vec![b"POST /x HTTP/1.1\r\nContent-Length: 3\r\n\r\nabc".to_vec()],
        Duration::ZERO,
        Duration::from_secs(5),
    );
    assert_eq!(
        seen,
        PeekedHead::Complete("POST /x HTTP/1.1\r\nContent-Length: 3\r\n\r\n".to_string())
    );
}

#[test]
fn a_head_that_never_ends_is_given_up_on() {
    let started = Instant::now();
    assert_eq!(
        peek(
            vec![b"GET / HTT".to_vec()],
            Duration::ZERO,
            Duration::from_secs(1)
        ),
        PeekedHead::Partial
    );
    assert_eq!(
        peek(vec![], Duration::ZERO, Duration::from_millis(100)),
        PeekedHead::Nothing
    );
    assert!(
        started.elapsed() < Duration::from_secs(10),
        "each look ended at its deadline"
    );
    let mut long = b"GET / HTTP/1.1\r\nX-Pad: ".to_vec();
    long.resize(WS_HEAD_MAX_BYTES + 1, b'a');
    assert_eq!(
        peek(vec![long], Duration::ZERO, Duration::from_secs(5)),
        PeekedHead::TooLarge
    );
}

#[test]
fn seventy_stray_requests_each_get_a_404_and_leave_the_log_pool_empty() {
    // The outage in one test. Sixty-four of these used to fill the log viewer pool for ten minutes
    // and the sixty-fifth was dropped with nothing written.
    let _lock = lock_conn_tests();
    assert_eq!(counters(), IDLE, "clean start");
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
        // The answer to a HEAD request ends at its headers.
        let body = if request.starts_with(b"HEAD ") {
            ""
        } else {
            "not found\n"
        };
        assert_eq!(answer.body(), body, "{what}");
        assert!(ev_rx.try_recv().is_err(), "{what}: no link was opened");
        assert_eq!(counters(), IDLE, "{what}: no slot is kept afterwards");
    }

    // The whole pool is still there for people who want the log.
    let viewers: Vec<_> = (0..MAX_LOG_CONNS).map(|_| admit_log_conn()).collect();
    assert!(
        viewers.iter().all(Option::is_some),
        "every log viewer slot is free after the strays"
    );

    // And with every viewer slot taken, a stray request is still told 404: it never asks for one.
    let (ev_tx, _ev_rx) = event_channel();
    let answer = ask_front_door(strays[0], ev_tx);
    assert_eq!(answer.status_line(), "HTTP/1.1 404 Not Found");
    answer.assert_complete("a stray request at a full log pool");
    assert_eq!(counters(), (0, MAX_LOG_CONNS, 0, 0));
    drop(viewers);
    assert_eq!(counters(), IDLE);
}

#[test]
fn a_refusal_in_progress_still_counts_against_the_pending_budget() {
    // The client keeps its side open, so the refusal sits in its linger. The pending slot must
    // still be taken then: refusals may not pile up outside every budget.
    let _lock = lock_conn_tests();
    assert_eq!(counters(), IDLE, "clean start");
    let pending = admit_ws_pending().expect("a pending slot");
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let mut client = TcpStream::connect(addr).unwrap();
    client
        .write_all(b"GET /.env HTTP/1.1\r\nHost: x\r\n\r\n")
        .unwrap();
    let (sock, _) = listener.accept().unwrap();
    let (ev_tx, _ev_rx) = event_channel();
    let worker = std::thread::spawn(move || admit_and_serve_ws(sock, pending, &ev_tx));
    // Once the status line is here the worker is past its write and inside the linger.
    client
        .set_read_timeout(Some(Duration::from_secs(10)))
        .unwrap();
    let mut first = [0u8; 12];
    client.read_exact(&mut first).unwrap();
    assert_eq!(&first, b"HTTP/1.1 404");
    assert_eq!(
        counters(),
        (0, 0, 1, 0),
        "the pending slot is kept while the answer is being finished"
    );
    drop(client);
    worker.join().unwrap();
    assert_eq!(counters(), IDLE, "and given back after");
}

#[test]
fn a_full_log_pool_answers_503_and_does_not_drop_the_request() {
    let _lock = lock_conn_tests();
    assert_eq!(counters(), IDLE, "clean start");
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
            (0, MAX_LOG_CONNS, 0, 0),
            "{what}: the refusal neither took nor leaked a slot"
        );
    }
    drop(viewers);
    assert_eq!(counters(), IDLE);
}

#[test]
fn an_upgrade_at_a_full_mesh_cap_answers_503() {
    let _lock = lock_conn_tests();
    assert_eq!(counters(), IDLE, "clean start");
    let links: Vec<_> = (0..MAX_CONNS)
        .map(|_| admit_conn().expect("a mesh slot"))
        .collect();
    let (ev_tx, ev_rx) = event_channel();
    let answer = ask_front_door(UPGRADE, ev_tx);
    assert_eq!(answer.status_line(), "HTTP/1.1 503 Service Unavailable");
    answer.assert_complete("an upgrade at a full mesh cap");
    assert_eq!(answer.header("Retry-After").as_deref(), Some("30"));
    assert!(ev_rx.try_recv().is_err(), "no link was opened");
    assert_eq!(counters(), (MAX_CONNS, 0, 0, 0), "no slot taken or leaked");
    drop(links);
    assert_eq!(counters(), IDLE);
}

#[test]
fn an_upgrade_while_the_relay_cannot_take_custody_answers_503() {
    let _lock = lock_conn_tests();
    assert_eq!(counters(), IDLE, "clean start");
    let (ev_tx, ev_rx) = event_channel_with_durability(DurabilityHandle::not_ready());
    let answer = ask_front_door(UPGRADE, ev_tx);
    assert_eq!(answer.status_line(), "HTTP/1.1 503 Service Unavailable");
    answer.assert_complete("an upgrade while the relay cannot take custody");
    assert_eq!(answer.header("Retry-After").as_deref(), Some("5"));
    assert_eq!(answer.body(), "the relay is not ready\n");
    assert!(ev_rx.try_recv().is_err(), "no link was opened");
    assert_eq!(counters(), IDLE, "no slot is kept afterwards");
}

#[test]
fn an_upgrade_that_is_not_a_valid_handshake_answers_400_and_frees_its_slot() {
    // tungstenite turns each of these down before it writes anything.
    let _lock = lock_conn_tests();
    assert_eq!(counters(), IDLE, "clean start");
    let mut with_junk = UPGRADE.to_vec();
    with_junk.extend_from_slice(b"junk after the head");
    // tungstenite reads 124 headers and fails on more. That failure is not a protocol error in its
    // own terms, and the request still has to be answered.
    let mut many_headers = UPGRADE[..UPGRADE.len() - 2].to_vec();
    for n in 0..130 {
        many_headers.extend_from_slice(format!("X-Pad-{n}: a\r\n").as_bytes());
    }
    many_headers.extend_from_slice(b"\r\n");
    let cases: [(&str, Vec<u8>); 5] = [
        (
            "no key",
            b"GET / HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n"
                .to_vec(),
        ),
        (
            "HTTP/1.0",
            String::from_utf8_lossy(UPGRADE)
                .replace("HTTP/1.1", "HTTP/1.0")
                .into_bytes(),
        ),
        (
            "a POST",
            String::from_utf8_lossy(UPGRADE)
                .replace("GET /", "POST /")
                .into_bytes(),
        ),
        ("bytes after the head", with_junk),
        ("more headers than tungstenite reads", many_headers),
    ];
    for (what, request) in cases {
        let (ev_tx, ev_rx) = event_channel();
        let answer = ask_front_door(&request, ev_tx);
        assert_eq!(answer.status_line(), "HTTP/1.1 400 Bad Request", "{what}");
        answer.assert_complete(what);
        assert_eq!(answer.body(), "not a valid websocket upgrade\n", "{what}");
        assert!(ev_rx.try_recv().is_err(), "{what}: no link was opened");
        assert_eq!(
            counters(),
            IDLE,
            "{what}: the mesh slot it was charged came back"
        );
    }
}

#[test]
fn a_valid_upgrade_still_opens_a_link() {
    // The handshake borrows the socket now. A real client must still get its 101 and a link.
    let _lock = lock_conn_tests();
    assert_eq!(counters(), IDLE, "clean start");
    let pending = admit_ws_pending().expect("a pending slot");
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let (ev_tx, ev_rx) = event_channel();
    let server = std::thread::spawn(move || {
        let (sock, _) = listener.accept().unwrap();
        admit_and_serve_ws(sock, pending, &ev_tx);
    });
    let stream = TcpStream::connect(addr).unwrap();
    let (mut ws, response) =
        tungstenite::client(format!("ws://127.0.0.1:{}/any/path", addr.port()), stream).unwrap();
    assert_eq!(response.status().as_u16(), 101);
    // Kept until the link is closed: the event carries the link's outgoing channel, and the link
    // ends when that is dropped.
    let up = ev_rx.recv_timeout(Duration::from_secs(5));
    assert!(
        matches!(up, Ok(Ev::Up(..))),
        "the driver is told a link came up"
    );
    assert_eq!(
        counters(),
        (1, 0, 0, 0),
        "it has a mesh slot and no pending one"
    );
    ws.close(None).unwrap();
    let _ = ws.flush();
    drop(ws);
    server.join().unwrap();
    drop(up);
    assert_eq!(counters(), IDLE);
}

#[test]
fn the_pending_shed_is_answered_by_a_worker_and_the_accept_loop_does_not_wait() {
    let _lock = lock_conn_tests();
    assert_eq!(counters(), IDLE, "clean start");
    let pending: Vec<_> = (0..MAX_WS_PENDING)
        .map(|_| admit_ws_pending().expect("a pending slot"))
        .collect();
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    // A whole request is on the socket, unread, when the relay sheds it.
    let mut client = TcpStream::connect(addr).unwrap();
    client
        .write_all(b"POST /x HTTP/1.1\r\nHost: x\r\nContent-Length: 3\r\n\r\nabc")
        .unwrap();
    let (sock, _) = listener.accept().unwrap();
    let (ev_tx, ev_rx) = event_channel();
    // The client stays connected, so an answer given on this thread would take the whole linger.
    let started = Instant::now();
    dispatch_ws_accept(sock, &ev_tx);
    assert!(
        started.elapsed() < REFUSAL_LINGER - Duration::from_millis(50),
        "the accept loop did not wait on the client"
    );
    let answer = Answer::read_from(&mut client);
    assert_eq!(answer.status_line(), "HTTP/1.1 503 Service Unavailable");
    answer.assert_complete("the pending shed");
    assert_eq!(answer.header("Retry-After").as_deref(), Some("5"));
    assert_eq!(answer.body(), "the relay is busy\n");
    assert!(ev_rx.try_recv().is_err(), "no link was opened");
    drop(client);
    // The worker gives its slot back once the client has closed.
    let waited = Instant::now();
    while ACTIVE_SHED_ANSWERS.load(Ordering::SeqCst) != 0 {
        assert!(
            waited.elapsed() < Duration::from_secs(5),
            "the shed worker ended"
        );
        std::thread::sleep(Duration::from_millis(5));
    }
    assert_eq!(counters(), (0, 0, MAX_WS_PENDING, 0), "no slot leaked");

    // With every shed worker busy as well, the accept loop still writes the answer itself.
    let answering: Vec<_> = (0..MAX_SHED_ANSWERS)
        .map(|_| admit_shed_answer().expect("a shed answer slot"))
        .collect();
    let mut client = TcpStream::connect(addr).unwrap();
    let (sock, _) = listener.accept().unwrap();
    dispatch_ws_accept(sock, &ev_tx);
    let answer = Answer::read_from(&mut client);
    assert_eq!(answer.status_line(), "HTTP/1.1 503 Service Unavailable");
    assert_eq!(answer.body(), "the relay is busy\n");
    drop(answering);
    drop(pending);
    assert_eq!(counters(), IDLE);
}

#[test]
fn a_refused_client_that_never_closes_cannot_keep_the_thread() {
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
    refuse_http(sock, HttpRefusal::NotFound, false);
    let took = started.elapsed();
    assert!(
        took >= REFUSAL_LINGER - Duration::from_millis(50),
        "it waited for the client to close: {took:?}"
    );
    assert!(
        took < REFUSAL_LINGER + Duration::from_secs(5),
        "refuse_http returned after {took:?} with the client still connected"
    );
    let answer = Answer::read_from(&mut client);
    assert_eq!(answer.status_line(), "HTTP/1.1 404 Not Found");
    answer.assert_complete("a refusal to a client that stays");
}

#[test]
fn a_refused_client_that_keeps_sending_cannot_stretch_the_wait() {
    // Each read waits for what is left of the linger and no longer, so a client that sends a byte
    // now and then is let go of at the same moment as one that sends nothing.
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let client = std::thread::spawn(move || {
        let mut client = TcpStream::connect(addr).unwrap();
        client
            .write_all(b"POST /x HTTP/1.1\r\nHost: x\r\nContent-Length: 999\r\n\r\n")
            .unwrap();
        // A byte every 50 ms for four seconds, or until the relay has closed.
        for _ in 0..80 {
            if client.write_all(b"a").is_err() {
                break;
            }
            std::thread::sleep(Duration::from_millis(50));
        }
    });
    let (sock, _) = listener.accept().unwrap();
    let started = Instant::now();
    refuse_http(sock, HttpRefusal::NotFound, false);
    let took = started.elapsed();
    client.join().unwrap();
    assert!(
        took >= REFUSAL_LINGER - Duration::from_millis(50),
        "it read what the client sent until the linger ran out: {took:?}"
    );
    assert!(
        took < REFUSAL_LINGER + Duration::from_millis(1500),
        "refuse_http returned after {took:?} while the client kept sending"
    );
}

#[test]
fn every_refusal_is_a_complete_http_answer() {
    for refusal in [
        HttpRefusal::NotFound,
        HttpRefusal::BadRequest,
        HttpRefusal::HeadTimeout,
        HttpRefusal::HeadTooLarge,
        HttpRefusal::LogViewersFull,
        HttpRefusal::MeshFull,
        HttpRefusal::NotReady,
        HttpRefusal::Busy,
        HttpRefusal::BadUpgrade,
    ] {
        for head_only in [false, true] {
            let text = refusal_response(refusal, head_only);
            let (head, body) = text
                .split_once("\r\n\r\n")
                .expect("a blank line ends the head");
            assert!(head.starts_with("HTTP/1.1 "), "{refusal:?}: {head:?}");
            assert!(
                head.contains(&format!("\r\nContent-Length: {}\r\n", body.len())),
                "{refusal:?}: the declared length is the body's: {head:?}"
            );
            assert!(head.ends_with("\r\nConnection: close"), "{refusal:?}");
            let expected = if head_only { "" } else { refusal.body() };
            assert_eq!(body, expected, "{refusal:?}, head only {head_only}");
            let unavailable = head.starts_with("HTTP/1.1 503 ");
            assert_eq!(
                head.contains("\r\nRetry-After: "),
                unavailable,
                "{refusal:?}: a 503 says when to come back, and nothing else does"
            );
        }
    }
}
