import CoreBluetooth
import Foundation
import Combine
import UIKit

// CoreBluetooth dispatches all callbacks to the main queue.
final class RingLink: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    enum Phase: Equatable {
        case idle, permission, scanning, choosing, connecting, inspecting, reading, history, pulse, offerSetup, authorizing, done, failed
        var busy: Bool {
            switch self {
            case .idle, .done, .failed: return false
            default: return true
            }
        }
        var title: String {
            switch self {
            case .idle: return "Find your ring"
            case .permission: return "Bluetooth access"
            case .scanning: return "Looking for a ring"
            case .choosing: return "Choose your ring"
            case .connecting: return "Connecting"
            case .inspecting: return "Checking services"
            case .reading: return "Reading your ring"
            case .history: return "Reading ring history"
            case .pulse: return "Measuring heart rate"
            case .offerSetup: return "Set up this ring?"
            case .authorizing: return "Checking local key"
            case .done: return "Synced"
            case .failed: return "Sync interrupted"
            }
        }
    }

    struct Candidate: Identifiable {
        let ring: CBPeripheral
        let rssi: Int?
        var id: UUID { ring.identifier }
        var name: String {
            // Older rings can advertise a unique serial number in their name.
            let name = ring.name ?? ""
            return ["Oura Ring 4", "Oura Ring 5", "Oura Ring Gen3"].first { name.hasPrefix($0) } ?? "Oura Ring"
        }
        var signal: String { rssi.map { "\($0) dBm" } ?? "Connected to iOS" }
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var candidates = [Candidate]()
    @Published private(set) var name = "Oura Ring"
    @Published private(set) var signal: Int?
    @Published private(set) var results: [RingQuery: RingResult] = [:]
    @Published private(set) var log = [String]()
    @Published private(set) var issue: String?
    @Published private(set) var checkedAt: Date?
    @Published private(set) var permissionDenied = false
    @Published private(set) var current: RingQuery?
    @Published private(set) var versions: RingVersions?
    @Published private(set) var canVerifySavedKey = false
    private enum Intent { case status, verify, afterReset }
    private var intent: Intent = .status
    private let approvedRing = "RingScope.authenticatedHardware"
    var hasActiveRing: Bool {
        #if DEBUG && targetEnvironment(simulator)
        if CommandLine.arguments.contains("-previewRing") { return true }
        #endif
        return UserDefaults.standard.data(forKey: approvedRing) != nil
    }
    private var verificationTarget: Data?
    var restoring: Bool { intent == .afterReset }
    private var lastCheckedRing: Data?
    private var hasSavedKey = false
    private var page = HistoryPage(start: 0)
    private var pages = 0
    @Published private(set) var historySummary: String?
    @Published private(set) var rawRecords: [SensorRecord] = []
    @Published private(set) var historyCount = 0

    private(set) var archive: RingArchive?
    @Published private(set) var totalRecords = 0
    @Published private(set) var overview: [Signal:Trend] = [:]
    @Published private(set) var refinedPreviews: [Signal:Trend] = [:]
    @Published private(set) var revision = 0

    private func updateOverview(_ db: RingArchive) throws {
        let counts = try db.counts()
        totalRecords = counts.values.reduce(0,+)
        let end = Date().addingTimeInterval(1)
        var summary = [Signal:Trend]()
        for signal in [Signal.pulse,.motion,.steps,.exertion,.temperature,.bedtime,.charge,.oxygen,.exercise,.sessions,.optical,.workoutPulse,.nightPulse,.variability,.breathing,.nightMovement,.activity] {
            summary[signal] = try db.trend(signal, horizon: signal == .pulse ? .recent : .day, end: end, compare: false)
        }
        if summary[.pulse]?.points.isEmpty == true {
            summary[.pulse] = try db.trend(.pulse, horizon: .hour, end: end, compare: false)
            if summary[.pulse]?.points.isEmpty == true {
                summary[.pulse] = try db.trend(.pulse, horizon: .day, end: end, compare: false)
            }
        }
        var previews = [Signal:Trend]()
        for (signal, data) in summary where signal != .pulse {
            previews[signal] = try db.refinedPreview(for:data)
        }
        refinedPreviews = previews
        overview = summary
        revision += 1
    }
    private var capabilities = RingCapabilities()
    private var readingCapabilities = false
    private var remaining = [RingFeature]()
    var recordingFeatures: [RingFeature] {
        RingFeature.allCases.filter { !$0.optionalSensor || capabilities.supports($0) }
    }
    private var pendingFeature: RingFeature?
    private var changes = [RingFeature: UInt8]()
    private enum Request { case read, change, verify, workout, oxygenCache }
    private var request: Request = .read
    private var checkedWorkout = false
    @Published private(set) var settingFeedback: String?
    private var feedback = [String]()
    func setRecording(_ feature: RingFeature, enabled: Bool) {
        guard feature.canConfigure, recordingFeatures.contains(feature), isActive, hasActiveRing, !syncing else { return }
        if streaming {
            nextRecording = (feature,enabled)
            stopStreaming()
            return
        }
        changes = [feature: enabled ? 1 : 0]
        start()
    }
    private var tags = [UInt8:Int]()
    private var added = 0
    private var began = Date()
    private var sequence = 0
    private var isActive = false
    private var grace = UIBackgroundTaskIdentifier.invalid
    private var workerDone: ((Bool,Bool) -> Void)?
    private var inBackground: Bool { workerDone != nil }
    private var startDelay: TimeInterval = 0
    private var didReachRing = false
    private var requestedAt = Date()
    private var usingFallback = false
    private var workerCursor: UInt32 = 0
    private var workerStart: UInt32 = 0
    private var workerPages = 0
    private var restoredRing: CBPeripheral?
    private var caughtUp = false
    private var verifyRecent = false
    @Published private(set) var lockedSync = BackgroundSync.allowed
    @Published private(set) var lastBackground = BackgroundSync.lastCheck
    @Published private(set) var syncFeedback: String?
    private var importedPages = 0
    private var importedRecords = 0
    private var oldCursor: UInt32?
    private var lateRecords = 0
    @Published private(set) var frequentPulse = BackgroundSync.frequentPulse

    func setFrequentPulse(_ on: Bool) {
        guard let id = BackgroundSync.hardware else { return }
        UserDefaults.standard.set(on ? id : nil, forKey: "frequentPulseRing")
        frequentPulse = BackgroundSync.frequentPulse
        if !on { stopStreaming() }
        else if automatic && isActive && !phase.busy { nextSync = nil; poll() }
    }

    func setLockedSync(_ on: Bool) {
        guard isActive, let archive, UIApplication.shared.isProtectedDataAvailable else {
            syncFeedback = "Unlock the iPhone to change this setting."
            return
        }
        do {
            try BackgroundSync.shared.configure(on, id: archive.id, cursor: archive.state().cursor)
            lockedSync = BackgroundSync.allowed
            lastBackground = BackgroundSync.lastCheck
            syncFeedback = on ? "Locked-phone sync enabled." : "The key now requires an unlocked iPhone."
        } catch { syncFeedback = "Couldn’t update key access. Your previous setting is unchanged." }
    }

    func startBackground(id: Data, delay: TimeInterval, cursor: UInt32,
                         completion: @escaping (Bool,Bool) -> Void) {
        workerDone = completion
        startDelay = delay
        workerCursor = cursor
        workerStart = cursor
        start(.verify, target: id)
    }

    private func closeForegroundStore() {
        guard !isActive, !inBackground else { return }
        if let archive, let tick = try? archive.state().cursor { BackgroundSync.shared.remember(tick) }
        archive = nil
        if automatic && lockedSync { BackgroundSync.shared.background() }
        endGrace()
    }

    private func endGrace() {
        if grace != .invalid { UIApplication.shared.endBackgroundTask(grace); grace = .invalid }
    }

    private func syncHistory() {
        guard let cursor = try? archive?.state().cursor else { return finish("Couldn’t open saved history.") }
        oldCursor = cursor
        latestEvent = cursor
        // A sensor can flush an earlier tick after newer diagnostic events.
        // Revisit a bounded interval. SQLite de-duplicates overlap.
        var overlap: UInt32 = verifyRecent ? 3000 : 1200
        #if DEBUG
        if sequence == 1 && CommandLine.arguments.contains("-recheckHistory") { overlap = cursor }
        #endif
        verifyRecent = false
        fetchHistory(start: cursor > overlap ? cursor-overlap : 0)
    }

    private func queuePage() throws {
        guard let id = verificationTarget, id == fingerprint, BackgroundSync.enabled else {
            return finish("Background access is unavailable.")
        }
        if try HistoryInbox(id: id).enqueue(page, battery: workerPages == 0 ? freshBattery : nil) != nil {
            workerPages += 1
            if let tick = page.lastTick {
                workerCursor = max(workerCursor, tick)
                BackgroundSync.shared.remember(workerCursor)
            }
        }
        if let next = page.resume, pages < 16, Date().timeIntervalSince(began) < 7 {
            return fetchHistory(start: next)
        }
        if page.resume == nil && startPulseIfNeeded() { return }
        note("Background pages saved · \(workerPages)")
        SyncTrace.record("Saved \(workerPages) pages, battery read \(freshBattery != nil)")
        #if DEBUG
        if CommandLine.arguments.contains("-checkRing") {
            let file = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("last-background.txt")
            try? log.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
        }
        #endif
        finish()
    }

    private var burst: LivePulse?
    @Published private(set) var livePulse = PulsePreview()
    private var checkpointing = false
    private enum MonitorCheck { case battery, workout }
    private var monitorCheck: MonitorCheck?
    private var lastPowerCheck = Date.distantPast
    private var endStream = false
    private var resumeStream = false
    private var nextRecording: (RingFeature,Bool)?
    private var streamStopRequested: Bool {
        endStream || !isActive || !automatic || !frequentPulse
    }
    var streaming: Bool { burst?.sustained == true && !endStream }
    var syncing: Bool { phase.busy && !streaming }
    // Normal UI actions should not have to wait for a minute-long measurement.
    func refreshOrCancel() {
        if streaming { stopStreaming() }
        else if phase.busy { cancel() }
        else { start() }
    }
    private func stopStreaming() {
        guard burst?.sustained == true else { return }
        endStream = true
        livePulse = PulsePreview()
        if burst?.stage == .collecting && !checkpointing && monitorCheck == nil {
            burst?.expire()
            advanceBurst()
        }
    }
    #if DEBUG
    private var acceptedRates: [Int] = []
    private var nativeRates: [Int] = []
    #endif
    private var pulseStart = Date()
    private var pulseBaseline: UInt32 = 0
    private var attemptedPulse = false
    private var latestBeat: UInt32?
    private var latestEvent: UInt32 = 0

    private func startPulseIfNeeded() -> Bool {
        guard !attemptedPulse, authenticated, fingerprint == BackgroundSync.hardware,
              changes.isEmpty, marker == nil, isActive || inBackground,
              BackgroundSync.frequentPulse, automatic, (freshBattery ?? 0) > 20,
              !inBackground || Date().timeIntervalSince(began) < 5 else { return false }
        if inBackground, let latestBeat, latestEvent >= latestBeat, latestEvent - latestBeat < 450,
           latestBeat > workerStart { return false }
        attemptedPulse = true
        current = nil
        pulseStart = Date()
        lastPowerCheck = pulseStart
        pulseBaseline = latestEvent
        burst = LivePulse(sustained: !inBackground)
        phase = .pulse
        advanceBurst()
        return true
    }

    private func advanceBurst() {
        deadline?.invalidate()
        monitorCheck = nil
        if burst?.sustained == true, streamStopRequested,
           let stage = burst?.stage, [.enable,.subscribe,.collecting].contains(stage) {
            burst?.expire()
        }
        guard let burst, let selected, let tx, selected.state == .connected else { return finish() }
        if burst.stage == .done {
            self.burst = nil
            livePulse = PulsePreview()
            resumeStream = burst.sustained && burst.restored && burst.refusal == nil
            #if DEBUG
            acceptedRates = burst.samples.compactMap(HeartRate.fromInterval)
            #endif
            note("Live HR · \(burst.frames) replies · \(burst.accepted) accepted · automatic restored \(burst.restored)")
            SyncTrace.record("Pulse · \(burst.frames) replies, \(burst.accepted) accepted, restored \(burst.restored)")
            if let refusal = burst.refusal { note("Live request declined · \(refusal)") }
            if burst.changed && !burst.restored {
                // Give a failed confirmation one last best-effort release.
                selected.writeValue(LivePulse.release, for: tx, type: .withResponse)
                selected.writeValue(LivePulse.automatic, for: tx, type: .withResponse)
            }
            // The Ring 4 writes real 0x80 events while live. Read those back
            // with their own timestamps and quality flags. Never plot the
            // cached feature value or fill an empty interval by interpolation.
            let cursor = inBackground ? workerCursor : latestEvent
            phase = .history
            deadline = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: false) { [weak self] _ in
                self?.fetchHistory(start: cursor > 450 ? cursor-450 : 0)
            }
            return
        }
        if let command = burst.command {
            selected.writeValue(command, for: tx, type: .withResponse)
        }
        if burst.stage == .collecting, burst.sustained {
            // The live request can lapse after ~20 seconds. Refresh the
            // subscription before that, with a history checkpoint each time.
            // The ring stays connected while the chart catches up.
            deadline = Timer.scheduledTimer(withTimeInterval: 13, repeats: false) { [weak self] _ in
                guard let self, self.burst?.stage == .collecting else { return }
                if self.streamStopRequested || self.burst?.shouldRestart(started:self.pulseStart, now:Date()) == true {
                    self.burst?.expire()
                    self.advanceBurst()
                    return
                }
                self.checkpointing = true
                self.pages = 0
                let overlap: UInt32 = Date().timeIntervalSince(self.lastPowerCheck) >= 52 ? 1200 : 300
                self.fetchHistory(start: self.latestEvent > overlap ? self.latestEvent - overlap : 0)
            }
            return
        }
        let limit: TimeInterval = burst.stage == .collecting ?
            min(20, max(1, 22 - Date().timeIntervalSince(began))) : 1.5
        deadline = Timer.scheduledTimer(withTimeInterval: limit, repeats: false) { [weak self] _ in
            guard let self, self.burst != nil else { return }
            self.burst?.expire()
            self.advanceBurst()
        }
    }

    // Check power and exercise HR without interrupting a good optical signal.
    // Serialize the reads with history. Pushes can arrive during either query.
    private func monitor(_ check: MonitorCheck) {
        guard let selected, let tx, selected.state == .connected else { return finish("Connection closed.") }
        monitorCheck = check
        deadline?.invalidate()
        let command = check == .battery ? RingQuery.battery.request : Data([47,2,0x24,3])
        selected.writeValue(command, for:tx, type:.withResponse)
        deadline = Timer.scheduledTimer(withTimeInterval:2, repeats:false) { [weak self] _ in
            guard let self, self.monitorCheck == check else { return }
            if check == .battery || self.streamStopRequested { self.burst?.expire() }
            else { self.burst?.renew() }
            self.advanceBurst()
        }
    }

    private func receiveMonitor(_ check: MonitorCheck, data: Data) {
        switch check {
        case .battery:
            guard let response = RingQuery.battery.parse(data) else { return }
            guard case let .battery(level) = response, let fingerprint, let archive else {
                burst?.expire()
                return advanceBurst()
            }
            results[.battery] = response
            savedBattery = level
            UserDefaults.standard.set(level <= 20, forKey:"ringBatteryLow")
            BatteryAlerts.shared.observe(level, ring:fingerprint)
            lastPowerCheck = Date()
            do { try archive.markSynced(at:lastPowerCheck, battery:level) }
            catch { return finish("Couldn’t save the battery reading.") }
            checkedAt = lastPowerCheck
            note("Live power check · \(level)% · \(burst?.accepted ?? 0) accepted")
            if level <= 20 || streamStopRequested {
                burst?.expire()
                return advanceBurst()
            }
            if let mode = modes[.workout], (1...3).contains(mode) { return monitor(.workout) }
        case .workout:
            guard data.count >= 5, data.first == 47, data.dropFirst(2).starts(with: [0x25,3]) else { return }
            if let bpm = RingFeature.workoutRate(data), !saveReading(.workout, data:data, bpm:bpm) { return }
        }
        if streamStopRequested { burst?.expire() } else { burst?.renew() }
        advanceBurst()
    }

    private func receiveBurst(_ data: Data) {
        guard var live = burst else { return }
        let before = live.stage
        let count = live.accepted
        live.receive(data)
        if !inBackground, live.accepted > count, let interval = live.samples.last,
           let date = live.lastBeat { livePulse.add(interval, at: date) }
        burst = live
        #if DEBUG
        if let status = live.lastStatus, let state = live.lastState, before != .collecting || live.frames % 10 == 1 {
            note("Pulse \(before) · status \(status), state \(state) · \(live.accepted) accepted")
        }
        #endif
        if before != live.stage { advanceBurst() }
    }

    #if DEBUG
    private func reportCoverage(_ store: RingArchive) {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "-auditPulseUntil"), i+1 < args.count,
           let reference = Double(args[i+1]), let epoch = store.epoch,
           let events = try? store.records(in: DateInterval(start: Date(timeIntervalSince1970: reference-3600),
                                                           end: Date(timeIntervalSince1970: reference))) {
            let study = Coverage(records: events)
            func stamp(_ tick: UInt32) -> String {
                Date(timeIntervalSince1970: epoch + Double(tick)/10).formatted(date: .omitted, time: .standard)
            }
            for gap in study.gaps {
                note("Pulse gap \(stamp(gap.start)) – \(stamp(gap.end)) · \(gap.duration) · \(gap.rejected) rejected · \(gap.unsupported) undecoded · \(gap.other) other · \(gap.motion) motion")
            }
            if let last = study.lastPulse { note("Last usable pulse · \(stamp(last))") }
        }
        if let i = args.firstIndex(of: "-auditWindow"), args.count > i+2,
           let from = Double(args[i+1]), let to = Double(args[i+2]), to > from + 10,
           let data = try? store.records(in: DateInterval(start: Date(timeIntervalSince1970: from+5),
                                                         end: Date(timeIntervalSince1970: to-5))) {
            let audit = Coverage(records:data)
            note("Closed interval · \(Int(to-from))s · \(audit.records) records · \(audit.motion) motion · \(audit.gaitParts) gait parts · \(audit.temperatures) temperature · \(audit.heartPackets) pulse packets · \(audit.validBeats) usable heart samples")
        }
    }
    #endif
    private var savedBattery: Int?
    private var peripheralID: UUID? {
        if !inBackground, let id = AccessoryAccess.shared.peripheral { return id }
        guard hasActiveRing, let text = UserDefaults.standard.string(forKey: "knownPeripheral") else { return nil }
        return UUID(uuidString: text)
    }
    @Published private(set) var modes = [RingFeature:UInt8]()
    @Published private(set) var heartReadings = [HeartReading]()
    @Published private(set) var nextSync: Date?
    @Published private(set) var activities = [ActivityLog]()
    private enum Marker { case begin(Metric), end }
    private var marker: Marker?
    var activeSession: ActivityLog? { activities.first(where: { $0.end == nil }) }

    func tagActivity(_ kind: Metric) {
        guard kind.activityName != nil, !syncing, hasActiveRing, isActive else { return }
        if let activeSession {
            guard activeSession.kind == kind else { return }
            marker = .end
        } else {
            marker = .begin(kind)
        }
        if streaming { stopStreaming() } else { start() }
    }

    private func applyMarker(_ db: RingArchive, at date: Date) throws {
        guard let marker else { return }
        switch marker {
        case .begin(let kind): try db.startActivity(kind, at: date)
        case .end: try db.endActivity(at: date)
        }
        activities = try db.activities()
    }

    @Published var automatic = !UserDefaults.standard.bool(forKey: "pollingPaused") {
        didSet {
            UserDefaults.standard.set(!automatic, forKey: "pollingPaused")
            nextSync = nil
            if automatic { poll() } else { stopStreaming() }
        }
    }
    private var freshBattery: Int? {
        if case let .battery(level) = results[.battery] { return level }
        return nil
    }
    var battery: Int? { freshBattery ?? savedBattery }

    func activate() {
        guard !isActive else { return }
        isActive = true
        BackgroundSync.shared.foreground()
        endGrace()
        lockedSync = BackgroundSync.allowed
        lastBackground = BackgroundSync.lastCheck
        verifyRecent = true
        #if DEBUG && targetEnvironment(simulator)
        if CommandLine.arguments.contains("-previewRing") {
            phase = .done
            checkedAt = Date()
            historySummary = "Simulator preview"
            savedBattery = 85
            totalRecords = 164
            let end = Date()
            modes = Dictionary(uniqueKeysWithValues:RingFeature.allCases.map { ($0,UInt8(1)) })
            for channel in Signal.allCases {
                if CommandLine.arguments.contains("-previewEmpty") && [.bedtime,.oxygen,.optical].contains(channel) {
                    overview[channel] = Trend(signal: channel,horizon:.day,end:end,points:[],previous:nil)
                    continue
                }
                let horizon: Horizon = channel == .pulse ? .recent : .day
                let short = CommandLine.arguments.contains("-previewShort")
                let dayBins = CommandLine.arguments.contains("-previewFullDay") ? horizon.bins : 20
                let length = channel == .pulse ? 30 : (short ? (channel == .exertion ? 1 : 8) : dayBins)
                var points = [Bucket]()
                for i in 0..<length where i != 9 && i != 10 {
                    let t = end.addingTimeInterval((Double(i-length)+0.5)*horizon.interval)
                    let base: Double = channel == .pulse ? 76 : (channel == .temperature ? 32 : 18)
                    let h = sin(Double(i)*0.42)*6 + cos(Double(i)*1.4)*3 + (i == 17 ? 5 : 0)
                    var v = base + h
                    switch channel {
                    case .oxygen: v = min(99.0,96.5+h/5)
                    case .nightPulse: v = 58 + h
                    case .workoutPulse: v = 126 + h
                    case .optical: if ![1,4,7].contains(i) { continue }; v = 1
                    case .bedtime: if i != 1 { continue }; v = 436
                    case .temperature: v = 32+h/10
                    case .exertion: v = 96+h*10
                    case .charge: v = 85 + Double(length-1-i)/Double(length)*10
                    case .steps: v = max(0,h * 55).rounded()
                    default: break
                    }
                    let spread = channel.isTotal ? 0 : (channel == .oxygen ? 0.8 : 2)
                    points.append(Bucket(date:t,value:v,low:v-spread,high:v+spread,count:channel.isTotal ? 1 : 4))
                }
                overview[channel] = Trend(signal: channel,horizon: horizon,end:end,points: points,previous:nil)
            }
            revision += 1
            nextSync = Date().addingTimeInterval(60)
            isActive = false
            return
        }
        #endif
        if let id = UserDefaults.standard.data(forKey: approvedRing), !loadArchive(for: id) {
            issue = "Unlock this iPhone to view your history."
        }
        poll()
    }

    func deactivate() {
        guard isActive else { return }
        isActive = false
        nextSync = nil
        if phase.busy, authenticated, phase == .history || phase == .pulse, marker == nil, changes.isEmpty {
            grace = UIApplication.shared.beginBackgroundTask(withName: "Finish ring history") { [weak self] in
                self?.cancel()
            }
            if grace != .invalid {
                stopStreaming()
                return
            }
        }
        if phase.busy { cancel() } else { closeForegroundStore() }
    }

    func poll() {
        if livePulse.observed != nil { livePulse.expire(at: Date()) }
        guard automatic, isActive, hasActiveRing, AccessoryAccess.shared.canSync,
              !phase.busy, !permissionDenied else { return }
        if let nextSync, nextSync > Date() { return }
        start()
    }

    private func loadArchive(for id: Data) -> Bool {
        if archive?.id == id { return true }
        do {
            let store = try RingArchive(id)
            let inbox = HistoryInbox(id: id)
            let merged = try inbox.merge(into: store)
            importedPages = merged.pages
            importedRecords = merged.records
            let saved = try store.state()
            BackgroundSync.shared.remember(saved.cursor)
            let rows = try store.records(limit: 1000)
            let samples = try store.readings(limit: 100)
            activities = try store.activities()
            try updateOverview(store)
            archive = store
            checkedAt = saved.date
            savedBattery = saved.battery
            rawRecords = rows
            heartReadings = samples
            return true
        } catch { return false }
    }

    private func saveReading(_ feature: RingFeature, data: Data, bpm: Int) -> Bool {
        let hex = data.dropFirst(7).map { String(format: "%02x", $0) }.joined()
        guard heartReadings.last(where: { $0.feature == feature })?.hex != hex else { return true }
        let sample = HeartReading(observed: Date(), feature: feature, hex: hex, bpm: bpm)
        do {
            guard let archive else { throw RingArchive.Failure.storage }
            try archive.saveReading(sample)
            heartReadings.append(sample)
            if heartReadings.count > 100 { heartReadings.removeFirst() }
            return true
        } catch { finish("Couldn’t save a heart reading."); return false }
    }

    private func readModes() {
        feedback = []
        checkedWorkout = false
        modes = [:]
        capabilities = RingCapabilities()
        readCapabilities()
    }

    private func readCapabilities() {
        guard authenticated, isActive, let selected, let tx else { return finish("Connection closed.") }
        deadline?.invalidate()
        readingCapabilities = true
        selected.writeValue(capabilities.request, for:tx, type:.withResponse)
        deadline = Timer.scheduledTimer(withTimeInterval:2, repeats:false) { [weak self] _ in
            self?.startModeReads()
        }
    }

    private func startModeReads() {
        readingCapabilities = false
        remaining = recordingFeatures
        #if DEBUG
        let features = capabilities.versions.sorted { $0.key < $1.key }.map { "\($0.key)v\($0.value)" }
        note("Capabilities · \(capabilities.page) pages · complete \(capabilities.complete) · " + features.joined(separator:" "))
        note("App preferences · auto \(automatic), locked \(lockedSync), live \(frequentPulse), battery alert \(BatteryAlerts.shared.enabled)")
        #endif
        nextFeature()
    }

    private func nextFeature() {
        deadline?.invalidate()
        pendingFeature = nil
        if remaining.isEmpty {
            if !checkedWorkout, let mode = modes[.workout], (1...3).contains(mode) {
                checkedWorkout = true
                return sendFeature(.workout, action: .workout, packet: Data([0x2f, 2, 0x24, 3]))
            }
            return syncHistory()
        }
        let feature = remaining.removeFirst()
        sendFeature(feature, action: .read, packet: feature.statusRequest)
    }

    private func sendFeature(_ feature: RingFeature, action: Request, packet: Data) {
        guard authenticated, isActive, let selected, let tx else { return finish("Connection closed.") }
        deadline?.invalidate()
        pendingFeature = feature
        request = action
        selected.writeValue(packet, for: tx, type: .withResponse)
        deadline = Timer.scheduledTimer(withTimeInterval: 3, repeats: false) { [weak self] _ in
            guard let self else { return }
            if self.changes[feature] != nil && action != .workout {
                self.feedback.append("\(feature.label) unconfirmed.")
            }
            self.note("\(feature.label) · no response")
            self.nextFeature()
        }
    }

    private func receiveFeature(_ feature: RingFeature, data: Data) {
        switch request {
        case .read, .verify:
            guard let mode = feature.mode(data) else { return }
            modes[feature] = mode
            note("\(feature.label) · mode \(mode)")
            if let target = changes[feature] {
                if request == .read, let packet = feature.change(from: mode, to: target) {
                    return sendFeature(feature, action: .change, packet: packet)
                }
                let state = mode == 1 ? "automatic" : "off"
                feedback.append(mode == target ? "\(feature.label) is \(state)." : "\(feature.label) unchanged.")
            }
            if feature == .oxygen {
                // GetLatest is read-only. No spot measurement is requested.
                #if DEBUG
                note("Oxygen status · \(data[5]) · state \(data[6]) · subscription \(data[7])")
                #endif
                return sendFeature(.oxygen, action:.oxygenCache, packet:Data([47,2,36,4]))
            }
        case .change:
            guard let result = feature.acknowledgement(data) else { return }
            note("\(feature.label) change · status \(result)")
            return sendFeature(feature, action: .verify, packet: feature.statusRequest)
        case .oxygenCache:
            guard data.count >= 5, data.first == 47, data.count == Int(data[1])+2,
                  data.dropFirst(2).starts(with:[37,4]) else { return }
            // A successful response may contain only a status or padding.
            // It must not appear as a current, timestamped SpO2 measurement.
            #if DEBUG
            note("Oxygen cache · result \(data[4]) · \(max(0, data.count-9)) data bytes · populated \(data.dropFirst(9).contains { $0 > 0 && $0 < 255 })")
            #endif
        case .workout:
            guard data.count >= 5, data.first == 47, data.dropFirst(2).starts(with: [0x25,3]) else { return }
            if let bpm = RingFeature.workoutRate(data) {
                note("Workout HR · usable cached value")
                guard saveReading(.workout, data: data, bpm: bpm) else { return }
            } else { note("Workout HR · no cached value") }
        }
        nextFeature()
    }

    private enum AuthStep { case idle, registering, challenge, proving }
    private var step: AuthStep = .idle
    private var fingerprint: Data?
    private var sessionKey: Data?
    @Published private(set) var authenticated = false
    private var manager: CBCentralManager?
    private var selected: CBPeripheral?
    private var tx: CBCharacteristic?
    private var rx: CBCharacteristic?
    private var deadline: Timer?
    @Published private(set) var connectionSeconds = 0
    private var retryCount = 0
    private var retryID: UUID?
    private let service = CBUUID(string: RingID.service)
    private let writeID = CBUUID(string: RingID.request)
    private let notifyID = CBUUID(string: RingID.response)

    var locked: Bool { results.values.contains(.locked) }
    var message: String {
        if let issue { return issue }
        switch phase {
        case .idle: return hasActiveRing ? "Wear your ring near this iPhone." : "Keep the ring on its charger near your iPhone."
        case .permission: return "Allow Bluetooth access to look for your ring."
        case .scanning where hasActiveRing: return "Keep the ring near your iPhone."
        case .scanning:
            return retryCount == 0 ? "Keep your ring nearby and the charger plugged in." : "Rechecking the signal. Lift your ring off the charger and put it back."
        case .choosing: return "Select your ring below to check the connection."
        case .connecting where hasActiveRing: return "Keep your ring nearby while Bluetooth reconnects."
        case .connecting:
            if connectionSeconds < 10 { return "Accept the pairing prompt if it shows your ring." }
            return "Waiting for iOS. Lift the ring off the charger and put it back once. \(max(0, 45 - connectionSeconds))s left."

        case .inspecting: return "Checking the ring’s Bluetooth data channel."
        case .reading: return "Waiting for a reply from your ring."
        case .history: return "Received \(historyCount) events. Keep the phone near the ring."
        case .pulse: return "Listening for heartbeats. The ring may pause during movement."
        case .done where historySummary != nil: return historySummary ?? ""
        case .offerSetup where restoring: return "Only continue after the ring has been factory reset. RingScope will register this iPhone’s saved key with the same ring."
        case .offerSetup: return "Only for a new, unclaimed ring. The key stays on this iPhone. Switching apps later may require a ring reset."
        case .authorizing: return "Keep the ring and phone together. No Oura login is needed."
        case .done where authenticated && !locked: return "This iPhone’s key worked. The Bluetooth check is complete."
        case .done where locked && hasSavedKey: return "Bluetooth worked. These readings require an accepted app key. This check left your saved key alone."
        case .done where locked: return "The ring answered. Locked readings need a separate app key, even after Bluetooth pairing."
        case .done: return "The ring replied. This Bluetooth session has ended."
        case .failed: return "Move the ring closer and try again."
        }
    }

    func verifySavedKey() {
        guard canVerifySavedKey, let id = lastCheckedRing else { return }
        start(.verify, target: id)
    }

    func start() {
        guard AccessoryAccess.shared.canSync else { return AccessoryAccess.shared.select() }
        if let saved = UserDefaults.standard.data(forKey: approvedRing) {
            start(.verify, target: saved)
        } else if phase == .failed, restoring, step == .idle, versions == nil {
            start(.afterReset)
        } else { start(.status) }
    }

    func afterReset() {
        guard let id = lastCheckedRing, !phase.busy else { return }
        start(.afterReset, target: id)
    }

    private func start(_ operation: Intent, target id: Data? = nil) {
        guard !phase.busy, AccessoryAccess.shared.canSync else { return }
        began = Date()
        attemptedPulse = false
        checkpointing = false
        endStream = false
        resumeStream = false
        #if DEBUG
        nativeRates.removeAll()
        acceptedRates.removeAll()
        #endif
        latestBeat = nil
        latestEvent = inBackground ? workerCursor : 0
        nextSync = nil
        intent = operation
        verificationTarget = id
        versions = nil
        lastCheckedRing = nil
        canVerifySavedKey = false
        hasSavedKey = false
        page = HistoryPage(start: 0)
        pages = 0
        historySummary = nil
        historyCount = 0
        results.removeAll()
        authenticated = false
        candidates.removeAll()
        retryCount = 0
        retryID = nil
        log.removeAll()
        issue = nil
        tags.removeAll()
        added = 0
        oldCursor = nil
        lateRecords = 0
        caughtUp = false
        readingCapabilities = false
        pendingFeature = nil
        remaining = []
        signal = nil
        name = "Oura Ring"
        permissionDenied = false
        phase = .permission
        sequence += 1
        note("Bluetooth sync \(sequence) · \(began.formatted(date: .omitted, time: .standard))")
        if !inBackground {
            note("Locked sync · \(lockedSync ? "enabled" : "off") · imported \(importedPages) pages · \(importedRecords) new records")
            #if DEBUG
            if archive != nil {
                let available = overview.values.filter { !$0.points.isEmpty }.map { $0.signal.name }.sorted()
                note("Local charts · \(totalRecords) records · " + available.joined(separator:", "))
            }
            #endif
            importedPages = 0
            importedRecords = 0
        }
        // The foreground central is disposable. Only the saved-ring worker
        // can be restored, never a setup or recording preference operation.
        timeout(90, "Bluetooth access timed out. Try again.")
        if inBackground {
            let central = BackgroundSync.shared.manager(for: self)
            manager = central
            // A reused manager doesn't repeat its initial delegate callback.
            if central.state != .unknown { centralManagerDidUpdateState(central) }
        } else {
            manager = CBCentralManager(delegate: self, queue: .main,
                                       options: [CBCentralManagerOptionShowPowerAlertKey: false])
        }
    }

    private func note(_ text: String) {
        log.append(text)
        if log.count > 150 { log.removeFirst(log.count-150) }
        #if DEBUG
        // For a device test launched from Xcode tools, expose only status text.
        // No identifiers, raw sensor data, or key material are written here.
        if CommandLine.arguments.contains("-checkRing") {
            let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent(inBackground ? "background-status.txt" : "check-status.txt")
            try? log.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        }
        #endif
    }

    private func timeout(_ seconds: Double, _ message: String) {
        deadline?.invalidate()
        deadline = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            self?.finish(message)
        }
    }

    func cancel() {
        guard phase.busy else { return }
        finish("Check cancelled", cancelled: true)
    }

    private func finish(_ error: String? = nil, cancelled: Bool = false) {
        guard phase.busy else { return }
        livePulse = PulsePreview()
        checkpointing = false
        monitorCheck = nil
        if burst?.changed == true, let selected, selected.state == .connected, let tx {
            selected.writeValue(LivePulse.release, for: tx, type: .withResponse)
            selected.writeValue(LivePulse.automatic, for: tx, type: .withResponse)
        }
        burst = nil
        deadline?.invalidate()
        if manager?.isScanning == true { manager?.stopScan() }
        selected?.delegate = nil
        if let selected, let manager, manager.state == .poweredOn {
            manager.cancelPeripheralConnection(selected)
        }
        sessionKey = nil
        if !cancelled, error == nil, hasSavedKey, !authenticated, locked, intent == .status {
            lastCheckedRing = fingerprint
            canVerifySavedKey = fingerprint != nil
        }
        verificationTarget = nil
        fingerprint = nil
        step = .idle
        manager?.delegate = nil
        manager = nil
        selected = nil
        tx = nil
        rx = nil
        current = nil
        candidates.removeAll()
        issue = cancelled ? nil : error
        if cancelled {
            results.removeAll()
            historySummary = nil
            historyCount = 0
            versions = nil
            signal = nil
            name = "Oura Ring"
        }
        marker = nil
        pendingFeature = nil
        if !changes.isEmpty {
            if error != nil || cancelled { feedback.append("Sync again to check the current settings.") }
            settingFeedback = feedback.joined(separator: "  ")
            changes = [:]
        }
        if isActive && automatic && hasActiveRing {
            let restart = !cancelled && error == nil && frequentPulse && (freshBattery ?? 0) > 20 &&
                (resumeStream || (!attemptedPulse && authenticated && caughtUp))
            nextSync = restart ? Date().addingTimeInterval(0.5) :
                max(Date().addingTimeInterval(5), began.addingTimeInterval(60))
        }
        phase = cancelled ? .idle : (error == nil ? .done : .failed)
        note(error ?? "Sync complete. Connection released.")
        if let (feature,on) = nextRecording {
            nextRecording = nil
            if !cancelled && error == nil && isActive {
                return setRecording(feature, enabled:on)
            }
        }
        if let callback = workerDone {
            workerDone = nil
            let respectedDelay = startDelay <= 0 || Date().timeIntervalSince(requestedAt) >= startDelay - 1
            callback(error == nil && !cancelled && authenticated, didReachRing && !usingFallback && respectedDelay)
        } else if !isActive {
            closeForegroundStore()
        } else if automatic && error == nil && !cancelled && authenticated && !caughtUp && pages >= 64 {
            nextSync = Date().addingTimeInterval(2)
        }
    }

    func centralManager(_ central: CBCentralManager, willRestoreState state: [String: Any]) {
        guard central === manager, inBackground, BackgroundSync.enabled else { return }
        let rings = state[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        restoredRing = rings.first { $0.identifier == peripheralID }
        restoredRing?.delegate = self
        SyncTrace.record("Bluetooth state restored, saved ring matched \(restoredRing != nil)")
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central === manager else { return }
        if inBackground { SyncTrace.record("Background Bluetooth state \(central.state.rawValue)") }
        switch central.state {
        case .unauthorized:
            permissionDenied = true
            finish("Allow Bluetooth for RingScope in Settings and try again.")
        case .poweredOff where inBackground && phase == .permission:
            // While accessory permissions load, iOS can briefly report off.
            // Leave the manager registered for the next powered-on callback.
            deadline?.invalidate()
        case .poweredOff where phase == .permission && AccessoryAccess.shared.peripheral != nil:
            // On cold launch, accessory authorization may finish shortly after
            // the first Bluetooth callback. Keep listening for the transition.
            note("Waiting for iOS to restore Bluetooth access")
            timeout(5, "Bluetooth is unavailable. Check Bluetooth in Settings and try again.")
        case .poweredOff: finish("Turn on Bluetooth in Settings and try again.")
        case .unsupported: finish("Use a physical iPhone with Bluetooth Low Energy.")
        case .poweredOn where phase == .permission:
            deadline?.invalidate()
            if inBackground, let ring = restoredRing {
                restoredRing = nil
                guard BackgroundSync.enabled, ring.identifier == peripheralID else { return cancel() }
                selected = ring
                phase = .connecting
                deadline?.invalidate()
                startDelay = 0
                if ring.state == .connected { return centralManager(central, didConnect: ring) }
                if ring.state != .connecting { central.connect(ring) }
                return
            }
            scan(central)
        case .resetting: finish("Bluetooth restarted. Try again.")
        default: break
        }
    }

    private func scan(_ central: CBCentralManager) {
        phase = .scanning
        if inBackground {
            guard BackgroundSync.enabled, let id = peripheralID,
                  let ring = central.retrievePeripherals(withIdentifiers: [id]).first else {
                return finish("Saved ring unavailable.")
            }
            phase = .connecting
            selected = ring
            ring.delegate = self
            deadline?.invalidate()
            requestedAt = Date()
            if startDelay > 0 {
                let delay = NSNumber(value: Int(startDelay))
                central.connect(ring, options: [CBConnectPeripheralOptionStartDelayKey: delay])
                note("Scheduled Bluetooth read · \(delay) seconds")
                SyncTrace.record("Waiting for Bluetooth · \(delay)s")
            } else {
                central.connect(ring)
                note("Background refresh connection")
            }
            return
        }
        if intent == .verify || AccessoryAccess.shared.peripheral != nil, let id = peripheralID,
           let ring = central.retrievePeripherals(withIdentifiers: [id]).first, retryCount == 0 {
            let known = Candidate(ring: ring, rssi: nil)
            candidates = [known]
            note("Reconnecting to the saved ring")
            connect(known)
            return
        }
        candidates = central.retrieveConnectedPeripherals(withServices: [service]).map {
            Candidate(ring: $0, rssi: nil)
        }
        note("Rings connected to iOS • \(candidates.count)")
        if let id = peripheralID, let known = candidates.first(where: { $0.id == id }) {
            connect(known)
            return
        }
        if peripheralID == nil, candidates.count == 1, let ring = candidates.first, retryID == nil || retryID == ring.id {
            connect(ring)
            return
        }
        if !candidates.isEmpty { phase = .choosing }
        central.scanForPeripherals(withServices: nil,
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        timeout(45, "No ring selected. Reseat the ring on the charger next to this iPhone and try again.")
    }

    func centralManager(_ central: CBCentralManager, didDiscover p: CBPeripheral,
                        advertisementData data: [String: Any], rssi: NSNumber) {
        guard central === manager, phase == .scanning || phase == .choosing,
              let services = data[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID],
              services.contains(service),
              (data[CBAdvertisementDataIsConnectable] as? NSNumber)?.boolValue != false,
              rssi.intValue < 0 else { return } // 127 means RSSI unavailable.
        let candidate = Candidate(ring: p, rssi: rssi.intValue)
        if let index = candidates.firstIndex(where: { $0.id == candidate.id }) {
            candidates[index] = candidate
        } else {
            candidates.append(candidate)
            note("Found \(candidate.name) • \(candidate.signal)")
        }
        // Keep scanning while a weak signal is shown. Use the live peripheral
        // as soon as it comes close instead of holding a stale discovery.
        let knownRetry = retryID == candidate.id
        if candidate.id == peripheralID || (peripheralID == nil && candidates.count == 1 &&
            (knownRetry || (retryID == nil && rssi.intValue >= (hasActiveRing ? -99 : -75)))) {
            connect(candidate)
        } else if phase != .choosing {
            phase = .choosing
            note("Waiting for a closer signal or a manual selection")
            timeout(60, "No ring selected. Move the ring closer and retry.")
        }
    }

    func connect(_ candidate: Candidate) {
        guard phase == .choosing || phase == .scanning,
              candidates.contains(where: { $0.id == candidate.id }) else { return }
        manager?.stopScan()
        connectionSeconds = 0
        phase = .connecting
        name = candidate.name
        signal = candidate.rssi
        selected = candidate.ring
        selected?.delegate = self
        note("Connecting to \(name) • \(candidate.signal)")
        manager?.connect(candidate.ring)
        deadline?.invalidate()
        deadline = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] timer in
            guard let self, self.phase == .connecting, let manager = self.manager,
                  let target = self.selected else { return timer.invalidate() }
            self.connectionSeconds += 1
            guard self.connectionSeconds >= 45 else { return }
            timer.invalidate()
            if self.retryCount == 0 {
                self.retryCount += 1
                self.retryID = target.identifier
                self.selected = nil
                target.delegate = nil
                manager.cancelPeripheralConnection(target)
                self.note("Connection timed out. Scanning again.")
                self.scan(manager)
            } else {
                self.finish("Couldn’t connect. Close other ring apps, reseat the ring on its charger and try again.")
            }
        }
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        guard central === manager, p === selected else { return }
        if let error {
            let status = error as NSError
            note("Bluetooth error \(status.code)")
            if inBackground, !usingFallback, startDelay > 0,
               status.domain == CBErrorDomain, status.code == CBError.invalidParameters.rawValue {
                // Fall back once to an ordinary connection. Later attempts come
                // from BGAppRefreshTask rather than reconnecting in a tight loop.
                usingFallback = true
                note("Delayed connection unavailable. Trying a single read.")
                central.connect(p)
                return
            }
            if status.domain == CBErrorDomain && status.code == CBError.peerRemovedPairingInformation.rawValue {
                return finish("The ring cleared its pairing. In Settings → Bluetooth, forget your Oura Ring, then return here and try again.")
            }
        }
        finish("Bluetooth couldn’t connect. Keep the ring on the charger and try again.")
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        guard central === manager, p === selected else { return }
        // The previous worker released its connection just before this
        // worker submitted a delayed reconnect on the same central.
        if inBackground, phase == .connecting, p.state == .connecting || error == nil { return }
        finish("The ring disconnected before the check finished. Try again.")
    }

    func centralManager(_ central: CBCentralManager, didConnect p: CBPeripheral) {
        guard central === manager, p === selected, phase == .connecting else { return }
        if inBackground {
            guard BackgroundSync.enabled, p.identifier == peripheralID else { return cancel() }
            began = Date()
            didReachRing = true
            BackgroundSync.shared.connected()
            SyncTrace.record("Background connected, locked \(!UIApplication.shared.isProtectedDataAvailable)")
            note(UIApplication.shared.isProtectedDataAvailable ? "Background connection" : "Background connection while protected data locked")
        }
        phase = .inspecting
        name = Candidate(ring: p, rssi: signal).name
        note("Bluetooth connected")
        p.readRSSI()
        p.discoverServices([service])
        timeout(40, "Service discovery timed out. Check for a pairing prompt, then try again.")
    }

    func peripheral(_ p: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        if p === selected, error == nil, RSSI.intValue != 127 {
            signal = RSSI.intValue
            note("Connected signal • \(RSSI.intValue) dBm")
        }
    }

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard p === selected else { return }
        guard error == nil, let match = p.services?.first(where: { $0.uuid == service }) else {
            return finish("The Oura Bluetooth service couldn’t be opened.")
        }
        note("Oura service discovered")
        p.discoverCharacteristics([writeID, notifyID], for: match)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        guard p === selected, s.uuid == service else { return }
        tx = s.characteristics?.first { $0.uuid == writeID && $0.properties.contains(.write) }
        rx = s.characteristics?.first { $0.uuid == notifyID && $0.properties.contains(.notify) }
        guard error == nil, let rx, tx != nil else {
            return finish("The ring didn’t offer both request and reply channels.")
        }
        note("Request and reply channels found")
        p.setNotifyValue(true, for: rx)
        timeout(30, "The ring didn’t enable replies. Check Bluetooth pairing.")
    }

    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?) {
        guard p === selected, c === rx else { return }
        guard error == nil, c.isNotifying else {
            return finish("The ring declined notifications. Check Bluetooth pairing and try again.")
        }
        guard phase == .inspecting else { return }
        note("Replies enabled")
        phase = .reading
        queryNext()
    }

    private func queryNext() {
        guard let p = selected, let tx else { return }
        guard let query = RingQuery.allCases.first(where: { results[$0] == nil }) else {
            current = nil
            if authenticated, !locked {
                return readModes()
            }
            if results[.battery] == .locked, results[.heart] == .locked,
               !authenticated, !hasSavedKey, verificationTarget == nil, fingerprint != nil,
               sessionKey == nil, name == "Oura Ring 4" {
                phase = .offerSetup
                note("First-time setup available for an unclaimed ring")
                deadline?.invalidate()
                deadline = Timer.scheduledTimer(withTimeInterval: 90, repeats: false) { [weak self] _ in
                    self?.finish()
                }
            } else { finish() }
            return
        }
        current = query
        p.writeValue(query.request, for: tx, type: .withResponse)
        if inBackground && authenticated && query == .battery {
            deadline?.invalidate()
            deadline = Timer.scheduledTimer(withTimeInterval: 2, repeats: false) { [weak self] _ in
                self?.readBackgroundHistory()
            }
            return
        }
        timeout(10, "No reply for \(query.rawValue.lowercased()). Try again.")
    }

    private func readBackgroundHistory() {
        guard inBackground, authenticated, phase == .reading, current == .battery else { return }
        current = nil
        fetchHistory(start: workerCursor > 600 ? workerCursor-600 : 0)
    }

    func peripheral(_ p: CBPeripheral, didWriteValueFor c: CBCharacteristic, error: Error?) {
        guard p === selected, c === tx else { return }
        if error != nil, readingCapabilities { return startModeReads() }
        if error != nil, burst != nil { checkpointing = false; burst?.expire(); return advanceBurst() }
        if error != nil, inBackground, authenticated, current == .battery { return readBackgroundHistory() }
        if error != nil { finish("The ring declined this request. Check Bluetooth pairing.") }
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        guard p === selected, c === rx else { return }
        if error != nil, inBackground, authenticated, current == .battery { return readBackgroundHistory() }
        guard error == nil, let data = c.value else { return finish("Couldn’t read the ring’s reply.") }
        if burst != nil && data.starts(with:[47]), data.count > 3 && data[2] == 40 {
            return receiveBurst(data)
        }
        if let monitorCheck { return receiveMonitor(monitorCheck,data:data) }
        if checkpointing { return handleHistory(data) }
        if burst != nil { return receiveBurst(data) }
        if data.starts(with: [0x2f]), data.count > 3 && data[2] == 0x28 { return }
        if phase == .history { if !page.complete { handleHistory(data) }; return }
        if readingCapabilities {
            guard data.count >= 3, data.first == 47, data[2] == 2 else { return }
            if capabilities.receive(data) && !capabilities.complete { return readCapabilities() }
            return startModeReads()
        }
        if let pendingFeature { return receiveFeature(pendingFeature, data: data) }
        if phase == .authorizing { return handleAuth(data) }
        guard phase == .reading, let current, let result = current.parse(data) else { return }
        if authenticated, case .heartPayload(let payload) = result {
            if let bpm = HeartRate.cached(payload) {
                note("Daytime HR · usable cached interval")
                guard saveReading(.daytime, data: data, bpm: bpm) else { return }
            } else { note("Daytime HR · no valid cached interval") }
        }
        if inBackground && current == .firmware {
            guard case .firmware = result, RingSession.fingerprint(data) != nil else {
                return finish("Unrecognized device.")
            }
        }
        results[current] = result
        note("\(current.rawValue) • \(result.description)")
        if authenticated, current == .battery {
            if case .battery(let level) = result, let fingerprint {
                UserDefaults.standard.set(level <= 20, forKey: "ringBatteryLow")
                BatteryAlerts.shared.observe(level, ring: fingerprint)
            }
            if inBackground { return readBackgroundHistory() }
        }
        if current == .firmware, case .firmware = result {
            versions = RingVersions(data)
            if let versions {
                note("API \(versions.api) • Bluetooth \(versions.bluetooth) • Bootloader \(versions.bootloader)")
            }
            guard let id = RingSession.fingerprint(data) else {
                note("Unrecognized firmware reply layout. Setup disabled.")
                return queryNext()
            }
            fingerprint = id
            if let target = verificationTarget, target != id {
                return finish("This is a different ring. Your key wasn’t used.")
            }
            do {
                hasSavedKey = try RingKey.contains(id)
                if intent == .afterReset {
                    guard hasSavedKey else { return finish("This device doesn’t match your saved ring. Setup stopped.") }
                    self.current = nil
                    phase = .offerSetup
                    note("Saved ring matched. Ready for setup after reset.")
                    timeout(120, "Setup timed out. Saved key unchanged.")
                    return
                }
                if intent == .verify {
                    guard let key = try RingKey.existing(for: id) else {
                        return finish("The saved key is no longer available.")
                    }
                    sessionKey = key
                    note("Verifying this ring’s saved key")
                    return sendAuth(RingSession.challengeRequest, step: .challenge)
                }
                if hasSavedKey { note("Status check only. Saved key not used.") }
            } catch { return finish("Couldn’t access Keychain. Unlock the iPhone and try again.") }
        }
        queryNext()
    }

    // Read a bounded snapshot only after this ring accepts our saved key.
    // A history request never acknowledges deletion or alters the clock.
    private func fetchHistory(start: UInt32) {
        guard authenticated, let selected, let tx, selected.state == .connected else {
            return finish("History isn’t available on this connection.")
        }
        phase = .history
        pages += 1
        page = HistoryPage(start: start)
        note("Requesting stored events • page \(pages)")
        selected.writeValue(page.request, for: tx, type: .withResponse)
        timeout(20, "The ring didn’t finish the history page. Try again later.")
    }

    private func handleHistory(_ data: Data) {
        guard authenticated else { return }
        do {
            try page.receive(data)
            guard page.complete else { return }
            let previous = latestEvent
            latestEvent = max(latestEvent, page.lastTick ?? 0)
            var freshBeats = 0
            for record in page.records where [0x5d,0x60,0x6a,0x80].contains(record.type) {
                let count = record.heartRates.count
                if count > 0 { latestBeat = max(latestBeat ?? 0,record.ringTicks) }
                if record.ringTicks > previous { freshBeats += count }
            }
            if attemptedPulse {
                note("Heart samples saved by ring · \(freshBeats)")
                if inBackground { SyncTrace.record("Background saved pulse count \(freshBeats)") }
            }
            if inBackground { return try queuePage() }
            historyCount += page.events
            tags.merge(page.tags, uniquingKeysWith: +)
            guard let archive else { return finish("History store unavailable.") }
            let new = try archive.save(page)
            if let oldCursor { lateRecords += new.filter { $0.ringTicks < oldCursor }.count }
            if !new.isEmpty {
                rawRecords.append(contentsOf: new)
                if lateRecords > 0 { rawRecords.sort { $0.ringTicks < $1.ringTicks } }
                if rawRecords.count > 1000 { rawRecords.removeFirst(rawRecords.count - 1000) }
            }
            added += new.count
            #if DEBUG
            if attemptedPulse {
                nativeRates += new.filter { $0.type == 0x80 && $0.ringTicks > pulseBaseline }.flatMap(\.heartRates)
                if nativeRates.count > 256 { nativeRates.removeFirst(nativeRates.count-256) }
            }
            #endif
            if let next = page.resume, pages < 64 { return fetchHistory(start: next) }
            let truncated = page.resume != nil
            if truncated && marker != nil { return finish("More history available. Sync again before marking the activity.") }
            if checkpointing {
                checkpointing = false
                phase = .pulse
                try updateOverview(archive)
                if truncated || streamStopRequested { burst?.expire() }
                else if Date().timeIntervalSince(lastPowerCheck) >= 52 { return monitor(.battery) }
                else { burst?.renew() }
                advanceBurst()
                return
            }
            if !truncated {
                let now = Date()
                try archive.markSynced(at: now, battery: freshBattery)
                try applyMarker(archive, at: now)
                savedBattery = battery
                checkedAt = now
            }
            caughtUp = !truncated
            if let tick = try? archive.state().cursor { BackgroundSync.shared.remember(tick) }
            try updateOverview(archive)
            #if DEBUG
            reportCoverage(archive)
            if let counts = try? archive.counts() {
                let other = [UInt8(0x6e),0x77,0x7b,0x7c,0x8b].reduce(0) { $0 + (counts[$1] ?? 0) }
                note("Chart history · \(counts[0x81] ?? 0) optical packets · \(overview[.optical]?.count ?? 0) recordings · \(overview[.workoutPulse]?.count ?? 0) workout readings in 24h")
                note("Oxygen archive · \(counts[0x6f] ?? 0) sample packets · \(counts[0x70] ?? 0) smoothed · \(other) related · \(overview[.oxygen]?.count ?? 0) chart samples · \(counts[0x76] ?? 0) bedtime records")
            }
            if !acceptedRates.isEmpty {
                var remaining = nativeRates
                for bpm in acceptedRates {
                    if let index = remaining.firstIndex(of:bpm) { remaining.remove(at:index) }
                }
                note("Stream verification · \(nativeRates.count-remaining.count) matches · \(acceptedRates.count) live · \(nativeRates.count) native")
            }
            if let calibration = archive.stepCalibration {
                note("Walk calibration · \(calibration.baseline) baseline · \(calibration.measured) counted")
            }
            #endif
            note("Late packets recovered · \(lateRecords)")
            let counts = tags.keys.sorted().map { String(format: "%02X", $0) + "×" + String(tags[$0] ?? 0) }
            note("Event types · " + counts.joined(separator: " "))
            if totalRecords > 1000 { note("Recent records · last 1000") }
            let grouped = Dictionary(grouping: rawRecords, by: \.category)
            if let trend = overview[.steps], let steps = trend.value {
                note("Estimated steps · \(Int(steps)) in 24 h · \(trend.count) motion windows")
            }
            note("Exercise sensor packets · \(rawRecords.filter { $0.type == 0x73 || $0.type == 0x74 }.count)")
            for category in grouped.keys.sorted() { note("\(category) records • \(grouped[category]!.count)") }
            note("Heart samples · \(overview[.pulse]?.count ?? 0) in current chart")
            if let epoch = archive.epoch, let saved = try? archive.state() {
                let lag = Date().timeIntervalSince1970 - (epoch + Double(saved.cursor)/10)
                note("Estimated clock offset · \(Int(lag)) s at last event")
                let n = overview.values.reduce(0) { $0 + $1.points.count }
                note("Chart bins · \(n)")
            }
            note("Indexed series · " + overview.values.filter { !$0.points.isEmpty }.map { $0.signal.name }.sorted().joined(separator: ", "))
            historySummary = truncated ? "Saved \(added) new records. More history is available." :
                "\(added) new · \(totalRecords) records saved on this iPhone"
            note("Read \(historyCount) events · \(added) new · \(totalRecords) stored" + (truncated ? " • partial" : ""))
            if !truncated && startPulseIfNeeded() { return }
            finish()
        } catch RingArchive.Failure.storage {
            finish("Couldn’t save history. Unlock the iPhone and check available space.")
        } catch HistoryPage.Fault.authenticationRequired {
            finish("The ring asked for authentication again during the history read.")
        } catch {
            finish("Unexpected history response. Incomplete page discarded.")
        }
    }

    func skipSetup() {
        if phase == .offerSetup { finish() }
    }

    // Only an explicit foreground action registers a key. After a physical
    // reset, reuse the exact saved key for the matching hardware.
    func setUpThisRing() {
        guard phase == .offerSetup, let id = fingerprint, sessionKey == nil,
              selected?.state == .connected, tx != nil else { return }
        do {
            let key: Data
            if restoring {
                guard hasSavedKey, let saved = try RingKey.existing(for: id) else {
                    return finish("No matching saved key. Setup stopped.")
                }
                key = saved
                note("Requesting setup after reset with the saved key.")
            } else {
                guard !hasSavedKey, name == "Oura Ring 4" else { return }
                key = try RingKey.createOnce(for: id)
                hasSavedKey = true
                note("Key saved on this iPhone. Requesting first-time setup.")
            }
            sessionKey = key
            sendAuth(try RingSession.registration(key: key), step: .registering)
        } catch {
            finish("Couldn’t save a new key in Keychain. No setup request was sent.")
        }
    }

    private func sendAuth(_ data: Data, step: AuthStep) {
        guard let selected, let tx, selected.state == .connected else {
            return finish("The connection ended during setup.")
        }
        current = nil
        phase = .authorizing
        self.step = step
        selected.writeValue(data, for: tx, type: .withResponse)
        timeout(12, "No reply from the ring. Your key is saved. Check again to test it.")
    }

    private func handleAuth(_ data: Data) {
        guard let reply = RingSession.reply(data), let key = sessionKey else { return }
        switch (step, reply) {
        case (.registering, .registered(0)):
            note("Setup acknowledged. Verifying the saved key.")
            sendAuth(RingSession.challengeRequest, step: .challenge)
        case (.challenge, .challenge(let nonce)):
            do {
                sendAuth(try RingSession.answer(challenge: nonce, key: key), step: .proving)
            } catch { finish("Couldn’t answer the ring’s challenge.") }
        case (.proving, .authenticated(0)):
            note("Local authentication succeeded")
            authenticated = true
            if inBackground {
                guard fingerprint == verificationTarget, BackgroundSync.enabled else { return cancel() }
                step = .idle
                sessionKey = nil
                phase = .reading
                return queryNext()
            }
            if let id = fingerprint, let selected {
                UserDefaults.standard.set(id, forKey: approvedRing)
                UserDefaults.standard.set(selected.identifier.uuidString, forKey: "knownPeripheral")
                guard loadArchive(for: id) else { return finish("Unlock your iPhone and check the storage available for ring history.") }
            }
            step = .idle
            sessionKey = nil
            results.removeValue(forKey: .battery)
            results.removeValue(forKey: .heart)
            phase = .reading
            queryNext()
        case (.registering, .registered(let status)), (.proving, .authenticated(let status)), (_, .denied(let status)):
            if hasActiveRing && !inBackground { automatic = false }
            let label = step == .registering ? "Registration" : "Authentication"
            note("\(label) declined • status \(status)")
            finish("\(label) declined (status \(status)). The ring did not accept the key.")
        default: break
        }
    }
}
