import SwiftUI
import UniformTypeIdentifiers

private struct MetricsCSV: FileDocument {
    static let readableContentTypes: [UTType] = [.commaSeparatedText]
    let records: [SensorRecord]
    let readings: [HeartReading]
    let epoch: TimeInterval?

    init(_ records: [SensorRecord], _ readings: [HeartReading], epoch: TimeInterval?) {
        self.epoch = epoch
        self.records = records
        self.readings = readings
    }
    init(configuration: ReadConfiguration) throws { throw CocoaError(.fileReadUnsupportedScheme) }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(SensorRecord.export(records, readings: readings, epoch: epoch).utf8))
    }
}

// Own the time range above the sheet / split view boundary so changing
// displays keeps the same chart, selected signal and history page.
struct MetricFilter {
    var horizon: Horizon = .day
    var series: Signal?
    var offset = 0
    var initialized = false
    var recording: UInt32?
}

struct MetricView: View {
    let kind: Metric
    @ObservedObject var link: RingLink
    @Binding var filter: MetricFilter
    var embedded = false
    private var horizon: Horizon { filter.horizon }
    private var offset: Int { filter.offset }
    private var series: Signal? { filter.series }
    @State private var trend: Trend?
    @State private var rows = [SensorRecord]()
    @State private var readings = [HeartReading]()
    @State private var starts: [UInt32] = []
    @State private var trace: OpticalTrace?
    @State private var traceDate: Date?
    @State private var displayLimit = 1000
    @State private var error = false
    @State private var exporting = false
    @State private var snapshot: LocalSnapshot?
    @State private var saving = false
    @State private var exportFailed = false

    private var channel: Signal { series ?? kind.signals[0] }
    private var selectedTime: String {
        guard let trend else { return "" }
        let format: Date.FormatStyle = horizon.span <= 86400 ? .dateTime.month().day().hour().minute() : .dateTime.year().month().day()
        return trend.start.formatted(format) + " – " + trend.end.formatted(format)
    }

    private var emptyHint: String? {
        if offset > 0 { return "Try another period or a wider time range." }
        if let feature = channel.recording, link.modes[feature] == 0 {
            return "\(feature.label) is off. You can change it in Ring settings."
        }
        switch channel {
        case .oxygen: return "Wear your ring for a full night. Check again after more than three hours of sleep."
        case .optical: return "Wear the ring overnight. Waveforms will appear when the ring saves an optical recording."
        case .workoutPulse: return "The ring hasn’t reported a workout BPM in this period. You can also check recorded beats in a saved session."
        case .nightPulse,.variability,.breathing: return "Wear your ring overnight and sync in the morning."
        default: return nil
        }
    }

    private func loadTrace(_ start: UInt32) throws {
        if let store = link.archive, let epoch = store.epoch {
            trace = try store.opticalTrace(start:start)
            traceDate = Date(timeIntervalSince1970:epoch + Double(start)/10)
        }
        #if DEBUG && targetEnvironment(simulator)
        previewTrace(start)
        #endif
    }

    #if DEBUG && targetEnvironment(simulator)
    private func previewTrace(_ start: UInt32) {
        guard link.archive == nil, CommandLine.arguments.contains("-previewRing") else { return }
        var sample = OpticalTrace(start:start)
        for i in 0..<420 {
            let x = Double(i) / 9.0
            let beat = pow((sin(x)+1)/2, 3.5) * 180 + sin(2*x-0.4)*16 + sin(0.2*x)*8
            let value = 15000 + Int(beat)
            let raw = String(format:"80%02x%02x00",value%256,value/256)
            _ = sample.append(SensorRecord(ringTicks:start+UInt32(i),type:0x81,payloadHex:raw))
        }
        trace = sample
        if let index = starts.firstIndex(of:start), let points = trend?.points, points.indices.contains(index) {
            traceDate = points[points.count-1-index].date
        }
    }
    #endif

