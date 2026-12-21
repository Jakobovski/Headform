#if canImport(Vision)
import Vision
import XCTest
@testable import HeadformCore

final class EyeDetectorTests: XCTestCase {
    private let image = RGBAImage(width: 64, height: 48, pixels: [UInt8](repeating: 128, count: 64 * 48 * 4))
    private struct NoContext: LocalizedError { var errorDescription: String? { "Could not create inference context" } }

    /// The Neural Engine refusing once must not lose the eyes: run on the CPU from then on.
    func testFallsBackToCPUAndStaysThere() {
        var calls: [Bool] = []
        let d = FaceRegions.EyeDetector { _, cpu in
            calls.append(cpu)
            if !cpu { throw NoContext() }
            return []
        }
        for i in 0..<3 { XCTAssertNil(d.observe(image, frameIndex: i, scale: 1)) }
        XCTAssertEqual(calls, [false, true, true, true])
        XCTAssertTrue(d.usedCPU)
        XCTAssertEqual(d.failures, 0)
        let r = EyeReport(d, regions: [])
        XCTAssertFalse(r.applied)
        XCTAssertEqual(r.reason, "no eyes found in 3 photos")
    }

    func testReportSaysWhenDetectionFailed() {
        let d = FaceRegions.EyeDetector { _, _ in throw NoContext() }
        for i in 0..<4 { _ = d.observe(image, frameIndex: i, scale: 1) }
        let r = EyeReport(d, regions: [])
        XCTAssertEqual(r.detectionFailures, 4)
        XCTAssertTrue(r.reason?.contains("Could not create inference context") ?? false)
    }

    /// Vision itself must run here, on macOS, a phone or the Simulator.
    func testVisionRunsOnThisPlatform() {
        let d = FaceRegions.EyeDetector()
        XCTAssertNil(d.observe(image, frameIndex: 0, scale: 1))
        XCTAssertEqual(d.failures, 0, d.lastError ?? "")
    }

    /// Real photos, when a recording is at hand (they are never committed):
    /// HEADFORM_TEST_RECORDING=/path/to/recording (xcodebuild: TEST_RUNNER_ prefix).
    func testFindsEyesInRecording() throws {
        guard let path = ProcessInfo.processInfo.environment["HEADFORM_TEST_RECORDING"] else { throw XCTSkip("no recording") }
        let folder = URL(fileURLWithPath: path)
        let photos = try CaptureManifest.load(from: folder).frames.compactMap(\.imageFile)
        let d = FaceRegions.EyeDetector()
        for (i, f) in photos.enumerated() where i % 4 == 0 {
            guard let image = RGBAImage.load(folder.appendingPathComponent(f), maxDimension: 1440) else { continue }
            _ = d.observe(image, frameIndex: i, scale: 1)
        }
        print("eyes in \(d.photosWithEyes) of \(d.photosChecked), CPU \(d.usedCPU), failures \(d.failures)")
        XCTAssertGreaterThan(d.photosWithEyes * 2, d.photosChecked)
    }
}
#endif
