import ARKit
import SwiftUI

/// What the user wants to scan; picks the guidance. Everything uses the
/// front TrueDepth camera. The small-object recorder still exists
/// (CaptureView(mode: .object)) but is not offered: the app is for faces.
enum ScanChoice: String, Identifiable, CaseIterable {
    case face, fullHead
    var id: String { rawValue }

    var title: String {
        switch self {
        case .face: return "My face"
        case .fullHead: return "My whole head"
        }
    }

    var detail: String {
        switch self {
        case .face: return "Hold the phone still and turn your head. The most detailed option."
        case .fullHead: return "Best with a helper: you sit still while someone else holds the phone, screen facing you, and walks slowly all the way around your head."
        }
    }

    var symbol: String {
        switch self {
        case .face: return "face.smiling"
        case .fullHead: return "person.crop.circle"
        }
    }

    var isAvailable: Bool {
        switch self {
        case .face: return FaceCaptureRecorder.isSupported
        case .fullHead: return FaceCaptureRecorder.supportsFullHead
        }
    }
}

struct ScanChooser: View {
    let onPick: (ScanChoice) -> Void

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(ScanChoice.allCases.filter(\.isAvailable)) { choice in
                        Button {
                            onPick(choice)
                        } label: {
                            HStack(alignment: .top, spacing: 14) {
                                Image(systemName: choice.symbol)
                                    .font(.title2)
                                    .foregroundStyle(.tint)
                                    .frame(width: 36)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(choice.title).font(.headline).foregroundStyle(.primary)
                                    Text(choice.detail).font(.subheadline).foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 6)
                        }
                    }
                } footer: {
                    Text("Both use the front camera, about 30 cm (12 in) from your face. Move very slowly.")
                }
            }
            .navigationTitle("What are you scanning?")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium, .large])
    }
}
