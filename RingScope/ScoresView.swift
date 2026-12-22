import SwiftUI

struct ScoresView: View {
    @ObservedObject var link: RingLink
    @Environment(\.dismiss) private var dismiss
    @State private var report: ScoreReport?
    @State private var failed = false

    var body: some View {
        NavigationView {
            List {
                if let report {
                    Section("Daily scores") {
                        row("Sleep", report.sleep.map { "\($0)" } ?? "No recent night")
                        row("Readiness", report.readiness.map { "\($0)" } ?? "Needs 3 earlier nights")
                        row("Activity today", report.activity.map { "\($0)" } ?? "Not enough data")
                        row("Steps today (estimate)", "\(report.today.steps)")
                        row("Active minutes today", "\(report.today.activeMinutes)")
                    }
                    Section {
                        if let night = report.night {
                            row("Asleep", duration(night.asleep))
                            row("Awake in bed", duration(night.awake))
                            row("Light", duration(night.light))
                            row("Deep", duration(night.deep))
                            row("REM", duration(night.rem))
                        }
                        row("Sleep debt (recorded nights, 14 max)", report.nightsRecorded > 0 ? duration(report.debt) : "No nights yet")
                        row("Body clock: usual mid-sleep", report.usualMidpoint.map(clock) ?? "No nights yet")
                        if let middle = report.usualMidpoint {
                            row("Bedtime for 8 h sleep", clock((middle - Scores.sleepNeed / 2 + 1440).truncatingRemainder(dividingBy: 1440)))
                        }
                    } header: { Text("Sleep analysis") } footer: {
                        Text("Stages are a rough guess from movement and pulse.")
                    }
                    Section("Stress") {
                        row("Today", report.stressToday.score.map { "\($0) / 100" } ?? "Not enough data")
                        if report.stressToday.total > 0 {
                            row("Calm / raised / high", "\(report.stressToday.calm) / \(report.stressToday.moderate) / \(report.stressToday.high)")
                        }
                        row("Cumulative (14 days)", report.cumulativeStress.map { "\($0) / 100" } ?? "Needs 5 days")
                        row("Resilience", report.resilience ?? "Needs more days")
                    }
                    Section {
                        Text("These are RingScope’s own experimental estimates, not Oura’s scores, and not medical information. A raised pulse can come from caffeine, heat, illness or activity, not only stress.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } else if failed {
                    Text("No ring history to score yet. Sync, then open this again.")
                } else {
                    ProgressView()
                }
            }
            .navigationTitle("Scores")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .onAppear(perform: load)
        }
        .navigationViewStyle(.stack)
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value).foregroundStyle(.secondary).monospacedDigit()
        }
    }
    private func duration(_ minutes: Double) -> String { "\(Int(minutes) / 60)h \(Int(minutes) % 60)m" }
    private func clock(_ minutes: Double) -> String {
        let date = Calendar.current.date(bySettingHour: Int(minutes) / 60, minute: Int(minutes) % 60, second: 0, of: Date()) ?? Date()
        return date.formatted(date: .omitted, time: .shortened)
    }

    private func load() {
        guard let archive = link.archive, let epoch = archive.epoch else { failed = true; return }
        let now = Date()
        let from = max(0, (now.timeIntervalSince1970 - 30 * 86400 - epoch) * 10)
        do {
            // Read on the main thread (the archive is not thread safe), score off it.
            let records = try archive.records(from: UInt32(clamping: Int64(from)))
            guard !records.isEmpty else { failed = true; return }
            let calibration = archive.stepCalibration
            DispatchQueue.global(qos: .userInitiated).async {
                let steps = StepEstimate.windows(in: records, calibration: calibration)
                let result = ScoreReport.build(records: records, epoch: epoch, now: now, steps: steps)
                DispatchQueue.main.async { report = result }
            }
        } catch { failed = true }
    }
}
