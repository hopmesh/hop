import Darwin
import Foundation
import HopBearerMeshtastic
import HopDriver

private func stamp() -> String {
    ISO8601DateFormatter().string(from: Date())
}

private func proofLog(_ message: String) {
    print("\(stamp()) RNMAC \(message)")
}

private var cleanupHome: String?
private func fail(_ message: String) -> Never {
    if let home = cleanupHome { try? FileManager.default.removeItem(atPath: home) }
    proofLog("fatal \(message)")
    exit(2)
}

setvbuf(stdout, nil, _IONBF, 0)
let scratchHome = NSTemporaryDirectory() + "rn-mac-peer-home-\(UUID().uuidString)"
cleanupHome = scratchHome
do {
    try FileManager.default.createDirectory(atPath: scratchHome, withIntermediateDirectories: true)
} catch {
    fail("cannot create throwaway home: \(error)")
}
setenv("CFFIXED_USER_HOME", scratchHome, 1)
let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .path
guard support.hasPrefix(scratchHome + "/") else {
    fail("message mirror path is outside throwaway home: \(support)")
}
func finish(_ code: Int32) -> Never {
    try? FileManager.default.removeItem(atPath: scratchHome)
    exit(code)
}

let args = CommandLine.arguments
guard args.count >= 2 else {
    fail("usage: RnMacPeer selftest|lora-scan|ble|lan|lora")
}
let bearerName = args[1]
if bearerName == "lora-scan" {
    guard args.count == 2 else { fail("usage: RnMacPeer lora-scan") }
    let scanner = MeshtasticBearer(myId: Data((0..<16).map { _ in UInt8.random(in: 0...255) }))
    scanner.scan(timeoutMs: 8000) { radios in
        for radio in radios {
            proofLog("lora-radio id=\(radio.id) name=\(radio.name ?? "")")
        }
        finish(0)
    }
    RunLoop.main.run()
}
if bearerName == "selftest" {
    guard args.count == 2 else { fail("usage: RnMacPeer selftest") }
    let config = HopBearer.Config(
        dbPath: scratchHome + "/selftest.db",
        deviceSeed: Data((0..<32).map { _ in UInt8.random(in: 0...255) }),
        appSecret: HopBearer.appSecret,
        displayName: "RN Mac selftest",
        defaultRelay: nil,
        role: .relayOnly
    )
    let hop = HopBearer(config: config)
    hop.start(name: config.displayName)
    guard !hop.myAddress.isEmpty else { fail("selftest has no address") }
    proofLog("selftest core=ok address=\(hop.myAddress)")
    finish(0)
}
guard ["ble", "lan", "lora"].contains(bearerName) else { fail("bearer must be ble, lan or lora") }
let required = bearerName == "lora" ? 5 : 4
guard args.count == required || args.count == required + 2 else {
    fail(
        "usage: RnMacPeer ble|lan <address> <nonce> [--hold-seconds N], or lora <address> <nonce> <uuid> [--hold-seconds N]"
    )
}
var holdSeconds: Int?
if args.count == required + 2 {
    guard args[required] == "--hold-seconds", let value = Int(args[required + 1]),
        (1...3600).contains(value)
    else {
        fail("--hold-seconds requires an integer from 1 to 3600")
    }
    holdSeconds = value
}
let destination = args[2]
let nonce = args[3]
let radioId = bearerName == "lora" ? UUID(uuidString: args[4]) : nil
if bearerName == "lora" && radioId == nil { fail("invalid lora radio UUID") }
let role: HopBearer.Role = bearerName == "ble" ? .centralOnly : .full
let config = HopBearer.Config(
    dbPath: scratchHome + "/peer.db",
    deviceSeed: Data((0..<32).map { _ in UInt8.random(in: 0...255) }),
    appSecret: HopBearer.appSecret,
    displayName: "RN Mac \(bearerName.uppercased()) proof",
    defaultRelay: nil,
    role: role,
    meshtasticPeripheralId: radioId
)
let hop = HopBearer(config: config)
hop.start(name: config.displayName)

if bearerName == "ble" {
    _ = hop.setTransportEnabled("P2P", false)
} else {
    _ = hop.setTransportEnabled("BT", false)
    _ = hop.setTransportEnabled("P2P", false)
    if bearerName == "lora" {
        _ = hop.setTransportEnabled("LAN", false)
    } else {
        _ = hop.setTransportEnabled("LoRa", false)
    }
}

var sent = false
let started = Date()
var activeSince: TimeInterval?
var lastHoldLog: TimeInterval?
Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { timer in
    let states = hop.transportStates()
    let active = hop.activeTransportCounts()
    let isolated: Bool
    if bearerName == "ble" {
        isolated = states["BT"] == true && states["P2P"] == false && states["LAN"] == nil
    } else if bearerName == "lora" {
        isolated =
            states["BT"] == false && states["P2P"] == false
            && states["LAN"] == false && states["LoRa"] == true
            && active.allSatisfy { $0.key == "LoRa" || $0.value == 0 }
    } else {
        isolated =
            states["BT"] == false && states["P2P"] == false && states["LoRa"] == false
            && states["LAN"] == true
    }

    var readyToSend = isolated
    if let holdSeconds, !sent {
        let now = ProcessInfo.processInfo.systemUptime
        let tag = bearerName == "ble" ? "BT" : (bearerName == "lan" ? "LAN" : "LoRa")
        let count = active[tag] ?? 0
        if isolated && count > 0 {
            if activeSince == nil { activeSince = now }
        } else {
            activeSince = nil
        }
        let elapsed = activeSince.map { Int(now - $0) } ?? 0
        if lastHoldLog == nil || now - lastHoldLog! >= 1
            || (activeSince != nil && elapsed >= holdSeconds)
        {
            proofLog("hold bearer=\(bearerName) elapsed=\(elapsed) active=\(active)")
            lastHoldLog = now
        }
        readyToSend = activeSince != nil && elapsed >= holdSeconds
    }
    if !sent && readyToSend {
        sent = true
        let result = hop.sendTo(addressBase58: destination, text: nonce)
        proofLog(
            "send bearer=\(bearerName) nonce=\(nonce) to=\(destination) result=\(result) states=\(states) active=\(active)"
        )
    }

    if let message = hop.messages.first(where: { !$0.incoming && $0.text == nonce && $0.delivered })
    {
        proofLog(
            "ack bearer=\(bearerName) nonce=\(nonce) delivered=true deliveryMs=\(message.deliveryMs) hops=\(message.deliveryHops)"
        )
        timer.invalidate()
        finish(0)
    }

    if Date().timeIntervalSince(started)
        > TimeInterval((bearerName == "lora" ? 600 : 90) + (holdSeconds ?? 0))
    {
        proofLog(
            "timeout bearer=\(bearerName) nonce=\(nonce) sent=\(sent) states=\(states) active=\(active)"
        )
        timer.invalidate()
        finish(3)
    }
}
RunLoop.main.run()
