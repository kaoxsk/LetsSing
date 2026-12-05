import AVFoundation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

@main
struct LetsSingApp: App {
    var body: some Scene {
        WindowGroup {
            LibraryView()
                .tint(Color(red: 0.97, green: 0.35, blue: 0.53))
        }
    }
}

struct LibraryView: View {
    @State private var projects: [SongProject] = []
    @State private var selected: SongProject?
    @State private var photosItem: PhotosPickerItem?
    @State private var choosingFile = false
    @State private var diagnostics = false
    @State private var importing = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button { choosingFile = true } label: {
                        Label("Import from Files", systemImage: "folder")
                    }
                    PhotosPicker(selection: $photosItem, matching: .videos) {
                        Label("Import from Photos", systemImage: "photo.on.rectangle")
                    }
                    if importing { ProgressView("Extracting instrumental…") }
                }
                .disabled(importing)
                Section("Recent projects") {
                    if projects.isEmpty {
                        ContentUnavailableView("No projects", systemImage: "music.mic",
                            description: Text("Import a karaoke video to open the vocal studio."))
                    }
                    ForEach(projects) { project in
                        Button { selected = project } label: {
                            HStack(spacing: 14) {
                                if let cover = UIImage(contentsOfFile: project.thumbnail.path) {
                                    Image(uiImage: cover).resizable().scaledToFill()
                                        .frame(width: 72, height: 48).clipShape(.rect(cornerRadius: 9))
                                } else {
                                    Image(systemName: "music.note.tv").font(.title2)
                                        .frame(width: 72, height: 48)
                                }
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(project.title).font(.headline).foregroundStyle(.primary)
                                    Label(project.take == nil ? "Instrumental" : "Vocal take",
                                          systemImage: project.take == nil ? "music.note" : "waveform")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(clock(project.duration)).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .navigationTitle("Let’s Sing")
            .toolbar {
                Button("Settings", systemImage: "gearshape") { diagnostics = true }
            }
            .sheet(isPresented: $diagnostics) { DiagnosticsView() }
            .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.movie]) { result in
                switch result {
                case .success(let url): Task { await importProject(url) }
                case .failure(let failure): error = failure.localizedDescription
                }
            }
            .onChange(of: photosItem) { _, item in
                guard let item else { return }
                Task {
                    importing = true
                    defer { importing = false; photosItem = nil }
                    do {
                        guard let movie = try await item.loadTransferable(type: PickedMovie.self) else {
                            throw StudioError.message("Photos did not provide a video file.")
                        }
                        defer { try? FileManager.default.removeItem(at: movie.url.deletingLastPathComponent()) }
                        await importProject(movie.url)
                    } catch { self.error = error.localizedDescription }
                }
            }
            .fullScreenCover(item: $selected, onDismiss: refresh) { song in
                StudioView(project: song) { selected = nil }
                    .interactiveDismissDisabled()
            }
            .task { refresh() }
            .alert("Let’s Sing", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK") { error = nil }
            } message: { Text(error ?? "") }
        }
    }

    private func importProject(_ url: URL) async {
        importing = true
        defer { importing = false }
        do {
            selected = try await ProjectStore.importMovie(url)
            refresh()
        } catch { self.error = error.localizedDescription }
    }

    private func refresh() {
        do { projects = try ProjectStore.list() }
        catch { self.error = error.localizedDescription }
    }
}

@MainActor
struct StudioView: View {
    @StateObject private var studio: Studio
    @State private var fullScreen = false
    @Environment(\.scenePhase) private var scenePhase
    let close: () -> Void

