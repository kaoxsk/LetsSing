import AVFoundation
import Combine
import Darwin
import Foundation

struct StudioClock {
    let origin: UInt64
    let position: Double

    var videoTime: CMTime { CMTime(seconds: position, preferredTimescale: 60_000) }
    var hostTime: CMTime {
        CMTime(seconds: AVAudioTime.seconds(forHostTime: origin), preferredTimescale: 1_000_000_000)
    }

    func position(at time: UInt64) -> Double { position + max(0, alignment(of: time) - position) }
    func alignment(of time: UInt64) -> Double {
        position + AVAudioTime.seconds(forHostTime: time) - AVAudioTime.seconds(forHostTime: origin)
    }
    func hostTime(after offset: Double) -> UInt64 { origin + AVAudioTime.hostTime(forSeconds: offset) }
}

@MainActor
final class Studio: ObservableObject {
    @Published var project: SongProject
    @Published private(set) var position: Double
    @Published private(set) var mode: Mode = .paused
    @Published var monitoring = MonitoringPreferences.load() { didSet { monitoring.save(); applyMix() } }
    @Published private(set) var report = RouteReport()
    @Published private(set) var routeNote: String?
    @Published private(set) var processingLatency: TimeInterval?
    @Published var error: String?
    @Published private(set) var waveform: [Float] = []
    @Published private(set) var waveformUpdating = false
    @Published private(set) var takeDuration = 0.0
    @Published private(set) var preparing = false
    @Published private(set) var outputLevel = Float(-60)
    @Published private(set) var monitorActive = false
    @Published var shareURL: URL?
    @Published private(set) var exporting = false

    enum Mode: Equatable { case paused, playing, recording }

    let video: AVPlayer
    private let session = AVAudioSession.sharedInstance()
    private let outputMeter = LevelMeter()
    private var graph: PerformanceGraph?
    private var capture: Capture?
    private var musicFile: AVAudioFile?
    private var takeFile: AVAudioFile?
    private var clock: StudioClock?
    private var endPosition = 0.0
    private var observers: [any NSObjectProtocol] = []
    private var timer: Timer?
    private var waveformJob: Task<Void, Never>?
    private var saveJob: Task<Void, Never>?
    private var routeJob: Task<Void, Never>?
    private var configurationIssue: String?
    private var microphoneIssue: String?
    private var isOpen = false
    private var inForeground = true
    private var microphoneGranted = false
    private var primed = false
    private var resumeAfterScrub: Bool?
    private var graphPorts: [String] = []
    private var graphRate = 0.0

    init(project: SongProject) {
        self.project = project
        position = project.playhead
        video = AVPlayer(url: project.video)
        video.isMuted = true
        video.automaticallyWaitsToMinimizeStalling = false
        updateTakeDuration()
    }

    var playbackDuration: Double {
        max(project.duration,
            (project.takeOffset ?? 0) + project.mix.offset + takeDuration - project.mix.trimEnd)
    }

    var activeBluetooth: String {
        if report.qualityEnabled == true {
            return report.bluetoothProfile.isEmpty ? "High Quality Recording" : "High Quality Recording · " + report.bluetoothProfile
        }
        if !report.bluetoothProfile.isEmpty { return report.bluetoothProfile }
        return "No Bluetooth profile reported"
    }

    var diagnosticsRates: (input: Double?, output: Double?) {
        guard let graph else { return (nil, nil) }
        return (graph.livePath?.format.sampleRate, graph.engine.outputNode.inputFormat(forBus: 0).sampleRate)
    }

    func open() async {
        guard !isOpen else { return }
        isOpen = true
        observeAudio()
        setPosition(position, precise: true)
        refreshWaveform(debounce: false)
        preparing = true
        defer { preparing = false }
        let permission = AVAudioApplication.shared.recordPermission
        if permission == .undetermined {
            microphoneGranted = await AVAudioApplication.requestRecordPermission()
        } else {
            microphoneGranted = permission == .granted
        }
        guard isOpen else { return }
        do {
            try configureSession()
            await settleRoute()
            warmMonitorIfRequested()
        } catch { self.error = error.localizedDescription }
    }

