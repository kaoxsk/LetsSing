import AVFoundation
import Foundation

enum BluetoothMode: String, CaseIterable, Identifiable, Codable {
    case automatic = "Automatic"
    case standard = "Standard Bluetooth"
    case highQuality = "High Quality Recording (Experimental)"
    var id: String { rawValue }
}

enum Microphone: String, CaseIterable, Identifiable, Codable {
    case automatic = "Automatic"
    case airPods = "AirPods microphone"
    case iPhone = "iPhone microphone"
    case wired = "Wired microphone"
    var id: String { rawValue }
}

struct RouteReport {
    var input = "Unavailable"
    var output = "Unavailable"
    var ports: [String] = []
    var connected = ""
    var category = ""
    var mode = ""
    var bluetoothProfile = ""
    var inputChannels = 0
    var outputChannels = 0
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
        let active = route.inputs + route.outputs
        ports = active.map(\.uid)
        let devices = (session.availableInputs ?? []) + route.outputs
        connected = Array(Set(devices.map(\.portName))).sorted().joined(separator: ", ")
        category = session.category.rawValue
        mode = session.mode.rawValue
        bluetoothProfile = active.compactMap { port -> String? in
            switch port.portType {
            case .bluetoothA2DP: "A2DP"
            case .bluetoothHFP: "HFP"
            case .bluetoothLE: "Bluetooth LE"
            default: nil
            }
        }.reduce(into: [String]()) { types, type in
            if !types.contains(type) { types.append(type) }
        }.joined(separator: " + ")
        inputChannels = session.inputNumberOfChannels
        outputChannels = session.outputNumberOfChannels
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

enum AudioRouting {
    struct Result {
        var requested = false
        var issue: String?
    }

    static func activate(_ session: AVAudioSession, microphone: Microphone,
                         inputID: String?, bluetooth: BluetoothMode) throws -> Result {
        let manualPort = session.availableInputs?.first { $0.uid == inputID }
        let phoneMic = manualPort?.portType == .builtInMic || (inputID == nil && microphone == .iPhone)
        var options: AVAudioSession.CategoryOptions = [.defaultToSpeaker, .allowBluetoothA2DP]
        if !phoneMic { options.insert(.allowBluetoothHFP) }

        func activateOptions(_ selectedOptions: AVAudioSession.CategoryOptions) throws {
            try session.setCategory(.playAndRecord, mode: .default, options: selectedOptions)
            try? session.setPreferredSampleRate(48_000)
            try? session.setPreferredIOBufferDuration(0.005)
            try session.setActive(true)
        }

        // Automatic leaves the profile to iOS. In standard mode the app never opts into HQ.
        var result = Result(requested: bluetooth == .highQuality)
        if result.requested && !phoneMic {
            do {
                try activateOptions(options.union(.bluetoothHighQualityRecording))
            } catch {
                let failure = error as NSError
                result.issue = "\(failure.localizedDescription) (\(failure.domain) \(failure.code)). Retrying with standard Bluetooth."
                try activateOptions(options)
            }
        } else {
            try activateOptions(options)
            if result.requested { result.issue = "High-quality Bluetooth requires a Bluetooth microphone preference." }
        }

        let available = session.availableInputs ?? []
        let requested: AVAudioSessionPortDescription?
        if let inputID {
            requested = available.first { $0.uid == inputID }
        } else {
            switch microphone {
            case .automatic: requested = nil
            case .iPhone: requested = available.first { $0.portType == .builtInMic }
            case .airPods: requested = available.first { $0.portType == .bluetoothHFP || $0.bluetoothMicrophoneExtension != nil }
            case .wired: requested = available.first { [.headsetMic, .usbAudio, .lineIn].contains($0.portType) }
            }
        }
        let inputIssue: String?
        do {
            try session.setPreferredInput(requested)
            inputIssue = requested == nil && (inputID != nil || microphone != .automatic)
                ? "The preferred microphone is unavailable." : nil
        } catch {
            let failure = error as NSError
            inputIssue = "\(failure.localizedDescription) (\(failure.domain) \(failure.code))."
        }
        result.issue = [result.issue, inputIssue].compactMap { $0 }.joined(separator: " ")
        if result.issue?.isEmpty == true { result.issue = nil }
        return result
    }
}

struct MonitoringPreferences: Codable, Equatable {
    var microphone: Microphone = .automatic
    var inputID: String?
    var bluetooth: BluetoothMode = .automatic
    var enabled = false
    var volume: Float = 0.35
    var protection: Bool?
    var antiClipping: Bool {
        get { protection ?? false }
        set { protection = newValue }
    }

    private static let key = "studio.monitoring.preferences"

    static func load(from defaults: UserDefaults = .standard) -> Self {
        guard let data = defaults.data(forKey: key),
              let saved = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return saved
    }

    func save(to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.key) }
    }
}

struct MonitorGate {
    static func gain(requested: Bool, route: RouteReport, level: Float) -> Float {
        requested && route.headphones ? min(max(0, level), 0.8) : 0
    }
}
