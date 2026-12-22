// CoreBluetoothMeshtasticRadio, the REAL Meshtastic device connection: a CoreBluetooth central that scans
// for a Meshtastic radio, connects over its GATT service, and moves ToRadio/FromRadio protobuf frames.
// This is the radio glue for MeshtasticBearer, split into its own file so the coverage gate can EXCLUDE it
// from the denominator (see the apple CI job): CoreBluetooth has no headless support, so none of this can
// run under `swift test`. The bearer's state machine and all Meshtastic protocol parsing live in the
// testable files (MeshtasticBearer.swift / MeshtasticWire.swift); this file is exercised only on device.
//
// Meshtastic BLE protocol (the stable "BLE API"):
//   Service          6ba1b218-15a8-461f-9fa8-5dcae273eafd
//   ToRadio  (write) f75c76d2-129e-4dad-a1dd-7866124401e7   the phone writes one ToRadio protobuf per write
//   FromRadio (read) 2c55e69e-4993-11ed-b878-0242ac120002   each READ returns one FromRadio protobuf, or
//                                                            empty once the radio's queue is drained
//   FromNum (notify) ed9da18c-a800-4f66-a670-aa7547e34453   notifies when new FromRadio frames are queued
//
// Flow: connect, discover the three characteristics, subscribe to FromNum, then WRITE want_config and
// DRAIN FromRadio (read until empty) on every FromNum notification.

import Foundation
import CoreBluetooth

#if canImport(HopContract)
import HopContract
#endif
final class CoreBluetoothMeshtasticRadio: NSObject, MeshtasticRadio, MeshRadioPort {
    var onConnect: ((UInt64) -> Void)?
    var onDisconnect: ((UInt64) -> Void)?
    var onFromRadio: ((UInt64, [UInt8]) -> Void)?
    private let selection = MeshRadioSelection()
    var trustedPeripheralIdentifier: UUID? {
        get { selection.get() }
        set { selection.set(newValue) }
    }
    static let serviceUUID = CBUUID(string: "6ba1b218-15a8-461f-9fa8-5dcae273eafd")
    static let toRadioUUID = CBUUID(string: "f75c76d2-129e-4dad-a1dd-7866124401e7")
    static let fromRadioUUID = CBUUID(string: "2c55e69e-4993-11ed-b878-0242ac120002")
    static let fromNumUUID = CBUUID(string: "ed9da18c-a800-4f66-a670-aa7547e34453")

    private let cbQueue = DispatchQueue(label: "hop.mesh.cb")
    private let queueKey = DispatchSpecificKey<Bool>()
    private var central: CBCentralManager?
    private var inventoryCentral: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var toRadio: CBCharacteristic?
    private var fromRadio: CBCharacteristic?
    private var session: MeshRadioSession?
    private var sessionGeneration: UInt64 = 0
    private var running = false
    private var retryMs = 1000
    private var retryNotBefore: UInt64 = 0
    private var generation = 0
    private var scanCompletion: (([MeshtasticRadioInfo]) -> Void)?
    private var found: [String: MeshtasticRadioInfo] = [:]

    override init() {
        super.init()
        cbQueue.setSpecific(key: queueKey, value: true)
    }

    private func onQueueSync(_ action: () -> Void) {
        if DispatchQueue.getSpecific(key: queueKey) == true { action() }
        else { cbQueue.sync(execute: action) }
    }

    func start() {
        cbQueue.async {
            self.running = true
            if self.central == nil {
                self.central = CBCentralManager(delegate: self, queue: self.cbQueue)
            } else {
                self.scanIfPowered()
            }
        }
    }

    func stop() {
        cbQueue.async {
            self.running = false
            self.generation += 1
            self.central?.stopScan()
            self.disconnect(report: false)
        }
    }

    func setRadio(_ id: String?) {
        let identifier = id.flatMap(UUID.init(uuidString:))
        guard selection.set(identifier) else { return }
        onQueueSync {
            generation += 1
            central?.stopScan()
            disconnect(report: true)
            retryMs = 1000
            retryNotBefore = 0
            scanIfPowered()
        }
    }

    func scan(timeoutMs: Int, completion: @escaping ([MeshtasticRadioInfo]) -> Void) {
        cbQueue.async {
            guard timeoutMs > 0, self.scanCompletion == nil else {
                completion([])
                return
            }
            self.found.removeAll()
            self.scanCompletion = completion
            self.inventoryCentral = CBCentralManager(delegate: self, queue: self.cbQueue)
            self.cbQueue.asyncAfter(deadline: .now() + .milliseconds(timeoutMs)) {
                guard let finish = self.scanCompletion else { return }
                self.scanCompletion = nil
                self.inventoryCentral?.stopScan()
                self.inventoryCentral = nil
                finish(Array(self.found.values))
            }
        }
    }

    func send(toRadio bytes: [UInt8], generation: UInt64) {
        cbQueue.async {
            guard generation == self.sessionGeneration else { return }
            var reader = ProtoReader(bytes)
            let tag = reader.readTag()
            let nonce =
                tag?.0 == 3 && tag?.1 == 0
                ? reader.readVarint().flatMap(UInt32.init(exactly:)) : nil
            self.session?.send(bytes, nonce: nonce)
        }
    }

    func write(_ bytes: [UInt8]) -> Bool {
        guard let peripheral, let toRadio else { return false }
        peripheral.writeValue(Data(bytes), for: toRadio, type: .withResponse)
        return true
    }