    func close() {
        isOpen = false
        waveformJob?.cancel()
        saveJob?.cancel()
        routeJob?.cancel()
        suspend()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        primed = false
    }

    func setForeground(_ active: Bool) {
        inForeground = active
        if active { warmMonitorIfRequested() }
        else {
            routeJob?.cancel()
            suspend()
        }
    }

    private func suspend() {
        resumeAfterScrub = nil
        finishCurrent(rewarm: false)
        disposeGraph()
        save()
    }

    var canChangeRoute: Bool {
        mode != .recording && !preparing && !exporting && resumeAfterScrub == nil
    }

    func chooseMicrophone(_ choice: Microphone) {
        guard canChangeRoute else { return }
        monitoring.microphone = choice
        changeRoute()
    }

    func chooseBluetooth(_ choice: BluetoothMode) {
        guard canChangeRoute else { return }
        monitoring.bluetooth = choice
        changeRoute()
    }

    func setLowLatency(_ enabled: Bool) {
        guard canChangeRoute else { return }
        monitoring.lowLatency = enabled
        changeRoute()
    }

    private func changeRoute() {
        guard isOpen, inForeground else { return }
        let resume = mode == .playing
        if resume { finishCurrent(rewarm: false) }
        disposeGraph()
        preparing = true
        routeJob = Task {
            defer { preparing = false }
            do {
                try configureSession(reconfigure: true)
                await settleRoute()
                guard !Task.isCancelled, isOpen, inForeground else { return }
                preparing = false
                if resume { start(recording: false) }
                else { warmMonitorIfRequested() }
            } catch {
                routeNote = AudioRouting.describe(error)
            }
        }
    }

    func setMonitoring(_ enabled: Bool) {
        monitoring.enabled = enabled
        if mode == .paused {
            if enabled {
                if !primed && microphoneGranted && inForeground && canChangeRoute {
                    changeRoute()
                } else {
                    warmMonitorIfRequested()
                }
            } else { disposeGraph() }
        }
    }

    private func configureSession(reconfigure: Bool = false) throws {
        primed = false
        configurationIssue = nil
        microphoneIssue = nil
        if !microphoneGranted {
            try session.setCategory(.playback, mode: .default)
            try session.setActive(true)
        } else {
            configurationIssue = try AudioRouting.activate(session, preferences: monitoring, reconfigure: reconfigure)
            applyPreferredMicrophone()
        }
        primed = true
        refreshRoute()
    }

    private func applyPreferredMicrophone() {
        guard microphoneGranted else { return }
        do { microphoneIssue = try AudioRouting.preferMicrophone(monitoring.microphone, in: session) }
        catch { microphoneIssue = "iOS rejected the microphone preference: \(AudioRouting.describe(error))." }
    }

    private func settleRoute() async {
        // Some Bluetooth inputs become available just after the category change.
        try? await Task.sleep(for: .milliseconds(300))
        guard !Task.isCancelled, isOpen, inForeground, mode != .recording else { return }
        if !RouteReport(session, requestedMicrophone: monitoring.microphone).microphoneMatches {
            applyPreferredMicrophone()
        }
        refreshRoute()
    }

    private func refreshRoute() {
        report = RouteReport(session, requestedMicrophone: monitoring.microphone)
        var notes = [configurationIssue].compactMap { $0 }
        if microphoneGranted && !report.microphoneMatches && monitoring.microphone != .automatic {
            notes.append(microphoneIssue ?? "iOS is using a different input from the one requested.")
        } else if !microphoneGranted && (monitoring.microphone != .automatic || monitoring.bluetooth == .highQuality) {
            notes.append("Microphone access is required to apply recording preferences.")
        }
        if monitoring.bluetooth == .highQuality && report.qualityEnabled != true && configurationIssue == nil && microphoneGranted {
            notes.append(report.qualitySupported == false
                ? "The current input reports that it does not support HQ."
                : "iOS has not enabled HQ on the active input. The reported route is in use.")
        }
        if monitoring.lowLatency && report.bufferDuration > 0.003 {
            notes.append("iOS retained a longer I/O buffer on this route.")
        }
        routeNote = notes.isEmpty ? nil : notes.joined(separator: " ")
        applyMix()
    }

