import Foundation

#if canImport(HopContract)
    import HopContract
#endif

enum CentralEffect: Equatable {
    case scan
    case powerOff
    case connect(UUID)
    case cancelConnection(UUID)
    case discoverServices(UUID)
    case readInstance(UUID, index: Int)
    case openL2CAP(UUID, psm: UInt16)
    case armDialTimeout(UUID)
    case cancelDialTimeout(UUID)
    case armWaitTimeout(UUID, advPrefix: Data?)
}

final class CentralCore {
    private struct Visit {
        var prefix: Data?
        var count = 1
        var position = 0
        var start = 0
        var read = Set<Data>()
        var seen = Set<Data>()
        var opened = [Data]()
        var skipped = [Data]()
        var opening: Data?
        var openingPSM: UInt16?
        var openInFlight = false
        var failures = 0
        var matched = false
        var index: Int { count == 0 ? 0 : (start + position) % count }
    }
    private struct History {
        var time: Double
        var peers: Set<Data>
    }

    private let myId: Data
    private let now: () -> Double
    private let jitter: () -> Double
    private let appInBackground: () -> Bool
    private let haveLinkTo: (Data) -> Bool
    private let haveLinkToPrefix: (Data) -> Bool
    private(set) var retained = Set<UUID>()
    private(set) var pendingWaits = Set<UUID>()
    private(set) var advPrefixById = [UUID: Data]()
    private(set) var backoff = [String: Double]()
    private(set) var failCount = [String: Int]()
    private struct PeerFailures {
        var backoff = [String: Double]()
        var failCount = [String: Int]()
    }
    private var peer = PeerFailures()
    var peerBackoff: [String: Double] { peer.backoff }
    var peerFailCount: [String: Int] { peer.failCount }
    private var visits = [UUID: Visit]()
    private var history = [UUID: History]()
    private var starts = [UUID: Int]()
    private var links = [UUID: Set<Data>]()
    private var awaiting = Set<Data>()
    private var abandonedUntil = [UUID: Double]()
    private var abandonedPSMs = [UUID: [UInt16]]()
    private var changedDuringVisit = Set<UUID>()

    init(
        myId: Data, now: @escaping () -> Double = { nowS() },
        jitter: @escaping () -> Double = { Double.random(in: 0...1) },
        appInBackground: @escaping () -> Bool = { bleAppInBackground },
        haveLinkTo: @escaping (Data) -> Bool, haveLinkToPrefix: @escaping (Data) -> Bool
    ) {
        self.myId = myId
        self.now = now
        self.jitter = jitter
        self.appInBackground = appInBackground
        self.haveLinkTo = haveLinkTo
        self.haveLinkToPrefix = haveLinkToPrefix
    }

    func stateChanged(isPoweredOn: Bool, isPoweredOff: Bool) -> [CentralEffect] {
        if isPoweredOff { return [.powerOff] }
        return isPoweredOn ? [.scan] : []
    }

