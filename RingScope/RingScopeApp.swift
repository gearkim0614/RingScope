import SwiftUI
import Combine

@main
struct RingScopeApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    var body: some Scene {
        WindowGroup { Dashboard().preferredColorScheme(.dark) }
    }
}

let mint = Color(red: 0.45, green: 0.95, blue: 0.83)
let ink = Color(red: 0.042, green: 0.065, blue: 0.083)

private struct Dashboard: View {
    @StateObject private var link = RingLink()
    @ObservedObject private var access = AccessoryAccess.shared
    @ObservedObject private var alerts = BatteryAlerts.shared
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var activity
    @State private var showSession = false
    @State private var selectedMetric: Metric?
    @State private var showScores = false
    @State private var filters = [Metric: MetricFilter]()
    private func filter(for metric: Metric) -> Binding<MetricFilter> {
        Binding(get: { filters[metric] ?? MetricFilter() },set: { filters[metric] = $0 })
    }
    @State private var keepAwake = false
    private let pulse = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    @Environment(\.horizontalSizeClass) private var horizontal
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo:.subheadline) private var labelWidth: CGFloat = 118
    @ScaledMetric(relativeTo:.subheadline) private var numberWidth: CGFloat = 66
    @State private var columns: NavigationSplitViewVisibility = .all
    private var wide: Bool { horizontal == .regular && link.hasActiveRing }

    var body: some View {
        GeometryReader { viewport in
            if wide {
                NavigationSplitView(columnVisibility: $columns) {
                    sidebar(tiled: viewport.size.width >= 760)
                        .navigationSplitViewColumnWidth(min: 212, ideal: 250, max: 292)
                } detail: {
                    if let selectedMetric {
                        MetricView(kind: selectedMetric, link: link, filter: filter(for: selectedMetric), embedded: true)
                            .id(selectedMetric)
                    } else {
                        overviewWithTools(vertical: viewport.size.width >= 760)
                            .navigationTitle("Overview")
                            .navigationBarTitleDisplayMode(.inline)
                    }
                }
                .navigationSplitViewStyle(.balanced)
                .onChange(of: viewport.size.width >= 760, initial: true) { _, tiled in
                    columns = tiled ? .all : .detailOnly
                }
                .tint(mint)
            } else {
                Group {
                    if link.hasActiveRing && max(viewport.safeAreaInsets.leading,viewport.safeAreaInsets.trailing) > 44 {
                        NavigationStack {
                            overviewWithTools(vertical:true)
                                .navigationBarTitleDisplayMode(.inline)
                        }.tint(mint)
                    } else {
                        overview(sideTools:false)
                    }
                }
                    .sheet(item: $selectedMetric) { MetricView(kind: $0, link: link, filter: filter(for: $0)) }
            }
        }
        .sheet(isPresented: $showSession) { session }
        .sheet(isPresented: $showScores) { ScoresView(link: link) }
        .onAppear {
            #if DEBUG && targetEnvironment(simulator)
            if CommandLine.arguments.contains("-previewDetail") { selectedMetric = .heart }
            if CommandLine.arguments.contains("-previewOptical") { selectedMetric = .optical }
            if CommandLine.arguments.contains("-previewOxygen") { selectedMetric = .oxygen }
            #endif
        }
        .onReceive(pulse) { _ in
            if activity == .active { link.poll() }
        }
        .onChange(of: link.automatic) { _, enabled in
            if !enabled { keepAwake = false }
        }
        .onChange(of: keepAwake) { _, on in
            UIApplication.shared.isIdleTimerDisabled = on && activity == .active
        }
        .onChange(of: activity, initial: true) { _, phase in
            access.foreground(phase == .active)
            if phase == .background {
                link.deactivate()
                keepAwake = false
            }
            UIApplication.shared.isIdleTimerDisabled = phase == .active && keepAwake
            if phase == .active {
                link.activate()
                if link.hasActiveRing && access.canSync { alerts.foreground() }
            }
        }
        .onChange(of: access.canSync) { _, ready in
            guard ready, activity == .active else { return }
            if link.hasActiveRing {
                alerts.foreground()
                link.poll()
            } else if access.peripheral != nil { link.start() }
        }
        .onChange(of: link.hasActiveRing) { _, enrolled in
            if enrolled, activity == .active { alerts.foreground() }
        }
    }


    private func choose(_ kind: Metric?, tiled: Bool) {
        selectedMetric = kind
        if !tiled { withAnimation { columns = .detailOnly } }
    }

    private func sidebar(tiled: Bool) -> some View {
        List {
            Section {
                Button { choose(nil, tiled: tiled) } label: {
                    Label("Overview", systemImage: "square.grid.2x2.fill")
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
                .listRowBackground(RoundedRectangle(cornerRadius: 13).fill(selectedMetric == nil ? mint.opacity(0.19) : Color.clear))
                ForEach(Metric.navigation) { kind in
                    Button { choose(kind, tiled: tiled) } label: {
                        sidebarLabel(kind)
                    }
                    .listRowBackground(RoundedRectangle(cornerRadius: 13).fill(selectedMetric == kind ? kind.color.opacity(0.19) : Color.clear))
                    .accessibilityAddTraits(selectedMetric == kind ? .isSelected : [])
                }
            }
            Section("Library") {
                Button { choose(.all, tiled: tiled) } label: {
                    Label("Raw records", systemImage: "externaldrive.fill")
                }.listRowBackground(RoundedRectangle(cornerRadius: 13).fill(selectedMetric == .all ? mint.opacity(0.19) : Color.clear))
                Button { showSession = true } label: {
                    Label("Ring settings", systemImage: "slider.horizontal.3")
                }
            }
            Section("Sync") {
                Toggle("Auto-sync", isOn: $link.automatic).tint(mint)
                if link.automatic {
                    Toggle("Stay awake", isOn: $keepAwake).tint(mint)
                }
            }.font(.subheadline)
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .background(ink)
        .foregroundStyle(.white)
        .buttonStyle(.plain)
        .navigationTitle("RingScope")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func sidebarLabel(_ kind: Metric) -> some View {
        HStack(spacing:8) {
            Image(systemName:kind.glyph).foregroundStyle(kind.color).frame(width:21)
            let title = Text(kind.rawValue).font(.subheadline)
            if let reading = sidebarValue(kind) {
                let value = Text(reading).font(.caption.weight(.medium).monospacedDigit()).foregroundStyle(kind.color)
                ViewThatFits(in:.horizontal) {
                    HStack(spacing:4) { title; Spacer(minLength:0); value }
                    VStack(alignment:.leading,spacing:2) { title; value }
                }
            } else { title }
        }.frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
    }

    private var syncControl: some View {
        Button {
            if link.phase.busy { link.refreshOrCancel() }
            else if link.permissionDenied, let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
            else { link.start() }
        } label: {
            Image(systemName: link.syncing ? "xmark" : "arrow.clockwise")
                .font(.headline).frame(width: 38, height: 44)
        }.accessibilityLabel(link.syncing ? "Cancel" : "Sync now")
    }

    // The Duo's system toolbar shares the strip below the clock. Keep the
    // scroll targets inside the overview, independently of the sidebar.
    private func overviewWithTools(vertical: Bool) -> some View {
        ScrollViewReader { reader in
            overview(sideTools:vertical)
                .toolbar {
                    if vertical {
                        ToolbarItemGroup(placement:.topBarTrailing) {
                            syncControl
                            Button { showSession = true } label: {
                                Label("Ring settings",systemImage:"slider.horizontal.3")
                            }
                        }
                        ToolbarItemGroup(placement:.bottomBar) {
                            jump("Overview",icon:"house",reader:reader)
                            jump("Activity",icon:"figure.walk",reader:reader)
                            jump("Overnight",icon:"moon.stars",reader:reader)
                            jump("Ring",icon:"circle.circle",reader:reader)
                        }
                    }
                }
        }
    }

    private func jump(_ section: String, icon: String, reader:ScrollViewProxy) -> some View {
        Button {
            withAnimation(reduceMotion ? nil : .easeInOut(duration:0.3)) {
                reader.scrollTo(section,anchor:.top)
            }
        } label: {
            Label("Jump to " + section,systemImage:icon)
        }.accessibilityIdentifier("jump-" + section)
    }

    private func overview(sideTools:Bool) -> some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    HStack {
                        HStack(spacing: 8) {
                            if link.hasActiveRing {
                                RingArtwork(active: link.phase.busy).frame(width: 42,height:42).accessibilityHidden(true)
                            } else { Image(systemName: "waveform.path.ecg").foregroundStyle(mint) }
                            Text(wide ? "Oura Ring 4" : "RingScope").font(.title2.bold()).tracking(-0.7)
                        }
                        Spacer()
                        if link.hasActiveRing {
                            if let level = link.battery {
                                Label("\(level)%", systemImage: "battery.75").font(.caption.weight(.medium)).foregroundStyle(mint)
                            }
                            if !sideTools { syncControl }
                        }
                        if !sideTools {
                            Button { showSession = true } label: {
                                Image(systemName: "slider.horizontal.3")
                                    .font(.title3).frame(width: 44, height: 44)
                                    .background(.white.opacity(0.06), in: Circle())
                            }.accessibilityLabel("Ring settings")
                        }
                    }.id("Overview")
                    if link.hasActiveRing {
                        summary
                    } else {
                        Spacer(minLength: 10)
                        RingArtwork(active: link.phase.busy)
                            .frame(height: min(222, max(138, proxy.size.height * 0.255)))
                            .accessibilityHidden(true)
                        VStack(spacing: 10) {
                            Text(link.phase.title).font(.title.bold())
                            Text(link.message)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineSpacing(3)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: 345)
                        }.multilineTextAlignment(.center)
                        Spacer(minLength: 24)
                        if link.phase == .choosing {
                            ForEach(link.candidates) { item in
                                Button { link.connect(item) } label: {
                                    HStack {
                                        Text(item.name)
                                        Spacer()
                                        Text(item.signal).foregroundStyle(mint)
                                        Image(systemName: "chevron.right")
                                    }.padding().background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 16))
                                }.padding(.bottom, 6)
                            }
                        } else {
                            readings
                        }
                        Spacer(minLength: 22)
                        Button {
                            if link.phase == .offerSetup { link.setUpThisRing() }
                            else if link.phase.busy { link.cancel() }
                            else if link.permissionDenied, let url = URL(string: UIApplication.openSettingsURLString) {
                                openURL(url)
                            } else { link.start() }
                        } label: {
                            HStack(spacing: 10) {
                                if link.phase == .offerSetup {
                                    Label(link.restoring ? "Register saved key" : "Set up this ring", systemImage: "key.fill")
                                } else if link.phase.busy {
                                    ProgressView().tint(.white)
                                    Text("Cancel")
                                } else if link.permissionDenied {
                                    Text("Open Settings")
                                } else {
                                    Image(systemName: link.phase == .idle ? "antenna.radiowaves.left.and.right" : "arrow.clockwise")
                                    Text(link.phase == .idle ? "Connect to ring" : "Check again")
                                }
                            }
                            .font(.headline)
                            .frame(maxWidth: .infinity, minHeight: 56)
                            .foregroundStyle(link.phase.busy && link.phase != .offerSetup ? Color.white : ink)
                            .background(link.phase.busy && link.phase != .offerSetup ? Color.white.opacity(0.09) : mint, in: Capsule())
                        }
                        HStack(spacing: 6) {
                            if link.phase == .offerSetup {
                                Button("Skip setup") { link.skipSetup() }.foregroundStyle(.white)
                            } else if link.canVerifySavedKey {
                                Button("Read with saved key") { link.verifySavedKey() }.foregroundStyle(mint)
                            } else if let date = link.checkedAt {
                                Text("Last sync")
                                Text(date, style: .time)
                            } else {
                                Image(systemName: "lock.shield")
                                Text("Local Bluetooth check")
                            }
                        }.font(.footnote).foregroundStyle(.secondary).padding(.top, 14)
                    }
                }
                .padding(.leading,sideTools ? 18 : 22)
                .padding(.trailing,sideTools ? 7 : 22)
                .padding(.vertical, 14)
                .frame(minHeight: proxy.size.height, alignment: .top)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background(RadialGradient(colors: [Color(red: 0.085, green: 0.175, blue: 0.2), ink],
                                   center: UnitPoint(x: 0.47, y: 0.26), startRadius: 0, endRadius: 345).ignoresSafeArea())
        .foregroundStyle(.white)
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !access.ready && !access.presenting {
                Button { access.select() } label: {
                    Label(access.message ?? "Select your ring for Bluetooth sync", systemImage: "antenna.radiowaves.left.and.right")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.foregroundStyle(mint).padding(.vertical, 12)
            }
            HStack(spacing: 8) {
                Circle().fill(link.issue == nil ? mint : .orange).frame(width: 6, height: 6)
                if link.streaming {
                    Text(link.livePulse.bpm == nil ? "Listening for a pulse" : "Live heart rate")
                } else if link.phase.busy {
                    Text(link.phase.title)
                } else if link.issue != nil {
                    Text("Sync interrupted")
                } else if let date = link.checkedAt {
                    Text("Synced \(date, style: .time)")
                } else { Text("Waiting for sync") }
                Spacer()
                if let next = link.nextSync, !link.phase.busy, link.automatic {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                        Text(next, style: .timer).monospacedDigit().fixedSize()
                    }.foregroundStyle(mint)
                } else if !link.automatic { Text("Auto-sync off") }
            }.font(.caption.weight(.medium)).foregroundStyle(.secondary).padding(.vertical, 9)
            if let issue = link.issue {
                Text(issue).font(.caption).foregroundStyle(.orange)
            }
            if link.phase == .choosing {
                ForEach(link.candidates) { item in
                    Button("\(item.name) · \(item.signal)") { link.connect(item) }.tint(mint)
                        .padding(.vertical, 10)
                }
            }
            HeartSummary(trend: link.overview[.pulse], cached: link.heartReadings.last(where: { $0.feature == .daytime }), preview: link.livePulse) {
                selectedMetric = .heart
            }
            Button { showScores = true } label: {
                HStack {
                    Label("Sleep, readiness & stress", systemImage: "gauge")
                    Spacer()
                    Image(systemName: "chevron.right")
                }.padding(.vertical, 12)
            }.tint(mint)
            ForEach(Metric.dashboardGroups.indices, id: \.self) { index in
                let group = Metric.dashboardGroups[index]
                HStack(alignment: .firstTextBaseline) {
                    Text(group.0).font(.title3.bold())
                    Spacer()
                    if index == 0 { Text("Last 24 hours").font(.caption).foregroundStyle(.secondary) }
                }.padding(.top, 19).padding(.bottom, 4).id(group.0)
                ForEach(group.1) { kind in
                    signalRow(kind)
                    Divider().overlay(.white.opacity(0.035))
                }
            }
            if !wide {
                Button { selectedMetric = .all } label: {
                    HStack {
                        Label("Raw records", systemImage: "externaldrive")
                        Spacer()
                        Text(link.totalRecords.formatted()).monospacedDigit()
                        Image(systemName: "chevron.right").font(.caption)
                    }.font(.subheadline.weight(.medium)).foregroundStyle(mint).frame(minHeight: 56)
                }
                Divider()
                Toggle("Auto-sync every minute", isOn: $link.automatic).tint(mint).padding(.top, 14)
                if link.automatic {
                    Toggle("Keep screen awake", isOn: $keepAwake).tint(mint).padding(.top, 9)
                }
                Text(link.lockedSync && link.automatic ? "Background checks enabled · iOS controls timing." : "Background options are in Ring settings.").font(.caption).foregroundStyle(.secondary).padding(.top, 9)
            }
        }.font(.subheadline)
    }

    private func overviewSignal(_ kind: Metric) -> Signal {
        let primary = kind.signals.first ?? .captures
        if kind == .heart { return .pulse }
        return kind.signals.first(where: { link.overview[$0]?.value != nil && $0 != .oxygen }) ?? primary
    }

    private func sidebarValue(_ kind: Metric) -> String? {
        let signal = overviewSignal(kind)
        let trend = link.overview[signal]
        if kind == .heart {
            let rate = link.livePulse.bpm ?? trend?.points.last.map { Int($0.value.rounded()) }
            return rate.map { "\($0) bpm" }
        }
        let display = rowDisplay(kind,signal,trend)
        if display.value == "—" { return nil }
        if signal == .steps, trend?.value != nil, link.activeSession?.kind != kind { return "~" + display.value }
        if signal == .exertion, trend?.value != nil, link.activeSession?.kind != kind { return display.value + " raw" }
        return display.value
    }

    private func signalRow(_ kind: Metric) -> some View {
        let signal = overviewSignal(kind)
        let data = link.overview[signal]
        let display = rowDisplay(kind,signal,data)
        let title = HStack(spacing:8) {
            Image(systemName:kind.glyph).font(.system(size:18,weight:.medium))
                .foregroundStyle(kind.color).frame(width:22)
            VStack(alignment:.leading,spacing:3) {
                Text(kind.rawValue).font(.subheadline.weight(.semibold))
                Text(display.caption).font(.caption).foregroundStyle(.secondary)
            }
        }
        let value = HStack(spacing:8) {
            Text(display.value).font(.subheadline.weight(.semibold).monospacedDigit())
                .foregroundStyle(data?.value == nil ? Color.secondary : .white)
                .multilineTextAlignment(.trailing)
            Image(systemName:"chevron.right").font(.caption2.weight(.bold)).foregroundStyle(.tertiary)
        }
        return Button {
            if signal != kind.signals.first, filters[kind]?.initialized != true {
                filters[kind] = MetricFilter(series:signal)
            }
            selectedMetric = kind
        } label: {
            Group {
                if let trend = link.refinedPreviews[signal] ?? data, !trend.points.isEmpty {
                    let chart = Sparkline(trend:trend,tint:kind.color).accessibilityHidden(true)
                    ViewThatFits(in:.horizontal) {
                        HStack(spacing:9) {
                            title.frame(minWidth:labelWidth+30,alignment:.leading)
                            Spacer(minLength:0)
                            chart.frame(minWidth:90,idealWidth:90,maxWidth:192).frame(height:38)
                            value.frame(minWidth:numberWidth+16,alignment:.trailing)
                        }
                        VStack(alignment:.leading,spacing:10) {
                            HStack { title; Spacer(minLength:4); value }
                            chart.frame(height:42).padding(.leading,30)
                        }.padding(.vertical,10)
                    }
                } else {
                    HStack { title; Spacer(); value }
                }
            }.frame(minHeight:64).padding(.vertical,2).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityIdentifier("metric-\(kind.rawValue)")
    }

    private func rowDisplay(_ kind: Metric, _ signal: Signal, _ data: Trend?) -> (caption:String,value:String) {
        if kind == .device, let level = link.battery { return ("Last sync", "\(level)%") }
        if link.activeSession?.kind == kind { return ("Manual session", "Recording") }
        if let feature = signal.recording, link.modes[feature] == 0, data?.value == nil {
            return ("Recording off", "Off")
        }
        guard let raw = data?.value else {
            switch kind {
            case .optical: return ("Overnight waveform", "—")
            case .oxygen: return ("Overnight SpO₂", "—")
            case .sleep: return ("Waiting for sleep data", "—")
            default: return (signal.name == kind.rawValue ? "No recent readings" : signal.name, "—")
            }
        }
        let value = signal.format(raw)
        switch signal {
        case .steps: return ("Estimated steps", value)
        case .oxygen: return ("Overnight SpO₂", value + "%")
        case .optical: return (raw == 1 ? "Recording" : "Recordings",value)
        case .exertion: return ("Avg. intensity · raw",value)
        case .motion: return ("Time in motion",signal.elapsed(raw))
        case .bedtime: return ("Bedtime windows",signal.elapsed(raw))
        case .temperature: return ("Ring average",value + "°C")
        case .sessions: return ("Sensor events",value)
        default: return (signal.name, value + " " + signal.unit)
        }
    }

    private var readings: some View {
        VStack(spacing: 0) {
            HStack {
                Text(link.name).font(.headline)
                Spacer()
                if let signal = link.signal {
                    Label("\(signal) dBm", systemImage: "cellularbars")
                        .font(.footnote.monospacedDigit()).foregroundStyle(mint)
                } else {
                    Text("Bluetooth LE").font(.footnote).foregroundStyle(.secondary)
                }
            }.padding(.bottom, 14)
            Divider().overlay(.white.opacity(0.07))
            ForEach(RingQuery.allCases, id: \.self) { query in
                HStack(spacing: 12) {
                    Image(systemName: icon(for: query)).frame(width: 20).foregroundStyle(mint)
                    Text(query.rawValue).font(.subheadline)
                    Spacer(minLength: 3)
                    if link.current == query {
                        ProgressView().tint(mint)
                    } else if let result = link.results[query] {
                        if result == .locked {
                            Label("Locked", systemImage: "lock.fill").font(.footnote.weight(.medium))
                                .foregroundStyle(Color(red: 1, green: 0.8, blue: 0.53))
                        } else {
                            Text(result.description).font(.subheadline.monospacedDigit().weight(.medium))
                                .multilineTextAlignment(.trailing)
                        }
                    } else {
                        Text("—").foregroundStyle(.secondary)
                    }
                }.frame(minHeight: 43).padding(.top, query == .firmware ? 5 : 0)
            }
        }
        .padding(.horizontal, 18).padding(.top, 18).padding(.bottom, 9)
        .background(.white.opacity(0.049), in: RoundedRectangle(cornerRadius: 24))
        .overlay { RoundedRectangle(cornerRadius: 24).stroke(.white.opacity(0.09)) }
    }

    private func icon(for query: RingQuery) -> String {
        switch query {
        case .firmware: return "cpu"
        case .battery: return "battery.75"
        case .heart: return "heart"
        }
    }

    private var session: some View {
        NavigationStack {
            List {
                if link.hasActiveRing {
                    Section {
                        Toggle("Auto-sync every minute", isOn: $link.automatic).tint(mint)
                        if link.automatic { Toggle("Keep screen awake", isOn: $keepAwake).tint(mint) }
                        Toggle("Sync while locked", isOn: Binding(get: { link.lockedSync }, set: link.setLockedSync))
                            .tint(mint)
                        Toggle("Live heart rate", isOn: Binding(get: { link.frequentPulse }, set: link.setFrequentPulse))
                            .tint(mint)
                        if link.lockedSync && link.automatic {
                            if #available(iOS 26, *) {
                                LabeledContent("Bluetooth relaunch", value: access.canSync ? "Enabled" : "Needs access")
                            }
                            LabeledContent("Background App Refresh", value: alerts.refresh == .available ? "On" :
                                           (alerts.refresh == .restricted ? "Restricted" : "Off"))
                            if alerts.refresh != .available {
                                Text("For extra sync opportunities, turn off Low Power Mode and check Settings → General → Background App Refresh → RingScope.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        if let last = link.lastBackground {
                            LabeledContent("Last background read") {
                                Text(last, format: .dateTime.month().day().hour().minute())
                            }
                        }
                        if let feedback = link.syncFeedback { Text(feedback).font(.caption) }
                    } header: { Text("Bluetooth sync") }
                    footer: {
                        Text(!link.automatic ? "Auto-sync is paused, including background checks." :
                        (link.frequentPulse ?
                         "Requests live readings while open. With locked sync on, RingScope checks about every 3 minutes and briefly measures if needed. iOS controls timing. Movement can interrupt readings. Extra measurements use more battery and pause at 20%." :
                         "Sync runs every minute while open. With locked sync on, RingScope requests a check every 15 minutes. iOS decides when it runs. Unlock once after a restart."))
                    }
                    Section {
                        Toggle("20% battery alert", isOn: Binding(get: { alerts.enabled }, set: alerts.setEnabled))
                            .tint(mint)
                        if alerts.enabled && alerts.permission == .denied {
                            Button("Allow notifications in Settings") {
                                if let url = URL(string: UIApplication.openNotificationSettingsURLString) { openURL(url) }
                            }.tint(mint)
                        } else if alerts.enabled && alerts.permission == .notDetermined {
                            Button("Allow notifications") { alerts.foreground() }.tint(mint)
                        }
                    } header: { Text("Ring battery") }
                    footer: {
                        Text("Get one notification when a sync reads 20% or less. A reading above 20% resets the alert.")
                    }
                    Section {
                        ForEach(link.recordingFeatures, id: \.self) { feature in
                            if let mode = link.modes[feature], mode <= 1, feature.canConfigure {
                                Toggle(feature.label, isOn: Binding(get: { mode == 1 }, set: {
                                    link.setRecording(feature, enabled: $0)
                                })).tint(mint).disabled(link.syncing)
                            } else if let mode = link.modes[feature] {
                                let labels = [0:"Off", 1:"Automatic", 2:"On demand", 3:"Live"]
                                LabeledContent(feature.label, value: labels[Int(mode)] ?? "Unknown")
                            } else {
                                LabeledContent(feature.label, value: link.syncing ? "Checking…" : "Unavailable")
                            }
                        }
                        if let message = link.settingFeedback {
                            Text(message).font(.caption).foregroundStyle(.secondary)
                        }
                    } header: { Text("Automatic recording on the ring") }
                    footer: { Text("Blood oxygen is measured during sleep. Extra sensors use more battery. Switches update after the ring confirms the change.") }
                }
                if let versions = link.versions {
                    Section(link.name) {
                        LabeledContent("Firmware", value: versions.firmware)
                        LabeledContent("Ring API", value: versions.api)
                        LabeledContent("Bluetooth stack", value: versions.bluetooth)
                        LabeledContent("Bootloader", value: versions.bootloader)
                    }
                }
                if !link.rawRecords.isEmpty {
                    Section {
                        ForEach(Array(Set(link.rawRecords.map(\.category))).sorted(), id: \.self) { category in
                            LabeledContent(category, value: String(link.rawRecords.filter { $0.category == category }.count))
                        }
                        NavigationLink("View raw records") {
                            List { RecordSections(records: link.rawRecords, readings: link.heartReadings) }
                                .navigationTitle("Raw records")
                        }
                    } header: { Text("Recent sensor records") }
                    footer: { Text("Showing up to 1,000 recent records. Open Raw records on the dashboard for the full history.") }
                }
                Section("Bluetooth session") {
                    if link.log.isEmpty { Text("Start a check to see connection details here.").foregroundStyle(.secondary) }
                    ForEach(Array(link.log.enumerated()), id: \.offset) { index, event in
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            Text(String(format: "%02d", index + 1)).foregroundStyle(mint).font(.caption.monospaced())
                            Text(event).font(.subheadline)
                        }
                    }
                }
                if link.checkedAt != nil {
                    Section {
                        ShareLink(item: link.log.joined(separator: "\n")) {
                            Label("Share session details", systemImage: "square.and.arrow.up")
                        }.tint(mint)
                    } footer: {
                        Text("Includes connection status, versions and any battery level. Includes record counts. Excludes keys, device identifiers and raw readings.")
                    }
                }
                if link.canVerifySavedKey {
                    Section {
                        Button("Set up after a factory reset") { showSession = false; link.afterReset() }
                    } footer: {
                        Text("For the same ring after a completed factory reset. The app will ask before sending the saved key.")
                    }
                }
                Section("What this checks") {
                    Text("RingScope checks firmware, battery and daytime heart rate. After successful authentication it also reads up to 8,192 stored events per sync. Live heart rate listens for new readings while the app is open.")
                    Text("Set up this ring registers a key for a new Ring 4. Only use it for your own ring that has never been set up. The key stays in this iPhone’s Keychain. Switching phones or apps may require a reset.")
                    Text("Bluetooth pairing lets your phone talk to the ring. Some replies also require an app key. A locked reading means the ring asked for that key.")
                    if case let .heartPayload(bytes) = link.results[.heart] {
                        Text("Latest daytime HR payload").font(.headline)
                        Text(bytes.map { String(format: "%02X", $0) }.joined(separator: " ")).font(.body.monospaced())
                    }
                }.font(.subheadline)
            }
            .navigationTitle("Ring settings").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { showSession = false }.tint(mint) }
        }
    }
}

