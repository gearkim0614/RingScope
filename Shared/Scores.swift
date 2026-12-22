import Foundation

// Experimental estimates from ring records. These are RingScope's own simple
// formulas, not Oura's, and have not been validated against any reference.

struct NightSummary {
    let start: Date
    let end: Date
    var inBed: Double          // minutes
    var asleep: Double         // minutes
    var light = 0.0, deep = 0.0, rem = 0.0, awake = 0.0
    var pulse: Double?         // 10th percentile of night pulse
    var hrv: Double?
    var breathing: Double?
    var temperature: Double?
    var efficiency: Double { inBed > 0 ? asleep / inBed : 0 }
    var midpoint: Date { start.addingTimeInterval(end.timeIntervalSince(start) / 2) }
}

struct DaySummary {
    var steps = 0
    var activeMinutes = 0      // 3 MET or above
    var recordedMinutes = 0
}

struct StressSummary {
    var calm = 0, moderate = 0, high = 0   // 15 minute windows
    var total: Int { calm + moderate + high }
    var score: Int? { total >= 4 ? (moderate * 50 + high * 100) / total : nil }
}

enum Scores {
    static let sleepNeed = 480.0   // minutes
    static let stepGoal = 8000.0
    static let baselineNights = 3

    static func clamp(_ v: Double) -> Double { min(100, max(0, v)) }
    static func mean(_ v: [Double]) -> Double? { v.isEmpty ? nil : v.reduce(0, +) / Double(v.count) }
    static func percentile(_ v: [Double], _ p: Double) -> Double? {
        guard !v.isEmpty else { return nil }
        let s = v.sorted()
        return s[Int((Double(s.count - 1) * p).rounded())]
    }

    // MARK: Sleep

