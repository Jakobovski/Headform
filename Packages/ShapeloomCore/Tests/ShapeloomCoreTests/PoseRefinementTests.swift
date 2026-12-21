import XCTest
import simd
@testable import ShapeloomCore

final class PoseRefinementTests: XCTestCase {
    /// Depth image of a bumpy sphere (so rotation about its center is observable)
    /// seen from `cameraToWorld`, ARKit camera conventions.
    private func renderDepth(_ cameraToWorld: simd_float4x4, k: SIMD4<Float>, width: Int = 160, height: Int = 120) -> DepthFrame {
        var depth = [Float](repeating: 0, count: width * height)
        let origin = SIMD3(cameraToWorld.columns.3.x, cameraToWorld.columns.3.y, cameraToWorld.columns.3.z)
        let r = simd_float3x3(SIMD3(cameraToWorld.columns.0.x, cameraToWorld.columns.0.y, cameraToWorld.columns.0.z),
                              SIMD3(cameraToWorld.columns.1.x, cameraToWorld.columns.1.y, cameraToWorld.columns.1.z),
                              SIMD3(cameraToWorld.columns.2.x, cameraToWorld.columns.2.y, cameraToWorld.columns.2.z))
        func radius(_ d: SIMD3<Float>) -> Float { 0.09 + 0.006 * sin(9 * d.x) * cos(7 * d.y) + 0.004 * sin(11 * d.z) }
        for v in 0..<height {
            for u in 0..<width {
                let dirCam = normalize(SIMD3((Float(u) - k.z) / k.x, -(Float(v) - k.w) / k.y, -1))
                let dir = r * dirCam
                // March to the implicit surface |p| = radius(p/|p|).
                var t: Float = 0.1
                var hit: Float = 0
                while t < 0.6 {
                    let p = origin + dir * t
                    let len = length(p)
                    if len < radius(p / len) { hit = t; break }
                    t += 0.0008
                }
                if hit > 0 { depth[v * width + u] = -(dirCam * hit).z }
            }
        }
        return DepthFrame(width: width, height: height, depth: depth, confidence: [UInt8](repeating: 2, count: width * height))
    }

    private func lookAtOrigin(from eye: SIMD3<Float>) -> simd_float4x4 {
        let back = normalize(eye)                // camera looks down -z
        let right = normalize(cross(SIMD3<Float>(0, 1, 0), back))
        let up = cross(back, right)
        return simd_float4x4(columns: (SIMD4(right, 0), SIMD4(up, 0), SIMD4(back, 0), SIMD4(eye, 1)))
    }

    func testRecoversPerturbedPose() {
        let k = SIMD4<Float>(130, 130, 80, 60)
        let truth = (0..<6).map { i -> simd_float4x4 in
            let a = Float(i) * 0.08
            return lookAtOrigin(from: SIMD3(0.3 * sin(a), 0.02 * Float(i), 0.3 * cos(a)))
        }
        let depths = truth.map { renderDepth($0, k: k) }
        // Recorded poses: the first is right, later ones drift by up to 1.5 cm.
        var recorded = truth
        for i in 1..<recorded.count {
            recorded[i].columns.3 += SIMD4(0.003 * Float(i), -0.002 * Float(i), 0.001 * Float(i), 0)
        }
        var settings = PoseRefinement.Settings()
        settings.minInliers = 300
        settings.pixelStride = 1
        let result = PoseRefinement.refine(initialPoses: recorded, settings: settings) { (depths[$0], k) }
        XCTAssertEqual(result.acceptedCount, truth.count)
        for i in 0..<truth.count {
            let err = length(result.poses[i].columns.3 - truth[i].columns.3)
            XCTAssertLessThan(err, 0.003, "frame \(i) off by \(err * 1000) mm")
        }
    }

    func testCholeskySolve() {
        // A = M^T M for a well-conditioned M; check A x = b.
        let a: [Double] = [4, 1, 0, 0, 0, 0, 1, 3, 0, 0, 0, 0, 0, 0, 2, 0, 0, 0,
                           0, 0, 0, 5, 1, 0, 0, 0, 0, 1, 2, 0, 0, 0, 0, 0, 0, 1]
        let b: [Double] = [1, 2, 3, 4, 5, 6]
        let x = PoseRefinement.solve6(a, b)!
        for row in 0..<6 {
            let ax = (0..<6).reduce(0.0) { $0 + a[row * 6 + $1] * x[$1] }
            XCTAssertEqual(ax, b[row], accuracy: 1e-9)
        }
    }
}
