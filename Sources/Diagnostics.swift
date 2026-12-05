import Accelerate
import AVFoundation
import Combine
import SwiftUI

struct DiagnosticReading: Identifiable {
    let label: String
    let value: String
    var id: String { label }
}

struct DiagnosticSnapshot: Codable, Identifiable {
    var id = UUID()
    var date = Date()
    let microphone: String
    let bluetooth: String
    let region: String
    let account: String
    let signing: String
    let roundTrip: Double?
    let report: String
}

private final class LevelMeter {
    private let lock = NSLock()
    private var db = Float(-60)

    func read() -> Float {
        lock.lock()
        defer { lock.unlock() }
        return db
    }

    func update(_ buffer: AVAudioPCMBuffer) {
        guard buffer.frameLength > 0, let channels = buffer.floatChannelData, buffer.format.channelCount > 0 else { return }
        var rms = Float(0)
        vDSP_rmsqv(channels[0], 1, &rms, vDSP_Length(buffer.frameLength))
        guard lock.try() else { return }
        db = max(-60, min(0, 20 * log10f(max(rms, 0.000_001))))
        lock.unlock()
    }
}

@MainActor
final class AudioDiagnostics: ObservableObject {
    @Published var microphone: Microphone = .automatic
    @Published var bluetooth: BluetoothMode = .automatic
    @Published var route = RouteReport()
    @Published var running = false
    @Published var monitoring = false { didSet { apply() } }
    @Published var volume = Float(0.35) { didSet { apply() } }
    @Published var reverb = false { didSet { apply() } }
    @Published var preset: VocalPreset = .studio { didSet { apply() } }
    @Published var level = Float(-60)
    @Published var requested = false
    @Published var optionPresent = false
    @Published var issue: String?
    @Published var inputRate: Double?
    @Published var outputRate: Double?

    private let session = AVAudioSession.sharedInstance()
    private let meter = LevelMeter()
    private var engine: AVAudioEngine?
    private var probe: AVAudioEngine?
    private var dsp: VocalEffects?
    private var taps = false
    private var observations: [any NSObjectProtocol] = []
    private var timer: Timer?
    private var opened = false
    private var inputAllowed = false
    private var routeUpdating = false

    var locale: Locale { .autoupdatingCurrent }
    var region: String { locale.region?.identifier ?? "Unavailable" }

    var readings: [DiagnosticReading] {
        let delay = route.inputChannels > 0 && route.outputChannels > 0 ? milliseconds(route.estimatedRoundTrip) : "Unavailable"
        let active = monitoring && running && route.headphones
        return [
            row("Connected audio devices", fallback(route.connected)),
            row("Active input device", fallback(route.input)),
            row("Active output device", fallback(route.output)),
            row("Audio session category", fallback(route.category)),
            row("Audio session mode", fallback(route.mode)),
            row("Bluetooth profile", route.bluetoothProfile.isEmpty ? "Not reported on active route" : route.bluetoothProfile),
            row("Microphone preference", microphone.rawValue),
            row("Bluetooth preference", bluetooth.rawValue),
            row("High Quality Recording requested", requested ? "Yes" : "No"),
            row("HQ category option", optionPresent ? "Present" : "Absent"),
            row("High Quality Recording supported", availability(route.qualitySupported)),
            row("High Quality Recording enabled", availability(route.qualityEnabled)),
            row("Input sample rate", frequency(inputRate)),
            row("Output sample rate", frequency(outputRate)),
            row("Input latency", route.inputChannels > 0 ? milliseconds(route.inputLatency) : "Unavailable"),
            row("Output latency", route.outputChannels > 0 ? milliseconds(route.outputLatency) : "Unavailable"),
            row("I/O buffer duration", route.sampleRate > 0 ? milliseconds(route.bufferDuration) : "Unavailable"),
            row("Estimated round-trip latency", delay),
            row("Input channels", String(route.inputChannels)),
            row("Output channels", String(route.outputChannels)),
            row("Live monitoring", active ? "Active" : "Off"),
            row("Device region", region),
            row("Locale", locale.identifier),
            row("Session error / route note", issue ?? "None")
        ]
    }

