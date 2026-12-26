import ClipboardFeature
import CoreBluetooth
import DataLink
import FilesFeature
import Foundation
import LinkProbe
import Observation
import Permissions
import SwiftUI
import L10n
import Common
import os

/// One row of the PC's setup checklist (tetherly's `src-tauri/src/pairflow.rs`).
struct SetupStep: Identifiable, Equatable {
    let id: String
    let title: String
    /// waiting, running, done or needs
    let state: String
    let detail: String?
    /// a silent step (no prompt of its own), shown small
    var sub = false
}

/// Setup's own log: scan results, connects, the pairing outcome and the token write. Goes to the
/// system log and, for the PC's `pairing.log`, over the pairing service's log characteristic and
/// `_pair`. Never the token or addresses.
enum SetupLog {
    private static let logger = Logger(subsystem: "com.tetherly.dev", category: "setup")
    private static let q = DispatchQueue(label: "com.tetherly.dev.setup.log")
    private static var lines: [String] = []
    /// every line as it is written (the pairing service's log characteristic)
    nonisolated(unsafe) static var onLine: ((String) -> Void)?
    /// every line as it is written, to the PC over `_pair` while one is open (Setup sets it)
    nonisolated(unsafe) static var onRelay: ((String) -> Void)?
    /// `_pair` is open on the data link: lines go to the PC at once instead of waiting here
    nonisolated(unsafe) static var linkOpen = false

    static func add(_ line: String) {
        logger.info("\(line, privacy: .public)")
        if linkOpen, let relay = onRelay {
            relay(line)
        } else {
            q.sync {
                lines.append(line)
                if lines.count > 300 { lines.removeFirst(lines.count - 300) }
            }
        }
        onLine?(line)
    }

    /// everything kept so far, cleared (sent to the PC once `_pair` opens)
    static func take() -> [String] { q.sync { defer { lines = [] }; return lines } }
}

/// Setup with the PC: the code it shows (`tetherly://pair?v=3&t=&n=&a=`, opened by the Camera)
/// or the cable (the PC sends the token over `_pair`) starts its run. This side makes the one
/// Bluetooth pairing (`PairCentral`: the app connects to the PC's pairing service as the central,
/// writes the token, and the bond follows), shows the PC's checklist as the PC streams it,
/// connects to the PC's keyboard and mouse, and asks for the app's own permissions when the PC
/// gets there. The PC runs every other step.
///
/// The PC's sticky setup state is the truth. On every connect (the pairing service's message
/// characteristic over Bluetooth, before any data link, and `_pair` on the data link) this side
/// says hello and the PC answers `{"type":"setup","complete":bool}`. Until it says complete on
/// this launch, no feature starts (`onComplete`), and while it says
/// incomplete the setup screen shows and resumes where the PC is.
@MainActor @Observable
final class Setup {
    static let shared = Setup()
    static let service = "_pair"

    /// The PC's last word on setup, kept across launches: which screen shows before the PC
    /// answers again. Never set by this side alone.
    private(set) var done: Bool = UserDefaults.standard.bool(forKey: Setup.doneKey)
    static let doneKey = "tetherly.setup.done"
    /// The PC id the Bluetooth link stores once setup paired (`BLELink.pcKey`).
    static let pcKey = "tetherly.link.pc"
    /// The code of a setup that has not finished, and the PC's name: kept so the phone reconnects
    /// to the same run after a restart, without scanning again.
    static let tokenKey = "tetherly.setup.token"
    static let pcNameKey = "tetherly.setup.pcName"
    /// The PC's Bluetooth name (what Settings > Bluetooth lists), kept after setup so a lost
    /// pairing can say which device to forget.
    static let pcBluetoothNameKey = "tetherly.setup.pcBluetoothName"

    private func setDone(_ on: Bool, _ why: String) {
        guard done != on else { return }
        done = on
        UserDefaults.standard.set(on, forKey: Self.doneKey)
        SetupLog.add("setup \(on ? "complete" : "needed again"): \(why)")
        DataLink.toPC("setup \(on ? "complete" : "needed again"): \(why)")
    }

    /// The PC said setup is complete on this launch: features may run.
    private(set) var confirmed = false

    /// The checklist shows (a code was scanned, or the PC says setup is not finished).
    private(set) var active = false

    /// A grant iOS never answers looks off after it was asked ("notifications" sharing, or
    /// "contacts" sync, off by default): a sheet explains the steps, with Continue
    /// without it. The PC keeps checking in the background either way.
    var grantOff: String?
    /// An off the PC sent while a system alert had the app inactive (iOS's own "Allow <PC> to
    /// receive your notifications" is one): that alert may be the answer, so the sheet waits.
    @ObservationIgnored private var heldGrant: String?
    @ObservationIgnored private var heldGrantTimer: DispatchWorkItem?
    /// After the app is active again, how long the PC gets to see the answer (it sends
    /// `"off": false` once ANCS subscribes) before the sheet shows.
    private static let grantGrace: TimeInterval = 5
    /// The PC's file access step: the drive picker screen shows while it is set.
    var fileAccess = false
    /// The locations the PC's drive serves, by name, for that screen.
    private(set) var fileLocations: [String] = []
    /// Picks the last try could not add.
    private(set) var fileFailed: [String] = []
    /// The PC's checklist, exactly as the desktop shows it.
    private(set) var steps: [SetupStep] = []
    private(set) var pcName: String?
    /// The PC refused this phone (another code), or another note for the user.
    private(set) var message: String?
    /// Bluetooth is not allowed for the app: the screen offers Settings.
    private(set) var needsSettings = false
    /// This iPhone still holds a Bluetooth pairing the PC no longer has (the PC removed it, or
    /// the link failed with `peerRemovedPairingInformation`): setup cannot pair until the user
    /// forgets the PC in Settings > Bluetooth. The screen offers Bluetooth settings.
    private(set) var staleBond = false
    /// Wired mode: setup over the cable, no Bluetooth pairing (the PC's `setup.json` `wired`, as
    /// its progress says; this side's tap until the PC hears it).
    private(set) var wired: Bool = UserDefaults.standard.bool(forKey: Setup.wiredKey)
    static let wiredKey = "tetherly.setup.wired"
    /// A code is in hand (scanned, kept, or sent by the PC for Pair Bluetooth).
    var hasCode: Bool { token != nil }

    @ObservationIgnored private var token: String?
    /// A code was scanned on this launch: only then is a refused code worth a word on screen.
    @ObservationIgnored private var scanned = false
    /// The wired mode tap the PC has not confirmed yet: said again on every hello.
    @ObservationIgnored private var wiredPending = false
    /// The stale pairing note came from what the PC said, not from iOS: a trip to Settings and
    /// back (the note says to forget the PC there) clears it. iOS says so again if it is still there.
    @ObservationIgnored private var staleAssumed = false
    @ObservationIgnored private var leftSinceStale = false
    @ObservationIgnored private var background: NSObjectProtocol?
    /// The PC's Pair Bluetooth (after a wired setup): the pairing runs with no setup screen.
    @ObservationIgnored private var bluetoothUpgrade = false
    /// A repeat of the running pairing's code was logged (once per pairing).
    @ObservationIgnored private var repeatLogged = false

    /// The PC's Repair Bluetooth, shown as a sheet: first how to forget the PC in Settings
    /// (Done tells the PC to go on), then the pairing's rows. Closes when the PC's run ends.
    enum Repair: Equatable { case forget, pairing }
    private(set) var repair: Repair? {
        didSet {
            if repair != .pairing { repairPairingSince = nil; repairHint = nil; repairNote = nil }
            if repair == nil { repairCloseTimer?.cancel(); repairCloseTimer = nil; repairLinkTimer?.cancel(); repairLinkTimer = nil }
        }
    }
    /// When the sheet moved to the pairing: the hint shows if nothing starts within 20 s.
    private(set) var repairPairingSince: Date?
    /// The PC's hint when its pairing has not started (`Progress::repair_hint`).
    private(set) var repairHint: String?
    /// The PC skipped the forget step: why, in one line (`Progress::repair_note`).
    private(set) var repairNote: String?
    /// The sheet was closed (by hand, or every row done) while the PC's run still went: it
    /// stays closed until that run ends.
    @ObservationIgnored private var repairDismissed = false
    /// The PC's run the last progress came from (`Progress::run_id`).
    @ObservationIgnored private var pcRun: UInt64 = 0
    /// The PC run the early data link was started for (`earlyLink`), so it starts once per run.
    @ObservationIgnored private var earlyRun: UInt64?
    @ObservationIgnored private var repairCloseTimer: DispatchWorkItem?
    @ObservationIgnored private var repairLinkTimer: DispatchWorkItem?
    /// Every row done: how long the checks show before the sheet closes by itself.
    private static let repairCloseAfter: TimeInterval = 1
    /// The link to the PC down this long after the pairing finished: the sheet closes.
    private static let repairLinkGrace: TimeInterval = 5

    private func startRepair(_ r: Repair) {
        guard repair != r, !repairDismissed else { return }
        repair = r
        if r == .pairing { repairPairingSince = Date() }
    }

    /// Closes the Repair Bluetooth sheet on this side (Close, every row done, the run over, or
    /// the PC gone after the pairing). The PC's run, if it still goes, goes on.
    func closeRepair(_ why: String) {
        guard repair != nil else { return }
        SetupLog.add("repair bluetooth: sheet closed (\(why))")
        repairDismissed = true
        repair = nil
    }

