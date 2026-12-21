import XCTest
import simd
@testable import ShapeloomCore

final class LensDistortionTests: XCTestCase {
    func testZeroTableIsIdentity() {
        let lens = LensDistortion(lookupTable: [0, 0, 0], center: [320, 240], referenceSize: [640, 480])
        let frame = DepthFrame(width: 4, height: 3, depth: (0..<12).map(Float.init), confidence: [UInt8](repeating: 2, count: 12))
        XCTAssertEqual(lens.rectify(frame).depth, frame.depth)
    }

    func testMagnificationMovesPointsOutward() {
        // 10% magnification everywhere, center scaled to the frame size.
        let lens = LensDistortion(lookupTable: [0.1, 0.1], center: [64, 48], referenceSize: [128, 96])
        let p = lens.distortedPoint(SIMD2(42, 24), size: SIMD2(64, 48))
        XCTAssertEqual(p.x, 32 + 10 * 1.1, accuracy: 1e-4)
        XCTAssertEqual(p.y, 24, accuracy: 1e-4)
    }

    func testManifestWithoutDistortionStillDecodes() throws {
        let m = CaptureManifest(createdAt: Date(), deviceModel: "x", imageWidth: 1, imageHeight: 1,
                                depthWidth: 1, depthHeight: 1, focusPoint: .zero, groundHeight: nil)
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        XCTAssertNil(try dec.decode(CaptureManifest.self, from: enc.encode(m)).lensDistortion)
    }
}
