import SwiftUI

@MainActor
struct StudioView: View {
    private enum Track: Int, CaseIterable {
        case full, instrumental, vocals

        var title: String {
            switch self {
            case .full: "Full Mix"
            case .instrumental: "Instrumental"
            case .vocals: "Vocals"
            }
        }
    }

    @StateObject private var studio: Studio
    @State private var fullScreen = false
    @State private var diagnostics = false
    @State private var showMonitoringRoutes = false
    @State private var track: Track = .full
    @State private var fullScreenMonitoring = false
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(StudioAppearance.preferenceKey) private var accent = StudioAppearance.officialAccent
    let close: () -> Void

    init(project: SongProject, close: @escaping () -> Void) {
        _studio = StateObject(wrappedValue: Studio(project: project))
        self.close = close
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    if !fullScreen {
                        LyricsPanel(player: studio.video, fullScreen: false)
                            .aspectRatio(16/9, contentMode: .fit)
                            .clipShape(.rect(cornerRadius: 18))
                            .overlay(alignment: .bottomTrailing) {
                                Button("Full screen", systemImage: "arrow.up.left.and.arrow.down.right") { fullScreen = true }
                                    .labelStyle(.iconOnly)
                                    .buttonStyle(.glass)
                                    .padding(10)
                            }
                    }
                    transport
                    liveMonitoring
                    mixer
                    if studio.project.take != nil { editing }
                    monitoringLatency
                }
                .padding()
            }
            .background { Color.black.ignoresSafeArea() }
            .navigationTitle(studio.project.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        studio.close()
                        UIApplication.shared.isIdleTimerDisabled = false
                        close()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { studio.save() }
                }
            }
        }
        .task {
            UIApplication.shared.isIdleTimerDisabled = true
            await studio.open()
        }
        .onChange(of: studio.project.mix) { _, _ in studio.mixChanged() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { studio.setForeground(false) }
            else if phase == .active { studio.setForeground(true) }
        }
        .fullScreenCover(isPresented: $fullScreen) {
            ZStack(alignment: .topTrailing) {
                LyricsPanel(player: studio.video, fullScreen: true)
                    .ignoresSafeArea()
                Button("Close full screen", systemImage: "xmark") { fullScreen = false }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.glass)
                    .padding()
                VStack(spacing: 10) {
                    if fullScreenMonitoring {
                        VStack(alignment: .leading, spacing: 8) { monitoringControls }
                            .padding(14)
                            .frame(maxWidth: 340)
                            .glassEffect(in: .rect(cornerRadius: 22))
                    }
                    HStack(spacing: 16) {
                        Button(fullScreenMonitoring ? "Hide monitoring controls" : "Monitoring controls",
                               systemImage: studio.monitorActive ? "headphones.circle.fill" : "headphones") {
                            fullScreenMonitoring.toggle()
                        }
                        .labelStyle(.iconOnly)
                        if studio.mode == .recording {
                            Text(clock(studio.position)).monospacedDigit()
                        } else {
                            Button(studio.mode == .playing ? "Pause" : "Play",
                                   systemImage: studio.mode == .playing ? "pause.fill" : "play.fill") {
                                studio.playPause()
                            }
                            .labelStyle(.iconOnly)
                        }
                        Button(studio.mode == .recording ? "Stop recording" : "Record",
                               systemImage: studio.mode == .recording ? "stop.fill" : "record.circle") {
                            studio.recordStop()
                        }
                        .labelStyle(.iconOnly)
                    }
                    .font(.title3)
                    .buttonStyle(.glass)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                .padding()
            }
        }
        .sheet(isPresented: $diagnostics) { DiagnosticsView(studio: studio) }
        .alert("Studio", isPresented: Binding(get: { studio.error != nil }, set: { if !$0 { studio.error = nil } })) {
            Button("OK") { studio.error = nil }
        } message: { Text(studio.error ?? "") }
    }

    private var transport: some View {
        VStack(spacing: 9) {
            TimelineWaveform(
                bars: studio.waveform, position: studio.position, duration: studio.playbackDuration,
                canSeek: studio.mode != .recording && !studio.preparing,
                begin: studio.beginScrub, seek: studio.scrub, end: studio.endScrub
            )
            .frame(height: 76)
            .overlay(alignment: .topTrailing) {
                if studio.waveformUpdating {
                    ProgressView().controlSize(.mini).padding(7).allowsHitTesting(false)
                }
            }
            HStack {
                Text(clock(studio.position)).foregroundStyle(.primary)
                Spacer()
                Text(clock(studio.playbackDuration))
            }
            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            HStack(spacing: 17) {
                Button("Back 10 seconds", systemImage: "gobackward.10") { studio.jump(by: -10) }
                    .buttonStyle(.glass)
                    .disabled(studio.mode == .recording)
                Button(studio.mode == .playing ? "Pause" : "Play",
                       systemImage: studio.mode == .playing ? "pause.fill" : "play.fill") { studio.playPause() }
                    .buttonStyle(.glassProminent)
                    .disabled(studio.mode == .recording)
                Button(studio.mode == .recording ? "Stop recording" : "Record",
                       systemImage: studio.mode == .recording ? "stop.fill" : "record.circle") { studio.recordStop() }
                    .buttonStyle(.glass)
                    .foregroundStyle(studio.mode == .recording ? AnyShapeStyle(.red) : AnyShapeStyle(.tint))
                Button("Forward 10 seconds", systemImage: "goforward.10") { studio.jump(by: 10) }
                    .buttonStyle(.glass)
                    .disabled(studio.mode == .recording)
            }
            .labelStyle(.iconOnly)
            .font(.title2)
            .controlSize(.large)
            .disabled(studio.preparing || studio.exporting)
        }
    }

    private var liveMonitoring: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Text("Live Monitoring").font(.title3.bold())
                Spacer()
                Button("Audio diagnostics", systemImage: "info.circle") { diagnostics = true }
                    .labelStyle(.iconOnly)
            }
            monitoringControls
            DisclosureGroup("Microphone and Bluetooth", isExpanded: $showMonitoringRoutes) {
                VStack(alignment: .leading, spacing: 12) {
                    routeMenu("Microphone requested", options: Microphone.allCases, selection: studio.monitoring.microphone) {
                        studio.chooseMicrophone($0)
                    }
                    routeMenu("Bluetooth mode requested", options: BluetoothMode.allCases, selection: studio.monitoring.bluetooth) {
                        studio.chooseBluetooth($0)
                    }
                    Toggle("Low Latency Monitoring", isOn: Binding(
                        get: { studio.monitoring.lowLatency }, set: { studio.setLowLatency($0) }
                    ))
                    if studio.monitoring.lowLatency {
                        Text("Requests a shorter I/O buffer and sends the processed mic directly to the headphone mix. The master room and mix limiter still apply to the accompaniment.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .disabled(!studio.canChangeRoute)
                .padding(.top, 8)
                if studio.mode == .recording {
                    Text("Stop recording to change the microphone, Bluetooth mode or latency profile.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                LabeledContent("Active Bluetooth mode", value: studio.activeBluetooth)
                LabeledContent("Active input", value: studio.report.input.isEmpty ? "None" : studio.report.input)
                LabeledContent("Active output", value: studio.report.output.isEmpty ? "None" : studio.report.output)
                LabeledContent("Sample rate", value: studio.report.sampleRate > 0 ? "\(Int(studio.report.sampleRate.rounded())) Hz" : "Unavailable")
                LabeledContent("HQ requested", value: studio.monitoring.bluetooth == .highQuality ? "Yes" : "No")
                LabeledContent("HQ supported", value: availability(studio.report.qualitySupported))
                LabeledContent("HQ enabled", value: availability(studio.report.qualityEnabled))
                if let note = studio.routeNote { Text(note).font(.footnote).foregroundStyle(.secondary) }
                Button("Latency and Bluetooth Diagnostics", systemImage: "waveform.path") { diagnostics = true }
                    .font(.footnote)
            }
            .font(.subheadline)
        }
    }

    private func routeMenu<Option: RawRepresentable & Identifiable & Equatable>(
        _ title: String, options: [Option], selection: Option, choose: @escaping (Option) -> Void
    ) -> some View where Option.RawValue == String {
        Menu {
            ForEach(options) { option in
                Button {
                    choose(option)
                } label: {
                    if selection == option { Label(option.rawValue, systemImage: "checkmark") }
                    else { Text(option.rawValue) }
                }
            }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title).foregroundStyle(.primary)
                Spacer()
                Text(selection.rawValue).multilineTextAlignment(.trailing)
                Image(systemName: "chevron.up.chevron.down").font(.caption2)
            }
        }
        .accessibilityLabel(title)
        .accessibilityValue(selection.rawValue)
    }

    private func availability(_ value: Bool?) -> String {
        value.map { $0 ? "Yes" : "No" } ?? "Not reported"
    }

    private var monitoringLatency: some View {
        let route = studio.report
        let estimate = route.estimatedRoundTrip
        return VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("Monitoring Latency").font(.title3.bold())
                Spacer()
                Button("Audio diagnostics", systemImage: "info.circle") { diagnostics = true }
                    .labelStyle(.iconOnly)
            }
            if let estimate {
                let comfort = MonitoringComfort(seconds: estimate)
                Gauge(value: min(100, estimate * 1_000), in: 0...100) {
                    Text("Estimated round trip")
                } currentValueLabel: {
                    Text(milliseconds(estimate) + " · " + comfort.rawValue).monospacedDigit()
                }
                .gaugeStyle(.linearCapacity)
            } else {
                LabeledContent("Estimated round trip", value: "Unavailable")
            }
            LabeledContent("Input latency", value: milliseconds(route.inputChannels > 0 ? route.inputLatency : nil))
            LabeledContent("Output latency", value: milliseconds(route.outputChannels > 0 ? route.outputLatency : nil))
            LabeledContent("I/O buffer duration", value: milliseconds(route.bufferDuration > 0 ? route.bufferDuration : nil))
            LabeledContent("Reported processing latency", value: milliseconds(studio.processingLatency))
            LabeledContent("Active input", value: route.input.isEmpty ? "None" : route.input)
            LabeledContent("Active output", value: route.output.isEmpty ? "None" : route.output)
            LabeledContent("Active Bluetooth mode", value: studio.activeBluetooth)
            Text("The gauge adds iOS’s reported input and output delays. The I/O cycle and reported audio-unit processing are shown separately. Bluetooth transport and acoustic delay can differ. The comfort labels are guidance for singing.")
                .font(.footnote).foregroundStyle(.secondary)
            Text("Moving a recorded take changes its alignment during playback and export.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .font(.subheadline)
    }

    private func milliseconds(_ seconds: TimeInterval?) -> String {
        seconds.map { String(format: "%.1f ms", $0 * 1_000) } ?? "Unavailable"
    }

    @ViewBuilder private var monitoringControls: some View {
        Toggle("Hear myself while singing", isOn: Binding(
            get: { studio.monitoring.enabled }, set: { studio.setMonitoring($0) }
        ))
        if studio.monitoring.enabled {
            NumericSlider("Monitor Volume", value: $studio.monitoring.volume, range: 0...0.8)
            Toggle("Monitoring anti-clipping", isOn: $studio.monitoring.antiClipping)
            if !studio.report.headphones {
                Text("Connect headphones to hear your microphone.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if studio.monitorActive {
                Label("Headphone monitoring active", systemImage: "headphones")
                    .font(.caption).foregroundStyle(.tint)
            } else {
                Text("Monitoring is ready for recording.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var mixer: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Mixer").font(.title3.bold())
            MixerSegments(items: Track.allCases.map(\.title), accent: accent, selection: Binding(
                get: { track.rawValue }, set: { if let section = Track(rawValue: $0) { track = section } }
            ))
            .fixedSize(horizontal: false, vertical: true)
            switch track {
            case .full:
                NumericSlider("Master Volume", value: $studio.project.mix.console.master)
                NumericSlider("Instrumental / vocal balance", value: $studio.project.mix.console.balance, range: -1...1)
                Toggle("Mix anti-clipping", isOn: $studio.project.mix.console.antiClipping)
                RoomControls(title: "Full mix room", room: $studio.project.mix.console.masterRoom)
                Gauge(value: studio.outputLevel, in: -60...0) {
                    Text("Output level")
                } currentValueLabel: { Text("\(Int(studio.outputLevel)) dBFS") }
            case .instrumental:
                NumericSlider("Instrumental Volume", value: $studio.project.mix.instrumental)
                HStack {
                    Toggle("Solo", isOn: $studio.project.mix.console.instrumentalSolo)
                    Toggle("Mute", isOn: $studio.project.mix.console.instrumentalMute)
                }
                .toggleStyle(.button)
                RoomControls(title: "Instrumental room", room: $studio.project.mix.console.instrumentalRoom)
                Button("Reset instrumental", systemImage: "arrow.counterclockwise") {
                    studio.project.mix.resetInstrumental()
                }
            case .vocals:
                NumericSlider("Vocal Volume", value: $studio.project.mix.vocal)
                Picker("Vocal preset", selection: $studio.project.mix.preset) {
                    ForEach(VocalPreset.allCases) { Text($0.rawValue).tag($0) }
                }
                NumericSlider("Intensity", value: $studio.project.mix.intensity)
                NumericSlider("Space", value: $studio.project.mix.space, range: 0...1.5)
                HStack {
                    Toggle("Solo", isOn: $studio.project.mix.console.vocalsSolo)
                    Toggle("Mute", isOn: $studio.project.mix.console.vocalsMute)
                }
                .toggleStyle(.button)
                Button("Reset vocals", systemImage: "arrow.counterclockwise") {
                    studio.project.mix.resetVocals()
                }
            }
        }
    }

    private var editing: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Edit take").font(.title3.bold())
            if studio.project.availableTakes.count > 1 {
                Picker("Recording", selection: Binding(
                    get: { studio.project.takeName ?? "" },
                    set: { name in
                        if let take = studio.project.availableTakes.first(where: { $0.name == name }) {
                            studio.selectTake(take)
                        }
                    })) {
                    ForEach(studio.project.availableTakes) { take in
                        Text(take.date.formatted(date: .abbreviated, time: .standard)).tag(take.name)
                    }
                }
            }
            LabeledContent("Vocal offset", value: String(format: "%.0f ms", studio.project.mix.offset * 1_000))
            Slider(value: $studio.project.mix.offset, in: -1...1, step: 0.005)
                .accessibilityLabel("Vocal offset")
            if studio.takeDuration > 0.2 {
                LabeledContent("Trim start", value: String(format: "%.2f s", studio.project.mix.trimStart))
                Slider(value: $studio.project.mix.trimStart,
                       in: 0...max(0.01, studio.takeDuration - studio.project.mix.trimEnd - 0.1))
                    .accessibilityLabel("Trim start")
                LabeledContent("Trim end", value: String(format: "%.2f s", studio.project.mix.trimEnd))
                Slider(value: $studio.project.mix.trimEnd,
                       in: 0...max(0.01, studio.takeDuration - studio.project.mix.trimStart - 0.1))
                    .accessibilityLabel("Trim end")
            }
            if studio.exporting {
                ProgressView("Rendering performance…")
            } else {
                Menu("Export performance", systemImage: "square.and.arrow.up") {
                    Button("M4A") { studio.export(compressed: true) }
                    Button("WAV") { studio.export(compressed: false) }
                }
                if let url = studio.shareURL {
                    ShareLink(item: url) { Label("Share or save in Files", systemImage: "square.and.arrow.up") }
                }
            }
        }
        .disabled(studio.mode != .paused)
    }
}

