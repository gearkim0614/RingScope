import Foundation

func expect(_ query: RingQuery, _ wire: [UInt8], _ expected: RingResult?, line: UInt = #line) {
    precondition(query.parse(Data(wire)) == expected, "Incorrect reply at line \(line)")
}

precondition(RingQuery.allCases.map(\.request) == [Data([8,0]),Data([12,0]),Data([47,2,36,2])])
for query in RingQuery.allCases {
    expect(query, [0x2f, 2, 0x2f, 1], .locked)
    expect(query, [0x2f, 3, 0x2f, 1], nil)
    expect(query, [0x2f, 2, 0x2f, 2], nil)
    expect(query, [], nil)
    expect(query, [0x2f], nil)
}
expect(.firmware, [9,6,2,0,0,2,9,8], .firmware("2.9.8"))
expect(.firmware, [9,3,1,2,3], .malformed)
expect(.battery, [13,1,101], .malformed)
expect(.battery, [13,6,64,0,0,255,255,255], .battery(64))
expect(.battery, [9,6,2,0,0,2,9,8], nil)
expect(.heart, [0x2f,3,0x25,3,0], nil)
expect(.heart, [0x2f,3,0x25,2,2], .unavailable)
expect(.heart, [0x2f,3,0x25,2,0], .malformed)
expect(.heart, [0x2f,8,0x25,2,0,0,0,0,0,21], .heartPayload(Data([21])))
print("Ring protocol tests passed")

func testBatteryThreshold() {
    let suite = "RingScope.tests." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let first = Data([1])
    let alert = BatteryThreshold(ring: first, defaults: defaults)
    precondition(alert.observe(21, enabled: true) == .ignore)
    precondition(alert.observe(20, enabled: false) == .ignore)
    precondition(alert.observe(20, enabled: true) == .notify)
    precondition(alert.observe(19, enabled: true) == .notify) // previous submission failed
    alert.submitted()
    let restarted = BatteryThreshold(ring: first, defaults: defaults)
    for level in [101, -1, 20, 18, 0] {
        precondition(restarted.observe(level, enabled: true) == .ignore)
    }
    let other = BatteryThreshold(ring: Data([2]), defaults: defaults)
    precondition(other.observe(0, enabled: true) == .notify)
    precondition(restarted.observe(21, enabled: false) == .clear)
    precondition(restarted.observe(18, enabled: true) == .notify)
}
testBatteryThreshold()
print("20% alerts, retries, persistence, recharge and ring isolation passed")

// Synthetic bytes only. Expected output independently checked with OpenSSL.
let fixtureKey = Data(0..<16)
let fixtureNonce = Data(0..<15)
let fixtureResponse = try RingSession.answer(challenge: fixtureNonce, key: fixtureKey)
precondition(fixtureResponse == Data([0x2f,17,0x2d,0xb6,0x1e,0x6a,0xf8,0xda,0x72,0x60,0xd2,0x21,0x43,0x69,0xb9,0x51,0xbf,0x89,0x63]))
precondition((try? RingSession.answer(challenge: Data(), key: fixtureKey)) == nil)
precondition((try? RingSession.registration(key: Data())) == nil)
precondition((try? RingSession.registration(key: fixtureKey)) == Data([0x24,16]) + fixtureKey)
precondition(RingSession.reply(Data([0x25,1,0])) == .registered(0))
precondition(RingSession.reply(Data([0x25,1,3])) == .registered(3))
precondition(RingSession.reply(Data([0x2f,2,0x2f,1])) == .denied(1))
precondition(RingSession.reply(Data([0x2f,2,0x2e,0])) == .authenticated(0))
precondition(RingSession.reply(Data([0x2f,16,0x2c])+fixtureNonce) == .challenge(fixtureNonce))
precondition(RingSession.reply(Data([0x2f,15,0x2c])+fixtureNonce) == nil)
precondition(RingSession.fingerprint(Data([9,18])+Data(0..<18))?.count == 32)
precondition(RingSession.fingerprint(Data([9,18])+Data(repeating:0,count:18)) == nil)
print("Session tests passed")
let summary = RingVersions(Data([9,18,2,0,0,2,9,8,1,0,1,5,0,12,1,2,3,4,5,6]))
precondition(summary?.api == "2.0.0" && summary?.firmware == "2.9.8")
precondition(summary?.bootloader == "1.0.1" && summary?.bluetooth == "5.0.12")
precondition(RingVersions(Data([9,18,1,2,3,4])) == nil)
precondition(RingVersions(Data([9,18,2,0,0,2,9,8,1,0,1,5,0,12,6,5,4,3,2,1])) == summary)
print("Version field tests passed")
precondition(ResetReceipt(Data([0x1b,2,0,0])) == .acknowledged)
precondition(ResetReceipt(Data([0x1b,1,2])) == .denied(2))
precondition(ResetReceipt(Data([0x1b,2,0,1])) == .denied(256))
precondition(ResetReceipt(Data([0x2f,2,0x2f,1])) == .authenticationRequired)
precondition(ResetReceipt(Data([0x1b,2,0])) == nil)
precondition(ResetReceipt(Data([0x25,1,0])) == nil)
precondition(ResetReceipt(Data()) == nil)
print("Reset receipt tests passed")
var history = HistoryPage(start: 0x12345678)
precondition(history.request == Data([16,9,120,86,52,18,128,255,255,255,255]))
try history.receive(Data([0x41,4,100,86,52,18,0x46,10,120,86,52,18,1,2,3,4,5,6]))
try history.receive(Data([0x11,6,2,0,1,0,0,0]))
precondition(history.complete && history.nextStart == 0x12345679 && history.records.count == 1)
precondition(history.records[0].payloadHex == "010203040506")
var emptyPage = HistoryPage(start: 0)
try emptyPage.receive(Data([0x11,1,0]))
precondition(emptyPage.complete && emptyPage.records.isEmpty && emptyPage.nextStart == nil)
for malformed in [[UInt8](),[0x47,5,0,0,0,0],[0x11,1,5],[0x47,3,0,0,0]] {
    var p = HistoryPage(start: 0)
    do { try p.receive(Data(malformed)); preconditionFailure("invalid page accepted") }
    catch HistoryPage.Fault.malformed {}
}
var lockedPage = HistoryPage(start: 0)
do { try lockedPage.receive(Data([47,2,47,1])); preconditionFailure("locked page accepted") }
catch HistoryPage.Fault.authenticationRequired {}
print("History tests passed")
precondition(SensorRecord.csv(history.records).hasSuffix("305419896,0x46,Temperature,0x010203040506"))

