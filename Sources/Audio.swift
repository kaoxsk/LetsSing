import AVFoundation
import Accelerate
import AudioToolbox
import Foundation

final class VocalEffects {
    let equalizer = AVAudioUnitEQ(numberOfBands: 2)
    let delay = AVAudioUnitDelay()
    let reverb = AVAudioUnitReverb()
    let dynamics = AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
        componentType: kAudioUnitType_Effect,
        componentSubType: kAudioUnitSubType_DynamicsProcessor,
        componentManufacturer: kAudioUnitManufacturer_Apple,
        componentFlags: 0,
        componentFlagsMask: 0
    ))
    let volume = AVAudioMixerNode()
    private var loaded: VocalPreset?

    init(engine: AVAudioEngine, source: AVAudioNode, format: AVAudioFormat) {
        for node in [equalizer, delay, reverb, dynamics, volume] as [AVAudioNode] {
            engine.attach(node)
        }
        let chain = [source, equalizer, dynamics, delay, reverb, volume]
        for (from, to) in zip(chain, chain.dropFirst()) {
            engine.connect(from, to: to, format: format)
        }

        equalizer.bands[0].filterType = .highPass
        equalizer.bands[0].frequency = 85
        equalizer.bands[0].bypass = false
        equalizer.bands[1].filterType = .parametric
        equalizer.bands[1].frequency = 280
        equalizer.bands[1].bandwidth = 1.5
        equalizer.bands[1].bypass = false
        delay.lowPassCutoff = 5_000
    }

    var processingLatency: TimeInterval {
        [equalizer, dynamics, delay, reverb, volume].reduce(0) { $0 + nodeLatency($1) }
    }

    func apply(_ mix: Mix, volume gain: Float) {
        let sound = mix.preset.sound
        if loaded != mix.preset {
            reverb.loadFactoryPreset(sound.room)
            loaded = mix.preset
        }
        let active = mix.preset != .original && mix.intensity > 0
        equalizer.bypass = !active
        dynamics.bypass = !active
        equalizer.bands[1].gain = sound.warmth * mix.intensity
        AudioUnitSetParameter(dynamics.audioUnit, kDynamicsProcessorParam_Threshold,
                              kAudioUnitScope_Global, 0, -8 - 12 * mix.intensity, 0)
        AudioUnitSetParameter(dynamics.audioUnit, kDynamicsProcessorParam_HeadRoom,
                              kAudioUnitScope_Global, 0, 7, 0)
        delay.delayTime = sound.delay
        delay.feedback = active ? min(30, sound.echo * 1.6) : 0
        delay.wetDryMix = active ? sound.echo * mix.intensity : 0
        reverb.wetDryMix = active ? min(100, sound.wet * mix.intensity * mix.space) : 0
        volume.outputVolume = gain
    }
}

private func nodeLatency(_ node: AVAudioNode) -> TimeInterval {
    let delay = node.latency
    return delay.isFinite && delay > 0 ? delay : 0
}

private func peakLimiter() -> AVAudioUnitEffect {
    AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
        componentType: kAudioUnitType_Effect,
        componentSubType: kAudioUnitSubType_PeakLimiter,
        componentManufacturer: kAudioUnitManufacturer_Apple,
        componentFlags: 0,
        componentFlagsMask: 0
    ))
}

/// The same input path serves the diagnostic test and the recording studio.
final class LiveVocalPath {
    let effects: VocalEffects
    let format: AVAudioFormat
    private let protection = peakLimiter()
    private let converter = AVAudioMixerNode()
    var processingLatency: TimeInterval {
        nodeLatency(converter) + effects.processingLatency + nodeLatency(protection)
    }

    init(engine: AVAudioEngine, source: AVAudioNode, inputFormat: AVAudioFormat,
         destination: AVAudioMixerNode, bus: AVAudioNodeBus) throws {
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0,
              let stereo = AVAudioFormat(standardFormatWithSampleRate: inputFormat.sampleRate, channels: 2) else {
            throw StudioError.message("iOS did not provide a usable microphone format.")
        }
        format = inputFormat
        engine.attach(converter)
        engine.connect(source, to: converter, format: inputFormat)
        effects = VocalEffects(engine: engine, source: converter, format: stereo)
        effects.volume.outputVolume = 0
        engine.attach(protection)
        protection.bypass = true
        engine.connect(effects.volume, to: protection, format: stereo)
        engine.connect(protection, to: destination, fromBus: 0, toBus: bus, format: stereo)
    }

