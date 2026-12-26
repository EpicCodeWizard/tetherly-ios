import Foundation
import LinkProbeCore
#if canImport(CoreBluetooth)
import CoreBluetooth

/// The phone's end of the Bluetooth link: a central connected to the PC's link service
/// (`bluetooth::link_gatt` on the PC), on the bond setup made the same way (the app as central,
/// the PC as peripheral). The PC never connects to the phone: iOS took that for a new device and
/// asked to pair again. Two characteristic pairs, all encryption required:
///   coordination  `BLEWire.pcToPhoneUUID` (PC notifies), `BLEWire.phoneToPCUUID` (phone writes)
///   data          `BLEDataPipe.pcToPhoneUUID` (PC notifies), `BLEDataPipe.phoneToPCUUID` (phone writes)
/// After subscribing to a pair the phone writes an empty value: a new connection is open on the
/// PC. The PC ends one with an empty notification, and the phone opens the next at once. Writes
/// are with response, one at a time, each at most ATT MTU - 3, so the PC gets them in order.
///
/// Keeps the link alive by itself: the PC is the one setup paired with (its CoreBluetooth id is
/// stored by setup), reached with `retrievePeripherals` and a connect request that never times
/// out, no scan (the PC keeps service FFF1 advertising, connectable, for the life of its app, so
/// iOS connects whenever it is in range), and every drop, radio toggle or return to the foreground connects again. Needs
/// `bluetooth-central` in UIBackgroundModes to stay up in the background. Never pairs: a refused
/// access (the bond is gone) is logged and left alone.
///
/// One manager for the app's lifetime (`shared`); `start`/`stop` only switch the coordination side.
final class BLELink: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    static let shared = BLELink()

    static let serviceID = CBUUID(string: BLEWire.serviceUUID)
    private static let coordIn = CBUUID(string: BLEWire.pcToPhoneUUID)
    private static let coordOut = CBUUID(string: BLEWire.phoneToPCUUID)
    private static let dataIn = CBUUID(string: BLEDataPipe.pcToPhoneUUID)
    private static let dataOut = CBUUID(string: BLEDataPipe.phoneToPCUUID)
    /// the PC's copy of this log (`link_gatt::PHONE_LOG_UUID`), write without response
    private static let logOut = CBUUID(string: "8B1F5A35-6C2D-4E37-9A41-7D5E0C3B2F10")
    static let pcKey = "tetherly.link.pc"
    /// CoreBluetooth state restoration: iOS keeps this manager's pending connect and subscriptions
    /// when it ends the app in the background, and relaunches the app for them. Never change it.
    public static let restoreID = "com.tetherly.dev.datalink.central"

    fileprivate let q = DispatchQueue(label: "com.tetherly.dev.linkprobe.ble")
    private var manager: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var wantCoordination = false
    private var wantData = false
    private var wanted: Bool { wantCoordination || wantData }
    private var chars: [CBUUID: CBCharacteristic] = [:]
    /// the bond is gone (the PC refused for security): stays off until setup runs again
    private var refused = false
    /// guessed devices that turned out not to be a Tetherly PC
    private var notPC: Set<UUID> = []

    private var connection: BLEConnection?
    /// the open coordination connection has not been handed to the host yet (no PC bytes)
    private var connectionAnnounced = false

    private var dataGeneration = 0
    /// the empty write that opens a data connection went out on this subscription
    private var dataOpen = false
    /// the PC sent on the open data connection: the hub has a carrier for it
    private var dataStarted = false
    fileprivate weak var dataSink: BLEDataSink?

    /// writes with response, one on the air at a time, both pairs
    private var writes: [(c: CBCharacteristic, bytes: [UInt8], done: ((Bool) -> Void)?)] = []
    private var writing = false
    /// counts writes put on the air, so the stall check knows whether its write is still out
    private var writeSerial = 0
    /// lines not yet on the PC (held while the link is down, sent once it is back)
    private var pcLog: [String] = []

    /// called on the BLE queue for each coordination connection the PC uses
    var onConnection: ((CoordConnection) -> Void)?
    var logLine: ((String) -> Void)?

    /// On the BLE queue. Goes to the probe's log (else the system log) and to the PC's
    /// connectivity.log, at once when the link is up, else once it is back.
    private func log(_ s: String) {
        let line = "bluetooth: " + s
        if let f = logLine { f(line) } else { NSLog("Tetherly %@", line) }
        pcLog.append(String(format: "%.3f ", Date().timeIntervalSince1970) + s)
        if pcLog.count > 300 { pcLog.removeFirst(pcLog.count - 300) }
        flushLog()
    }

    /// Lines to the PC, as fast as iOS takes writes without response.
    private func flushLog() {
        guard let p = peripheral, p.state == .connected, let c = chars[Self.logOut],
              chars[Self.coordIn]?.isNotifying == true || chars[Self.dataIn]?.isNotifying == true else { return }
        let max = p.maximumWriteValueLength(for: .withoutResponse)
        while !pcLog.isEmpty, p.canSendWriteWithoutResponse {
            let line = pcLog.removeFirst()
            p.writeValue(Data(line.utf8.prefix(max)), for: c, type: .withoutResponse)
        }
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) { flushLog() }

    /// A line from another part of the app (the data link's listeners) for the PC's log.
    fileprivate func note(_ s: String) {
        q.async {
            self.pcLog.append(String(format: "%.3f ", Date().timeIntervalSince1970) + s)
            if self.pcLog.count > 300 { self.pcLog.removeFirst(self.pcLog.count - 300) }
            self.flushLog()
        }
    }

    /// The bond is truly gone (the PC refused the link for security): setup must run again.
    fileprivate var onBondLost: (() -> Void)?

    // MARK: - switches

    /// Coordination on (the probe's listener).
    func start() {
        q.async {
            self.wantCoordination = true
            self.ensureManager()
        }
    }

    /// Coordination off; the data side keeps the connection.
    func stop() {
        q.async {
            self.wantCoordination = false
            self.endCoordination(reopen: false)
            self.sync()
        }
    }

    fileprivate func setData(_ on: Bool, sink: BLEDataSink?) {
        q.async {
            self.wantData = on
            self.dataSink = sink
            if on { self.ensureManager() } else {
                self.endData(reopen: false)
                self.sync()
            }
        }
    }

    /// Connects again if iOS dropped the link while the app was suspended (scene activation).
    fileprivate func refresh() { q.async { if self.manager != nil { self.sync() } } }

    /// The PC setup paired with: the link goes to it from now on.
    fileprivate func remember(_ id: UUID) {
        q.async {
            let old = UserDefaults.standard.string(forKey: Self.pcKey)
            UserDefaults.standard.set(id.uuidString, forKey: Self.pcKey)
            self.refused = false
            if let p = self.peripheral, p.identifier != id {
                self.log("setup paired with another PC: switching")
                self.manager?.cancelPeripheralConnection(p)
                self.drop()
                self.peripheral = nil
            } else if old != id.uuidString {
                self.log("remembered the PC setup paired with")
            }
            self.sync()
        }
    }

    /// The PC was forgotten on this iPhone: its id goes, the connection ends, and nothing connects
    /// until setup pairs a PC again (`remember`) or a PC asks for the link (`reconnect`).
    fileprivate func forget() {
        q.async {
            UserDefaults.standard.removeObject(forKey: Self.pcKey)
            self.log("the PC was forgotten on the iPhone: waiting for setup")
            if let p = self.peripheral { self.manager?.cancelPeripheralConnection(p) }
            self.drop()
            self.peripheral = nil
            self.notPC = []
            // without a stored id, findPC would guess from the system's connections, which may
            // still hold the old PC; refused keeps the link off until setup or the PC asks
            self.refused = true
        }
    }

    /// What the link knows of the PC, for the PC's Bluetooth request.
    fileprivate func info(_ done: @escaping (BLEDataPipe.Info) -> Void) {
        q.async {
            let up = self.peripheral?.state == .connected && self.chars[Self.dataIn] != nil
            done(BLEDataPipe.Info(refused: self.refused, hasPC: self.storedPC != nil, connected: up))
        }
    }

    /// The PC asked for the link (its automatic Bluetooth request): try now, past an earlier refusal,
    /// and look for the link service again on a connection that has none.
    fileprivate func reconnect() {
        q.async {
            self.log("the PC asked for the link: connecting")
            self.refused = false
            self.notPC = []
            if let p = self.peripheral, p.state == .connected, self.chars.isEmpty, self.wanted {
                p.discoverServices([Self.serviceID])
                return
            }
            self.sync()
        }
    }

    private func ensureManager() {
        if manager == nil {
            manager = CBCentralManager(delegate: self, queue: q, options: [
                CBCentralManagerOptionShowPowerAlertKey: false,
                CBCentralManagerOptionRestoreIdentifierKey: Self.restoreID,
            ])
        } else {
            sync()
        }
    }

    // MARK: - connection

    /// Brings the link to what is wanted: connected and subscribed to the wanted pairs, or not.
    private func sync() {
        guard let m = manager, m.state == .poweredOn else { return }
        guard wanted, !refused else {
            if let p = peripheral, !wanted {
                log("link not wanted: disconnecting")
                m.cancelPeripheralConnection(p)
                drop()
            }
            return
        }
        if let p = peripheral {
            switch p.state {
            case .connected: subscribe(p)
            case .connecting: break
            default: connect(p, m)
            }
            return
        }
        guard let p = findPC(m) else {
            log("no PC to connect to yet (setup has not paired one)")
            return
        }
        peripheral = p
        p.delegate = self
        connect(p, m)
    }

    private var storedPC: UUID? { UserDefaults.standard.string(forKey: Self.pcKey).flatMap(UUID.init(uuidString:)) }

    /// The PC setup paired with, by its stored id; else (a setup from before the id was stored)
    /// one the system is connected to with the link, setup or keyboard service, kept only if it
    /// turns out to offer the link service.
    private func findPC(_ m: CBCentralManager) -> CBPeripheral? {
        if let id = storedPC { return m.retrievePeripherals(withIdentifiers: [id]).first }
        return m.retrieveConnectedPeripherals(withServices: [Self.serviceID, CBUUID(string: "FFF0"), CBUUID(string: "1812")]).first { !notPC.contains($0.identifier) }
    }

    /// No timeout: iOS completes it whenever the PC is in range (also in the background).
    private func connect(_ p: CBPeripheral, _ m: CBCentralManager) {
        log("connecting to the PC")
        m.connect(p, options: nil)
    }

    private func subscribe(_ p: CBPeripheral) {
        guard let svc = p.services?.first(where: { $0.uuid == Self.serviceID }) else {
            p.discoverServices([Self.serviceID])
            return
        }
        guard chars[Self.coordIn] != nil, chars[Self.dataIn] != nil else {
            p.discoverCharacteristics([Self.coordIn, Self.coordOut, Self.dataIn, Self.dataOut, Self.logOut], for: svc)
            return
        }
        for (uuid, want) in [(Self.coordIn, wantCoordination), (Self.dataIn, wantData)] {
            if let c = chars[uuid], c.isNotifying != want { p.setNotifyValue(want, for: c) }
        }
        // a subscription restored from before iOS ended the app sends no notification-state
        // change, so its connection is opened here
        if wantCoordination, chars[Self.coordIn]?.isNotifying == true, connection == nil { openCoordination() }
        if wantData, chars[Self.dataIn]?.isNotifying == true, !dataOpen { openData() }
    }

    /// The link is gone: every connection ends, nothing reopens until it is back.
    private func drop() {
        endCoordination(reopen: false)
        endData(reopen: false)
        let pending = writes
        writes = []
        writing = false
        pending.forEach { $0.done?(false) }
        chars = [:]
        reportState()
    }

    // MARK: - CBCentralManagerDelegate

    /// iOS relaunched the app in the background for this manager (a pending connect finished or a
    /// subscription has news). Runs before the state update, which resubscribes the restored
    /// peripheral if connected and reconnects it otherwise.
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        let restored = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        let stored = storedPC
        let p = restored.first { $0.identifier == stored } ?? (stored == nil ? restored.first : nil)
        log("restored by iOS after the app was ended in the background: \(restored.count) peripheral(s), PC \(p.map { "state \($0.state.rawValue)" } ?? "not among them")")
        guard let p else { return }
        peripheral = p
        p.delegate = self
        chars = [:]
        for svc in p.services ?? [] where svc.uuid == Self.serviceID {
            for c in svc.characteristics ?? [] { chars[c.uuid] = c }
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        log("state \(central.state.rawValue)")
        dataSink?.bleDataPower(central.state == .poweredOn)
        if central.state == .poweredOn {
            sync()
        } else {
            // radio off or reset: the connection is gone; it comes back on power on
            drop()
            peripheral = nil
        }
        reportState()
    }

    func centralManager(_ central: CBCentralManager, didConnect p: CBPeripheral) {
        log("connected to the PC, MTU \(p.maximumWriteValueLength(for: .withoutResponse) + BLEWire.attOverhead)")
        chars = [:]
        p.discoverServices([Self.serviceID])
        reportState()
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        log("connect failed: \(error.map { String(describing: $0) } ?? "no error")")
        drop()
        // the 5 s background retry
        q.asyncAfter(deadline: .now() + 5) { [weak self] in self?.sync() }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        guard p.identifier == peripheral?.identifier else { return }
        let e = error as NSError?
        log("disconnected: \(e.map { "\($0.domain) \($0.code): \($0.localizedDescription)" } ?? "no error (this side cancelled)"), \(writes.count) writes queued")
        drop()
        // straight back: the request waits until the PC is in range again
        if wanted, !refused { connect(p, central) }
    }

    // MARK: - CBPeripheralDelegate

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard let svc = p.services?.first(where: { $0.uuid == Self.serviceID }) else {
            guard storedPC != nil else {
                // a guess from the system's connections that is not a Tetherly PC
                log("a connected device without the link service: not the PC")
                notPC.insert(p.identifier)
                manager?.cancelPeripheralConnection(p)
                peripheral = nil
                drop()
                return
            }
            // the PC app is not running: its service appears with a Service Changed, which
            // Windows does not always send after the app restarts, so look again every 5 s
            log("the PC does not offer the link service now")
            q.asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self, self.wanted, !self.refused, let cur = self.peripheral, cur.identifier == p.identifier,
                      cur.state == .connected, self.chars.isEmpty else { return }
                cur.discoverServices([Self.serviceID])
            }
            return
        }
        p.discoverCharacteristics([Self.coordIn, Self.coordOut, Self.dataIn, Self.dataOut, Self.logOut], for: svc)
    }

    func peripheral(_ p: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        guard invalidatedServices.contains(where: { $0.uuid == Self.serviceID }) || chars.isEmpty else { return }
        log("the PC's link service changed: rediscovering, carriers end")
        endCoordination(reopen: false)
        endData(reopen: false)
        chars = [:]
        if p.state == .connected { p.discoverServices([Self.serviceID]) }
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard service.uuid == Self.serviceID else { return }
        for c in service.characteristics ?? [] { chars[c.uuid] = c }
        guard chars[Self.coordIn] != nil, chars[Self.coordOut] != nil, chars[Self.dataIn] != nil, chars[Self.dataOut] != nil else {
            log("the PC's link service lacks a characteristic: update Tetherly on the PC")
            return
        }
        if storedPC == nil { UserDefaults.standard.set(p.identifier.uuidString, forKey: Self.pcKey) }
        subscribe(p)
    }

    /// The bond setup made is missing: only setup pairs, so the link waits for it.
    private func securityRefusal(_ error: Error?) -> Bool {
        if let e = error as? CBATTError, e.code == .insufficientEncryption || e.code == .insufficientAuthentication || e.code == .insufficientEncryptionKeySize { return true }
        if let e = error as? CBError, e.code == .peerRemovedPairingInformation || e.code == .encryptionTimedOut { return true }
        return false
    }

    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?) {
        if let error {
            log("subscribe failed: \(error)")
            if securityRefusal(error) {
                log("the PC refused the link for security: run setup again to pair")
                refused = true
                onBondLost?()
                manager?.cancelPeripheralConnection(p)
            }
            return
        }
        log("\(c.uuid == Self.coordIn ? "coordination" : "data") notifications \(c.isNotifying ? "on" : "off")")
        if c.uuid == Self.coordIn {
            if c.isNotifying { openCoordination() } else { endCoordination(reopen: false) }
        } else if c.uuid == Self.dataIn {
            if c.isNotifying { openData() } else { endData(reopen: false) }
        }
        reportState()
        flushLog()
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        guard error == nil else { return }
        let bytes = [UInt8](c.value ?? Data())
        if c.uuid == Self.coordIn {
            guard wantCoordination else { return }
            if bytes.isEmpty { connection?.peerGone(); return }
            guard let conn = connection else { return }
            if !connectionAnnounced {
                connectionAnnounced = true
                log("PC connected over Bluetooth, MTU \(chunkSize(p) + BLEWire.attOverhead)")
                onConnection?(conn)
                reportState()
            }
            conn.receive(chunk: bytes)
        } else if c.uuid == Self.dataIn {
            guard wantData else { return }
            if bytes.isEmpty {
                log("the PC ended the data carrier: opening the next")
                endData(reopen: true)
                return
            }
            if !dataStarted {
                dataStarted = true
                log("PC opened the data link over Bluetooth, MTU \(chunkSize(p) + BLEWire.attOverhead)")
                dataSink?.bleDataOpened(generation: dataGeneration)
                reportState()
            }
            dataSink?.bleDataBytes(bytes)
        }
    }

    func peripheral(_ p: CBPeripheral, didWriteValueFor c: CBCharacteristic, error: Error?) {
        writing = false
        guard !writes.isEmpty else { return }
        let w = writes.removeFirst()
        if let error { log("write failed: \(error)") }
        w.done?(error == nil)
        pump()
    }

    // MARK: - writes

    private func chunkSize(_ p: CBPeripheral) -> Int { max(20, p.maximumWriteValueLength(for: .withoutResponse)) }

    private func enqueue(_ uuid: CBUUID, _ chunk: [UInt8], done: ((Bool) -> Void)? = nil) {
        guard let c = chars[uuid], peripheral?.state == .connected else { done?(false); return }
        if uuid == Self.coordOut {
            // coordination goes ahead of queued data (each pair stays in order): a probe's
            // lines never wait behind a data batch
            let from = writing ? 1 : 0
            let at = writes.indices.first { $0 >= from && writes[$0].c.uuid != Self.coordOut } ?? writes.count
            writes.insert((c, chunk, done), at: at)
        } else {
            writes.append((c, chunk, done))
        }
        pump()
    }

    private func pump() {
        guard !writing, let w = writes.first, let p = peripheral, p.state == .connected else { return }
        writing = true
        writeSerial += 1
        let serial = writeSerial
        p.writeValue(Data(w.bytes), for: w.c, type: .withResponse)
        // a write the PC never answers stops both pairs: say so (iOS ends the link itself)
        q.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self, self.writing, self.writeSerial == serial else { return }
            self.log("a write to the PC got no answer in 15 s (\(w.c.uuid == Self.coordOut ? "coordination" : "data")); \(self.writes.count) queued")
        }
    }

    /// Chunks of one pair, the last one carrying `done`.
    private func send(_ uuid: CBUUID, _ chunks: [[UInt8]], done: ((Bool) -> Void)?) {
        if chunks.isEmpty { done?(true); return }
        for (i, c) in chunks.enumerated() { enqueue(uuid, c, done: i == chunks.count - 1 ? done : nil) }
    }

    // MARK: - coordination

    private func openCoordination() {
        endCoordination(reopen: false)
        guard peripheral != nil, wantCoordination else { return }
        let c = BLEConnection(link: self, queue: q)
        c.onEnded = { [weak self, weak c] in
            guard let self, let c, self.connection === c else { return }
            self.connection = nil
            self.connectionAnnounced = false
            self.reportState()
            // the next connection for the PC's next user
            if self.chars[Self.coordIn]?.isNotifying == true { self.openCoordination() }
        }
        connection = c
        connectionAnnounced = false
        enqueue(Self.coordOut, [])
    }

    private func endCoordination(reopen: Bool) {
        let c = connection
        connection = nil
        connectionAnnounced = false
        c?.peerGone()
        if reopen { openCoordination() }
    }

    fileprivate func sendCoordination(_ bytes: [UInt8], from c: BLEConnection) {
        guard connection === c, let p = peripheral else { return }
        send(Self.coordOut, BLEFramer.chunks(for: bytes, chunkSize: chunkSize(p)), done: nil)
    }

    // MARK: - data

    private func openData() {
        endData(reopen: false)
        guard wantData else { return }
        dataOpen = true
        enqueue(Self.dataOut, [])
    }

    private func endData(reopen: Bool) {
        let wasOpen = dataStarted
        dataOpen = false
        dataStarted = false
        dataGeneration += 1
        dropQueuedData()
        if wasOpen { dataSink?.bleDataClosed(); reportState() }
        if reopen, chars[Self.dataIn]?.isNotifying == true { openData() }
    }

    /// The ended carrier's queued data writes (its chunks and any older open) never go out: sent
    /// after the next open they reached the PC as the new carrier's first bytes, the PC ended it,
    /// and the two sides churned carriers many times a second. The write in flight stays.
    private func dropQueuedData() {
        let from = writing ? 1 : 0
        guard writes.count > from else { return }
        let stale = writes[from...].filter { $0.c.uuid == Self.dataOut }
        guard !stale.isEmpty else { return }
        writes = Array(writes[..<from]) + writes[from...].filter { $0.c.uuid != Self.dataOut }
        stale.forEach { $0.done?(false) }
    }

    fileprivate func sendData(_ bytes: [UInt8], generation: Int, done: @escaping (Bool) -> Void) {
        q.async {
            guard generation == self.dataGeneration, self.dataStarted, let p = self.peripheral else { done(false); return }
            let size = self.chunkSize(p)
            var chunks: [[UInt8]] = []
            var i = 0
            while i < bytes.count {
                let n = min(size, bytes.count - i)
                chunks.append(Array(bytes[i..<i + n]))
                i += n
            }
            self.send(Self.dataOut, chunks, done: done)
        }
    }

    /// The hub dropped the carrier: end it on the PC too (a new open) so neither side waits on it.
    fileprivate func closeData(generation: Int) {
        q.async {
            guard generation == self.dataGeneration, self.dataStarted else { return }
            self.log("the data link dropped its carrier: opening the next")
            self.endData(reopen: true)
        }
    }

    // MARK: - state for the phone's `net` report

    private func reportState() {
        let word: String
        switch manager?.state {
        case .poweredOn: word = "on"
        case .poweredOff: word = "off"
        case .resetting: word = "resetting"
        case .unauthorized: word = "unauthorized"
        case .unsupported: word = "unsupported"
        default: word = "unknown"
        }
        dataSink?.bleState(word, central: dataStarted || connectionAnnounced)
    }
}