func sample(_ type: UInt8, _ hex: String) -> SensorRecord {
    SensorRecord(ringTicks: 123, type: type, payloadHex: hex)
}
precondition(HeartRate.cached(Data([0x20,0x03,0,0,0,0,0,0,0])) == 75)
precondition(HeartRate.cached(Data(repeating: 0, count: 9)) == nil)
precondition(HeartRate.cached(Data(repeating: 255, count: 9)) == nil)
precondition(HeartRate.cached(Data([0x20,3])) == nil)
precondition(sample(0x80,"6408641064000008").heartRates == [75])
precondition(sample(0x60,"6464646464640000000000000000").heartRates == [75,75,75,75,75,75])
precondition(sample(0x6a,"78000000780004020000").heartRates == [60])
precondition(sample(0x6a,"78000000780004030000").heartRates.isEmpty)
precondition(sample(0x5d,"3c204710").heartRates == [60,71])
precondition(sample(0x47,"05ff000108").detail == "5 s motion · XYZ -8 / 0 / 8")
precondition(sample(0x6c,"0300").category == "Workout")
precondition(sample(0x6c,"0201").category != "Workout")
precondition(sample(0x7e,"01").category == "Step features")
precondition(sample(0x76,"00000000a08c0000").detail == "Bedtime window · 1 h 0 min")
precondition(RingFeature.steps.mode(Data([47,6,33,11,1,0,0,0])) == 1)
precondition(RingFeature.steps.mode(Data([47,6,33,2,1,0,0,0])) == nil)
print("Metric and feature tests passed")

func testArchive() throws {
    let temp = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: temp) }
    let time = Date(timeIntervalSince1970: 12345678)
    let identity = Data(0..<32)
    do {
        let db = try RingArchive(identity, directory: temp)
        let first = try db.save(history)
        let duplicate = try db.save(history)
        precondition(first.count == 1 && duplicate.isEmpty)
        let partial = HistoryPage(start: 100)
        do { try db.save(partial); preconditionFailure("partial batch saved") } catch RingArchive.Failure.incomplete {}
        try db.markSynced(at: time, battery: 60)
        try db.saveReading(HeartReading(observed: time, feature: .daytime, hex: "00012003", bpm: 75))
    }
    let db = try RingArchive(identity, directory: temp)
    let state = try db.state()
    let records = try db.records()
    let readings = try db.readings()
    precondition(state.cursor == 0x12345678 && state.date == time && state.battery == 60)
    precondition(records == history.records && readings.count == 1 && readings.first?.bpm == 75)
    let other = try RingArchive(Data(1...32), directory: temp).records()
    precondition(other.isEmpty)
    var ties = HistoryPage(start: state.cursor)
    try ties.receive(Data([0x46,10,120,86,52,18,1,2,3,4,5,6, 0x47,8,120,86,52,18,0,1,2,3, 0x11,1,2]))
    let extra = try db.save(ties)
    precondition(extra.count == 1 && extra[0].category == "Movement")
}
try testArchive()
print("Archive, deduplication and restart tests passed")
precondition(RingFeature.workout.change(from: 0, to: 1) == Data([47,3,34,3,1]))
precondition(RingFeature.steps.change(from: 1, to: 0) == Data([47,3,34,11,0]))
precondition(RingFeature.daytime.change(from: 1, to: 0) == nil)
precondition(RingFeature.workout.change(from: 2, to: 1) == nil)
precondition(RingFeature.steps.change(from: 1, to: 1) == nil)
precondition(RingFeature.steps.acknowledgement(Data([47,3,35,11,0])) == 0)
precondition(RingFeature.steps.acknowledgement(Data([47,3,35,3,0])) == nil)
precondition(RingFeature.workoutRate(Data([47,12,37,3,0,0,0,0,0,0,0,0,0,98])) == 98)
precondition(RingFeature.workoutRate(Data([47,12,37,3,0,0,0,0,0,0,0,0,0,255])) == nil)
print("Sensor setting and workout reply tests passed")

