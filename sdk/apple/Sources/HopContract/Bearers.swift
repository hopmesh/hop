// Bearers, the transport-side kit that ships WITH the Hop SDK so a bearer package depends on nothing
// but `Hop`. It defines the in-process bearer contract (Bearer/LinkSink), the registry/multiplexer
// (BearerManager), and the runtime that binds them to a HopNode (the C ABI). The CROSS-LANGUAGE
// contract is hop.h; this is the small Swift kit that drives it. No transport types appear here;
// a bearer (BLE/LAN/Multipeer/Relay) lives in its own package and only conforms to `Bearer`.

import Foundation

/// A transport link identifier, unique per (re)connection within a Bearer.
public typealias LinkId = UInt64

/// What a Bearer reports to its consumer (the BearerManager). The only seam between a transport and
/// the node multiplexer; it names nothing about BLE/Wi-Fi/sockets.
public protocol LinkSink: AnyObject {
    func linkUp(_ link: LinkId, role: HopRole, peerId: Data)
    func linkBytes(_ link: LinkId, _ bytes: Data)
    func linkDown(_ link: LinkId)
}

/// A transport that discovers peers, forms links, and shuttles application bytes. Implement this in a
/// bearer package and register it with a BearerManager. The bearer owns liveness + one-pipe-per-peer
/// dedup internally; the consumer only sees up / bytes / down and calls `send`.
public protocol Bearer: AnyObject {
    var sink: LinkSink? { get set }
    var transportName: String { get }  // short UI tag ("BT"/"LAN"/"P2P"/"Relay"); cosmetic
    var relayScope: String? { get }
    var preauthDeadlineMs: UInt64 { get }
    func start()
    func stop()
    func send(_ bytes: Data, on link: LinkId)
    func close(_ link: LinkId)
    func authenticated(_ link: LinkId)
}

extension Bearer {
    public var relayScope: String? { nil }
    public var preauthDeadlineMs: UInt64 { 10_000 }
    public func close(_ link: LinkId) {}
    public func authenticated(_ link: LinkId) {}
}

/// The registry + multiplexer. Register bearers, set `sink`, drive everything as one `Bearer`. Mints a
/// process-global LinkId per link and translates each bearer's local id into it, so the consumer keys
/// all state on ONE id space regardless of which radio a link rode in on. (Ported from the proven
/// HopBearerCore registry: same logic, with the SDK's HopRole.)
public final class BearerManager: Bearer {
    public weak var sink: LinkSink?
    public let transportName = "Mesh"

    private let lock = NSLock()
    private let reconcileLock = NSRecursiveLock()
    private let clockMs: () -> UInt64
    private var bearers: [Bearer] = []
    private var lanes: [Lane] = []
    private var nextGlobal: LinkId = 1
    private var toGlobal: [ObjectIdentifier: [LinkId: LinkId]] = [:]
    private var fromGlobal: [LinkId: (Bearer, LinkId)] = [:]
    private var pendingLinks: [LinkId: (Bearer, LinkId)] = [:]
    private var pendingOpenedMs: [LinkId: UInt64] = [:]
    private var securedLinks: Set<LinkId> = []
    public static let preauthDeadlineMs: UInt64 = 10_000
    /// Enablement keyed by `transportName`, NOT by bearer object. Absent means enabled.
    ///
    /// The name is the key because the guarantee is stated per name ("no bearer carrying that
    /// transportName may surface a new linkUp"), and `setEnabled`/`isEnabled`/`bearerStates` are all
    /// addressed by name. Keyed by object identity instead, a bearer registered AFTER its tag was
    /// disabled carried no entry, so it was started by `start()`, its links were accepted by `up()`,
    /// and `bearerStates()` flipped the tag back to true because it ORs over the group: a disabled
    /// transport silently live again, with the UI agreeing that it was on.
    private var disabledNames: Set<String> = []
    /// PLAT-001: bearers whose `stop()` has returned and which have not been started since. Absent
    /// means "not stopped", so a bearer that was never driven through start()/stop() behaves exactly
    /// as before. This is the manager's half of the enablement guarantee: enablement used to be
    /// enforced only when the manager called INTO a bearer (start/stop) and never when a bearer
    /// called BACK, so a link that finished its handshake after stop() re-registered a transport the
    /// user had switched off.
    private var stoppedBearers: Set<ObjectIdentifier> = []
    private var started = false

    public init(
        baseLinkId: LinkId = 1,
        clockMs: @escaping () -> UInt64 = { UInt64(Date().timeIntervalSince1970 * 1000) }
    ) {
        self.nextGlobal = baseLinkId
        self.clockMs = clockMs
    }

