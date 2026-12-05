import AVFoundation
import Combine
import Darwin
import Foundation

enum Microphone: String, CaseIterable, Identifiable {
    case automatic = "Automatic"
    case airPods = "Bluetooth microphone"
    case iPhone = "iPhone microphone"
    case wired = "Wired / USB"
    var id: String { rawValue }
}

struct RouteReport {
    var input = "Unavailable"
    var output = "Unavailable"
    var ports: [String] = []
    var headphones = false
    var inputLatency = 0.0
    var outputLatency = 0.0
    var bufferDuration = 0.0
    var sampleRate = 0.0
    var qualitySupported: Bool?
    var qualityEnabled: Bool?
    var estimatedRoundTrip: Double { inputLatency + outputLatency + 2 * bufferDuration }

    init() {}

    init(_ session: AVAudioSession) {
        let route = session.currentRoute
        input = route.inputs.map { "\($0.portName) (\($0.portType.rawValue))" }.joined(separator: ", ")
        output = route.outputs.map { "\($0.portName) (\($0.portType.rawValue))" }.joined(separator: ", ")
        ports = (route.inputs + route.outputs).map(\.uid)
        headphones = !route.outputs.isEmpty && route.outputs.allSatisfy {
            [.headphones, .bluetoothA2DP, .bluetoothHFP, .bluetoothLE].contains($0.portType)
        }
        inputLatency = session.inputLatency
        outputLatency = session.outputLatency
        bufferDuration = session.ioBufferDuration
        sampleRate = session.sampleRate
        let capability = route.inputs.first?.bluetoothMicrophoneExtension?.highQualityRecording
        qualitySupported = capability?.isSupported
        qualityEnabled = capability?.isEnabled
    }
}

@MainActor
final class Studio: ObservableObject {
    @Published var project: SongProject
    @Published var position = 0.0
    @Published var mode: Mode = .idle
    @Published var monitoring = false { didSet { applyMix() } }
    @Published var microphone: Microphone = .automatic
    @Published var preferredInputID: String?
    @Published var highQuality = false
    @Published var report = RouteReport()
    @Published var inputs: [AVAudioSessionPortDescription] = []
    @Published var routeNote: String?
    @Published var error: String?
    @Published var waveform: [Float] = []
    @Published var takeDuration = 0.0
    @Published var preparing = false
    @Published var shareURL: URL?
    @Published var exporting = false

    enum Mode: Equatable { case idle, instrumental, recording, review }

    let video: AVPlayer
    private let session = AVAudioSession.sharedInstance()
    private var graph: PerformanceGraph?
    private var capture: Capture?
    private var musicFile: AVAudioFile?
    private var takeFile: AVAudioFile?
    private var startHostTime: UInt64 = 0
    private var startPosition = 0.0
    private var endPosition = 0.0
    private var observers: [any NSObjectProtocol] = []
    private var timer: Timer?
    private var isOpen = false
    private var microphoneGranted = false

    init(project: SongProject) {
        self.project = project
        video = AVPlayer(url: project.video)
        video.isMuted = true
        video.automaticallyWaitsToMinimizeStalling = false
    }

    var playbackDuration: Double {
        max(project.duration,
            (project.takeOffset ?? 0) + project.mix.offset + takeDuration - project.mix.trimEnd)
    }

    func open() async {
        guard !isOpen else { return }
        isOpen = true
        observeAudio()
        await loadWaveform()
        guard isOpen else { return }
        await prepare()
    }

    func close() {
        isOpen = false
        stop()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
    }

    func prepare() async {
        guard !preparing, isOpen, mode == .idle else { return }
        preparing = true
        defer { preparing = false }
        let permission = AVAudioApplication.shared.recordPermission
        if permission == .undetermined {
            microphoneGranted = await AVAudioApplication.requestRecordPermission()
        } else {
            microphoneGranted = permission == .granted
        }
        guard isOpen else { return }
        do { try configureSession(inputRequired: microphoneGranted) }
        catch { self.error = error.localizedDescription }
    }

    func changeRoute() {
        guard mode == .idle else { return }
        do { try configureSession(inputRequired: microphoneGranted) }
        catch { self.error = error.localizedDescription }
    }