let walk1 = SensorRecord(ringTicks: 80, type: 0x7e, payloadHex: String(repeating: "00", count:14))
let walk2 = SensorRecord(ringTicks: 81, type: 0x7f, payloadHex: String(repeating: "00", count:14))
let other = SensorRecord(ringTicks: 84, type: 0x7f, payloadHex: walk2.payloadHex)
precondition(SensorRecord.gaitWindows([walk1,other]) == 0)
precondition(SensorRecord.gaitWindows([walk2,walk1,walk1,other]) == 1)
precondition(Metric.walk.includes(walk1) && !Metric.sleep.includes(walk1))
precondition(Metric.workout.includes(sample(0x74,"0102")) && !Metric.workout.includes(walk1))
precondition(Metric.sleep.includes(sample(0x76,"00")))
precondition(sample(0x80,"64087d08").medianBPM == 68)
precondition(SensorRecord.export([sample(0x80,"6408")], readings: []).hasSuffix("123,,0x80,Beat intervals,0x6408,75"))
func testSessions() throws {
    let temp = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: temp) }
    let time = Date(timeIntervalSince1970: 12345678)
    let id = Data(0..<32)
    do {
        let db = try RingArchive(id, directory: temp)
        try db.startActivity(.walk, at: time)
        do {
            try db.startActivity(.workout, at: time.addingTimeInterval(1))
            preconditionFailure("two simultaneous activities")
        } catch RingArchive.Failure.storage {}
    }
    let db = try RingArchive(id, directory: temp)
    let active = try db.activities()
    precondition(active.count == 1 && active.first?.kind == .walk && active.first?.end == nil)
    var page = HistoryPage(start: 0)
    try page.receive(Data([0x47,8,81,0,0,0,0,0,0,0,0x11,1,1]))
    try db.save(page)
    try db.endActivity(at: time.addingTimeInterval(120))
    let finished = try db.activities()
    precondition(finished[0].end != nil && finished[0].includes(walk2) && !finished[0].includes(other))
    try db.startActivity(.workout, at: time.addingTimeInterval(180))
    let sessions = try db.activities()
    precondition(sessions.count == 2 && !sessions[0].includes(walk2) && sessions[0].includes(other))
}
try testSessions()
print("Gait windows, CSV and manual session tests passed")

func testTrends() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let db = try RingArchive(Data(0..<32), directory: folder)
    let end = Date(timeIntervalSince1970: 1_800_000_000)
    func add(_ tag: UInt8, _ tick: UInt32, _ bytes: [UInt8]) throws {
        var p = HistoryPage(start: 0)
        let t = (0..<4).map { UInt8(truncatingIfNeeded: tick >> (8*$0)) }
        try p.receive(Data([tag, UInt8(bytes.count+4)] + t + bytes + [17,1,1]))
        try db.save(p)
        try db.save(p)
    }
    for t in [1,1001,2001,10001,11001,12001] {
        try add(0x80, UInt32(t), t > 9000 ? [100,8,125,8] : [125,8])
    }
    try add(0x7e, 11999, Array(repeating: 0, count: 14))
    try add(0x7f, 12000, Array(repeating: 0, count: 14))
    try add(0x46, 12001, [0x80,0x0c,0xe4,0x0c])
    try add(0x74, 12002, [10,0,20,0,30,0])
    try db.markSynced(at: end, battery: 88)
    let later = end.addingTimeInterval(1)
    let hr = try db.trend(.pulse,horizon: .recent,end: later)
    precondition(hr.count == 6 && hr.value == 67.5 && hr.delta == 7.5)
    precondition(hr.low == 60 && hr.high == 75 && hr.points.count == 3)
    let gait = try db.trend(.gait,horizon: .day,end: later)
    let temp = try db.trend(.temperature,horizon: .day,end: later)
    let intensity = try db.trend(.exertion,horizon: .year,end: later)
    let charge = try db.trend(.charge,horizon: .hour,end: later)
    precondition(gait.value == 1 && temp.value == 32.5 && intensity.value == 20 && charge.value == 88)
    let bounded = try db.records(in: DateInterval(start: end.addingTimeInterval(-0.25),end: later))
    precondition(bounded.count == 4)
    let counts = try db.counts()
    precondition(counts[0x80] == 6)
    let missing = try db.trend(.bedtime,horizon: .day,end: later)
    precondition(missing.value == nil && missing.delta == nil && missing.points.isEmpty)
    let backup = folder.appending(path: "snapshot.sqlite")
    try db.snapshot(to: backup)
    precondition(FileManager.default.fileExists(atPath: backup.path))
}
try testTrends()
print("Trend ranges, weighted averages, gaps, previous period, backup and cross-page pairing passed")