    /// Bedtime windows in ring ticks, with overlapping copies merged.
    static func bedtimes(_ records: [SensorRecord]) -> [ClosedRange<Int64>] {
        let windows: [ClosedRange<Int64>] = records.compactMap { item in
            let b = item.bytes
            guard item.type == 0x76, b.count >= 8 else { return nil }
            func value(_ i: Int) -> Int64 { (0..<4).reduce(Int64(0)) { $0 + (Int64(b[i + $1]) << (8 * $1)) } }
            let a = value(0), z = value(4)
            guard z > a, z - a <= 864_000 else { return nil }
            return a...z
        }.sorted { $0.lowerBound < $1.lowerBound }
        var merged: [ClosedRange<Int64>] = []
        for w in windows {
            if let last = merged.last, w.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound...max(last.upperBound, w.upperBound)
            } else { merged.append(w) }
        }
        return merged
    }

    static func night(_ window: ClosedRange<Int64>, records: [SensorRecord], epoch: TimeInterval) -> NightSummary {
        let minutes = max(1, Int((window.upperBound - window.lowerBound) / 600))
        var motion = [Int](repeating: 0, count: minutes)
        var pulse = [[Double]](repeating: [], count: minutes)
        var hrv: [Double] = [], breathing: [Double] = [], temperature: [Double] = []
        for item in records where window.contains(Int64(item.ringTicks)) {
            let i = min(minutes - 1, Int((Int64(item.ringTicks) - window.lowerBound) / 600))
            let m = item.measurements
            motion[i] = min(60, motion[i] + Int(m[.motion]?.first ?? 0))
            pulse[i] += m[.nightPulse] ?? m[.pulse] ?? []
            hrv += m[.variability] ?? []
            breathing += m[.breathing] ?? []
            temperature += (m[.temperature] ?? []).filter { (28...42).contains($0) }
        }
        func date(_ tick: Int64) -> Date { Date(timeIntervalSince1970: epoch + Double(tick) / 10) }
        var night = NightSummary(start: date(window.lowerBound), end: date(window.upperBound),
                                 inBed: Double(minutes), asleep: 0)
        let all = pulse.flatMap { $0 }
        night.pulse = percentile(all, 0.1)
        night.hrv = mean(hrv)
        night.breathing = mean(breathing)
        night.temperature = percentile(temperature, 0.5)
        let low = percentile(all, 0.3), high = percentile(all, 0.7)
        // Stages are a rough guess from movement and pulse.
        for i in 0..<minutes {
            if motion[i] >= 10 { night.awake += 1; continue }
            let near = max(0, i - 5)...min(minutes - 1, i + 5)
            let still = near.allSatisfy { motion[$0] == 0 }
            let beat = mean(near.flatMap { pulse[$0] })
            if still, let beat, let low, beat <= low { night.deep += 1 }
            else if still, i > 60, let beat, let high, beat >= high { night.rem += 1 }
            else { night.light += 1 }
        }
        night.asleep = night.light + night.deep + night.rem
        return night
    }

    static func sleepScore(_ night: NightSummary, usualMidpoint: Double?, calendar: Calendar = .current) -> Int {
        let duration = clamp(night.asleep / sleepNeed * 100)
        let efficiency = clamp((night.efficiency - 0.6) / 0.3 * 100)
        var timing = 100.0
        if let usualMidpoint {
            let gap = circularGap(clockMinutes(night.midpoint, calendar), usualMidpoint)
            timing = clamp(100 - max(0, gap - 30) / 1.5)
        }
        return Int((duration * 0.6 + efficiency * 0.25 + timing * 0.15).rounded())
    }

    /// Minutes of sleep missed over the recorded nights given (up to 14).
    static func sleepDebt(_ nights: [NightSummary]) -> Double {
        nights.suffix(14).reduce(0) { $0 + max(0, sleepNeed - $1.asleep) }
    }

    // MARK: Body clock

    static func clockMinutes(_ date: Date, _ calendar: Calendar = .current) -> Double {
        let c = calendar.dateComponents([.hour, .minute], from: date)
        return Double((c.hour ?? 0) * 60 + (c.minute ?? 0))
    }
    static func circularGap(_ a: Double, _ b: Double) -> Double {
        let d = abs(a - b).truncatingRemainder(dividingBy: 1440)
        return min(d, 1440 - d)
    }
    /// Average time of day that also works across midnight.
    static func circularMean(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let angles = values.map { $0 / 1440 * 2 * Double.pi }
        let a = atan2(angles.map { sin($0) }.reduce(0, +), angles.map { cos($0) }.reduce(0, +))
        return (a / (2 * Double.pi) * 1440 + 1440).truncatingRemainder(dividingBy: 1440)
    }

    // MARK: Readiness

    /// Compares the latest night with earlier ones. Nil until there is a baseline.
    static func readiness(_ night: NightSummary, earlier: [NightSummary], sleep: Int) -> Int? {
        let base = Array(earlier.suffix(14))
        guard base.count >= baselineNights else { return nil }
        var parts = [Double(sleep)]
        if let v = night.pulse, let b = mean(base.compactMap { $0.pulse }) { parts.append(clamp(80 - (v - b) * 5)) }
        if let v = night.hrv, let b = mean(base.compactMap { $0.hrv }), b > 0 { parts.append(clamp(80 + (v - b) / b * 100)) }
        if let v = night.temperature, let b = mean(base.compactMap { $0.temperature }) { parts.append(clamp(90 - abs(v - b) * 40)) }
        if let v = night.breathing, let b = mean(base.compactMap { $0.breathing }) { parts.append(clamp(90 - abs(v - b) * 20)) }
        guard parts.count >= 3, let score = mean(parts) else { return nil }
        return Int(score.rounded())
    }

    // MARK: Activity

    static func day(_ records: [SensorRecord], ticks: ClosedRange<Int64>, steps: [UInt32: Int]) -> DaySummary {
        var day = DaySummary()
        day.steps = steps.filter { ticks.contains(Int64($0.key)) }.values.reduce(0, +)
        var met: [Int64: Double] = [:]
        for item in records where item.type == 0x50 {
            let bytes = item.bytes
            for (offset, raw) in bytes.dropFirst().reversed().enumerated() where raw > 0 && raw != 255 {
                let end = Int64(item.ringTicks) - Int64(offset * 600)
                guard ticks.contains(end) else { continue }
                met[end / 600] = raw < 128 ? Double(raw) / 10 : 12.8 + Double(raw - 128) / 5
            }
        }
        day.recordedMinutes = met.count
        day.activeMinutes = met.values.filter { $0 >= 3 }.count
        return day
    }

    static func activityScore(_ day: DaySummary) -> Int? {
        guard day.recordedMinutes >= 60 else { return nil }
        let steps = clamp(Double(day.steps) / stepGoal * 100)
        let active = clamp(Double(day.activeMinutes) / 30 * 100)
        return Int((steps * 0.5 + active * 0.5).rounded())
    }

    // MARK: Stress

    /// Raised pulse while nearly still, compared with resting pulse.
    static func stress(_ records: [SensorRecord], ticks: ClosedRange<Int64>, resting: Double,
                       asleep: [ClosedRange<Int64>]) -> StressSummary {
        var pulse: [Int64: [Double]] = [:]
        var motion: [Int64: Int] = [:]
        for item in records {
            let tick = Int64(item.ringTicks)
            guard ticks.contains(tick), !asleep.contains(where: { $0.contains(tick) }) else { continue }
            let m = item.measurements
            pulse[tick / 9000, default: []] += m[.pulse] ?? []
            motion[tick / 9000, default: 0] += Int(m[.motion]?.first ?? 0)
        }
        var summary = StressSummary()
        for (window, values) in pulse {
            guard motion[window, default: 0] < 60, let beat = percentile(values, 0.5) else { continue }
            let rise = beat - resting
            if rise < 15 { summary.calm += 1 }
            else if rise < 30 { summary.moderate += 1 }
            else { summary.high += 1 }
        }
        return summary
    }

    /// Recent stress load. Needs at least five scored days.
    static func cumulativeStress(_ daily: [Int]) -> Int? {
        let recent = daily.suffix(14)
        guard recent.count >= 5 else { return nil }
        return recent.reduce(0, +) / recent.count
    }

    /// Recovery set against stress load.
    static func resilience(readiness: [Int], stress: [Int]) -> String? {
        guard readiness.count >= 5, let load = cumulativeStress(stress) else { return nil }
        let recent = readiness.suffix(14)
        let balance = recent.reduce(0, +) / recent.count - load / 2
        if balance >= 65 { return "Strong" }
        if balance >= 50 { return "Solid" }
        if balance >= 35 { return "Adequate" }
        return "Limited"
    }
}