    private func applyMix() {
        let gain = MonitorGate.gain(requested: monitoring.enabled && (mode == .recording || mode == .paused),
                                    route: report, level: monitoring.volume)
        graph?.apply(project.mix, monitorGain: gain, monitorProtection: monitoring.antiClipping)
        monitorActive = gain > 0 && graph?.livePath != nil && graph?.engine.isRunning == true
        processingLatency = graph?.monitorProcessingLatency
    }

    func mixChanged() {
        applyMix()
        shareURL = nil
        if mode == .paused && position > playbackDuration { setPosition(playbackDuration, precise: true) }
        scheduleSave()
        refreshWaveform()
    }

    func save() {
        saveJob?.cancel()
        project.keepTakeEdits()
        project.playhead = position
        project.updated = Date()
        do { try ProjectStore.save(project) }
        catch { self.error = error.localizedDescription }
    }

    private func scheduleSave() {
        saveJob?.cancel()
        saveJob = Task {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            save()
        }
    }

    func playPause() {
        guard mode != .recording else { return }
        if mode == .playing { finishCurrent(rewarm: true) }
        else { start(recording: false) }
    }

    func recordStop() {
        if mode == .recording {
            finishCurrent(rewarm: true)
        } else {
            if mode == .playing { finishCurrent(rewarm: false) }
            start(recording: true)
        }
    }

    func jump(by seconds: Double) {
        guard mode != .recording else { return }
        beginScrub()
        scrub(to: position + seconds)
        endScrub()
    }

    func beginScrub() {
        guard mode != .recording, resumeAfterScrub == nil else { return }
        let wasPlaying = mode == .playing
        if wasPlaying { finishCurrent(rewarm: false, savePosition: false) }
        resumeAfterScrub = wasPlaying
    }

    func scrub(to seconds: Double) {
        guard mode != .recording, resumeAfterScrub != nil else { return }
        setPosition(seconds, precise: false)
    }

    func endScrub() {
        guard let resume = resumeAfterScrub else { return }
        resumeAfterScrub = nil
        setPosition(position, precise: true)
        if resume, position < playbackDuration { start(recording: false) }
        else {
            scheduleSave()
            refreshWaveform()
            warmMonitorIfRequested()
        }
    }

    private func setPosition(_ seconds: Double, precise: Bool) {
        position = min(max(0, seconds), playbackDuration)
        let frame = CMTime(seconds: min(position, project.duration), preferredTimescale: 60_000)
        let tolerance = precise ? CMTime.zero : CMTime(seconds: 0.04, preferredTimescale: 600)
        video.currentItem?.cancelPendingSeeks()
        video.seek(to: frame, toleranceBefore: tolerance, toleranceAfter: tolerance)
    }

    private func warmMonitorIfRequested() {
        guard isOpen, inForeground, primed, mode == .paused, microphoneGranted, monitoring.enabled, report.headphones,
              graph == nil, !exporting, resumeAfterScrub == nil else { return }
        do {
            let music = try AVAudioFile(forReading: project.instrumental)
            let live = try buildGraph(music: music, voice: nil, live: true)
            live.engine.prepare()
            try live.engine.start()
            applyMix()
        } catch {
            disposeGraph()
            self.error = error.localizedDescription
        }
    }

    private func buildGraph(music: AVAudioFile, voice: AVAudioFile?, live: Bool) throws -> PerformanceGraph {
        let graph = try PerformanceGraph(musicFormat: music.processingFormat, voiceFormat: voice?.processingFormat,
                                         live: live, lowLatencyMonitor: monitoring.lowLatency)
        let mixer = graph.engine.mainMixerNode
        mixer.installTap(onBus: 0, bufferSize: 1024, format: nil) { [outputMeter] buffer, _ in
            outputMeter.update(buffer)
        }
        self.graph = graph
        graphPorts = report.ports
        graphRate = report.sampleRate
        musicFile = music
        takeFile = voice
        startTimer()
        return graph
    }