/// The data link's side of the link, for `DataLink`. Callbacks run on the BLE queue.
public protocol BLEDataSink: AnyObject {
    /// the PC started a new carrier (its first bytes follow); `generation` tags its sends
    func bleDataOpened(generation: Int)
    func bleDataBytes(_ bytes: [UInt8])
    /// the PC ended it, the link dropped or Bluetooth went off
    func bleDataClosed()
    /// Bluetooth was powered on or off (or became unusable)
    func bleDataPower(_ on: Bool)
    /// any Bluetooth change: the manager's state word and whether the PC uses the link
    func bleState(_ state: String, central: Bool)
}

public extension BLEDataSink {
    func bleState(_ state: String, central: Bool) {}
}

public extension BLEDataSink {
    func bleDataPower(_ on: Bool) {}
}

/// The data pair of the PC's link service: `8B1F5A33` (PC to phone, notify) and `8B1F5A34`
/// (phone to PC, write with response), both encryption required. The byte stream is raw: chunks
/// of ATT MTU - 3, no segment header, since the data link's own frames delimit it.
public enum BLEDataPipe {
    public static let pcToPhoneUUID = "8B1F5A33-6C2D-4E37-9A41-7D5E0C3B2F10"
    public static let phoneToPCUUID = "8B1F5A34-6C2D-4E37-9A41-7D5E0C3B2F10"

