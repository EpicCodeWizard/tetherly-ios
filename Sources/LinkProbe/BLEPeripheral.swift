import Foundation
import LinkProbeCore
#if canImport(CoreBluetooth)
import CoreBluetooth

/// The phone's end of the Bluetooth LE coordination transport: a GATT peripheral with one service
/// (`BLEWire.serviceUUID`), a write characteristic the PC writes to (with response) and a notify
/// characteristic the phone answers on. Both require encryption, so the existing bond protects the
/// blobs and tokens (a first use may show the system pairing prompt). The bytes of the newline JSON
/// protocol travel as framed chunks (`BLEFraming.swift`); one PC subscription is one connection.
///
/// Platform: CoreBluetooth, `CBPeripheralManager`, iOS 6 or later (the project baseline is iOS 17,
/// so nothing here is gated). `maximumUpdateValueLength` is the negotiated ATT MTU minus 3.
///
/// Background limits: advertising only works while the app is in the foreground, or, with the
/// `bluetooth-peripheral` background mode (set in Info.plist), in a reduced form where the
/// service UUID moves to an overflow area that only a scan filtered by that exact UUID can see.
/// Keep the app open during setup. Needs `NSBluetoothAlwaysUsageDescription` in Info.plist.
///
/// One manager for the app's lifetime (`shared`): the same service also carries the data link's
/// characteristic pair (`8B1F5A03`/`04`, see `BLEDataPipe`), which must outlive the probe's
/// listener restarts. `start`/`stop` only switch the coordination side.
final class BLEPeripheral: NSObject, CBPeripheralManagerDelegate {
    static let shared = BLEPeripheral()

    private let q = DispatchQueue(label: "linkprobe.ble")
    private var manager: CBPeripheralManager?
    private var writeChar: CBMutableCharacteristic?
    private var notifyChar: CBMutableCharacteristic?
    private var dataWriteChar: CBMutableCharacteristic?
    private var dataNotifyChar: CBMutableCharacteristic?
    private var serviceAdded = false
    private var wantCoordination = false
    private var wantData = false
    private var wantAdvertising: Bool { wantCoordination || wantData }
    private var connection: BLEConnection?
    /// the PC subscribed to the data notify characteristic
    private var dataCentral: CBCentral?
    private var dataGeneration = 0
    /// raw chunks for the data notify characteristic; `done` rides on the last chunk of a send
    private var dataOut: [(chunk: [UInt8], done: ((Bool) -> Void)?)] = []
    /// PC writes that came before its subscription (bounded; a PC writes after subscribing)
    private var dataEarly: [UInt8] = []
    fileprivate weak var dataSink: BLEDataSink?
    /// called on the BLE queue for each PC that subscribes
    var onConnection: ((CoordConnection) -> Void)?
    var logLine: ((String) -> Void)?

    static let serviceID = CBUUID(string: BLEWire.serviceUUID)

    /// Coordination on (the probe's listener).
    func start() {
        q.async {
            self.wantCoordination = true
            self.ensureManager()
        }
    }

    /// Coordination off; the data side keeps the manager and its advertising.
    func stop() {
        q.async {
            self.wantCoordination = false
            if !self.wantData { self.manager?.stopAdvertising() }
            self.connection?.close()
            self.connection = nil
        }
    }

    private func ensureManager() {
        if manager == nil {
            manager = CBPeripheralManager(delegate: self, queue: q, options: [CBPeripheralManagerOptionShowPowerAlertKey: false])
        } else {
            advertiseIfReady()
        }
    }

    // MARK: - data side (BLEDataPipe)

    fileprivate func setData(_ on: Bool, sink: BLEDataSink?) {
        q.async {
            self.wantData = on
            self.dataSink = sink
            if on { self.ensureManager() } else {
                if !self.wantCoordination { self.manager?.stopAdvertising() }
                self.endData()
            }
        }
    }

    /// Re-advertises if iOS dropped it while suspended (scene activation).
    fileprivate func refresh() { q.async { if self.manager != nil { self.advertiseIfReady() } } }

    fileprivate func sendData(_ bytes: [UInt8], generation: Int, done: @escaping (Bool) -> Void) {
        q.async {
            guard generation == self.dataGeneration, let c = self.dataCentral else { done(false); return }
            // raw chunks of the byte stream, one notification each (ATT MTU - 3)
            let size = max(1, c.maximumUpdateValueLength)
            var i = 0
            if bytes.isEmpty { done(true); return }
            while i < bytes.count {
                let n = min(size, bytes.count - i)
                self.dataOut.append((Array(bytes[i..<i + n]), i + n == bytes.count ? done : nil))
                i += n
            }
            self.drainData()
        }
    }