    func read() -> Bool {
        guard let peripheral, let fromRadio else { return false }
        peripheral.readValue(for: fromRadio)
        return true
    }

    func schedule(delayMs: Int, action: @escaping () -> Void) {
        cbQueue.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: action)
    }
    func received(_ bytes: [UInt8]) { onFromRadio?(sessionGeneration, bytes) }
    func configured() { retryMs = 1000 }
    func failed() { retry() }

    func setSessionForTest(_ generation: UInt64, session: MeshRadioSession) {
        onQueueSync { sessionGeneration = generation; self.session = session }
    }

    func awaitQueueForTest() { onQueueSync {} }

    func holdRetryForTest(_ delayMs: UInt64) {
        onQueueSync { retryNotBefore = DispatchTime.now().uptimeNanoseconds + delayMs * 1_000_000 }
    }

    func routeDiscovery(_ id: UUID, inventory: Bool, connect: () -> Void) {
        guard inventory || DispatchTime.now().uptimeNanoseconds >= retryNotBefore else { return }
        selection.discovered(id, inventory: inventory, connect: connect)
    }

    private func scanIfPowered() {
        guard let central, central.state == .poweredOn else { return }
        guard running, trustedPeripheralIdentifier != nil, peripheral == nil,
              DispatchTime.now().uptimeNanoseconds >= retryNotBefore else { return }
        central.scanForPeripherals(withServices: [Self.serviceUUID])
    }

    private func disconnect(report: Bool) {
        session?.close()
        session = nil
        let previous = peripheral
        peripheral = nil
        toRadio = nil
        fromRadio = nil
        if let previous {
            central?.cancelPeripheralConnection(previous)
            if report { onDisconnect?(sessionGeneration) }
        }
    }

    private func retry() {
        disconnect(report: true)
        guard running, trustedPeripheralIdentifier != nil else { return }
        generation += 1
        let token = generation
        let delay = retryMs
        retryNotBefore = DispatchTime.now().uptimeNanoseconds + UInt64(delay) * 1_000_000
        retryMs = min(retryMs * 2, 30_000)
        cbQueue.asyncAfter(deadline: .now() + .milliseconds(delay)) {
            if self.generation == token { self.scanIfPowered() }
        }
    }
}

extension CoreBluetoothMeshtasticRadio: CBCentralManagerDelegate, CBPeripheralDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central === inventoryCentral {
            if central.state == .poweredOn { central.scanForPeripherals(withServices: [Self.serviceUUID]) }
            return
        }
        guard central === self.central else { return }
        if central.state != .poweredOn, peripheral != nil { retry() }
        scanIfPowered()
    }

    func centralManager(
        _ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any], rssi RSSI: NSNumber
    ) {
        if central === inventoryCentral {
            let id = peripheral.identifier.uuidString
            found[id] = MeshtasticRadioInfo(id: id, name: peripheral.name, bonded: false)
            return
        }
        guard central === self.central, running, self.peripheral == nil,
              DispatchTime.now().uptimeNanoseconds >= retryNotBefore else { return }
        routeDiscovery(peripheral.identifier, inventory: false) {
            self.peripheral = peripheral
            peripheral.delegate = self
            central.stopScan()
            central.connect(peripheral)
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard peripheral === self.peripheral else { return }
        peripheral.discoverServices([Self.serviceUUID])
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        guard peripheral === self.peripheral else { return }
        retry()
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral,
                        error: Error?) {
        guard peripheral === self.peripheral else { return }
        retry()
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral === self.peripheral else { return }
        guard error == nil,
            let service = peripheral.services?.first(where: { $0.uuid == Self.serviceUUID })
        else {
            retry()
            return
        }
        peripheral.discoverCharacteristics(
            [Self.toRadioUUID, Self.fromRadioUUID, Self.fromNumUUID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService,
                    error: Error?) {
        guard peripheral === self.peripheral else { return }
        guard error == nil else {
            retry()
            return
        }
        var notify: CBCharacteristic?
        for characteristic in service.characteristics ?? [] {
            switch characteristic.uuid {
            case Self.toRadioUUID: toRadio = characteristic
            case Self.fromRadioUUID: fromRadio = characteristic
            case Self.fromNumUUID: notify = characteristic
            default: break
            }
        }
        guard toRadio != nil, fromRadio != nil, let notify else {
            retry()
            return
        }
        peripheral.setNotifyValue(true, for: notify)
    }

    func peripheral(
        _ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard peripheral === self.peripheral, characteristic.uuid == Self.fromNumUUID else {
            return
        }
        guard error == nil, characteristic.isNotifying else {
            retry()
            return
        }
        sessionGeneration &+= 1
        session = MeshRadioSession(port: self)
        onConnect?(sessionGeneration)
    }

    func peripheral(
        _ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?
    ) {
        guard peripheral === self.peripheral, characteristic.uuid == Self.toRadioUUID else {
            return
        }
        session?.written(error == nil)
    }

    func peripheral(
        _ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard peripheral === self.peripheral else { return }
        if characteristic.uuid == Self.fromNumUUID {
            if error == nil { session?.notification() } else { retry() }
        } else if characteristic.uuid == Self.fromRadioUUID {
            session?.readComplete(characteristic.value.map(Array.init), success: error == nil)
        }
    }
}