    private func start(recording: Bool) {
        guard !preparing, !exporting, mode == .paused, resumeAfterScrub == nil else { return }
        if recording {
            guard microphoneGranted else {
                error = "Enable microphone access in Settings to record a take."
                return
            }
            guard position < project.duration - 0.05 else {
                error = "Move the playhead before the end of the video to start recording."
                return
            }
        }
        if recording {
            waveformJob?.cancel()
            waveformUpdating = false
        }
        do {
            // A warm monitoring/recording graph already owns the configured playAndRecord route.
            // Reapply session preferences only if it was never prepared or after an interruption.
            if !primed || (recording && session.category != .playAndRecord) {
                try configureSession()
            }
            refreshRoute()
            let graph: PerformanceGraph
            let instrumental: AVAudioFile
            let previousTake: AVAudioFile?
            if recording, let existing = self.graph, existing.livePath != nil,
               existing.engine.isRunning, let openMusic = musicFile {
                graph = existing
                instrumental = openMusic
                previousTake = nil
            } else {
                disposeGraph()
                instrumental = try AVAudioFile(forReading: project.instrumental)
                previousTake = try recording ? nil : project.take.map { try AVAudioFile(forReading: $0) }
                graph = try buildGraph(music: instrumental, voice: previousTake, live: recording)
            }

            mode = recording ? .recording : .playing
            applyMix()
            if recording, let path = graph.livePath {
                let url = project.folder.appendingPathComponent("Take-\(UUID().uuidString).caf")
                let writer = try Capture(url: url, format: path.format)
                graph.engine.inputNode.installTap(onBus: 0, bufferSize: 512, format: path.format) { buffer, time in
                    writer.receive(buffer, at: time)
                }
                capture = writer
            }

            endPosition = recording ? project.duration : playbackDuration
            let start = !recording && position >= endPosition - 0.03 ? 0 : position
            let frame = min(instrumental.length,
                            AVAudioFramePosition((start * instrumental.processingFormat.sampleRate).rounded()))
            if frame < instrumental.length {
                graph.music.scheduleSegment(instrumental, startingFrame: frame,
                    frameCount: AVAudioFrameCount(min(instrumental.length - frame, AVAudioFramePosition(UInt32.max))), at: nil)
            }
            let vocal = previousTake.flatMap { VocalSegment(file: $0, project: project, position: start) }
            if let previousTake, let vocal {
                graph.voice?.scheduleSegment(previousTake, startingFrame: vocal.firstFrame, frameCount: vocal.frames, at: nil)
            }
            if !graph.engine.isRunning {
                graph.engine.prepare()
                try graph.engine.start()
            }
            let anchor = StudioClock(origin: mach_absolute_time() + AVAudioTime.hostTime(forSeconds: 0.20),
                                     position: start)
            clock = anchor
            position = start
            graph.music.play(at: AVAudioTime(hostTime: anchor.origin))
            if let vocal {
                graph.voice?.play(at: AVAudioTime(hostTime: anchor.hostTime(after: vocal.start)))
            }
            video.currentItem?.cancelPendingSeeks()
            if start < project.duration {
                video.setRate(1, time: anchor.videoTime, atHostTime: anchor.hostTime)
            }
            applyMix()
        } catch {
            disposeGraph()
            mode = .paused
            self.error = error.localizedDescription
        }
    }

    private func finishCurrent(rewarm: Bool, savePosition: Bool = true) {
        let previous = mode
        guard previous != .paused else { return }
        let writer = capture
        let anchor = clock
        if let anchor { position = min(endPosition, anchor.position(at: mach_absolute_time())) }
        let keepMonitor = previous == .recording && rewarm && monitoring.enabled && report.headphones
        detachCapture()
        clock = nil
        mode = .paused
        graph?.music.stop()
        graph?.voice?.stop()
        video.pause()
        if !keepMonitor { disposeGraph() }

        if let writer, let anchor {
            do {
                let first = try writer.finish()
                let alignment = anchor.alignment(of: first)
                var saved = project
                let preRoll = max(0, anchor.position - alignment)
                saved.add(VocalTake(name: writer.url.lastPathComponent, alignment: alignment, date: Date(), trimStart: preRoll))
                saved.playhead = position
                saved.updated = Date()
                try ProjectStore.save(saved)
                project = saved
                shareURL = nil
                updateTakeDuration()
            } catch {
                try? FileManager.default.removeItem(at: writer.url)
                self.error = error.localizedDescription
            }
        } else if let writer {
            _ = try? writer.finish()
            try? FileManager.default.removeItem(at: writer.url)
        }
        if savePosition && isOpen {
            scheduleSave()
            refreshWaveform()
        }
        if rewarm { warmMonitorIfRequested() }
        applyMix()
    }

