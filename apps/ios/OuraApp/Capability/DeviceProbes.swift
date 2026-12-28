import CoreBluetooth
import CoreMotion
import Foundation
import UIKit

/// Locks are the normal state for a background sync. After the test is armed and the phone
/// is locked, this tries the key, the database and Apple Health for as long as iOS allows.
@MainActor
final class LockedProbe {
    static let shared = LockedProbe()
    private static let pendingKey = "capability.locked.pending"
    private var task: UIBackgroundTaskIdentifier = .invalid
    private let id = "30-locked", title = "Works while locked"

    func arm() {
        guard task == .invalid else { return }
        ProbeLog.shared.set(id, title, .waiting, "Lock the phone now and wait 40 seconds, then unlock and reopen.")
        task = UIApplication.shared.beginBackgroundTask(withName: "locked-probe") { [weak self] in
            Task { @MainActor in self?.finish("iOS ended the background time before the phone was fully locked. Lock sooner and try again.", .fail) }
        }
        Task {
            // Protected files close about ten seconds after locking; only a write after that counts.
            for _ in 0..<50 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard task != .invalid else { return }
                if !UIApplication.shared.isProtectedDataAvailable { await attempt(); return }
            }
            finish("The phone never reported being locked. It needs a passcode; try again.", .fail)
        }
    }

    private func attempt() async {
        let key = PersistenceProbe.readKeychain() != nil
        let database = PersistenceProbe.writeDatabase("locked", "\(Date().timeIntervalSince1970)")
        let health = await HealthProbe().saveLocked()
        ProbeLog.shared.event("locked test: key=\(key) database=\(database) health=\(health ?? "saved")", locked: true)
        if health == nil { UserDefaults.standard.set(true, forKey: Self.pendingKey) }
        let ok = key && database && health == nil
        finish("Key \(key ? "readable" : "NOT readable"), database \(database ? "writable" : "NOT writable"), Health \(health ?? "accepted the entry")."
               + (ok ? " Confirming after unlock." : ""), ok ? .waiting : .fail)
    }

    /// HealthKit queues locked writes, so success is only known once it can be read back.
    func confirmIfNeeded() async {
        guard UserDefaults.standard.bool(forKey: Self.pendingKey), UIApplication.shared.isProtectedDataAvailable else { return }
        UserDefaults.standard.removeObject(forKey: Self.pendingKey)
        let ok = await HealthProbe().confirmAndRemoveLocked()
        ProbeLog.shared.set(id, title, ok ? .pass : .fail,
                            ok ? "Key, database and Apple Health all worked while locked."
                               : "The entry written while locked did not appear in Health.")
    }

    private func finish(_ detail: String, _ state: ProbeResult.State) {
        guard task != .invalid else { return }
        ProbeLog.shared.set(id, title, state, detail)
        UIApplication.shared.endBackgroundTask(task)
        task = .invalid
    }
}

/// Looks for the ring and tests whether iOS wakes this app when the ring reconnects.
/// Sends nothing: no pairing, no key, no commands, no characteristic reads.
final class BluetoothProbe: NSObject, CBCentralManagerDelegate {
    static let shared = BluetoothProbe()
    private var checkingLink = false
    private var chooseAgain = false
    private static let restoreID = "io.github.ringfolio.probe"
    /// A ring found by scanning is not usable once the picker is required, so it has its own key.
    private static let peripheralKey = RingPicker.isRequired ? "capability.ble.picked" : "capability.ble.peripheral"
    private static let armedKey = "capability.ble.wake"
    private var central: CBCentralManager?
    private var target: CBPeripheral?
    private var wantsScan = false
    private var connectedAt: Date?
    private var armed: Bool {
        get { UserDefaults.standard.bool(forKey: Self.armedKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.armedKey) }
    }

    /// Called at every launch: restoration only works if the same central is recreated then.
    func resumeAtLaunch() {
        guard armed else { return }
        guard UserDefaults.standard.string(forKey: Self.peripheralKey) != nil else { armed = false; return }
        start()
    }