    private func drainData() {
        guard let m = manager, let c = dataCentral, let ch = dataNotifyChar else { return }
        while let first = dataOut.first {
            if !m.updateValue(Data(first.chunk), for: ch, onSubscribedCentrals: [c]) { return }
            dataOut.removeFirst()
            first.done?(true)
        }
    }

    private func endData() {
        let pending = dataOut
        dataOut = []
        dataEarly = []
        let wasOpen = dataCentral != nil
        dataCentral = nil
        dataGeneration += 1
        pending.forEach { $0.done?(false) }
        if wasOpen { dataSink?.bleDataClosed() }
        advertiseIfReady()
    }

    // MARK: - CBPeripheralManagerDelegate

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        logLine?("bluetooth state \(peripheral.state.rawValue)")
        guard peripheral.state == .poweredOn else {
            // radio off or reset: the subscription is gone, and the service is added again on power on
            endData()
            if serviceAdded { peripheral.removeAllServices(); serviceAdded = false }
            return
        }
        if !serviceAdded {
            let w = CBMutableCharacteristic(type: CBUUID(string: BLEWire.pcToPhoneUUID), properties: [.write], value: nil,
                                            permissions: [.writeEncryptionRequired])
            let n = CBMutableCharacteristic(type: CBUUID(string: BLEWire.phoneToPCUUID), properties: [.notifyEncryptionRequired], value: nil,
                                            permissions: [.readEncryptionRequired])
            // the data link's pair: the same security as coordination (bonded, encrypted)
            let dw = CBMutableCharacteristic(type: CBUUID(string: BLEDataPipe.pcToPhoneUUID), properties: [.write], value: nil,
                                             permissions: [.writeEncryptionRequired])
            let dn = CBMutableCharacteristic(type: CBUUID(string: BLEDataPipe.phoneToPCUUID), properties: [.notifyEncryptionRequired], value: nil,
                                             permissions: [.readEncryptionRequired])
            let svc = CBMutableService(type: BLEPeripheral.serviceID, primary: true)
            svc.characteristics = [w, n, dw, dn]
            writeChar = w; notifyChar = n; dataWriteChar = dw; dataNotifyChar = dn
            peripheral.add(svc)
        } else {
            advertiseIfReady()
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        if let e = error { logLine?("bluetooth service not added: \(e)"); return }
        serviceAdded = true
        advertiseIfReady()
    }

    private func advertiseIfReady() {
        // one PC at a time: a connected central (either side) needs no advertising
        guard wantAdvertising, serviceAdded, let m = manager, m.state == .poweredOn, connection == nil, dataCentral == nil, !m.isAdvertising else { return }
        m.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [BLEPeripheral.serviceID], CBAdvertisementDataLocalNameKey: "Tetherly"])
        logLine?("advertising the Tetherly link service")
    }

    func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        if let e = error { logLine?("advertising failed: \(e)") }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didSubscribeTo characteristic: CBCharacteristic) {
        if characteristic.uuid == dataNotifyChar?.uuid {
            guard wantData else { return }
            if dataCentral != nil { endData() }
            dataCentral = central
            peripheral.stopAdvertising()
            logLine?("PC subscribed to the data link over Bluetooth, MTU \(central.maximumUpdateValueLength + BLEWire.attOverhead)")
            let early = dataEarly
            dataEarly = []
            dataSink?.bleDataOpened(generation: dataGeneration)
            if !early.isEmpty { dataSink?.bleDataBytes(early) }
            return
        }
        guard characteristic.uuid == notifyChar?.uuid, let nc = notifyChar else { return }
        connection?.close()
        let c = BLEConnection(manager: peripheral, characteristic: nc, central: central, queue: q)
        c.onEnded = { [weak self, weak c] in
            guard let self = self, self.connection === c else { return }
            self.connection = nil
            self.advertiseIfReady()
        }
        connection = c
        peripheral.stopAdvertising()
        logLine?("PC subscribed over Bluetooth, MTU \(central.maximumUpdateValueLength + BLEWire.attOverhead)")
        onConnection?(c)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom characteristic: CBCharacteristic) {
        if characteristic.uuid == dataNotifyChar?.uuid {
            if dataCentral?.identifier == central.identifier { endData() }
            return
        }
        guard characteristic.uuid == notifyChar?.uuid else { return }
        connection?.peerGone()
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        for r in requests {
            guard let v = r.value else { continue }
            if r.characteristic.uuid == writeChar?.uuid {
                connection?.receive(chunk: Array(v))
            } else if r.characteristic.uuid == dataWriteChar?.uuid, wantData {
                if dataCentral != nil { dataSink?.bleDataBytes(Array(v)) } else if dataEarly.count < 65536 { dataEarly += Array(v) }
            }
        }
        if let first = requests.first { peripheral.respond(to: first, withResult: .success) }
    }

    func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        connection?.drain()
        drainData()
    }
}