    /// Register a bearer. If its `transportName` is currently DISABLED it registers dormant: `start()`
    /// skips it and `up()` refuses its links, until the tag is enabled. Registering into a disabled tag
    /// used to be the hole in the per-name guarantee (see `disabledNames`).
    public func register(_ bearer: Bearer) {
        let lane = Lane(manager: self, bearer: bearer)
        bearer.sink = lane
        lock.lock()
        lanes.append(lane)
        bearers.append(bearer)
        lock.unlock()
    }

    // MARK: - Per-transport enablement
    //
    // Not every integrator wants every radio. A product may ship BLE-only, or let the user turn the
    // relay off to keep traffic off the internet, and that decision has to be revocable at RUNTIME:
    // choosing at registration time would mean an app restart to change your mind.
    //
    // `transportName` is the handle, because it is the identity the consumer already sees (per-peer
    // `xport=` tags, `activeTransports()`) and the only bearer property meaningful outside this file.
    // That promotes it from "cosmetic" to an identifier, so registering two bearers under one name
    // makes them a single addressable group; `setEnabled` deliberately applies to all of them rather
    // than picking one arbitrarily.

    /// Enable or disable the transport `transportName`, which covers EVERY bearer registered under that
    /// name now or later. Returns whether any bearer currently matched. Idempotent.
    ///
    /// Disabling calls each matching bearer's `stop()` and tears down its live links. Stopping alone
    /// would leave the consumer holding links that can never carry bytes again, which is strictly worse
    /// than a closed link: the node would keep choosing a dead path instead of re-offering over another
    /// one. Enabling starts them if the manager itself is started, otherwise they go live on `start()`.
    ///
    /// WHAT IS GUARANTEED THE MOMENT THIS RETURNS, for `enabled == false`: no bearer under this name can
    /// surface a new link to the consumer (`up()` refuses it, so no global id is minted, nothing reaches
    /// `fromGlobal`, `send()` or `activeTransports()`), including a link that was mid-handshake when the
    /// toggle landed and including a bearer registered under the name afterwards.
    ///
    /// WHAT IS NOT GUARANTEED: that the radio is off. `Bearer.stop()` is permitted to finish its hardware
    /// teardown asynchronously, and one in-tree bearer does: the Apple BLE bearer defers its CoreBluetooth
    /// teardown to `bleQueue` (see the drain-window note in `BleBearer+Radio.swift`), so after this call
    /// returns it can still be advertising and scanning until that queue drains. It cannot form a usable
    /// link while doing so. A host that needs true radio silence as a postcondition must get it from the
    /// bearer, not from here.
    @discardableResult
    public func setEnabled(_ transportName: String, _ enabled: Bool) -> Bool {
        lock.lock()
        let matches = bearers.filter { $0.transportName == transportName }
        let isStarted = started
        let wasEnabled = !disabledNames.contains(transportName)
        var toStart: [Bearer] = []
        var toStop: [Bearer] = []
        if wasEnabled != enabled {  // idempotent
            if enabled {
                disabledNames.remove(transportName)
                if isStarted { toStart = matches }
            } else {
                disabledNames.insert(transportName)
                toStop = matches
            }
        }
        lock.unlock()
        // Outside the lock: a bearer's start/stop touches radios and can block.
        for b in toStop { stopAndTearDown(b) }
        for b in toStart { do_start(b) }
        return !matches.isEmpty
    }

    /// Is this transport enabled? False for a name no bearer is registered under.
    public func isEnabled(_ transportName: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard bearers.contains(where: { $0.transportName == transportName }) else { return false }
        return !disabledNames.contains(transportName)
    }

    /// Every registered transport name mapped to its enablement, for a settings UI. One entry per NAME,
    /// which is the unit enablement is keyed by, so two bearers sharing a name cannot disagree.
    public func bearerStates() -> [String: Bool] {
        lock.lock()
        defer { lock.unlock() }
        var out: [String: Bool] = [:]
        for b in bearers { out[b.transportName] = !disabledNames.contains(b.transportName) }
        return out
    }

    /// Stop a bearer and synthesize `linkDown` for every link it still owned, so the consumer's link
    /// table cannot outlive the transport carrying it.
    private func stopAndTearDown(_ bearer: Bearer) {
        do_stop(bearer)
        let oid = ObjectIdentifier(bearer)
        lock.lock()
        let orphans = toGlobal[oid]?.values.sorted() ?? []
        toGlobal[oid] = nil
        for g in orphans {
            fromGlobal[g] = nil
            pendingLinks[g] = nil
            pendingOpenedMs[g] = nil
            securedLinks.remove(g)
        }
        lock.unlock()
        for g in orphans { sink?.linkDown(g) }
    }

