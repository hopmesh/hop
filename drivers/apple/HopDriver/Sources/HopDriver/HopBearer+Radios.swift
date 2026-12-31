// HopBearer - the device/radio/network I/O surface, split out of HopBearer.swift (cov/apple-driver).
//
// EVERYTHING here drives a real radio or a live network socket and therefore cannot run under a headless
// macOS `swift test` (no BLE/Wi-Fi peer, no reachable hops:// endpoint, no well-known fetch, no UIKit app
// state): the Wi-Fi (MultipeerConnectivity) bearer + its session/advertiser/browser delegates, the shared-
// BearerManager link callbacks, the direct hops:// endpoint WebSocket dialer + its URLSession delegate, the
// hops:// request senders, the well-known reach-record fetch, and the local user-notification post. It is exercised
// by the on-device / cross-platform workflow (testkit + the hopmac/relaymac headless clients + real
// devices), NOT by unit tests. It is deliberately isolated in its own file so the coverage gate can exclude
// it from HopBearer's denominator via `-ignore-filename-regex` (the pure node-driving + snapshot-mapping +
// persistence logic in HopBearer.swift is what the unit suite covers to the floor). Behavior is unchanged:
// these are the same methods/extensions, moved verbatim; the stored properties they touch stay on the class
// and were widened from `private` to `internal` so this sibling file can reach them.

import Foundation
import HopContract
import HopFFIBindings
import MultipeerConnectivity
import Network
import UserNotifications

#if canImport(UIKit)
    import UIKit
#endif

/// A one-shot, no-redirect URLSession delegate that caps a reach-record response while it streams.
private final class ReachRecordLoader: NSObject, URLSessionDataDelegate, URLSessionTaskDelegate {
    private let expectedURL: URL
    private let completion: (Data) -> Void
    private var received = Data()
    private var response: URLResponse?
    private var rejected = false
    private var finished = false
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 20
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    init(url: URL, completion: @escaping (Data) -> Void) {
        self.expectedURL = url
        self.completion = completion
    }

    func start() {
        var request = URLRequest(url: expectedURL)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        session.dataTask(with: request).resume()
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        rejected = true
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        self.response = response
        guard let http = response as? HTTPURLResponse,
            http.url == expectedURL,
            http.statusCode == 200,
            http.mimeType?.lowercased() == "application/json",
            http.allHeaderFields.reduce(
                0,
                { total, item in
                    total + String(describing: item.key).utf8.count
                        + String(describing: item.value).utf8.count + 4
                }) <= HopBearer.hnsMaxHeaderBytes,
            response.expectedContentLength < 0
                || response.expectedContentLength <= Int64(HopBearer.hnsMaxBodyBytes)
        else {
            rejected = true
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !rejected else { return }
        if received.count > HopBearer.hnsMaxBodyBytes - data.count {
            rejected = true
            dataTask.cancel()
            return
        }
        received.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?)
    {
        guard !finished else { return }
        finished = true
        let record =
            error == nil && !rejected
            ? HopBearer.validatedReachRecord(
                data: received, response: response, expectedURL: expectedURL)
            : Data()
        completion(record)
        session.finishTasksAndInvalidate()
    }
}

extension HopBearer {

    // MARK: - Wi-Fi (MultipeerConnectivity) bearer

    /// Stand up the Wi-Fi bearer: advertise + browse for nearby Hop peers and shuttle
    /// the node's frames over a `MCSession`, exactly like the BLE bearer but a
    /// different medium (DESIGN.md §26). Encryption is left to Hop's Noise layer.
    /// Bring the Multipeer transport up. The session/advertiser/browser now live in the
    /// MultipeerBearer package; the driver only forwards the private-mode setting, because §39
    /// private mode means "do not broadcast presence" and MC advertises a Bonjour name.
    func startWiFi() {
        mcBearer.setAdvertising(!privateMode)
    }

