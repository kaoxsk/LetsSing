import AVFoundation
import XCTest
@testable import LetsSing

final class StudioTests: XCTestCase {
    func testDryTakeEditsSurviveSwitchingAndReopening() throws {
        var project = SongProject(id: UUID(), title: "Test", videoName: "Test.mov", duration: 1, updated: Date())
        project.add(VocalTake(name: "first.caf", alignment: -0.02, date: Date()))
        project.mix.offset = 0.1
        project.mix.trimStart = 0.05
        project.add(VocalTake(name: "second.caf", alignment: 0.03, date: Date()))

        let reopened = try JSONDecoder().decode(SongProject.self, from: JSONEncoder().encode(project))
        XCTAssertEqual(reopened.takeName, "second.caf")
        XCTAssertEqual(reopened.availableTakes.map(\.name), ["second.caf", "first.caf"])
        var firstMix = reopened
        firstMix.select(try XCTUnwrap(firstMix.availableTakes.last))
        XCTAssertEqual(firstMix.takeOffset, -0.02)
        XCTAssertEqual(firstMix.mix.offset, 0.1)
        XCTAssertEqual(firstMix.mix.trimStart, 0.05)
    }

    func testWaveformAndBothExportFormats() async throws {
        var project = SongProject(id: UUID(), title: "Generated tone", videoName: "Unused.mov", duration: 0.5, updated: Date())
        try FileManager.default.createDirectory(at: project.folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: project.folder) }
        try tone(at: project.instrumental, compressed: true, sampleRate: 44_100, channels: 2)
        let url = project.folder.appendingPathComponent("Vocal.caf")
        try tone(at: url, compressed: false, sampleRate: 48_000, channels: 1)
        project.add(VocalTake(name: url.lastPathComponent, alignment: -0.04, date: Date()))
        project.mix.preset = .studio
        project.mix.trimStart = 0.025
        project.mix.trimEnd = 0.1
        project.mix.offset = 0.06
        let bars = try await StudioExport.timeline(project)
        XCTAssertEqual(bars.count, 360)
        XCTAssertGreaterThan(bars.max() ?? 0, 0.05)