    func apply(_ mix: Mix, level: Float, protect: Bool) {
        protection.bypass = !protect
        effects.apply(mix, volume: level)
    }
}

final class LevelMeter {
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
        for channel in 0..<Int(buffer.format.channelCount) {
            var value = Float(0)
            vDSP_rmsqv(channels[channel], 1, &value, vDSP_Length(buffer.frameLength))
            rms = max(rms, value)
        }
        guard lock.try() else { return }
        db = max(-60, min(0, 20 * log10f(max(rms, 0.000_001))))
        lock.unlock()
    }
}

private final class RoomEffect {
    let unit = AVAudioUnitReverb()
    private var loaded: RoomSpace = .off

    func apply(_ settings: RoomSettings) {
        let wet = settings.wet
        if let preset = settings.preset.preset, loaded != settings.preset {
            unit.loadFactoryPreset(preset)
            loaded = settings.preset
        }
        unit.wetDryMix = wet
        unit.bypass = wet <= 0
    }
}

final class PerformanceGraph {
    let engine = AVAudioEngine()
    let music = AVAudioPlayerNode()
    let musicGain = AVAudioMixerNode()
    let voice: AVAudioPlayerNode?
    let effects: VocalEffects?
    let livePath: LiveVocalPath?
    private let sum = AVAudioMixerNode()
    private let instrumentalRoom = RoomEffect()
    private let masterRoom = RoomEffect()
    private let limiter = peakLimiter()
    private let postRoomMix: AVAudioMixerNode?

    var monitorProcessingLatency: TimeInterval? {
        guard engine.isRunning, let path = livePath else { return nil }
        let pathToLimiter = postRoomMix.map(nodeLatency) ?? (nodeLatency(sum) + nodeLatency(masterRoom.unit))
        return path.processingLatency + pathToLimiter + nodeLatency(limiter)
    }

    init(musicFormat: AVAudioFormat, voiceFormat: AVAudioFormat?, live: Bool,
         lowLatencyMonitor: Bool = false) throws {
        postRoomMix = live && lowLatencyMonitor ? AVAudioMixerNode() : nil
        for node in [music, musicGain, sum, instrumentalRoom.unit, masterRoom.unit, limiter] as [AVAudioNode] {
            engine.attach(node)
        }
        let sampleRate = live ? engine.outputNode.inputFormat(forBus: 0).sampleRate : 48_000
        guard sampleRate > 0, let stereo = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2) else {
            throw StudioError.message("The audio output is unavailable.")
        }
        engine.connect(music, to: musicGain, format: musicFormat)
        engine.connect(musicGain, to: instrumentalRoom.unit, format: stereo)
        engine.connect(instrumentalRoom.unit, to: sum, fromBus: 0, toBus: 0, format: stereo)
        engine.connect(sum, to: masterRoom.unit, format: stereo)
        if let postRoomMix {
            engine.attach(postRoomMix)
            engine.connect(masterRoom.unit, to: postRoomMix, fromBus: 0, toBus: 0, format: stereo)
            engine.connect(postRoomMix, to: limiter, format: stereo)
        } else {
            engine.connect(masterRoom.unit, to: limiter, format: stereo)
        }
        engine.connect(limiter, to: engine.mainMixerNode, fromBus: 0, toBus: 0, format: stereo)
        if live {
            let input = engine.inputNode
            let path = try LiveVocalPath(engine: engine, source: input, inputFormat: input.outputFormat(forBus: 0),
                                         destination: postRoomMix ?? sum, bus: 1)
            livePath = path
            effects = path.effects
            voice = nil
        } else if let voiceFormat {
            let player = AVAudioPlayerNode()
            let converter = AVAudioMixerNode()
            voice = player
            livePath = nil
            engine.attach(player)
            engine.attach(converter)
            engine.connect(player, to: converter, format: voiceFormat)
            let path = VocalEffects(engine: engine, source: converter, format: stereo)
            effects = path
            engine.connect(path.volume, to: sum, fromBus: 0, toBus: 1, format: stereo)
        } else {
            voice = nil
            effects = nil
            livePath = nil
        }

    }

    func apply(_ mix: Mix, monitorGain: Float? = nil, monitorProtection: Bool = false) {
        let console = mix.console
        musicGain.outputVolume = mix.instrumental * console.instrumentalGain
        instrumentalRoom.apply(console.instrumentalRoom)
        masterRoom.apply(console.masterRoom)
        limiter.bypass = !console.antiClipping
        engine.mainMixerNode.outputVolume = console.master * 0.84
        // The studio's recorded-track fader and its audition Solo/Mute never affect mic monitoring.
        if let livePath {
            livePath.apply(mix, level: monitorGain ?? 0, protect: monitorProtection)
        } else {
            effects?.apply(mix, volume: mix.vocal * console.vocalGain)
        }
    }
}

