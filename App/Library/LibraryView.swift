import SwiftUI

struct LibraryView: View {
    @State private var recordings: [RecordingSummary] = []
    @State private var choosing = false
    @State private var scan: ScanChoice?
    @State private var feedback = false

    var body: some View {
        NavigationStack {
            List {
                ForEach(recordings) { recording in
                    NavigationLink(value: recording) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(recording.label).font(.headline)
                                if recording.hasReconstruction {
                                    Image(systemName: "cube.fill").foregroundStyle(.tint).font(.caption)
                                }
                            }
                            Text("\(recording.createdAt.formatted(date: .abbreviated, time: .shortened)) · \(recording.photoCount) photos · \(recording.frameCount) depth frames")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .onDelete { offsets in
                    offsets.map { recordings[$0] }.forEach(RecordingStore.delete)
                    reload()
                }
            }
            .overlay {
                if recordings.isEmpty {
                    ContentUnavailableView("No recordings yet", systemImage: "cube.transparent",
                                           description: Text("Scan a face, a whole head or an object, then reconstruct it here or on your Mac."))
                }
            }
            .navigationTitle("Shapeloom")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        feedback = true
                    } label: {
                        Label("Send feedback", systemImage: "envelope")
                    }
                }
            }
            .sheet(isPresented: $feedback) { FeedbackView() }
            .navigationDestination(for: RecordingSummary.self) { RecordingDetailView(recording: $0) }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 8) {
                    Button {
                        choosing = true
                    } label: {
                        Label("New scan", systemImage: "viewfinder")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    Text("Recordings are in Files › On My iPhone › Shapeloom, and in Finder when the phone is plugged into a Mac.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding()
                .background(.bar)
            }
            .sheet(isPresented: $choosing) {
                ScanChooser { choice in
                    choosing = false
                    // Let the sheet finish closing before the camera opens.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { scan = choice }
                }
            }
            .fullScreenCover(item: $scan, onDismiss: reload) { choice in
                switch choice {
                case .face: CaptureView(mode: .face)
                case .fullHead: CaptureView(mode: .fullHead)
                case .smallObject: CaptureView(mode: .object)
                case .largeObject: LiDARCaptureView()
                }
            }
            .onAppear(perform: reload)
            .refreshable { reload() }
        }
    }

    private func reload() {
        recordings = RecordingStore.list()
    }
}