    /// Re-attempt advertise/browse and clear the blocked flag. MultipeerConnectivity errors out while
    /// the Local Network prompt is still pending, so the host calls this on foreground to recover once
    /// the user grants permission, with no relaunch.
    func restartWiFi() {
        mcBearer.setAdvertising(!privateMode)
        mcBearer.wake()
    }

    // MARK: - Shared BearerManager link callbacks (fire only on a real radio link)

    /// Shared-bearer link up: record the id (so `applyOutgoing` routes it), then drive the node's Noise
    /// handshake through the existing seam (dialer → initiator). Called on the bearer's work queue.
    func bearerLinkUp(_ id: UInt64, role: HopRole) {
        bearerLinksLock.lock()
        bearerLinks.insert(id)
        bearerLinksLock.unlock()
        // apple-06: drive the UI relayStatus from the shared RelayBearer, not the legacy path.
        if bearerMgr.transportName(of: id) == "Relay" {
            bearerLinksLock.lock()
            relayBearerLinkId = id
            bearerLinksLock.unlock()
            onMain { [weak self] in self?.relayStatus = "connected" }
        }
        if let relay = bearerMgr.relayScope(of: id) {
            core.async { [weak self] in self?.node.connectedPrivate(link: id, relay: relay) }
            pump()
        } else {
            linkUp(id, initiator: role == .dialer)
        }
    }

    /// Shared-bearer inbound DATA frame → the node, via the existing seam.
    func bearerDeliver(_ id: UInt64, bytes: Data) {
        deliver(link: id, bytes: bytes)
    }

    /// Shared-bearer link down: forget the id, then tell the node through the existing seam.
    func bearerLinkDown(_ id: UInt64) {
        bearerLinksLock.lock()
        bearerLinks.remove(id)
        let wasRelay = (relayBearerLinkId == id)
        if wasRelay { relayBearerLinkId = nil }
        bearerLinksLock.unlock()
        // apple-06: the shared RelayBearer reconnects with backoff, so its socket dropping means the UI
        // relay indicator should reflect "reconnecting" until the next linkUp, not stay green.
        if wasRelay { onMain { [weak self] in self?.relayStatus = "reconnecting…" } }
        linkDown(id)
    }

    // MARK: - Direct hops:// endpoint links (WebSocket, §30)

    /// Open (or reuse) a direct WS link to a hops:// endpoint at `wss://<domain>/` (DESIGN.md
    /// §30). The endpoint authenticates via Noise as its HNS-published address, becoming a
    /// direct peer; the sealed hops request then delivers straight to it. Returns the link id.
    @discardableResult
    func dialEndpoint(_ domain: String) -> UInt64 {
        if let id = endpointLinkByDomain[domain], endpointWS[id] != nil { return id }
        let id = nextEndpointLinkId
        nextEndpointLinkId += 1
        endpointLinkByDomain[domain] = id
        guard let url = URL(string: "wss://\(domain)/") else { return id }
        let session =
            relaySession
            ?? URLSession(configuration: .default, delegate: self, delegateQueue: .main)
        relaySession = session
        let task = session.webSocketTask(with: url)
        task.maximumMessageSize = 65536
        endpointWS[id] = task
        task.resume()  // node.connected fires in didOpenWithProtocol (we're the initiator)
        receiveEndpoint(id)
        return id
    }