private struct MixerSegments: UIViewRepresentable {
    let items: [String]
    let accent: Int
    @Binding var selection: Int

    func makeCoordinator() -> Coordinator { Coordinator(selection: $selection) }

    func makeUIView(context: Context) -> UISegmentedControl {
        let control = UISegmentedControl(items: items)
        control.accessibilityLabel = "Mixer section"
        control.setContentHuggingPriority(.defaultLow, for: .horizontal)
        control.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .valueChanged)
        return control
    }

    func updateUIView(_ uiView: UISegmentedControl, context: Context) {
        context.coordinator.selection = $selection
        uiView.selectedSegmentIndex = selection
        uiView.selectedSegmentTintColor = UIColor(StudioAppearance.color(accent))
        let brightness = ((accent >> 16 & 255) * 299 + (accent >> 8 & 255) * 587 + (accent & 255) * 114) / 1000
        uiView.setTitleTextAttributes([.foregroundColor: brightness >= 138 ? UIColor.black : UIColor.white], for: .selected)
    }

    final class Coordinator: NSObject {
        var selection: Binding<Int>
        init(selection: Binding<Int>) { self.selection = selection }
        @objc func changed(_ sender: UISegmentedControl) {
            selection.wrappedValue = sender.selectedSegmentIndex
        }
    }
}