    /// Every row the sheet shows is done (or off): the checks show a moment, then it closes.
    private func checkRepairFinished() {
        let rows = repairSteps
        let finished = repair == .pairing && !rows.isEmpty && rows.allSatisfy { $0.state == "done" || $0.state == "skipped" }
        guard finished else {
            repairCloseTimer?.cancel()
            repairCloseTimer = nil
            return
        }
        guard repairCloseTimer == nil else { return }
        let w = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.closeRepair("every step done") }
        }
        repairCloseTimer = w
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.repairCloseAfter, execute: w)
    }

    /// The link to the PC changed: once the pairing is done, a PC gone for a few seconds (it
    /// quit, so its run-ended line may never come) closes the sheet.
    private func checkRepairLink() {
        let paired = repairSteps.contains { $0.id == "pair" && $0.state == "done" }
        guard repair != nil, paired, DataLink.shared.sessionCount == 0 else {
            repairLinkTimer?.cancel()
            repairLinkTimer = nil
            return
        }
        guard repairLinkTimer == nil else { return }
        let w = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.repairLinkTimer = nil
                if DataLink.shared.sessionCount == 0 { self.closeRepair("the PC is gone after the pairing") }
            }
        }
        repairLinkTimer = w
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.repairLinkGrace, execute: w)
    }

    /// Done on the Repair Bluetooth sheet: the PC removes its half of the old pairing and sends
    /// its code.
    func repairDone() {
        SetupLog.add("repair bluetooth: done tapped")
        startRepair(.pairing)
        sendPC(["type": "repair_go"])
    }

    /// The Repair Bluetooth rows the sheet shows (the PC's dialog shows the same).
    var repairSteps: [SetupStep] { steps.filter { ["pair", "notifications", "contacts"].contains($0.id) } }
    @ObservationIgnored private var channels: [ObjectIdentifier: DataChannel] = [:]
    @ObservationIgnored private let hid = HIDLink()
    @ObservationIgnored private let pair = PairCentral()
    @ObservationIgnored private var foreground: NSObjectProtocol?
    /// Permission dialogs up now (a request the PC repeats is not asked twice).
    @ObservationIgnored private var asking: Set<String> = []
    /// Ends an ask-only search that found no setup service (the PC is set up; the data link says so).
    @ObservationIgnored private var askTimer: DispatchWorkItem?
    /// The PC said setup is complete (once per launch): the portal starts the features.
    @ObservationIgnored var onComplete: (() -> Void)?
    /// The PC said setup is not complete after it was: the portal stops the features.
    @ObservationIgnored var onIncomplete: (() -> Void)?

    /// The app's permissions setup asks for, in its order (the PC's `StepId::permission`).
    private static let setupPermissions: [PermissionID] = [.localNetwork, .photos, .contacts, .camera, .microphone, .notifications, .music, .calendars, .reminders]

    /// token and PC name of a setup code; nil for any other link (the clipboard's own v=2 one).
    nonisolated static func parse(_ url: URL) -> (token: String, pcName: String)? {
        guard url.scheme?.lowercased() == "tetherly", url.host?.lowercased() == "pair",
              let c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        var q: [String: String] = [:]
        for item in c.queryItems ?? [] { q[item.name] = item.value ?? "" }
        guard q["v"] == "3", let t = q["t"], t.count == 32,
              t.allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) }) else { return nil }
        return (t, q["n"] ?? "")
    }

    /// Once, before the data link starts, so the PC's channel is accepted from the first session.
    func register() {
        pair.onLine = { [weak self] line in self?.received(line) }
        pair.onListening = { [weak self] in self?.hello() }
        pair.onStaleBond = { [weak self] in self?.staleBondSeen() }
        pair.onBonded = { [weak self] in self?.bondWorks() }
        pair.onWrongCode = { [weak self] in self?.codeRefused() }
        // iOS's answer to sharing notifications with the PC: the PC subscribes at once instead
        // of on its next retry
        pair.onANCS = { [weak self] on in self?.sendPC(["type": "ancs", "authorized": on]) }
        // the setup log reaches the PC's pairing.log as it is written while a link is up, so a
        // stall shows its reason there
        SetupLog.onRelay = { line in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let d = Setup.line(["type": "log", "lines": [line]]) else { return }
                    for ch in Setup.shared.channels.values { Task { try? await ch.send(d) } }
                }
            }
        }
        DataLink.shared.register(Self.service, highBandwidth: false) { ch in await Setup.serve(ch) }
        // the PC's Bluetooth request (sent on its own while the Bluetooth link is down)
        DataLink.shared.onPairBluetooth { req, reply in Setup.shared.pairBluetooth(req, reply) }
        // the PC refused the Bluetooth link for security: the bond is gone, setup runs again
        DataLink.onBondLost {
            DispatchQueue.main.async { MainActor.assumeIsolated { Setup.shared.bondLost("the PC refused the Bluetooth link for security") } }
        }
        // back from Settings (Sync Contacts, a permission) or anywhere: the PC hears the real
        // permission states and tries its waiting step at once
        background = NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                let s = Setup.shared
                if s.staleBond && s.staleAssumed { s.leftSinceStale = true }
            }
        }
        foreground = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                let s = Setup.shared
                s.clearAssumedStale()
                // after setup too: the PC tries a grant still off (Sync Contacts, notification
                // sharing) at once
                s.sendPC(["type": "foreground"])
                guard s.active || !s.confirmed else { return }
                s.reportStatus()
                s.showHeldGrant(after: Setup.grantGrace)
                if !s.pair.running { s.resume() }
            }
        }
        resume()
    }

    /// Back to the PC until it says setup is complete: a setup left part way reconnects with the
    /// code this phone kept (the bond makes that silent), and a phone that paired before asks
    /// the PC over Bluetooth where setup is. A phone that never paired waits for a scan.
    private func resume() {
        guard !confirmed else { return }
        // wired mode: nothing over Bluetooth; the cable brings the PC's run
        if wired {
            if !done { active = true }
            return
        }
        let d = UserDefaults.standard
        if token == nil, let t = d.string(forKey: Self.tokenKey), Self.validToken(t) {
            token = t
            pcName = d.string(forKey: Self.pcNameKey)
        }
        if token != nil, !done {
            SetupLog.add("resuming setup with the code kept")
            startPairing()
        } else if d.string(forKey: Self.pcKey) != nil || token != nil {
            ask()
        }
    }

    /// Asks the PC's pairing service where setup is, without a code (no token write, no pairing).
    /// The service is on the air only while setup is incomplete, so an answer means setup shows;
    /// no answer within a minute means the PC is set up and the data link says so.
    private func ask() {
        guard bluetoothAsk == nil, !pair.running, !wired else { return }
        SetupLog.add("asking the PC where setup is")
        pair.oneShot = false
        pair.onPaired = nil
        pair.onFailed = nil
        pair.onStatus = { [weak self] _, settings in self?.needsSettings = settings }
        pair.start(token: token, pcName: pcName, askOnly: true)
        askTimer?.cancel()
        let w = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.active, self.bluetoothAsk == nil else { return }
                self.pair.finish()
            }
        }
        askTimer = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: w)
    }

    /// The PC says a grant is off. Shown at once while the app is active; otherwise held until
    /// the system alert closes, plus `grantGrace`, so an Allow there never flashes the sheet.
    private func grantOffArrived(_ step: String) {
        guard grantOff != step else { return }
        heldGrant = step
        showHeldGrant(after: 0)
    }

    private func clearGrant(_ step: String) {
        if heldGrant == step {
            heldGrant = nil
            heldGrantTimer?.cancel()
            heldGrantTimer = nil
        }
        if grantOff == step { grantOff = nil }
    }

    /// Shows a held off after `delay` if it still stands and the app is still active (a later
    /// `didBecomeActive` tries again).
    private func showHeldGrant(after delay: TimeInterval) {
        guard heldGrant != nil, UIApplication.shared.applicationState == .active else { return }
        heldGrantTimer?.cancel()
        let w = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let step = self.heldGrant, UIApplication.shared.applicationState == .active else { return }
                self.heldGrant = nil
                self.heldGrantTimer = nil
                self.grantOff = step
            }
        }
        heldGrantTimer = w
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: w)
    }

    /// Choose drives: the folder picker, each pick saved as a location the PC's drive serves.
    func chooseDrives() {
        FilesModule.shared.chooseLocations { [weak self] granted, failed in
            guard let self else { return }
            self.fileLocations = granted
            self.fileFailed = failed
            SetupLog.add("file access: \(granted.count) locations\(failed.isEmpty ? "" : ", \(failed.count) failed")")
        }
    }

    /// The folder button on the connected screen: the same screen setup shows.
    func openFileAccess() {
        guard !fileAccess else { return }
        fileLocations = FilesModule.shared.grantedLocations
        fileFailed = []
        fileAccess = true
        SetupLog.add("file access: opened on the iPhone (\(fileLocations.count) locations saved)")
    }

    /// Done or Skip on the file access screen: the PC's step settles with the count or off.
    func endFileAccess(skipped: Bool) {
        fileAccess = false
        fileFailed = []
        let count = FilesModule.shared.grantedLocations.count
        SetupLog.add(skipped ? "file access: skipped" : "file access: done, \(count) locations")
        var line: [String: Any] = ["type": "file_access", "outcome": skipped ? "skipped" : "done"]
        if !skipped { line["count"] = count }
        sendPC(line)
    }

    /// "Continue without it": the PC marks the step off for now and goes on.
    func skipGrant() {
        guard let step = grantOff else { return }
        grantOff = nil
        SetupLog.add("skip \(step)")
        sendPC(["type": "skip", "step": step])
    }

    /// A setup code was opened: show the checklist, advertise over Bluetooth now, and tell a PC
    /// that is already connected.
    @discardableResult
    func open(_ url: URL) -> Bool {
        guard let p = Self.parse(url) else { return false }
        token = p.token
        pcName = p.pcName.isEmpty ? nil : p.pcName
        UserDefaults.standard.set(p.token, forKey: Self.tokenKey)
        UserDefaults.standard.set(pcName, forKey: Self.pcNameKey)
        rememberBluetoothName(pcName)
        SetupLog.add("code scanned")
        scanned = true
        // a scanned code is the Bluetooth way: wired mode ends
        if wired { useWired(false) }
        // a fresh scan replaces any kept code and any pairing running with it. The old pairing's
        // note goes too: the user scans after forgetting the PC, and iOS says so again
        // (`peerRemovedPairingInformation`) if it still holds the old pairing
        staleBond = false
        staleAssumed = false
        message = nil
        startPairing()
        return true
    }

    private func startPairing() {
        guard let t = token else { return }
        // the old pairing's note stays until a pairing works: only that proves it was forgotten
        message = staleBond ? Self.forgetText(bluetoothName) : nil
        if !bluetoothUpgrade { active = true }
        askTimer?.cancel()
        DataLink.shared.enableBluetooth()
        // a scanned code takes the pairing over from a Bluetooth request
        if bluetoothAsk != nil { endBluetoothAsk(.failed, "Setup started on the iPhone") }
        pair.oneShot = false
        pair.onPaired = nil
        pair.onFailed = nil
        pair.onStatus = { [weak self] _, settings in self?.needsSettings = settings }
        // Local Network first, before Bluetooth: the Wi-Fi probe needs it from the start. The
        // answer reaches the PC with the first hello and settles its first step
        Task { @MainActor [weak self] in
            guard let self else { return }
            let raw = PermissionID.localNetwork.rawValue
            if !self.asking.contains(raw) {
                self.asking.insert(raw)
                let r = await Permissions.request(.localNetwork)
                self.asking.remove(raw)
                SetupLog.add("permission \(raw) before Bluetooth: \(r.outcome.rawValue) (\(r.status.rawValue))")
            }
            // a newer scan started its own pairing meanwhile
            guard self.token == t else { return }
            self.pair.start(token: t, pcName: self.pcName, askOnly: false)
        }
    }

    /// The pairing with the PC is gone for good: show setup with what to do.
    func bondLost(_ why: String) {
        // the PC's Bluetooth request asked to reconnect, and the PC refused the link for security
        if bluetoothAsk?.step == .connecting {
            endBluetoothAsk(.failed, "This iPhone is not paired with the computer. Run setup again with Pair iPhone on the computer.")
        }
        guard done, token == nil else { return }
        setDone(false, why)
        steps = []
        // iOS keeps its half of the pairing: the user forgets it, then a new pairing works
        markAssumedStale()
        active = true
    }

    /// The PC's Bluetooth name as this iPhone lists it, or nil when never heard.
    private var bluetoothName: String? {
        UserDefaults.standard.string(forKey: Self.pcBluetoothNameKey).flatMap { $0.isEmpty ? nil : $0 }
    }

    private func rememberBluetoothName(_ name: String?) {
        guard let n = name, !n.isEmpty else { return }
        UserDefaults.standard.set(n, forKey: Self.pcBluetoothNameKey)
    }

    static func lostText(_ name: String?) -> String {
        L("setup.message.lost", ["name": name ?? L("setup.yourComputer")])
    }

    static func rescanText(_ name: String?) -> String {
        L("setup.message.rescan", ["name": name ?? L("setup.yourComputer")])
    }

    static func forgetText(_ name: String?) -> String {
        L("setup.message.forget", ["name": name ?? L("setup.yourComputer")])
    }

    /// The PC removed this iPhone ("Pair a New iPhone" there): this side forgets the PC too, and
    /// asks the user to forget its Bluetooth pairing, which iOS keeps and no app can remove.
    private func pcRemoved(_ name: String?) {
        rememberBluetoothName(name)
        SetupLog.add("the PC removed this iPhone")
        if confirmed {
            confirmed = false
            SetupLog.add("features stop: the PC removed this iPhone")
            onIncomplete?()
        }
        if bluetoothAsk != nil { endBluetoothAsk(.failed, "The computer removed this iPhone") }
        askTimer?.cancel()
        pair.finish()
        token = nil
        UserDefaults.standard.removeObject(forKey: Self.tokenKey)
        UserDefaults.standard.removeObject(forKey: Self.pcNameKey)
        DataLink.shared.forgetPC()
        ClipboardModule.shared.forgetPC()
        setDone(false, "the PC removed this iPhone")
        steps = []
        grantOff = nil
        fileAccess = false
        heldGrant = nil
        heldGrantTimer?.cancel()
        markAssumedStale()
        active = true
    }

    /// The PC says the pairing is gone, so iOS likely still holds its half: the note says to
    /// forget it. Only a guess (the user may have forgotten it already), so it lasts until the
    /// app was left and came back, which is when the user went to Settings.
    private func markAssumedStale() {
        staleBond = true
        staleAssumed = true
        leftSinceStale = false
        message = Self.lostText(bluetoothName)
    }

    private func clearAssumedStale() {
        guard staleBond, staleAssumed, leftSinceStale else { return }
        SetupLog.add("old pairing note cleared: back from outside the app")
        staleBond = false
        staleAssumed = false
        leftSinceStale = false
        message = nil
    }

    /// The pairing service or the link failed because this iPhone holds a pairing the PC no
    /// longer has: say what to do, and tell the PC on any channel that still reaches it.
    private func staleBondSeen() {
        if !staleBond || staleAssumed { SetupLog.add("old pairing: the PC no longer has it") }
        staleBond = true
        staleAssumed = false
        message = Self.forgetText(bluetoothName ?? pcName)
        sendPC(["type": "stale_bond"])
    }

    /// The PC refused this phone's code (it shows a newer one, after "Pair new iPhone" or a
    /// restart): the kept code never works again, so it goes, and the user scans the new one.
    private func codeRefused() {
        if bluetoothAsk != nil {
            endBluetoothAsk(.failed, "The computer shows another pairing code")
            return
        }
        pair.finish()
        token = nil
        UserDefaults.standard.removeObject(forKey: Self.tokenKey)
        if bluetoothUpgrade {
            bluetoothUpgrade = false
            SetupLog.add("pair bluetooth: the PC refused the code")
            return
        }
        guard scanned else {
            // a code kept from an earlier try, not scanned now: it goes without a word, and the
            // screen asks for the code on the PC as on a first run
            SetupLog.add("the PC refused the kept code: dropped")
            UserDefaults.standard.removeObject(forKey: Self.pcNameKey)
            message = nil
            if !done { active = true }
            return
        }
        SetupLog.add("the PC refused the code: scan again")
        steps = []
        message = Self.rescanText(bluetoothName ?? pcName)
        active = true
    }

    /// A pairing went through: no old one is in the way.
    private func bondWorks() {
        guard staleBond else { return }
        staleBond = false
        staleAssumed = false
        message = nil
    }

    /// The PC's run has its bond with this phone: the PC offers its link service from now on and
    /// runs the data link and the Wi-Fi probe in the background while setup goes on. The phone
    /// side of both (the data link with its `_probe` service and net reports, the probe's
    /// listener) runs from launch; this only has the Bluetooth link look for the PC's link
    /// service at once instead of at its next 5 s look. Once per PC run; no feature starts here
    /// (they wait for the PC to say setup is complete).
    private func earlyLink() {
        guard !wired, !confirmed, earlyRun != pcRun else { return }
        earlyRun = pcRun
        SetupLog.add("bonded: the data link and the Wi-Fi probe start in the background")
        DataLink.shared.reconnectBluetooth()
        LinkProbe.shared.ensureListening()
    }

    // MARK: Wired mode

    /// "Use wired mode" (on) or "Use Bluetooth" (off): the PC hears it on every channel, and
    /// again on each hello until its progress says the same.
    func useWired(_ on: Bool) {
        SetupLog.add("wired mode \(on ? "on" : "off") on the iPhone")
        setWired(on)
        wiredPending = true
        sendPC(["type": "wired", "on": on])
        if on {
            // no Bluetooth from here: the pairing and its prompts stop
            askTimer?.cancel()
            if bluetoothAsk == nil { pair.finish() }
            token = nil
            UserDefaults.standard.removeObject(forKey: Self.tokenKey)
            message = nil
            staleBond = false
            staleAssumed = false
            if !done { active = true }
        } else if !pair.running {
            resume()
        }
    }

    private func setWired(_ on: Bool) {
        guard wired != on else { return }
        wired = on
        UserDefaults.standard.set(on, forKey: Self.wiredKey)
    }

    /// The PC's word on wired mode (its progress): it wins once it has heard this side's tap.
    private func pcWired(_ on: Bool) {
        if wiredPending {
            guard on == wired else { return }
            wiredPending = false
        }
        guard on != wired else { return }
        SetupLog.add("wired mode \(on ? "on" : "off") (the PC)")
        setWired(on)
        if on, bluetoothAsk == nil, !bluetoothUpgrade { pair.finish(); askTimer?.cancel() }
    }

    /// The cable reaches the PC now.
    var cableUp: Bool { DataLink.shared.upTransports.contains(.wired) }

    /// The PC's Pair Bluetooth after a wired setup: its code came over the link (no QR code), and
    /// setup's pairing runs with it, with no setup screen (the prompts are iOS's own).
    private func pairBluetoothNow(token t: String, name: String?) {
        guard Self.validToken(t) else {
            SetupLog.add("pair bluetooth: ignored, the code from the PC is not valid")
            return
        }
        // the PC stops resending once it hears this
        sendPC(["type": "pair_bluetooth_ack"])
        // the same code the pairing already runs with: nothing restarts or disconnects
        if token == t, pair.running, bluetoothAsk == nil {
            bluetoothUpgrade = true
            if !repeatLogged {
                repeatLogged = true
                SetupLog.add("pair bluetooth: the PC sent the code again, the pairing already runs")
            }
            return
        }
        repeatLogged = false
        // the PC's automatic Bluetooth request (sent when Wi-Fi came up) stays open for two
        // minutes on its own; the user's Repair or Pair wins over it, or this code would be
        // swallowed and pairing would never start
        if let a = bluetoothAsk {
            SetupLog.add("pair bluetooth: ending the PC's earlier Bluetooth request (\(a.step?.rawValue ?? "no answer yet")) for the code")
            endBluetoothAsk(nil, nil)
        }
        SetupLog.add("pair bluetooth: the PC sent its code over the link (repair \(repair.map { "\($0)" } ?? "none"), confirmed \(confirmed), wired \(wired), running \(pair.running))")
        bluetoothUpgrade = true
        token = t
        pcName = name.flatMap { $0.isEmpty ? nil : $0 } ?? pcName
        rememberBluetoothName(pcName)
        startPairing()
    }

    // MARK: The Bluetooth request (the PC's, on its own)

    /// Why the Bluetooth link waits on the user: a card with what to do. Bluetooth off here has
    /// no card: iOS's own "Turn On Bluetooth" alert asks for it. The computer turns its own
    /// Bluetooth on, so there is no card for it either.
    enum BluetoothNote: Equatable {
        case notAllowed
    }

    /// Shown over any screen while Bluetooth is not allowed for Tetherly.
    private(set) var bluetoothNote: BluetoothNote?

    /// "Not now" on the card: no card from the link watch again until the Bluetooth link was up.
    func dismissBluetoothNote() {
        bluetoothNote = nil
        if outageShown { outageDismissed = true }
        autoPower.stop()
    }

    // MARK: The Bluetooth link down, nothing else up

    /// One outage of the Bluetooth link: iOS's power alert (and the card when Bluetooth is not
    /// allowed) shows once, when no link at all reaches the computer, and "Not now" keeps the
    /// card away until the link was up.
    @ObservationIgnored private var outageShown = false
    @ObservationIgnored private var outageDismissed = false
    /// When the last session to the computer ended (nil while one is up).
    @ObservationIgnored private var unreachableSince: Date?
    @ObservationIgnored private var outageCheck: DispatchWorkItem?
    /// A manager made with the power alert, kept for the outage (its states move the card).
    @ObservationIgnored private let autoPower = PowerWatch()
    /// The Bluetooth link was the last link: the time it has to come back by itself.
    private static let graceBluetooth: TimeInterval = 10
    /// The cable or Wi-Fi was: the time for it to come back (the computer asks over it).
    private static let graceOther: TimeInterval = 20

    /// Every link change and every return to the foreground (RootView). Once setup is done,
    /// while the Bluetooth link is down and no other link reaches the computer either (the last
    /// link was Bluetooth, or the cable or Wi-Fi went too), after a grace: iOS's power alert
    /// when Bluetooth is off, and the card.
    func linkChanged() {
        checkRepairLink()
        let link = DataLink.shared
        // wired mode: no Bluetooth link to miss, so no power alert
        if !done || active || wired || link.upTransports.contains(.bluetooth) {
            endOutage()
            return
        }
        if link.sessionCount > 0 {
            // the cable or Wi-Fi reaches the computer: it asks over that link
            unreachableSince = nil
            outageCheck?.cancel()
            outageCheck = nil
            autoPower.stop()
            if bluetoothAsk == nil { bluetoothNote = nil }
            return
        }
        let since = unreachableSince ?? Date()
        unreachableSince = since
        guard !outageShown, !outageDismissed, bluetoothAsk == nil else { return }
        let grace = link.lastTransport == .bluetooth ? Self.graceBluetooth : Self.graceOther
        let left = grace - Date().timeIntervalSince(since)
        if left > 0 {
            outageCheck?.cancel()
            let w = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated { self?.linkChanged() }
            }
            outageCheck = w
            DispatchQueue.main.asyncAfter(deadline: .now() + left + 0.1, execute: w)
            return
        }
        // iOS shows its alert only to an app on screen: the next return to it tries again
        guard UIApplication.shared.applicationState == .active else { return }
        outageShown = true
        SetupLog.add("bluetooth: no link reaches the computer (last \(link.lastTransport?.rawValue ?? "none"))")
        autoPower.onState = { [weak self] st in self?.outagePower(st) }
        // a new manager made with the power alert: iOS shows "Turn On Bluetooth" if it is off
        autoPower.start()
    }

    /// The Bluetooth link is up (or setup runs): the outage is over.
    private func endOutage() {
        outageCheck?.cancel()
        outageCheck = nil
        unreachableSince = nil
        outageShown = false
        outageDismissed = false
        autoPower.stop()
        if bluetoothAsk == nil { bluetoothNote = nil }
    }

    private func outagePower(_ st: CBManagerState) {
        guard outageShown, !outageDismissed, bluetoothAsk == nil, DataLink.shared.sessionCount == 0 else { return }
        switch st {
        // off: iOS's own alert asks; on: the computer keeps its Bluetooth on, nothing to ask
        case .unauthorized: bluetoothNote = .notAllowed
        default: break
        }
    }

    /// One request from the PC: what it asked, how to answer, the last step told.
    private struct BluetoothAsk {
        let req: PairBluetoothRequest
        let reply: @Sendable (PairBluetoothState) -> Void
        var step: PairBluetoothState.Step?
        /// connecting or pairing started (once per request)
        var started = false
    }

    @ObservationIgnored private var bluetoothAsk: BluetoothAsk?
    @ObservationIgnored private var bluetoothTimer: DispatchWorkItem?
    @ObservationIgnored private let power = PowerWatch()
    /// as long as the PC keeps its pairing window open
    private static let askWindow: TimeInterval = 120

    /// The PC asks for the Bluetooth link: Bluetooth on first (iOS's alert),
    /// then connect with the bond this phone has, or run setup's one pairing when the PC has no
    /// bond. Every step goes back to the PC.
    func pairBluetooth(_ req: PairBluetoothRequest, _ reply: @escaping @Sendable (PairBluetoothState) -> Void) {
        SetupLog.add("pair bluetooth: asked (pair \(req.pair))")
        if bluetoothAsk != nil { endBluetoothAsk(nil, nil) }
        bluetoothAsk = BluetoothAsk(req: req, reply: reply)
        let seq = req.seq
        let w = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.bluetoothAskExpired(seq) }
        }
        bluetoothTimer = w
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.askWindow, execute: w)
        power.onState = { [weak self] st in self?.bluetoothPower(st) }
        // a new manager made with the power alert: iOS shows "Turn On Bluetooth" if it is off
        power.start()
    }

    private func answer(_ step: PairBluetoothState.Step, _ reason: String? = nil) {
        guard let a = bluetoothAsk else { return }
        bluetoothAsk?.step = step
        SetupLog.add("pair bluetooth: \(step.rawValue)\(reason.map { " (\($0))" } ?? "")")
        a.reply(PairBluetoothState(seq: a.req.seq, state: step, reason: reason))
    }

    /// The request is over: the last answer (if any) goes out and everything it started stops.
    private func endBluetoothAsk(_ step: PairBluetoothState.Step?, _ reason: String?) {
        if let s = step { answer(s, reason) }
        if bluetoothAsk?.step == .pairing || pair.oneShot { pair.finish() }
        bluetoothAsk = nil
        bluetoothTimer?.cancel()
        bluetoothTimer = nil
        power.stop()
        bluetoothNote = nil
    }

    private func bluetoothAskExpired(_ seq: UInt64) {
        guard let a = bluetoothAsk, a.req.seq == seq else { return }
        // connecting: the PC sees the link come up or not by itself
        if a.step == .connecting { endBluetoothAsk(nil, nil); return }
        endBluetoothAsk(.failed, a.step == .bluetoothOffPrompted ? "Bluetooth stayed off on the iPhone" : "The pairing did not finish in time")
    }

    private func bluetoothPower(_ st: CBManagerState) {
        guard bluetoothAsk != nil else { return }
        switch st {
        case .poweredOn:
            bluetoothNote = nil
            if bluetoothAsk?.started == true {
                // back on after a trip off: what was running resumes by itself
                if bluetoothAsk?.step == .bluetoothOffPrompted { answer(pair.oneShot ? .pairing : .connecting) }
            } else {
                bluetoothOn()
            }
        case .poweredOff:
            // iOS's own alert asks to turn it on
            if bluetoothAsk?.step != .bluetoothOffPrompted { answer(.bluetoothOffPrompted) }
        case .unauthorized:
            endBluetoothAsk(.failed, "Bluetooth is not allowed for Tetherly on the iPhone")
            // the note stays: it is how the user fixes it
            bluetoothNote = .notAllowed
        case .unsupported:
            endBluetoothAsk(.failed, "This iPhone cannot use Bluetooth")
        default:
            // resetting or not known yet: the next state follows
            break
        }
    }

    /// Bluetooth is on: connect, or pair first when the PC has no bond.
    private func bluetoothOn() {
        guard let a = bluetoothAsk, !a.started else { return }
        bluetoothAsk?.started = true
        let seq = a.req.seq
        DataLink.bluetoothInfo { [weak self] refused, hasPC, connected in
            guard let self, let a = self.bluetoothAsk, a.req.seq == seq else { return }
            SetupLog.add("pair bluetooth: link refused \(refused), PC stored \(hasPC), connected \(connected)")
            guard a.req.pair else {
                // the PC has a bond: only reconnect, never a second pairing prompt
                DataLink.shared.reconnectBluetooth()
                self.answer(.connecting)
                return
            }
            guard self.token == nil else {
                self.endBluetoothAsk(.failed, "Setup is running on the iPhone")
                return
            }
            guard Self.validToken(a.req.token) else {
                self.endBluetoothAsk(.failed, "The computer sent no pairing code")
                return
            }
            self.answer(.pairing)
            DataLink.shared.enableBluetooth()
            self.pair.oneShot = true
            self.pair.onStatus = { _, _ in }
            self.pair.onPaired = { [weak self] in self?.bluetoothPaired(seq) }
            self.pair.onFailed = { [weak self] why in
                guard let self, self.bluetoothAsk?.req.seq == seq else { return }
                self.endBluetoothAsk(.failed, why)
            }
            self.pair.start(token: a.req.token, pcName: a.req.pcName.isEmpty ? nil : a.req.pcName)
        }
    }

    /// Setup's pairing finished for the request: the link connects on the new bond.
    private func bluetoothPaired(_ seq: UInt64) {
        guard bluetoothAsk?.req.seq == seq else { return }
        pair.finish()
        // the bond is back; the PC says whether setup is complete once the link is up
        if !done, token == nil { message = nil }
        DataLink.shared.reconnectBluetooth()
        answer(.connecting)
    }

    private nonisolated static func validToken(_ t: String) -> Bool {
        t.count == 32 && t.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) || ("A"..."F").contains($0) }
    }

    private nonisolated static func line(_ obj: [String: Any]) -> Data? {
        guard JSONSerialization.isValidJSONObject(obj), var d = try? JSONSerialization.data(withJSONObject: obj) else { return nil }
        d.append(0x0A)
        return d
    }

    /// One line to the PC on every channel there is: `_pair` on the data link and the pairing
    /// service's message characteristic.
    func sendPC(_ obj: [String: Any]) {
        guard let d = Self.line(obj) else { return }
        for ch in channels.values { Task { try? await ch.send(d) } }
        pair.send(d)
    }

    /// Asks the PC where setup is (every new channel), with this side's permission states.
    private func hello() {
        sendPC(["type": "hello"])
        if wiredPending { sendPC(["type": "wired", "on": wired]) }
        reportStatus()
    }

    /// The real authorization state of each permission setup asks for: one the user already
    /// decided completes its step on the PC without a dialog.
    private func reportStatus() {
        Task { @MainActor in
            var states: [String: String] = [:]
            for id in Self.setupPermissions { states[id.rawValue] = await Permissions.status(id).rawValue }
            self.sendPC(["type": "status", "permissions": states])
        }
    }

    /// Every channel the PC opens: its lines until it closes.
    private nonisolated static func serve(_ ch: DataChannel) async {
        let id = ObjectIdentifier(ch)
        await MainActor.run { Setup.shared.channels[id] = ch }
        if let d = line(["type": "log", "lines": SetupLog.take()]) { try? await ch.send(d) }
        await MainActor.run {
            SetupLog.linkOpen = true
            Setup.shared.hello()
        }
        var buf = Data()
        while let chunk = try? await ch.receive() {
            buf.append(chunk)
            while let nl = buf.firstIndex(of: 0x0A) {
                let line = buf.subdata(in: buf.startIndex..<nl)
                buf.removeSubrange(buf.startIndex...nl)
                await MainActor.run { Setup.shared.received(line) }
            }
        }
        await MainActor.run {
            _ = Setup.shared.channels.removeValue(forKey: id)
            SetupLog.linkOpen = !Setup.shared.channels.isEmpty
        }
    }

    /// One line from the PC, from either channel.
    private func received(_ line: Data) {
        guard let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return }
        handle(obj)
    }

    /// The PC's verdict. Complete: the setup screen goes, the code is forgotten and the features
    /// start (once per launch). Not complete: the features stop, and the setup screen shows and
    /// follows the PC's run (a lost setup says how to start over).
    private func pcSays(complete: Bool, lost: Bool, runEnded: Bool = false) {
        if complete {
            let first = !confirmed
            confirmed = true
            active = false
            message = nil
            staleBond = false
            askTimer?.cancel()
            // Repair or Pair Bluetooth runs while setup stays complete: the PC's answer to every
            // hello says complete, and ending the pairing on it dropped the connection, whose
            // reconnect said hello again (a loop of 50 token writes). Only the run's end ends it
            if bluetoothUpgrade, !runEnded, pair.running {
                SetupLog.add("setup complete (the PC): the Bluetooth pairing keeps running")
            } else {
                bluetoothUpgrade = false
                token = nil
                grantOff = nil
                fileAccess = false
                heldGrant = nil
                heldGrantTimer?.cancel()
                UserDefaults.standard.removeObject(forKey: Self.tokenKey)
                UserDefaults.standard.removeObject(forKey: Self.pcNameKey)
                if bluetoothAsk == nil { pair.finish() }
            }
            setDone(true, "the PC says setup is complete")
            // the cable's listener is up for the PC from now on
            DataLink.shared.ensureListening()
            if first {
                SetupLog.add("features start: the PC says setup is complete")
                onComplete?()
            }
            return
        }
        if confirmed {
            confirmed = false
            SetupLog.add("features stop: the PC says setup is not complete")
            onIncomplete?()
        }
        // a finished setup that the PC lost: start over with a new code
        if lost && done && token == nil {
            bondLost("the PC lost its pairing with this iPhone")
            return
        }
        setDone(false, "the PC says setup is not finished")
        active = true
        if !pair.running { resume() }
    }

    private func handle(_ obj: [String: Any]) {
        switch obj["type"] as? String {
        case "progress":
            let list = (obj["steps"] as? [[String: Any]]) ?? []
            steps = list.compactMap { s in
                guard let id = s["id"] as? String, let title = s["title"] as? String else { return nil }
                return SetupStep(id: id, title: title, state: s["state"] as? String ?? "waiting", detail: s["detail"] as? String,
                                 sub: s["sub"] as? Bool ?? false)
            }
            let finished = obj["finished"] as? Bool ?? false
            let ok = obj["ok"] as? Bool ?? false
            // skipped on the PC or the run ended: close the drive picker
            if fileAccess, finished || steps.contains(where: { $0.id == "file_access" && ($0.state == "done" || $0.state == "skipped") }) {
                fileAccess = false
            }
            if let w = obj["wired"] as? Bool { pcWired(w) }
            // Pair Bluetooth after a wired setup: setup stays complete while it runs
            if let r = (obj["run_id"] as? NSNumber)?.uint64Value, r != pcRun {
                // another run of the PC's: a sheet closed by hand may show again
                pcRun = r
                repairDismissed = false
            }
            if obj["upgrade"] as? Bool ?? false {
                let waiting = obj["repair_wait"] as? Bool ?? false
                let running = obj["running"] as? Bool ?? false
                if finished && !running {
                    if repair != nil { SetupLog.add("repair bluetooth: the PC's run ended (\(ok ? "ok" : "not finished"))") }
                    repair = nil
                    repairDismissed = false
                } else if waiting {
                    if repair == nil { startRepair(.forget) }
                } else if running, repair == nil || repair == .forget {
                    // Continue on the PC: the forget steps end here too
                    startRepair(.pairing)
                }
                repairHint = repair == .pairing ? (obj["repair_hint"] as? String).flatMap { $0.isEmpty ? nil : $0 } : nil
                repairNote = repair == .pairing ? (obj["repair_note"] as? String).flatMap { $0.isEmpty ? nil : $0 } : nil
                checkRepairFinished()
                checkRepairLink()
                if steps.contains(where: { $0.id == "pair" && $0.state == "done" }) { bondWorks() }
                if finished && ok { pcSays(complete: true, lost: false, runEnded: true) }
                if finished && !ok { bluetoothUpgrade = false; if pair.running { pair.finish() } }
                return
            }
            // the PC paired with this phone: no old pairing is in the way
            if steps.contains(where: { $0.id == "pair" && $0.state == "done" }) {
                bondWorks()
                if !finished { earlyLink() }
            }
            if finished && ok {
                pcSays(complete: true, lost: false, runEnded: true)
            } else if !steps.isEmpty && !finished {
                // the PC runs setup: it is not complete
                if confirmed || !active { pcSays(complete: false, lost: false) }
            }
        case "setup":
            rememberBluetoothName(obj["name"] as? String)
            if obj["removed"] as? Bool ?? false {
                pcRemoved(obj["name"] as? String)
                return
            }
            pcSays(complete: obj["complete"] as? Bool ?? false, lost: obj["lost"] as? Bool ?? false)
        case "grant":
            guard let step = obj["step"] as? String else { return }
            if let n = obj["name"] as? String, !n.isEmpty { pcName = n; rememberBluetoothName(n) }
            if obj["off"] as? Bool ?? false {
                grantOffArrived(step)
            } else {
                clearGrant(step)
            }
        case "hid":
            hid.connect(name: obj["name"] as? String)
        case "repair_bluetooth":
            if let n = obj["name"] as? String, !n.isEmpty { pcName = n; rememberBluetoothName(n) }
            if repair == nil {
                SetupLog.add("repair bluetooth: the PC asks to forget it first")
                startRepair(.forget)
            }
        case "pair_bluetooth":
            // Done here or Continue on the PC: the forget steps end and the pairing starts
            if repair == nil || repair == .forget { startRepair(.pairing) }
            pairBluetoothNow(token: obj["token"] as? String ?? "", name: obj["name"] as? String)
        case "file_access":
            // re-sent on every hello until answered; keep a screen that's already up
            guard !fileAccess else { return }
            fileLocations = FilesModule.shared.grantedLocations
            fileFailed = []
            fileAccess = true
            SetupLog.add("file access: the PC asks (\(fileLocations.count) locations saved)")
        case "permission":
            // one dialog per checklist step (nothing shows for one answered before); the PC asks
            // again on every hello until it has the answer, so a dialog up now is not asked twice
            guard let raw = obj["id"] as? String, let id = PermissionID(rawValue: raw), !asking.contains(raw) else { return }
            asking.insert(raw)
            Task { @MainActor in
                let r = await Permissions.request(id)
                self.asking.remove(raw)
                SetupLog.add("permission \(raw): \(r.outcome.rawValue) (\(r.status.rawValue))")
                self.sendPC(["type": "permission", "id": raw, "outcome": r.outcome.rawValue, "status": r.status.rawValue])
            }
        default:
            break
        }
    }
}

