import SwiftUI

extension Metric {
    var color: Color {
        switch self {
        case .heart: return Color(red: 1, green: 0.43, blue: 0.54)
        case .oxygen: return Color(red:0.37, green:0.84, blue:1)
        case .optical: return Color(red:0.35, green:0.93, blue:0.76)
        case .walk: return mint
        case .workout: return Color(red: 1, green: 0.68, blue: 0.33)
        case .sleep: return Color(red: 0.69, green: 0.61, blue: 1)
        case .temperature: return Color(red: 1, green: 0.55, blue: 0.4)
        case .movement: return Color(red: 0.45, green: 0.77, blue: 1)
        default: return mint
        }
    }
    var glyph: String {
        switch self {
        case .heart: return "heart.fill"
        case .walk: return "figure.walk"
        case .workout: return "figure.run"
        case .sleep: return "moon.stars.fill"
        case .movement: return "waveform.path"
        case .temperature: return "thermometer.medium"
        case .device: return "battery.75"
        case .sensors: return "sensor.fill"
        case .oxygen: return "lungs.fill"
        case .optical: return "waveform.path.ecg"
        case .all: return "externaldrive.fill"
        }
    }
}

private struct Segment: Identifiable {
    let bucket: Bucket
    let group: Int
    var id: Date { bucket.date }
}

struct TrendPlot: View {
    let trend: Trend
    let tint: Color
    var mini = false
    @Binding var selection: Date?

    private var domain: ClosedRange<Double> {
        let low = trend.low ?? 0, high = trend.high ?? 1
        let pad = max((high-low)*0.22, trend.signal == .temperature ? 0.15 : (trend.signal == .pulse ? 4 : 1))
        if trend.signal.isTotal || trend.signal == .exertion { return 0...max(1,high*1.18) }
        return (low-pad)...(high+pad)
    }
    private var chunks: [Segment] {
        var last = Date.distantPast
        var index = 0
        return trend.points.map {
            if $0.date.timeIntervalSince(last) > trend.horizon.interval * 1.1 { index += 1 }
            last = $0.date
            return Segment(bucket: $0, group: index)
        }
    }

    private var format: Date.FormatStyle {
        if trend.horizon.span <= 86400 { return .dateTime.hour().minute() }
        return .dateTime.month(.abbreviated).day()
    }

    private func plotWidth(_ full: CGFloat) -> CGFloat { max(1, full - (mini ? 0 : 38)) }