        for compressed in [false, true] {
            let rendered = try await StudioExport.render(project, compressed: compressed)
            defer { try? FileManager.default.removeItem(at: rendered.deletingLastPathComponent()) }
            let audio = try AVAudioFile(forReading: rendered)
            XCTAssertGreaterThan(audio.length, 24_000)
            XCTAssertEqual(audio.processingFormat.channelCount, 2)
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 4096))
            try audio.read(into: pcm)
            let channel = try XCTUnwrap(pcm.floatChannelData).pointee
            let peak = (0..<Int(pcm.frameLength)).map { abs(channel[$0]) }.max() ?? 0
            XCTAssertGreaterThan(peak, 0.01)
            XCTAssertLessThan(peak, 1)
        }
    }

    func testProjectsMigrateAndDuplicateAllTakes() async throws {
        let projectID = UUID()
        let oldJSON: [String: Any] = [
            "id": projectID.uuidString, "title": "Original", "videoName": "Video.mov",
            "duration": 120, "updated": 0, "takeName": "Vocal.caf", "takeOffset": 0.15,
            "mix": ["preset": "Super Studio", "intensity": 0.6, "space": 0.9, "instrumental": 0.75,
                    "vocal": 0.8, "monitor": 0.5, "offset": 0, "trimStart": 0, "trimEnd": 0]
        ]
        let data = try JSONSerialization.data(withJSONObject: oldJSON)
        var project = try JSONDecoder().decode(SongProject.self, from: data)
        XCTAssertEqual(project.mix.console, ConsoleMix())
        XCTAssertEqual(project.playhead, 0)
        project.playhead = 39.25
        project.mix.console.instrumentalRoom = RoomSettings(preset: .hall, intensity: 0.4, space: 0.8)
        project.mix.console.vocalsMute = true
        let fm = FileManager.default
        try fm.createDirectory(at: project.folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: project.folder) }
        let bytes = Data("fixture".utf8)
        for url in [project.video, project.instrumental, project.thumbnail, try XCTUnwrap(project.take)] {
            try bytes.write(to: url)
        }
        try ProjectStore.save(project)
        try ProjectStore.rename(project, to: "Nuit / Étoiles")
        let reopened = try XCTUnwrap(ProjectStore.list().first { $0.id == project.id })
        XCTAssertEqual(reopened.title, "Nuit / Étoiles")
        XCTAssertEqual(reopened.exportName, "Nuit – Étoiles")
        XCTAssertEqual(reopened.playhead, 39.25)
        XCTAssertEqual(reopened.mix.console, project.mix.console)
        let copy = try await ProjectStore.duplicate(reopened)
        defer { try? fm.removeItem(at: copy.folder) }
        XCTAssertNotEqual(copy.id, reopened.id)
        XCTAssertEqual(copy.takeOffset, reopened.takeOffset)
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(copy.take)), bytes)
        XCTAssertEqual(try Data(contentsOf: copy.thumbnail), bytes)
        try ProjectStore.delete(copy)
        XCTAssertTrue(fm.fileExists(atPath: project.folder.path))
    }

    func testRecordingClockAndSoloDoNotAffectMonitoring() throws {
        let hostTime = AVAudioTime.hostTime(forSeconds: 100)
        let clock = StudioClock(origin: hostTime, position: 40)
        XCTAssertEqual(clock.alignment(of: AVAudioTime.hostTime(forSeconds: 99.8)), 39.8, accuracy: 0.0001)
        XCTAssertEqual(clock.position(at: AVAudioTime.hostTime(forSeconds: 99.8)), 40, accuracy: 0.0001)
        XCTAssertEqual(clock.position(at: clock.hostTime(after: 2)), 42, accuracy: 0.0001)

        var console = ConsoleMix()
        console.instrumentalSolo = true
        XCTAssertEqual(console.vocalGain, 0)
        XCTAssertEqual(console.instrumentalGain, 1)
        console.instrumentalMute = true
        XCTAssertEqual(console.instrumentalGain, 0)
        var route = RouteReport()
        XCTAssertEqual(MonitorGate.gain(requested: true, route: route, level: 0.45), 0)
        route.headphones = true
        XCTAssertEqual(MonitorGate.gain(requested: true, route: route, level: 0.45), 0.45)

        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        var preference = MonitoringPreferences()
        preference.microphone = .airPods
        preference.bluetooth = .highQuality
        preference.enabled = true
        preference.antiClipping = true
        preference.save(to: defaults)
        XCTAssertEqual(MonitoringPreferences.load(from: defaults), preference)
    }

    func testNativeRateMonitorPathMixesWithInstrumentalAndKeepsRawTake() throws {
        let engine = AVAudioEngine()
        let mic = AVAudioPlayerNode()
        let music = AVAudioPlayerNode()
        engine.attach(mic)
        engine.attach(music)
        let mono = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1))
        let stereo = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let mixer = engine.mainMixerNode
        let path = try LiveVocalPath(engine: engine, source: mic, inputFormat: mono, destination: mixer, bus: 0)
        engine.connect(music, to: mixer, fromBus: 0, toBus: 1, format: stereo)
        try engine.enableManualRenderingMode(.offline, format: stereo, maximumFrameCount: 4096)
        var mix = Mix()
        mix.preset = .original
        path.apply(mix, level: 0.6, protect: true)

        let micPCM = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: 6144))
        let musicPCM = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: stereo, frameCapacity: 12288))
        micPCM.frameLength = 6144
        musicPCM.frameLength = 12288
        for n in 0..<6144 { micPCM.floatChannelData![0][n] = 0.28 * Float(sin(Double(n) * 2 * .pi / 48)) }
        for n in 0..<12288 {
            let frame = 0.18 * Float(sin(Double(n) * 2 * .pi / 48))
            musicPCM.floatChannelData![0][n] = frame
            musicPCM.floatChannelData![1][n] = frame
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let capture = try Capture(url: url, format: mono)
        capture.receive(micPCM, at: AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 80)))

        mic.scheduleBuffer(micPCM)
        music.scheduleBuffer(musicPCM)
        try engine.start()
        defer { engine.stop() }
        mic.play()
        music.play()
        let output = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: stereo, frameCapacity: 4096))
        for _ in 0..<2 { XCTAssertEqual(try engine.renderOffline(4096, to: output), .success) }
        let samples = try XCTUnwrap(output.floatChannelData).pointee
        func component(_ frequency: Double) -> Double {
            let count = Int(output.frameLength)
            var re = 0.0, im = 0.0
            for i in 0..<count {
                let phase = Double(i) * 2 * .pi * frequency / 48_000
                re += Double(samples[i]) * cos(phase)
                im += Double(samples[i]) * sin(phase)
            }
            return hypot(re, im) * 2 / Double(count)
        }
        XCTAssertGreaterThan(component(500), 0.03)
        XCTAssertGreaterThan(component(1000), 0.03)
        XCTAssertEqual(try capture.finish(), AVAudioTime.hostTime(forSeconds: 80))
        let raw = try AVAudioFile(forReading: url)
        let copy = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: raw.processingFormat, frameCapacity: 6144))
        try raw.read(into: copy)
        XCTAssertEqual(copy.frameLength, micPCM.frameLength)
        XCTAssertEqual(copy.floatChannelData![0][12], micPCM.floatChannelData![0][12], accuracy: 0.000001)
    }

    func testMonitoringProtectionReducesHotPeaksWithoutMutingPlayback() throws {
        func peak(protected: Bool) throws -> Float {
            let engine = AVAudioEngine()
            let source = AVAudioPlayerNode()
            engine.attach(source)
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
            let path = try LiveVocalPath(engine: engine, source: source, inputFormat: format,
                                         destination: engine.mainMixerNode, bus: 0)
            try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
            let signal = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192))
            signal.frameLength = 8192
            let samples = try XCTUnwrap(signal.floatChannelData)
            for i in 0..<8192 {
                let value = Float(sin(2 * .pi * Double(i) / 96)) * 2.4
                samples[0][i] = value
                samples[1][i] = value
            }
            var mix = Mix()
            mix.preset = .original
            path.apply(mix, level: 0.8, protect: protected)
            source.scheduleBuffer(signal)
            try engine.start()
            defer { engine.stop() }
            source.play()
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096))
            for _ in 0..<2 { XCTAssertEqual(try engine.renderOffline(4096, to: buffer), .success) }
            let channel = try XCTUnwrap(buffer.floatChannelData).pointee
            return (0..<Int(buffer.frameLength)).map { abs(channel[$0]) }.max() ?? 0
        }
        let bypassed = try peak(protected: false)
        let limited = try peak(protected: true)
        XCTAssertGreaterThan(bypassed, 1.1)
        XCTAssertGreaterThan(limited, 0.1)
        XCTAssertLessThanOrEqual(limited, 1.01)
    }

    func testAudioRoutePreferencesMigrateAndRemainRequested() throws {
        let legacy = Data("""
        {"microphone":"AirPods microphone","inputID":"old-override",
         "bluetooth":"High Quality Recording (Experimental)","enabled":true,"volume":0.45,"protection":true}
        """.utf8)
        let preference = try JSONDecoder().decode(MonitoringPreferences.self, from: legacy)
        XCTAssertEqual(preference.microphone, .airPods)
        XCTAssertEqual(preference.bluetooth, .highQuality)
        XCTAssertFalse(preference.lowLatency)
        XCTAssertTrue(preference.antiClipping)

        let phone = AudioRouting.categoryOptions(microphone: .iPhone, bluetooth: .highQuality)
        XCTAssertTrue(phone.contains(.allowBluetoothA2DP))
        XCTAssertFalse(phone.contains(.allowBluetoothHFP))
        XCTAssertFalse(phone.contains(.bluetoothHighQualityRecording))
        let standard = AudioRouting.categoryOptions(microphone: .airPods, bluetooth: .standard)
        XCTAssertTrue(standard.contains(.allowBluetoothHFP))
        XCTAssertFalse(standard.contains(.allowBluetoothA2DP))
        let highQuality = AudioRouting.categoryOptions(microphone: .airPods, bluetooth: .highQuality)
        XCTAssertTrue(highQuality.contains(.allowBluetoothHFP))
        XCTAssertTrue(highQuality.contains(.bluetoothHighQualityRecording))
        XCTAssertFalse(Microphone.airPods.matches(.builtInMic))
        XCTAssertTrue(Microphone.airPods.matches(.bluetoothHFP))
        XCTAssertTrue(Microphone.wired.matches(.usbAudio))
    }

    @MainActor
    func testAudioSelectionsUpdateWhileTheSessionIsUnavailable() {
        let previous = MonitoringPreferences.load()
        defer { previous.save() }
        let project = SongProject(id: UUID(), title: "Test", videoName: "Absent.mov", duration: 30, updated: Date())
        let studio = Studio(project: project)
        studio.chooseMicrophone(.wired)
        studio.chooseBluetooth(.standard)
        studio.setLowLatency(true)
        XCTAssertEqual(studio.monitoring.microphone, .wired)
        XCTAssertEqual(studio.monitoring.bluetooth, .standard)
        XCTAssertTrue(studio.monitoring.lowLatency)
        XCTAssertEqual(MonitoringPreferences.load(), studio.monitoring)
    }

    func testLatencyEstimateCountsSessionInputAndOutputOnce() throws {
        var route = RouteReport()
        XCTAssertNil(route.estimatedRoundTrip)
        route.inputChannels = 1
        route.outputChannels = 2
        route.sampleRate = 48_000
        route.inputLatency = 0.006
        route.outputLatency = 0.010
        route.bufferDuration = 0.005
        XCTAssertEqual(try XCTUnwrap(route.estimatedRoundTrip), 0.016, accuracy: 0.000001)
        XCTAssertEqual(MonitoringComfort(seconds: 0.010), .excellent)
        XCTAssertEqual(MonitoringComfort(seconds: 0.020), .veryGood)
        XCTAssertEqual(MonitoringComfort(seconds: 0.040), .noticeable)
        XCTAssertEqual(MonitoringComfort(seconds: 0.080), .high)
        XCTAssertEqual(MonitoringComfort(seconds: 0.081), .veryHigh)
    }

    private func tone(at url: URL, compressed: Bool, sampleRate: Double, channels: AVAudioChannelCount) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels))
        let settings: [String: Any] = compressed
            ? [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: channels]
            : format.settings
        let audio = try AVAudioFile(forWriting: url, settings: settings)
        let frames = AVAudioFrameCount(sampleRate * 0.5)
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        pcm.frameLength = frames
        let pointers = try XCTUnwrap(pcm.floatChannelData)
        for channel in 0..<Int(channels) {
            for frame in 0..<Int(frames) {
                pointers[channel][frame] = Float(sin(2 * .pi * 440 * Double(frame) / sampleRate)) * 0.2
            }
        }
        try audio.write(from: pcm)
    }
}