/// The one Bluetooth pairing of setup, the way Phone Link does it: the app is the central and
/// connects to the PC's pairing service (`bluetooth::setup_gatt` on the PC) with
/// `CBConnectPeripheralOptionEnableTransportBridgingKey` (iOS 13: once the LE link is up and
/// paired, iOS pages the PC over BR/EDR and brings up the classic profiles, CTKD deriving the
/// classic key from the LE pairing) and `CBConnectPeripheralOptionRequiresANCS` (iOS 13: after the
/// pairing iOS asks to share notifications with the PC).
///
/// Finding the PC: the scan has no service filter (setup runs in the foreground), and a PC
/// matches by the service UUID in its advertisement (the list, the overflow area or service data)
/// or by its name. Windows advertises from a random address with no name, so iOS learns the name
/// only from the PC's GAP Device Name once connected: the first connection is plain and waits for
/// it, then the app reconnects with the options above, so the pairing and notification prompts
/// say the PC's name instead of "Random xx:xx". Before any connection with the options, a plain
/// one checks the code (`?` and the token; the PC answers and starts nothing): a code the PC no
/// longer shows never reaches the options, so it never makes a bond or a prompt. The plain check
/// also learns the name. On the connection with the options it writes the code's token (a
/// PC showing another code refuses with ATT error 0x80, and the next one is tried) and reads the
/// encrypted info characteristic: the PC starts the pairing on the token, this read pairs if it
/// did not. Never gives up while setup runs: every drop, failure or return to the foreground
/// starts the search again.
///
/// Setup's messages ride the same connection: the message characteristic (plain, notify and
/// write) carries newline JSON both ways, chunked to the ATT payload. Subscribing to it is this
/// phone's hello. Ask-only (no code to write): the connection only asks the PC where setup is.
final class PairCentral: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    // 16-bit: Windows will not advertise a 128-bit service discoverably (see setup_gatt.rs)
    static let service = CBUUID(string: "FFF0")
    static let tokenChar = CBUUID(string: "8B1F5A21-6C2D-4E37-9A41-7D5E0C3B2F10")
    static let infoChar = CBUUID(string: "8B1F5A22-6C2D-4E37-9A41-7D5E0C3B2F10")
    /// plain notify: subscribing marks this phone's connection in the PC's log
    static let statusChar = CBUUID(string: "8B1F5A23-6C2D-4E37-9A41-7D5E0C3B2F10")
    /// plain write: this side's setup log lines, into the PC's log
    static let logChar = CBUUID(string: "8B1F5A24-6C2D-4E37-9A41-7D5E0C3B2F10")
    /// plain notify and write: setup's newline JSON lines, both ways (`setup_gatt::MESSAGE_UUID`)
    static let messageChar = CBUUID(string: "8B1F5A25-6C2D-4E37-9A41-7D5E0C3B2F10")
    /// ATT application error the PC answers a wrong token with
    static let wrongToken = 0x80

    private enum Phase { case idle, naming, checking, pairing }

    private var manager: CBCentralManager?
    private var token: String?
    private var pcName: String?
    private var peripheral: CBPeripheral?
    private var phase = Phase.idle
    /// PCs that refused the token (another code on their screen)
    private var refused: Set<UUID> = []
    /// PCs whose name was learned on a plain connection: the next connect is the real one
    private var named: Set<UUID> = []
    /// PCs that accepted this code on a plain check: only these get the options (a bond, prompts)
    private var checked: Set<UUID> = []
    private var paired = false
    /// the token went out on this connection: a Service Changed rediscovery (HID published on
    /// the PC) must not write it again, which read as a new arrival on the PC
    private var tokenSent = false
    private var logTarget: (CBPeripheral, CBCharacteristic)?
    private var messageTarget: (CBPeripheral, CBCharacteristic)?
    /// the PC's notified bytes not yet ending in a newline
    private var inbox = Data()
    /// connect only to ask the PC where setup is: no code written, no pairing started
    private var askOnly = false
    private var foreground: NSObjectProtocol?
    private(set) var running = false
    /// one whole line the PC sent on the message characteristic; main queue
    var onLine: ((Data) -> Void)?
    /// the message characteristic is subscribed: the PC hears this phone now; main queue
    var onListening: (() -> Void)?
    /// the status line and whether it should offer the app's Settings page; main queue
    var onStatus: ((String?, Bool) -> Void)?
    /// The PC's Pair Bluetooth request runs this pairing: one prompt only, so a pairing that was
    /// not approved ends with `onFailed` instead of asking again. Reset by `finish`.
    var oneShot = false
    /// the encrypted read went through (the bond is made); main queue
    var onPaired: (() -> Void)?
    /// a one-shot pairing that cannot finish, in plain words; main queue
    var onFailed: ((String) -> Void)?
    /// this iPhone holds a pairing the PC no longer has (`staleBond`); main queue
    var onStaleBond: (() -> Void)?
    /// the encrypted read went through, whatever started the pairing; main queue
    var onBonded: (() -> Void)?
    /// the PC this code is for refused it (it shows a newer code); main queue
    var onWrongCode: (() -> Void)?
    /// iOS's ANCS authorization for the PC changed (the share notifications prompt or the
    /// Settings toggle); main queue
    var onANCS: ((Bool) -> Void)?

    private static let options: [String: Any] = {
        var o: [String: Any] = [CBConnectPeripheralOptionEnableTransportBridgingKey: true]
        #if !os(macOS)
        o[CBConnectPeripheralOptionRequiresANCS] = true
        #endif
        return o
    }()

    private func log(_ line: String) { SetupLog.add("ble: " + line) }

    private func status(_ line: String?, settings: Bool = false) {
        if let l = line { log("status: \(l)") }
        onStatus?(line, settings)
    }

    /// short local id of a peripheral (CoreBluetooth's per-phone UUID, not an address)
    private func tag(_ p: CBPeripheral) -> String { String(p.identifier.uuidString.prefix(8)) }

    private var pcLabel: String { pcName.flatMap { $0.isEmpty ? nil : $0 } ?? "your PC" }

    func start(token: String?, pcName: String?, askOnly: Bool = false) {
        log("start (manager \(manager == nil ? "new" : "kept")\(askOnly ? ", ask only" : ""))")
        SetupLog.onLine = { [weak self] line in
            DispatchQueue.main.async {
                guard let t = self?.logTarget, t.0.state == .connected else { return }
                t.0.writeValue(Data(line.utf8.prefix(180)), for: t.1, type: .withoutResponse)
            }
        }
        let wasAsking = self.askOnly && running
        // a new code while a connection already wrote (or is writing) another one: that
        // connection never writes again, so the next one carries the new code
        let newCode = running && token != nil && self.token != nil && self.token != token
        if self.token != token || self.askOnly != askOnly { refused = []; checked = []; paired = false }
        self.token = token
        self.pcName = pcName
        self.askOnly = askOnly || token == nil
        // a code arrived while only asking: that plain connection never writes it, so the next
        // one is made with the options and the token
        if wasAsking || newCode, !self.askOnly, let p = peripheral {
            log(newCode ? "a new code: connecting again with it" : "asking ends: connecting again with the code")
            manager?.cancelPeripheralConnection(p)
            peripheral = nil
            phase = .idle
            messageTarget = nil
            inbox = Data()
        }
        running = true
        #if canImport(UIKit)
        if foreground == nil {
            foreground = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                guard let self, let m = self.manager else { return }
                self.log("back in the foreground")
                self.begin(m)
            }
        }
        #endif
        // the setup manager may show iOS's own "Turn On Bluetooth" alert: wanted here
        if let m = manager { begin(m) } else { manager = CBCentralManager(delegate: self, queue: nil, options: [CBCentralManagerOptionShowPowerAlertKey: true]) }
    }

    /// Setup ended: drop the app's connection (the system keeps its own for HID and ANCS).
    func finish() {
        running = false
        oneShot = false
        paired = false
        onPaired = nil
        onFailed = nil
        manager?.stopScan()
        if let p = peripheral { manager?.cancelPeripheralConnection(p) }
        peripheral = nil
        phase = .idle
        messageTarget = nil
        inbox = Data()
        if let f = foreground { NotificationCenter.default.removeObserver(f); foreground = nil }
    }

    /// One line to the PC on the message characteristic, in chunks of the ATT payload (written
    /// with response, so the PC gets them in order). Nothing while no connection has it.
    func send(_ line: Data) {
        guard let t = messageTarget, t.0.state == .connected else { return }
        let (p, c) = t
        let size = max(20, p.maximumWriteValueLength(for: .withoutResponse))
        var i = line.startIndex
        while i < line.endIndex {
            let j = line.index(i, offsetBy: size, limitedBy: line.endIndex) ?? line.endIndex
            p.writeValue(line.subdata(in: i..<j), for: c, type: .withResponse)
            i = j
        }
    }

    private func begin(_ m: CBCentralManager) {
        log("state \(m.state.rawValue), authorization \(CBManager.authorization.rawValue)")
        guard running else { return }
        switch m.state {
        case .poweredOn:
            break
        case .poweredOff:
            status("Bluetooth is off. Turn it on in Control Center or Settings.")
            return
        case .unauthorized:
            status("Tetherly needs Bluetooth to find your PC. Allow it in Settings.", settings: true)
            return
        case .unsupported:
            status("This iPhone cannot use Bluetooth.")
            return
        default:
            status("Starting Bluetooth")
            return
        }
        if let p = peripheral, p.state == .connected || p.state == .connecting { return }
        status("Looking for \(pcLabel)")
        // a PC already connected for the system (a bond from before) is used as it is
        let connected = m.retrieveConnectedPeripherals(withServices: [Self.service])
        log("already connected with the service: \(connected.count)")
        if let p = connected.first(where: { !refused.contains($0.identifier) }) {
            named.insert(p.identifier)
            connect(p, m)
            return
        }
        if askOnly {
            // the service is on the air only while the PC's setup is incomplete
            log("scanning for the setup service")
            m.scanForPeripherals(withServices: [Self.service], options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
            return
        }
        log("scanning (no filter)")
        m.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
    }

    /// The PC's advertisement: the service UUID anywhere it can sit, or the PC's name.
    private func matches(_ p: CBPeripheral, _ ad: [String: Any]) -> Bool {
        let lists = [ad[CBAdvertisementDataServiceUUIDsKey], ad[CBAdvertisementDataOverflowServiceUUIDsKey], ad[CBAdvertisementDataSolicitedServiceUUIDsKey]]
        if lists.contains(where: { ($0 as? [CBUUID])?.contains(Self.service) == true }) { return true }
        if let data = ad[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data], data[Self.service] != nil { return true }
        guard let want = pcName?.lowercased(), !want.isEmpty else { return false }
        let names = [ad[CBAdvertisementDataLocalNameKey] as? String, p.name].compactMap { $0?.lowercased() }
        return names.contains(want)
    }

    private func connect(_ p: CBPeripheral, _ m: CBCentralManager) {
        m.stopScan()
        peripheral = p
        p.delegate = self
        // first a plain connection to learn the PC's name, then the real one with the options
        if askOnly {
            phase = .pairing
            log("connect \(tag(p)) plain, to ask where setup is")
            m.connect(p)
        } else if !checked.contains(p.identifier) {
            // the code is checked before anything that pairs or prompts
            phase = .checking
            log("connect \(tag(p)) plain, to check the code")
            status("Found \(pcLabel)")
            m.connect(p)
        } else if named.contains(p.identifier) || (p.name.map { !$0.isEmpty } ?? false) {
            phase = .pairing
            log("connect \(tag(p)) with bridging and ANCS (name \(p.name == nil ? "unknown" : "known"))")
            status("Connecting to \(pcLabel)")
            m.connect(p, options: Self.options)
        } else {
            phase = .naming
            log("connect \(tag(p)) plain, for its name")
            status("Found \(pcLabel)")
            m.connect(p)
        }
        // a connect that never completes (the PC moved to a new address) starts the search again
        let id = p.identifier
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self, self.running, let q = self.peripheral, q.identifier == id, q.state == .connecting else { return }
            self.log("connect \(self.tag(q)) timed out")
            self.peripheral = nil
            self.phase = .idle
            m.cancelPeripheralConnection(q)
            self.begin(m)
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) { begin(central) }

    #if !os(macOS)
    func centralManager(_ central: CBCentralManager, didUpdateANCSAuthorizationFor p: CBPeripheral) {
        log("ancs authorization \(tag(p)): \(p.ancsAuthorized)")
        onANCS?(p.ancsAuthorized)
    }
    #endif

    func centralManager(_ central: CBCentralManager, didDiscover p: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard running, !refused.contains(p.identifier), peripheral == nil || peripheral?.state == .disconnected,
              matches(p, advertisementData) else { return }
        log("found \(tag(p)) rssi \(RSSI), keys \(advertisementData.keys.sorted().joined(separator: ","))")
        connect(p, central)
    }

    func centralManager(_ central: CBCentralManager, didConnect p: CBPeripheral) {
        log("connected \(tag(p)) (\(phase == .naming || phase == .checking || askOnly ? "plain" : "with options"))")
        if phase == .checking {
            tokenSent = false
            p.discoverServices([Self.service])
            return
        }
        if phase == .naming {
            if let n = p.name, !n.isEmpty { nameKnown(p) } else {
                // iOS reads the GAP Device Name on its own; give it a moment
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                    guard let self, self.phase == .naming, self.peripheral?.identifier == p.identifier else { return }
                    self.log("no name from \(self.tag(p)) after 4 s")
                    self.nameKnown(p)
                }
            }
            return
        }
        status("Connected to \(pcLabel)")
        tokenSent = false
        p.discoverServices([Self.service])
    }

    func peripheralDidUpdateName(_ p: CBPeripheral) {
        log("name of \(tag(p)) \(p.name == nil ? "cleared" : "learned")")
        if phase == .naming, p.identifier == peripheral?.identifier { nameKnown(p) }
    }

    /// The plain connection did its job: reconnect with the options.
    private func nameKnown(_ p: CBPeripheral) {
        named.insert(p.identifier)
        phase = .idle
        manager?.cancelPeripheralConnection(p)
    }

    /// The phone still holds a bond this PC forgot: only the phone can drop it.
    private func staleBond(_ error: Error?) -> Bool {
        if let e = error as? CBError, e.code == .peerRemovedPairingInformation || e.code == .encryptionTimedOut { return true }
        if let e = error as? CBATTError, e.code == .insufficientEncryption || e.code == .insufficientAuthentication { return true }
        return false
    }

    /// `error` is one `staleBond` accepts. Only iOS's own verdict (the PC no longer has the keys)
    /// goes to the screen and the PC: a refused ATT access may also be a declined prompt.
    private func forgetHint(_ error: Error?) {
        status("Forget \(pcLabel) on this iPhone: Settings > Bluetooth > (i) > Forget This Device, then scan the code again.")
        if let e = error as? CBError, e.code == .peerRemovedPairingInformation { onStaleBond?() }
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        log("connect failed \(tag(p)): \(error.map { String(describing: $0) } ?? "no error")")
        if staleBond(error) { forgetHint(error) }
        peripheral = nil
        phase = .idle
        begin(central)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        guard p.identifier == peripheral?.identifier else { return }
        log("disconnected \(tag(p)): \(error.map { String(describing: $0) } ?? "no error")")
        logTarget = nil
        messageTarget = nil
        inbox = Data()
        // the name step ends on purpose: straight back to the same PC with the options
        if named.contains(p.identifier), !paired, running, !refused.contains(p.identifier), phase == .idle, error == nil {
            connect(p, central)
            return
        }
        if staleBond(error) { forgetHint(error) }
        peripheral = nil
        phase = .idle
        if running && !refused.contains(p.identifier) { begin(central) }
    }

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard let s = p.services?.first(where: { $0.uuid == Self.service }) else {
            log("no setup service on \(tag(p)): \(error.map { String(describing: $0) } ?? "\(p.services?.count ?? 0) services")")
            if staleBond(error) { forgetHint(error) }
            return
        }
        p.discoverCharacteristics([Self.tokenChar, Self.infoChar, Self.statusChar, Self.logChar, Self.messageChar], for: s)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let chars = service.characteristics ?? []
        if phase == .checking {
            // only the check: no subscription (the PC starts no run), no pairing
            guard let c = chars.first(where: { $0.uuid == Self.tokenChar }), let t = token, !tokenSent, p.state == .connected else {
                log("check: no token characteristic: \(error.map { String(describing: $0) } ?? "\(chars.count) found")")
                return
            }
            tokenSent = true
            log("checking the code")
            p.writeValue(Data(("?" + t).utf8), for: c, type: .withResponse)
            return
        }
        if let st = chars.first(where: { $0.uuid == Self.statusChar }) { p.setNotifyValue(true, for: st) }
        if let lc = chars.first(where: { $0.uuid == Self.logChar }) {
            logTarget = (p, lc)
            // what happened before this connection, for the PC's log
            for line in SetupLog.take().suffix(60) { p.writeValue(Data(line.utf8.prefix(180)), for: lc, type: .withoutResponse) }
        }
        if let mc = chars.first(where: { $0.uuid == Self.messageChar }) {
            messageTarget = (p, mc)
            inbox = Data()
            p.setNotifyValue(true, for: mc)
        } else if askOnly {
            // another 0xFFF0 device, or a PC from before the message characteristic
            log("no message characteristic on \(tag(p))")
            refused.insert(p.identifier)
            manager?.cancelPeripheralConnection(p)
            return
        }
        if askOnly { return }
        guard let c = chars.first(where: { $0.uuid == Self.tokenChar }), let t = token else {
            log("no token characteristic: \(error.map { String(describing: $0) } ?? "\(chars.count) found")")
            return
        }
        guard !tokenSent, p.state == .connected else {
            log("services rediscovered; token already sent")
            return
        }
        tokenSent = true
        log("writing the token")
        p.writeValue(Data(t.utf8), for: c, type: .withResponse)
    }

    func peripheral(_ p: CBPeripheral, didWriteValueFor c: CBCharacteristic, error: Error?) {
        guard c.uuid == Self.tokenChar else { return }
        let checking = phase == .checking
        log("\(checking ? "code check" : "token write"): \(error.map { String(describing: $0) } ?? "accepted")")
        if checking, error == nil {
            // this PC shows the code: now the connection with the options (pairing, prompts)
            checked.insert(p.identifier)
            named.insert(p.identifier)
            phase = .idle
            manager?.cancelPeripheralConnection(p)
            return
        }
        if checking, let e = error as NSError?, e.domain != CBATTErrorDomain || e.code != Self.wrongToken {
            // no answer either way: try again on the next connection
            phase = .idle
            manager?.cancelPeripheralConnection(p)
            return
        }
        if let e = error as NSError?, e.domain == CBATTErrorDomain, e.code == Self.wrongToken {
            refused.insert(p.identifier)
            manager?.cancelPeripheralConnection(p)
            // another PC's screen (another name): keep looking for the right one
            if let want = pcName?.lowercased(), !want.isEmpty, let theirs = p.name?.lowercased(), !theirs.isEmpty, theirs != want {
                status("That PC shows another code. Looking for \(pcLabel)")
                peripheral = nil
                phase = .idle
                if let m = manager { begin(m) }
                return
            }
            // the PC this code is for shows a newer one: retrying this code never works
            log("the PC refused this code")
            onWrongCode?()
            return
        }
        if error != nil {
            if staleBond(error) { forgetHint(error) }
            return
        }
        status("Pairing with \(pcLabel). Tap Pair when the iPhone asks.")
        // the PC starts the pairing on the token; give its request a moment to lead
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, let s = p.services?.first(where: { $0.uuid == Self.service }),
                  let info = s.characteristics?.first(where: { $0.uuid == Self.infoChar }), p.state == .connected else { return }
            p.readValue(for: info)
        }
    }

    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?) {
        guard c.uuid == Self.messageChar else { return }
        if let e = error {
            log("message subscribe: \(String(describing: e))")
        } else if c.isNotifying {
            log("message channel open")
            onListening?()
        }
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        if c.uuid == Self.messageChar {
            guard error == nil, let v = c.value else { return }
            inbox.append(v)
            while let nl = inbox.firstIndex(of: 0x0A) {
                let line = inbox.subdata(in: inbox.startIndex..<nl)
                inbox.removeSubrange(inbox.startIndex...nl)
                if !line.isEmpty { onLine?(line) }
            }
            if inbox.count > 65_536 { inbox = Data() }
            return
        }
        guard c.uuid == Self.infoChar else { return }
        log("encrypted read: \(error.map { String(describing: $0) } ?? "ok, paired")")
        if error == nil {
            paired = true
            // the Bluetooth link rides this bond from now on, connecting to this PC
            DataLink.shared.rememberPC(p.identifier)
            status("Paired with \(pcLabel)")
            onBonded?()
            onPaired?()
        } else if staleBond(error) {
            forgetHint(error)
            if oneShot { onFailed?("This iPhone still holds an old pairing with the computer. Forget it in Settings, Bluetooth, then try again.") }
        } else if oneShot {
            onFailed?("The pairing was not approved on the iPhone")
        } else {
            status("Pairing did not finish. Tap Pair when the iPhone asks.")
            // ask again: the read starts the pairing when the PC's request is gone
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                // look the characteristic up again: a rediscovery replaces the old object
                guard let self, self.running, !self.paired, p.state == .connected,
                      let fresh = p.services?.first(where: { $0.uuid == Self.service })?.characteristics?.first(where: { $0.uuid == Self.infoChar }) else { return }
                p.readValue(for: fresh)
            }
        }
    }
}