import SQLite3
func testUpgrade() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let dir = folder.appending(path: "RingHistory")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    var old: OpaquePointer?
    let path = dir.appending(path: "01.sqlite").path
    precondition(sqlite3_open(path, &old) == SQLITE_OK)
    let sql = """
        CREATE TABLE records(tick INTEGER,tag INTEGER,body TEXT,PRIMARY KEY(tick,tag,body)) WITHOUT ROWID;
        INSERT INTO records VALUES(10,128,'6408'),(11,108,'0300'),(12,108,'0201');
        CREATE TABLE sync(singleton INTEGER PRIMARY KEY,checkpoint INTEGER,updated REAL,battery INTEGER);
        INSERT INTO sync VALUES(1,12,1800000000,90);
        """
    precondition(sqlite3_exec(old,sql,nil,nil,nil)==SQLITE_OK)
    sqlite3_close(old)
    for _ in 0..<2 {
        let db = try RingArchive(Data([1]),directory:folder)
        let hr = try db.trend(.pulse,horizon:.day,end:Date(timeIntervalSince1970:1800000100))
        let rows = try db.records()
        let workout = try db.records(kind:.workout)
        let session = try db.records(kind:.sensors)
        let state = try db.state()
        precondition(hr.value == 75 && hr.count == 1 && rows.count == 3 && state.cursor == 12)
        precondition(workout.count == 1 && workout.first?.payloadHex == "0300")
        precondition(session.count == 1 && session.first?.payloadHex == "0201")
    }
}
try testUpgrade()
print("Upgrade of the earlier on-device schema passed twice")

func testLockedInbox() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let id = Data(0..<32)
    let db = try RingArchive(id, directory: root)
    let inbox = HistoryInbox(id: id, directory: root)
    try inbox.prepare()
    var page = HistoryPage(start: 0)
    try page.receive(Data([0x47,8,10,0,0,0,1,0,1,1,0x80,6,11,0,0,0,100,8]))
    do { try inbox.enqueue(page); preconditionFailure("Incomplete page accepted") }
    catch RingArchive.Failure.incomplete {}
    try page.receive(Data([0x11,1,2]))
    let packet = try inbox.enqueue(page, battery: 19)!
    let original = try Data(contentsOf: packet)
    try inbox.enqueue(page)
    let before = try db.records()
    precondition(before.isEmpty)
    let imported = try inbox.merge(into: db)
    precondition(imported.pages == 2 && imported.records == 2)
    let charge = try db.trend(.charge, horizon: .hour, end: Date().addingTimeInterval(1))
    precondition(charge.count == 1 && charge.value == 19)
    let cursor = try db.state().cursor
    precondition(cursor == 11)
    let again = try inbox.merge(into: db)
    precondition(again.pages == 0)
    // A previously committed page may still be present after a crash.
    try original.write(to: packet)
    let replay = try inbox.merge(into: db)
    let replayCharge = try db.trend(.charge, horizon: .hour, end: Date().addingTimeInterval(1))
    precondition(replay.records == 0 && replayCharge.count == 1)
    let gap = HistoryInbox.Batch(id:id, start:91,last:100,records:[],received:Date())
    _ = try db.saveBatch(gap)
    let afterGap = try db.state().cursor
    precondition(afterGap == cursor)
    let coverage = Coverage(records: try db.records())
    precondition(coverage.motion == 1 && coverage.validBeats == 1)
    let rejected = Coverage(records: [sample(0x80,"6400"),sample(0x47,"05010203")])
    precondition(rejected.heartPackets == 1 && rejected.usableHeartPackets == 0 && rejected.longestPulseGap == nil)
    let other = HistoryInbox(id: Data([7]),directory:root)
    do { _ = try other.merge(into:db); preconditionFailure("Wrong ring accepted") }
    catch RingArchive.Failure.incomplete {}
}
try testLockedInbox()
print("Locked inbox, replay, checkpoint continuity, isolation and coverage tests passed")

func testPulseGaps() {
    func event(_ time: UInt32, _ type: UInt8 = 0x80, _ body: String = "6408") -> SensorRecord {
        SensorRecord(ringTicks: time, type: type, payloadHex: body)
    }
    let observed = Coverage(records: [event(0), event(20,0x47,"0500010203"),
                                      event(5550), event(6000,0x80,"6400"), event(7000),
                                      event(9000,0x71), event(9300,0x46)])
    precondition(observed.gaps.count == 3 && observed.lastPulse == 7000)
    let silent = observed.gaps[2]
    precondition(silent.seconds == 555 && silent.motion == 1 && silent.other == 1 && silent.rejected == 0)
    precondition(!silent.ongoing && observed.gaps[1].rejected == 1 && observed.gaps[1].other == 0)
    precondition(observed.gaps[0].ongoing && observed.gaps[0].unsupported == 1)
    let full = Coverage(records: (0...60).map { event(UInt32($0 * 600)) }, endTick: 36000)
    precondition(full.occupiedMinutes == 60 && full.gaps.isEmpty)
    let empty = Coverage(records: [event(1000,0x47),event(9000,0x47)])
    precondition(empty.gaps.isEmpty && empty.lastPulse == nil)
}
testPulseGaps()
print("Pulse coverage, absent packets, quality rejection, missing decoders and ongoing gaps passed")

