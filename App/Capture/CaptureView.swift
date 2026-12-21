import ARKit
import RealityKit
import SwiftUI

/// Front-camera preview driven by face tracking.
struct FaceCaptureContainer: UIViewRepresentable {
    let recorder: FaceCaptureRecorder

    func makeUIView(context: Context) -> ARView {
        let view = ARView(frame: .zero, cameraMode: .ar, automaticallyConfigureSession: false)
        view.renderOptions.insert(.disableMotionBlur)
        view.session.delegate = recorder
        recorder.session = view.session
        view.session.run(FaceCaptureRecorder.makeConfiguration(for: recorder.mode))
        return view
    }

    func updateUIView(_ view: ARView, context: Context) {}

    static func dismantleUIView(_ view: ARView, coordinator: ()) {
        view.session.pause()
    }
}

struct CaptureView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var recorder: FaceCaptureRecorder

    init(mode: FaceCaptureRecorder.ScanMode) {
        let recorder = FaceCaptureRecorder()
        recorder.mode = mode
        _recorder = StateObject(wrappedValue: recorder)
    }
    @AppStorage("lastLabel") private var label = ""
    @State private var notes = ""
    @State private var errorMessage: String?
    @State private var saving = false
    @State private var showHelp = false
    @FocusState private var editing: Bool
    @AppStorage("voiceGuidance") private var voiceOn = true
    @StateObject private var voice = VoiceGuide()

    var body: some View {
        ZStack {
            FaceCaptureContainer(recorder: recorder)
                .ignoresSafeArea()
                .onTapGesture { editing = false }

            VStack(spacing: 12) {
                topBar
                Spacer()
                if recorder.isRecording { coverageGuide }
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
            Text(statusText)
                .font(.callout.monospacedDigit())
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(.ultraThinMaterial, in: Capsule())
        }
    }

    private var statusText: String {
        if recorder.mode == .object { return "10–12 in · 25–30 cm" }
        guard recorder.faceVisible, let d = recorder.distance else { return recorder.isRecording ? "Recording" : "No face" }
        return Distance.label(d)
    }

    private var coverageGuide: some View {
        let c = recorder.coverage
        // Kept light and small: the camera view must stay visible while recording.
        return VStack(spacing: 6) {
            Text(recorder.guidance)
                .font(.headline)
                .multilineTextAlignment(.center)
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.8), radius: 3)
            HStack(spacing: 10) {
                if recorder.mode == .object {
                    ForEach(FaceCaptureRecorder.Coverage.objectRegions, id: \.self) { r in
                        Circle().fill(Color.green.opacity(0.25 + 0.75 * Double(c.progress(r))))
                            .overlay(Circle().stroke(.white.opacity(0.6)))
                            .frame(width: 12, height: 12)
                    }
                    coverageItem("arrow.down.to.line", c.progress("top", needed: 1))
                } else if recorder.mode == .face {
                    coverageItem("arrow.left", c.progress("left"))
                    coverageItem("arrow.right", c.progress("right"))
                    coverageItem("arrow.up", c.progress("up"))
                    coverageItem("arrow.down", c.progress("down"))
                } else {
                    ForEach(FaceCaptureRecorder.Coverage.Side.allCases, id: \.self) { side in
                        coverageItem(Self.symbol(for: side), c.progress(side.rawValue))
                    }
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(.black.opacity(0.25), in: Capsule())
        }
    }

    private static func symbol(for side: FaceCaptureRecorder.Coverage.Side) -> String {
        switch side {
        case .front: return "face.smiling"
        case .left: return "arrow.turn.up.left"
        case .back: return "arrow.uturn.down"
        case .right: return "arrow.turn.up.right"
        case .top: return "arrow.up.to.line"
        }
    }

    private func coverageItem(_ symbol: String, _ fraction: Float) -> some View {
        let done = fraction >= 1
        return ZStack {
            Circle().stroke(.white.opacity(0.35), lineWidth: 3)
            Circle().trim(from: 0, to: CGFloat(min(max(fraction, 0), 1)))
                .stroke(done ? Color.green : Color.accentColor, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Image(systemName: done ? "checkmark" : symbol).font(.caption.bold()).foregroundStyle(.white)
        }
        .frame(width: 32, height: 32)
    }

    private var setupCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(recorder.guidance)
                .font(.subheadline.weight(.semibold))
            HStack {
                TextField("Name (optional)", text: $label)
                    .textFieldStyle(.roundedBorder)
                    .focused($editing)
                Button {
                    withAnimation { showHelp.toggle() }
                } label: {
                    Image(systemName: showHelp ? "questionmark.circle.fill" : "questionmark.circle")
                        .font(.title3)
                }
                .accessibilityLabel(showHelp ? "Hide how to scan" : "How to scan")
            }
            if showHelp {
                Text(helpText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("Notes (optional)", text: $notes)
                    .textFieldStyle(.roundedBorder)
                    .focused($editing)
                if voiceOn && !voice.hasHighQualityVoice {
                    Text("For a more natural voice, download a free Premium voice in Settings › Accessibility › Spoken Content › Voices › English.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: 420)
        // See-through, so the camera view stays visible behind it.
        .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 16))
        .environment(\.colorScheme, .dark)
    }

    private var helpText: String {
        switch recorder.mode {
        case .object:
            return "Put the object on a table with some space around it. Small objects use the front camera, so hold the phone with the screen facing the object, 25 to 30 cm (10 to 12 in) away. Before you start, check that the whole object is visible on the screen, and keep it on the screen the whole time. Tap record, then very slowly circle all the way around it twice and finish by looking down from above. You won't see the screen, so listen for the voice."
        case .face:
            return "Stay close: hold the phone 25 to 40 cm (10 to 16 in) from your face, in even light. Tap record, then very slowly turn your head left, right, up and down, then do it all once more, while keeping the phone still. Headform tells you out loud what to do next."
        case .fullHead:
            return "This works best with a helper. Sit down and keep your head still. Have someone else hold the phone with the screen facing you, about 30 cm (1 ft) away, starting in front of your face. They tap record, then walk very slowly all the way around you: past one ear, behind your head, past the other ear, then above. Twice around. If you are alone, you can move the phone around your own head, but it is harder to keep steady. Listen for the voice."
        }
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
                    Circle().stroke(.white, lineWidth: 3).frame(width: 64, height: 64)
                    if recorder.isRecording {
                        RoundedRectangle(cornerRadius: 5).fill(.red).frame(width: 26, height: 26)
                    } else {
                        Circle().fill(.red).frame(width: 52, height: 52)
                    }
                }
            }
            // Object mode: always tappable; start() explains if nothing is in range.
            .disabled(saving || (!recorder.isRecording && recorder.mode != .object && !recorder.faceVisible))
            .opacity(!recorder.isRecording && recorder.mode != .object && !recorder.faceVisible ? 0.6 : 1)

            Group {
                if saving { ProgressView().tint(.white) } else { Color.clear }
            }
            .frame(maxWidth: .infinity)
        }
        .padding(.vertical, 6)
        .padding(.horizontal)
        // No frosted panel while recording: keep the camera view clear.
        // No panel behind the controls: only the button sits over the camera.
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
            do {
                let name = label.trimmingCharacters(in: .whitespaces)
                try recorder.start(label: name.isEmpty ? recorder.mode.title : name,
                                   notes: notes.isEmpty ? nil : notes, referenceMM: nil)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