/// A Bluetooth manager made for one Pair Bluetooth request, with the power alert on: iOS shows
/// its "Turn On Bluetooth" alert (with a Settings button) when Bluetooth is off. Reports every
/// state change on the main queue until stopped.
final class PowerWatch: NSObject, CBCentralManagerDelegate {
    private var manager: CBCentralManager?
    var onState: ((CBManagerState) -> Void)?

    func start() {
        manager?.delegate = nil
        manager = CBCentralManager(delegate: self, queue: nil, options: [CBCentralManagerOptionShowPowerAlertKey: true])
    }

    func stop() {
        manager?.delegate = nil
        manager = nil
        onState = nil
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central === manager else { return }
        onState?(central.state)
    }
}

/// Connects to the PC's keyboard and mouse (the HID server it advertises) from the app, so the
/// user never opens Settings. iOS keeps a bonded HID peripheral for itself once it is connected.
final class HIDLink: NSObject, CBCentralManagerDelegate {
    private static let hidService = CBUUID(string: "1812")
    private var manager: CBCentralManager?
    private var name: String?
    private var peripheral: CBPeripheral?
    private var wanted = false

    func connect(name: String?) {
        self.name = name
        wanted = true
        SetupLog.add("hid: connect asked (name \(name == nil ? "none" : "given"))")
        if let m = manager { start(m) } else { manager = CBCentralManager(delegate: self, queue: nil, options: [CBCentralManagerOptionShowPowerAlertKey: false]) }
        // give up scanning after a minute; the PC says what to do then
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
            self?.wanted = false
            self?.manager?.stopScan()
        }
    }

    private func start(_ m: CBCentralManager) {
        guard wanted, m.state == .poweredOn else { return }
        // already connected for the system: keep it
        let connected = m.retrieveConnectedPeripherals(withServices: [Self.hidService, PairCentral.service])
        SetupLog.add("hid: \(connected.count) connected with HID or setup service")
        // the PC this setup paired with is the one connected with the setup service
        if let p = connected.first(where: matches) ?? connected.first {
            peripheral = p
            m.connect(p)
            return
        }
        m.scanForPeripherals(withServices: [Self.hidService])
    }

    private func matches(_ p: CBPeripheral) -> Bool {
        guard let n = name, !n.isEmpty else { return true }
        return p.name == n
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) { start(central) }

    func centralManager(_ central: CBCentralManager, didDiscover p: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let adName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        guard matches(p) || (name != nil && adName == name) else { return }
        SetupLog.add("hid: found the keyboard service")
        central.stopScan()
        peripheral = p
        central.connect(p)
    }

    func centralManager(_ central: CBCentralManager, didConnect p: CBPeripheral) {
        SetupLog.add("hid: connected")
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        SetupLog.add("hid: connect failed: \(error.map { String(describing: $0) } ?? "no error")")
        if wanted { central.scanForPeripherals(withServices: [Self.hidService]) }
    }
}

