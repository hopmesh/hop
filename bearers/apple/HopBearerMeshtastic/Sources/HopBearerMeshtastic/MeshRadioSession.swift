import Foundation

// The port and session run on the same serial queue. The port contains no Bluetooth types.
protocol MeshRadioPort: AnyObject {
    func write(_ bytes: [UInt8]) -> Bool
    func read() -> Bool
    func schedule(delayMs: Int, action: @escaping () -> Void)
    func received(_ bytes: [UInt8])
    func configured()
    func failed()
}

extension MeshRadioPort {
    func configured() {}
}

final class MeshRadioSession {
    private struct Write {
        let bytes: [UInt8]
        let config: Bool
    }
    private weak var port: MeshRadioPort?
    private var writes: [Write] = []
    private var operation: String?
    private var pendingRead = false
    private var configWritten = false
    private var writingConfig = false
    private var configured = false
    private var configNonce: UInt32 = 0
    private var reads = 0
    private var queueFree = true
    private var backpressureGeneration = 0
    private var active = true
    private var dispatching = false

    init(port: MeshRadioPort) { self.port = port }

    func send(_ bytes: [UInt8], nonce: UInt32? = nil) {
        guard active else { return }
        if let nonce {
            configNonce = nonce
            writes.insert(Write(bytes: bytes, config: true), at: 0)
        } else {
            writes.append(Write(bytes: bytes, config: false))
        }
        pump()
    }

    func notification() {
        guard active, configWritten else { return }
        pendingRead = true
        pump()
    }

    func written(_ success: Bool) {
        guard active, operation == "write" else { return }
        operation = nil
        guard success else {
            fail()
            return
        }
        if writingConfig { configWritten = true }
        pendingRead = true
        pump()
    }

    func readComplete(_ bytes: [UInt8]?, success: Bool) {
        guard active, operation == "read" else { return }
        operation = nil
        guard success, let bytes else {
            fail()
            return
        }
        if bytes.isEmpty {
            reads = 0
        } else {
            reads += 1
            guard reads <= (configured ? 64 : 1024) else {
                fail()
                return
            }
            pendingRead = true
            dispatching = true
            switch MeshtasticProto.decodeFromRadio(bytes) {
            case .configComplete(let nonce) where nonce == configNonce:
                configured = true
                reads = 0
                port?.configured()
            case .queueStatus(let free):
                queueFree = free > 0
                backpressureGeneration += 1
                let generation = backpressureGeneration
                if !queueFree {
                    port?.schedule(delayMs: 10_000) { [weak self] in
                        guard let self, self.active, self.backpressureGeneration == generation
                        else { return }
                        self.queueFree = true
                        self.pump()
                    }
                }
            default: break
            }
            port?.received(bytes)
            dispatching = false
        }
        pump()
    }

    func close() {
        active = false
        writes.removeAll()
        operation = nil
        pendingRead = false
        backpressureGeneration += 1
    }

    private func fail() {
        close()
        port?.failed()
    }

    private func pump() {
        guard active, operation == nil, !dispatching else { return }
        if configWritten && pendingRead {
            pendingRead = false
            operation = "read"
            if port?.read() != true { fail() }
            return
        }
        guard let first = writes.first, first.config || (configWritten && queueFree) else { return }
        writes.removeFirst()
        writingConfig = first.config
        operation = "write"
        if port?.write(first.bytes) != true { fail() }
    }
}
