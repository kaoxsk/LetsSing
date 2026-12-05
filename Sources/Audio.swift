import AVFoundation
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

final class PerformanceGraph {
    let engine = AVAudioEngine()
    let music = AVAudioPlayerNode()
    let musicGain = AVAudioMixerNode()
    let voice: AVAudioPlayerNode?
    let effects: VocalEffects?
    private let sum = AVAudioMixerNode()
    private let monoToStereo = AVAudioMixerNode()
    private let limiter = AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
        componentType: kAudioUnitType_Effect,
        componentSubType: kAudioUnitSubType_PeakLimiter,
        componentManufacturer: kAudioUnitManufacturer_Apple,
        componentFlags: 0,
        componentFlagsMask: 0
    ))

    init(musicFormat: AVAudioFormat, voiceFormat: AVAudioFormat?, live: Bool) throws {
        for node in [music, musicGain, sum, monoToStereo, limiter] as [AVAudioNode] { engine.attach(node) }
        let sampleRate = live ? engine.outputNode.inputFormat(forBus: 0).sampleRate : 48_000
        guard let stereo = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2) else {
            throw StudioError.message("The audio output is unavailable.")
        }
        engine.connect(music, to: musicGain, format: musicFormat)
        engine.connect(musicGain, to: sum, fromBus: 0, toBus: 0, format: stereo)
        if live {
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                throw StudioError.message("iOS did not provide a usable microphone.")
            }
            voice = nil
            engine.connect(input, to: monoToStereo, format: format)
            effects = VocalEffects(engine: engine, source: monoToStereo, format: stereo)
        } else if let voiceFormat {
            let player = AVAudioPlayerNode()
            voice = player
            engine.attach(player)
            engine.connect(player, to: monoToStereo, format: voiceFormat)
            effects = VocalEffects(engine: engine, source: monoToStereo, format: stereo)
        } else {
            voice = nil
            effects = nil
        }
        if let effects {
            engine.connect(effects.volume, to: sum, fromBus: 0, toBus: 1, format: stereo)
        }
        engine.connect(sum, to: limiter, format: stereo)
        engine.connect(limiter, to: engine.mainMixerNode, format: stereo)
        engine.mainMixerNode.outputVolume = 0.84
    }

    func apply(_ mix: Mix, voiceGain: Float) {
        musicGain.outputVolume = mix.instrumental
        effects?.apply(mix, volume: voiceGain)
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
    static func render(_ project: SongProject, compressed: Bool) async throws -> URL {
        try await Task.detached(priority: .userInitiated) {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appendingPathComponent(project.title).appendingPathExtension(compressed ? "m4a" : "wav")
            do {
                try write(project, to: url, compressed: compressed)
                return url
            } catch {
                try? FileManager.default.removeItem(at: directory)
                throw error
            }
        }.value
    }

    private static func write(_ project: SongProject, to url: URL, compressed: Bool) throws {
        let instrumental = try AVAudioFile(forReading: project.instrumental)
        let voice = try project.take.map { try AVAudioFile(forReading: $0) }
        let graph = try PerformanceGraph(musicFormat: instrumental.processingFormat,
                                         voiceFormat: voice?.processingFormat, live: false)
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2) else {
            throw StudioError.message("Cannot initialize the export format.")
        }
        let engine = graph.engine
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        graph.apply(project.mix, voiceGain: project.mix.vocal)
        graph.music.scheduleFile(instrumental, at: nil)
        var voiceEnd = 0.0
        if let voice, let segment = VocalSegment(file: voice, project: project) {
            let rate = voice.processingFormat.sampleRate
            graph.voice?.scheduleSegment(voice, startingFrame: segment.firstFrame, frameCount: segment.frames,
                at: AVAudioTime(sampleTime: AVAudioFramePosition((segment.start * rate).rounded()), atRate: rate))
            voiceEnd = segment.start + Double(segment.frames) / rate
        }
        let tail = voiceEnd > 0 && project.mix.preset != .original && project.mix.intensity > 0
            ? (project.mix.preset == .cathedral ? 6.0 : 3.0) : 0
        let end = max(Double(instrumental.length) / instrumental.processingFormat.sampleRate, voiceEnd + tail)
        let settings: [String: Any]
        if compressed {
            settings = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: format.sampleRate,
                        AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 256_000]
        } else {
            settings = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: format.sampleRate,
                        AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 24,
                        AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
        }
        let output = try AVAudioFile(forWriting: url, settings: settings)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096) else {
            throw StudioError.message("Cannot allocate the export buffer.")
        }
        try engine.start()
        defer { engine.stop() }
        graph.music.play()
        graph.voice?.play()
        let frames = AVAudioFramePosition((end * format.sampleRate).rounded(.up))
        var retries = 0
        while engine.manualRenderingSampleTime < frames {
            let count = AVAudioFrameCount(min(frames - engine.manualRenderingSampleTime, 4096))
            let status = try engine.renderOffline(count, to: buffer)
            if status == .success && buffer.frameLength > 0 {
                try output.write(from: buffer)
                retries = 0
            } else {
                retries += 1
                guard status != .error, retries < 64 else {
                    throw StudioError.message("The audio engine stopped before the export was complete.")
                }
            }
        }
        guard output.length > 0 else { throw StudioError.message("The exported recording is empty.") }
    }

    static func waveform(_ url: URL) async -> [Float] {
        await Task.detached(priority: .utility) {
            guard let file = try? AVAudioFile(forReading: url), file.length > 0,
                  let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096) else { return [] }
            var bars = Array(repeating: Float(0), count: 100)
            do {
                while file.framePosition < file.length {
                    let start = file.framePosition
                    try file.read(into: buffer, frameCount: 4096)
                    guard let channels = buffer.floatChannelData, buffer.frameLength > 0 else { break }
                    for frame in stride(from: 0, to: Int(buffer.frameLength), by: 4) {
                        let bar = min(99, Int((start + Int64(frame)) * 100 / file.length))
                        for channel in 0..<Int(buffer.format.channelCount) {
                            bars[bar] = max(bars[bar], abs(channels[channel][frame]))
                        }
                    }
                }
            } catch { return [] }
            return bars
        }.value
    }
}
