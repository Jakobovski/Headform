import SwiftUI

struct LibraryView: View {
    @State private var recordings: [RecordingSummary] = []
    @State private var capturing = false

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
                                           description: Text("Scan your face with the front camera, then reconstruct it here or on your Mac."))
                }
            }
            .navigationTitle("Shapeloom")
            .navigationDestination(for: RecordingSummary.self) { RecordingDetailView(recording: $0) }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 8) {
                    Button {
                        capturing = true
                    } label: {
                        Label("New face scan", systemImage: "faceid")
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
            .fullScreenCover(isPresented: $capturing, onDismiss: reload) { CaptureView() }
            .onAppear(perform: reload)
            .refreshable { reload() }
        }
    }

    private func reload() {
        recordings = RecordingStore.list()
    }
}
