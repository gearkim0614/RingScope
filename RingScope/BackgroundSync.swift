import BackgroundTasks
import CoreBluetooth
import UIKit
import UserNotifications

// A short-lived debug trace can span a system relaunch, where the original
// launch arguments are absent. No identifiers or readings are included.
enum SyncTrace {
    static func start() {
        #if DEBUG
        if CommandLine.arguments.contains("-checkRing") {
            UserDefaults.standard.set(Date().addingTimeInterval(900), forKey: "traceUntil")
        }
        record("Process launch \(ProcessInfo.processInfo.processIdentifier)")
        #endif
    }
    static func record(_ event: String) {
        #if DEBUG
        guard let end = UserDefaults.standard.object(forKey: "traceUntil") as? Date, end > Date() else { return }
        let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("sync-trace.txt")
        let previous = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        let line = "\(Date().formatted(date: .omitted, time: .standard)) \(event)\n"
        try? Data((previous.suffix(8000) + line).utf8).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #endif
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        SyncTrace.start()
        if #unavailable(iOS 16) { UITableView.appearance().backgroundColor = .clear }
        UNUserNotificationCenter.current().delegate = BatteryAlerts.shared
        BGTaskScheduler.shared.register(forTaskWithIdentifier: BackgroundSync.identifier, using: .main) { task in
            guard let refresh = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            BackgroundSync.shared.refresh(refresh)
        }
        AccessoryAccess.shared.launch()
        return true
    }
}

// One pending connection to the user's saved peripheral. The OS handles
// waiting. No repeating timers, scanning, registration or settings changes.
final class BackgroundSync {
    static let identifier = "com.parasadhikary.RingScope.refresh"
    static let restorationID = "com.parasadhikary.RingScope.savedRing"
    static let shared = BackgroundSync()
    static var frequentPulse: Bool {
        guard let hardware else { return false }
        return UserDefaults.standard.data(forKey: "frequentPulseRing") == hardware
    }
    static var normalDelay: TimeInterval {
        frequentPulse && !UserDefaults.standard.bool(forKey: "ringBatteryLow") ? 180 : 900
    }
    static var hardware: Data? { UserDefaults.standard.data(forKey: "RingScope.authenticatedHardware") }
    static var allowed: Bool {
        guard let hardware else { return false }
        return UserDefaults.standard.data(forKey: "lockedSyncHardware") == hardware
    }
    static var enabled: Bool { allowed && !UserDefaults.standard.bool(forKey: "pollingPaused") }
    static var lastCheck: Date? { UserDefaults.standard.object(forKey: "lastRingBackgroundCheck") as? Date }

    private var worker: RingLink?
    private var central: CBCentralManager?
    private var refreshTask: BGAppRefreshTask?
    private var timeout: Timer?
    private var inForeground = false
    private var attemptedSoon = false
    #if DEBUG
    private var testSecondRead = false
    #endif
    private var lastStart: Date?
    private var assertion = UIBackgroundTaskIdentifier.invalid
    private let defaults = UserDefaults.standard

    var cursor: UInt32 { UInt32(clamping: defaults.integer(forKey: "ringDeferredTick")) }

    func remember(_ tick: UInt32) { defaults.set(Int(tick), forKey: "ringDeferredTick") }

    func configure(_ on: Bool, id: Data, cursor: UInt32) throws {
        guard id == Self.hardware else { throw RingSessionError.keychain }
        if on { try HistoryInbox(id: id).prepare() }
        try RingKey.allowLockedSync(on, for: id)
        defaults.set(on ? id : nil, forKey: "lockedSyncHardware")
        remember(cursor)
        if !on { foreground() }
    }