    private func deviceKey(_ id: UUID, _ prefix: Data?) -> String {
        prefix.map(hex) ?? id.uuidString
    }
    private func peerKey(_ peer: Data) -> String { hex(peer.prefix(6)) }
    private func peerUnavailable(_ peer: Data) -> Bool {
        haveLinkTo(peer) || awaiting.contains(peer) || (peerBackoff[peerKey(peer)] ?? 0) > now()
    }
    private func due(_ id: UUID) -> Bool {
        guard let h = history[id], now() - h.time < BACKOFF_QUARANTINE_S else { return true }
        return h.peers.isEmpty || !h.peers.allSatisfy { peerUnavailable($0) }
    }
    func discovered(_ id: UUID, advPrefix: Data?) -> [CentralEffect] {
        guard visits[id] == nil, (abandonedUntil[id] ?? 0) <= now() else { return [] }
        let key = deviceKey(id, advPrefix)
        if (backoff[key] ?? 0) > now() { return [] }
        if let prefix = advPrefix, haveLinkToPrefix(prefix) { return [] }
        if advPrefix == nil && !due(id) { return [] }
        if retained.contains(id) {
            visits[id] = Visit(prefix: advPrefix)
            return [.discoverServices(id), .armDialTimeout(id)]
        }
        let tiebreak = advPrefix.map { gt(myId.prefix(6), $0) } ?? true
        if shouldDialNow(
            appInBackground: appInBackground(), haveKnownPrefix: advPrefix != nil,
            tiebreakSaysDial: tiebreak)
        {
            return dial(id, advPrefix)
        }
        return pendingWaits.insert(id).inserted ? [.armWaitTimeout(id, advPrefix: advPrefix)] : []
    }
    func waitTimeoutFired(_ id: UUID, advPrefix: Data?) -> [CentralEffect] {
        pendingWaits.remove(id)
        guard
            waitTimeoutDials(
                peerAlreadyDialedUs: advPrefix.map { haveLinkToPrefix($0) } ?? false,
                weAreAlreadyDialing: retained.contains(id))
        else { return [] }
        return dial(id, advPrefix)
    }
    private func dial(_ id: UUID, _ prefix: Data?) -> [CentralEffect] {
        retained.insert(id)
        advPrefixById[id] = prefix
        visits[id] = Visit(prefix: prefix)
        return [.connect(id), .armDialTimeout(id)]
    }
    func connected(_ id: UUID) -> [CentralEffect] { [.discoverServices(id)] }
    func isVisiting(_ id: UUID) -> Bool { visits[id] != nil }
    func servicesFound(_ id: UUID) -> [CentralEffect] {
        visits[id] == nil ? [] : [.armDialTimeout(id)]
    }
    func instancesFound(_ id: UUID, count: Int) -> [CentralEffect] {
        guard var v = visits[id] else { return [] }
        v.count = min(max(count, 0), 8)
        v.start = v.count == 0 ? 0 : (starts[id] ?? 0) % v.count
        v.position = 0
        visits[id] = v
        if v.count == 0 { return finish(id, aborted: false) }
        return [.armDialTimeout(id), .readInstance(id, index: v.index)]
    }
    func openingPeer(_ id: UUID) -> Data? {
        guard let visit = visits[id], visit.openInFlight else { return nil }
        return visit.opening
    }
    func openingPSM(_ id: UUID) -> UInt16? {
        guard let visit = visits[id], visit.openInFlight else { return nil }
        return visit.openingPSM
    }
    func takeAbandonedOpen(_ id: UUID, psm: UInt16) -> Bool {
        guard var psms = abandonedPSMs[id], let index = psms.firstIndex(of: psm) else {
            return false
        }
        psms.remove(at: index)
        abandonedPSMs[id] = psms.isEmpty ? nil : psms
        if psms.isEmpty { abandonedUntil[id] = nil }
        return true
    }
    func instanceReadFailed(_ id: UUID) -> [CentralEffect] { next(id) }
    func readEndpointValue(_ id: UUID, psm: UInt16, peerId: Data) -> [CentralEffect] {
        guard var v = visits[id] else { return [] }
        guard psm != 0, peerId.count >= 6 else { return next(id) }
        v.read.insert(peerId)
        if v.prefix == nil || peerId.prefix(6) == v.prefix { v.matched = true }
        let retry = v.opening == peerId && v.failures > 0
        let duplicate = !v.seen.insert(peerId).inserted && !retry
        if haveLinkTo(peerId) {
            let key = peerKey(peerId)
            peer.backoff[key] = nil
            peer.failCount[key] = nil
        }
        let openingElsewhere = visits.contains { $0.key != id && $0.value.opening == peerId }
        if duplicate || openingElsewhere || peerUnavailable(peerId) {
            v.skipped.append(peerId)
            visits[id] = v
            return next(id)
        }
        if v.opening != peerId { v.failures = 0 }
        v.opening = peerId
        v.openingPSM = psm
        v.openInFlight = true
        visits[id] = v
        return [.armDialTimeout(id), .openL2CAP(id, psm: psm)]
    }
    private func next(_ id: UUID) -> [CentralEffect] {
        guard var v = visits[id] else { return [] }
        v.position += 1
        v.opening = nil
        v.openingPSM = nil
        v.openInFlight = false
        v.failures = 0
        visits[id] = v
        return v.position < v.count
            ? [.armDialTimeout(id), .readInstance(id, index: v.index)] : finish(id, aborted: false)
    }
    func channelOpened(_ id: UUID) -> [CentralEffect] {
        guard var v = visits[id], v.openInFlight, let peer = v.opening else { return [] }
        links[id, default: []].insert(peer)
        awaiting.insert(peer)
        v.opened.append(peer)
        visits[id] = v
        return next(id)
    }
    func channelOpenFailed(_ id: UUID) -> [CentralEffect] {
        guard var v = visits[id], v.openInFlight, let peer = v.opening else { return [] }
        if haveLinkTo(peer) {
            self.peer.backoff[peerKey(peer)] = nil
            self.peer.failCount[peerKey(peer)] = nil
            return next(id)
        }
        v.openInFlight = false
        v.failures += 1
        if v.failures <= 3 {
            visits[id] = v
            return [.armDialTimeout(id), .readInstance(id, index: v.index)]
        }
        chargePeer(peer)
        return next(id)
    }
    func dialerLinkUp(_ id: UUID, peer: Data) -> [CentralEffect] {
        awaiting.remove(peer)
        let key = peerKey(peer)
        self.peer.backoff[key] = nil
        self.peer.failCount[key] = nil
        return []
    }
    func dialerLinkClosed(_ id: UUID, peer: Data, wasUp: Bool) -> [CentralEffect] {
        guard links[id]?.remove(peer) != nil else { return [] }
        awaiting.remove(peer)
        if !wasUp { chargePeer(peer) }
        guard visits[id] == nil, links[id]?.isEmpty != false, retained.remove(id) != nil else {
            return []
        }
        links[id] = nil
        return [.cancelConnection(id)]
    }
    private func chargePeer(_ peer: Data) {
        let key = peerKey(peer)
        let n = (peerFailCount[peerKey(peer)] ?? 0) + 1
        self.peer.failCount[key] = n
        self.peer.backoff[key] = now() + bleNextBackoffS(failCount: n, jitter: jitter())
    }
    private func chargeDevice(_ key: String) {
        let n = (failCount[key] ?? 0) + 1
        failCount[key] = n
        backoff[key] = now() + bleNextBackoffS(failCount: n, jitter: jitter())
        let cut = now() - LOST_S
        backoff = backoff.filter { $0.value > cut }
        failCount = failCount.filter { backoff[$0.key] != nil }
        peer.backoff = peer.backoff.filter { $0.value > cut }
        peer.failCount = peer.failCount.filter { peer.backoff[$0.key] != nil }
    }
    private func finish(_ id: UUID, aborted: Bool) -> [CentralEffect] {
        guard let v = visits.removeValue(forKey: id) else { return [] }
        if aborted {
            starts[id] = v.start + 1
            if v.openInFlight, let peer = v.opening {
                chargePeer(peer)
                if let psm = v.openingPSM {
                    // CoreBluetooth errors have no PSM and cannot be assigned to an earlier open.
                    var psms = abandonedPSMs[id] ?? []
                    psms.append(psm)
                    if psms.count > 8 { psms.removeFirst() }
                    abandonedPSMs[id] = psms
                    abandonedUntil[id] = now() + BACKOFF_QUARANTINE_S
                }
            }
        }
        history[id] = History(time: now(), peers: v.read)
        let key = deviceKey(id, v.prefix)
        if v.matched {
            backoff[key] = nil
            failCount[key] = nil
        } else {
            chargeDevice(key)
        }
        log(
            "STATE",
            "VISIT dev=\(id.uuidString.prefix(8)) instances=\(v.count) read=\(v.read.map(shortHex)) opened=\(v.opened.map(shortHex)) skipped=\(v.skipped.map(shortHex)) aborted=\(aborted)"
        )
        var effects: [CentralEffect] = [.cancelDialTimeout(id)]
        let changed = changedDuringVisit.remove(id) != nil
        if links[id]?.isEmpty != false {
            retained.remove(id)
            effects.append(.cancelConnection(id))
        } else if changed && !aborted {
            visits[id] = Visit(prefix: advPrefixById[id])
            effects += [.discoverServices(id), .armDialTimeout(id)]
        }
        return effects
    }
    func dialTimeoutFired(_ id: UUID) -> [CentralEffect] { finish(id, aborted: true) }
    func disconnected(_ id: UUID) -> [CentralEffect] {
        let effects = finish(id, aborted: true).filter { $0 != .cancelConnection(id) }
        for peer in links.removeValue(forKey: id) ?? [] {
            if awaiting.remove(peer) != nil { chargePeer(peer) }
        }
        retained.remove(id)
        abandonedUntil[id] = nil
        return effects
    }
    func servicesChanged(_ id: UUID) -> [CentralEffect] {
        guard retained.contains(id), (abandonedUntil[id] ?? 0) <= now() else { return [] }
        if visits[id] != nil {
            changedDuringVisit.insert(id)
            return []
        }
        visits[id] = Visit(prefix: advPrefixById[id])
        return [.discoverServices(id), .armDialTimeout(id)]
    }
    func wakeRearmScan(isScanning: Bool) -> [CentralEffect] { isScanning ? [] : [.scan] }
    func adopt(_ id: UUID) -> [CentralEffect] {
        guard !retained.contains(id) else { return [] }
        retained.insert(id)
        visits[id] = Visit(prefix: advPrefixById[id])
        return [.discoverServices(id), .armDialTimeout(id)]
    }
    func restore(_ id: UUID, isConnected: Bool) -> [CentralEffect] {
        guard !retained.contains(id) else { return [] }
        retained.insert(id)
        visits[id] = Visit(prefix: advPrefixById[id])
        return [isConnected ? .discoverServices(id) : .connect(id), .armDialTimeout(id)]
    }
    func stopReset() {
        retained.removeAll()
        pendingWaits.removeAll()
        visits.removeAll()
        links.removeAll()
        awaiting.removeAll()
        abandonedUntil.removeAll()
        abandonedPSMs.removeAll()
        changedDuringVisit.removeAll()
    }
}