    /// Start only the ENABLED bearers. A disabled transport must stay down across a stop/start cycle,
    /// otherwise the setting silently reverts the next time the host restarts the mesh.
    public func start() {
        lock.lock()
        started = true
        let live = bearers.filter { !disabledNames.contains($0.transportName) }
        lock.unlock()
        live.forEach { do_start($0) }
    }

    /// Stop everything, including disabled bearers (already stopped, and `stop()` is idempotent per
    /// bearer). Enablement is preserved, so a later `start()` honours it.
    public func stop() {
        lock.lock()
        started = false
        lock.unlock()
        snapshotBearers().forEach { do_stop($0) }
    }

    // `Bearer.start()`/`stop()` are non-throwing in Swift (unlike the Kotlin kit, where F-10 wraps
    // them), so these are plain forwards. They exist so enablement has ONE call site per direction,
    // which is also where the manager records whether a bearer is currently meant to be running.
    private func do_start(_ b: Bearer) {
        lock.lock()
        stoppedBearers.remove(ObjectIdentifier(b))
        lock.unlock()
        b.start()
    }
    private func do_stop(_ b: Bearer) {
        // Mark BEFORE the call: a bearer can surface a link from another thread while its own stop()
        // is still tearing radios down, and that link must not reach the consumer either.
        lock.lock()
        stoppedBearers.insert(ObjectIdentifier(b))
        lock.unlock()
        b.stop()
    }

    /// PLAT-001: may a link from this bearer reach the consumer right now? False once its TRANSPORT is
    /// disabled (per name, so this holds for a bearer registered after the toggle too) or this bearer
    /// itself has been stopped and not restarted. Callers hold `lock`.
    private func acceptsLinksLocked(_ bearer: Bearer) -> Bool {
        !disabledNames.contains(bearer.transportName)
            && !stoppedBearers.contains(ObjectIdentifier(bearer))
    }

    public func send(_ bytes: Data, on link: LinkId) {
        lock.lock()
        let route = fromGlobal[link]
        lock.unlock()
        guard let (bearer, local) = route else { return }
        bearer.send(bytes, on: local)
    }

    private func snapshotBearers() -> [Bearer] {
        lock.lock()
        defer { lock.unlock() }
        return bearers
    }

    /// The transport tag of the bearer owning `link` (for the consumer's per-peer UI), or nil.
    public func transportName(of link: LinkId) -> String? {
        lock.lock()
        let route = fromGlobal[link]
        lock.unlock()
        return route?.0.transportName
    }

    /// The relay endpoint for a link, or nil for an identified transport.
    public func relayScope(of link: LinkId) -> String? {
        lock.lock()
        let route = fromGlobal[link]
        lock.unlock()
        return route?.0.relayScope
    }

    public func activeTransports() -> [String: Int] {
        lock.lock()
        let routes = Array(fromGlobal.values)
        lock.unlock()
        var out: [String: Int] = [:]
        for (bearer, _) in routes { out[bearer.transportName, default: 0] += 1 }
        return out
    }

    fileprivate func up(_ bearer: Bearer, _ local: LinkId, _ role: HopRole, _ peerId: Data) {
        let oid = ObjectIdentifier(bearer)
        let opened = clockMs()
        lock.lock()
        // PLAT-001: a bearer that is disabled or stopped may still surface a link it had in flight
        // when the toggle landed (a BLE channel that was open but had not yet completed HELLO). Drop
        // it here, the ONE choke point both platforms share: minting a global id for it would put a
        // "disabled" transport back into fromGlobal, make send() route node packets over it, and make
        // activeTransports() disagree with bearerStates(). The bearer's own stop() closes the pipe;
        // this makes sure the consumer never learns about it in the first place.
        guard acceptsLinksLocked(bearer) else {
            lock.unlock()
            return
        }
        let g = nextGlobal
        nextGlobal += 1
        toGlobal[oid, default: [:]][local] = g
        fromGlobal[g] = (bearer, local)
        pendingLinks[g] = (bearer, local)
        pendingOpenedMs[g] = opened
        lock.unlock()
        sink?.linkUp(g, role: role, peerId: peerId)
    }