// A tilted band with different reflections on the inner and outer surfaces.
private struct RingArtwork: View {
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var sweep = false

    var body: some View {
        ZStack {
            Circle().stroke(.white.opacity(0.09), style: StrokeStyle(lineWidth: 5, dash: [1, 6]))
            if active && !reduceMotion {
                Circle().trim(from: 0, to: 0.25)
                    .stroke(AngularGradient(colors: [mint.opacity(0), mint, .clear], center: .center, startAngle: .zero, endAngle: .degrees(175)),
                            style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(sweep ? 360 : 0))
                    .onAppear { sweep = false; withAnimation(.linear(duration: 1.9).repeatForever(autoreverses: false)) { sweep = true } }
            }
            Canvas { context, size in
                let k = size.width / 200
                context.scaleBy(x: k, y: k)
                let rim = CGRect(x: 14, y: 30, width: 172, height: 121)
                let hollow = rim.insetBy(dx: 11, dy: 9)
                let back = rim.offsetBy(dx: 0, dy: 20)
                func band(_ outer: CGRect, _ inner: CGRect, _ colors: [Color]) {
                    var path = Path(ellipseIn: outer)
                    path.addEllipse(in: inner)
                    context.fill(path, with: .linearGradient(Gradient(colors: colors),
                                 startPoint: CGPoint(x: outer.minX, y: 0), endPoint: CGPoint(x: outer.maxX, y: 0)),
                                 style: FillStyle(eoFill: true))
                }
                var outer = Path(ellipseIn: back)
                outer.addRect(CGRect(x: 14, y: rim.midY, width: 172, height: 20))
                var lower = context
                lower.clip(to: Path(CGRect(x: 0, y: rim.midY, width: 200, height: 100)))
                var mask = Path(CGRect(x: 0, y: 0, width: 200, height: 200))
                mask.addEllipse(in: rim)
                lower.clip(to: mask, style: FillStyle(eoFill: true))
                lower.fill(outer, with: .linearGradient(Gradient(colors: [.gray, .white, .gray, .black, .gray, .white, .gray, .black]),
                           startPoint: CGPoint(x: 14, y: 0), endPoint: CGPoint(x: 186, y: 0)))
                var inside = context
                inside.clip(to: Path(ellipseIn: hollow))
                var wall = Path(ellipseIn: hollow)
                wall.addEllipse(in: hollow.offsetBy(dx: 0, dy: 22))
                inside.fill(wall, with: .linearGradient(Gradient(colors: [.gray, .black, .gray, .black, .gray, .black]),
                            startPoint: CGPoint(x: 25, y: 0), endPoint: CGPoint(x: 175, y: 0)), style: FillStyle(eoFill: true))
                for x in [74.0, 100.0, 126.0] {
                    let y = x == 100 ? 50.0 : 53.0
                    let lens = Path(ellipseIn: CGRect(x: x - 4, y: y - 4, width: 8, height: 8))
                    inside.fill(lens, with: .color(x == 100 ? mint : .black))
                    inside.stroke(lens, with: .color(.white.opacity(0.45)), lineWidth: 0.7)
                }
                band(rim, hollow, [.gray, .white, .gray, .white, .gray, .white, .gray])
                context.stroke(Path(ellipseIn: rim), with: .color(.white.opacity(0.65)), lineWidth: 0.7)
                context.stroke(Path(ellipseIn: hollow), with: .color(.white.opacity(0.88)), lineWidth: 0.7)
            }
            .rotationEffect(.degrees(-24))
            .shadow(color: .black.opacity(0.36), radius: 12, y: 10)
        }
        .aspectRatio(1, contentMode: .fit)
    }
}
