import XCTest
@testable import HeadformCore

final class LegacyRecordingTests: XCTestCase {
    /// Recordings from the retired small-object mode must still open.
    func testObjectModeManifestStillLoads() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let manifest = CaptureManifest(createdAt: Date(), captureMode: "object", label: "mug",
                                       deviceModel: "iPhone", imageWidth: 1920, imageHeight: 1440,
                                       depthWidth: 640, depthHeight: 480, focusPoint: SIMD3(0, 0, 0), groundHeight: -0.05)
        try manifest.save(to: folder)
        let loaded = try CaptureManifest.load(from: folder)
        XCTAssertEqual(loaded.captureMode, "object")
        XCTAssertEqual(loaded.groundHeight, -0.05)

        var options = ReconstructionOptions()
        options.applyLegacyObjectPreset()
        XCTAssertTrue(options.removeGround)
        XCTAssertEqual(options.refinePoses, true)
    }
}
