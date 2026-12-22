// relaymac - a headless macOS Hop client that drives the HopDriver runtime in RELAY-ONLY mode
// (`role: .relayOnly`): it connects ONLY the cloud relay - NO BLE (no advertise/scan), no LAN, no
// Wi-Fi - so it never appears on Bluetooth and the ONLY path to a peer is the relay. Used to test
// the relay routing path in isolation (it stands in for a remote sender): it sends a §39 PRIVATE
// message to a target address over the relay and reports whether it routes + Delivers.
//
//   swift run relaymac <base58-target-address> [--relay <url>] [--timeout <seconds>]
//   swift run relaymac listen [--relay <url>]
//
// `listen` prints this node's full address and then only receives. Two copies on one Mac therefore
// prove a relay end to end with no handset: start `listen`, copy the address it prints, and send to
// it from a second copy. A delivery through one relay reports `forwardHops=2` (sender to relay,
// relay to listener). `--relay` points both copies at another hop-relayd, such as a local one.
import Foundation
import HopDriver

func log(_ s: String) {
    let t = Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 100000)
    print("[\(String(format: "%.1f", t))] \(s)")
}
setvbuf(stdout, nil, _IONBF, 0)

func usage() -> Never {
    print("usage: relaymac <base58-target-address>|listen [--relay <url>] [--timeout <seconds>]")
    exit(2)
}

var relay = HopBearer.defaultRelay  // wss://relay.hopme.sh/
var timeout: TimeInterval = 120
var positional: [String] = []
var rest = Array(CommandLine.arguments.dropFirst())
while !rest.isEmpty {
    let arg = rest.removeFirst()
    switch arg {
    case "--relay":
        guard !rest.isEmpty else { usage() }
        relay = rest.removeFirst()
    case "--timeout":
        guard !rest.isEmpty, let seconds = TimeInterval(rest.removeFirst()), seconds > 0 else {
            usage()
        }
        timeout = seconds
    default:
        if arg.hasPrefix("--") { usage() }
        positional.append(arg)
    }
}
guard positional.count <= 1 else { usage() }
let listening = positional.first == "listen"
let target = positional.first ?? "qwZi1GToZBJSJpggAD4Rr2cp6ibqXR4QqedKayvPzxe"
let marker = "relayonly-\(Int(Date().timeIntervalSince1970) % 100000)"

// Every HopDriver process keeps a message mirror in Application Support, and a debug build also
// writes a plaintext copy to Documents. Give each run a throwaway home, so two copies never share
// those files, a listener never reports a message from an earlier run, and nothing lands in the
// real home folder.
let scratchHome = NSTemporaryDirectory() + "relaymac-home-\(UUID().uuidString)"
try? FileManager.default.createDirectory(atPath: scratchHome, withIntermediateDirectories: true)
setenv("CFFIXED_USER_HOME", scratchHome, 1)
let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .path
guard support.hasPrefix(scratchHome) else {
    print("relaymac: the message mirror would be written outside the throwaway home: \(support)")
    exit(2)
}
func finish(_ code: Int32) -> Never {
    try? FileManager.default.removeItem(atPath: scratchHome)
    exit(code)
}

let config = HopBearer.Config(
    dbPath: scratchHome + "/relaymac.db",
    deviceSeed: Data((0..<32).map { _ in UInt8.random(in: 0...255) }),
    appSecret: HopBearer.appSecret,
    displayName: "MacRelayOnly",
    defaultRelay: relay,
    role: .relayOnly)  // relay and NOTHING else - no BLE/LAN/Wi-Fi (role-enforced)

let bearer = HopBearer(config: config)
bearer.start(name: "MacRelayOnly")  // also publishes our prekey (so the private ACK can seal back)
if listening {
    log("relay-only listener up - address=\(bearer.myAddress) relay=\(relay)")
} else {
    log(
        "relay-only client up - addr \(bearer.myAddress.prefix(8)) → target \(target.prefix(8)) marker=\(marker) relay=\(relay)"
    )
}

var sent = false
var ticks = 0
var printed = Set<UUID>()
let started = Date()
Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { _ in
    ticks += 1
    let rs = bearer.relayStatus
    for m in bearer.messages where m.incoming && !printed.contains(m.id) {
        printed.insert(m.id)
        log("RX from \(m.peer) [\(m.contentType)] hops=\(m.hops): \(m.text)")
    }
    if listening {
        if ticks % 3 == 0 { log("status: relay=\(rs) received=\(printed.count)") }
        return
    }
    // The idle state reads "not connected", so match the whole word, not a substring.
    if rs == "connected" && !sent {
        sent = true
        let result = bearer.sendTo(addressBase58: target, text: marker)
        log("sent PRIVATE '\(marker)' to \(target.prefix(8)) over the relay result=\(result)")
    }
    let mine = bearer.messages.first { !$0.incoming && $0.text == marker }
    if let mine, mine.delivered {
        log(
            "DELIVERED delivered=true forwardHops=\(mine.deliveryHops) - relay→device routing works (P4)"
        )
        finish(0)
    }
    if ticks % 3 == 0 {
        log(
            "status: relay=\(rs) reachable=\(bearer.reachable.count) secured=\(bearer.secured.count) delivered=false"
        )
    }
    if Date().timeIntervalSince(started) > timeout {
        log("TIMEOUT delivered=false sent=\(sent) relay=\(rs) after \(Int(timeout))s")
        finish(3)
    }
}
RunLoop.main.run()