    /// Turns the data side on (connects to the PC, even with the probe's listener off) or off.
    /// The sink is held weakly.
    public static func enable(_ sink: BLEDataSink) { BLELink.shared.setData(true, sink: sink) }
    public static func disable() { BLELink.shared.setData(false, sink: nil) }
    /// Connect again if iOS dropped the link while the app was suspended.
    public static func refresh() { BLELink.shared.refresh() }
    /// Setup paired with this PC (its CoreBluetooth id): the link connects to it.
    public static func rememberPC(_ id: UUID) { BLELink.shared.remember(id) }
    /// The PC was forgotten on this iPhone: the link drops it and waits for setup.
    public static func forgetPC() { BLELink.shared.forget() }

    /// What the link knows of the PC: `refused` the PC refused the link for security (the bond
    /// is gone), `hasPC` setup stored the PC's id, `connected` connected with the link service.
    public struct Info: Sendable {
        public let refused: Bool
        public let hasPC: Bool
        public let connected: Bool
    }

    /// `done` runs on the Bluetooth queue.
    public static func info(_ done: @escaping (Info) -> Void) { BLELink.shared.info(done) }
    /// The PC asked for the link (Pair Bluetooth): connect now, past an earlier refusal.
    public static func reconnect() { BLELink.shared.reconnect() }
    /// A line for the PC's connectivity.log, sent over this link (held while it is down).
    public static func pcLog(_ line: String) { BLELink.shared.note(line) }
    /// Called on the BLE queue when the PC refuses the link for security (the bond is gone).
    public static func onBondLost(_ f: @escaping () -> Void) { BLELink.shared.q.async { BLELink.shared.onBondLost = f } }

