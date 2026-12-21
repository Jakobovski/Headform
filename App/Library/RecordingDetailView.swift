import ShapeloomCore
import SwiftUI

@MainActor
final class ReconstructionJob: ObservableObject {
    @Published var mesh: ScanMesh?
    @Published var files: [URL] = []
    @Published var report: ReconstructionReport?
    @Published var stage: String?
    @Published var fraction: Double = 0
    @Published var errorMessage: String?
    var isRunning: Bool { stage != nil }

    func loadExisting(_ recording: RecordingSummary) {
        let folder = recording.reconstructionFolder
        guard recording.hasReconstruction, mesh == nil else { return }
        files = ["model.usdz", "model.glb", "model.ply", "model.obj", "model.stl"]
            .map { folder.appendingPathComponent($0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        Task.detached(priority: .userInitiated) {
            let mesh = try? MeshImporter.readPLY(folder.appendingPathComponent("model.ply"))
            await MainActor.run { self.mesh = mesh }
        }
    }

    func run(_ recording: RecordingSummary) {
        guard !isRunning else { return }
        stage = "Starting"
        fraction = 0
        errorMessage = nil
        var options = ReconstructionOptions()
        options.maxDimension = 320          // ~130 MB volume, comfortable on any recent iPhone
        options.colorImageMaxDimension = 1440
        Task.detached(priority: .userInitiated) { [weak self, options] in
            var lastPercent = -1
            let progress: Reconstruction.Progress = { stage, fraction in
                let percent = Int(fraction * 100)
                guard percent != lastPercent else { return }
                lastPercent = percent
                Task { @MainActor in
                    self?.stage = stage
                    self?.fraction = fraction
                }
            }
            do {
                let (mesh, report) = try Reconstruction.run(recording: recording.url, options: options, progress: progress)
                let files = try Reconstruction.export(mesh, report: report, to: recording.reconstructionFolder)
                await MainActor.run {
                    self?.mesh = mesh
                    self?.report = report
                    self?.files = files
                    self?.stage = nil
                }
            } catch {
                await MainActor.run {
                    self?.errorMessage = "\(error)"
                    self?.stage = nil
                }
            }
        }
    }
}

struct RecordingDetailView: View {
    let recording: RecordingSummary
    @StateObject private var job = ReconstructionJob()

    var body: some View {
        List {
            if let mesh = job.mesh {
                Section {
                    MeshPreview(mesh: mesh)
                        .frame(height: 340)
                        .listRowInsets(EdgeInsets())
                }
            }

            Section {
                if let stage = job.stage {
                    VStack(alignment: .leading) {
                        Text(stage).font(.subheadline)
                        ProgressView(value: job.fraction)
                    }
                } else {
                    Button(job.mesh == nil ? "Reconstruct" : "Reconstruct again") { job.run(recording) }
                }
                if let error = job.errorMessage {
                    Text(error).foregroundStyle(.red).font(.caption)
                }
            } footer: {
                Text("Fuses every depth frame on the GPU into a fine volume, builds a mesh, cleans it up and colors it from the sharpest photos. This can take a minute or two.")
            }

            if let report = job.report {
                Section("Result") {
                    LabeledContent("Triangles", value: report.triangleCount.formatted())
                    LabeledContent("Voxel size", value: String(format: "%.2f mm", report.voxelSizeMM))
                    if let aligned = report.alignedFrameCount {
                        LabeledContent("Frames aligned", value: "\(aligned) of \(report.frameCount)")
                    }
                    LabeledContent("Size", value: report.sizeMM.map { String(format: "%.0f", $0) }.joined(separator: " × ") + " mm")
                    if let e = report.sizeErrorMM {
                        LabeledContent("Size error", value: String(format: "%.1f mm", e))
                    }
                }
            }

            if !job.files.isEmpty {
                ExportSection(name: recording.label, files: job.files)
            }

            Section("Recording") {
                LabeledContent("Recorded", value: recording.createdAt.formatted(date: .abbreviated, time: .shortened))
                LabeledContent("Depth frames", value: "\(recording.frameCount)")
                LabeledContent("Photos", value: "\(recording.photoCount)")
                if let ref = recording.referenceMM {
                    LabeledContent("Reference size", value: ref.map { String(format: "%.0f", $0) }.joined(separator: " × ") + " mm")
                }
                LabeledContent("Folder", value: recording.url.lastPathComponent).font(.caption)
            }
        }
        .navigationTitle(recording.label)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let usdz = job.files.first(where: { $0.pathExtension == "usdz" }) ?? job.files.first {
                ShareLink(item: usdz, preview: SharePreview(recording.label, image: Image(systemName: "cube.transparent")))
            }
        }
        .onAppear { job.loadExisting(recording) }
    }
}
