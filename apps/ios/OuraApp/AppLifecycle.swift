import BackgroundTasks
import UIKit

/// Launch-time wiring that must exist before iOS delivers a background event.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return true }
        Backup.beforeUpgrade()
        BackgroundRefresh.register()
        BackgroundRefresh.schedule()
        PersistenceProbe.runAtLaunch()
        BluetoothProbe.shared.resumeAtLaunch()
        BackgroundSync.shared.startIfPaired()
        return true
    }
}

/// Periodic wake-ups from iOS. They are a safety net: the Bluetooth reconnect is the main
/// trigger, and iOS alone decides when (or whether) these run.
enum BackgroundRefresh {
    static let refreshID = "io.github.ringfolio.refresh"
    static let processingID = "io.github.ringfolio.processing"

    static func register() {
        for id in [refreshID, processingID] {
            BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: .main) { task in MainActor.assumeIsolated { handle(task) } }
        }
    }

    /// Requests are one-shot, so this runs at launch, on backgrounding and in every handler.
    static func schedule() {
        let refresh = BGAppRefreshTaskRequest(identifier: refreshID)
        refresh.earliestBeginDate = Date().addingTimeInterval(15 * 60)
        let processing = BGProcessingTaskRequest(identifier: processingID)
        processing.earliestBeginDate = Date().addingTimeInterval(60 * 60)
        for request in [refresh, processing] {
            do { try BGTaskScheduler.shared.submit(request) }
            catch { ProbeLog.shared.set("42-refresh", "iOS background refresh", .fail, "Could not schedule: \(error.localizedDescription)") }
        }
    }

    @MainActor private static func handle(_ task: BGTask) {
        schedule()
        ProbeLog.shared.event("background \(task.identifier == refreshID ? "refresh" : "processing") ran",
                              locked: !UIApplication.shared.isProtectedDataAvailable)
        ProbeLog.shared.set("42-refresh", "iOS background refresh", .pass, "iOS has woken the app on its own schedule.")
        guard Keychain.loadKey() != nil else { return task.setTaskCompleted(success: true) }
        // iOS allows exactly one completion call, whichever of the two paths gets there.
        var finished = false
        let work = Task { @MainActor in
            let ok = await BackgroundSync.shared.run("scheduled")
            if !finished { finished = true; task.setTaskCompleted(success: ok) }
        }
        task.expirationHandler = {
            Task { @MainActor in
                RingSync.shared.pause()
                work.cancel()
                if !finished { finished = true; task.setTaskCompleted(success: false) }
            }
        }
    }
}