    func receiveEndpoint(_ id: UInt64) {
        endpointWS[id]?.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let message):
                switch message {
                case .data(let d):
                    guard d.count <= 65536 else {
                        self.onMain {
                            self.endpointWS[id]?.cancel(with: .messageTooBig, reason: nil)
                            self.endpointWS[id] = nil
                        }
                        self.linkDown(id)
                        return
                    }
                    self.deliver(link: id, bytes: d)
                    self.receiveEndpoint(id)
                case .string:
                    // PLAT-007: protocol-disallowed text must close/refuse rather than be reinterpreted
                    self.onMain {
                        self.endpointWS[id]?.cancel(with: .unsupportedData, reason: nil)
                        self.endpointWS[id] = nil
                    }
                    self.linkDown(id)
                @unknown default:
                    break
                }
            case .failure:
                self.onMain { self.endpointWS[id] = nil }
                self.linkDown(id)
            }
        }
    }

    /// The endpoint link id whose WS task is `task`, if any (used by the URLSession delegate).
    func endpointLink(for task: URLSessionTask) -> UInt64? {
        endpointWS.first(where: { $0.value === task })?.key
    }

    // MARK: - hops:// request senders (sealed GET over the mesh / a dialed endpoint)

    /// Issue the sealed hops:// GET to a resolved endpoint and remember the request id so
    /// the response can be matched back (DESIGN.md §30). Runs on main; the node send is on core.
    func fireHops(domain: String, path: String, endpoint: Data) {
        // We learned domain↔address from HNS, so label the endpoint by its domain right away
        // (no need to wait for a hop.identify round-trip) - shows in the endpoints list + traces.
        nameByAddr[endpoint] = domain
        // Open a direct link to the endpoint (wss://<domain>) so the sealed request has a path
        // to it - the endpoint doesn't transit our relay (§30). Store-and-forward holds the
        // bundle and delivers it the moment the Noise handshake on this link completes.
        _ = dialEndpointForTest?(domain) ?? dialEndpoint(domain)
        hopsResults[domain] = "fetching…"
        core.async { [weak self] in
            guard let self else { return }
            let id = try? self.node.sendHopsRequest(
                endpoint: endpoint, host: domain,
                method: "GET", url: path,
                body: Data(), maxResp: 8 * 1024 * 1024)
            DispatchQueue.main.async {
                if let id {
                    self.hopsReqs[id] = domain
                } else {
                    self.hopsResults[domain] = "error: could not send request to \(domain)"
                }
                self.pump()
            }
        }
    }

    func fireHopsWeb(
        domain: String, path: String, endpoint: Data,
        completion: @escaping (HopResponse) -> Void
    ) {
        nameByAddr[endpoint] = domain  // label by domain from HNS (no identify needed)
        _ = dialEndpointForTest?(domain) ?? dialEndpoint(domain)  // direct link to the endpoint (§30)
        core.async { [weak self] in
            guard let self else { return }
            let id = try? self.node.sendHopsRequest(
                endpoint: endpoint, host: domain,
                method: "GET", url: path,
                body: Data(), maxResp: 8 * 1024 * 1024)
            DispatchQueue.main.async {
                guard let id else {
                    completion(
                        HopResponse(
                            status: 502, contentType: "text/plain; charset=utf-8",
                            body: Data("could not send request".utf8)))
                    return
                }
                self.hopsWebReqs[id] = completion
                // Fail gracefully if nothing comes back (the request is still held & retried by the
                // node, but the WebView shouldn't spin forever).
                DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
                    guard let self, let done = self.hopsWebReqs.removeValue(forKey: id) else {
                        return
                    }
                    done(
                        HopResponse(
                            status: 504, contentType: "text/plain; charset=utf-8",
                            body: Data("hops timeout for \(domain)\(path)".utf8)))
                }
                self.pump()
            }
        }
    }

    // MARK: - well-known reach-record host resolver hook (§30)

    /// Fetch a domain's `/.well-known/hop` reach record over HTTPS and feed the raw record bytes to
    /// core via `provideReachRecord`. One GET per resolve: the domain's own TLS cert proves the domain,
    /// and the self-certifying reach record served there binds it to a Hop address (core verifies the
    /// signature). Marshals back to the main-driven core queue once the response is in. Any failure
    /// (bad URL, network, non-2xx, malformed body) hands core an empty record, which it negative-caches.
    /// The record parse is the pure `Self.reachRecord(fromWellKnown:)`, unit-tested in HopBearer+Hns.swift.
    func fetchReachRecord(_ domain: String) {
        guard let url = Self.canonicalReachRecordURL(domain: domain) else {
            core.async { [weak self] in
                guard let self else { return }
                self.node.provideReachRecord(domain: domain, record: Data())
                self.pump()
            }
            return
        }
        ReachRecordLoader(url: url) { [weak self] record in
            guard let self else { return }
            self.core.async {  // node access on core
                self.node.provideReachRecord(domain: domain, record: record)
                self.pump()
            }
        }.start()
    }

    // MARK: - Local user notification (UIKit app state)

    func notifyIfBackgrounded(from: String, text: String) {
        guard isFull else { return }  // central-only nodes (hopmac) post no user notifications
        #if canImport(UIKit)
            guard UIApplication.shared.applicationState != .active else { return }
        #endif
        let content = UNMutableNotificationContent()
        content.title = from
        content.body = text
        content.sound = .default
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}

