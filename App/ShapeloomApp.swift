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
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            LibraryView()
        } else {
            ContentUnavailableView(
                "LiDAR required",
                systemImage: "camera.metering.unknown",
                description: Text("Shapeloom needs an iPhone or iPad with a LiDAR scanner (iPhone 12 Pro or a newer Pro model).")
            )
        }
    }
}