    var body: some View {
        GeometryReader { geo in
            Canvas { context, size in draw(context, size) }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 8).onChanged { event in
                    let x = min(1, max(0, event.location.x / plotWidth(geo.size.width)))
                    selection = trend.start.addingTimeInterval(Double(x) * trend.horizon.span)
                }.onEnded { _ in selection = nil })
        }
        .allowsHitTesting(!mini)
        .accessibilityElement()
        .accessibilityLabel(trend.signal.name)
    }

    private func draw(_ context: GraphicsContext, _ size: CGSize) {
        let isBar = trend.signal.isTotal || trend.signal == .exertion
        let range = domain
        let width = plotWidth(size.width)
        let height = max(1, size.height - (mini ? 0 : 18))
        let span = trend.horizon.span
        func x(_ date: Date) -> CGFloat { CGFloat(date.timeIntervalSince(trend.start) / span) * width }
        func y(_ value: Double) -> CGFloat {
            4 + CGFloat(1 - (value - range.lowerBound) / (range.upperBound - range.lowerBound)) * (height - 4)
        }
        func line(_ a: CGPoint, _ b: CGPoint) -> Path {
            var path = Path()
            path.move(to: a)
            path.addLine(to: b)
            return path
        }
        func dot(_ point: CGPoint, _ radius: CGFloat) -> Path {
            Path(ellipseIn: CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2))
        }

        if !mini {
            for i in 0...3 {
                let value = range.lowerBound + (range.upperBound - range.lowerBound) * Double(i) / 3
                context.stroke(line(CGPoint(x: 0, y: y(value)), CGPoint(x: width, y: y(value))),
                               with: .color(.white.opacity(0.19)), style: StrokeStyle(lineWidth: 0.55, dash: [3, 4]))
                context.draw(Text(trend.signal.format(value)).font(.caption2).foregroundColor(.white.opacity(0.61)),
                             at: CGPoint(x: width + 4, y: y(value)), anchor: .leading)
                let date = trend.start.addingTimeInterval(span * Double(i) / 3)
                context.draw(Text(date.formatted(format)).font(.caption2).foregroundColor(.white.opacity(0.62)),
                             at: CGPoint(x: width * CGFloat(i) / 3, y: size.height),
                             anchor: i == 0 ? .bottomLeading : (i == 3 ? .bottomTrailing : .bottom))
            }
        }

        if isBar {
            let barWidth = max(1.5, CGFloat(trend.horizon.interval * 0.72 / span) * width)
            for p in trend.points {
                let top = y(p.value)
                let bar = CGRect(x: x(p.date) - barWidth / 2, y: top, width: barWidth, height: max(0, y(0) - top))
                context.fill(Path(roundedRect: bar, cornerRadius: 1.5),
                             with: .linearGradient(Gradient(colors: [tint, tint.opacity(0.36)]),
                                                   startPoint: CGPoint(x: 0, y: top), endPoint: CGPoint(x: 0, y: y(0))))
            }
        } else {
            // Break the line wherever readings are missing.
            for run in Dictionary(grouping: chunks, by: { $0.group }).values {
                let points = run.map { CGPoint(x: x($0.bucket.date), y: y($0.bucket.value)) }
                guard let first = points.first, let last = points.last else { continue }
                var path = Path()
                path.move(to: first)
                for point in points.dropFirst() { path.addLine(to: point) }
                var area = path
                area.addLine(to: CGPoint(x: last.x, y: height))
                area.addLine(to: CGPoint(x: first.x, y: height))
                area.closeSubpath()
                context.fill(area, with: .linearGradient(Gradient(colors: [tint.opacity(0.32), tint.opacity(0.01)]),
                                                         startPoint: .zero, endPoint: CGPoint(x: 0, y: height)))
                context.stroke(path, with: .color(tint),
                               style: StrokeStyle(lineWidth: mini ? 1.6 : 2.4, lineCap: .round, lineJoin: .round))
                for item in run {
                    let p = item.bucket
                    if !mini && p.low != p.high {
                        context.stroke(line(CGPoint(x: x(p.date), y: y(p.low)), CGPoint(x: x(p.date), y: y(p.high))),
                                       with: .color(tint.opacity(0.26)), style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    }
                    context.fill(dot(CGPoint(x: x(p.date), y: y(p.value)), mini ? 1.4 : 2.2), with: .color(tint))
                }
            }
        }

        if !mini, let chosen = trend.nearest(selection) {
            context.stroke(line(CGPoint(x: x(chosen.date), y: 0), CGPoint(x: x(chosen.date), y: height)),
                           with: .color(.white.opacity(0.35)), style: StrokeStyle(lineWidth: 1, dash: [3, 4]))
            context.fill(dot(CGPoint(x: x(chosen.date), y: y(chosen.value)), 4.5), with: .color(.white))
        }
    }
}

extension Trend {
    func nearest(_ date: Date?) -> Bucket? {
        guard let date, let p = points.min(by: { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) }),
              abs(p.date.timeIntervalSince(date)) <= horizon.interval/2 else { return nil }
        return p
    }
}