/// The setup screen: the PC's checklist as the PC streams it (`Progress::shown()`), the same
/// rows, order, marks and state words as the desktop's (`Pairing.tsx`), sized for the phone.
struct SetupView: View {
    let setup: Setup
    /// The scanner opened by hand while a code is in hand (a stale pairing says to scan again).
    @State private var scanOpen = false

    /// The in-app scanner: on by default while setup waits for a code, never in wired mode.
    private var showScanner: Bool { !setup.wired && (!setup.hasCode || scanOpen) }

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                VStack(spacing: 10) {
                    Image(systemName: "display")
                        .font(.system(size: 56))
                        .foregroundStyle(SetupColors.tether)
                        .accessibilityHidden(true)
                    Text(setup.pcName.map { L("setup.screen.titleWithName", ["name": $0]) } ?? L("setup.screen.title"))
                        .font(.title.bold())
                        .multilineTextAlignment(.center)
                    Text(L("setup.screen.keepOpen"))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.top, 40)

                if let m = setup.message {
                    Text(m)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                }

                if setup.wired {
                    VStack(spacing: 10) {
                        Text(setup.cableUp ? L("setup.screen.wiredCableUp") : L("setup.screen.wiredPlugIn"))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button(L("setup.screen.useBluetooth")) { setup.useWired(false) }
                            .buttonStyle(.bordered)
                    }
                } else {
                    if setup.message == nil && setup.steps.isEmpty && !setup.hasCode {
                        // nothing kept and nothing from the PC yet: what a first run asks for
                        Text(L("setup.screen.pointAtCode", ["name": setup.pcName ?? L("setup.yourComputer")]))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    if showScanner {
                        QRScanner { _ in scanOpen = false }
                    } else if setup.message != nil || setup.staleBond {
                        Button(L("setup.screen.scanCode")) { scanOpen = true }
                            .buttonStyle(.bordered)
                    }
                    Button(L("setup.screen.useWired")) { setup.useWired(true) }
                        .buttonStyle(.bordered)
                }

                if setup.needsSettings && !setup.wired {
                    Button(L("setup.screen.openSettings")) { SystemSettings.open() }
                        .buttonStyle(.borderedProminent)
                }

                if !setup.steps.isEmpty {
                    StepList(steps: setup.steps)
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 32)
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
        }
        .sheet(isPresented: Binding(get: { setup.grantOff != nil }, set: { if !$0 { setup.grantOff = nil } })) {
            GrantOffSheet(kind: setup.grantOff ?? "contacts", pcName: setup.pcName ?? L("setup.yourPC"),
                          skip: { setup.skipGrant() })
        }
    }
}

