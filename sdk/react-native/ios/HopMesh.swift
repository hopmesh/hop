// The iOS half of @hop-mesh/react-native: a classic React Native module that wraps the Swift Hop
// client SDK (sdk/apple, the `Hop` product) and exposes it to JavaScript. Binary values cross the
// bridge as base64 strings and addresses as base58 strings, matching android/ and src/native.ts.
//
// Node handles are integers minted here; the module keeps a handle -> (HopNode, HopRuntime, pump timer)
// registry behind a lock. The pump ticks the clock, drains outbound packets, and polls the inbox,
// hops://, and hps:// queues on an interval, emitting events over RCTEventEmitter.
//
// When native bearers and the JavaScript transport seam are both active, links owned by native
// transports take precedence and route directly, while non-native links fall through to JavaScript
// outgoing packet events.

import CoreBluetooth
import Foundation
import React
import UIKit

private let HOP_BEARERS = ["ble", "lan", "relay", "lora"]
private let BEARER_TAGS = ["ble": "BT", "lan": "LAN", "lora": "LoRa"]

@objc(HopMesh)
final class HopMesh: RCTEventEmitter {
  private final class ForwardingSink: LinkSink {
    private let inner: LinkSink?
    private let onTransition: () -> Void

    init(inner: LinkSink?, onTransition: @escaping () -> Void) {
      self.inner = inner
      self.onTransition = onTransition
    }

    func linkUp(_ link: LinkId, role: HopRole, peerId: Data) {
      inner?.linkUp(link, role: role, peerId: peerId)
      onTransition()
    }

    func linkBytes(_ link: LinkId, _ bytes: Data) {
      inner?.linkBytes(link, bytes)
    }

    func linkDown(_ link: LinkId) {
      inner?.linkDown(link)
      onTransition()
    }
  }

  private final class Entry {
    let handle: Int
    let node: HopNode
    let runtime: HopRuntime
    let lora: MeshtasticBearer
    var loraRadio: String?
    var timer: DispatchSourceTimer?
    var inFlight = Set<String>()

    private let stateLock = NSLock()
    private let scanLock = NSLock()
    private var closed = false
    private var pendingScan:
      (id: UUID, resolve: RCTPromiseResolveBlock, reject: RCTPromiseRejectBlock)?
    private var revision = 0
    private var lastStates = Dictionary(
      uniqueKeysWithValues: HOP_BEARERS.map {
        ($0, $0 == "ble" || $0 == "lan" ? "enabled" : "disabled")
      })
    private var forwardingSink: ForwardingSink?
    private var backgroundObservers: [NSObjectProtocol] = []

    init(handle: Int, node: HopNode, onBearerTransition: @escaping () -> Void) {
      self.handle = handle
      self.node = node
      self.runtime = HopRuntime(node: node)

      // The transport id is process-local and intentionally unrelated to the node address. BLE and LAN
      // receive the same 16 bytes so their peer tiebreaker and duplicate-link behavior agree.
      let transportId = randomNodeId()
      self.lora = MeshtasticBearer(myId: transportId)
      runtime.bearers.setEnabled("LoRa", false)
      runtime.register(lora)
      let info = Bundle.main.infoDictionary ?? [:]
      if BleBearer.missingHostKey(info) == nil {
        let bearer = BleBearer(myId: transportId)
        runtime.register(bearer)
        let center = NotificationCenter.default
        backgroundObservers.append(
          center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
          ) { [weak bearer] _ in bearer?.setBackground(true) })
        backgroundObservers.append(
          center.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
          ) { [weak bearer] _ in bearer?.setBackground(false) })
        DispatchQueue.main.async { [weak bearer] in
          bearer?.setBackground(UIApplication.shared.applicationState == .background)
        }
      }
      if LanBearer.missingHostKey(info) == nil {
        runtime.register(LanBearer(myId: transportId))
      }