struct TrendDetail: View {
    let trend: Trend
    let kind: Metric
    var emptyHint: String? = nil
    @State private var selected: Date?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        let signal = trend.signal
        let item = trend.nearest(selected)
        VStack(alignment: .leading, spacing: 14) {
            if trend.points.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: kind.glyph).foregroundStyle(kind.color).font(.title2)
                    Text("No readings in this period").font(.subheadline.weight(.medium))
                    Text(emptyHint ?? (kind == .sleep ? "Wear your ring overnight and sync in the morning." : "Try an earlier or wider time range."))
                        .font(.caption).multilineTextAlignment(.center).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, minHeight: 132)
            } else {
                let value = item?.value ?? trend.value
                let elapsed = signal == .bedtime || signal == .motion
                HStack(alignment: .lastTextBaseline, spacing: 7) {
                    Text(value.map { elapsed ? signal.elapsed($0) : signal.format($0) } ?? "—")
                        .font(.system(size: 48, weight: .semibold, design: .rounded)).monospacedDigit()
                        .lineLimit(1).minimumScaleFactor(0.58)
                        .compatNumeric()
                    if !elapsed {
                        Text(signal == .optical && value == 1 ? "recording" : signal.unit)
                            .font(.subheadline.weight(.medium)).foregroundStyle(kind.color)
                    }
                    Spacer()
                    if let item {
                        Text(item.date, format: .dateTime.month().day().hour().minute())
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text(signal.isTotal ? "Total" : "Average").font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                TrendPlot(trend: trend, tint: kind.color, selection: $selected)
                    .frame(height: 185)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.26), value: trend.horizon)
                if !signal.isTotal {
                    HStack {
                        stat("Low", (item?.low ?? trend.low).map(signal.format))
                        stat("High", (item?.high ?? trend.high).map(signal.format))
                        stat("Samples", (item?.count ?? trend.count).formatted())
                    }
                } else if item == nil, signal != .optical, trend.points.count > 1,
                          let peak = trend.points.max(by: { $0.value < $1.value }) {
                    HStack {
                        stat("Peak per \(trend.horizon.granularity)",elapsed ? signal.elapsed(peak.value) : signal.format(peak.value))
                        stat("Peak time",peak.date.formatted(.dateTime.month().day().hour().minute()))
                    }
                }
                if item == nil, let delta = trend.delta {
                    Text("\(delta > 0 ? "+" : "")\(signal.format(delta)) \(signal.unit) vs. previous \(trend.horizon.rawValue.lowercased()) · recorded samples only")
                        .font(.footnote).foregroundStyle(kind.color)
                }
                Text("Grouped by \(trend.horizon.granularity)" + (signal == .bedtime ? " · chart in minutes" : signal == .motion ? " · chart in seconds" : ""))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 6)
        .onChange(of: trend.end) { _ in selected = nil }
    }

    private func stat(_ title: String, _ number: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(number ?? "—").font(.headline.monospacedDigit())
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct HeartSummary: View {
    let trend: Trend?
    let cached: HeartReading?
    let preview: PulsePreview
    let open: () -> Void
    @State private var selected: Date?

    var body: some View {
        let point = trend?.nearest(selected)
        let live = point == nil ? preview.bpm : nil
        let previous = (point ?? trend?.points.last)?.value ?? cached.map { Double($0.bpm) }
        let bpm = live.map(Double.init) ?? previous
        VStack(alignment: .leading, spacing: 8) {
            Button(action: open) {
                HStack {
                    Image(systemName: "heart.fill").foregroundStyle(Metric.heart.color)
                    Text("Heart rate").font(.headline)
                    Spacer()
                    Text(trend?.horizon == .day ? "24 hours" : (trend?.horizon == .hour ? "1 hour" : "15 min")).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            HStack(alignment: .lastTextBaseline,spacing: 8) {
                Text(bpm.map { Signal.pulse.format($0) } ?? "—")
                    .font(.system(size: 57,weight: .semibold,design: .rounded)).monospacedDigit()
                    .compatNumeric()
                Text("bpm").font(.subheadline.weight(.medium)).foregroundStyle(Metric.heart.color)
                Spacer()
                if live != nil {
                    Label("Live", systemImage: "waveform.path.ecg")
                        .font(.subheadline.bold()).foregroundStyle(Metric.heart.color)
                } else if let date = (point ?? trend?.points.last)?.date ?? cached?.observed {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(point != nil ? "Selected average" : (trend?.points.isEmpty == false ? "Last recorded average" : "Cached reading"))
                        Text(date, style: .time)
                    }.font(.caption).foregroundStyle(.secondary)
                }
            }.onTapGesture(perform: open)
            if let trend, !trend.points.isEmpty {
                TrendPlot(trend: trend, tint: Metric.heart.color, selection: $selected)
                    .frame(height: 146)
                    .padding(.top, 4)
                HStack(spacing: 12) {
                    if let low = trend.low, let high = trend.high {
                        Text("\(Signal.pulse.format(low))–\(Signal.pulse.format(high)) bpm")
                    }
                    Spacer()
                    Text("\(trend.count) samples")
                }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            } else {
                Text(live == nil ? "No recent heart samples. Wear your ring and sync again." : "Waiting for the ring to save the first readings.").font(.subheadline).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 70,alignment: .leading)
            }
        }.padding(.vertical, 14)
    }
}

struct Sparkline: View {
    let trend: Trend
    let tint: Color

    var body: some View {
        if trend.points.count == 1, let point = trend.points.first {
            // One time interval can't show a trend. Show its actual range or
            // the time window instead of stretching a lone mark into a bar.
            Group {
                if trend.signal == .bedtime {
                    Text(point.count == 1 ? "1 window" : "\(point.count) windows")
                } else if !trend.signal.isTotal, trend.signal.format(point.low) != trend.signal.format(point.high) {
                    Text("\(trend.signal.format(point.low))–\(trend.signal.format(point.high))")
                } else {
                    let half = trend.horizon.interval / 2
                    Text(point.date.addingTimeInterval(-half)...point.date.addingTimeInterval(half))
                }
            }
            .font(.caption2.monospacedDigit()).foregroundStyle(tint)
            .lineLimit(1).minimumScaleFactor(0.8).frame(maxWidth:.infinity)
        } else {
            Canvas { context, size in
                let bars = trend.signal.isTotal || trend.signal == .exertion
                let data = TrendPreview(trend, limit:bars ? max(2,Int(size.width/5.4)) : trend.horizon.bins)
                guard let high = data.columns.map(\.value).max(),
                      let low = data.columns.map(\.value).min() else { return }
                let baseline = bars ? 0 : low
                let bottom = size.height - 3
                let step = (size.width - 6) / CGFloat(max(1, data.slots - (bars ? 0 : 1)))
                var path = Path()
                var previous: Int?
                for column in data.columns {
                    let x = 3 + step * (CGFloat(column.index) + (bars ? 0.5 : 0))
                    let scale = high > baseline ? (column.value-baseline)/(high-baseline) : (bars ? 0 : 0.5)
                    let y = bottom - CGFloat(scale) * (bottom - 3)
                    if bars {
                        let w = min(10, step * 0.68)
                        let height = max(2, bottom-y)
                        let bar = CGRect(x:x-w/2, y:bottom-height, width:w, height:height)
                        context.fill(Path(roundedRect:bar,cornerRadius:min(w/2,2)),with:.color(tint.opacity(column.value == 0 ? 0.3 : 0.95)))
                    } else {
                        let pos = CGPoint(x:x,y:y)
                        let connected = previous == column.index-1
                        if connected { path.addLine(to:pos) }
                        else { path.move(to:pos) }
                        if !connected || column.index == data.slots-1 {
                            let radius: CGFloat = column.index == data.slots-1 ? 2.8 : 1.8
                            context.fill(Path(ellipseIn:CGRect(x:x-radius,y:y-radius,width:radius*2,height:radius*2)),with:.color(tint))
                        }
                    }
                    previous = column.index
                }
                if !bars { context.stroke(path,with:.color(tint),style:.init(lineWidth:2,lineCap:.round,lineJoin:.round)) }
            }
        }
    }
}
