import SwiftUI

struct LibraryView: View {
    @State private var recordings: [RecordingSummary] = []
    @State private var choosing = false
    @State private var scan: ScanChoice?
    @State private var feedback = false
    @State private var path: [RecordingSummary] = []
    /// Recordings that have a 3D model, refreshed whenever the list shows.
    @State private var built: Set<URL> = []

    var body: some View {
        NavigationStack(path: $path) {
            List {
                ForEach(recordings) { recording in
                    NavigationLink(value: recording) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(recording.label).font(.headline)
                            }
                            Label(built.contains(recording.url) ? "3D model ready" : "Not built yet",
                                  systemImage: built.contains(recording.url) ? "cube.fill" : "hourglass")
                                .font(.caption)
                                .foregroundStyle(built.contains(recording.url) ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                            Text("\(recording.createdAt.formatted(date: .abbreviated, time: .shortened)) · \(recording.photoCount) photos · \(recording.frameCount) depth frames")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .onDelete { offsets in
                    let doomed = offsets.map { recordings[$0] }
                    recordings.remove(atOffsets: offsets)
                    doomed.forEach(RecordingStore.delete)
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
            .fullScreenCover(item: $scan, onDismiss: openNewRecording) { choice in
                switch choice {
                case .face: CaptureView(mode: .face)
                case .fullHead: CaptureView(mode: .fullHead)
                case .smallObject: CaptureView(mode: .object)
                case .largeObject: LiDARCaptureView()
                }
            }
            .onAppear { reload() }
            .onChange(of: path) { reload() }
            .refreshable { reload() }
        }
    }

    /// After a scan, go straight to the new recording so it can be built.
    private func openNewRecording() {
        let known = Set(recordings.map(\.url))
        reload { list in
            if let new = list.first(where: { !known.contains($0.url) }) { path = [new] }
        }
    }

    /// Reading every manifest takes a moment, so it happens off the main thread.
    private func reload(then done: (([RecordingSummary]) -> Void)? = nil) {
        Task {
            let (list, ready) = await Task.detached(priority: .userInitiated) {
                let list = RecordingStore.list()
                return (list, Set(list.filter(\.hasReconstruction).map(\.url)))
            }.value
            recordings = list
            built = ready
            done?(list)
        }
    }
}
