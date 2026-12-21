import ShapeloomCore
import SceneKit
import SwiftUI
import UIKit

@MainActor
final class ReconstructionJob: ObservableObject {
    @Published var mesh: ScanMesh?
    /// Built off the main thread so opening a recording stays responsive.
    @Published var scene: SCNScene?
    @Published var isLoading = false
    @Published var files: [URL] = []
    @Published var report: ReconstructionReport?
    @Published var stage: String?
    @Published var fraction: Double = 0
    @Published var errorMessage: String?
    @Published var startedAt: Date?
    var isRunning: Bool { stage != nil }

    func loadExisting(_ recording: RecordingSummary) {
        let folder = recording.reconstructionFolder
        guard recording.hasReconstruction, mesh == nil else { return }
        files = ["model.usdz", "model.glb", "model.ply", "model.obj", "model.stl"]
            .map { folder.appendingPathComponent($0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        isLoading = true
        Task.detached(priority: .userInitiated) {
            let mesh = try? MeshImporter.readPLY(folder.appendingPathComponent("model.ply"))
            let scene = mesh.map(MeshPreview.makeScene)
            await MainActor.run {
                self.scene = scene
                self.mesh = mesh
                self.isLoading = false
            }
        }
    }

    func run(_ recording: RecordingSummary, keepShoulders: Bool = false) {
        guard !isRunning else { return }
        stage = "Starting"
        startedAt = Date()
        let started = Date()
        UIApplication.shared.isIdleTimerDisabled = true
        fraction = 0
        errorMessage = nil
        var options = ReconstructionOptions()
        options.keepShoulders = keepShoulders
        // Full detail, same as the Mac: faces fuse at 0.8 mm (about 390 MB of GPU memory).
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
                BuildTime.record(seconds: Date().timeIntervalSince(started), for: recording)
                let scene = MeshPreview.makeScene(mesh)
                await MainActor.run {
                    UIApplication.shared.isIdleTimerDisabled = false
                    self?.scene = scene
                    self?.mesh = mesh
                    self?.report = report
                    self?.files = files
                    self?.stage = nil
                }
            } catch {
                await MainActor.run {
                    UIApplication.shared.isIdleTimerDisabled = false
                    self?.errorMessage = "\(error)"
                    self?.stage = nil
                }
            }
        }
    }
}

/// Rough build-time estimates, corrected by how long builds really took on
/// this phone.
enum BuildTime {
    private static func isHead(_ recording: RecordingSummary) -> Bool {
        (recording.captureMode ?? "").lowercased().contains("head")
    }

    private static func key(_ recording: RecordingSummary) -> String {
        "buildSecondsPerFrame." + (isHead(recording) ? "head" : "other")
    }

    static func estimate(for recording: RecordingSummary) -> TimeInterval {
        let measured = UserDefaults.standard.double(forKey: key(recording))
        let perFrame = measured > 0 ? measured : (isHead(recording) ? 0.4 : 0.2)
        return 15 + perFrame * Double(recording.frameCount)
    }

    static func record(seconds: TimeInterval, for recording: RecordingSummary) {
        guard recording.frameCount > 0 else { return }
        UserDefaults.standard.set(max(seconds - 15, 1) / Double(recording.frameCount), forKey: key(recording))
    }

    static func describe(_ seconds: TimeInterval) -> String {
        if seconds < 50 { return "less than a minute" }
        let minutes = Int((seconds / 60).rounded())
        return minutes <= 1 ? "about a minute" : "about \(minutes) minutes"
    }
}

private struct FullScreenModel: View {
    let mesh: ScanMesh
    var scene: SCNScene?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        MeshPreview(mesh: mesh, scene: scene)
            .ignoresSafeArea()
            .overlay(alignment: .topTrailing) {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title)
                        .symbolRenderingMode(.hierarchical)
                }
                .accessibilityLabel("Close")
                .padding()
            }
    }
}

struct RecordingDetailView: View {
    let recording: RecordingSummary

    private func remainingText(at date: Date) -> String {
        guard let started = job.startedAt else { return "" }
        let elapsed = date.timeIntervalSince(started)
        var total = BuildTime.estimate(for: recording)
        // Once there is real progress, trust it more than the guess.
        if job.fraction > 0.15, elapsed > 5 { total = elapsed / job.fraction }
        let left = total - elapsed
        return left < 10 ? "Almost done" : "\(BuildTime.describe(left).capitalizedFirst) left"
    }
    @StateObject private var job = ReconstructionJob()
    @State private var fullScreen = false
    @AppStorage("keepShoulders") private var keepShoulders = false
    @State private var name: String?
    @State private var renaming = false
    @State private var draftName = ""

    private var title: String { name ?? recording.label }
    private var isFaceOrHead: Bool {
        let mode = (recording.captureMode ?? "face").lowercased()
        return mode == "face" || mode == "head"
    }

    var body: some View {
        List {
            if job.isLoading, job.mesh == nil {
                Section {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("Loading 3D model").font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 340)
                }
            }
            if let mesh = job.mesh {
                Section {
                    MeshPreview(mesh: mesh, scene: job.scene)
                        .frame(height: 340)
                        .listRowInsets(EdgeInsets())
                        .overlay(alignment: .bottomTrailing) {
                            Button {
                                fullScreen = true
                            } label: {
                                Image(systemName: "arrow.up.left.and.arrow.down.right")
                                    .padding(10)
                                    .background(.thinMaterial, in: Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("View full screen")
                            .padding(10)
                        }
                }
            }

            Section {
                if let stage = job.stage {
                    VStack(alignment: .leading) {
                        Text(stage).font(.subheadline)
                        ProgressView(value: job.fraction)
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            Text(remainingText(at: context.date))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                } else {
                    Button(job.mesh == nil ? "Build 3D model" : "Build again") { job.run(recording, keepShoulders: keepShoulders && isFaceOrHead) }
                    Text("Takes \(BuildTime.describe(BuildTime.estimate(for: recording))) on this phone.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if isFaceOrHead, !job.isRunning {
                    Toggle(isOn: $keepShoulders) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Keep shoulders")
                            Text("Off: head and neck only, finest detail. On: includes shoulders and chest, slightly less fine. Works best with a whole head scan.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                if let error = job.errorMessage {
                    Text(error).foregroundStyle(.red).font(.caption)
                }
            } footer: {
                Text("Fuses every depth frame on the GPU into a fine volume, builds a mesh, cleans it up and colors it from the sharpest photos. Keep the app open while it works.")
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
                ExportSection(name: title, files: job.files)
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
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Button {
                draftName = title
                renaming = true
            } label: {
                Label("Rename", systemImage: "pencil")
            }
            if let usdz = job.files.first(where: { $0.pathExtension == "usdz" }) ?? job.files.first {
                ShareLink(item: usdz, preview: SharePreview(title, image: Image(systemName: "cube.transparent")))
            }
        }
        .onAppear { job.loadExisting(recording) }
        .alert("Rename scan", isPresented: $renaming) {
            TextField("Name", text: $draftName)
            Button("Save") {
                let new = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !new.isEmpty else { return }
                name = new
                RecordingStore.rename(recording, to: new)
            }
            Button("Cancel", role: .cancel) {}
        }
        .fullScreenCover(isPresented: $fullScreen) {
            if let mesh = job.mesh { FullScreenModel(mesh: mesh, scene: job.scene) }
        }
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