    @ViewBuilder private var recordingStatus: some View {
        if let feature = channel.recording, let mode = link.modes[feature], offset == 0,
           (channel != .pulse || !link.streaming) {
            HStack {
                Label(feature == .daytime ? feature.label : "Recording mode",systemImage:kind.glyph).foregroundStyle(kind.color)
                Spacer()
                Text([0:"Off",1:"Automatic",2:"On demand",3:"Live"][Int(mode)] ?? "Unknown")
                    .foregroundStyle(.secondary)
            }.font(.subheadline)
        }
    }

    @ViewBuilder private var waveform: some View {
        if channel == .optical, let trace, let traceDate, let index = starts.firstIndex(of:trace.start) {
            VStack(alignment:.leading,spacing:4) {
                OpticalWaveform(trace:trace,when:traceDate,position:index,count:starts.count) { direction in
                    let target = index + direction
                    guard starts.indices.contains(target) else { return }
                    do {
                        try loadTrace(starts[target])
                        filter.recording = starts[target]
                    } catch { self.error = true }
                }
                if trace.samples.count >= 2 {
                    Text("Drag to inspect reflected light in raw sensor counts.").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func refresh() {
        guard let store = link.archive else {
            #if DEBUG && targetEnvironment(simulator)
            trend = link.overview[channel]
            if channel == .optical, trend?.points.isEmpty == false {
                starts = [4000,3000,2000]
                previewTrace(filter.recording ?? 4000)
            }
            #endif
            return
        }
        do {
            let end = Date().addingTimeInterval(1 - Double(offset)*horizon.span)
            let period = DateInterval(start: end.addingTimeInterval(-horizon.span), end: end)
            let result = try store.trend(channel, horizon: horizon, end: end)
            if channel == .optical {
                starts = try store.opticalStarts(in:period)
                let prior = filter.recording.flatMap { starts.contains($0) ? $0 : nil }
                if let start = prior ?? starts.first { try loadTrace(start) }
                else { trace = nil; traceDate = nil }
            }
            let library = kind == .all || kind == .sensors
            let records = kind == .walk ? [] : try store.records(in: period, limit: displayLimit+1,
                kind: library ? kind : .all, signal: library ? nil : channel)
            let cache: [HeartReading]
            if kind == .all || channel == .workoutPulse {
                cache = try store.readings(in:period,limit:displayLimit+1,feature:kind == .all ? nil : .workout)
            } else { cache = [] }
            trend = result
            rows = records
            readings = cache
            error = false
        } catch { self.error = true }
    }

    private var footnote: String {
        if channel == .charge || channel == .workoutPulse { return channel.meaning }
        return channel.meaning + " Times are estimated from ring ticks and the iPhone clock."
    }

    private var chartSection: some View {
                Section {
                    if channel == .pulse, offset == 0, link.streaming {
                        HStack {
                            Label("Live heart rate", systemImage: "heart.fill").foregroundStyle(kind.color)
                            Spacer()
                            if let bpm = link.livePulse.bpm {
                                Text("\(bpm) bpm").monospacedDigit().fontWeight(.semibold)
                                    .compatNumeric()
                            } else {
                                Text("Measuring…").foregroundStyle(.secondary)
                            }
                        }
                    }
                    if kind.signals.count > 1 {
                        Picker("Signal", selection: Binding(get: { channel },set: { filter.series = $0 })) {
                            ForEach(kind.signals) { signal in Text(signal.name).tag(signal) }
                        }.tint(kind.color)
                    }
                    recordingStatus
                    Picker("Time range", selection: $filter.horizon) {
                        ForEach(Horizon.allCases) { period in Text(period.rawValue).tag(period) }
                    }.pickerStyle(.segmented)
                    HStack {
                        Button { filter.offset += 1 } label: { Image(systemName: "chevron.left").frame(width: 32, height: 36) }
                            .accessibilityLabel("Previous period")
                        Spacer()
                        Text(selectedTime).font(.caption.weight(.medium)).lineLimit(2).minimumScaleFactor(0.75)
                        Spacer()
                        Button { filter.offset -= 1 } label: { Image(systemName: "chevron.right").frame(width: 32, height: 36) }
                            .disabled(offset == 0).accessibilityLabel("Next period")
                    }.buttonStyle(.borderless).tint(kind.color)
                    if error {
                        Text("Couldn’t read this period. Unlock the iPhone and try again.").foregroundStyle(.orange)
                    } else if let trend {
                        if channel == .workoutPulse && !trend.points.isEmpty {
                            Label("By time received on this iPhone",systemImage:"clock")
                                .foregroundStyle(.secondary).font(.caption)
                        }
                        waveform
                        TrendDetail(trend: trend, kind: kind, emptyHint: emptyHint)
                    }
                } footer: {
                    if channel == .steps, let calibration = link.archive?.stepCalibration {
                        Text("Calibrated with your \(calibration.measured)-step walk. Similar walks use this adjustment.")
                    }
                    Text(footnote)
                }
    }

    @ViewBuilder private var recordsSection: some View {
                if kind != .walk {
                    if kind == .all || kind == .sensors {
                        RecordSections(records: Array(rows.suffix(displayLimit)), readings: Array(readings.suffix(displayLimit)), epoch: link.archive?.epoch)
                    } else if !rows.isEmpty || !readings.isEmpty {
                        Section {
                            NavigationLink {
                                List {
                                    RecordSections(records: Array(rows.suffix(displayLimit)), readings: Array(readings.suffix(displayLimit)), epoch: link.archive?.epoch)
                                }.navigationTitle("Source records")
                            } label: { Label("Source records & CSV", systemImage: "square.and.arrow.up") }
                        }
                    }
                }
    }

    var body: some View {
        NavigationView {
            List {
                chartSection
                if let name = kind.activityName { activityControls(name) }
                if kind == .all { fullBackup }
                if kind != .walk && max(rows.count,readings.count) > displayLimit {
                    Section {
                        Button("Show 1,000 more records") { displayLimit += 1000; refresh() }
                    } footer: { Text("Showing up to \(displayLimit) entries per source in this period. The chart includes the full period.") }
                }
                recordsSection
            }
            .compatClearList()
            .background(LinearGradient(colors: [kind.color.opacity(0.13), ink], startPoint: .top, endPoint: .center).ignoresSafeArea())
            .navigationTitle(kind.rawValue)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if embedded {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button {
                            link.refreshOrCancel()
                        } label: {
                            Image(systemName: link.syncing ? "xmark" : "arrow.clockwise")
                        }.accessibilityLabel(link.syncing ? "Cancel" : "Sync now")
                    }
                } else {
                    ToolbarItem(placement: .confirmationAction) { CloseSheet() }
                }
            }
            .onAppear {
                if !filter.initialized {
                    filter.initialized = true
                    if kind == .heart { filter.horizon = link.overview[.pulse]?.horizon ?? .day }
                    else if let fine = link.refinedPreviews[channel], fine.horizon == .recent,
                            fine.end == link.overview[channel]?.end,
                            ![.walk,.sleep,.oxygen,.optical,.workout].contains(kind) { filter.horizon = .recent }
                }
                refresh()
            }
            .onChange(of: horizon) { _ in filter.offset = 0; displayLimit = 1000; refresh() }
            .onChange(of: series) { _ in
                if kind == .heart, channel != .pulse, offset == 0, horizon.span < Horizon.day.span {
                    filter.horizon = .day
                }
                displayLimit = 1000
                refresh()
            }
            .onChange(of: offset) { _ in displayLimit = 1000; refresh() }
            .onChange(of: link.revision) { _ in refresh() }
        }
        .navigationViewStyle(.stack)
    }

    private var fullBackup: some View {
        Section {
            InfoRow("All-time records", value: link.totalRecords.formatted())
            Button {
                guard let db = link.archive else { return }
                saving = true
                let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".sqlite")
                do {
                    defer { try? FileManager.default.removeItem(at: url) }
                    try db.snapshot(to: url)
                    snapshot = try LocalSnapshot(url: url)
                    exporting = true
                } catch { exportFailed = true }
                saving = false
            } label: {
                Label("Export complete database", systemImage: "externaldrive")
            }.disabled(saving || link.syncing).tint(mint)
            .fileExporter(isPresented: $exporting, document: snapshot, contentType: .data, defaultFilename: "RingScope.sqlite") { result in
                if case .failure = result { exportFailed = true }
                snapshot = nil
            }
            .alert("Couldn’t export the database", isPresented: $exportFailed) { Button("OK") {} }
        } header: { Text("Local archive") }
        footer: { Text("Includes all sensor history and manual sessions. The pairing key stays in Keychain. Choose On My iPhone to keep this unencrypted copy local.") }
    }

    @ViewBuilder
    private func activityControls(_ name: String) -> some View {
        Section {
            if let current = link.activeSession {
                HStack {
                    Label(current.label, systemImage: "record.circle")
                    Spacer()
                    Text(current.start, style: .timer).monospacedDigit()
                }.foregroundStyle(mint)
                Button("End \(current.label.lowercased()) and sync") { link.tagActivity(current.kind) }
                    .disabled(link.syncing)
            } else {
                Button("Start \(name)") { link.tagActivity(kind) }.disabled(link.syncing)
            }
            if link.syncing {
                HStack { ProgressView(); Text(link.phase.title) }
            } else if let issue = link.issue {
                Text(issue).font(.caption).foregroundStyle(.orange)
            }
            ForEach(link.activities.filter { $0.kind == kind && $0.end != nil }) { activity in
                NavigationLink {
                    let interval = (try? link.archive?.records(from: activity.firstBoundary &+ 1, through: activity.lastBoundary ?? .max)) ?? []
                    let samples = (try? link.archive?.readings(in: DateInterval(start: activity.start, end: max(activity.start,activity.end ?? Date())))) ?? []
                    List {
                        Section {
                            Text(activity.start, style: .date)
                            if let end = activity.end {
                                Text(activity.start...end).monospacedDigit()
                            }
                            let steps = try? link.archive?.estimatedSteps(in: activity)
                            InfoRow("Estimated steps", value: steps?.formatted() ?? "—")
                            PulseChart(records: interval)
                            if interval.isEmpty && samples.isEmpty {
                                Text("No readings between these syncs.").foregroundStyle(.secondary)
                            }
                        }
                        if kind != .walk { RecordSections(records: interval, readings: samples, epoch: link.archive?.epoch) }
                    }.navigationTitle(activity.label)
                } label: {
                    HStack {
                        Text(activity.start, format: .dateTime.month().day().hour().minute())
                        Spacer()
                        if kind == .walk, let steps = try? link.archive?.estimatedSteps(in: activity) {
                            Text("~\(steps.formatted()) steps").foregroundStyle(mint).monospacedDigit()
                        } else if let end = activity.end {
                            let seconds = Int(max(0, end.timeIntervalSince(activity.start)))
                            Text(String(format: "%d:%02d", seconds / 60, seconds % 60))
                                .foregroundStyle(.secondary).monospacedDigit()
                        }
                    }
                }
            }
        } header: { Text("Manual sessions") }
        footer: { Text("Starting and ending a session triggers a sync. Your label groups ring records between those two syncs. Wait for each sync to finish. The ring chooses when to sample.") }
    }
}

private struct CloseSheet: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View { Button("Done") { dismiss() }.tint(mint) }
}