    /// `done(true)` once every chunk was written; false if that carrier ended first.
    public static func send(_ bytes: [UInt8], generation: Int, done: @escaping (Bool) -> Void) {
        BLELink.shared.sendData(bytes, generation: generation, done: done)
    }

    /// The phone's side dropped the carrier `generation`.
    public static func close(generation: Int) { BLELink.shared.closeData(generation: generation) }
}

/// One coordination connection with the PC. Everything runs on the BLE queue; `send` may be
/// called from any thread and hops onto it.
final class BLEConnection: CoordConnection {
    private weak var link: BLELink?
    private let q: DispatchQueue
    private var reassembler = BLEReassembler()
    private var lines = LineBuffer()
    private var closed = false
    private var lastChunkAt = Date()
    /// a half-received segment older than this is dropped (the PC went away mid-send)
    private let stallLimit: TimeInterval = 10
    var onLine: ((String) -> Void)?
    var onClose: (() -> Void)?
    var onEnded: (() -> Void)?

    init(link: BLELink, queue: DispatchQueue) {
        self.link = link
        q = queue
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
            self.link?.sendCoordination(Array(s.utf8), from: self)
        }
    }

    func peerGone() { finish() }

    /// Ending it here opens the next connection, which ends this one on the PC.
    func close() { q.async { self.finish() } }

    private func finish() {
        if closed { return }
        closed = true
        onClose?()
        onEnded?()
    }
}
#endif