func testStepEstimates() throws {
    func reading(_ tick: UInt32, _ type: UInt8, _ data: String) -> SensorRecord {
        SensorRecord(ringTicks: tick, type: type, payloadHex: data)
    }
    func pair(_ tick: UInt32) -> [SensorRecord] {
        let body = String(repeating:"01", count:14)
        return [reading(tick,0x7e,body), reading(tick+1,0x7f,body)]
    }
    let motion = [reading(400,0x47,"1b00000018"), reading(700,0x47,"1c0000001b")]
    let pairs = pair(250) + pair(550)
    let events = motion + pairs
    precondition(StepEstimate.windows(in: pairs).isEmpty)
    precondition(StepEstimate.windows(in: motion).isEmpty)
    precondition(StepEstimate.windows(in: motion + pair(550)).values.reduce(0,+) == 0)
    precondition(StepEstimate.windows(in: [motion[0]] + pairs)[400] == 0)
    precondition(StepEstimate.windows(in: events + events) == [400:40,700:45])
    precondition(StepEstimate.windows(in: events.reversed()) == [400:40,700:45])
    for body in ["0100000000","1b00000003","1b00000058","1b0000"] {
        let quiet = [reading(400,0x47,body),motion[1]] + pairs
        precondition(StepEstimate.windows(in: quiet).values.reduce(0,+) == 0)
    }
    let far = [motion[0], reading(1100,0x47,"1b00000018")] + pair(400) + pair(1100)
    precondition(StepEstimate.windows(in: far).values.reduce(0,+) == 0)
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let id = Data([3])
    let end = Date(timeIntervalSince1970:1800000000)
    let until = end.addingTimeInterval(1)
    do {
        let db = try RingArchive(id, directory:root)
        _ = try db.saveBatch(.init(id:id,start:0,last:700,records:Array(events.dropLast()),received:end))
        try db.markSynced(at: end,battery:70)
        let partial = try db.trend(.steps, horizon:.day, end:until)
        precondition(partial.value == 0)
        for _ in 0..<2 {
            _ = try db.saveBatch(.init(id:id,start:0,last:700,records:[events.last!],received:end))
            let trend = try db.trend(.steps, horizon:.day, end:until)
            precondition(trend.value == 85 && trend.count == 2)
        }
        let walk = ActivityLog(kind:.walk,start:end,firstBoundary:400,end:until,lastBoundary:700)
        let total = try db.estimatedSteps(in:walk)
        precondition(total == 45)
    }
    // Simulate an existing v1 archive, with no step series yet.
    var old: OpaquePointer?
    precondition(sqlite3_open(root.appending(path:"RingHistory/03.sqlite").path, &old) == SQLITE_OK)
    precondition(sqlite3_exec(old,"DELETE FROM points WHERE channel=17; PRAGMA user_version=1;",nil,nil,nil)==SQLITE_OK)
    sqlite3_close(old)
    for _ in 0..<2 {
        let db = try RingArchive(id, directory:root)
        let trend = try db.trend(.steps, horizon:.day,end:until)
        let gait = try db.trend(.gait, horizon:.day,end:until)
        let rows = try db.records()
        precondition(trend.value == 85 && gait.value == 2 && rows.count == events.count)
    }
}
try testStepEstimates()
print("Step estimates, stillness, matching, replay, late packets, session boundaries and v1 upgrade passed")

func testLiveMeasurements() {
    let automatic = Data([47,6,33,2,1,0,0,0])
    let enabled = Data([47,3,35,2,0])
    let subscribed = Data([47,3,39,2,0])
    let good = Data([47,8,40,2,17,2,0,0,0x59,0x13])
    let invalid = Data([47,8,40,2,17,2,0,0,0x59,0x03])
    let tooShort = Data([47,8,40,2,17,2,0,0,0xff,0x10])
    for status: [UInt8] in [[47,6,33,2,0,0,0,0],[47,6,33,2,1,0,0,2],[47,6,33,2,3,0,0,0]] {
        var p = LivePulse()
        p.receive(Data(status))
        precondition(!p.changed && p.stage == .done && p.command == nil)
    }
    for continuous in [true,false] {
        var p = LivePulse(sustained:continuous)
        precondition(p.command == RingFeature.daytime.statusRequest)
        p.receive(automatic)
        p.receive(good)
        precondition(p.command == Data([47,3,34,2,3]) && p.samples.isEmpty)
        p.receive(enabled)
        precondition(p.command == Data([47,3,38,2,2]))
        p.receive(subscribed)
        p.receive(invalid)
        p.receive(tooShort)
        p.receive(Data(good.dropLast()))
        precondition(p.samples.isEmpty && p.frames == 2)
        for _ in 0..<6 { p.receive(good) }
        precondition(p.samples == Array(repeating:857,count:6))
        if continuous {
            precondition(p.stage == .collecting)
            p.renew()
            p.receive(good)
            precondition(p.stage == .enable && p.samples.count == 7)
            p.receive(enabled)
            p.receive(subscribed)
            precondition(p.stage == .collecting)
            p.expire()
        }
        precondition(p.command == LivePulse.release)
        p.receive(subscribed)
        precondition(p.command == LivePulse.automatic)
        p.receive(enabled)
        precondition(p.command == RingFeature.daytime.statusRequest)
        p.receive(automatic)
        precondition(p.restored && p.stage == .done && p.command == nil)
    }
    var timedOut = LivePulse()
    timedOut.receive(automatic)
    timedOut.expire()
    precondition(timedOut.command == LivePulse.release)
    timedOut.expire()
    precondition(timedOut.command == LivePulse.automatic)
    timedOut.expire()
    timedOut.expire()
    precondition(!timedOut.restored && timedOut.stage == .done)

    var rejected = LivePulse()
    rejected.receive(automatic)
    rejected.receive(enabled)
    rejected.receive(Data([47,3,39,2,3]))
    precondition(rejected.refusal == 3 && rejected.command == LivePulse.release)
    var display = PulsePreview()
    let now = Date()
    for ms in [800,802,799,400,800] { display.add(ms, at:now) }
    precondition(display.bpm == 75)
    display.expire(at: now.addingTimeInterval(6))
    precondition(display.observed == nil && display.bpm == nil)
    display.add(1000, at:now.addingTimeInterval(7))
    precondition(display.bpm == 60)
}
testLiveMeasurements()
print("Live HR, renewals, timeouts, refused subscriptions, pulse expiry and restoration passed")