private struct RoomControls: View {
    let title: String
    @Binding var room: RoomSettings

    var body: some View {
        Picker(title, selection: $room.preset) {
            ForEach(RoomSpace.allCases) { Text($0.rawValue).tag($0) }
        }
        if room.preset != .off {
            NumericSlider("Intensity", value: $room.intensity)
            NumericSlider("Space", value: $room.space, range: 0...1.5)
        }
    }
}

private struct NumericSlider: View {
    let title: String
    @Binding var value: Float
    let range: ClosedRange<Float>

    init(_ title: String, value: Binding<Float>, range: ClosedRange<Float> = 0...1) {
        self.title = title
        _value = value
        self.range = range
    }

    var body: some View {
        VStack(spacing: 2) {
            LabeledContent(title, value: "\(Int((value * 100).rounded()))%")
                .monospacedDigit()
            Slider(value: $value, in: range, step: 0.01).accessibilityLabel(title)
        }
    }
}

struct TimelineWaveform: View {
    let bars: [Float]
    let position: Double
    let duration: Double
    let canSeek: Bool
    let begin: () -> Void
    let seek: (Double) -> Void
    let end: () -> Void
    @State private var dragging = false

    var body: some View {
        GeometryReader { proxy in
            let playhead = proxy.size.width * min(1, max(0, position / max(duration, 0.001)))
            Canvas { context, size in
                let step = size.width / Double(max(1, bars.count))
                for (i, peak) in bars.enumerated() {
                    let height = max(1, CGFloat(min(1, peak)) * (size.height - 14))
                    let x = Double(i) * step
                    let rect = CGRect(x: x, y: (size.height - height) / 2, width: max(1, step * 0.72), height: height)
                    context.fill(Path(roundedRect: rect, cornerRadius: 1), with: x <= playhead ? .style(.tint) : .color(.white.opacity(0.28)))
                }
                var head = Path()
                head.move(to: CGPoint(x: playhead, y: 1))
                head.addLine(to: CGPoint(x: playhead, y: size.height - 1))
                context.stroke(head, with: .style(.tint), lineWidth: dragging ? 3 : 2)
            }
            .padding(.horizontal, 1)
            .background(.white.opacity(0.07), in: .rect(cornerRadius: 12))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { value in
                    guard canSeek else { return }
                    if !dragging { dragging = true; begin() }
                    seek(duration * min(1, max(0, value.location.x / max(1, proxy.size.width))))
                }
                .onEnded { _ in
                    guard dragging else { return }
                    dragging = false
                    end()
                })
        }
        .accessibilityLabel("Mix waveform")
        .accessibilityValue(clock(position))
        .accessibilityAdjustableAction { direction in
            guard canSeek else { return }
            switch direction {
            case .increment: begin(); seek(position + 5); end()
            case .decrement: begin(); seek(position - 5); end()
            @unknown default: break
            }
        }
    }
}

func clock(_ duration: Double) -> String {
    let seconds = Int(max(0, duration))
    return String(format: "%d:%02d", seconds / 60, seconds % 60)
}