    func open() {
        guard !opened else { return }
        opened = true
        probe = AVAudioEngine()
        enableNotifications()
        inputAllowed = AVAudioApplication.shared.recordPermission == .granted
        configure()
        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.opened else { return }
                self.refresh()
                self.level = self.running ? self.meter.read() : -60
            }
        }
    }

    func close() {
        guard opened else { return }
        opened = false
        stop()
        monitoring = false
        timer?.invalidate()
        timer = nil
        for observation in observations { NotificationCenter.default.removeObserver(observation) }
        observations.removeAll()
        probe = nil
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
    }

    func start() async {
        guard opened, !running else { return }
        if !inputAllowed { inputAllowed = await AVAudioApplication.requestRecordPermission() }
        guard opened else { return }
        guard inputAllowed else {
            issue = "Microphone permission is required for the level and monitoring test."
            return
        }
        configure()
        startEngine()
    }

    func change() {
        let resume = running
        stop()
        configure()
        if resume { startEngine() }
    }

    func reset() {
        stop()
        monitoring = false
        do {
            try session.setPreferredInput(nil)
            try session.setActive(false, options: .notifyOthersOnDeactivation)
        } catch {
            let resetError = describe(error)
            configure()
            issue = [resetError, issue].compactMap { $0 }.joined(separator: " ")
            return
        }
        configure()
    }

    func stop() {
        dsp?.volume.outputVolume = 0
        if let engine {
            if taps { engine.inputNode.removeTap(onBus: 0) }
            engine.stop()
        }
        taps = false
        engine = nil
        dsp = nil
        running = false
        level = -60
    }

    private func configure() {
        routeUpdating = true
        defer { routeUpdating = false; refresh() }
        requested = bluetooth == .highQuality
        issue = nil
        do {
            if inputAllowed {
                let result = try AudioRouting.activate(session, microphone: microphone, inputID: nil, bluetooth: bluetooth)
                issue = result.issue
                if requested && RouteReport(session).qualityEnabled != true && issue == nil {
                    issue = "iOS did not enable the high-quality option for this route."
                }
            } else {
                try session.setCategory(.playback, mode: .default)
                try session.setActive(true)
                issue = "Start the test to authorize and activate the microphone."
            }
        } catch { issue = describe(error) }
    }

    private func refresh() {
        let previous = route
        let current = RouteReport(session)
        route = current
        optionPresent = session.categoryOptions.contains(.bluetoothHighQualityRecording)
        if !current.headphones { monitoring = false }
        if running && !routeUpdating && (previous.ports != current.ports || previous.sampleRate != current.sampleRate) {
            stop()
            issue = "Audio route changed. Start the microphone test again on the current route."
        }
        guard let audioEngine = engine ?? probe else { return }
        let currentInput = inputAllowed && current.inputChannels > 0
            ? audioEngine.inputNode.outputFormat(forBus: 0).sampleRate : 0
        let currentOutput = current.outputChannels > 0 ? audioEngine.outputNode.inputFormat(forBus: 0).sampleRate : 0
        inputRate = currentInput > 0 ? currentInput : nil
        outputRate = currentOutput > 0 ? currentOutput : nil
    }

    private func startEngine() {
        guard inputAllowed, session.category == .playAndRecord else { return }
        let graph = AVAudioEngine()
        let input = graph.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else {
            issue = "iOS did not expose a usable microphone format."
            return
        }
        // Process a stereo signal even when the microphone captures mono.
        guard let stereo = AVAudioFormat(standardFormatWithSampleRate: format.sampleRate, channels: 2) else { return }
        let mixer = AVAudioMixerNode()
        graph.attach(mixer)
        graph.connect(input, to: mixer, format: format)
        let effects = VocalEffects(engine: graph, source: mixer, format: stereo)
        graph.connect(effects.volume, to: graph.mainMixerNode, format: stereo)
        graph.mainMixerNode.outputVolume = 0.65
        effects.volume.outputVolume = 0
        input.installTap(onBus: 0, bufferSize: 512, format: format) { [meter] buffer, _ in
            meter.update(buffer)
        }
        engine = graph
        dsp = effects
        taps = true
        do {
            try graph.start()
            running = true
            apply()
        } catch {
            stop()
            issue = describe(error)
        }
        refresh()
    }

    private func apply() {
        var mix = Mix()
        mix.preset = reverb ? preset : .original
        dsp?.apply(mix, volume: running && monitoring && route.headphones ? volume : 0)
    }

    private func enableNotifications() {
        let center = NotificationCenter.default
        observations.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        })
        observations.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) { [weak self] notification in
            guard notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue else { return }
            Task { @MainActor in
                self?.stop()
                self?.issue = "Audio was interrupted. Start the microphone test again when ready."
            }
        })
        observations.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main) { [weak self] notification in
            let changed = notification.object as? AVAudioEngine
            Task { @MainActor in
                guard let self, let changed, self.engine === changed else { return }
                self.stop()
                self.refresh()
            }
        })
    }

    func snapshot(account: String, signing: String) -> DiagnosticSnapshot {
        refresh()
        let now = Date()
        let lines = readings.map { "\($0.label): \($0.value)" }
        let header = [
            "Let’s Sing — Audio Diagnostics",
            "Date: \(now.formatted(date: .abbreviated, time: .standard))",
            "Device model: \(UIDevice.current.model)",
            "System: \(UIDevice.current.systemName) \(UIDevice.current.systemVersion)",
            "App Store account (manual): \(account.isEmpty ? "Unspecified" : account)",
            "Signing method (manual): \(signing.isEmpty ? "Unspecified" : signing)"
        ]
        let report = (header + lines + ["Round-trip latency is a session estimate, not an acoustic measurement."]).joined(separator: "\n")
        return DiagnosticSnapshot(date: now, microphone: microphone.rawValue, bluetooth: bluetooth.rawValue,
            region: region, account: account, signing: signing,
            roundTrip: route.inputChannels > 0 && route.outputChannels > 0 ? route.estimatedRoundTrip : nil,
            report: report)
    }

    private func fallback(_ value: String) -> String { value.isEmpty ? "Unavailable" : value }
    private func row(_ label: String, _ value: String) -> DiagnosticReading { DiagnosticReading(label: label, value: value) }
    private func availability(_ value: Bool?) -> String { value.map { $0 ? "Yes" : "No" } ?? "No Bluetooth mic capability reported" }
    private func frequency(_ hz: Double?) -> String { hz.map { "\(Int($0.rounded())) Hz" } ?? "Unavailable" }
    private func milliseconds(_ seconds: Double) -> String { String(format: "%.1f ms", seconds * 1000) }
    private func describe(_ error: Error) -> String {
        let error = error as NSError
        return "\(error.localizedDescription) (\(error.domain) \(error.code))"
    }
}

