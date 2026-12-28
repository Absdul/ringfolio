import CoreBluetooth
import UIKit

/// When the next automatic sync should happen. Pure, so the timing can be tested.
enum SyncSchedule {
    static let usual: TimeInterval = 15 * 60
    static let longest: TimeInterval = 2 * 3600

    /// Backs off after failures, and when the ring is low so syncing does not drain it.
    static func delay(failures: Int, battery: Int?) -> TimeInterval {
        let backoff = usual * pow(2, Double(min(max(failures, 0), 3)))
        return min(longest, max(backoff, (battery ?? 100) <= 15 ? 3600 : 0))
    }
}

/// Keeps a standing request with iOS to connect to the paired ring. iOS remembers it while
/// the app is suspended, and relaunches the app for it if the system ended the app. It does
/// not survive the person swiping the app away, or Bluetooth being off.
@MainActor
final class BackgroundSync: NSObject {
    static let shared = BackgroundSync()
    private static let restoreID = "io.github.ringfolio.ring"
    private var central: CBCentralManager?
    private var ring: CBPeripheral?
    private var running = false
    private var failures = 0

    /// Must run during launch: iOS hands restored connections to whoever recreates the
    /// same central then. Does nothing until a ring is paired.
    func startIfPaired() {
        guard central == nil, Keychain.loadKey() != nil, RingSync.savedPeripheralID != nil else { return }
        BluetoothProbe.shared.disarm()
        central = CBCentralManager(delegate: self, queue: .main,
                                   options: [CBCentralManagerOptionRestoreIdentifierKey: Self.restoreID])
    }

    /// Taken up again by `startIfPaired` after the next successful sync or launch.
    func letGo() {
        if let ring { central?.cancelPeripheralConnection(ring) }
        ring = nil
        central = nil
    }

    /// Ask iOS to wake the app when the ring is reachable, no sooner than `delay`.
    private func arm(after delay: TimeInterval) {
        guard let central, central.state == .poweredOn, let id = RingSync.savedPeripheralID,
              let known = central.retrievePeripherals(withIdentifiers: [id]).first else { return }
        ring = known
        central.connect(known, options: delay > 0 ? [CBConnectPeripheralOptionStartDelayKey: NSNumber(value: Int(delay))] : nil)
    }

    /// One complete pass: ring to database to Apple Health. Returns whether the ring answered.
    @discardableResult
    func run(_ trigger: String) async -> Bool {
        guard !running else { return false }
        running = true
        defer { running = false }
        let task = UIApplication.shared.beginBackgroundTask(withName: "ring-sync") {
            Task { @MainActor in RingSync.shared.pause() }
        }
        defer { UIApplication.shared.endBackgroundTask(task) }
        let due = RingSync.shared.lastSuccessfulSyncAt.map { Date().timeIntervalSince($0) >= SyncSchedule.usual - 60 } ?? true
        var reached = false
        if due || RingSync.shared.hasIncompleteSync {
            dlog("background", "sync trigger=\(trigger)")
            reached = await RingSync.shared.syncInBackground() != nil
            failures = reached ? 0 : failures + 1
        }
        // Also retries an export that an earlier pass could not finish.
        await HealthExport.shared.export()
        if reached { Backup.daily() }
        if let ring { central?.cancelPeripheralConnection(ring) }
        arm(after: SyncSchedule.delay(failures: failures, battery: SummaryCache.battery))
        return reached
    }
}

extension BackgroundSync: @preconcurrency CBCentralManagerDelegate {
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        ring = (dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral])?.first
        dlog("background", "relaunched by iOS for Bluetooth")
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central.state == .poweredOn else { return }
        if ring?.state == .connected { Task { await run("restored") } } else { arm(after: 0) }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Task { await run("ring nearby") }
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        failures += 1
        arm(after: SyncSchedule.delay(failures: failures, battery: nil))
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        // `run` arms the next connection itself once it is finished.
        if !running { arm(after: SyncSchedule.usual) }
    }
}