// NOTE: The legacy in-driver BLE transport (the CBPeripheralManagerDelegate / CBCentralManagerDelegate /
// CBPeripheralDelegate extensions: pure-L2CAP HopLink + the GATT-data fallback + advert cycle) was removed
// in the app cutover. The shared BleBearer (HopBearerBle) now owns the whole BLE role for every host.

// MARK: - Wi-Fi bearer delegates (MultipeerConnectivity)

// The MCSessionDelegate / advertiser / browser conformances that lived here moved to
// bearers/apple/HopBearerMultipeer (MultipeerBearer+Radio.swift). Multipeer is now an
// independent bearer registered with BearerManager like BLE/LAN/relay, so the driver no longer
// mints its link ids or owns its session; that is what gives it a runtime toggle.

// NOTE: The iBeacon background-wake MONITOR (a CLLocationManager region monitor) used to live here as a
// facade in the driver. It is now owned entirely by the shared BLE bearer (HopBearerBle.BeaconWake),
// which arms the SAME BEACON_UUID region on start and pokes its own Central.wake() on a region cross.
// The driver keeps no CLLocationManager: monitor AND emission both live in the shared bearer.

// MARK: - Direct hops:// endpoint links (WebSocket, §30)

// apple-r2-01: the cloud relay is the shared RelayBearer only; this delegate now serves ONLY the
// direct hops:// endpoint WS links (dialEndpoint). Any task that is not a known endpoint is ignored.
extension HopBearer: URLSessionWebSocketDelegate {
    public func urlSession(
        _ session: URLSession, webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol protocol: String?
    ) {
        // URLSession delegate queue is `.main` (set when dialing), so this runs on main already.
        guard let id = endpointLink(for: webSocketTask) else { return }  // a hops:// endpoint link (§30)
        linkUp(id, initiator: true)  // dialer = Noise initiator
    }

    public func urlSession(
        _ session: URLSession, webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?
    ) {
        guard let id = endpointLink(for: webSocketTask) else { return }
        endpointWS[id] = nil
        linkDown(id)
    }

    public func urlSession(
        _ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?
    ) {
        guard let id = endpointLink(for: task) else { return }
        endpointWS[id] = nil
        linkDown(id)
    }
}

// MARK: - Shared HopBearers sink adapter

/// Adapts the shared `BearerManager` to HopBearer's existing node seam. Every link from every
/// registered bearer (BLE + LAN) surfaces here in ONE global link-id space and is driven straight into
/// the same `linkUp` / `deliver` / `linkDown` the legacy transports use - so the node sees no difference
/// in which radio a link rode in on. Holds the owner weakly: a bearer stops on its own queue and can
/// still be calling this sink while the owner is released.
final class BearerSink: LinkSink {
    weak var owner: HopBearer?
    init(_ owner: HopBearer) { self.owner = owner }
    func linkUp(_ link: LinkId, role: HopRole, peerId: Data) {
        owner?.bearerLinkUp(link, role: role)
    }
    func linkBytes(_ link: LinkId, _ bytes: Data) { owner?.bearerDeliver(link, bytes: bytes) }
    func linkDown(_ link: LinkId) { owner?.bearerLinkDown(link) }
}