func testStepActivity() throws {
    func motion(_ tick: UInt32, _ data: String) -> SensorRecord {
        SensorRecord(ringTicks:tick,type:0x47,payloadHex:data)
    }
    func activity(_ tick: UInt32, _ data: String) -> SensorRecord {
        SensorRecord(ringTicks:tick,type:0x50,payloadHex:data)
    }
    func features(_ tick: UInt32) -> [SensorRecord] {
        let body = String(repeating:"01",count:14)
        return [SensorRecord(ringTicks:tick,type:0x7e,payloadHex:body),
                SensorRecord(ringTicks:tick+1,type:0x7f,payloadHex:body)]
    }
    let pairs = features(250) + features(550)
    let events = [motion(400,"1b00000018"),motion(700,"1c0000001b")] + pairs
    for (bin,expected) in [("0032",102),("000c",0),("00ff",85),("0000",85)] {
        let result = StepEstimate.windows(in: events + [activity(700,bin)])
        precondition(result.values.reduce(0,+) == expected)
    }
    let later = activity(1900,"0032ff0c")
    precondition(StepEstimate.windows(in: events + [later]) == [400:48,700:54])
    let typical = [motion(400,"1b0000001c"),motion(700,"1600000012")] + pairs
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let id = Data([99])
    let now = Date(timeIntervalSince1970:1800000000)
    let until = now.addingTimeInterval(1)
    let segment = DateInterval(start:now.addingTimeInterval(-60),end:until)
    do {
        let db = try RingArchive(id,directory:root)
        _ = try db.saveBatch(.init(id:id,start:0,last:700,records:typical,received:now))
        try db.markSynced(at:now,battery:70)
        let trend = try db.trend(.steps,horizon:.day,end:until)
        precondition(trend.value == 75)
        let unconfirmed = try db.calibrateSteps(in:segment,measured:100)
        precondition(unconfirmed == nil)
        for _ in 0..<2 {
            _ = try db.saveBatch(.init(id:id,start:700,last:1900,records:[activity(1900,"0025ff0c")],received:now))
            let result = try db.trend(.steps,horizon:.day,end:until)
            precondition(result.value == 80 && result.count == 2)
        }
        for _ in 0..<2 {
            let result = try db.calibrateSteps(in:segment,measured:100)
            precondition(result == 100 && db.stepCalibration?.baseline == 80)
        }
    }
    let db = try RingArchive(id,directory:root)
    let check = try db.trend(.steps,horizon:.day,end:until)
    let stored = try db.records()
    precondition(check.value == 100 && stored.count == typical.count+1)
    precondition(db.stepCalibration?.factor(for:3.7) == 1.25)
    precondition(db.stepCalibration?.factor(for:5) == 1)
    precondition(db.stepCalibration?.factor(for:nil) == 1)
    let other = try RingArchive(Data([98]),directory:root)
    precondition(other.stepCalibration == nil)
}
try testStepActivity()
print("Delayed activity, missing bins, step calibration, replay, storage and ring isolation passed")

func testSustainedPulse() {
    let start = Date(timeIntervalSince1970:1_800_000_000)
    var pulse = LivePulse(sustained:true)
    pulse.receive(Data([47,6,33,2,1,0,0,0]))
    pulse.receive(Data([47,3,35,2,0]))
    pulse.receive(Data([47,3,39,2,0]))
    precondition(!pulse.shouldRestart(started:start,now:start.addingTimeInterval(20)))
    precondition(pulse.shouldRestart(started:start,now:start.addingTimeInterval(27)))
    for offset in 1...900 {
        let now = start.addingTimeInterval(Double(offset))
        pulse.receive(Data([47,8,40,2,17,2,0,0,0x59,0x13]), at:now)
        if offset.isMultiple(of:13) {
            precondition(!pulse.shouldRestart(started:start,now:now))
            pulse.renew()
            pulse.receive(Data([47,3,35,2,0]))
            pulse.receive(Data([47,3,39,2,0]))
        }
    }
    precondition(pulse.stage == .collecting && pulse.samples.count <= 256 && pulse.accepted == 900)
    pulse.renew()
    pulse.receive(Data([47,3,35,2,4]))
    precondition(pulse.stage == .unsubscribe && pulse.changed && pulse.refusal == 4)
}
testSustainedPulse()
print("Fifteen-minute stream, bounded buffers, silent restart and failed renewal cleanup passed")