      let sink = ForwardingSink(inner: runtime.bearers.sink, onTransition: onBearerTransition)
      self.forwardingSink = sink
      runtime.bearers.sink = sink
    }
    deinit {
      backgroundObservers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    func snapshot() -> (body: [String: Any], changed: Bool) {
      let enabled = runtime.bearers.bearerStates()
      let active = runtime.bearers.securedTransports()
      let states = Dictionary(
        uniqueKeysWithValues: HOP_BEARERS.map { name in
          (
            name,
            BEARER_TAGS[name].map { nativeState(tag: $0, enabled: enabled, active: active) }
              ?? "disabled"
          )
        })

      stateLock.lock(); defer { stateLock.unlock() }
      let changed = states != lastStates
      if changed {
        revision += 1
        lastStates = states
      }
      return (["revision": revision, "states": states], changed)
    }

    func beginScan(
      resolve: @escaping RCTPromiseResolveBlock, reject: @escaping RCTPromiseRejectBlock
    ) -> UUID? {
      scanLock.lock()
      defer { scanLock.unlock() }
      if closed {
        reject("hop_error", "node closed", nil)
        return nil
      }
      if pendingScan != nil {
        reject("hop_error", "scan already active", nil)
        return nil
      }
      let id = UUID()
      pendingScan = (id, resolve, reject)
      return id
    }

    func finishScan(_ id: UUID, radios: [MeshtasticRadioInfo]) {
      scanLock.lock()
      let resolve = pendingScan?.id == id ? pendingScan?.resolve : nil
      if resolve != nil { pendingScan = nil }
      scanLock.unlock()
      resolve?(
        radios.map { ["id": $0.id, "name": $0.name as Any? ?? NSNull(), "bonded": $0.bonded] })
    }

    func closeScan() {
      scanLock.lock()
      closed = true
      let reject = pendingScan?.reject
      pendingScan = nil
      scanLock.unlock()
      reject?("hop_error", "node closed", nil)
    }

    private func nativeState(tag: String, enabled: [String: Bool], active: [String: Int]) -> String {
      guard enabled[tag] == true else { return "disabled" }
      return active[tag, default: 0] > 0 ? "active" : "enabled"
    }
  }

  private let lock = NSLock()
  private var nodes: [Int: Entry] = [:]
  private var nextHandle: Int = 1
  private var hasListeners = false

  // Serial queue that owns every pump tick so a node is never polled from two threads at once.
  private let pumpQueue = DispatchQueue(label: "sh.hopme.reactnative.pump")

  override static func requiresMainQueueSetup() -> Bool { false }

  override func supportedEvents() -> [String]! {
    ["HopMesh:message", "HopMesh:serviceRequest", "HopMesh:serviceResponse", "HopMesh:outgoing",
      "HopMesh:bearerState", "HopMesh:hpsMessage", "HopMesh:hpsInvite",
    ]
  }

  override func startObserving() { hasListeners = true }
  override func stopObserving() { hasListeners = false }

  // MARK: registry helpers

  private func register(_ node: HopNode) -> Int {
    lock.lock(); defer { lock.unlock() }
    let handle = nextHandle
    nextHandle += 1
    nodes[handle] = Entry(handle: handle, node: node) { [weak self] in
      guard let self = self, let entry = self.entry(for: handle) else { return }
      _ = self.emitBearerSnapshot(entry)
    }
    return handle
  }

  private func entry(for handle: Int) -> Entry? {
    lock.lock(); defer { lock.unlock() }
    return nodes[handle]
  }

  private func node(_ handle: Int) -> HopNode? {
    entry(for: handle)?.node
  }

  private func data(_ b64: String) -> Data { Data(base64Encoded: b64) ?? Data() }
  private func b64(_ data: Data) -> String { data.base64EncodedString() }

  // MARK: hps:// enum mapping
  //
  // Enums cross the bridge as lowercase strings, the same way `role` does. An UNRECOGNIZED string
  // returns nil here and the calling method fails the promise; it is NEVER coerced to `.open` or
  // `.channel`, because reading a garbage access mode as Open would hand a topic's keys to anyone who
  // asks. The reverse direction (topics and invites going out) is total, so it needs no fallback.
  private func hpsKind(_ text: String) -> HpsKind? {
    switch text {
    case "channel": return .channel
    case "service": return .service
    default: return nil
    }
  }

  private func hpsAccess(_ text: String) -> HpsAccess? {
    switch text {
    case "open": return .open
    case "requestToJoin": return .requestToJoin
    case "invite": return .invite
    default: return nil
    }
  }

  private func hpsVisibility(_ text: String) -> HpsVisibility? {
    switch text {
    case "private": return .topicPrivate
    case "discoverable": return .discoverable
    default: return nil
    }
  }

  // Exhaustive switches, not a ternary with a fallthrough: a kind or access mode added to the SDK
  // must break this build rather than quietly render as the last case.
  private func name(_ kind: HpsKind) -> String {
    switch kind {
    case .channel: return "channel"
    case .service: return "service"
    }
  }

  private func name(_ access: HpsAccess) -> String {
    switch access {
    case .open: return "open"
    case .requestToJoin: return "requestToJoin"
    case .invite: return "invite"
    }
  }

  private func badEnum(_ reject: RCTPromiseRejectBlock, _ field: String, _ value: String) {
    reject("hop_error", "unrecognized hps \(field): \(value)", nil)
  }

  // MARK: lifecycle

  @objc(createEphemeral:rejecter:)
  func createEphemeral(_ resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    guard let node = HopNode.ephemeral() else { return reject("hop_error", "hop_node_new returned null", nil) }
    resolve(register(node))
  }

  @objc(createWithSecret:resolver:rejecter:)
  func createWithSecret(_ secretB64: String, resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    guard let node = HopNode.with(secret: data(secretB64)) else { return reject("hop_error", "hop_node_with_secret returned null", nil) }
    resolve(register(node))
  }

  @objc(openPersistent:secret:appSecret:resolver:rejecter:)
  func openPersistent(_ dbPath: String, secret secretB64: String, appSecret appSecretB64: String,
                      resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    guard let node = HopNode.open(dbPath: dbPath, secret: data(secretB64), appSecret: data(appSecretB64)) else {
      return resolve(-1)
    }
    resolve(register(node))
  }

  @objc(openKeyed:key:secret:appSecret:resolver:rejecter:)
  func openKeyed(_ dbPath: String, key keyB64: String, secret secretB64: String, appSecret appSecretB64: String,
                 resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    guard let node = HopNode.openKeyed(dbPath: dbPath, key: data(keyB64), secret: data(secretB64), appSecret: data(appSecretB64)) else {
      return resolve(-1)
    }
    resolve(register(node))
  }

  @objc(closeNode:resolver:rejecter:)
  func closeNode(_ handle: Int, resolver resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    lock.lock()
    let entry = nodes.removeValue(forKey: handle)
    lock.unlock()

    guard let entry = entry else {
      resolve(nil)
      return
    }

    entry.closeScan()
    entry.timer?.cancel()
    entry.timer = nil

    pumpQueue.async {
      entry.inFlight.removeAll()
      entry.runtime.stop()
      resolve(nil)
    }
  }

  override func invalidate() {
    lock.lock()
    let entries = Array(nodes.values)
    nodes.removeAll()
    lock.unlock()
    for entry in entries {
      entry.closeScan()
      entry.timer?.cancel()
      entry.timer = nil
      pumpQueue.async {
        entry.inFlight.removeAll()
        entry.runtime.stop()
      }
    }
    super.invalidate()
  }

  // MARK: identity + config

  @objc(address:resolver:rejecter:)
  func address(_ handle: Int, resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    guard let node = node(handle) else { return reject("hop_error", "unknown node handle", nil) }
    resolve(HopAddress.base58(node.address))
  }

  @objc(legacyAddress:resolver:rejecter:)
  func legacyAddress(
    _ handle: Int, resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock
  ) {
    guard let node = node(handle) else { return reject("hop_error", "unknown node handle", nil) }
    resolve(HopAddress.base58(node.legacyAddress))
  }

  @objc(contactCode:resolver:rejecter:)
  func contactCode(
    _ handle: Int, resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock
  ) {
    guard let node = node(handle), let code = node.contactCode else {
      return reject("hop_error", "contact code unavailable", nil)
    }
    resolve(code)
  }

  @objc(learnContactCode:code:resolver:rejecter:)
  func learnContactCode(
    _ handle: Int, code: String, resolver resolve: RCTPromiseResolveBlock,
    rejecter reject: RCTPromiseRejectBlock
  ) {
    guard let node = node(handle), let address = node.learnContactCode(code) else {
      return reject("hop_error", "invalid contact code", nil)
    }
    resolve(HopAddress.base58(address))
  }

  @objc(resolveAddress:address:resolver:rejecter:)
  func resolveAddress(
    _ handle: Int, address: String, resolver resolve: RCTPromiseResolveBlock,
    rejecter reject: RCTPromiseRejectBlock
  ) {
    guard let node = node(handle), let parsed = HopAddress.fromBase58(address),
      let routing = node.resolveAddress(parsed)
    else {
      return reject("hop_error", "unknown identity", nil)
    }
    resolve(HopAddress.base58(routing))
  }

  @objc(pollIdentityEvents:resolver:rejecter:)
  func pollIdentityEvents(
    _ handle: Int, resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock
  ) {
    guard let node = node(handle) else { return reject("hop_error", "unknown node handle", nil) }
    var events: [[String: Any]] = []
    let ok = node.pollIdentityEvents { event in
      events.append([
        "id": self.b64(event.id), "kind": event.kind,
        "routingKey": HopAddress.base58(event.routingKey),
        "oldAddress": event.oldAddress.map(HopAddress.base58) as Any? ?? NSNull(),
        "newAddress": event.newAddress.map(HopAddress.base58) as Any? ?? NSNull(),
        "expected": event.expected.map(self.b64) as Any? ?? NSNull(),
        "received": event.received.map(self.b64) as Any? ?? NSNull(),
        "requestId": event.requestId.map(self.b64) as Any? ?? NSNull(),
      ])
    }
    guard ok else { return reject("hop_error", "identity event poll failed", nil) }
    resolve(events)
  }

  @objc(acceptIdentityEvent:eventId:resolver:rejecter:)
  func acceptIdentityEvent(
    _ handle: Int, eventId: String, resolver resolve: RCTPromiseResolveBlock,
    rejecter reject: RCTPromiseRejectBlock
  ) {
    guard let node = node(handle), let id = Data(base64Encoded: eventId), id.count == 32 else {
      return reject("hop_error", "invalid identity event", nil)
    }
    resolve(node.acceptIdentityEvent(id))
  }

  @objc(secret:resolver:rejecter:)
  func secret(_ handle: Int, resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    guard let node = node(handle) else { return reject("hop_error", "unknown node handle", nil) }
    resolve(b64(node.secret))
  }

  @objc(setName:name:resolver:rejecter:)
  func setName(_ handle: Int, name: String, resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    guard let node = node(handle) else { return reject("hop_error", "unknown node handle", nil) }
    node.setName(name); resolve(nil)
  }

  @objc(subscribe:topic:resolver:rejecter:)
  func subscribe(_ handle: Int, topic: String, resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    guard let node = node(handle) else { return reject("hop_error", "unknown node handle", nil) }
    node.subscribe(topic); resolve(nil)
  }

  @objc(publishPrekey:resolver:rejecter:)
  func publishPrekey(_ handle: Int, resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    guard let node = node(handle) else { return reject("hop_error", "unknown node handle", nil) }
    resolve(node.publishPrekey())
  }

  @objc(tick:nowMs:resolver:rejecter:)
  func tick(_ handle: Int, nowMs: Double, resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    guard let node = node(handle) else { return reject("hop_error", "unknown node handle", nil) }
    guard !nowMs.isNaN, !nowMs.isInfinite, nowMs >= 0, nowMs.rounded() == nowMs, nowMs <= 9007199254740991.0 else {
      return reject("hop_error", "nowMs must be a safe non-negative integer", nil)
    }
    node.tick(nowMs: UInt64(nowMs)); resolve(nil)
  }

  @objc(isPersistent:resolver:rejecter:)
  func isPersistent(_ handle: Int, resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    guard let node = node(handle) else { return reject("hop_error", "unknown node handle", nil) }
    resolve(node.isPersistent)
  }

  @objc(isEncrypted:resolver:rejecter:)
  func isEncrypted(_ handle: Int, resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    guard let node = node(handle) else { return reject("hop_error", "unknown node handle", nil) }
    resolve(node.isEncrypted)
  }

  @objc(rehydrateDropped:resolver:rejecter:)
  func rehydrateDropped(_ handle: Int, resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    guard let node = node(handle) else { return reject("hop_error", "unknown node handle", nil) }
    resolve(Int(node.rehydrateDropped))
  }

  @objc(isSecured:addr:resolver:rejecter:)
  func isSecured(_ handle: Int, addr addrB58: String, resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    guard let node = node(handle) else { return reject("hop_error", "unknown node handle", nil) }
    guard let addr = HopAddress.fromBase58(addrB58) else { return resolve(false) }
    resolve(node.isSecured(addr))
  }

  // MARK: messaging

  @objc(send:to:contentType:body:requestAck:resolver:rejecter:)
  func send(_ handle: Int, to toB58: String, contentType: String, body bodyB64: String, requestAck: Bool,
            resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    guard let node = node(handle) else { return reject("hop_error", "unknown node handle", nil) }
    guard let dst = HopAddress.fromBase58(toB58) else { return resolve(nil) }
    let id = node.send(to: dst, contentType: contentType, body: data(bodyB64), requestAck: requestAck)
    resolve(id.map(b64))
  }

  @objc(sendTo:to:contentType:body:requestAck:resolver:rejecter:)
  func sendTo(_ handle: Int, to toB58: String, contentType: String, body bodyB64: String, requestAck: Bool,
              resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    guard let node = node(handle) else { return reject("hop_error", "unknown node handle", nil) }
    guard let dst = HopAddress.fromBase58(toB58) else { return resolve(nil) }
    let id = node.sendTo(peer: dst, contentType: contentType, body: data(bodyB64), requestAck: requestAck)
    resolve(id.map(b64))
  }

  @objc(status:id:resolver:rejecter:)
  func status(_ handle: Int, id idB64: String, resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    guard let node = node(handle) else { return reject("hop_error", "unknown node handle", nil) }
    let s = node.status(of: data(idB64))
    resolve([
      "relayed": Int(s.relayed), "delivered": s.delivered, "forwardHops": Int(s.forwardHops),
      "forwardMs": Int(s.forwardMs),
    ])
  }

  @objc(acceptInbox:id:resolver:rejecter:)
  func acceptInbox(_ handle: Int, id idB64: String, resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    lock.lock()
    nodes[handle]?.inFlight.remove(idB64)
    let n = nodes[handle]?.node
    lock.unlock()
    guard let node = n else { return reject("hop_error", "unknown node handle", nil) }
    resolve(node.acceptInbox(data(idB64)))
  }
  // MARK: hops:// request / response

  @objc(sendServiceRequest:to:service:method:args:resolver:rejecter:)
  func sendServiceRequest(_ handle: Int, to toB58: String, service: String, method: String, args argsB64: String,
                          resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    guard let node = node(handle) else { return reject("hop_error", "unknown node handle", nil) }
    guard let dst = HopAddress.fromBase58(toB58) else { return resolve(nil) }
    let id = node.sendServiceRequest(to: dst, service: service, method: method, args: data(argsB64))
    resolve(id.map(b64))
  }

  @objc(sendServiceResponse:to:forRequestId:status:body:resolver:rejecter:)
  func sendServiceResponse(_ handle: Int, to toB58: String, forRequestId reqB64: String, status: Int, body bodyB64: String,
                           resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    guard let node = node(handle) else { return reject("hop_error", "unknown node handle", nil) }
    guard status >= 0 && status <= 65535 else {
      return reject("hop_error", "status must be between 0 and 65535", nil)
    }
    guard let dst = HopAddress.fromBase58(toB58) else { return resolve(false) }
    let ok = node.sendServiceResponse(to: dst, forRequestId: data(reqB64), status: UInt16(status), body: data(bodyB64))
    resolve(ok)
  }

  @objc(acceptServiceResponse:forRequestId:resolver:rejecter:)
  func acceptServiceResponse(_ handle: Int, forRequestId reqB64: String, resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    lock.lock()
    nodes[handle]?.inFlight.remove(reqB64)
    let n = nodes[handle]?.node
    lock.unlock()
    guard let node = n else { return reject("hop_error", "unknown node handle", nil) }
    resolve(node.acceptServiceResponse(forRequestId: data(reqB64)))
  }

  @objc(acceptServiceRequest:requestId:resolver:rejecter:)
  func acceptServiceRequest(_ handle: Int, requestId reqB64: String, resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    lock.lock()
    nodes[handle]?.inFlight.remove(reqB64)
    let n = nodes[handle]?.node
    lock.unlock()
    guard let node = n else { return reject("hop_error", "unknown node handle", nil) }
    resolve(node.acceptServiceRequest(data(reqB64)))
  }

  @objc(rejectServiceRequest:requestId:resolver:rejecter:)
  func rejectServiceRequest(_ handle: Int, requestId reqB64: String, resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    lock.lock()
    nodes[handle]?.inFlight.remove(reqB64)
    let n = nodes[handle]?.node
    lock.unlock()
    guard let node = n else { return reject("hop_error", "unknown node handle", nil) }
    resolve(node.rejectServiceRequest(data(reqB64)))
  }

  // MARK: bearer seam

  @objc(linkUp:link:role:relayScope:resolver:rejecter:)
  func linkUp(
    _ handle: Int, link: Double, role: String, relayScope: String?,
    resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock
  ) {
    guard let node = node(handle) else { return reject("hop_error", "unknown node handle", nil) }
    guard !link.isNaN, !link.isInfinite, link >= 0, link.rounded() == link, link <= 9007199254740991.0 else {
      return reject("hop_error", "link must be a safe non-negative integer", nil)
    }
    if let relayScope {
      node.linkUpPrivate(UInt64(link), relay: relayScope)
    } else {
      node.linkUp(UInt64(link), role: role == "dialer" ? .dialer : .acceptor)
    }
    resolve(nil)
  }

  @objc(linkDown:link:resolver:rejecter:)
  func linkDown(_ handle: Int, link: Double, resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    guard let node = node(handle) else { return reject("hop_error", "unknown node handle", nil) }
    guard !link.isNaN, !link.isInfinite, link >= 0, link.rounded() == link, link <= 9007199254740991.0 else {
      return reject("hop_error", "link must be a safe non-negative integer", nil)
    }
    node.linkDown(UInt64(link)); resolve(nil)
  }

  // MARK: native bearer runtime

  @objc(bearerSnapshot:resolver:rejecter:)
  func bearerSnapshot(_ handle: Int, resolver resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    guard let entry = entry(for: handle) else { return reject("hop_error", "unknown node handle", nil) }
    resolve(emitBearerSnapshot(entry).body)
  }

  @objc(setBearerEnabled:bearer:enabled:resolver:rejecter:)
  func setBearerEnabled(_ handle: Int, bearer: String, enabled: Bool, resolver resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    guard let entry = entry(for: handle) else { return reject("hop_error", "unknown node handle", nil) }
    guard HOP_BEARERS.contains(bearer) else {
      return reject("hop_error", "unrecognized bearer: \(bearer)", nil)
    }
    switch bearer {
    case "ble":
      if enabled, let key = BleBearer.missingHostKey(Bundle.main.infoDictionary ?? [:]) {
        return reject("hop_bearer_unavailable", "ble needs \(key) in Info.plist", nil)
      }
    case "lan":
      if enabled, let key = LanBearer.missingHostKey(Bundle.main.infoDictionary ?? [:]) {
        return reject("hop_bearer_unavailable", "lan needs \(key) in Info.plist", nil)
      }
    case "lora":
      if enabled && entry.loraRadio == nil {
        return reject("hop_bearer_unavailable", "lora needs a radio; call setLoraRadio first", nil)
      }
      if enabled, let key = MeshtasticBearer.missingHostKey(Bundle.main.infoDictionary ?? [:]) {
        return reject("hop_bearer_unavailable", "lora needs \(key) in Info.plist", nil)
      }
    case "relay":
      if enabled {
        return reject("hop_bearer_unavailable", "relay is intentionally outside the cross-platform native bridge; probe it through its native bearer package", nil)
      }
    default:
      return reject("hop_error", "unrecognized bearer: \(bearer)", nil)
    }
    if let tag = BEARER_TAGS[bearer] {
      entry.runtime.bearers.setEnabled(tag, enabled)
    }
    resolve(emitBearerSnapshot(entry).body)
  }

  @objc(loraRadios:scanMs:resolver:rejecter:)
  func loraRadios(
    _ handle: Int, scanMs: Double, resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    guard let entry = entry(for: handle) else {
      return reject("hop_error", "unknown node handle", nil)
    }
    guard scanMs.isFinite, scanMs.rounded() == scanMs, (1...60000).contains(scanMs) else {
      return reject("hop_error", "scanMs must be an integer from 1 to 60000", nil)
    }
    if let key = MeshtasticBearer.missingHostKey(Bundle.main.infoDictionary ?? [:]) {
      return reject("hop_bearer_unavailable", "lora needs \(key) in Info.plist", nil)
    }
    if CBManager.authorization == .denied || CBManager.authorization == .restricted {
      return reject("hop_bearer_unavailable", "lora needs Bluetooth permission", nil)
    }
    guard let scanId = entry.beginScan(resolve: resolve, reject: reject) else { return }
    entry.lora.scan(timeoutMs: Int(scanMs)) { radios in
      entry.finishScan(scanId, radios: radios)
    }
  }

  @objc(setLoraRadio:id:resolver:rejecter:)
  func setLoraRadio(
    _ handle: Int, id: String?, resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    guard let entry = entry(for: handle) else {
      return reject("hop_error", "unknown node handle", nil)
    }
    if let id = id {
      guard UUID(uuidString: id) != nil else {
        return reject("hop_error", "invalid lora radio id", nil)
      }
      if CBManager.authorization == .denied || CBManager.authorization == .restricted {
        return reject("hop_bearer_unavailable", "lora needs Bluetooth permission", nil)
      }
      if let key = MeshtasticBearer.missingHostKey(Bundle.main.infoDictionary ?? [:]) {
        return reject("hop_bearer_unavailable", "lora needs \(key) in Info.plist", nil)
      }
    }
    if id == nil { entry.runtime.bearers.setEnabled("LoRa", false) }
    entry.lora.setRadio(id)
    entry.loraRadio = id
    if id != nil { entry.runtime.bearers.setEnabled("LoRa", true) }
    resolve(emitBearerSnapshot(entry).body)
  }

  private func emitBearerSnapshot(_ entry: Entry, force: Bool = false) -> (body: [String: Any], changed: Bool) {
    let result = entry.snapshot()
    if force || result.changed {
      var event = result.body
      event["node"] = entry.handle
      send("HopMesh:bearerState", event)
    }
    return result
  }

  @objc(bytesReceived:link:bytes:resolver:rejecter:)
  func bytesReceived(_ handle: Int, link: Double, bytes bytesB64: String, resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    guard let node = node(handle) else { return reject("hop_error", "unknown node handle", nil) }
    guard !link.isNaN, !link.isInfinite, link >= 0, link.rounded() == link, link <= 9007199254740991.0 else {
      return reject("hop_error", "link must be a safe non-negative integer", nil)
    }
    node.bytesReceived(UInt64(link), data(bytesB64)); resolve(nil)
  }

  // MARK: section 19 relay pool

  @objc(relayAdd:url:configured:resolver:rejecter:)
  func relayAdd(_ handle: Int, url: String, configured: Bool, resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    guard let node = node(handle) else { return reject("hop_error", "unknown node handle", nil) }
    resolve(node.relayAdd(url, configured: configured))
  }

  // nil means nothing is dialable RIGHT NOW, which is not the same as offline: a non-zero relayPool
  // total with nothing dialable is the degraded "every candidate is backed off" state, and the JS
  // wrapper documents that distinction for the UI that has to render it.
  @objc(relayNext:resolver:rejecter:)
  func relayNext(_ handle: Int, resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    guard let node = node(handle) else { return reject("hop_error", "unknown node handle", nil) }
    resolve(node.relayNext())
  }

  @objc(relayReport:url:ok:resolver:rejecter:)
  func relayReport(_ handle: Int, url: String, ok: Bool, resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    guard let node = node(handle) else { return reject("hop_error", "unknown node handle", nil) }
    node.relayReport(url, ok: ok); resolve(nil)
  }

  @objc(relayPool:resolver:rejecter:)
  func relayPool(_ handle: Int, resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    guard let node = node(handle) else { return reject("hop_error", "unknown node handle", nil) }
    let pool = node.relayPool()
    resolve(["total": pool.total, "available": pool.available])
  }

  // MARK: hps:// pub/sub (section 32)
  //
  // A publication is a single content-key-encrypted, per-writer-signed message flooded once, not a
  // fan-out and not a multicast bundle. Membership, invites and revocation are properties of the
  // topic's key handoff, which is why `hpsApprove` and `hpsRekey` resolve bundle ids: each one is a
  // key handoff sealed to a member.

  @objc(hpsRegister:path:kind:access:visibility:resolver:rejecter:)
  func hpsRegister(_ handle: Int, path: String, kind kindText: String, access accessText: String, visibility visibilityText: String,
                   resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    guard let node = node(handle) else { return reject("hop_error", "unknown node handle", nil) }
    guard let kind = hpsKind(kindText) else { return badEnum(reject, "kind", kindText) }
    guard let access = hpsAccess(accessText) else { return badEnum(reject, "access", accessText) }
    guard let visibility = hpsVisibility(visibilityText) else { return badEnum(reject, "visibility", visibilityText) }
    // Empty is a channel's correct answer (no service signing key), so it resolves an empty string
    // rather than nil; nil is reserved for the register having failed.
    resolve(node.hpsRegister(path: path, kind: kind, access: access, visibility: visibility).map(b64))
  }

  @objc(hpsSubscribe:host:path:resolver:rejecter:)
  func hpsSubscribe(_ handle: Int, host hostB58: String, path: String, resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    guard let node = node(handle) else { return reject("hop_error", "unknown node handle", nil) }
    guard let host = HopAddress.fromBase58(hostB58) else { return resolve(nil) }
    resolve(node.hpsSubscribe(host: host, path: path).map(b64))
  }

  @objc(hpsPublish:path:body:resolver:rejecter:)
  func hpsPublish(_ handle: Int, path: String, body bodyB64: String, resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    guard let node = node(handle) else { return reject("hop_error", "unknown node handle", nil) }
    resolve(node.hpsPublish(path: path, body: data(bodyB64)).map(b64))
  }

  @objc(acceptHpsMessage:id:resolver:rejecter:)
  func acceptHpsMessage(_ handle: Int, id idB64: String, resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    lock.lock()
    nodes[handle]?.inFlight.remove(idB64)
    let n = nodes[handle]?.node
    lock.unlock()
    guard let node = n else { return reject("hop_error", "unknown node handle", nil) }
    resolve(node.acceptHpsMessage(data(idB64)))
  }
  @objc(hpsInvite:path:dest:resolver:rejecter:)
  func hpsInvite(_ handle: Int, path: String, dest destB58: String, resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    guard let node = node(handle) else { return reject("hop_error", "unknown node handle", nil) }
    guard let dest = HopAddress.fromBase58(destB58) else { return resolve(nil) }
    resolve(node.hpsInvite(path: path, dest: dest).map(b64))
  }

  @objc(hpsAcceptInvite:host:path:resolver:rejecter:)
  func hpsAcceptInvite(_ handle: Int, host hostB58: String, path: String, resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    guard let node = node(handle) else { return reject("hop_error", "unknown node handle", nil) }
    guard let host = HopAddress.fromBase58(hostB58) else { return resolve(nil) }
    resolve(node.hpsAcceptInvite(host: host, path: path).map(b64))
  }

  @objc(hpsDeclineInvite:host:path:resolver:rejecter:)
  func hpsDeclineInvite(_ handle: Int, host hostB58: String, path: String, resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    guard let node = node(handle) else { return reject("hop_error", "unknown node handle", nil) }
    guard let host = HopAddress.fromBase58(hostB58) else { return resolve(false) }
    resolve(node.hpsDeclineInvite(host: host, path: path))
  }

  // The native call also yields the leave bundle's id; JS gets only the ok flag, because an RN client
  // has nothing to correlate that id against.
  @objc(hpsLeave:path:resolver:rejecter:)
  func hpsLeave(_ handle: Int, path: String, resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    guard let node = node(handle) else { return reject("hop_error", "unknown node handle", nil) }
    resolve(node.hpsLeave(path: path).ok)
  }

  @objc(hpsPending:path:resolver:rejecter:)
  func hpsPending(_ handle: Int, path: String, resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    guard let node = node(handle) else { return reject("hop_error", "unknown node handle", nil) }
    resolve(node.hpsPending(path: path).map(HopAddress.base58))
  }

  @objc(hpsApprove:path:requester:resolver:rejecter:)
  func hpsApprove(_ handle: Int, path: String, requester requesterB58: String, resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    guard let node = node(handle) else { return reject("hop_error", "unknown node handle", nil) }
    guard let requester = HopAddress.fromBase58(requesterB58) else { return resolve(nil) }
    resolve(node.hpsApprove(path: path, requester: requester).map(b64))
  }

  @objc(hpsDeny:path:requester:resolver:rejecter:)
  func hpsDeny(_ handle: Int, path: String, requester requesterB58: String, resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    guard let node = node(handle) else { return reject("hop_error", "unknown node handle", nil) }
    guard let requester = HopAddress.fromBase58(requesterB58) else { return resolve(false) }
    resolve(node.hpsDeny(path: path, requester: requester))
  }

  // An unparsable address in the remove list FAILS the whole call rather than being skipped. Skipping
  // it would rotate the key and report success while the member the caller asked to revoke still holds
  // a usable one, which is the worst possible outcome to report as an ok.
  @objc(hpsRekey:path:newPath:remove:resolver:rejecter:)
  func hpsRekey(_ handle: Int, path: String, newPath: String, remove removeB58: [String],
                resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    guard let node = node(handle) else { return reject("hop_error", "unknown node handle", nil) }
    var remove: [Data] = []
    for text in removeB58 {
      guard let addr = HopAddress.fromBase58(text) else {
        return reject("hop_error", "unparsable address in the hps remove list: \(text)", nil)
      }
      remove.append(addr)
    }
    do {
      let ids = try node.hpsRekey(path: path, newPath: newPath, remove: remove)
      resolve(ids.map(b64))
    } catch {
      reject("hop_error", error.localizedDescription, error)
    }
  }

  @objc(hpsReach:path:resolver:rejecter:)
  func hpsReach(_ handle: Int, path: String, resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    guard let node = node(handle) else { return reject("hop_error", "unknown node handle", nil) }
    resolve(Int(node.hpsReach(path: path)))
  }

  @objc(hpsMembers:path:resolver:rejecter:)
  func hpsMembers(_ handle: Int, path: String, resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    guard let node = node(handle) else { return reject("hop_error", "unknown node handle", nil) }
    resolve(node.hpsMembers(path: path).map(HopAddress.base58))
  }

  @objc(hpsMyTopics:resolver:rejecter:)
  func hpsMyTopics(_ handle: Int, resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    guard let node = node(handle) else { return reject("hop_error", "unknown node handle", nil) }
    resolve(node.hpsMyTopics().map { topic -> [String: Any] in
      [
        "host": HopAddress.base58(topic.host),
        "path": topic.path,
        "kind": name(topic.kind),
        "hosting": topic.hosting,
        "access": name(topic.access),
      ]
    })
  }

  @objc(hpsBrowse:resolver:rejecter:)
  func hpsBrowse(_ handle: Int, resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    guard let node = node(handle) else { return reject("hop_error", "unknown node handle", nil) }
    resolve(node.hpsBrowse().map { topic -> [String: Any] in
      [
        "host": HopAddress.base58(topic.host),
        "path": topic.path,
        "kind": name(topic.kind),
        "title": topic.title,
        "summary": topic.summary,
        "access": name(topic.access),
      ]
    })
  }

  // MARK: pump

  @objc(startPump:intervalMs:resolver:rejecter:)
  func startPump(_ handle: Int, intervalMs: Double, resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    guard let entry = entry(for: handle) else { return reject("hop_error", "unknown node handle", nil) }
    lock.lock()
    entry.timer?.cancel()
    let timer = DispatchSource.makeTimerSource(queue: pumpQueue)
    let interval = max(intervalMs, 10) / 1000.0
    timer.schedule(deadline: .now(), repeating: interval)
    timer.setEventHandler { [weak self] in self?.pump(handle) }
    entry.timer = timer
    lock.unlock()
    timer.resume()
    entry.runtime.start()
    _ = emitBearerSnapshot(entry, force: true)
    resolve(nil)
  }

  @objc(stopPump:resolver:rejecter:)
  func stopPump(_ handle: Int, resolver resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    guard let entry = entry(for: handle) else { return reject("hop_error", "unknown node handle", nil) }
    lock.lock()
    entry.timer?.cancel()
    entry.timer = nil
    lock.unlock()
    pumpQueue.async {
      entry.runtime.stop()
      _ = self.emitBearerSnapshot(entry)
      resolve(nil)
    }
  }

  private func pump(_ handle: Int) {
    guard let entry = entry(for: handle) else { return }
    let node = entry.node
    guard self.entry(for: handle) === entry else { return }
    entry.runtime.tick(nowMs: UInt64(Date().timeIntervalSince1970 * 1000))
    guard self.entry(for: handle) === entry else { return }
    _ = emitBearerSnapshot(entry)
    guard self.entry(for: handle) === entry else { return }
    node.drainOutgoing { link, bytes in
      guard self.entry(for: handle) === entry else { return }
      if entry.runtime.bearers.transportName(of: link) != nil {
        entry.runtime.bearers.send(bytes, on: link)
      } else {
        self.send("HopMesh:outgoing", ["node": handle, "link": Int(link), "bytes": self.b64(bytes)])
      }
    }
    guard self.entry(for: handle) === entry else { return }
    node.pollInbox { m in
      guard self.entry(for: handle) === entry else { return }
      let idB64 = self.b64(m.id)
      self.lock.lock()
      guard let currentEntry = self.nodes[handle], currentEntry === entry else { self.lock.unlock(); return }
      if currentEntry.inFlight.contains(idB64) { self.lock.unlock(); return }
      currentEntry.inFlight.insert(idB64)
      self.lock.unlock()

      self.send("HopMesh:message", [
        "node": handle,
        "id": idB64,
        "from": HopAddress.base58(m.from),
        "contentType": m.contentType,
        "body": self.b64(m.body),
        "hops": Int(m.hops),
        "createdAt": Double(m.createdAt),
      ])
    }
    guard self.entry(for: handle) === entry else { return }
    node.pollServiceRequestsAccepting { r in
      guard self.entry(for: handle) === entry else { return false }
      let ridB64 = self.b64(r.requestId)
      self.lock.lock()
      guard let currentEntry = self.nodes[handle], currentEntry === entry else { self.lock.unlock(); return false }
      if currentEntry.inFlight.contains(ridB64) { self.lock.unlock(); return false }
      currentEntry.inFlight.insert(ridB64)
      self.lock.unlock()

      self.send("HopMesh:serviceRequest", [
        "node": handle,
        "from": HopAddress.base58(r.from),
        "requestId": ridB64,
        "service": r.service,
        "method": r.method,
        "args": self.b64(r.args),
      ])
      return false
    }
    guard self.entry(for: handle) === entry else { return }
    node.pollServiceResponses { r in
      guard self.entry(for: handle) === entry else { return }
      let ridB64 = self.b64(r.forRequestId)
      self.lock.lock()
      guard let currentEntry = self.nodes[handle], currentEntry === entry else { self.lock.unlock(); return }
      if currentEntry.inFlight.contains(ridB64) { self.lock.unlock(); return }
      currentEntry.inFlight.insert(ridB64)
      self.lock.unlock()

      self.send("HopMesh:serviceResponse", [
        "node": handle,
        "from": HopAddress.base58(r.from),
        "forRequestId": ridB64,
        "status": Int(r.status),
        "body": self.b64(r.body),
      ])
    }
    guard self.entry(for: handle) === entry else { return }
    node.pollHpsMessages { m in
      guard self.entry(for: handle) === entry else { return }
      let idB64 = self.b64(m.id)
      self.lock.lock()
      guard let currentEntry = self.nodes[handle], currentEntry === entry else { self.lock.unlock(); return }
      if currentEntry.inFlight.contains(idB64) { self.lock.unlock(); return }
      currentEntry.inFlight.insert(idB64)
      self.lock.unlock()

      self.send("HopMesh:hpsMessage", [
        "node": handle,
        "id": idB64,
        "path": m.path,
        "sender": HopAddress.base58(m.sender),
        "body": self.b64(m.body),
      ])
    }
    guard self.entry(for: handle) === entry else { return }
    node.pollHpsInvites { inv in
      guard self.entry(for: handle) === entry else { return }
      self.send("HopMesh:hpsInvite", [
        "node": handle,
        "host": HopAddress.base58(inv.host),
        "path": inv.path,
        "kind": self.name(inv.kind),
      ])
    }
  }

  // MARK: address helpers

  @objc(addressToBase58:resolver:rejecter:)
  func addressToBase58(_ bytesB64: String, resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    resolve(HopAddress.base58(data(bytesB64)))
  }

  @objc(addressFromBase58:resolver:rejecter:)
  func addressFromBase58(_ text: String, resolver resolve: RCTPromiseResolveBlock, rejecter reject: RCTPromiseRejectBlock) {
    resolve(HopAddress.fromBase58(text).map(b64))
  }

  // Only emit when JS is listening (avoids RCTEventEmitter warnings during startup/teardown).
  private func send(_ event: String, _ body: [String: Any]) {
    guard hasListeners else { return }
    sendEvent(withName: event, body: body)
  }
}