    private func configureSession(inputRequired: Bool) throws {
        routeNote = nil
        if !inputRequired {
            try session.setCategory(.playback, mode: .default)
            try session.setActive(true)
            refreshRoute()
            return
        }

        let manualPort = session.availableInputs?.first { $0.uid == preferredInputID }
        let phoneMic = manualPort?.portType == .builtInMic ||
            (preferredInputID == nil && microphone == .iPhone)
        var options: AVAudioSession.CategoryOptions = [.defaultToSpeaker, .allowBluetoothA2DP]
        if !phoneMic { options.insert(.allowBluetoothHFP) }

        func activate(_ selectedOptions: AVAudioSession.CategoryOptions) throws {
            try session.setCategory(.playAndRecord, mode: .default, options: selectedOptions)
            try? session.setPreferredSampleRate(48_000)
            try? session.setPreferredIOBufferDuration(0.005)
            try session.setActive(true)
        }

        let wantsQuality = highQuality && !phoneMic
        if wantsQuality {
            do {
                try activate(options.union(.bluetoothHighQualityRecording))
            } catch {
                try activate(options)
                routeNote = "High-quality Bluetooth request failed. Standard Bluetooth routing is active."
            }
        } else {
            try activate(options)
        }

        let available = session.availableInputs ?? []
        let requested: AVAudioSessionPortDescription?
        if let preferredInputID {
            requested = available.first { $0.uid == preferredInputID }
        } else {
            switch microphone {
            case .automatic: requested = nil
            case .iPhone: requested = available.first { $0.portType == .builtInMic }
            case .airPods: requested = available.first { $0.portType == .bluetoothHFP || $0.bluetoothMicrophoneExtension != nil }
            case .wired: requested = available.first { [.headsetMic, .usbAudio, .lineIn].contains($0.portType) }
            }
        }
        do { try session.setPreferredInput(requested) }
        catch { routeNote = "iOS could not select the requested microphone. The active input is shown below." }
        if requested == nil && (preferredInputID != nil || microphone != .automatic) {
            routeNote = "The requested microphone is unavailable. The active input is shown below."
        }
        refreshRoute()
        if wantsQuality && report.qualityEnabled != true && routeNote == nil {
            routeNote = "High-quality Bluetooth was requested. iOS reports that it is inactive on this route."
        }
    }

    private func refreshRoute() {
        report = RouteReport(session)
        inputs = session.availableInputs ?? []
        if !report.headphones { monitoring = false }
    }

    func applyMix() {
        let gain: Float
        switch mode {
        case .recording: gain = monitoring && report.headphones ? project.mix.monitor : 0
        case .review: gain = project.mix.vocal
        default: gain = 0
        }
        graph?.apply(project.mix, voiceGain: gain)
    }

    func save() {
        project.updated = Date()
        do { try ProjectStore.save(project) }
        catch { self.error = error.localizedDescription }
    }

    func seek(_ newPosition: Double) {
        guard mode == .idle else { return }
        position = min(max(0, newPosition), playbackDuration)
        video.seek(to: CMTime(seconds: min(position, project.duration), preferredTimescale: 600),
                   toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func start(_ next: Mode) {
        guard !preparing, mode == .idle else { return }
        do {
            if next == .recording {
                guard microphoneGranted else { throw StudioError.message("Enable microphone access in Settings to record a take.") }
                if position >= project.duration - 0.05 { seek(0) }
            }
            // Avoid reconfiguring an already-primed recording route on every take.
            if session.category != .playAndRecord || !microphoneGranted {
                try configureSession(inputRequired: next == .recording)
            }
            refreshRoute()
            let instrumental = try AVAudioFile(forReading: project.instrumental)
            let previousTake = try next == .review ? project.take.map { try AVAudioFile(forReading: $0) } : nil
            let graph = try PerformanceGraph(musicFormat: instrumental.processingFormat,
                voiceFormat: previousTake?.processingFormat, live: next == .recording)
            self.graph = graph
            musicFile = instrumental
            takeFile = previousTake
            mode = next
            applyMix()

            if next == .recording {
                let input = graph.engine.inputNode
                let format = input.outputFormat(forBus: 0)
                let url = project.folder.appendingPathComponent("Take-\(UUID().uuidString).caf")
                let writer = try Capture(url: url, format: format)
                capture = writer
                input.installTap(onBus: 0, bufferSize: 512, format: format) { buffer, time in
                    writer.receive(buffer, at: time)
                }
            }

            endPosition = next == .review ? playbackDuration : project.duration
            startPosition = position >= endPosition - 0.05 ? 0 : position
            let frame = min(instrumental.length,
                            AVAudioFramePosition((startPosition * instrumental.processingFormat.sampleRate).rounded()))
            if frame < instrumental.length {
                graph.music.scheduleSegment(instrumental, startingFrame: frame,
                    frameCount: AVAudioFrameCount(min(instrumental.length - frame, AVAudioFramePosition(UInt32.max))), at: nil)
            }
            let vocal = previousTake.flatMap { VocalSegment(file: $0, project: project, position: startPosition) }
            if let previousTake, let vocal {
                graph.voice?.scheduleSegment(previousTake, startingFrame: vocal.firstFrame, frameCount: vocal.frames, at: nil)
            }
            graph.engine.prepare()
            try graph.engine.start()
            startHostTime = mach_absolute_time() + AVAudioTime.hostTime(forSeconds: 0.20)
            graph.music.play(at: AVAudioTime(hostTime: startHostTime))
            if let vocal {
                graph.voice?.play(at: AVAudioTime(hostTime: startHostTime + AVAudioTime.hostTime(forSeconds: vocal.start)))
            }
            let host = CMTime(seconds: AVAudioTime.seconds(forHostTime: startHostTime), preferredTimescale: 1_000_000_000)
            if startPosition < project.duration {
                video.setRate(1, time: CMTime(seconds: startPosition, preferredTimescale: 600), atHostTime: host)
            }
            timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.tick() }
            }
        } catch {
            tearDown()
            self.error = error.localizedDescription
        }
    }

