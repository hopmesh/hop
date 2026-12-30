/// Round-trip proofs: the raw C ABI, `hops://` request/response in-process and
/// over real TCP + WSS bearers, base58 addressing, reach-record sign/verify, and
/// the full reachable-by-name discovery chain. Needs a built libhop
/// (`cargo build -p hop`, or `HOP_LIBDIR`).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:hop_endpoint/hop_endpoint.dart';
import 'package:test/test.dart';

import 'dev_tls.dart';

const _fastTick = Duration(milliseconds: 5);

void main() {
  group('raw C ABI', () {
    late HopFfi ffi;

    setUpAll(() => ffi = HopFfi.open());

    test('ABI version matches the header the wrapper was built against', () {
      // HopFfi.open() asserts it; reaching here means the assert passed.
      expect(hopAbiVersion, 8);
    });

    test('TLS reach record carries the matching contact code', () {
      final node = ffi.nodeNew();
      try {
        ffi.tick(node, DateTime.now().millisecondsSinceEpoch);
        final record =
            ffi.signReach(node, 'wss://example.test/_hop', 3600, tls: true);
        final address = ffi.legacyAddress(node);
        final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        expect(ffi.tlsReachContactCode(record, address, now),
            ffi.contactCode(node));
        expect(ffi.tlsReachContactCode(record, Uint8List(32), now), isNull);
      } finally {
        ffi.nodeFree(node);
      }
    });

    test('contact code and identity event', () {
      final alice = ffi.nodeNew();
      final bob = ffi.nodeNew();
      try {
        final address = ffi.learnContactCode(bob, ffi.contactCode(alice));
        expect(address, ffi.address(alice));
        expect(ffi.resolveAddress(bob, address), ffi.legacyAddress(alice));
        final event = ffi.pollIdentityEvents(bob).single;
        expect(event.kind, 'moved');
        expect(event.newAddress, address);
        expect(ffi.acceptIdentityEvent(bob, event.id), isTrue);
        expect(ffi.pollIdentityEvents(bob), isEmpty);
      } finally {
        ffi.nodeFree(alice);
        ffi.nodeFree(bob);
      }
    });

    test('every fixed-width argument requires exactly 32 bytes', () {
      final node = ffi.nodeNew();
      try {
        ffi.tick(node, 1);
        final exact = ffi.address(node);
        final routingKey = ffi.legacyAddress(node);
        for (final size in [0, 1, 31, 33]) {
          final bad = Uint8List(size);
          expect(() => ffi.acceptInbox(node, bad), throwsArgumentError);
          expect(() => ffi.clusterJoin(node, bad), throwsArgumentError);
          expect(
            () => ffi.sendServiceRequest(node, bad, 'svc', 'get', Uint8List(0)),
            throwsArgumentError,
          );
          expect(
            () => ffi.sendServiceResponse(node, bad, exact, 200, Uint8List(0)),
            throwsArgumentError,
          );
          expect(
            () => ffi.sendServiceResponse(node, exact, bad, 200, Uint8List(0)),
            throwsArgumentError,
          );
          expect(() => ffi.toBase58(bad), throwsArgumentError);
        }
        expect(ffi.acceptInbox(node, exact), isFalse);
        ffi.clusterJoin(node, exact);
        expect(
          ffi
              .sendServiceRequest(node, routingKey, 'svc', 'get', Uint8List(0))
              .length,
          32,
        );
        expect(
          ffi.sendServiceResponse(node, routingKey, exact, 200, Uint8List(0)),
          isTrue,
        );
        expect(ffi.toBase58(exact), isNotEmpty);
      } finally {
        ffi.nodeFree(node);
      }
    });

    test('base58 round-trips an address', () {
      final node = ffi.nodeNew();
      try {
        final addr = ffi.address(node);
        final b58 = ffi.toBase58(addr);
        expect(ffi.fromBase58(b58), addr);
        expect(() => ffi.fromBase58('not-an-address!!'), throwsArgumentError);
      } finally {
        ffi.nodeFree(node);
      }
    });

    test('reach record signs and verifies against its own address', () {
      final node = ffi.nodeNew();
      try {
        ffi.tick(node, DateTime.now().millisecondsSinceEpoch);
        final record = ffi.signReach(node, 'wss://example.test/_hop', 3600);
        expect(record, isNotEmpty);
        final info = ffi.verifyReach(
          record,
          DateTime.now().millisecondsSinceEpoch ~/ 1000,
        );
        expect(info, isNotNull);
        expect(info!.endpoint, 'wss://example.test/_hop');
        expect(info.address, ffi.legacyAddress(node));
      } finally {
        ffi.nodeFree(node);
      }
    });
  });

  group('endpoint', () {
    test('rejects a non-32-byte identity key', () {
      expect(() => HopEndpoint(key: Uint8List(31)), throwsArgumentError);
    });

    test('in-process request/response round trip', () async {
      final server = HopEndpoint(tick: _fastTick);
      final client = HopEndpoint(tick: _fastTick);
      server.on('acme/orders', (req) => 'got:${req.text}');
      client.learnContactCode(server.contactCode);
      server.learnContactCode(client.contactCode);
      connectInProcess(server, client);
      try {
        final resp = await client.request(
          server.addressBytes,
          'acme/orders',
          'create',
          args: 'temp=21',
          timeout: const Duration(seconds: 20),
        );
        expect(resp.status, 200);
        expect(resp.text, 'got:temp=21');
      } finally {
        server.close();
        client.close();
      }
    });

    test('TCP bearer request/response round trip', () async {
      final server = HopEndpoint(tick: _fastTick);
      server.on('acme/orders',
          (req) => HopResponse.json(201, {'got': req.json['part']}));
      final listener = await listen(server, 0);
      final port = listener.port;
      final client = HopEndpoint(tick: _fastTick);
      await dial(client, '127.0.0.1', port);
      try {
        // A contact code is all the caller needs; the args go as JSON.
        final resp = await client.request(
          server.contactCode,
          'acme/orders',
          'create',
          args: {'part': 'belt-a42'},
          timeout: const Duration(seconds: 20),
        );
        expect(resp.status, 201);
        expect(resp.json, {'got': 'belt-a42'});
      } finally {
        server.close();
        client.close();
      }
    });

    test('a handler that keeps throwing runs 3 times, then answers 500',
        () async {
      final errors = <Object>[];
      final server = HopEndpoint(
        tick: _fastTick,
        onError: (e, _) => errors.add(e),
      );
      var attempts = 0;
      var unencodable = 0;
      server.on('svc/bad', (req) {
        attempts++;
        throw StateError('secret detail');
      });
      server.on('svc/unencodable', (req) {
        unencodable++;
        return Object();
      });
      final client = HopEndpoint(tick: _fastTick);
      server.learnContactCode(client.contactCode);
      connectInProcess(server, client);
      try {
        final started = DateTime.now();
        final resp = await client.request(server.contactCode, 'svc/bad', 'go');
        expect(resp.status, 500);
        expect(resp.text, 'the handler failed');
        expect(attempts, 3);
        expect(errors.whereType<StateError>(), hasLength(3));
        // The third attempt waits a second.
        expect(DateTime.now().difference(started).inMilliseconds,
            greaterThanOrEqualTo(1000));

        // A value that cannot be encoded is not worth a retry.
        final second =
            await client.request(server.contactCode, 'svc/unencodable', 'go');
        expect(second.status, 500);
        expect(second.text, 'the handler failed');
        expect(unencodable, 1);
      } finally {
        server.close();
        client.close();
      }
    });

    test('a returned value is the reply, and every reply frees its request',
        () async {
      final server = HopEndpoint(tick: _fastTick);
      server.on('svc/nothing', (req) {});
      server.on('svc/map', (req) async => {'n': req.json});
      final client = HopEndpoint(tick: _fastTick);
      server.learnContactCode(client.contactCode);
      connectInProcess(server, client);
      try {
        final nothing =
            await client.request(server.contactCode, 'svc/nothing', 'go');
        expect(nothing.status, 204);
        expect(nothing.body, isEmpty);
        // More than core's 64 queued items per sender: a request or response
        // left unaccepted on either side would stall this.
        for (var i = 0; i < 70; i++) {
          final resp = await client.request(server.contactCode, 'svc/map', 'go',
              args: [i.toString()]);
          expect(resp.status, 200);
          expect(resp.json, {
            'n': [i.toString()]
          });
        }
      } finally {
        server.close();
        client.close();
      }
    });

    test('an unknown service is 404, unless a handler appears in time',
        () async {
      final server = HopEndpoint(tick: _fastTick);
      server.on('svc/known', (req) => 'ok');
      final client = HopEndpoint(tick: _fastTick);
      server.learnContactCode(client.contactCode);
      connectInProcess(server, client);
      try {
        final missing = client.request(server.contactCode, 'svc/missing', 'go');
        final late = client.request(server.contactCode, 'svc/late', 'go');
        await Future<void>.delayed(const Duration(milliseconds: 500));
        server.on('svc/late', (req) => 'registered late');
        expect((await late).text, 'registered late');
        final resp = await missing;
        expect(resp.status, 404);
        expect(resp.text, 'no such service');
      } finally {
        server.close();
        client.close();
      }
    });

    test('a reply libhop refuses is logged once and the handler is not rerun',
        () async {
      final errors = <Object>[];
      final server = HopEndpoint(
        tick: _fastTick,
        onError: (e, _) => errors.add(e),
      );
      var runs = 0;
      server.on('svc/huge', (req) {
        runs++;
        return Uint8List(17 << 20);
      });
      final client = HopEndpoint(tick: _fastTick);
      server.learnContactCode(client.contactCode);
      connectInProcess(server, client);
      try {
        await expectLater(
          client.request(server.contactCode, 'svc/huge', 'go',
              timeout: const Duration(seconds: 1)),
          throwsA(isA<HopTimeoutException>()),
        );
        expect(runs, 1);
        expect(errors, hasLength(1));
      } finally {
        server.close();
        client.close();
      }
    });

    test('a timeout carries the request id, and late replies are dropped',
        () async {
      var handled = 0;
      final server = HopEndpoint(tick: _fastTick);
      server.on('svc/echo', (req) {
        handled++;
        return req.text;
      });
      final client = HopEndpoint(tick: _fastTick);
      server.learnContactCode(client.contactCode);
      connectInProcess(server, client);
      try {
        // More late replies than core queues per sender: they must be dropped,
        // or the last call would never get its own.
        for (var i = 0; i < 70; i++) {
          try {
            await client.request(server.contactCode, 'svc/echo', 'go',
                timeout: Duration.zero);
            fail('expected a timeout');
          } on HopTimeoutException catch (e) {
            expect(e.requestId, hasLength(32));
          }
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        await Future<void>.delayed(const Duration(milliseconds: 500));
        // The requests were not cancelled by the timeouts.
        expect(handled, 70);
        final resp = await client.request(server.contactCode, 'svc/echo', 'go',
            args: 'after');
        expect(resp.text, 'after');
      } finally {
        server.close();
        client.close();
      }
    });

    test(
      'service request throwing handler leaves request queued for redelivery (ABI-002)',
      () async {
        final errors = <Object>[];
        final server = HopEndpoint(
          tick: _fastTick,
          onError: (e, _) => errors.add(e),
        );
        var attempts = 0;
        final firstAttemptDone = Completer<void>();

        server.on('flaky', (req) {
          attempts++;
          if (attempts == 1) {
            if (!firstAttemptDone.isCompleted) firstAttemptDone.complete();
            throw StateError('handler failed on attempt 1');
          }
          return 'recovered';
        });

        final client = HopEndpoint(tick: _fastTick);
        client.learnContactCode(server.contactCode);
        server.learnContactCode(client.contactCode);
        connectInProcess(server, client);

        try {
          final reqFuture = client.request(
            server.addressBytes,
            'flaky',
            'call',
            args: 'test',
            timeout: const Duration(seconds: 3),
          );

          await firstAttemptDone.future;
          expect(attempts, 1);

          final resp = await reqFuture;
          expect(
            attempts,
            2,
            reason: 'request was redelivered after throwing handler',
          );
          expect(resp.status, 200);
          expect(resp.text, 'recovered');
        } finally {
          server.close();
          client.close();
        }
      },
    );
    test(
      'a request with an async handler taking 200ms is not redispatched during 50ms pump intervals (ABI-017)',
      () async {
        var dispatchCount = 0;
        final server = HopEndpoint(tick: const Duration(milliseconds: 50));
        server.on('acme/slow', (req) async {
          dispatchCount++;
          await Future<void>.delayed(const Duration(milliseconds: 200));
          return 'done';
        });

        final client = HopEndpoint(tick: const Duration(milliseconds: 50));
        client.learnContactCode(server.contactCode);
        server.learnContactCode(client.contactCode);
        connectInProcess(server, client);

        try {
          final resp = await client.request(
            server.addressBytes,
            'acme/slow',
            'action',
            timeout: const Duration(seconds: 5),
          );
          expect(resp.status, 200);
          expect(resp.text, 'done');
          expect(dispatchCount, 1);
        } finally {
          server.close();
          client.close();
        }
      },
    );

    test('cluster join + quorum bindings resolve and chain', () {
      final e = HopEndpoint(
        tick: _fastTick,
        cluster: 'shared-passphrase',
        quorum: 3,
      );
      try {
        expect(e.clusterMembers, 1);
        expect(identical(e.clusterQuorum(2), e), isTrue);
      } finally {
        e.close();
      }
    });

    test('public calls fail deterministically after close', () async {
      final e = HopEndpoint(tick: _fastTick);
      final addr = e.addressBytes;
      e.close();
      expect(() => e.address, throwsStateError);
      expect(() => e.addressBytes, throwsStateError);
      expect(() => e.on('svc', (_) {}), throwsStateError);
      expect(() => e.clusterMembers, throwsStateError);
      expect(() => e.signReach('wss://x.test/_hop'), throwsStateError);
      expect(
        () => e.request(
          addr,
          'svc',
          'get',
          timeout: const Duration(milliseconds: 10),
        ),
        throwsStateError,
      );
    });

    test('endpoint with dbPath persists state across restart (ABI-003)',
        () async {
      final tempDir = Directory.systemTemp.createTempSync(
        'hop-flutter-restart',
      );
      final dbPath = '${tempDir.path}/node.db';
      final secret = Uint8List(32);
      for (var i = 0; i < 32; i++) {
        secret[i] = i + 1;
      }

      // Step 1: Open with dbPath, verify isPersistent, mark state handled in cluster.
      final e1 = HopEndpoint(
        tick: _fastTick,
        key: secret,
        dbPath: dbPath,
        cluster: 'shared-passphrase',
      );
      expect(e1.isPersistent, isTrue);

      final from = Uint8List(32)..[0] = 0xAA;
      final reqId = Uint8List(32)..[0] = 0xBB;

      e1.clusterMarkDone(from, reqId);
      expect(e1.clusterWouldDrop(from, reqId), isTrue);
      e1.close();

      // Step 2: Reopen with same dbPath and key, verify persistence and state recovery.
      final e2 = HopEndpoint(
        tick: _fastTick,
        key: secret,
        dbPath: dbPath,
        cluster: 'shared-passphrase',
      );
      try {
        expect(e2.isPersistent, isTrue);
        expect(
          e2.clusterWouldDrop(from, reqId),
          isTrue,
          reason: 'persisted handled claim was not recovered after restart',
        );
      } finally {
        e2.close();
        tempDir.deleteSync(recursive: true);
      }
    });
  });

  group('WSS discovery', () {
    test('dial-by-name resolves, verifies, dials, and round-trips', () async {
      final context = devServerContext();
      if (context == null) {
        markTestSkipped(
          'openssl unavailable; skipping the TLS discovery proof',
        );
        return;
      }
      final server = HopEndpoint(tick: _fastTick);
      server.on('acme/orders', (req) => {'echo': req.text});
      final http = await server.attach(
        port: 0,
        context: context,
        publicUrl: 'wss://localhost/_hop',
        host: '127.0.0.1',
      );
      // The published reach record binds a hostless "wss://localhost/_hop"; dial
      // the real ephemeral port directly while resolving discovery over HTTPS.
      final port = http.port;
      final client = HopEndpoint(tick: _fastTick);
      try {
        final resolved = await resolve(
          client,
          'https://localhost:$port',
          insecureTls: true,
        );
        expect(
            resolved.address, server.addressBase58(server.legacyAddressBytes));
        await dialWss(client, 'wss://localhost:$port/_hop', insecureTls: true);
        final resp = await client.request(
          resolved.address,
          'acme/orders',
          'create',
          args: 'hi',
          timeout: const Duration(seconds: 20),
        );
        expect(resp.status, 200);
        expect(jsonDecode(resp.text)['echo'], 'hi');
      } finally {
        server.close();
        client.close();
      }
    });
  });
}
