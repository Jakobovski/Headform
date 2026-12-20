import ARKit
import SwiftUI

@main
struct ShapeloomApp: App {
    var body: some Scene {
        WindowGroup {
            RootView()
        }
    }
}

struct RootView: View {
    var body: some View {
        if FaceCaptureRecorder.isSupported {
            LibraryView()
        } else {
            ContentUnavailableView(
                "Face ID camera required",
                systemImage: "faceid",
                description: Text("Shapeloom scans with the front TrueDepth (Face ID) camera, which this device doesn't have.")
            )
        }
    }
}