/// Disk writes stay on a serial queue. A take is rejected if the queue cannot keep up.
final class Capture {
    private let queue = DispatchQueue(label: "letssing.capture", qos: .userInitiated)
    private let lock = NSLock()
    private var free: [AVAudioPCMBuffer] = []
    private var file: AVAudioFile?
    private var failure: Error?
    private var firstHostTime: UInt64?
    private var overrun = false
    let url: URL

    init(url: URL, format: AVAudioFormat) throws {
        self.url = url
        guard format.commonFormat == .pcmFormatFloat32, !format.isInterleaved else {
            throw StudioError.message("The microphone returned an unsupported PCM layout.")
        }
        file = try AVAudioFile(forWriting: url, settings: format.settings,
                               commonFormat: .pcmFormatFloat32, interleaved: false)
        for _ in 0..<24 {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_192) else {
                throw StudioError.message("Unable to allocate recording buffers.")
            }
            free.append(buffer)
        }
    }

    func receive(_ buffer: AVAudioPCMBuffer, at time: AVAudioTime) {
        lock.lock()
        let copy = free.popLast()
        if copy == nil { overrun = true }
        lock.unlock()
        guard let copy else { return }
        guard buffer.frameLength <= copy.frameCapacity,
              let source = buffer.floatChannelData, let target = copy.floatChannelData else {
            lock.lock()
            overrun = true
            free.append(copy)
            lock.unlock()
            return
        }
        copy.frameLength = buffer.frameLength
        for channel in 0..<Int(buffer.format.channelCount) {
            target[channel].update(from: source[channel], count: Int(buffer.frameLength))
        }
        let hostTime = time.isHostTimeValid ? time.hostTime : nil
        queue.async {
            if self.firstHostTime == nil, let hostTime {
                let elapsed = Double(self.file?.length ?? 0) / copy.format.sampleRate
                let before = AVAudioTime.hostTime(forSeconds: elapsed)
                self.firstHostTime = hostTime > before ? hostTime - before : nil
            }
            do { try self.file?.write(from: copy) } catch { self.failure = error }
            self.lock.lock()
            self.free.append(copy)
            self.lock.unlock()
        }
    }

    func finish() throws -> UInt64 {
        try queue.sync {
            let frames = file?.length ?? 0
            file = nil
            lock.lock()
            let missedBuffer = overrun
            lock.unlock()
            if let failure { throw failure }
            guard !missedBuffer, frames > 0, let firstHostTime else {
                throw StudioError.message("The take could not be saved with continuous, timestamped microphone audio.")
            }
            return firstHostTime
        }
    }
}

struct VocalSegment {
    let firstFrame: AVAudioFramePosition
    let frames: AVAudioFrameCount
    let start: Double

    init?(file: AVAudioFile, project: SongProject, position: Double = 0) {
        let sampleRate = file.processingFormat.sampleRate
        let start = (project.takeOffset ?? 0) + project.mix.offset + project.mix.trimStart
        let skip = max(0, position - start)
        let first = min(file.length, AVAudioFramePosition(((project.mix.trimStart + skip) * sampleRate).rounded()))
        let last = max(0, file.length - AVAudioFramePosition((project.mix.trimEnd * sampleRate).rounded()))
        guard last > first else { return nil }
        firstFrame = first
        frames = AVAudioFrameCount(min(last - first, AVAudioFramePosition(UInt32.max)))
        self.start = max(0, start - position)
    }
}

enum StudioExport {
    private static let rate = 48_000.0

