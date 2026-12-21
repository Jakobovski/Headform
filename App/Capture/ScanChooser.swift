import ARKit
import SwiftUI

/// What the user wants to scan; picks the camera and the guidance.
enum ScanChoice: String, Identifiable, CaseIterable {
    case face, fullHead, smallObject, largeObject
    var id: String { rawValue }

    var title: String {
        switch self {
        case .face: return "My face"
        case .fullHead: return "My whole head"
        case .smallObject: return "A small object, up close"
        case .largeObject: return "A bigger object"
        }
    }

    var detail: String {
        switch self {
        case .face: return "Uses the front camera. Hold the phone still and turn your head. The most detailed option."
        case .fullHead: return "Uses the front camera. Keep your head still and move the phone all the way around it, including behind."
        case .smallObject: return "Uses the front camera (the selfie side), 25 to 30 cm (10 to 12 in) away. For things up to about shoe size: toys, tools, glasses, a mug."
        case .largeObject: return "Uses the rear camera (LiDAR), 30 cm to 1.5 m (1 to 5 ft) away. For bigger things: a chair, a backpack, a bike helmet."
        }
    }

    var symbol: String {
        switch self {
        case .face: return "face.smiling"
        case .fullHead: return "person.crop.circle"
        case .smallObject: return "cube"
        case .largeObject: return "chair.lounge"
        }
    }

    var isAvailable: Bool {
        switch self {
        case .face: return FaceCaptureRecorder.isSupported
        case .fullHead, .smallObject: return FaceCaptureRecorder.supportsFullHead
        case .largeObject: return ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth)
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
                    Text("Small objects are scanned with the front camera, up close, because it sees fine detail. Large objects need the rear camera, which reaches farther. If it fits in your hands, choose small.")
                }
            }
            .navigationTitle("What are you scanning?")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium, .large])
    }
}