struct ScoreReport {
    var night: NightSummary?
    var sleep: Int?
    var readiness: Int?
    var nightsRecorded = 0
    var debt: Double = 0
    var usualMidpoint: Double?
    var activity: Int?
    var today = DaySummary()
    var stressToday = StressSummary()
    var cumulativeStress: Int?
    var resilience: String?

    static func build(records: [SensorRecord], epoch: TimeInterval, now: Date,
                      steps: [UInt32: Int], calendar: Calendar = .current) -> ScoreReport {
        var report = ScoreReport()
        func tick(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 - epoch) * 10) }
        let windows = Scores.bedtimes(records)
        // One main sleep (the longest, three hours or more) per wake-up day.
        var main: [Date: ClosedRange<Int64>] = [:]
        for w in windows where w.upperBound - w.lowerBound >= 108_000 {
            let key = calendar.startOfDay(for: Date(timeIntervalSince1970: epoch + Double(w.upperBound) / 10))
            if let old = main[key], old.count >= w.count { continue }
            main[key] = w
        }
        var nights: [NightSummary] = [], readiness: [Int] = [], stress: [Int] = []
        for key in main.keys.sorted() {
            guard let w = main[key] else { continue }
            let night = Scores.night(w, records: records, epoch: epoch)
            let usual = Scores.circularMean(nights.suffix(14).map { Scores.clockMinutes($0.midpoint, calendar) })
            let sleep = Scores.sleepScore(night, usualMidpoint: usual, calendar: calendar)
            let ready = Scores.readiness(night, earlier: nights, sleep: sleep)
            if let ready { readiness.append(ready) }
            nights.append(night)
            // Only show a score as current if the night ended today or yesterday.
            if now.timeIntervalSince(night.end) < 36 * 3600 {
                report.night = night
                report.sleep = sleep
                report.readiness = ready
            }
        }
        report.nightsRecorded = nights.count
        report.debt = Scores.sleepDebt(nights)
        report.usualMidpoint = Scores.circularMean(nights.suffix(14).map { Scores.clockMinutes($0.midpoint, calendar) })

        let resting = Scores.percentile(nights.suffix(14).compactMap { $0.pulse }, 0.5)
        let startToday = calendar.startOfDay(for: now)
        for back in stride(from: 13, through: 0, by: -1) {
            guard let start = calendar.date(byAdding: .day, value: -back, to: startToday) else { continue }
            let low = tick(start), high = min(tick(now), low + 863_999)
            guard high > low else { continue }
            if let resting {
                let summary = Scores.stress(records, ticks: low...high, resting: resting, asleep: windows)
                if let score = summary.score { stress.append(score) }
                if back == 0 { report.stressToday = summary }
            }
            if back == 0 {
                report.today = Scores.day(records, ticks: low...high, steps: steps)
                report.activity = Scores.activityScore(report.today)
            }
        }
        report.cumulativeStress = Scores.cumulativeStress(stress)
        report.resilience = Scores.resilience(readiness: readiness, stress: stress)
        return report
    }
}
