import XCTest
import simd
@testable import HeadformCore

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
                let dirCam = normalize(SIMD3((Float(u) + 0.5 - k.z) / k.x, -(Float(v) + 0.5 - k.w) / k.y, -1))
                let dir = r * dirCam
                // March to the implicit surface |p| = radius(p/|p|).
                var t: Float = 0.1
                var hit: Float = 0
                while t < 0.6 {
                    let p = origin + dir * t
                    let len = length(p)
                    if len < radius(p / len) {
                        // Bisect back to the surface so depth isn't quantized to the step.
                        var a = t - 0.0008, b = t
                        for _ in 0..<12 {
                            let m = (a + b) / 2, q = origin + dir * m, l = length(q)
                            if l < radius(q / l) { b = m } else { a = m }
                        }
                        hit = b; break
                    }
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

    #if canImport(Metal)
    func testGlobalRefinementPullsOutliersOntoTheModel() throws {
        let k = SIMD4<Float>(130, 130, 80, 60)
        let truth = (0..<30).map { i -> simd_float4x4 in
            let a = Float(i) * 0.04 - 0.58
            return lookAtOrigin(from: SIMD3(0.3 * sin(a), 0.005 * Float(i - 15), 0.3 * cos(a)))
        }
        let depths = truth.map { FakeHead.depth($0) }   // unlike the sphere, it stops a frame from sliding sideways
        // Most poses are right; three are off by 2-3 mm and about half a degree.
        var recorded = truth
        let wrong = [7, 15, 23]
        for (n, i) in wrong.enumerated() {
            let rot = simd_float4x4(simd_quatf(angle: 0.008, axis: normalize(SIMD3(1, Float(n), 1))))
            recorded[i] = rot * recorded[i]
            recorded[i].columns.3 += SIMD4(0.002, -0.0015 * Float(n), 0.001, 0)
        }
        var settings = GlobalRefinement.Settings()
        settings.pixelStride = 1
        let result = try GlobalRefinement.refine(
            poses: recorded, use: [Bool](repeating: true, count: truth.count),
            regionMin: SIMD3(repeating: -0.15), regionMax: SIMD3(repeating: 0.15),
            fusion: MetalTSDFVolume.Settings(), settings: settings) { (depths[$0], k) }
        XCTAssertLessThan(result.meanResidualMM.last!, result.meanResidualMM.first!)
        // The set as a whole may settle slightly elsewhere (the model is
        // fused from the same frames); compare in frame 0's terms, which was right.
        let gauge = truth[0] * result.poses[0].inverse
        for i in wrong {
            let before = length(recorded[i].columns.3 - truth[i].columns.3)
            let after = length((gauge * result.poses[i]).columns.3 - truth[i].columns.3)
            XCTAssertLessThan(after, before * 0.25, "frame \(i): \(before * 1000) mm -> \(after * 1000) mm")
        }
    }

    func testUntrackedFramesAreRecoveredByWalkingFromTrackedOnes() throws {
        let k = SIMD4<Float>(130, 130, 80, 60)
        // The camera orbits 60 degrees; the last five frames lost tracking
        // and only carry the last tracked pose as their guess.
        let truth = (0..<16).map { i -> simd_float4x4 in
            let a = Float(i) * 0.07 - 0.5
            return lookAtOrigin(from: SIMD3(0.3 * sin(a), 0.01 * Float(i - 8), 0.3 * cos(a)))
        }
        let depths = truth.map { renderDepth($0, k: k) }
        let lost = 11..<16
        var poses = truth
        for i in lost { poses[i] = truth[10] }
        let known = truth.indices.map { !lost.contains($0) }
        var global = GlobalRefinement.Settings()
        global.pixelStride = 1
        let result = try UntrackedRecovery.recover(
            poses: poses, known: known, untracked: known.map { !$0 },
            regionMin: SIMD3(repeating: -0.15), regionMax: SIMD3(repeating: 0.15),
            fusion: MetalTSDFVolume.Settings(), global: global, referenceResidualMM: 1) { (depths[$0], k) }
        XCTAssertEqual(Set(result.poses.keys), Set(lost))
        for i in lost {
            guard let p = result.poses[i] else { continue }
            let mm = length(p.columns.3 - truth[i].columns.3) * 1000
            let rel = p * truth[i].inverse
            let deg = acos(min(1, max(-1, (rel.columns.0.x + rel.columns.1.y + rel.columns.2.z - 1) / 2))) * 180 / .pi
            // What matters is where the frame's surface lands. This bumpy
            // sphere only weakly pins sliding around it (one step from an
            // exact neighbor already lands ~1.1 mm off); the guess started
            // 15 to 70 mm off. Real faces are pinned by the nose and brow.
            let pts = GlobalRefinement.points(depths[i], k, stride: 4, fusion: MetalTSDFVolume.Settings())
            let surfaceMM = pts.map { length((p * SIMD4($0, 1) - truth[i] * SIMD4($0, 1))) }.reduce(0, +) / Float(pts.count) * 1000
            XCTAssertLessThan(surfaceMM, 2.5, "frame \(i) surface off by \(surfaceMM) mm")
            XCTAssertLessThan(mm, 2, "frame \(i) off by \(mm) mm")
            XCTAssertLessThan(deg, 0.5, "frame \(i) off by \(deg) degrees")
        }
    }
    #endif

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
