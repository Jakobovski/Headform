// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "ShapeloomCore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "ShapeloomCore", targets: ["ShapeloomCore"]),
        .executable(name: "shapeloom", targets: ["shapeloom"]),
    ],
    targets: [
        .target(name: "ShapeloomCore"),
        // macOS command-line tool: reconstruct and benchmark recordings on a desktop.
        .executableTarget(name: "shapeloom", dependencies: ["ShapeloomCore"]),
        .testTarget(name: "ShapeloomCoreTests", dependencies: ["ShapeloomCore"]),
    ]
)
