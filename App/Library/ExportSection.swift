import SwiftUI
import UniformTypeIdentifiers

/// One exported file plus a plain-language note on where it opens.
struct ExportFormat: Identifiable {
    let url: URL
    var id: URL { url }

    var ext: String { url.pathExtension.lowercased() }
    var title: String {
        switch ext {
        case "usdz": return "USDZ · Apple 3D / AR"
        case "glb": return "GLB · web and Android"
        case "stl": return "STL · 3D printing"
        case "obj": return "OBJ · 3D software"
        case "ply": return "PLY · full detail"
        case "jpg": return "Texture · JPG"
        default: return url.lastPathComponent
        }
    }
    var detail: String {
        switch ext {
        case "usdz": return "Opens on any iPhone, iPad or Mac, in Messages, Mail and AR Quick Look. Best for sending to a friend."
        case "glb": return "For web viewers, Android, Windows 3D Viewer, Sketchfab and Blender."
        case "stl": return "For Cura, PrusaSlicer, Bambu Studio and other slicers. Units are millimeters, no color."
        case "obj": return "For Blender, Maya, ZBrush and MeshLab, with vertex colors. For the photo texture too, share the .zip: it keeps the .mtl and texture beside the .obj."
        case "jpg": return "The photo texture the OBJ and PLY point to. GLB and USDZ already have it inside."
        case "ply": return "Everything we captured: geometry, normals and colors. For MeshLab, CloudCompare and the Headform web viewer."
        default: return ""
        }
    }
    var symbol: String {
        switch ext {
        case "usdz": return "arkit"
        case "glb": return "globe"
        case "stl": return "printer"
        case "obj": return "cube"
        case "jpg": return "photo"
        default: return "cube.transparent"
        }
    }
    var size: String {
        let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    /// Order from most to least shareable.
    static func sorted(_ urls: [URL]) -> [ExportFormat] {
        let order = ["usdz", "glb", "stl", "obj", "ply", "jpg"]
        // The .mtl only matters next to the .obj: it travels in the .zip.
        return urls.filter { $0.pathExtension.lowercased() != "mtl" }.map(ExportFormat.init).sorted {
            (order.firstIndex(of: $0.ext) ?? 99) < (order.firstIndex(of: $1.ext) ?? 99)
        }
    }
}

struct ExportSection: View {
    let name: String
    let files: [URL]
    @State private var zipURL: URL?
    @State private var zipError: String?
    @State private var zipping = false

    var body: some View {
        let formats = ExportFormat.sorted(files)
        Section {
            if let first = formats.first {
                ShareLink(item: first.url, preview: SharePreview(name, image: Image(systemName: "cube.transparent"))) {
                    Label("Send this scan", systemImage: "square.and.arrow.up")
                        .font(.headline)
                }
            }
            ForEach(formats) { format in
                ShareLink(item: format.url, preview: SharePreview("\(name).\(format.ext)", image: Image(systemName: format.symbol))) {
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: format.symbol)
                            .frame(width: 24)
                            .foregroundStyle(.tint)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(format.title).foregroundStyle(.primary)
                                Spacer()
                                Text(format.size).font(.caption).foregroundStyle(.secondary)
                            }
                            Text(format.detail).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            if let zipURL {
                ShareLink(item: zipURL) {
                    Label("All formats as one .zip", systemImage: "doc.zipper")
                }
            } else if zipping {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Making the .zip").foregroundStyle(.secondary)
                }
            } else {
                // Made on request: zipping copies every file, far too slow to
                // do each time the page opens.
                Button {
                    startZip()
                } label: {
                    Label("Make one .zip with all formats", systemImage: "doc.zipper")
                }
                if let zipError {
                    Text(zipError).font(.caption).foregroundStyle(.red)
                }
            }
        } header: {
            Text("Share and export")
        } footer: {
            Text("The share sheet can also save to Files, AirDrop to a Mac, or open the model in another app.")
        }
        .onChange(of: files) { zipURL = nil }
    }

    private func startZip() {
        guard !files.isEmpty, !zipping else { return }
        zipping = true
        zipError = nil
        let files = files, safeName = safeName
        Task.detached(priority: .userInitiated) {
            let outcome = Self.makeZip(files: files, safeName: safeName)
            await MainActor.run {
                zipping = false
                switch outcome {
                case .success(let url): zipURL = url
                case .failure(let error): zipError = error.localizedDescription
                }
            }
        }
    }

    /// Zips the files with the system's built-in archiver (no dependencies).
    private nonisolated static func makeZip(files: [URL], safeName: String) -> Result<URL, Error> {
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent("export-\(UUID().uuidString)/\(safeName)")
        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            // Files keep their own names inside a folder named after the scan:
            // the .obj, .mtl, .ply and texture refer to each other by name.
            for url in files { try fm.copyItem(at: url, to: staging.appendingPathComponent(url.lastPathComponent)) }
            var coordinatorError: NSError?
            var result: URL?
            NSFileCoordinator().coordinate(readingItemAt: staging, options: .forUploading, error: &coordinatorError) { zipped in
                let dest = fm.temporaryDirectory.appendingPathComponent("\(safeName).zip")
                try? fm.removeItem(at: dest)
                if (try? fm.copyItem(at: zipped, to: dest)) != nil { result = dest }
            }
            try? fm.removeItem(at: staging.deletingLastPathComponent())
            if let result { return .success(result) }
            return .failure(coordinatorError ?? CocoaError(.fileWriteUnknown))
        } catch {
            return .failure(error)
        }
    }

    private var safeName: String {
        let cleaned = name.components(separatedBy: CharacterSet(charactersIn: "/\\:?%*|\"<>")).joined(separator: "-")
        return cleaned.isEmpty ? "scan" : cleaned
    }
}