    private func start() {
        if central == nil {
            central = CBCentralManager(delegate: self, queue: .main,
                                       options: [CBCentralManagerOptionRestoreIdentifierKey: Self.restoreID])
        } else { act() }
    }

    func scan() {
        guard !RingPicker.isRequired else { pick(); return }
        wantsScan = true
        ProbeLog.shared.set("40-ble", "Finds your ring", .waiting, "Looking… keep the ring close, ideally on its charger.")
        start()
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
            guard let self, self.wantsScan else { return }
            self.wantsScan = false
            self.central?.stopScan()
            ProbeLog.shared.set("40-ble", "Finds your ring", .fail,
                                "Not seen in 30 seconds. Put the ring on its charger beside the phone and try again.")
        }
    }

    /// Being chosen is not proof that the app can use the ring, so connect once and let go.
    @MainActor private func checkLink() {
        checkingLink = true
        ProbeLog.shared.set("45-link", "Connects to the chosen ring", .waiting, "Connecting… keep the ring close.")
        RingPicker.flow.say(.working, (RingPicker.flow.status?.text ?? "") + " Checking that it connects, up to 60 seconds…")
        start()
        Task { @MainActor [weak self] in
            for _ in 0..<120 {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self else { return }
                if !self.checkingLink {
                    let ok = ProbeLog.shared.results["45-link"]?.state == .pass
                    RingPicker.flow.say(ok ? .done : .failed, ok ? "Connected to your ring." : "The connection check was stopped.")
                    return
                }
            }
            guard let self else { return }
            self.disarm()
            // Next time, choose again rather than reuse a ring that never answered.
            self.chooseAgain = true
            ProbeLog.shared.set("45-link", "Connects to the chosen ring", .fail, "No connection within 60 seconds.")
            RingPicker.flow.say(.failed, "The ring was chosen but didn’t connect within 60 seconds. Tap Find my ring to choose it again.")
        }
    }

    func letGo() {
        disarm()
        central = nil
    }

    /// iOS 18 and later: the ring is found by Apple's picker, which refuses to open while
    /// the app already holds a Bluetooth manager.
    private func pick() {
        letGo()
        ProbeLog.shared.set("40-ble", "Finds your ring", .waiting, "Opening Apple’s picker. Keep the ring on its charger.")
        Task { @MainActor in
            do {
                let id = try await RingPicker.choose(replacing: self.chooseAgain)
                self.chooseAgain = false
                UserDefaults.standard.set(id.uuidString, forKey: Self.peripheralKey)
                ProbeLog.shared.set("40-ble", "Finds your ring", .pass, "Chosen in Apple’s picker. Nothing was sent to it.")
                self.checkLink()
            } catch {
                ProbeLog.shared.set("40-ble", "Finds your ring", .fail, error.localizedDescription)
            }
        }
    }

    /// After a swipe-away only a relaunch by iOS counts, never the person opening the app.
    func armRelaunch() {
        armWake()
        guard armed else { return }
        ProbeLog.shared.set("43-relaunch", "Restarts after a swipe-away", .waiting,
                            "Take the ring out of range, swipe the app away, wait 2 minutes, then bring the ring back. Wait 2 more minutes before opening the app.")
    }

    func armWake() {
        guard UserDefaults.standard.string(forKey: Self.peripheralKey) != nil else {
            return ProbeLog.shared.set("41-wake", "Wakes for your ring", .fail, "Find the ring first.")
        }
        armed = true
        ProbeLog.shared.set("41-wake", "Wakes for your ring", .waiting,
                            "Leave the app without swiping it away. Move the ring out of range for a few minutes, then bring it back.")
        start()
    }

    func disarm() {
        armed = false
        checkingLink = false
        if let target { central?.cancelPeripheralConnection(target) }
        target = nil
    }

    private func act() {
        guard let central, central.state == .poweredOn else { return }
        if wantsScan {
            // The Oura app may already hold the link, in which case the ring does not advertise.
            if let held = central.retrieveConnectedPeripherals(withServices: [RingUUID.service]).first {
                return found(held, "Already connected to this iPhone (by the Oura app).")
            }
            central.scanForPeripherals(withServices: [RingUUID.service], options: nil)
        }
        if armed || checkingLink, target == nil,
           let id = UserDefaults.standard.string(forKey: Self.peripheralKey).flatMap(UUID.init(uuidString:)),
           let known = central.retrievePeripherals(withIdentifiers: [id]).first {
            target = known
            central.connect(known, options: nil)
        }
    }

    private func found(_ p: CBPeripheral, _ detail: String) {
        wantsScan = false
        central?.stopScan()
        UserDefaults.standard.set(p.identifier.uuidString, forKey: Self.peripheralKey)
        ProbeLog.shared.set("40-ble", "Finds your ring", .pass, detail)
    }

    private func note(_ text: String) {
        ProbeLog.shared.event(text, locked: !UIApplication.shared.isProtectedDataAvailable)
    }

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        target = (dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral])?.first
        note("Bluetooth state restored")
        // iOS also restores state when the person opens the app, so wait to see whether it
        // comes to the front.
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard UIApplication.shared.applicationState == .background else { return }
            self?.note("iOS started the app for the ring")
            guard ProbeLog.shared.results["43-relaunch"]?.state == .waiting else { return }
            ProbeLog.shared.set("43-relaunch", "Restarts after a swipe-away", .pass, "iOS started the app again when the ring returned.")
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            if armed || checkingLink, let target, target.state != .connected { central.connect(target, options: nil) }
            act()
        case .unauthorized:
            ProbeLog.shared.set("40-ble", "Finds your ring", .fail, "Bluetooth permission is off for this app.")
        case .poweredOff:
            // iOS says this for a moment after its ring picker, so only believe it if it lasts.
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                guard let self, self.central === central, central.state == .poweredOff else { return }
                if self.wantsScan { ProbeLog.shared.set("40-ble", "Finds your ring", .fail, "Bluetooth is off.") }
                if self.checkingLink { ProbeLog.shared.set("45-link", "Connects to the chosen ring", .waiting, "Bluetooth is off. Turn it on.") }
                self.note("Bluetooth is off")
            }
        default: break
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover p: CBPeripheral,
                        advertisementData: [String: Any], rssi: NSNumber) {
        guard wantsScan else { return }
        found(p, "Seen nearby, signal \(rssi) dBm.")
    }

    func centralManager(_ central: CBCentralManager, didConnect p: CBPeripheral) {
        let state = UIApplication.shared.applicationState
        connectedAt = Date()
        if checkingLink {
            checkingLink = false
            ProbeLog.shared.set("45-link", "Connects to the chosen ring", .pass, "Connected, then let go. Nothing was sent to it.")
            if !armed { disarm() }
        }
        note("ring connected, app \(state == .active ? "open" : "in background")")
        if state != .active {
            ProbeLog.shared.set("41-wake", "Wakes for your ring", .pass, "iOS ran the app in the background when the ring connected.")
        }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        note("ring disconnected")
        // The request stays pending until the ring returns; iOS keeps it across suspension.
        if armed { central.connect(p, options: nil) }
    }
}

/// Optional phone motion history.
enum MotionProbe {
    private static let manager = CMMotionActivityManager()
    static func run() {
        let log = ProbeLog.shared
        guard CMMotionActivityManager.isActivityAvailable() else {
            return log.set("50-motion", "iPhone motion history (optional)", .info, "Not available on this iPhone.")
        }
        manager.queryActivityStarting(from: Date().addingTimeInterval(-7 * 86_400), to: Date(), to: .main) { list, error in
            if let list, !list.isEmpty {
                log.set("50-motion", "iPhone motion history (optional)", .pass, "Readable, \(list.count) entries from the past week.")
            } else {
                log.set("50-motion", "iPhone motion history (optional)", .info,
                        error == nil ? "No history yet." : "Not allowed or empty. Workouts will use ring data only.")
            }
        }
    }
}
