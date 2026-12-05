import AVFoundation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

@main
struct LetsSingApp: App {
    @AppStorage(StudioAppearance.preferenceKey) private var accent = StudioAppearance.officialAccent
    var body: some Scene {
        WindowGroup {
            LibraryView()
                .tint(StudioAppearance.color(accent))
                .preferredColorScheme(.dark)
        }
    }
}

struct LibraryView: View {
    @State private var projects: [SongProject] = []
    @State private var selected: SongProject?
    @State private var photosItem: PhotosPickerItem?
    @State private var choosingFile = false
    @State private var showSettings = false
    @State private var renaming: SongProject?
    @State private var newTitle = ""
    @State private var deleting: SongProject?
    @State private var copying = false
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
                        .contextMenu {
                            Button("Rename", systemImage: "pencil") {
                                newTitle = project.title
                                renaming = project
                            }
                            Button("Duplicate", systemImage: "plus.square.on.square") {
                                Task { await duplicate(project) }
                            }
                            Button("Delete", systemImage: "trash", role: .destructive) { deleting = project }
                        }
                    }
                }
            }
            .disabled(copying)
            .overlay(alignment: .bottom) {
                if copying { ProgressView("Duplicating project…").padding().glassEffect() }
            }
            .scrollContentBackground(.hidden)
            .background(.black)
            .navigationTitle("Let’s Sing")
            .toolbar {
                Button("Settings", systemImage: "gearshape") { showSettings = true }
            }
            .sheet(isPresented: $showSettings) { AppearanceSettings() }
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
            .alert("Rename project", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }),
                   presenting: renaming) { project in
                TextField("Project name", text: $newTitle)
                Button("Save") {
                    do { try ProjectStore.rename(project, to: newTitle); refresh() }
                    catch { self.error = error.localizedDescription }
                }
                Button("Cancel", role: .cancel) {}
            }
            .confirmationDialog("Delete this project?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                                titleVisibility: .visible, presenting: deleting) { project in
                Button("Delete project", role: .destructive) {
                    do { try ProjectStore.delete(project); refresh() }
                    catch { self.error = error.localizedDescription }
                }
            } message: { project in
                Text("The video and all vocal takes in “\(project.title)” will be removed from this device.")
            }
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

    private func duplicate(_ project: SongProject) async {
        guard !copying else { return }
        copying = true
        defer { copying = false }
        do { _ = try await ProjectStore.duplicate(project); refresh() }
        catch { self.error = error.localizedDescription }
    }

    private func refresh() {
        do { projects = try ProjectStore.list() }
        catch { self.error = error.localizedDescription }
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
