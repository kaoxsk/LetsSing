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
    case iPhone = "iPhone microphone"
    case airPods = "AirPods microphone"
    case wired = "Wired microphone"
    var id: String { rawValue }

    func matches(_ type: AVAudioSession.Port, bluetoothMicrophone: Bool = false) -> Bool {
        switch self {
        case .automatic: true
        case .iPhone: type == .builtInMic
        case .airPods: type == .bluetoothHFP || type == .bluetoothLE || bluetoothMicrophone
        case .wired: [.headsetMic, .usbAudio, .lineIn].contains(type)
        }
    }

    func matches(_ port: AVAudioSessionPortDescription) -> Bool {
        matches(port.portType, bluetoothMicrophone: port.bluetoothMicrophoneExtension != nil)
    }
}

enum MonitoringComfort: String {
    case excellent = "Excellent"
    case veryGood = "Very good"
    case noticeable = "Noticeable"
    case high = "High latency"
    case veryHigh = "Very high latency"

    init(seconds: Double) {
        switch seconds * 1_000 {
        case ...10: self = .excellent
        case ...20: self = .veryGood
        case ...40: self = .noticeable
        case ...80: self = .high
        default: self = .veryHigh
        }
    }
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
    var microphoneMatches = false
    var estimatedRoundTrip: Double? {
        guard inputChannels > 0, outputChannels > 0, sampleRate > 0,
              inputLatency.isFinite, outputLatency.isFinite, inputLatency >= 0, outputLatency >= 0,
              inputLatency + outputLatency > 0 else { return nil }
        // Keep the reported cycle separate. The framework does not specify enough
        // about each route's timing to add an assumed input and output buffer here.
        return inputLatency + outputLatency
    }

    init() {}

    init(_ session: AVAudioSession, requestedMicrophone: Microphone = .automatic) {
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
        microphoneMatches = route.inputs.contains { requestedMicrophone.matches($0) }
        let capability = route.inputs.first?.bluetoothMicrophoneExtension?.highQualityRecording
        let availableCapability = session.availableInputs?.lazy.compactMap {
            $0.bluetoothMicrophoneExtension?.highQualityRecording
        }.first { $0.isSupported }
        qualitySupported = capability?.isSupported ?? availableCapability?.isSupported
        qualityEnabled = capability?.isEnabled
    }
}

enum AudioRouting {
    static func categoryOptions(microphone: Microphone, bluetooth: BluetoothMode) -> AVAudioSession.CategoryOptions {
        var options: AVAudioSession.CategoryOptions = [.defaultToSpeaker, .allowBluetoothA2DP]
        if microphone != .iPhone { options.insert(.allowBluetoothHFP) }
        // An explicitly selected Bluetooth mic should negotiate a duplex Bluetooth route.
        if microphone == .airPods, bluetooth == .standard { options.remove(.allowBluetoothA2DP) }
        if bluetooth == .highQuality, microphone == .automatic || microphone == .airPods {
            options.insert(.bluetoothHighQualityRecording)
        }
        return options
    }

    static func activate(_ session: AVAudioSession, preferences: MonitoringPreferences, reconfigure: Bool) throws -> String? {
        var issues = [String]()
        let options = categoryOptions(microphone: preferences.microphone, bluetooth: preferences.bluetooth)
        if reconfigure {
            // Callers dispose of the warm graph before explicit user changes.
            do { try session.setActive(false) }
            catch { issues.append("The previous audio session could not be suspended: \(describe(error))") }
        }

        func activateOptions(_ selectedOptions: AVAudioSession.CategoryOptions, lowBuffer: Bool) throws {
            try session.setCategory(.playAndRecord, mode: .default, options: selectedOptions)
            try? session.setPreferredSampleRate(48_000)
            let duration = lowBuffer ? 128.0 / 48_000 : 0.005
            do { try session.setPreferredIOBufferDuration(duration) }
            catch {
                if lowBuffer {
                    issues.append("Short I/O buffer request rejected: \(describe(error)). Requested the normal buffer.")
                    try? session.setPreferredIOBufferDuration(0.005)
                }
            }
            try session.setActive(true)
        }

        if preferences.bluetooth == .highQuality && !options.contains(.bluetoothHighQualityRecording) {
            issues.append("HQ requires a compatible Bluetooth microphone. The requested microphone takes precedence.")
        }

        do {
            try activateOptions(options, lowBuffer: preferences.lowLatency)
        } catch {
            if options.contains(.bluetoothHighQualityRecording) {
                issues.append("HQ could not be configured: \(describe(error)). Using the standard Bluetooth options.")
                let standard = options.subtracting(.bluetoothHighQualityRecording)
                do { try activateOptions(standard, lowBuffer: preferences.lowLatency) }
                catch {
                    guard preferences.lowLatency else { throw error }
                    issues.append("The route rejected the short-buffer configuration: \(describe(error)).")
                    try activateOptions(standard, lowBuffer: false)
                }
            } else if preferences.lowLatency {
                issues.append("The route rejected the short-buffer configuration: \(describe(error)).")
                try activateOptions(options, lowBuffer: false)
            } else { throw error }
        }
        return issues.isEmpty ? nil : issues.joined(separator: " ")
    }

    static func preferMicrophone(_ choice: Microphone, in session: AVAudioSession) throws -> String? {
        if choice == .automatic {
            if session.preferredInput != nil { try session.setPreferredInput(nil) }
            return nil
        }
        if let port = session.availableInputs?.first(where: { choice.matches($0) }) {
            if session.preferredInput?.uid != port.uid { try session.setPreferredInput(port) }
            return nil
        }
        if session.preferredInput != nil { try session.setPreferredInput(nil) }
        return "\(choice.rawValue) is unavailable. iOS selected the active input."
    }

    static func describe(_ error: Error) -> String {
        let failure = error as NSError
        return "\(failure.localizedDescription) (\(failure.domain) \(failure.code))"
    }
}

struct MonitoringPreferences: Codable, Equatable {
    var microphone: Microphone = .automatic
    var bluetooth: BluetoothMode = .automatic
    var enabled = false
    var volume: Float = 0.35
    var protection: Bool?
    private var lowLatencyPreference: Bool?
    var lowLatency: Bool {
        get { lowLatencyPreference ?? false }
        set { lowLatencyPreference = newValue }
    }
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