private struct PulseChart: View {
    let records: [SensorRecord]
    private struct Point: Identifiable {
        let id: Int
        let ticks: UInt32
        let bpm: Int
    }

    var body: some View {
        let points = records.enumerated().compactMap { offset, item in
            item.medianBPM.map { Point(id: offset, ticks: item.ringTicks, bpm: $0) }
        }.suffix(300)
        if let recent = points.last {
            VStack(alignment: .leading, spacing: 10) {
                Text("Last recorded").font(.caption).foregroundStyle(.secondary)
                Text("\(recent.bpm) bpm").font(.title.bold().monospacedDigit())
                if points.count > 1 {
                    ScatterPlot(values: points.map { (x: (Double($0.ticks) - Double(recent.ticks)) / 600, y: Double($0.bpm)) })
                        .frame(height: 140)
                    Text("Minutes from last sample").font(.caption2).foregroundStyle(.secondary)
                }
            }.padding(.vertical, 6)
        }
    }
}

private struct ScatterPlot: View {
    let values: [(x: Double, y: Double)]
    var body: some View {
        let minX = values.map { $0.x }.min() ?? 0, maxX = values.map { $0.x }.max() ?? 1
        let minY = values.map { $0.y }.min() ?? 0, maxY = values.map { $0.y }.max() ?? 1
        VStack(spacing: 2) {
            Text("\(Int(maxY)) bpm").frame(maxWidth: .infinity, alignment: .trailing)
            Canvas { context, size in
                for point in values {
                    let x = 3 + CGFloat((point.x - minX) / max(0.001, maxX - minX)) * (size.width - 6)
                    let y = 3 + CGFloat(1 - (point.y - minY) / max(1, maxY - minY)) * (size.height - 6)
                    context.fill(Path(ellipseIn: CGRect(x: x - 2.5, y: y - 2.5, width: 5, height: 5)), with: .color(.pink))
                }
            }
            HStack {
                Text(String(format: "%.0f", minX))
                Spacer()
                Text("\(Int(minY)) bpm")
            }
        }.font(.caption2).foregroundStyle(.secondary)
    }
}