    private func detachCapture() {
        if capture != nil { graph?.engine.inputNode.removeTap(onBus: 0) }
        capture = nil
    }

    private func disposeGraph() {
        timer?.invalidate()
        timer = nil
        graph?.effects?.volume.outputVolume = 0
        let incomplete = capture
        detachCapture()
        if let graph {
            graph.engine.mainMixerNode.removeTap(onBus: 0)
            graph.music.stop()
            graph.voice?.stop()
            graph.engine.stop()
        }
        if let incomplete {
            _ = try? incomplete.finish()
            try? FileManager.default.removeItem(at: incomplete.url)
        }
        graph = nil
        musicFile = nil
        takeFile = nil
        clock = nil
        monitorActive = false
        processingLatency = nil
        outputLevel = -60
    }

    private func startTimer() {
        timer?.invalidate()
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func tick() {
        outputLevel = outputMeter.read()
        guard let clock, mode != .paused else { return }
        position = min(endPosition, clock.position(at: mach_absolute_time()))
        if position >= endPosition { finishCurrent(rewarm: true) }
    }

    private func observeAudio() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isOpen else { return }
                self.refreshRoute()
                if self.preparing { return }
                if self.graph != nil && (self.graphPorts != self.report.ports || self.graphRate != self.report.sampleRate) {
                    self.finishCurrent(rewarm: false)
                    self.disposeGraph()
                    self.routeNote = "Audio route changed. Start again on the active route."
                }
                if self.mode == .paused { self.warmMonitorIfRequested() }
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) { [weak self] note in
            guard note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue else { return }
            Task { @MainActor in
                self?.primed = false
                self?.suspend()
            }
        })
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main) { [weak self] note in
            let engine = note.object as? AVAudioEngine
            Task { @MainActor in
                guard let self, let engine, self.graph?.engine === engine, !engine.isRunning else { return }
                self.finishCurrent(rewarm: false)
                self.disposeGraph()
                self.routeNote = "Audio hardware changed. Start again to use the new configuration."
            }
        })
    }

    func selectTake(_ take: VocalTake) {
        guard mode == .paused, take.name != project.takeName else { return }
        project.select(take)
        shareURL = nil
        updateTakeDuration()
        setPosition(position, precise: true)
        save()
        refreshWaveform(debounce: false)
    }

    private func updateTakeDuration() {
        guard let url = project.take, let file = try? AVAudioFile(forReading: url) else { takeDuration = 0; return }
        takeDuration = Double(file.length) / file.processingFormat.sampleRate
    }

    private func refreshWaveform(debounce: Bool = true) {
        guard mode == .paused, isOpen, !exporting else { return }
        waveformJob?.cancel()
        waveformUpdating = true
        let snapshot = project
        waveformJob = Task {
            do {
                if debounce { try await Task.sleep(for: .milliseconds(350)) }
                let peaks = try await StudioExport.timeline(snapshot)
                guard !Task.isCancelled else { return }
                waveform = peaks
                waveformUpdating = false
            } catch {
                if !Task.isCancelled { waveformUpdating = false }
            }
        }
    }

    func export(compressed: Bool) {
        guard !exporting, mode == .paused else { return }
        waveformJob?.cancel()
        waveformUpdating = false
        disposeGraph()
        exporting = true
        let snapshot = project
        Task {
            defer {
                exporting = false
                refreshWaveform()
                warmMonitorIfRequested()
            }
            do { shareURL = try await StudioExport.render(snapshot, compressed: compressed) }
            catch { self.error = error.localizedDescription }
        }
    }
}