    static func render(_ project: SongProject, compressed: Bool) async throws -> URL {
        try await Task.detached(priority: .userInitiated) {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appendingPathComponent(project.exportName).appendingPathExtension(compressed ? "m4a" : "wav")
            do {
                let settings: [String: Any]
                if compressed {
                    settings = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate,
                                AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 256_000]
                } else {
                    settings = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate,
                                AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 24,
                                AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
                }
                let output = try AVAudioFile(forWriting: url, settings: settings)
                try renderMix(project, includeTail: true) { buffer, _, _ in try output.write(from: buffer) }
                guard output.length > 0 else { throw StudioError.message("The exported recording is empty.") }
                return url
            } catch {
                try? FileManager.default.removeItem(at: directory)
                throw error
            }
        }.value
    }

    static func timeline(_ project: SongProject) async throws -> [Float] {
        let task = Task.detached(priority: .utility) {
            var peaks = Array(repeating: Float(0), count: 360)
            try renderMix(project, includeTail: false) { buffer, start, duration in
                guard let channels = buffer.floatChannelData, buffer.frameLength > 0 else { return }
                let count = buffer.frameLength
                var offset = 0
                while offset < Int(count) {
                    let frame = start + Int64(offset)
                    let bar = min(peaks.count - 1, Int(frame * Int64(peaks.count) / duration))
                    let end = (Int64(bar + 1) * duration + Int64(peaks.count - 1)) / Int64(peaks.count)
                    let size = max(1, min(Int(count) - offset, Int(end - frame)))
                    for channel in 0..<Int(buffer.format.channelCount) {
                        var peak = Float(0)
                        vDSP_maxmgv(channels[channel].advanced(by: offset), 1, &peak, vDSP_Length(size))
                        peaks[bar] = max(peaks[bar], peak)
                    }
                    offset += size
                }
            }
            return peaks
        }
        return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    }

    private static func renderMix(_ project: SongProject, includeTail: Bool,
                                  consume: (AVAudioPCMBuffer, Int64, Int64) throws -> Void) throws {
        let instrumental = try AVAudioFile(forReading: project.instrumental)
        let voice = try project.take.map { try AVAudioFile(forReading: $0) }
        let graph = try PerformanceGraph(musicFormat: instrumental.processingFormat,
                                         voiceFormat: voice?.processingFormat, live: false)
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2) else {
            throw StudioError.message("Cannot initialize the export format.")
        }
        let engine = graph.engine
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        graph.apply(project.mix)
        graph.music.scheduleFile(instrumental, at: nil)
        var voiceEnd = 0.0
        if let voice, let segment = VocalSegment(file: voice, project: project) {
            let rate = voice.processingFormat.sampleRate
            graph.voice?.scheduleSegment(voice, startingFrame: segment.firstFrame, frameCount: segment.frames,
                at: AVAudioTime(sampleTime: AVAudioFramePosition((segment.start * rate).rounded()), atRate: rate))
            voiceEnd = segment.start + Double(segment.frames) / rate
        }
        let console = project.mix.console
        let wetVocal = voiceEnd > 0 && project.mix.preset != .original && project.mix.intensity > 0 && console.vocalGain > 0
        let vocalTail = wetVocal ? (project.mix.preset == .cathedral ? 6.0 : 3.0) : 0
        let roomTail = console.masterRoom.wet > 0 || console.instrumentalRoom.wet > 0 ? 3.0 : 0
        let instrumentalEnd = Double(instrumental.length) / instrumental.processingFormat.sampleRate
        let end = includeTail
            ? max(project.duration, instrumentalEnd, voiceEnd + vocalTail) + roomTail
            : max(project.duration, voiceEnd)
        let frames = max(1, AVAudioFramePosition((end * format.sampleRate).rounded(.up)))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096) else {
            throw StudioError.message("Cannot allocate the render buffer.")
        }
        try engine.start()
        defer { engine.stop() }
        graph.music.play()
        graph.voice?.play()
        var written: Int64 = 0
        var retries = 0
        while written < frames {
            try Task.checkCancellation()
            let count = AVAudioFrameCount(min(frames - written, Int64(buffer.frameCapacity)))
            let status = try engine.renderOffline(count, to: buffer)
            if status == .success && buffer.frameLength > 0 {
                try consume(buffer, written, frames)
                written += Int64(buffer.frameLength)
                retries = 0
            } else {
                retries += 1
                guard status != .error, retries < 64 else {
                    throw StudioError.message("The audio engine stopped before the render was complete.")
                }
            }
        }
    }

}