/// The PC's file access step: how to grant each drive in the folder picker, Choose drives, the
/// locations granted so far, then Done (the count goes to the PC) or Skip.
struct FileAccessView: View {
    let setup: Setup

    private var pcName: String { setup.pcName ?? L("setup.yourPC") }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(spacing: 10) {
                    Image(systemName: "externaldrive")
                        .font(.system(size: 56))
                        .foregroundStyle(SetupColors.tether)
                        .accessibilityHidden(true)
                    Text(L("fileAccess.title"))
                        .font(.title.bold())
                    Text(L("fileAccess.intro", ["name": pcName]))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 32)

                steps

                Text(L("fileAccess.server"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Button(action: { setup.chooseDrives() }) {
                    Text(L("fileAccess.choose")).frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)

                ForEach(setup.fileFailed, id: \.self) { name in
                    Text(L("fileAccess.failed", ["name": name]))
                        .font(.callout)
                        .foregroundStyle(.red)
                }

                granted

                VStack(spacing: 10) {
                    Button(action: { setup.endFileAccess(skipped: false) }) {
                        Text(L("common.done")).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .disabled(setup.fileLocations.isEmpty)
                    Button(L("fileAccess.skip")) { setup.endFileAccess(skipped: true) }
                        .buttonStyle(.borderless)
                        .font(.subheadline)
                        .foregroundStyle(SetupColors.brandInk)
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 32)
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
        }
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
    }

    /// The picker steps, numbered, in the setup screen's card.
    private var steps: some View {
        let lines = [L("fileAccess.steps.choose"), L("fileAccess.steps.browse"), L("fileAccess.steps.drive"),
                     L("fileAccess.steps.open"), L("fileAccess.steps.repeat")]
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(lines.enumerated()), id: \.offset) { i, line in
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text("\(i + 1)")
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .foregroundStyle(SetupColors.brandInk)
                        .frame(width: 22)
                    Text(line)
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
        }
        .padding(.vertical, 4)
        .background(SetupColors.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    /// The locations granted so far, saved ones included.
    private var granted: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("fileAccess.granted"))
                .font(.headline)
            if setup.fileLocations.isEmpty {
                Text(L("fileAccess.none"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(setup.fileLocations.enumerated()), id: \.offset) { _, name in
                        Label(name, systemImage: "folder")
                            .font(.subheadline)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.vertical, 4)
                .background(SetupColors.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }
    }
}

/// The desktop setup screen's colors (`ui/base.css`), light and dark.
enum SetupColors {
    private static func dynamic(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(UIColor { t in
            let v = t.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                           blue: CGFloat(v & 0xFF) / 255, alpha: 1)
        })
    }

    static let muted = dynamic(0x59606A, 0x9AA2AC)
    static let lineStrong = dynamic(0xC3C9D1, 0x454B53)
    static let tether = dynamic(0x3A7BD5, 0x3A7BD5)
    static let brandFill = dynamic(0x2F6BC2, 0x2C62AD)
    static let brandInk = dynamic(0x2B64B8, 0x7EAEEC)
    static let onFill = Color.white
    static let surface = Color(uiColor: .secondarySystemGroupedBackground)
    static let line = Color(uiColor: .separator)
}

/// The desktop's step list (`pair-steps`): one rounded card, a hairline between rows.
private struct StepList: View {
    let steps: [SetupStep]
    @Environment(\.displayScale) private var scale

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(steps.enumerated()), id: \.element.id) { i, step in
                if i > 0 && !step.sub { SetupColors.line.frame(height: 1 / scale) }
                StepRow(step: step)
            }
        }
        .padding(.vertical, 4)
        .background(SetupColors.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(SetupColors.line, lineWidth: 1 / scale))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L("setup.screen.stepsLabel"))
    }
}