precondition(RingFeature.oxygen.statusRequest == Data([47,2,32,4]))
precondition(RingFeature.oxygen.mode(Data([47,6,33,4,1,0,0,0])) == 1)
precondition(RingFeature.oxygen.mode(Data([47,6,33,4,0,0,0,0])) == 0)
precondition(RingFeature.oxygen.mode(Data([47,6,33,2,1,0,0,0])) == nil)
precondition(RingFeature.oxygen.canConfigure && RingFeature.oxygen.change(from:0,to:1) == Data([47,3,34,4,1]))
precondition(RingFeature.oxygen.change(from:1,to:0) == Data([47,3,34,4,0]))
precondition(RingFeature.oxygen.change(from:1,to:1) == nil)
precondition(RingFeature.oxygen.change(from:3,to:1) == nil)
precondition(RingFeature.oxygen.acknowledgement(Data([47,3,35,4,0])) == 0)
precondition(RingFeature.oxygen.acknowledgement(Data([47,3,35,3,0])) == nil)
precondition(sample(0x6f,"006162ff").measurements[.oxygen] == [97,98])
precondition(sample(0x6f,"0000ffff").measurements[.oxygen] == nil)
precondition(sample(0x70,"006162ff").category == "Oxygen sensing")
precondition(sample(0x70,"006162ff").measurements[.oxygen] == nil)
print("Oxygen status, automatic recording, off switch, filtering, and raw retention passed")
precondition(sample(0x8b,"006162ff").category == "Oxygen sensing")
precondition(sample(0x8b,"006162ff").measurements[.oxygen] == nil)

func testCapabilities() {
    var table = RingCapabilities()
    precondition(!table.complete && table.request == Data([47,2,1,0]))
    precondition(!table.receive(Data([47,4,2,0,11,1])))
    precondition(!table.receive(Data([47,3,2,1,13])))
    precondition(!table.receive(Data([47,4,33,1,13,0])))
    let first = Data([47,6,2,2,11,0,13,1])
    precondition(table.receive(first))
    precondition(table.request == Data([47,2,1,1]) && !table.supports(.optical))
    precondition(!table.receive(first))
    precondition(!table.receive(Data([47,4,2,3,4,1])))
    precondition(table.receive(Data([47,4,2,2,4,1])))
    precondition(table.complete && table.supports(.optical) && table.supports(.steps))
    precondition(!table.supports(.light) && !table.receive(first))
    precondition(RingFeature.optical.change(from:0,to:1) == Data([47,3,34,13,1]))
    precondition(RingFeature.optical.change(from:3,to:1) == nil)
    precondition(RingFeature.optical.change(from:1,to:0) == Data([47,3,34,13,0]))
    precondition(RingFeature.light.statusRequest == Data([47,2,32,15]))
    precondition(sample(0x81,"010203").category == "Optical")
}
testCapabilities()
print("Capability pages, bounds, duplicate replies, optional recording and raw optical retention passed")
precondition(Metric.sensors.includes(sample(0x59,"ff00")))
precondition(Metric.sensors.includes(sample(0x81,"ff00")))

func testExpandedSensorUI() throws {
    func event(_ tick: UInt32, _ hex: String) -> SensorRecord { SensorRecord(ringTicks:tick,type:0x81,payloadHex:hex) }
    let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:root) }
    let id = Data([120,121])
    let db = try RingArchive(id,directory:root)
    let end = Date(timeIntervalSince1970:1_800_000_000)
    let until = end.addingTimeInterval(1)
    let window = DateInterval(start:end.addingTimeInterval(-100),end:until)
    let packets = [event(100,"80ffff7f81"),event(111,"0203"),event(131,"80000080ff"),
                   event(300,"03058005000001"),event(310,"8080"),event(333,"00ff")]
    for _ in 0..<2 {
        _ = try db.saveBatch(.init(id:id,start:0,last:333,records:packets,received:end))
    }
    try db.markSynced(at:end,battery:80)
    let starts = try db.opticalStarts(in:window)
    precondition(starts == [333,300,131,100])
    let trend = try db.trend(.optical,horizon:.hour,end:until)
    precondition(trend.value == 4 && trend.count == 4)
    let first = try db.opticalTrace(start:100)
    precondition(first.samples == [8388607,8388480,8388482,8388485] && !first.partial)
    let second = try db.opticalTrace(start:131)
    precondition(second.samples == [-8388608,-8388609])
    let third = try db.opticalTrace(start:300)
    precondition(third.samples == [5,6] && third.partial)
    let fourth = try db.opticalTrace(start:333)
    precondition(fourth.samples.isEmpty && fourth.partial)
    let startsInside = try db.opticalStarts(in:DateInterval(start:end.addingTimeInterval(-23),end:until))
    precondition(startsInside == [333,300,131])
    _ = try db.saveBatch(.init(id:id,start:0,last:333,records:[event(121,"01")],received:end))
    let revised = try db.trend(.optical,horizon:.hour,end:until)
    precondition(revised.value == 3)
    let rows = try db.records(in:window,kind:.optical)
    precondition(rows.count == 7 && rows.allSatisfy { $0.type == 0x81 })
    for (n,feature) in [RingFeature.workout,.daytime,.workout].enumerated() {
        try db.saveReading(.init(observed:end.addingTimeInterval(Double(n-4)),feature:feature,hex:"00",bpm:[105,62,117][n]))
    }
    let workout = try db.trend(.workoutPulse,horizon:.day,end:until)
    precondition(workout.count == 2 && workout.value == 111 && workout.low == 105 && workout.high == 117)
    let newest = try db.readings(in:window,limit:1,feature:.workout)
    precondition(newest.map(\.bpm) == [117])
    precondition(Signal.bedtime.elapsed(436) == "7h 16m" && Signal.motion.elapsed(61) == "1m 1s")
    let pulse = try db.trend(.pulse,horizon:.day,end:until)
    precondition(pulse.count == 0)
    let extra = [SensorRecord(ringTicks:103,type:0x6f,payloadHex:"0062"),
                 SensorRecord(ringTicks:104,type:0x5d,payloadHex:"0050"),
                 SensorRecord(ringTicks:105,type:0x6a,payloadHex:"81000000800000000000")]
    _ = try db.saveBatch(.init(id:id,start:0,last:333,records:extra,received:end))
    for (channel, record) in zip([Signal.oxygen,.variability,.nightPulse],extra) {
        let source = try db.records(in:window,limit:1,signal:channel)
        precondition(source == [record])
    }
    let cachedOnly = try db.records(in:window,signal:.workoutPulse)
    precondition(cachedOnly.isEmpty)
    let reachable = Set(Metric.allCases.flatMap(\.signals))
    precondition(reachable == Set(Signal.allCases).subtracting([.gait]))
    precondition(Metric.sleep.signals.contains(.oxygen) && Metric.heart.signals.contains(.nightPulse))
    precondition(Metric.walk.signals == [.steps] && Metric.workout.signals.contains(.workoutPulse))
    precondition(Set(Metric.navigation) == Set(Metric.allCases.filter { $0 != .all }))
}
try testExpandedSensorUI()
print("Optical captures, signed deltas, interrupted packets, range boundaries, late records, workout observations and navigation passed")

