import ShapeloomCore
import Foundation

/// A recording folder on disk. Everything lives under
/// Documents/Recordings, which is visible in the Files app and in Finder
/// when the phone is plugged into a Mac, so a dataset can be copied off.
struct RecordingSummary: Identifiable, Hashable {
    let url: URL
    let label: String
    let createdAt: Date
    let frameCount: Int
    let photoCount: Int
    let referenceMM: [Float]?
    var captureMode: String? = nil

    var id: URL { url }
    var reconstructionFolder: URL { url.appendingPathComponent("reconstruction") }
    var hasReconstruction: Bool {
        FileManager.default.fileExists(atPath: reconstructionFolder.appendingPathComponent("model.ply").path)
    }
}

enum RecordingStore {
    static var root: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("Recordings", isDirectory: true)
    }

    static func newRecordingFolder(label: String) throws -> URL {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HHmmss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let slug = label.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: "-")
        let name = formatter.string(from: Date()) + (slug.isEmpty ? "" : "_\(slug.prefix(40))")
        let folder = root.appendingPathComponent(name, isDirectory: true)
        for sub in ["depth", "images"] {
            try FileManager.default.createDirectory(at: folder.appendingPathComponent(sub), withIntermediateDirectories: true)
        }
        return folder
    }

    static func list() -> [RecordingSummary] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return folders.compactMap { url in
            guard let m = try? CaptureManifest.load(from: url) else { return nil }
            return RecordingSummary(url: url, label: m.label.isEmpty ? "Untitled" : m.label,
                                    createdAt: m.createdAt, frameCount: m.frames.count,
                                    photoCount: m.frames.filter { $0.imageFile != nil }.count,
                                    referenceMM: m.referenceDimensionsMM, captureMode: m.captureMode)
        }
        .sorted { $0.createdAt > $1.createdAt }
    }

    static func rename(_ recording: RecordingSummary, to label: String) {
        guard var manifest = try? CaptureManifest.load(from: recording.url) else { return }
        manifest.label = label
        try? manifest.save(to: recording.url)
    }

    static func delete(_ recording: RecordingSummary) {
        try? FileManager.default.removeItem(at: recording.url)
    }
}
