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

@MainActor
struct DiagnosticsView: View {
    @ObservedObject var studio: Studio
    @Environment(\.dismiss) private var dismiss
    @AppStorage("audioDiagnosticSnapshots") private var savedData = Data()
    @State private var account = ""
    @State private var signing = ""
    @State private var notice: String?

    private var saved: [DiagnosticSnapshot] {
        (try? JSONDecoder().decode([DiagnosticSnapshot].self, from: savedData)) ?? []
    }

    private var locale: Locale { .autoupdatingCurrent }
    private var region: String { locale.region?.identifier ?? "Unavailable" }

    private var readings: [DiagnosticReading] {
        let route = studio.report
        let rates = studio.diagnosticsRates
        let delay = route.estimatedRoundTrip.map(milliseconds) ?? "Unavailable"
        let values = [
            ("Connected audio devices", fallback(route.connected)),
            ("Active input device", fallback(route.input)),
            ("Active output device", fallback(route.output)),
            ("Audio session category", fallback(route.category)),
            ("Audio session mode", fallback(route.mode)),
            ("Bluetooth mode requested", studio.monitoring.bluetooth.rawValue),
            ("Active Bluetooth profile", studio.activeBluetooth),
            ("Microphone preference", studio.monitoring.microphone.rawValue),
            ("High Quality Recording requested", studio.monitoring.bluetooth == .highQuality ? "Yes" : "No"),
            ("High Quality Recording supported", availability(route.qualitySupported)),
            ("High Quality Recording enabled", availability(route.qualityEnabled)),
            ("Input graph sample rate", frequency(rates.input)),
            ("Output graph sample rate", frequency(rates.output)),
            ("Session sample rate", frequency(route.sampleRate > 0 ? route.sampleRate : nil)),
            ("Input latency", route.inputChannels > 0 ? milliseconds(route.inputLatency) : "Unavailable"),
            ("Output latency", route.outputChannels > 0 ? milliseconds(route.outputLatency) : "Unavailable"),
            ("I/O buffer duration", route.sampleRate > 0 ? milliseconds(route.bufferDuration) : "Unavailable"),
            ("Estimated session round trip (input + output)", delay),
            ("Reported processing latency", studio.processingLatency.map(milliseconds) ?? "Unavailable"),
            ("Low Latency Monitoring", studio.monitoring.lowLatency ? "On" : "Off"),
            ("Input channels", String(route.inputChannels)),
            ("Output channels", String(route.outputChannels)),
            ("Live monitoring", studio.monitorActive ? "Active" : "Off"),
            ("Monitoring anti-clipping", studio.monitoring.antiClipping ? "On" : "Off"),
            ("Device region", region),
            ("Locale", locale.identifier),
            ("Session error / route note", studio.routeNote ?? "None")
        ]
        return values.map { DiagnosticReading(label: $0.0, value: $0.1) }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(readings) { reading in
                        LabeledContent(reading.label, value: reading.value)
                    }
                } header: {
                    Text("Active session")
                } footer: {
                    Text("The estimate adds the input and output delays reported by iOS. I/O buffer duration and audio-unit processing are displayed separately. This report does not measure the acoustic delay.")
                }
                Section("Compare configurations") {
                    TextField("App Store account or region (optional)", text: $account)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField("Signing method (optional)", text: $signing)
                    Button("Save diagnostic", systemImage: "tray.and.arrow.down") {
                        store([snapshot()] + saved)
                        notice = "Diagnostic saved on this device."
                    }
                    Button("Copy Diagnostics", systemImage: "document.on.document") {
                        UIPasteboard.general.string = snapshot().report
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
            .scrollContentBackground(.hidden)
            .background(.black)
            .navigationTitle("Audio Diagnostics")
            .toolbar { Button("Done") { dismiss() } }
        }
    }

    private func snapshot() -> DiagnosticSnapshot {
        let route = studio.report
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
        return DiagnosticSnapshot(date: now, microphone: studio.monitoring.microphone.rawValue, bluetooth: studio.monitoring.bluetooth.rawValue,
            region: region, account: account, signing: signing,
            roundTrip: route.estimatedRoundTrip,
            report: (header + lines).joined(separator: "\n"))
    }

    private func store(_ records: [DiagnosticSnapshot]) {
        if let data = try? JSONEncoder().encode(records) { savedData = data }
    }

    private func fallback(_ value: String) -> String { value.isEmpty ? "Unavailable" : value }
    private func availability(_ value: Bool?) -> String { value.map { $0 ? "Yes" : "No" } ?? "No Bluetooth mic capability reported" }
    private func frequency(_ hz: Double?) -> String { hz.map { "\(Int($0.rounded())) Hz" } ?? "Unavailable" }
    private func milliseconds(_ seconds: Double) -> String { String(format: "%.1f ms", seconds * 1000) }
}
