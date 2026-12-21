import ARKit
import RealityKit
import SwiftUI

/// Live camera with ARKit's own scene mesh drawn as a wireframe, so you can
/// see which surfaces LiDAR has already covered while recording.
struct ARCaptureContainer: UIViewRepresentable {
    let recorder: LiDARCaptureRecorder

    func makeUIView(context: Context) -> ARView {
        let view = ARView(frame: .zero, cameraMode: .ar, automaticallyConfigureSession: false)
        let config = ARWorldTrackingConfiguration()
        config.frameSemantics = [.sceneDepth]
        config.planeDetection = [.horizontal]
        if ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) {
            config.sceneReconstruction = .mesh
            view.debugOptions.insert(.showSceneUnderstanding)
        }
        view.renderOptions.insert(.disableMotionBlur)
        view.session.delegate = recorder
        recorder.session = view.session
        view.session.run(config)
        return view
    }

    func updateUIView(_ view: ARView, context: Context) {}

    static func dismantleUIView(_ view: ARView, coordinator: ()) {
        view.session.pause()
    }
}

struct LiDARCaptureView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var recorder = LiDARCaptureRecorder()
    @AppStorage("lastLabel") private var label = ""
    @State private var notes = ""
    @State private var refA = ""
    @State private var refB = ""
    @State private var refC = ""
    @State private var errorMessage: String?
    @State private var saving = false
    @FocusState private var editing: Bool
    @AppStorage("voiceGuidance") private var voiceOn = true
    @StateObject private var voice = VoiceGuide()

    var body: some View {
        ZStack {
            ARCaptureContainer(recorder: recorder)
                .ignoresSafeArea()
                .onTapGesture { editing = false }

            Image(systemName: "plus")
                .font(.system(size: 28, weight: .thin))
                .foregroundStyle(.white)
                .shadow(radius: 2)

            VStack(spacing: 12) {
                topBar
                Spacer()
                Text(recorder.guidance)
                    .font(.headline)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Color.black.opacity(0.35), in: Capsule())
                if !recorder.isRecording && !saving { setupCard }
                bottomBar
            }
            .padding()
        }
        .onChange(of: recorder.guidance) { _, text in
            if voiceOn { voice.say(text) }
        }
        .alert("Can't record", isPresented: .constant(errorMessage != nil)) {
            Button("OK") { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private var topBar: some View {
        HStack {
            Button {
                Task {
                    _ = await recorder.stop()
                    dismiss()
                }
            } label: {
                Image(systemName: "xmark").padding(10).background(.ultraThinMaterial, in: Circle())
            }
            .disabled(saving)
            Spacer()
            Button {
                voiceOn.toggle()
                if !voiceOn { voice.stop() }
            } label: {
                Image(systemName: voiceOn ? "speaker.wave.2.fill" : "speaker.slash.fill")
                    .padding(10).background(.ultraThinMaterial, in: Circle())
            }
            if let d = recorder.centerDistance {
                Text(Distance.label(d)).font(.callout.monospacedDigit())
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())
            }
        }
    }

    private var setupCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Object name (for the dataset)", text: $label)
                .textFieldStyle(.roundedBorder)
                .focused($editing)
            HStack {
                Text("Size mm").font(.caption).foregroundStyle(.secondary)
                TextField("L", text: $refA).keyboardType(.decimalPad)
                TextField("W", text: $refB).keyboardType(.decimalPad)
                TextField("H", text: $refC).keyboardType(.decimalPad)
            }
            .textFieldStyle(.roundedBorder)
            .focused($editing)
            TextField("Notes (optional)", text: $notes)
                .textFieldStyle(.roundedBorder)
                .focused($editing)
            Text("Aim the crosshair at the object, tap record, then walk very slowly all the way around it, high and low. This uses the rear camera, so you can watch the screen. Keep it about 30 cm to 1.5 m (1 to 5 ft) away. Best for things bigger than a shoe.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding()
        .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 16))
        .environment(\.colorScheme, .dark)
    }

    private var bottomBar: some View {
        HStack {
            VStack(alignment: .leading) {
                if recorder.isRecording || saving {
                    Text(String(format: "%d:%02d", Int(recorder.elapsed) / 60, Int(recorder.elapsed) % 60))
                        .font(.title3.monospacedDigit().bold())
                    Text("\(recorder.depthFrameCount) depth · \(recorder.photoCount) photos")
                        .font(.caption.monospacedDigit())
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button(action: toggleRecording) {
                ZStack {
                    Circle().stroke(.white, lineWidth: 4).frame(width: 76, height: 76)
                    if recorder.isRecording {
                        RoundedRectangle(cornerRadius: 6).fill(.red).frame(width: 30, height: 30)
                    } else {
                        Circle().fill(.red).frame(width: 62, height: 62)
                    }
                }
            }
            .disabled(saving)

            Group {
                if saving { ProgressView().tint(.white) } else { Color.clear }
            }
            .frame(maxWidth: .infinity)
        }
        .padding(.vertical, 8)
        .padding(.horizontal)
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.6), radius: 2)
    }

    private func toggleRecording() {
        editing = false
        if recorder.isRecording {
            saving = true
            Task {
                _ = await recorder.stop()
                saving = false
                dismiss()
            }
        } else {
            let dims = [refA, refB, refC].compactMap { Float($0.replacingOccurrences(of: ",", with: ".")) }
            do {
                try recorder.start(label: label.trimmingCharacters(in: .whitespaces),
                                   notes: notes.isEmpty ? nil : notes,
                                   referenceMM: dims.count == 3 ? dims : nil)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