    init(project: SongProject, close: @escaping () -> Void) {
        _studio = StateObject(wrappedValue: Studio(project: project))
        self.close = close
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    if !fullScreen {
                        LyricsPanel(player: studio.video, fullScreen: false)
                            .aspectRatio(16/9, contentMode: .fit)
                            .clipShape(.rect(cornerRadius: 18))
                            .overlay(alignment: .bottomTrailing) {
                                Button("Full screen", systemImage: "arrow.up.left.and.arrow.down.right") { fullScreen = true }
                                    .labelStyle(.iconOnly)
                                    .buttonStyle(.glass)
                                    .padding(10)
                            }
                    }
                    transport
                    mixControls
                    routeControls
                    if studio.project.take != nil { editing }
                }
                .padding()
            }
            .navigationTitle(studio.project.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        studio.close()
                        UIApplication.shared.isIdleTimerDisabled = false
                        close()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { studio.save() }
                }
            }
        }
        .task {
            UIApplication.shared.isIdleTimerDisabled = true
            await studio.open()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { studio.stop() }
        }
        .fullScreenCover(isPresented: $fullScreen) {
            ZStack(alignment: .topTrailing) {
                LyricsPanel(player: studio.video, fullScreen: true)
                    .ignoresSafeArea()
                Button("Close full screen", systemImage: "xmark") { fullScreen = false }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.glass)
                    .padding()
                if studio.mode == .recording {
                    HStack {
                        Image(systemName: "record.circle.fill").foregroundStyle(.red)
                        Text(clock(studio.position)).monospacedDigit()
                        Button("Stop recording") { studio.stop() }
                    }
                    .padding(12)
                    .background(.regularMaterial, in: .capsule)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .padding()
                }
            }
            .preferredColorScheme(.dark)
        }
        .alert("Studio", isPresented: Binding(get: { studio.error != nil }, set: { if !$0 { studio.error = nil } })) {
            Button("OK") { studio.error = nil }
        } message: { Text(studio.error ?? "") }
    }

    private var transport: some View {
        VStack(spacing: 12) {
            if !studio.waveform.isEmpty {
                WaveformShape(bars: studio.waveform)
                    .fill(.tint)
                    .frame(height: 52)
                    .accessibilityLabel("Recorded vocal waveform")
            }
            Slider(value: Binding(get: { studio.position }, set: { studio.seek($0) }),
                   in: 0...max(studio.playbackDuration, 0.01))
                .disabled(studio.mode != .idle)
                .accessibilityLabel("Timeline position")
            HStack {
                Text(clock(studio.position))
                Spacer()
                Text(clock(studio.playbackDuration))
            }
            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            HStack(spacing: 14) {
                if studio.mode == .idle {
                    Button("Instrumental", systemImage: "play.fill") { studio.start(.instrumental) }
                        .buttonStyle(.bordered)
                    Button("Record", systemImage: "mic.fill") {
                        studio.start(.recording)
                    }
                    .buttonStyle(.borderedProminent)
                    if studio.project.take != nil {
                        Button("Review", systemImage: "headphones") { studio.start(.review) }
                            .buttonStyle(.bordered)
                    }
                } else {
                    Button(studio.mode == .recording ? "Stop recording" : "Stop playback", systemImage: "stop.fill") {
                        studio.stop()
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .disabled(studio.preparing || studio.exporting)
        }
    }

    private var mixControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Vocal mix").font(.title2.bold())
            Picker("Preset", selection: $studio.project.mix.preset) {
                ForEach(VocalPreset.allCases) { Text($0.rawValue).tag($0) }
            }
            LabeledContent("Intensity") { valueSlider($studio.project.mix.intensity, label: "Effect intensity") }
            LabeledContent("Space") { valueSlider($studio.project.mix.space, label: "Reverb space", limit: 1.5) }
            LabeledContent("Instrumental") { valueSlider($studio.project.mix.instrumental, label: "Instrumental volume") }
            LabeledContent("Vocal track") { valueSlider($studio.project.mix.vocal, label: "Vocal volume") }
            Toggle("Live monitoring", isOn: $studio.monitoring)
                .disabled(!studio.report.headphones)
            if studio.monitoring {
                LabeledContent("Monitor level") { valueSlider($studio.project.mix.monitor, label: "Monitoring volume") }
            } else if !studio.report.headphones {
                Text("Connect headphones to enable vocal monitoring.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .onChange(of: studio.project.mix) { _, _ in studio.applyMix() }
    }

    private var routeControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Audio route").font(.title2.bold())
            VStack(alignment: .leading, spacing: 12) {
                Picker("Route preference", selection: $studio.microphone) {
                    ForEach(Microphone.allCases) { Text($0.rawValue).tag($0) }
                }
                .onChange(of: studio.microphone) { _, _ in
                    studio.preferredInputID = nil
                    studio.changeRoute()
                }
                Picker("Microphone", selection: $studio.preferredInputID) {
                    Text("Use route preference").tag(nil as String?)
                    ForEach(studio.inputs, id: \.uid) { port in
                        Text(port.portName).tag(Optional(port.uid))
                    }
                }
                .onChange(of: studio.preferredInputID) { _, _ in studio.changeRoute() }
                Picker("Bluetooth", selection: $studio.bluetooth) {
                    ForEach(BluetoothMode.allCases) { Text($0.rawValue).tag($0) }
                }
                .onChange(of: studio.bluetooth) { _, _ in studio.changeRoute() }
            }
            .disabled(studio.mode != .idle || studio.preparing)
            LabeledContent("Active input", value: studio.report.input.isEmpty ? "None" : studio.report.input)
            LabeledContent("Active output", value: studio.report.output.isEmpty ? "None" : studio.report.output)
            if let note = studio.routeNote { Text(note).font(.footnote).foregroundStyle(.secondary) }
            DisclosureGroup("Latency and Bluetooth diagnostics") {
                VStack(alignment: .leading, spacing: 7) {
                    LabeledContent("Input latency", value: milliseconds(studio.report.inputLatency))
                    LabeledContent("Output latency", value: milliseconds(studio.report.outputLatency))
                    LabeledContent("I/O buffer", value: milliseconds(studio.report.bufferDuration))
                    LabeledContent("Round-trip estimate", value: milliseconds(studio.report.estimatedRoundTrip))
                    LabeledContent("Sample rate", value: "\(Int(studio.report.sampleRate)) Hz")
                    LabeledContent("HQ supported", value: availability(studio.report.qualitySupported))
                    LabeledContent("HQ enabled", value: availability(studio.report.qualityEnabled))
                    Text("The estimate uses the active session’s reported values. Adjust the recorded take’s timing independently below.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                .padding(.top, 8)
            }
        }
    }

    private var editing: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Edit take").font(.title2.bold())
            if studio.project.availableTakes.count > 1 {
                Picker("Recording", selection: Binding(
                    get: { studio.project.takeName ?? "" },
                    set: { name in
                        if let take = studio.project.availableTakes.first(where: { $0.name == name }) {
                            studio.selectTake(take)
                        }
                    })) {
                    ForEach(studio.project.availableTakes) { take in
                        Text(take.date.formatted(date: .abbreviated, time: .standard)).tag(take.name)
                    }
                }
            }
            LabeledContent("Vocal offset", value: milliseconds(studio.project.mix.offset))
            Slider(value: $studio.project.mix.offset, in: -1...1, step: 0.005)
                .accessibilityLabel("Vocal offset")
            if studio.takeDuration > 0.2 {
                LabeledContent("Trim start", value: clock(studio.project.mix.trimStart))
                Slider(value: $studio.project.mix.trimStart,
                       in: 0...max(0.01, studio.takeDuration - studio.project.mix.trimEnd - 0.1))
                    .accessibilityLabel("Trim start")
                LabeledContent("Trim end", value: clock(studio.project.mix.trimEnd))
                Slider(value: $studio.project.mix.trimEnd,
                       in: 0...max(0.01, studio.takeDuration - studio.project.mix.trimStart - 0.1))
                    .accessibilityLabel("Trim end")
            }
            if studio.exporting {
                ProgressView("Rendering performance…")
            } else {
                Menu("Export performance", systemImage: "square.and.arrow.up") {
                    Button("M4A") { studio.export(compressed: true) }
                    Button("WAV") { studio.export(compressed: false) }
                }
                if let url = studio.shareURL {
                    ShareLink(item: url) { Label("Share or save in Files", systemImage: "square.and.arrow.up") }
                }
            }
        }
        .disabled(studio.mode != .idle)
    }

    private func valueSlider(_ value: Binding<Float>, label: String, limit: Float = 1) -> some View {
        Slider(value: value, in: 0...limit).accessibilityLabel(label)
    }

    private func availability(_ value: Bool?) -> String {
        value.map { $0 ? "Yes" : "No" } ?? "No Bluetooth mic capability reported"
    }

    private func milliseconds(_ seconds: Double) -> String {
        String(format: "%.0f ms", seconds * 1_000)
    }
}

private func clock(_ duration: Double) -> String {
    let seconds = Int(max(0, duration))
    return String(format: "%d:%02d", seconds / 60, seconds % 60)
}

struct WaveformShape: Shape {
    let bars: [Float]

    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard !bars.isEmpty else { return path }
        let step = rect.width / CGFloat(bars.count)
        for (index, level) in bars.enumerated() {
            let height = max(1, CGFloat(min(1, level)) * rect.height)
            path.addRoundedRect(in: CGRect(x: CGFloat(index) * step, y: (rect.height - height) / 2,
                                          width: step * 0.65, height: height),
                                cornerSize: CGSize(width: 1, height: 1))
        }
        return path
    }
}