/// A grant iOS keeps off until the user allows it in Bluetooth settings. Over the setup screen,
/// and over any screen while the PC's Pair Bluetooth runs (RootView).
struct GrantOffSheet: View {
    let kind: String
    let pcName: String
    let skip: () -> Void

    private var notifications: Bool { kind == "notifications" }
    /// The sheet is as tall as its content (measured), not half the screen.
    @State private var height: CGFloat = 420

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(notifications ? L("grants.notifications.title") : L("grants.contacts.title"))
                .font(.title2.bold())
            Text(notifications
                 ? L("grants.notifications.message", ["name": pcName])
                 : L("grants.contacts.message", ["name": pcName]))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 6) {
                Text(L("grants.step1"))
                Text(L("grants.step2"))
                Text(L("grants.step3", ["name": pcName]))
                Text(notifications ? L("grants.notifications.step4") : L("grants.contacts.step4"))
            }
            .font(.callout)
            Text(L("grants.comeBack"))
                .font(.footnote)
                .foregroundStyle(.secondary)
            Button(action: skip) {
                Text(L("grants.continueWithout")).frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 24)
        .padding(.top, 28)
        .padding(.bottom, 16)
        .frame(maxWidth: 560, alignment: .leading)
        .background(
            GeometryReader { g in
                Color.clear
                    .onAppear { height = g.size.height }
                    .onChange(of: g.size.height) { _, h in height = h }
            }
        )
        .presentationDetents([.height(height)])
        .presentationDragIndicator(.visible)
    }
}

