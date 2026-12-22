import SwiftUI

/// Render original sample order. The horizontal axis is a sample index
/// because the sample frequency is unconfirmed on this firmware.
struct OpticalWaveform: View {
    let trace: OpticalTrace
    let when: Date
    let position: Int
    let count: Int
    let move: (Int) -> Void
    @State private var selection: Int?
    private let tint = Metric.optical.color

    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                Text("Pulse waveform").font(.headline)
                Spacer()
                Text("\(position + 1) of \(count)").foregroundStyle(.secondary)
            }.accessibilityIdentifier("waveform-heading")
            HStack {
                Button { move(1) } label: {
                    Image(systemName:"chevron.left").frame(width:36,height:38)
                }.disabled(position + 1 >= count).accessibilityLabel("Older recording")
                Spacer()
                Text(when,format:.dateTime.month().day().hour().minute().second())
                    .font(.subheadline.weight(.medium)).monospacedDigit()
                Spacer()
                Button { move(-1) } label: {
                    Image(systemName:"chevron.right").frame(width:36,height:38)
                }.disabled(position == 0).accessibilityLabel("Newer recording")
            }.tint(tint).buttonStyle(.borderless)
            if let low = trace.samples.min(), let high = trace.samples.max(), trace.samples.count >= 2 {
                graph(low,high)
                HStack {
                    if let selection, trace.samples.indices.contains(selection) {
                        Text("Sample \(selection + 1)")
                        Spacer()
                        Text("\(trace.samples[selection]) counts").foregroundStyle(tint)
                    } else {
                        Text("\(trace.samples.count) samples")
                        Spacer()
                        Text("\(high-low) counts peak to peak")
                    }
                }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                if trace.partial { Text("Only the decodable part of this recording is shown.").font(.caption) }
            } else {
                Text("This recording is incomplete. The original data is available in Raw records.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
        }.padding(.vertical,5)
        .onChange(of: trace.start) { _ in selection = nil }
    }

    private func graph(_ low: Int, _ high: Int) -> some View {
        let samples = trace.samples
        return GeometryReader { geo in
            Canvas { context,size in
                let dx = size.width / CGFloat(samples.count - 1)
                let span = CGFloat(max(1,high-low))
                func point(_ index:Int) -> CGPoint {
                    let v = low == high ? 0.5 : CGFloat(samples[index]-low)/span
                    return CGPoint(x:CGFloat(index)*dx,y:10+(1-v)*(size.height-20))
                }
                for row in 0...4 {
                    let y = 10 + CGFloat(row)*(size.height-20)/4
                    var guide = Path()
                    guide.move(to:CGPoint(x:0,y:y))
                    guide.addLine(to:CGPoint(x:size.width,y:y))
                    context.stroke(guide,with:.color(.white.opacity(0.13)),style:.init(lineWidth:0.7,dash:[3,4]))
                }
                var line = Path()
                line.move(to:point(0))
                for index in 1..<samples.count { line.addLine(to:point(index)) }
                var fill = line
                fill.addLine(to:CGPoint(x:size.width,y:size.height))
                fill.addLine(to:CGPoint(x:0,y:size.height))
                fill.closeSubpath()
                context.fill(fill,with:.linearGradient(Gradient(colors:[tint.opacity(0.27),tint.opacity(0.01)]),
                    startPoint:.zero,endPoint:CGPoint(x:0,y:size.height)))
                context.stroke(line,with:.color(tint),style:.init(lineWidth:1.65,lineJoin:.round))
                if let selection, samples.indices.contains(selection) {
                    let marker = point(selection)
                    var rule = Path()
                    rule.move(to:CGPoint(x:marker.x,y:0))
                    rule.addLine(to:CGPoint(x:marker.x,y:size.height))
                    context.stroke(rule,with:.color(.white.opacity(0.6)),lineWidth:1)
                    context.fill(Path(ellipseIn:CGRect(x:marker.x-4,y:marker.y-4,width:8,height:8)),with:.color(.white))
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { event in
                let x = min(1,max(0,event.location.x / max(1,geo.size.width)))
                selection = Int((x * CGFloat(samples.count - 1)).rounded())
            }.onEnded { _ in selection = nil })
        }
        .frame(height:168)
        .accessibilityElement()
        .accessibilityLabel("Optical pulse, \(samples.count) samples, range \(low) to \(high) sensor counts")
    }
}