    func stop() {
        let previous = mode
        let writer = capture
        let origin = startHostTime
        let timelineStart = startPosition
        tearDown(removeTake: false)
        guard previous == .recording, let writer else { return }
        do {
            let first = try writer.finish()
            guard origin > 0 else { throw StudioError.message("The instrumental did not start.") }
            let previousTake = project.take
            var saved = project
            saved.takeOffset = timelineStart + AVAudioTime.seconds(forHostTime: first) - AVAudioTime.seconds(forHostTime: origin)
            saved.takeName = writer.url.lastPathComponent
            saved.mix.trimStart = 0
            saved.mix.trimEnd = 0
            saved.updated = Date()
            try ProjectStore.save(saved)
            project = saved
            position = timelineStart
            seek(position)
            if let previousTake { try? FileManager.default.removeItem(at: previousTake) }
            Task { await loadWaveform() }
        } catch {
            try? FileManager.default.removeItem(at: writer.url)
            self.error = error.localizedDescription
        }
    }

    private func tearDown(removeTake: Bool = true) {
        timer?.invalidate()
        timer = nil
        graph?.effects?.volume.outputVolume = 0
        if capture != nil { graph?.engine.inputNode.removeTap(onBus: 0) }
        graph?.engine.stop()
        graph?.music.stop()
        graph?.voice?.stop()
        if removeTake, let capture {
            _ = try? capture.finish()
            try? FileManager.default.removeItem(at: capture.url)
        }
        capture = nil
        graph = nil
        musicFile = nil
        takeFile = nil
        video.pause()
        mode = .idle
    }

    private func tick() {
        guard mode != .idle else { return }
        let elapsed = AVAudioTime.seconds(forHostTime: mach_absolute_time()) - AVAudioTime.seconds(forHostTime: startHostTime)
        position = min(endPosition, startPosition + max(0, elapsed))
        if position >= endPosition { stop() }
    }

    private func observeAudio() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let previous = self.report
                self.refreshRoute()
                if self.mode != .idle && (previous.ports != self.report.ports || previous.sampleRate != self.report.sampleRate) {
                    self.stop()
                    self.routeNote = "Audio route changed. Playback stopped and the captured take was saved when possible."
                }
                self.applyMix()
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) { [weak self] note in
            guard note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue else { return }
            Task { @MainActor in self?.stop() }
        })
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main) { [weak self] note in
            let engine = note.object as? AVAudioEngine
            Task { @MainActor in
                guard let self, self.graph?.engine === engine, self.mode != .idle else { return }
                self.stop()
                self.routeNote = "Audio hardware changed. Start again to use the new configuration."
            }
        })
    }

    private func loadWaveform() async {
        guard let take = project.take else { waveform = []; takeDuration = 0; return }
        if let file = try? AVAudioFile(forReading: take) {
            takeDuration = Double(file.length) / file.processingFormat.sampleRate
        }
        let bars = await StudioExport.waveform(take)
        if project.take == take { waveform = bars }
    }

    func export(compressed: Bool) {
        guard !exporting, mode == .idle else { return }
        exporting = true
        let snapshot = project
        Task {
            defer { exporting = false }
            do { shareURL = try await StudioExport.render(snapshot, compressed: compressed) }
            catch { self.error = error.localizedDescription }
        }
    }
}
