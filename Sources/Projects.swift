import AVFoundation
import CoreTransferable
import SwiftUI
import UniformTypeIdentifiers

enum VocalPreset: String, Codable, CaseIterable, Identifiable {
    case original = "Original"
    case studio = "Super Studio"
    case reverb = "Super Reverb"
    case warm = "Warm Vocals"
    case dreamy = "Dreamy"
    case concert = "Concert Hall"
    case cathedral = "Cathedral"
    case acoustic = "Acoustic"
    case pop = "Pop Studio"
    case vintage = "Vintage"

    var id: String { rawValue }

    var sound: (room: AVAudioUnitReverbPreset, wet: Float, delay: Double, echo: Float, warmth: Float) {
        switch self {
        case .original: (.smallRoom, 0, 0, 0, 0)
        case .studio: (.mediumRoom, 15, 0.05, 0, -1.5)
        case .reverb: (.largeHall2, 45, 0.08, 3, 0)
        case .warm: (.mediumChamber, 22, 0.08, 0, 2)
        case .dreamy: (.largeHall, 35, 0.28, 15, -1)
        case .concert: (.mediumHall, 35, 0.14, 8, 0)
        case .cathedral: (.cathedral, 48, 0.22, 4, 0)
        case .acoustic: (.smallRoom, 12, 0.05, 0, 1)
        case .pop: (.plate, 20, 0.09, 8, -2)
        case .vintage: (.largeRoom, 18, 0.12, 15, 3)
        }
    }
}

struct Mix: Codable, Equatable {
    var preset: VocalPreset = .studio
    var intensity: Float = 0.75
    var space: Float = 1
    var instrumental: Float = 0.75
    var vocal: Float = 0.8
    var monitor: Float = 0.5
    var offset: Double = 0
    var trimStart: Double = 0
    var trimEnd: Double = 0
}

struct VocalTake: Codable, Equatable, Identifiable {
    let name: String
    let alignment: Double
    let date: Date
    var adjustment: Double = 0
    var trimStart: Double = 0
    var trimEnd: Double = 0
    var id: String { name }
}

struct SongProject: Identifiable, Codable, Equatable {
    let id: UUID
    let title: String
    let videoName: String
    let duration: Double
    var updated: Date
    var takeName: String?
    var takeOffset: Double?
    var takes: [VocalTake]?
    var mix = Mix()

    var folder: URL { ProjectStore.root.appendingPathComponent(id.uuidString, isDirectory: true) }
    var video: URL { folder.appendingPathComponent(videoName) }
    var instrumental: URL { folder.appendingPathComponent("Instrumental.m4a") }
    var thumbnail: URL { folder.appendingPathComponent("Cover.jpg") }
    var take: URL? { takeName.map { folder.appendingPathComponent($0) } }
    var availableTakes: [VocalTake] {
        if let takes { return takes }
        guard let takeName else { return [] }
        return [VocalTake(name: takeName, alignment: takeOffset ?? 0, date: updated,
                          adjustment: mix.offset, trimStart: mix.trimStart, trimEnd: mix.trimEnd)]
    }

    mutating func keepTakeEdits() {
        var items = availableTakes
        guard let index = items.firstIndex(where: { $0.name == takeName }) else { return }
        items[index].adjustment = mix.offset
        items[index].trimStart = mix.trimStart
        items[index].trimEnd = mix.trimEnd
        takes = items
    }

    mutating func select(_ take: VocalTake) {
        keepTakeEdits()
        takeName = take.name
        takeOffset = take.alignment
        mix.offset = take.adjustment
        mix.trimStart = take.trimStart
        mix.trimEnd = take.trimEnd
    }

    mutating func add(_ take: VocalTake) {
        keepTakeEdits()
        takes = [take] + availableTakes
        select(take)
    }
}

enum StudioError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let value): value }
    }
}

struct PickedMovie: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { receipt in
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent(receipt.file.lastPathComponent)
            do {
                try FileManager.default.copyItem(at: receipt.file, to: url)
                return PickedMovie(url: url)
            } catch {
                try? FileManager.default.removeItem(at: folder)
                throw error
            }
        }
    }
}

enum ProjectStore {
    static var root: URL {
        URL.documentsDirectory.appendingPathComponent("Projects", isDirectory: true)
    }

    static func list() throws -> [SongProject] {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        return try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .compactMap { folder -> SongProject? in
                guard let id = UUID(uuidString: folder.lastPathComponent),
                      let data = try? Data(contentsOf: folder.appendingPathComponent("Project.json")),
                      let project = try? JSONDecoder().decode(SongProject.self, from: data),
                      project.id == id else { return nil }
                return project
            }
            .sorted { $0.updated > $1.updated }
    }

    static func save(_ project: SongProject) throws {
        try JSONEncoder().encode(project).write(to: project.folder.appendingPathComponent("Project.json"), options: .atomic)
    }

    static func importMovie(_ input: URL) async throws -> SongProject {
        let access = input.startAccessingSecurityScopedResource()
        defer { if access { input.stopAccessingSecurityScopedResource() } }

        let id = UUID()
        let folder = root.appendingPathComponent(id.uuidString, isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        do {
            let videoName = "Video." + (input.pathExtension.isEmpty ? "mov" : input.pathExtension)
            let video = folder.appendingPathComponent(videoName)
            try fm.copyItem(at: input, to: video)
            let asset = AVURLAsset(url: video)
            let duration = try await asset.load(.duration).seconds
            guard duration.isFinite, duration > 0,
                  !(try await asset.loadTracks(withMediaType: .video)).isEmpty,
                  let sound = try await asset.loadTracks(withMediaType: .audio).first else {
                throw StudioError.message("Choose a video with an instrumental audio track.")
            }

            // Preserve the video's timeline even if the source audio starts after its first frame.
            let audioOnly = AVMutableComposition()
            guard let track = audioOnly.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw StudioError.message("Unable to create the instrumental track.")
            }
            let range = try await sound.load(.timeRange)
            try track.insertTimeRange(range, of: sound, at: range.start)
            guard let exporter = AVAssetExportSession(asset: audioOnly, presetName: AVAssetExportPresetAppleM4A) else {
                throw StudioError.message("This audio format cannot be extracted.")
            }
            let title = input.deletingPathExtension().lastPathComponent
            let project = SongProject(id: id, title: title, videoName: videoName, duration: duration, updated: Date())
            try await exporter.export(to: project.instrumental, as: .m4a)

            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 720, height: 480)
            if let result = try? await generator.image(at: CMTime(seconds: min(1, duration / 2), preferredTimescale: 600)) {
                try? UIImage(cgImage: result.image).jpegData(compressionQuality: 0.82)?.write(to: project.thumbnail)
            }
            try save(project)
            return project
        } catch {
            try? fm.removeItem(at: folder)
            throw error
        }
    }
}