struct RecordSections: View {
    let records: [SensorRecord]
    let readings: [HeartReading]
    var epoch: TimeInterval? = nil
    @State private var exporting = false
    @State private var exportError = false
    @State private var shown = 100

    var body: some View {
        if !records.isEmpty || !readings.isEmpty {
            Section {
                Button { exporting = true } label: {
                    Label("Export CSV", systemImage: "square.and.arrow.up")
                }.tint(mint)
                .fileExporter(isPresented: $exporting, document: MetricsCSV(records, readings, epoch: epoch),
                              contentType: .commaSeparatedText, defaultFilename: "RingScope.csv") { result in
                    if case .failure = result { exportError = true }
                }
                .alert("Couldn’t export the file", isPresented: $exportError) { Button("OK") {} }
            } footer: { Text("Includes all records in this view. Choose a private location for your sensor data.") }
        }
        if !readings.isEmpty {
            Section {
                ForEach(Array(readings.suffix(shown).reversed()), id: \.self) { sample in
                    VStack(alignment: .leading) {
                        InfoRow(sample.feature.label, value: "\(sample.bpm) bpm")
                        Text(sample.observed, format: .dateTime.month().day().hour().minute().second())
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            } header: { Text("Cached heart readings") }
            footer: { Text("Times show when the iPhone first saw each changed response. The measurement can be older.") }
        }
        if !records.isEmpty {
            Section {
                ForEach(Array(records.suffix(shown).reversed()), id: \.self) { record in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text(record.category).font(.headline)
                            Spacer()
                            if let epoch {
                                Text(Date(timeIntervalSince1970: epoch + Double(record.ringTicks)/10),
                                     format: .dateTime.month().day().hour().minute().second())
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        if let detail = record.detail { Text(detail).foregroundStyle(mint) }
                        Text(String(format: "0x%02X", record.type) + "  •  \(record.ringTicks) ticks")
                            .font(.caption).foregroundStyle(.secondary)
                        Text(record.payloadHex).font(.footnote.monospaced()).textSelection(.enabled)
                    }
                }
            } header: { Text("\(records.count) ring records · newest first") }
        }
        if max(records.count, readings.count) > shown {
            Button("Show older records") { shown += 100 }
        }
    }
}

private struct LocalSnapshot: FileDocument {
    static let readableContentTypes: [UTType] = [.data]
    let bytes: Data
    init(url: URL) throws { bytes = try Data(contentsOf: url, options: .mappedIfSafe) }
    init(configuration: ReadConfiguration) throws { throw CocoaError(.fileReadUnsupportedScheme) }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: bytes) }
}
