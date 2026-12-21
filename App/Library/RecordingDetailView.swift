import HeadformCore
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
        files = ["model.usdz", "model.glb", "model.ply", "model.obj", "model.stl", "model.mtl", "model_texture.jpg"]
            .map { folder.appendingPathComponent($0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        isLoading = true
        Task.detached(priority: .userInitiated) {
            let mesh = try? MeshImporter.readPLY(folder.appendingPathComponent("model.ply"))
            let scene = mesh.map(MeshPreview.makeScene)
            let report = (try? Data(contentsOf: folder.appendingPathComponent("report.json")))
                .flatMap { try? JSONDecoder().decode(ReconstructionReport.self, from: $0) }
            await MainActor.run {
                self.scene = scene
                self.mesh = mesh
                if self.report == nil { self.report = report }
                self.isLoading = false
            }
        }
    }

    /// Whether the model on screen has a photo texture.
    var isDetailed: Bool { mesh?.texture != nil }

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
        // A 4096 x 4096 photo texture (about 0.2 mm per pixel on a face).
        options.textureSize = 4096
        Task.detached(priority: .userInitiated) { [weak self, options] in
            var lastPercent = -1
            // One fraction for the whole build, moving at an even pace.
            var overall = BuildProgress(detailed: true, wholeHead: BuildTime.isHead(recording))
            let progress: Reconstruction.Progress = { stage, fraction in
                let total = overall.update(stage: stage, fraction: fraction)
                let percent = Int(total * 100)
                guard percent != lastPercent else { return }
                lastPercent = percent
                Task { @MainActor in
                    self?.stage = stage
                    self?.fraction = total
                }
            }
            do {
                let (mesh, report) = try Reconstruction.run(recording: recording.url, options: options, progress: progress)
                progress("Saving", 0)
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

/// Build-time estimates from stage timings measured on the phone
/// (BuildEstimate), scaled by how this phone's own builds compared.
enum BuildTime {
    static func isHead(_ recording: RecordingSummary) -> Bool {
        (recording.captureMode ?? "").lowercased().contains("head")
    }

    /// Learned apart: a whole head spends its time differently from a face.
    private static func key(_ recording: RecordingSummary) -> String {
        isHead(recording) ? "buildTimeCorrection.head2" : "buildTimeCorrection.detailed"
    }

    private static func model(_ recording: RecordingSummary) -> TimeInterval {
        BuildEstimate.seconds(frameCount: recording.frameCount, photoCount: recording.photoCount,
                              detailed: true, wholeHead: isHead(recording))
    }

    static func estimate(for recording: RecordingSummary) -> TimeInterval {
        let correction = UserDefaults.standard.double(forKey: key(recording))
        return model(recording) * (correction > 0 ? correction : 1)
    }

    static func record(seconds: TimeInterval, for recording: RecordingSummary) {
        let predicted = model(recording)
        guard predicted > 0, seconds > 1 else { return }
        // Average with what was learned before; ignore wild outliers.
        let ratio = min(max(seconds / predicted, 0.5), 2)
        let old = UserDefaults.standard.double(forKey: key(recording))
        UserDefaults.standard.set(old > 0 ? (old + ratio) / 2 : ratio, forKey: key(recording))
    }

    static func describe(_ seconds: TimeInterval) -> String { BuildEstimate.describe(seconds) }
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
        // Once there is real progress, lean on it, more as it grows.
        if job.fraction > 0.05, elapsed > 3 {
            let measured = elapsed / job.fraction
            let trust = min(1, job.fraction * 2.5)
            total = trust * measured + (1 - trust) * total
        }
        let left = total - elapsed
        return left < 8 ? "Almost done" : "\(BuildTime.describe(left).capitalizedFirst) left"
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
                    if job.mesh != nil, !job.isDetailed {
                        Text("This model was made by an earlier version, without photo detail. Build again for sharper skin and eyes.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    buildButton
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
                Text("Combines the depth frames into one 3D model, fills small holes and paints it from the sharpest photos. Building again replaces the current model. Keep the app open while it works.")
            }

            if let report = job.report {
                Section("Result") {
                    LabeledContent("Triangles", value: report.triangleCount.formatted())
                    LabeledContent("Voxel size", value: String(format: "%.2f mm", report.voxelSizeMM))
                    if let aligned = report.alignedFrameCount {
                        LabeledContent("Frames used", value: "\(aligned) of \(report.consideredFrameCount ?? report.frameCount)")
                    }
                    if let note = report.alignmentNote {
                        Text(note)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    LabeledContent("Size", value: report.sizeMM.map { String(format: "%.0f", $0) }.joined(separator: " × ") + " mm")
                    if let e = report.sizeErrorMM {
                        LabeledContent("Size error", value: String(format: "%.1f mm", e))
                    }
                    if let eyes = report.eyes, !eyes.applied {
                        Text("Eyes are blended from many photos, so they may look soft: no single clear photo of both eyes could be used.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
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

extension RecordingDetailView {
    private var buildButton: some View {
        Button {
            job.run(recording, keepShoulders: keepShoulders && isFaceOrHead)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Label(job.mesh == nil ? "Build 3D model" : "Build again", systemImage: "cube.fill")
                    .font(.headline)
                Text("Takes \(BuildTime.describe(BuildTime.estimate(for: recording))).")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.85))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
        }
        .buttonStyle(BuildButtonStyle())
        .listRowSeparator(.hidden)
    }
}

private struct BuildButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .foregroundStyle(Color.white)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color.accentColor))
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