private final class PlayerSurface: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

private struct VideoSurface: UIViewRepresentable {
    let player: AVPlayer
    func makeUIView(context: Context) -> UIView {
        let surface = PlayerSurface()
        surface.playerLayer.player = player
        surface.playerLayer.videoGravity = .resizeAspect
        return surface
    }
    func updateUIView(_ uiView: UIView, context: Context) {}
}

struct LyricsPanel: View {
    let player: AVPlayer
    let fullScreen: Bool
    @State private var zoom: CGFloat = 1
    @State private var offset: CGSize = .zero
    @GestureState private var scale: CGFloat = 1
    @GestureState private var drag: CGSize = .zero

    var body: some View {
        GeometryReader { proxy in
            let factor = min(5, max(1, zoom * scale))
            let shift = clamped(CGSize(width: offset.width + drag.width, height: offset.height + drag.height),
                                zoom: factor, size: proxy.size)
            VideoSurface(player: player)
                .frame(width: proxy.size.width, height: proxy.size.height)
                .scaleEffect(factor)
                .offset(shift)
                .frame(width: proxy.size.width, height: proxy.size.height)
                .background(.black)
                .contentShape(Rectangle())
                .clipped()
                .gesture(MagnifyGesture()
                    .updating($scale) { value, state, _ in state = value.magnification }
                    .onEnded { value in
                        zoom = min(5, max(1, zoom * value.magnification))
                        offset = clamped(offset, zoom: zoom, size: proxy.size)
                    })
                .simultaneousGesture(DragGesture()
                    .updating($drag) { value, state, _ in
                        if fullScreen || zoom > 1 { state = value.translation }
                    }
                    .onEnded { value in
                        offset = clamped(CGSize(width: offset.width + value.translation.width,
                                                height: offset.height + value.translation.height),
                                         zoom: zoom, size: proxy.size)
                    })
                .onTapGesture(count: 2) {
                    withAnimation(.snappy) {
                        zoom = zoom > 1 ? 1 : 2
                        offset = .zero
                    }
                }
                .accessibilityLabel("Karaoke lyrics video")
                .accessibilityAction(named: "Toggle zoom") {
                    zoom = zoom > 1 ? 1 : 2
                    offset = .zero
                }
        }
        .background(.black)
    }

    private func clamped(_ shift: CGSize, zoom: CGFloat, size: CGSize) -> CGSize {
        let x = size.width * (zoom - 1) / 2
        let y = size.height * (zoom - 1) / 2
        return CGSize(width: min(x, max(-x, shift.width)), height: min(y, max(-y, shift.height)))
    }
}
