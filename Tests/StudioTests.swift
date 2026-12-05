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
        let bars = await StudioExport.waveform(url)
        XCTAssertEqual(bars.count, 100)
        XCTAssertGreaterThan(bars.max() ?? 0, 0.1)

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
