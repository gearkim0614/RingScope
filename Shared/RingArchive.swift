import Foundation
import SQLite3

// One file per enrolled device. Each confirmed page and its checkpoint commit together.
final class RingArchive {
    enum Failure: Error { case storage, incomplete }
    private var db: OpaquePointer?
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    let id: Data
    private(set) var epoch: TimeInterval?
    private(set) var stepCalibration: StepEstimate.Calibration?

    init(_ id: Data, directory: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]) throws {
        self.id = id
        let files = FileManager.default
        var folder = directory.appendingPathComponent("RingHistory", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        #if os(iOS)
        try files.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: folder.path)
        #endif
        let filename = id.map { String(format: "%02x", $0) }.joined() + ".sqlite"
        let path = folder.appendingPathComponent(filename).path
        guard sqlite3_open(path, &db) == SQLITE_OK else { throw Failure.storage }
        #if os(iOS)
        try files.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: path)
        #endif
        try execute("""
            CREATE TABLE IF NOT EXISTS records(
                tick INTEGER NOT NULL, tag INTEGER NOT NULL, body TEXT NOT NULL,
                PRIMARY KEY(tick,tag,body)) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS sync(
                singleton INTEGER PRIMARY KEY, checkpoint INTEGER NOT NULL, updated REAL, battery INTEGER);
            INSERT OR IGNORE INTO sync VALUES(1,0,NULL,NULL);
            CREATE TABLE IF NOT EXISTS activities(
                start REAL PRIMARY KEY, kind INTEGER NOT NULL, first_tick INTEGER NOT NULL, end REAL, last_tick INTEGER);
            CREATE UNIQUE INDEX IF NOT EXISTS single_active ON activities((1)) WHERE end IS NULL;
            CREATE TABLE IF NOT EXISTS step_calibration(
                id INTEGER PRIMARY KEY CHECK(id=1), first_tick INTEGER, last_tick INTEGER,
                measured INTEGER NOT NULL, baseline INTEGER NOT NULL, activity REAL NOT NULL);
            CREATE TABLE IF NOT EXISTS readings(
                observed REAL PRIMARY KEY, feature INTEGER NOT NULL, body TEXT NOT NULL, bpm INTEGER NOT NULL);
            """)
        try rows("SELECT measured,baseline,activity FROM step_calibration WHERE id=1") { s in
            stepCalibration = .init(measured:Int(sqlite3_column_int(s,0)),baseline:Int(sqlite3_column_int(s,1)),
                                    activity:sqlite3_column_double(s,2))
        }
        try migrate()
        try rows("SELECT origin FROM mapping LIMIT 1") { epoch = sqlite3_column_double($0, 0) }
    }

    deinit { sqlite3_close(db) }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw Failure.storage }
    }

    private func statement<T>(_ sql: String, _ run: (OpaquePointer) throws -> T) throws -> T {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw Failure.storage }
        defer { sqlite3_finalize(stmt) }
        return try run(stmt)
    }

    private func rows(_ sql: String, _ read: (OpaquePointer) -> Void) throws {
        try statement(sql) { stmt in
            while true {
                switch sqlite3_step(stmt) {
                case SQLITE_ROW: read(stmt)
                case SQLITE_DONE: return
                default: throw Failure.storage
                }
            }
        }
    }

    func state() throws -> (cursor: UInt32, date: Date?, battery: Int?) {
        try statement("SELECT checkpoint,updated,battery FROM sync WHERE singleton=1") { s in
            guard sqlite3_step(s) == SQLITE_ROW, let cursor = UInt32(exactly: sqlite3_column_int64(s, 0)) else { throw Failure.storage }
            let date = sqlite3_column_type(s, 1) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(s, 1))
            let level = sqlite3_column_type(s, 2) == SQLITE_NULL ? nil : Int(sqlite3_column_int(s, 2))
            return (cursor, date, level)
        }
    }

    // Revisit the last tick on the next request. Events can share timestamps.
    @discardableResult
    func save(_ page: HistoryPage) throws -> [SensorRecord] {
        guard page.complete else { throw Failure.incomplete }
        return try commit(page.records, through: page.lastTick)
    }

    func saveBatch(_ batch: HistoryInbox.Batch) throws -> [SensorRecord] {
        guard batch.id == id else { throw Failure.incomplete }
        // Never leap across a missing background page. Its records can still
        // be recovered by the next foreground pass from the earlier checkpoint.
        let current = try state().cursor
        let contiguous = batch.start <= current || batch.start == current &+ 1
        let poll = batch.battery.map { (batch.received, $0) }
        return try commit(batch.records, through: contiguous ? batch.last : nil, poll: poll)
    }

    private func commit(_ records: [SensorRecord], through checkpoint: UInt32?, poll: (Date, Int)? = nil) throws -> [SensorRecord] {
        var inserted = [SensorRecord]()
        try execute("BEGIN IMMEDIATE")
        do {
            try statement("INSERT OR IGNORE INTO records VALUES(?,?,?)") { s in
                for item in records {
                    sqlite3_reset(s)
                    sqlite3_bind_int64(s, 1, Int64(item.ringTicks))
                    sqlite3_bind_int(s, 2, Int32(item.type))
                    sqlite3_bind_text(s, 3, item.payloadHex, -1, Self.transient)
                    guard sqlite3_step(s) == SQLITE_DONE else { throw Failure.storage }
                    if sqlite3_changes(db) > 0 { inserted.append(item) }
                }
            }
            try index(inserted)
            if let (date, level) = poll, (0...100).contains(level) {
                try execute("INSERT OR IGNORE INTO polls VALUES(\(date.timeIntervalSince1970),\(level))")
            }
            if let last = checkpoint {
                try execute("UPDATE sync SET checkpoint=max(checkpoint,\(last)) WHERE singleton=1")
            }
            try execute("COMMIT")
            return inserted
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func markSynced(at date: Date, battery: Int?) throws {
        let level = battery.map(String.init) ?? "NULL"
        let now = date.timeIntervalSince1970
        try execute("BEGIN IMMEDIATE")
        do {
            try execute("""
                UPDATE sync SET updated=\(now),battery=\(level) WHERE singleton=1;
                INSERT OR IGNORE INTO mapping SELECT 1, updated-checkpoint/10.0
                    FROM sync WHERE checkpoint>0;
                INSERT OR REPLACE INTO polls VALUES(\(now),\(level));
                """)
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
        try rows("SELECT origin FROM mapping LIMIT 1") { epoch = sqlite3_column_double($0, 0) }
    }

    func records(from: UInt32 = 0, through: UInt32 = .max, limit: Int? = nil, kind: Metric = .all, signal: Signal? = nil) throws -> [SensorRecord] {
        var items = [SensorRecord]()
        let bound = limit.map { " LIMIT " + String(max($0,0)) } ?? ""
        let tags = (0x41...0x8b).filter { kind.includes(SensorRecord(ringTicks: 0,type: UInt8($0),payloadHex: "0300")) }
        var filter = kind == .all ? "" : " AND tag IN (" + tags.map(String.init).joined(separator: ",") + ")"
        if kind == .workout { filter += " AND (tag<>108 OR body LIKE '03%')" }
        if kind == .sensors { filter = " AND (tag=108 AND body NOT LIKE '03%' OR tag IN (74,89,98,101,103,104,110,111,112,119,123,124,129,139))" }
        if let tags = signal?.sourceTags {
            guard !tags.isEmpty else { return [] }
            filter += " AND tag IN (" + tags.map(String.init).joined(separator: ",") + ")"
        }
        try rows("SELECT tick,tag,body FROM records WHERE tick BETWEEN \(from) AND \(through)\(filter) ORDER BY tick DESC,tag DESC,body DESC" + bound) { s in
            items.append(SensorRecord(ringTicks: UInt32(clamping: sqlite3_column_int64(s, 0)),
                                      type: UInt8(clamping: sqlite3_column_int(s, 1)),
                                      payloadHex: String(cString: sqlite3_column_text(s, 2))))
        }
        return items.reversed()
    }

    func saveReading(_ sample: HeartReading) throws {
        try statement("INSERT INTO readings VALUES(?,?,?,?)") { s in
            sqlite3_bind_double(s, 1, sample.observed.timeIntervalSince1970)
            sqlite3_bind_int(s, 2, Int32(sample.feature.rawValue))
            sqlite3_bind_text(s, 3, sample.hex, -1, Self.transient)
            sqlite3_bind_int(s, 4, Int32(sample.bpm))
            guard sqlite3_step(s) == SQLITE_DONE else { throw Failure.storage }
        }
    }

    func startActivity(_ kind: Metric, at date: Date) throws {
        guard kind.activityName != nil else { throw Failure.incomplete }
        try execute("""
            INSERT INTO activities(start,kind,first_tick)
            SELECT \(date.timeIntervalSince1970),\(kind == .walk ? 1 : 2),checkpoint FROM sync WHERE singleton=1
            """)
    }

    func endActivity(at date: Date) throws {
        try execute("""
            UPDATE activities SET end=\(date.timeIntervalSince1970),
              last_tick=(SELECT checkpoint FROM sync WHERE singleton=1) WHERE end IS NULL
            """)
    }

    func activities() throws -> [ActivityLog] {
        var result = [ActivityLog]()
        try rows("SELECT start,kind,first_tick,end,last_tick FROM activities ORDER BY start DESC") { s in
            let active = sqlite3_column_type(s, 3) == SQLITE_NULL
            result.append(ActivityLog(kind: sqlite3_column_int(s, 1) == 1 ? .walk : .workout,
                start: Date(timeIntervalSince1970: sqlite3_column_double(s, 0)),
                firstBoundary: UInt32(clamping: sqlite3_column_int64(s, 2)),
                end: active ? nil : Date(timeIntervalSince1970: sqlite3_column_double(s, 3)),
                lastBoundary: active ? nil : UInt32(clamping: sqlite3_column_int64(s, 4))))
        }
        return result
    }

    func readings(from: Double = 0, until: Double = 1e12, limit: Int? = nil, feature: RingFeature? = nil) throws -> [HeartReading] {
        var samples = [HeartReading]()
        let bound = limit.map { " LIMIT " + String(max($0,0)) } ?? ""
        let predicate = feature.map { " AND feature=\($0.rawValue)" } ?? ""
        try rows("SELECT observed,feature,body,bpm FROM readings WHERE observed>=\(from) AND observed<\(until)\(predicate) ORDER BY observed DESC" + bound) { s in
            guard let feature = RingFeature(rawValue: UInt8(clamping: sqlite3_column_int(s, 1))) else { return }
            samples.append(HeartReading(observed: Date(timeIntervalSince1970: sqlite3_column_double(s, 0)),
                           feature: feature, hex: String(cString: sqlite3_column_text(s, 2)), bpm: Int(sqlite3_column_int(s, 3))))
        }
        return samples.reversed()
    }
}

struct HeartReading: Hashable {
    let observed: Date
    let feature: RingFeature
    let hex: String
    let bpm: Int
}

extension RingArchive {
    // Version 1 adds a rebuildable numerical index. Original records stay immutable.
    // Version 0 was the first on-device build, with tick-only history.
    private func migrate() throws {
        var version: Int32 = 0
        try rows("PRAGMA user_version") { version = sqlite3_column_int($0, 0) }
        guard version <= 3 else { throw Failure.storage }
        if version == 1 || version == 2 {
            // Existing installs already have raw history and all other
            // indexes. Backfill just the new series in the same transaction.
            try execute("BEGIN IMMEDIATE")
            do {
                try reindexSteps(from: 0, through: .max)
                try execute("PRAGMA user_version=3")
                try execute("COMMIT")
            } catch {
                try? execute("ROLLBACK")
                throw error
            }
            return
        }
        guard version == 0 else { return }
        try execute("BEGIN IMMEDIATE")
        do {
            try execute("""
                CREATE TABLE mapping(id INTEGER PRIMARY KEY, origin REAL NOT NULL);
                INSERT INTO mapping SELECT 1,updated-checkpoint/10.0 FROM sync
                    WHERE checkpoint>0 AND updated IS NOT NULL;
                CREATE TABLE polls(observed REAL PRIMARY KEY, level INTEGER);
                INSERT INTO polls SELECT updated,battery FROM sync WHERE updated IS NOT NULL;
                CREATE TABLE points(
                    channel INTEGER NOT NULL, tick INTEGER NOT NULL, total REAL NOT NULL,
                    n INTEGER NOT NULL, low REAL NOT NULL, high REAL NOT NULL,
                    PRIMARY KEY(channel,tick)) WITHOUT ROWID;
                CREATE INDEX records_by_type ON records(tag,tick);
                CREATE TABLE counts(tag INTEGER PRIMARY KEY, n INTEGER NOT NULL);
                """)
            try index(records())
            try execute("PRAGMA user_version=3")
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func index(_ items: [SensorRecord]) throws {
        guard !items.isEmpty else { return }
        let sql = """
            INSERT INTO points VALUES(?,?,?,?,?,?)
            ON CONFLICT(channel,tick) DO UPDATE SET total=total+excluded.total,n=n+excluded.n,
                low=min(low,excluded.low),high=max(high,excluded.high)
            """
        try statement(sql) { s in
            for item in items {
                var fields = item.measurements
                fields[.captures] = [1]
                for (series, numbers) in fields {
                    guard let low = numbers.min(), let high = numbers.max() else { continue }
                    sqlite3_reset(s)
                    sqlite3_bind_int(s, 1, Int32(series.rawValue))
                    sqlite3_bind_int64(s, 2, Int64(item.ringTicks))
                    sqlite3_bind_double(s, 3, numbers.reduce(0,+))
                    sqlite3_bind_int64(s, 4, Int64(numbers.count))
                    sqlite3_bind_double(s, 5, low)
                    sqlite3_bind_double(s, 6, high)
                    guard sqlite3_step(s) == SQLITE_DONE else { throw Failure.storage }
                }
            }
        }
        for (tag, records) in Dictionary(grouping: items, by: \.type) {
            try execute("INSERT INTO counts VALUES(\(tag),\(records.count)) ON CONFLICT(tag) DO UPDATE SET n=n+excluded.n")
        }
        // A pair may straddle two pages, and either half can arrive first.
        let parts = items.filter { $0.type == 0x7e || $0.type == 0x7f }.map { Int64($0.ringTicks) }
        if let first = parts.min(), let last = parts.max() {
            try execute("""
                INSERT OR IGNORE INTO points
                SELECT \(Signal.gait.rawValue),a.tick,1,1,1,1 FROM records a JOIN records b ON b.tick=a.tick+1
                WHERE a.tag=126 AND b.tag=127 AND a.tick BETWEEN \(first-1) AND \(last)
                AND length(a.body)=28 AND length(b.body)=28
                """)
        }
        let changed = items.filter { [0x47, 0x50, 0x7e, 0x7f].contains($0.type) }.map { Int64($0.ringTicks) }
        if let first = changed.min(), let last = changed.max() {
            try reindexSteps(from: UInt32(clamping: first - StepEstimate.context),
                             through: UInt32(clamping: last + StepEstimate.context))
        }
    }

    // Read context outside the replacement interval. Late motion or a
    // cross-page gait pair can change a previously isolated window.
    private func reindexSteps(from first: UInt32, through last: UInt32) throws {
        let records = try records(from: UInt32(clamping: Int64(first) - StepEstimate.context),
                                  through: UInt32(clamping: Int64(last) + StepEstimate.context), kind: .walk)
        let values = StepEstimate.windows(in: records, calibration: stepCalibration)
        let code = Signal.steps.rawValue
        try execute("DELETE FROM points WHERE channel=\(code) AND tick BETWEEN \(first) AND \(last)")
        try statement("INSERT INTO points VALUES(\(code),?1,?2,1,?2,?2)") { s in
            for (tick, steps) in values where (first...last).contains(tick) {
                sqlite3_reset(s)
                sqlite3_bind_int64(s, 1, Int64(tick))
                sqlite3_bind_int64(s, 2, Int64(steps))
                guard sqlite3_step(s) == SQLITE_DONE else { throw Failure.storage }
            }
        }
    }

    // Only calibrate a verified continuous walk with activity coverage.
    // Recompute from unscaled data so a replay can never compound the factor.
    func calibrateSteps(in interval: DateInterval, measured: Int) throws -> Int? {
        guard let epoch, (40...5000).contains(measured) else { return nil }
        let first = UInt32(clamping: Int64((interval.start.timeIntervalSince1970 - epoch)*10))
        let last = UInt32(clamping: Int64((interval.end.timeIntervalSince1970 - epoch)*10))
        let context = try records(from: UInt32(clamping:Int64(first)-StepEstimate.context),
                                  through: UInt32(clamping:Int64(last)+StepEstimate.context), kind:.walk)
        let model = StepEstimate.evaluate(context)
        let ticks = model.steps.keys.filter { (first...last).contains($0) && (model.steps[$0] ?? 0) > 0 }.sorted()
        let levels = ticks.compactMap { model.activity[$0] }
        guard ticks.count >= 2, levels.count == ticks.count, levels.allSatisfy({ (3..<6).contains($0) }),
              zip(ticks, ticks.dropFirst()).allSatisfy({ (260...340).contains($1-$0) }) else { return nil }
        let baseline = ticks.reduce(0) { $0 + (model.steps[$1] ?? 0) }
        guard (0.7...1.4).contains(Double(measured) / Double(baseline)) else { return nil }
        let activity = levels.reduce(0,+) / Double(levels.count)
        let calibration = StepEstimate.Calibration(measured:measured, baseline:baseline, activity:activity)
        let corrected = StepEstimate.windows(in: context, calibration:calibration)
        let result = ticks.reduce(0) { $0 + (corrected[$1] ?? 0) }
        let previous = stepCalibration
        try execute("BEGIN IMMEDIATE")
        do {
            try execute("INSERT OR REPLACE INTO step_calibration VALUES(1,\(first),\(last),\(measured),\(baseline),\(activity))")
            stepCalibration = calibration
            try reindexSteps(from:0,through:.max)
            try execute("COMMIT")
        } catch {
            stepCalibration = previous
            try? execute("ROLLBACK")
            throw error
        }
        return result
    }

    func estimatedSteps(in session: ActivityLog) throws -> Int? {
        let last = session.lastBoundary ?? .max
        var result: Int?
        try rows("""
            SELECT sum(total) FROM points WHERE channel=\(Signal.steps.rawValue)
            AND tick>\(session.firstBoundary) AND tick<=\(last)
            """) { s in
            if sqlite3_column_type(s, 0) != SQLITE_NULL { result = Int(sqlite3_column_int64(s, 0)) }
        }
        return result
    }

    func counts() throws -> [UInt8:Int] {
        var result = [UInt8:Int]()
        try rows("SELECT tag,n FROM counts") {
            result[UInt8(clamping: sqlite3_column_int($0,0))] = Int(sqlite3_column_int64($0,1))
        }
        return result
    }

    // Group from the full archive before applying the selected date range.
    // An extra packet arriving later can bridge two runs without a reindex.
    private static let opticalStarts = """
        SELECT DISTINCT r.tick tick FROM records r WHERE r.tag=129 AND NOT EXISTS (
            SELECT 1 FROM records p WHERE p.tag=129 AND p.tick<r.tick
            AND p.tick>r.tick-\(OpticalTrace.separation))
        """

    func opticalStarts(in period: DateInterval) throws -> [UInt32] {
        guard let epoch else { return [] }
        let from = (period.start.timeIntervalSince1970-epoch)*10
        let until = (period.end.timeIntervalSince1970-epoch)*10
        var starts = [UInt32]()
        try rows("\(Self.opticalStarts) AND r.tick>=\(from) AND r.tick<\(until) ORDER BY r.tick DESC") { s in
            starts.append(UInt32(clamping:sqlite3_column_int64(s,0)))
        }
        return starts
    }

    func opticalTrace(start: UInt32) throws -> OpticalTrace {
        var trace = OpticalTrace(start:start)
        try statement("SELECT tick,body FROM records WHERE tag=129 AND tick>=\(start) ORDER BY tick,body") { s in
            while true {
                let code = sqlite3_step(s)
                if code == SQLITE_DONE { break }
                guard code == SQLITE_ROW else { throw Failure.storage }
                let record = SensorRecord(ringTicks:UInt32(clamping:sqlite3_column_int64(s,0)),type:0x81,
                                          payloadHex:String(cString:sqlite3_column_text(s,1)))
                if !trace.append(record) { break }
            }
        }
        return trace
    }

    // A short walk or workout can fit inside a single daily bucket. Re-query
    // that part of the day with finer buckets, even if it ended hours ago.
    // Keep the original trend for totals and the full chart.
    func refinedPreview(for day: Trend) throws -> Trend? {
        guard day.horizon == .day, day.count > day.points.count,
              let first = day.points.first, let last = day.points.last else { return nil }
        let interval = day.horizon.interval
        let span = last.date.timeIntervalSince(first.date) + interval
        guard span <= Horizon.hour.span else { return nil }
        let scale: Horizon = span <= Horizon.recent.span ? .recent : .hour
        let end = min(day.end, max(day.start.addingTimeInterval(scale.span), last.date.addingTimeInterval(interval/2)))
        let fine = try trend(day.signal, horizon:scale, end:end, compare:false)
        guard fine.count == day.count, fine.points.count > day.points.count else { return nil }
        return fine
    }

    // Timestamps of the records remain relative, so correcting the clock later
    // requires only an updated mapping. The phone clock is used for battery polls.
    func trend(_ signal: Signal, horizon: Horizon, end: Date, compare: Bool = true) throws -> Trend {
        let phoneTime = signal == .charge || signal == .workoutPulse
        let scale = phoneTime ? 1.0 : 10.0
        let begin = end.timeIntervalSince1970 - horizon.span
        let lower = (begin - (phoneTime ? 0 : epoch ?? 0)) * scale
        let upper = lower + horizon.span * scale
        let step = horizon.interval * scale
        let source: String
        switch signal {
        case .charge:
            source = "(SELECT observed tick,level total,1 n,level low,level high FROM polls WHERE level IS NOT NULL)"
        case .workoutPulse:
            source = "(SELECT observed tick,bpm total,1 n,bpm low,bpm high FROM readings WHERE feature=\(RingFeature.workout.rawValue))"
        case .optical:
            source = "(SELECT tick,1 total,1 n,1 low,1 high FROM (\(Self.opticalStarts)))"
        default: source = "points"
        }
        let predicate = source == "points" ? "channel=\(signal.rawValue) AND " : ""
        let first = compare ? lower - horizon.span * scale : lower
        let sql = """
            SELECT CAST((tick-(\(first)))/\(step) AS INTEGER),sum(total),sum(n),min(low),max(high)
            FROM \(source) WHERE \(predicate) tick>=\(first) AND tick<\(upper) GROUP BY 1 ORDER BY 1
            """
        var points = [Bucket]()
        var previousSum = 0.0, previousCount = 0, previousBins = 0
        try rows(sql) { s in
            let i = Int(sqlite3_column_int(s,0)) - (compare ? horizon.bins : 0)
            let sum = sqlite3_column_double(s,1), n = Int(sqlite3_column_int64(s,2))
            guard n > 0 else { return }
            if i < 0 {
                previousSum += sum
                previousCount += n
                previousBins += 1
                return
            }
            let date = Date(timeIntervalSince1970: begin + (Double(i)+0.5)*horizon.interval)
            let value = signal.isTotal ? sum : sum/Double(n)
            let low = signal.isTotal ? value : sqlite3_column_double(s,3)
            let high = signal.isTotal ? value : sqlite3_column_double(s,4)
            points.append(Bucket(date: date, value: value, low: low, high: high, count: n))
        }
        let previous = previousBins < 3 ? nil : (signal.isTotal ? previousSum : previousSum/Double(previousCount))
        return Trend(signal: signal, horizon: horizon, end: end, points: points, previous: previous)
    }
}

extension RingArchive {
    // Streaming, consistent SQLite snapshot for a user-initiated local export.
    func snapshot(to destination: URL) throws {
        try statement("VACUUM INTO ?") { stmt in
            sqlite3_bind_text(stmt, 1, destination.path, -1, Self.transient)
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw Failure.storage }
        }
    }

    func records(in interval: DateInterval, limit: Int? = nil, kind: Metric = .all, signal: Signal? = nil) throws -> [SensorRecord] {
        guard let epoch else { return [] }
        let first = Int64(ceil((interval.start.timeIntervalSince1970 - epoch) * 10))
        let last = Int64(ceil((interval.end.timeIntervalSince1970 - epoch) * 10))-1
        guard last >= first, last >= 0 else { return [] }
        return try records(from: UInt32(clamping: first), through: UInt32(clamping: last), limit: limit, kind: kind, signal: signal)
    }

    func readings(in interval: DateInterval, limit: Int? = nil, feature: RingFeature? = nil) throws -> [HeartReading] {
        try readings(from: interval.start.timeIntervalSince1970, until: interval.end.timeIntervalSince1970, limit: limit, feature: feature)
    }
}