    fileprivate func bytes(_ bearer: Bearer, _ local: LinkId, _ data: Data) {
        lock.lock()
        let g = toGlobal[ObjectIdentifier(bearer)]?[local]
        lock.unlock()
        guard let g else { return }
        sink?.linkBytes(g, data)
    }

    /// Counts links confirmed up as of the last tick (reconciliation).
    public func securedTransports() -> [String: Int] {
        lock.lock()
        let routes = fromGlobal.compactMap { securedLinks.contains($0.key) ? $0.value : nil }
        lock.unlock()
        var out: [String: Int] = [:]
        for (bearer, _) in routes { out[bearer.transportName, default: 0] += 1 }
        return out
    }

    public func markSecured(_ globalLinkId: LinkId) {
        lock.lock()
        pendingOpenedMs.removeValue(forKey: globalLinkId)
        let route = pendingLinks.removeValue(forKey: globalLinkId)
        lock.unlock()
        if let (bearer, local) = route { bearer.authenticated(local) }
    }

    /// Serialize passes; secured state reflects the last tick (reconciliation). The node runs outside the manager lock.
    public func reconcile(_ isUp: (LinkId) -> Bool) {
        reconcileLock.lock()
        defer { reconcileLock.unlock() }
        lock.lock()
        let links = Array(fromGlobal.keys)
        lock.unlock()
        for id in links {
            let up = isUp(id)
            var authenticated: (Bearer, LinkId)?
            var closed: (Bearer, LinkId)?
            lock.lock()
            if fromGlobal[id] != nil {
                if up && securedLinks.insert(id).inserted {
                    authenticated = pendingLinks.removeValue(forKey: id)
                    pendingOpenedMs.removeValue(forKey: id)
                } else if !up && securedLinks.contains(id) {
                    closed = removeLinkLocked(id)
                }
            }
            lock.unlock()
            if let (bearer, local) = authenticated { bearer.authenticated(local) }
            if let (bearer, local) = closed {
                bearer.close(local)
                sink?.linkDown(id)
            }
        }
    }

    private func removeLinkLocked(_ id: LinkId) -> (Bearer, LinkId)? {
        guard let route = fromGlobal.removeValue(forKey: id) else { return nil }
        toGlobal[ObjectIdentifier(route.0)]?[route.1] = nil
        pendingLinks[id] = nil
        pendingOpenedMs[id] = nil
        securedLinks.remove(id)
        return route
    }

    public func checkPreauthDeadlines(_ nowMs: UInt64, deadlineMs: UInt64? = nil) {
        lock.lock()
        let pending = pendingOpenedMs.compactMap { id, opened -> (LinkId, UInt64, Bearer)? in
            guard let route = pendingLinks[id] else { return nil }
            return (id, opened, route.0)
        }
        lock.unlock()
        for (id, opened, bearer) in pending {
            let limit = deadlineMs ?? bearer.preauthDeadlineMs
            guard nowMs >= opened && nowMs - opened >= limit else { continue }
            lock.lock()
            let route: (Bearer, LinkId)?
            if pendingOpenedMs[id] == opened && pendingLinks[id]?.0 === bearer {
                route = removeLinkLocked(id)
            } else {
                route = nil
            }
            lock.unlock()
            if let (owner, local) = route {
                owner.close(local)
                sink?.linkDown(id)
            }
        }
    }

    fileprivate func down(_ bearer: Bearer, _ local: LinkId) {
        let oid = ObjectIdentifier(bearer)
        lock.lock()
        let g = toGlobal[oid]?[local]
        if let g {
            toGlobal[oid]?[local] = nil
            fromGlobal[g] = nil
            pendingLinks[g] = nil
            pendingOpenedMs[g] = nil
            securedLinks.remove(g)
        }
        lock.unlock()
        guard let g else { return }
        sink?.linkDown(g)
    }
}

/// Both references are weak: a bearer stops on its own queue and can still be calling its lane while
/// the host releases the manager, and `unowned` turns that late call into a crash.
private final class Lane: LinkSink {
    weak var manager: BearerManager?
    weak var bearer: Bearer?
    init(manager: BearerManager, bearer: Bearer) {
        self.manager = manager
        self.bearer = bearer
    }
    func linkUp(_ link: LinkId, role: HopRole, peerId: Data) {
        if let bearer { manager?.up(bearer, link, role, peerId) }
    }
    func linkBytes(_ link: LinkId, _ bytes: Data) {
        if let bearer { manager?.bytes(bearer, link, bytes) }
    }
    func linkDown(_ link: LinkId) {
        if let bearer { manager?.down(bearer, link) }
    }
}