/// The data link's side of the GATT service, for `DataLink`. Callbacks run on the BLE queue.
public protocol BLEDataSink: AnyObject {
    /// the PC subscribed to the phone-to-PC characteristic: a new carrier; `generation` tags its sends
    func bleDataOpened(generation: Int)
    func bleDataBytes(_ bytes: [UInt8])
    /// unsubscribed, disconnected or switched off
    func bleDataClosed()
}

/// The data characteristic pair on the coordination service: `8B1F5A03` (PC to phone, write with
/// response) and `8B1F5A04` (phone to PC, notify), both encryption required. The byte stream is
/// raw: chunks of ATT MTU - 3, no segment header, since the data link's own frames delimit it.
public enum BLEDataPipe {
    public static let pcToPhoneUUID = "8B1F5A03-6C2D-4E37-9A41-7D5E0C3B2F10"
    public static let phoneToPCUUID = "8B1F5A04-6C2D-4E37-9A41-7D5E0C3B2F10"

    /// Turns the data side on (advertises the service, even with the probe's listener off) or off.
    /// The sink is held weakly.
    public static func enable(_ sink: BLEDataSink) { BLEPeripheral.shared.setData(true, sink: sink) }
    public static func disable() { BLEPeripheral.shared.setData(false, sink: nil) }
    /// Advertise again if iOS stopped it while the app was suspended.
    public static func refresh() { BLEPeripheral.shared.refresh() }

    /// `done(true)` once every chunk went to the radio; false if that subscription ended first.
    public static func send(_ bytes: [UInt8], generation: Int, done: @escaping (Bool) -> Void) {
        BLEPeripheral.shared.sendData(bytes, generation: generation, done: done)
    }
}

/// One PC on the notify characteristic. Everything runs on the BLE queue; `send` may be called
/// from any thread and hops onto it.
final class BLEConnection: CoordConnection {
    private let manager: CBPeripheralManager
    private let characteristic: CBMutableCharacteristic
    private let central: CBCentral
    private let q: DispatchQueue
    private var reassembler = BLEReassembler()
    private var lines = LineBuffer()
    private var sendQueue: BLESendQueue
    private var closed = false
    private var lastChunkAt = Date()
    /// a half-received segment older than this is dropped (the PC went away mid-write)
    private let stallLimit: TimeInterval = 10
    var onLine: ((String) -> Void)?
    var onClose: (() -> Void)?
    var onEnded: (() -> Void)?

    init(manager: CBPeripheralManager, characteristic: CBMutableCharacteristic, central: CBCentral, queue: DispatchQueue) {
        self.manager = manager; self.characteristic = characteristic; self.central = central; self.q = queue
        sendQueue = BLESendQueue(mtu: central.maximumUpdateValueLength + BLEWire.attOverhead)
    }

    func startReading() {}

    func receive(chunk: [UInt8]) {
        if reassembler.pending > 0, Date().timeIntervalSince(lastChunkAt) > stallLimit { reassembler.reset() }
        lastChunkAt = Date()
        for payload in reassembler.push(chunk) {
            for line in lines.push(payload) { onLine?(line) }
        }
    }

    func send(_ s: String) {
        q.async {
            if self.closed { return }
            self.sendQueue.setMTU(self.central.maximumUpdateValueLength + BLEWire.attOverhead)
            self.sendQueue.enqueue(Array(s.utf8))
            self.drain()
        }
    }

    /// Hands chunks to the radio until it pushes back; `peripheralManagerIsReady(toUpdateSubscribers:)` calls again.
    func drain() {
        if closed { return }
        sendQueue.drain { chunk in
            manager.updateValue(Data(chunk), for: characteristic, onSubscribedCentrals: [central])
        }
    }

    func peerGone() { finish() }

    func close() { q.async { self.finish() } }

    private func finish() {
        if closed { return }
        closed = true
        sendQueue.clear()
        onClose?()
        onEnded?()
    }
}
#endif
