// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "HeadformCore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "HeadformCore", targets: ["HeadformCore"]),
        .executable(name: "headform", targets: ["headform"]),
    ],
    targets: [
        .target(name: "HeadformCore"),
        // macOS command-line tool: reconstruct and benchmark recordings on a desktop.
        .executableTarget(name: "headform", dependencies: ["HeadformCore"]),
        .testTarget(name: "HeadformCoreTests", dependencies: ["HeadformCore"]),
    ]
)