    func foreground() {
        SyncTrace.record("Foreground sync")
        inForeground = true
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.identifier)
        stop()
    }

    func background() {
        let leavingForeground = inForeground
        inForeground = false
        guard Self.enabled, worker == nil, AccessoryAccess.shared.canSync else { return }
        scheduleRefresh()
        var delay = Self.normalDelay
        #if DEBUG
        if !attemptedSoon && CommandLine.arguments.contains("-testLocked") &&
            (leavingForeground || CommandLine.arguments.contains("-backgroundProbe")) {
            attemptedSoon = true
            testSecondRead = CommandLine.arguments.contains("-twoChecks")
            delay = 35
        }
        #endif
        arm(after: delay)
    }

    // The restoration ID identifies a single live central. Recreating it from
    // a callback on the old instance can cause iOS to reject the new one.
    func manager(for worker: RingLink) -> CBCentralManager {
        if let central {
            central.delegate = worker
            return central
        }
        let new = CBCentralManager(delegate: worker, queue: .main, options: [
            CBCentralManagerOptionRestoreIdentifierKey: Self.restorationID,
            CBCentralManagerOptionShowPowerAlertKey: false
        ])
        central = new
        return new
    }

    private func arm(after delay: TimeInterval) {
        guard !inForeground, worker == nil, Self.enabled, let id = Self.hardware,
              AccessoryAccess.shared.canSync else { return }
        let link = RingLink()
        worker = link
        link.startBackground(id: id, delay: delay, cursor: cursor) { [weak self, weak link] ok, connected in
            guard let self, let link, self.worker === link else { return }
            self.worker = nil
            SyncTrace.record("Background read \(ok ? "finished" : "stopped")")
            if ok { self.defaults.set(Date(), forKey: "lastRingBackgroundCheck") }
            self.finishTask(ok)
            // A powered-off adapter or a missing peripheral must never spin.
            if connected && !self.inForeground && Self.enabled {
                var delay = ok ? Self.normalDelay : 2 * Self.normalDelay
                // Aim for three minutes between connection starts, including
                // the time the previous live request spent measuring.
                if ok, delay == 180, let lastStart = self.lastStart {
                    delay -= min(27, max(0,Date().timeIntervalSince(lastStart)))
                }
                #if DEBUG
                if self.testSecondRead && ok { self.testSecondRead = false; delay = 35 }
                #endif
                self.arm(after: delay)
            }
            self.endAssertion()
        }
    }

    func connected() {
        lastStart = Date()
        guard assertion == .invalid else { return }
        assertion = UIApplication.shared.beginBackgroundTask(withName: "Read stored ring events") { [weak self] in
            self?.stop()
        }
        timeout?.invalidate()
        timeout = Timer.scheduledTimer(withTimeInterval: 27, repeats: false) { [weak self] _ in self?.stop() }
    }

    private func endAssertion() {
        timeout?.invalidate()
        timeout = nil
        if assertion != .invalid { UIApplication.shared.endBackgroundTask(assertion); assertion = .invalid }
    }

    private func scheduleRefresh() {
        guard Self.enabled, !inForeground else { return }
        let request = BGAppRefreshTaskRequest(identifier: Self.identifier)
        request.earliestBeginDate = Date().addingTimeInterval(900)
        do {
            try BGTaskScheduler.shared.submit(request)
            defaults.set(true, forKey: "ringRefreshScheduled")
        } catch {
            defaults.set(false, forKey: "ringRefreshScheduled")
            SyncTrace.record("Refresh scheduling failed")
        }
    }

    func refresh(_ task: BGAppRefreshTask) {
        guard Self.enabled, !inForeground, UIApplication.shared.applicationState == .background else {
            task.setTaskCompleted(success: false)
            return
        }
        scheduleRefresh()
        if let last = lastStart ?? Self.lastCheck, Date().timeIntervalSince(last) < 600 {
            task.setTaskCompleted(success: true)
            return
        }
        stop()
        refreshTask = task
        task.expirationHandler = { [weak self] in DispatchQueue.main.async { self?.stop() } }
        timeout = Timer.scheduledTimer(withTimeInterval: 20, repeats: false) { [weak self] _ in self?.stop() }
        arm(after: 0)
        if worker == nil { finishTask(false) }
    }

    private func finishTask(_ success: Bool) {
        refreshTask?.setTaskCompleted(success: success)
        refreshTask = nil
    }

    private func stop() {
        let previous = worker
        worker = nil
        previous?.cancel()
        finishTask(false)
        endAssertion()
    }
}