/// The PC's Repair Bluetooth: how to forget the PC in Settings first (no button opens Settings:
/// the user goes there), Done to go on, then the pairing's rows until the PC's run ends.
struct RepairSheet: View {
    let setup: Setup

    private var pcName: String { setup.pcName ?? L("setup.yourPC") }

    /// How long the pairing may take to start before the hint shows (the PC's own is the same).
    private static let hintAfter: TimeInterval = 20

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                VStack(spacing: 10) {
                    Image(systemName: "antenna.radiowaves.left.and.right")
                        .font(.system(size: 56))
                        .foregroundStyle(SetupColors.tether)
                        .accessibilityHidden(true)
                    Text(L("repair.title", ["name": pcName]))
                        .font(.title.bold())
                        .multilineTextAlignment(.center)
                    Text(setup.repair == .forget
                         ? L("repair.forgetIntro", ["name": pcName])
                         : L("repair.pairingIntro"))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.top, 40)

                if setup.repair == .forget {
                    forgetSteps
                    VStack(spacing: 10) {
                        Button(action: { setup.repairDone() }) {
                            Text(L("common.done")).frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        Text(L("repair.orContinue", ["name": pcName]))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } else if let grant = setup.grantOff {
                    // contacts sync or notifications off: its steps here, not a second sheet
                    GrantOffSheet(kind: grant, pcName: pcName, skip: { setup.skipGrant() })
                        .background(SetupColors.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                } else {
                    if let note = setup.repairNote {
                        Text(note)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    if setup.repairSteps.isEmpty {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text(L("repair.waitingFor", ["name": pcName]))
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                    } else {
                        StepList(steps: setup.repairSteps)
                    }
                    // the PC's hint, or this side's own when the PC cannot be heard
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        if let h = hint(at: ctx.date) {
                            Label(h, systemImage: "info.circle")
                                .font(.callout)
                                .foregroundStyle(SetupColors.muted)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(16)
                                .background(SetupColors.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                    }
                }
                // always there: the sheet never traps the user (it also closes by itself)
                Button(L("common.close")) { setup.closeRepair("Close tapped") }
                    .buttonStyle(.borderless)
                    .font(.subheadline)
                    .foregroundStyle(SetupColors.brandInk)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 32)
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
        }
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
        .interactiveDismissDisabled()
    }

    /// The forget steps, numbered, in the setup screen's card.
    private var forgetSteps: some View {
        let lines = [L("repair.forgetSteps.openSettings"), L("repair.forgetSteps.tapBluetooth"),
                     L("repair.forgetSteps.tapInfo", ["name": pcName]),
                     L("repair.forgetSteps.tapForget"), L("repair.forgetSteps.comeBack")]
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(lines.enumerated()), id: \.offset) { i, line in
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text("\(i + 1)")
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .foregroundStyle(SetupColors.brandInk)
                        .frame(width: 22)
                    Text(line)
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
        }
        .padding(.vertical, 4)
        .background(SetupColors.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    /// The hint once the pairing has not started 20 s after the sheet moved on to it.
    private func hint(at now: Date) -> String? {
        if let h = setup.repairHint { return h }
        let pairRow = setup.repairSteps.first { $0.id == "pair" }
        let started = pairRow?.state == "done" || (pairRow?.detail ?? "").hasPrefix("Tap Pair")
        guard !started, let since = setup.repairPairingSince, now.timeIntervalSince(since) >= Self.hintAfter else { return nil }
        return L("repair.hint", ["name": pcName])
    }
}

private struct StepRow: View {
    let step: SetupStep

    private var needs: Bool { step.state == "needs" }
    private var quiet: Bool { step.state == "waiting" || step.state == "skipped" || step.sub }

    var body: some View {
        HStack(spacing: 12) {
            StepMark(state: step.state)
                .frame(width: step.sub ? 16 : 22, height: step.sub ? 16 : 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(step.title)
                    .font(step.sub ? .footnote : .subheadline.weight(needs ? .semibold : .regular))
                    .foregroundStyle(quiet ? SetupColors.muted : Color.primary)
                if let d = step.detail, !d.isEmpty {
                    Text(d)
                        .font(.footnote)
                        .foregroundStyle(SetupColors.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            // one line, never squeezed: the title and detail wrap instead
            Text(Self.label(step))
                .font(.footnote.weight(needs ? .semibold : .regular))
                .foregroundStyle(needs ? SetupColors.brandInk : SetupColors.muted)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
        }
        .padding(.leading, step.sub ? 48 : 16)
        .padding(.trailing, 16)
        .padding(.vertical, step.sub ? 4 : 12)
        .frame(minHeight: step.sub ? 0 : 52)
        .accessibilityElement(children: .combine)
    }

    /// The desktop's `stateText`: a step that waits on the PC itself says so instead.
    static func label(_ step: SetupStep) -> String {
        switch step.state {
        case "done": return L("setup.stepState.done")
        case "running": return L("setup.stepState.running")
        case "skipped": return L("setup.stepState.skipped")
        case "needs": return (step.detail ?? "").contains("this PC") ? L("setup.stepState.needsYou") : L("setup.stepState.approveOnIPhone")
        default: return L("setup.stepState.waiting")
        }
    }
}

/// The desktop's `StepMark`: a filled check when done, a blue "!" when it needs the user, a ring
/// spinning while running, a small hollow dot otherwise.
private struct StepMark: View {
    let state: String
    @State private var spin = false

    var body: some View {
        switch state {
        case "done":
            Image(systemName: "checkmark.circle.fill")
                .resizable()
                .symbolRenderingMode(.palette)
                .foregroundStyle(SetupColors.surface, SetupColors.muted)
        case "needs":
            Image(systemName: "exclamationmark.circle.fill")
                .resizable()
                .symbolRenderingMode(.palette)
                .foregroundStyle(SetupColors.onFill, SetupColors.brandFill)
        case "running":
            ProgressView()
                .tint(SetupColors.tether)
        default:
            Circle()
                .strokeBorder(SetupColors.lineStrong, lineWidth: 1.5)
                .frame(width: 9, height: 9)
        }
    }
}