func testDashboardPreviews() throws {
    let end = Date(timeIntervalSince1970:1_800_000_000)
    func point(_ index:Int, _ value:Double, count:Int = 1) -> Bucket {
        Bucket(date:end.addingTimeInterval((Double(index)-95.5)*900),value:value,low:value,high:value,count:count)
    }
    let sparse = Trend(signal:.temperature,horizon:.day,end:end,
                       points:[point(88,26),point(89,28),point(94,30),point(95,28)],previous:nil)
    let cropped = TrendPreview(sparse,limit:96)
    precondition(cropped.slots == 8 && cropped.columns.map(\.index) == [0,1,6,7])
    precondition(sparse.value == 28 && sparse.start == end.addingTimeInterval(-86400))
    let full = Trend(signal:.steps,horizon:.day,end:end,points:(0..<96).map { point($0,Double($0)) },previous:nil)
    let dense = TrendPreview(full,limit:16)
    precondition(dense.slots == 16 && dense.columns.count == 16)
    precondition(dense.columns.reduce(0) { $0+$1.value } == full.value)
    let weighted = Trend(signal:.exertion,horizon:.day,end:end,
                         points:[point(80,12,count:3),point(81,20),point(83,70)],previous:nil)
    precondition(TrendPreview(weighted,limit:2).columns.map(\.value) == [14,70])
    let empty = Trend(signal:.motion,horizon:.day,end:end,points:[],previous:nil)
    precondition(TrendPreview(empty,limit:0).columns.isEmpty)

    let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:root) }
    let db = try RingArchive(Data([32,34]),directory:root)
    // Activity hours before the latest sync, in a single 15-minute interval.
    for (i,bpm) in [100,105,101,102].enumerated() {
        try db.saveReading(.init(observed:end.addingTimeInterval(-10800+Double(i+1)*60),
                                 feature:.workout,hex:"01",bpm:bpm))
    }
    let original = try db.trend(.workoutPulse,horizon:.day,end:end)
    let refined = try db.refinedPreview(for:original)
    precondition(original.points.count == 1 && refined?.points.count == 4)
    precondition(original.value == refined?.value && original.count == refined?.count)
    try db.saveReading(.init(observed:end.addingTimeInterval(-10),feature:.workout,hex:"02",bpm:89))
    let spread = try db.trend(.workoutPulse,horizon:.day,end:end)
    let noTrim = try db.refinedPreview(for:spread)
    precondition(noTrim == nil)
}
try testDashboardPreviews()
print("Compact charts, preserved gaps, full days, weighted averages and earlier workout detail passed")

func testScores() {
    func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02x", $0) }.joined() }
    func le(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: v >> (8 * $0)) } }
    let bed = SensorRecord(ringTicks: 300_000, type: 0x76, payloadHex: hex(le(1000) + le(289_000)))
    precondition(Scores.bedtimes([bed, bed]) == [Int64(1000)...Int64(289_000)])
    let night = Scores.night(1000...289_000, records: [], epoch: 0)
    precondition(night.asleep == 480 && night.awake == 0)
    precondition(Scores.sleepScore(night, usualMidpoint: nil) == 100)
    precondition(Scores.readiness(night, earlier: [night], sleep: 90) == nil)
    precondition(Scores.circularMean([1430, 10]).map { Scores.circularGap($0, 0) < 1 } == true)
    precondition(Scores.sleepDebt([night]) == 0)
    precondition(Scores.cumulativeStress([1, 2]) == nil)
    let report = ScoreReport.build(records: [bed], epoch: 0, now: Date(timeIntervalSince1970: 40_000), steps: [:])
    precondition(report.nightsRecorded == 1 && report.sleep != nil && report.readiness == nil)
}
testScores()
print("Score estimates passed")