@MainActor
struct DiagnosticsView: View {
    @StateObject private var model = AudioDiagnostics()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("audioDiagnosticSnapshots") private var savedData = Data()
    @State private var account = ""
    @State private var signing = ""
    @State private var notice: String?

    private var saved: [DiagnosticSnapshot] {
        (try? JSONDecoder().decode([DiagnosticSnapshot].self, from: savedData)) ?? []
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Routing preferences") {
                    Picker("Microphone", selection: $model.microphone) {
                        ForEach(Microphone.allCases) { Text($0.rawValue).tag($0) }
                    }
                    Picker("Bluetooth", selection: $model.bluetooth) {
                        ForEach(BluetoothMode.allCases) { Text($0.rawValue).tag($0) }
                    }
                }
                Section("Live monitoring test") {
                    Button(model.running ? "Stop microphone test" : "Start microphone test",
                           systemImage: model.running ? "stop.fill" : "mic.fill") {
                        if model.running { model.stop() }
                        else { Task { await model.start() } }
                    }
                    Toggle("Monitor through headphones", isOn: $model.monitoring)
                        .disabled(!model.running || !model.route.headphones)
                    if !model.route.headphones {
                        Text("Monitoring is muted until iOS routes audio to headphones.").font(.footnote)
                    }
                    LabeledContent("Monitor volume") {
                        Slider(value: $model.volume, in: 0...0.8).accessibilityLabel("Monitor volume")
                    }
                    Toggle("Reverb", isOn: $model.reverb)
                    Picker("Preset", selection: $model.preset) {
                        ForEach(VocalPreset.allCases) { Text($0.rawValue).tag($0) }
                    }
                    Gauge(value: model.level, in: -60...0) {
                        Text("Microphone level")
                    } currentValueLabel: { Text("\(Int(model.level)) dBFS") }
                    .tint(.pink)
                    Button("Reset audio session", systemImage: "arrow.counterclockwise") { model.reset() }
                }
                Section {
                    ForEach(model.readings) { reading in
                        LabeledContent(reading.label, value: reading.value)
                    }
                } header: {
                    Text("Active session")
                } footer: {
                    Text("Device names reflect available inputs and active outputs. Round-trip latency is estimated from the session’s input, output and buffer delays.")
                }
                Section("Compare configurations") {
                    TextField("App Store account or region (optional)", text: $account)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField("Signing method (optional)", text: $signing)
                    Button("Save diagnostic", systemImage: "tray.and.arrow.down") {
                        let record = model.snapshot(account: account, signing: signing)
                        store([record] + saved)
                        notice = "Diagnostic saved on this device."
                    }
                    Button("Copy Diagnostics", systemImage: "document.on.document") {
                        UIPasteboard.general.string = model.snapshot(account: account, signing: signing).report
                        notice = "Diagnostic copied."
                    }
                    if let notice { Text(notice).font(.footnote).foregroundStyle(.secondary) }
                }
                if !saved.isEmpty {
                    Section("Saved diagnostics") {
                        ForEach(saved) { record in
                            NavigationLink {
                                ScrollView {
                                    Text(record.report).font(.body.monospaced()).textSelection(.enabled).padding()
                                }
                                .navigationTitle("Saved diagnostic")
                                .toolbar {
                                    Button("Copy", systemImage: "document.on.document") {
                                        UIPasteboard.general.string = record.report
                                    }
                                }
                            } label: {
                                VStack(alignment: .leading) {
                                    Text(record.date.formatted(date: .abbreviated, time: .shortened))
                                    Text("\(record.microphone) · \(record.bluetooth) · \(record.region)")
                                        .font(.caption).foregroundStyle(.secondary)
                                    if let time = record.roundTrip {
                                        Text("Estimated round trip: \(time * 1000, specifier: "%.1f") ms")
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    let context = [record.account, record.signing].filter { !$0.isEmpty }
                                    if !context.isEmpty {
                                        Text(context.joined(separator: " · ")).font(.caption2).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                        .onDelete { offsets in
                            var remaining = saved
                            remaining.remove(atOffsets: offsets)
                            store(remaining)
                        }
                    }
                }
            }
            .navigationTitle("Audio Diagnostics")
            .toolbar { Button("Done") { dismiss() } }
        }
        .onAppear { model.open() }
        .onDisappear { model.close() }
        .onChange(of: model.microphone) { _, _ in model.change() }
        .onChange(of: model.bluetooth) { _, _ in model.change() }
        .onChange(of: scenePhase) { _, phase in if phase == .background { model.stop() } }
    }

    private func store(_ records: [DiagnosticSnapshot]) {
        if let data = try? JSONEncoder().encode(records) { savedData = data }
    }
}
