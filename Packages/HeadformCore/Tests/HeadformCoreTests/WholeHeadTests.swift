import XCTest
import simd
@testable import HeadformCore

/// A lumpy synthetic head: round, with a nose at +z, two ears and bumps all
/// over, so every side of it pins a frame down.
enum FakeHead {
    static func radius(_ d: SIMD3<Float>) -> Float {
        func bump(_ at: SIMD3<Float>, _ height: Float, _ width: Float) -> Float {
            height * exp(-simd_distance_squared(d, simd_normalize(at)) / (width * width))
        }
        // In steps: as one expression this times out Xcode's type checker on CI.
        let ripple: Float = 0.004 * sin(9 * d.x + 1) * cos(8 * d.y)
        let ridge: Float = 0.004 * sin(10 * d.z + 2 * d.x)
        let nose: Float = bump(SIMD3<Float>(0, -0.1, 1), 0.018, 0.25)
        let rightEar: Float = bump(SIMD3<Float>(1, 0, -0.1), 0.012, 0.2)
        let leftEar: Float = bump(SIMD3<Float>(-1, 0.05, -0.1), 0.012, 0.2)
        let back: Float = bump(SIMD3<Float>(0.4, 0.5, -1), 0.012, 0.3)
        var r: Float = 0.085
        r += ripple + ridge
        r += nose + rightEar + leftEar + back
        return r
    }

    static let width = 160, height = 120
    static let k = SIMD4<Float>(130, 130, 80, 60)

    // Small typed steps throughout: longer expressions time out Xcode's type checker on CI.

    /// Direction through the middle of a pixel, camera space.
    static func ray(_ u: Int, _ v: Int) -> SIMD3<Float> {
        let x: Float = (Float(u) + 0.5 - k.z) / k.x
        let y: Float = (Float(v) + 0.5 - k.w) / k.y
        return simd_normalize(SIMD3<Float>(x, -y, -1))
    }

    /// Distance along the ray to the surface, nil when it misses.
    static func march(from o: SIMD3<Float>, along dir: SIMD3<Float>) -> Float? {
        let distance: Float = simd_length(o)
        var t: Float = max(0.05, distance - 0.13)
        for _ in 0..<60 {
            let p: SIMD3<Float> = o + dir * t
            let l: Float = simd_length(p)
            let f: Float = l - radius(p / l)
            if f < 0.00005 { return t }
            t += f * 0.6
            if t > distance + 0.13 { return nil }
        }
        return nil
    }

    /// Its depth image from `cameraToHead`.
    static func depth(_ cameraToHead: simd_float4x4) -> DepthFrame {
        var out = [Float](repeating: 0, count: width * height)
        let eye: SIMD4<Float> = cameraToHead.columns.3
        let o = SIMD3<Float>(eye.x, eye.y, eye.z)
        out.withUnsafeMutableBufferPointer { (pixels: inout UnsafeMutableBufferPointer<Float>) -> Void in
            nonisolated(unsafe) let buf = pixels
            DispatchQueue.concurrentPerform(iterations: height) { (v: Int) -> Void in
                for u in 0..<width {
                    let c: SIMD3<Float> = ray(u, v)
                    let w: SIMD4<Float> = cameraToHead * SIMD4<Float>(c, 0)
                    guard let t = march(from: o, along: SIMD3<Float>(w.x, w.y, w.z)) else { continue }
                    buf[v * width + u] = -c.z * t
                }
            }
        }
        return DepthFrame(width: width, height: height, depth: out, confidence: [UInt8](repeating: 2, count: width * height))
    }

    static func lookAt(from eye: SIMD3<Float>) -> simd_float4x4 {
        let back = simd_normalize(eye), right = simd_normalize(simd_cross(SIMD3(0, 1, 0), back))
        return simd_float4x4(columns: (SIMD4(right, 0), SIMD4(simd_cross(back, right), 0), SIMD4(back, 0), SIMD4(eye, 1)))
    }
}

private func frame(_ i: Int, time: Double, cameraInWorld: simd_float4x4?, faceInWorld: simd_float4x4?, stored: simd_float4x4) -> CaptureFrame {
    CaptureFrame(index: i, timestamp: time, cameraToWorld: stored.flatColumns, intrinsics: [1170, 1170, 720, 540],
                 depthFile: "", confidenceFile: "", imageFile: nil, sharpness: 1,
                 depthIntrinsics: [130, 130, 80, 60], cameraInWorld: cameraInWorld?.flatColumns, faceInWorld: faceInWorld?.flatColumns)
}

final class WholeHeadTests: XCTestCase {
    // MARK: Alignment

    #if canImport(Metal)
    /// Once around a head that drifts and nods, with the face seen only at
    /// both ends, world tracking jumping by meters twice (once behind the
    /// head), and a stretch with no depth at all.
    func testTracksAroundTheHeadThroughJumpsAndAGap() throws {
        let n = 110
        var truth: [simd_float4x4] = [], frames: [CaptureFrame] = []
        for i in 0..<n {
            let turn: Float = 2 * Float.pi * Float(i) / Float(n - 1)
            let t: Double = Double(i) * 0.15
            let ex: Float = 0.3 * sin(turn), ey: Float = 0.04 * sin(2 * turn), ez: Float = 0.3 * cos(turn)
            truth.append(FakeHead.lookAt(from: SIMD3<Float>(ex, ey, ez)))
            // The head in the world: a slow drift and nod.
            let s: Float = Float(i) / Float(n)
            let nod: Float = 0.12 * sin(5 * s)
            var head = simd_float4x4(simd_quatf(angle: nod, axis: SIMD3<Float>(1, 0, 0)))
            let hx: Float = 0.03 * s, hy: Float = 0.01 * sin(6 * s), hz: Float = -0.4 + 0.02 * s
            head.columns.3 = SIMD4<Float>(hx, hy, hz, 1)
            // World tracking loses itself at frames 5 and 60.
            var jump = matrix_identity_float4x4
            if i >= 5 { jump.columns.3 = SIMD4(2.1, 0.3, -1, 1) }
            if i >= 60 { jump = simd_float4x4(simd_quatf(angle: 0.3, axis: SIMD3(0, 1, 0))); jump.columns.3 = SIMD4(1.7, 0.1, -1.2, 1) }
            let headOn: Bool = min(turn, 2 * Float.pi - turn) < 0.6
            let headInWorld: simd_float4x4 = jump * head
            let cameraInWorld: simd_float4x4 = headInWorld * truth[i]
            frames.append(frame(i, time: t, cameraInWorld: cameraInWorld, faceInWorld: headOn ? headInWorld : nil, stored: matrix_identity_float4x4))
        }
        let blank = 40..<45
        let empty = DepthFrame(width: FakeHead.width, height: FakeHead.height, depth: [Float](repeating: 0, count: FakeHead.width * FakeHead.height),
                               confidence: [UInt8](repeating: 2, count: FakeHead.width * FakeHead.height))
        let depths = truth.indices.map { blank.contains($0) ? empty : FakeHead.depth(truth[$0]) }
        var settings = HeadTracking.Settings(), global = GlobalRefinement.Settings()
        settings.pixelStride = 1; global.pixelStride = 2; global.maxDimension = 160
        let result = try XCTUnwrap(HeadTracking.track(
            frames: frames, regionMin: SIMD3(repeating: -0.13), regionMax: SIMD3(repeating: 0.13),
            fusion: MetalTSDFVolume.Settings(), global: global, settings: settings) { (depths[$0], FakeHead.k) })
        XCTAssertTrue(result.considered.allSatisfy { $0 })
        XCTAssertFalse(blank.contains { result.accepted[$0] }, "a frame without depth can't be placed")
        XCTAssertGreaterThanOrEqual(result.acceptedCount, 100, "of \(n - blank.count) with depth")
        // Every frame it vouches for is where it belongs, behind the head too.
        for i in 0..<n where result.accepted[i] {
            let pts = GlobalRefinement.points(depths[i], FakeHead.k, stride: 5, fusion: MetalTSDFVolume.Settings())
            var sum: Float = 0
            for q in pts {
                let found: SIMD4<Float> = result.poses[i] * SIMD4<Float>(q, 1)
                let wanted: SIMD4<Float> = truth[i] * SIMD4<Float>(q, 1)
                sum += simd_length(found - wanted)
            }
            let off: Float = sum / Float(pts.count)
            XCTAssertLessThan(off * 1000, 1.5, "frame \(i) lands \(off * 1000) mm off")
        }
    }

    /// No head-on view of the face: this way of tracking says it can't, rather than guess.
    func testTrackingDeclinesAScanThatNeverSeesTheFace() throws {
        let frames = (0..<30).map { (i: Int) -> CaptureFrame in
            let turn: Float = 2 + 0.05 * Float(i)
            let x: Float = 0.3 * sin(turn), z: Float = 0.3 * cos(turn)
            let c = FakeHead.lookAt(from: SIMD3<Float>(x, 0, z))
            return frame(i, time: Double(i) * 0.1, cameraInWorld: c, faceInWorld: matrix_identity_float4x4, stored: c)
        }
        XCTAssertNil(try HeadTracking.track(frames: frames, regionMin: SIMD3(repeating: -0.1), regionMax: SIMD3(repeating: 0.1),
                                            fusion: MetalTSDFVolume.Settings(), global: GlobalRefinement.Settings()) { _ in
            XCTFail("no frame should be needed"); throw CaptureError.noFrames
        })
    }

    func testLeftOutFramesAreReported() {
        XCTAssertNil(Reconstruction.leftOutNote(placed: 1153, considered: 1284))
        XCTAssertEqual(Reconstruction.leftOutNote(placed: 300, considered: 1000)?.hasPrefix("700 of 1000 frames"), true)
    }

    // MARK: Hair volume

    func testFillInAddsWhatTheFineVolumeMissedAndKeepsWhatItSaw() throws {
        // A wall at 0.3 m; the fine volume saw only its left half, many
        // times; the loose one saw all of it, 4 mm nearer.
        func wall(_ d: Float, half: Bool) -> DepthFrame {
            var v = [Float](repeating: d, count: 160 * 120)
            if half { for y in 0..<120 { for x in 80..<160 { v[y * 160 + x] = 0 } } }
            return DepthFrame(width: 160, height: 120, depth: v, confidence: [UInt8](repeating: 2, count: v.count))
        }
        let k = FakeHead.k, center = SIMD3<Float>(0, 0, -0.3)
        let fine = try MetalTSDFVolume(dimension: 64, voxelSize: 0.0015, origin: center - 0.048, truncation: 0.006)
        let loose = try MetalTSDFVolume(dimension: 32, voxelSize: 0.004, origin: center - 0.064, truncation: 0.016)
        for _ in 0..<60 { fine.integrate(wall(0.3, half: true), cameraToWorld: matrix_identity_float4x4, depthIntrinsics: k) }
        for _ in 0..<10 { loose.integrate(wall(0.296, half: false), cameraToWorld: matrix_identity_float4x4, depthIntrinsics: k) }
        fine.waitUntilCompleted(); loose.waitUntilCompleted()
        let before = fine.withGrid { SurfaceNets.extract($0, minWeight: 2) }
        XCTAssertFalse(before.positions.contains { $0.x > 0.01 })
        fine.fillIn(from: loose, strength: 2, minCoarseWeight: 2)
        let after = fine.withGrid { SurfaceNets.extract($0, minWeight: 2) }
        let left = after.positions.filter { $0.x < -0.01 && abs($0.y) < 0.03 }, right = after.positions.filter { $0.x > 0.01 && abs($0.y) < 0.03 }
        XCTAssertGreaterThan(right.count, 200, "the missing half is filled in")
        XCTAssertLessThan(left.map { abs($0.z + 0.3) }.max() ?? 1, 0.0006, "what was seen well stays put")
        XCTAssertLessThan(right.map { abs($0.z + 0.296) }.max() ?? 1, 0.002)
    }
    #endif

    // MARK: Crop box

    func testCropBoxGrowsForBigHairAndIgnoresShouldersAndStrays() {
        let usual = (SIMD3<Float>(-0.12, -0.17, -0.22), SIMD3<Float>(0.12, 0.30, 0.17))
        func ball(_ r: SIMD3<Float>, _ c: SIMD3<Float>) -> [SIMD3<Float>] {
            (0..<4000).map { (i: Int) -> SIMD3<Float> in
                let y: Float = 1 - (Float(i) + 0.5) / 2000
                let a: Float = Float(i) * 2.39996
                let s: Float = (1 - y * y).squareRoot()
                let px: Float = s * cos(a), pz: Float = s * sin(a)
                let p = SIMD3<Float>(px, y, pz)
                return c + r * p
            }
        }
        let short = CropFitting.fit(ball(SIMD3(0.08, 0.12, 0.1), .zero), usual: usual)
        XCTAssertEqual(short.0, usual.0); XCTAssertEqual(short.1, usual.1)
        // An afro 32 cm wide.
        let afro = CropFitting.fit(ball(SIMD3(0.16, 0.16, 0.16), SIMD3(0, 0.06, -0.03)), usual: usual)
        XCTAssertLessThan(afro.0.x, -0.16); XCTAssertGreaterThan(afro.1.x, 0.16)
        XCTAssertEqual(afro.0.y, usual.0.y)
        // Shoulders, and a few strays far out, change nothing.
        var body: [SIMD3<Float>] = ball(SIMD3(0.08, 0.12, 0.1), .zero)
        body += ball(SIMD3(0.25, 0.1, 0.1), SIMD3(0, -0.3, -0.03))
        body += [SIMD3<Float>(0.21, 0.1, 0), SIMD3<Float>(-0.21, 0.1, 0)]
        let fit = CropFitting.fit(body, usual: usual)
        XCTAssertEqual(fit.0, usual.0); XCTAssertEqual(fit.1, usual.1)
    }

    // MARK: Eyes

    private let eyes = [SIMD3<Float>(-0.031, 0.025, 0.035), SIMD3<Float>(0.031, 0.025, 0.035)]

    /// Rays from phone positions through the pupil of an eye that looks at each of them.
    private func pupilRays(center c: SIMD3<Float>, radius: Float, from: [SIMD3<Float>]) -> [(origin: SIMD3<Float>, direction: SIMD3<Float>)] {
        from.map { (o: SIMD3<Float>) -> (origin: SIMD3<Float>, direction: SIMD3<Float>) in
            let pupil: SIMD3<Float> = c + simd_normalize(o - c) * radius
            return (origin: o, direction: simd_normalize(pupil - o))
        }
    }

    func testEyeballCenterIsWhereTheLinesOfSightMeet() throws {
        let c = eyes[0] - SIMD3(0, 0, 0.012)
        var from: [SIMD3<Float>] = []
        for x in stride(from: Float(-0.1), through: 0.1, by: 0.05) { for y in stride(from: Float(-0.1), through: 0.1, by: 0.05) { from.append(SIMD3(x, y, 0.33)) } }
        var rays = pupilRays(center: c, radius: 0.0115, from: from)
        // Two glances elsewhere.
        rays[3].direction = simd_normalize(rays[3].direction + SIMD3(0.02, 0, 0)); rays[11].direction = simd_normalize(rays[11].direction + SIMD3(0, 0.03, 0))
        let found = try XCTUnwrap(FaceRegions.eyeballCenter(rays: rays, start: eyes[0] - SIMD3(0, 0, 0.01)))
        XCTAssertLessThan(simd_distance(found, c), 0.0015)
        XCTAssertNil(FaceRegions.eyeballCenter(rays: Array(rays.prefix(4)), start: c), "too few to say")
        // Turned 20 degrees to the side, seen from straight ahead.
        let gaze = SIMD3<Float>(sin(0.349), 0, cos(0.349)), o = SIMD3<Float>(0, 0.025, 0.33)
        let ray = (origin: o, direction: simd_normalize(c + gaze * 0.0115 - o))
        XCTAssertGreaterThan(dot(FaceRegions.gazeDirection(ray: ray, eyeball: c, radius: 0.0115), gaze), 0.9999)
    }

    /// Photos of eyes that look at the phone from `phones`, except where `gazeAt` says otherwise.
    private func locate(phones: [SIMD3<Float>], gazeAt: [Int: SIMD3<Float>] = [:], closed: Set<Int> = [], turned: Float = 0) -> [FaceRegion] {
        let size = SIMD2<Float>(1440, 1080), f: Float = 1170
        var frames: [CaptureFrame] = [], seen: [EyeObservation] = []
        for (i, p) in phones.enumerated() {
            let pose = FakeHead.lookAt(from: p)
            frames.append(frame(i, time: Double(i), cameraInWorld: nil, faceInWorld: nil, stored: pose))
            frames[i].imageFile = "\(i).heic"
            func pixel(_ q: SIMD3<Float>) -> SIMD2<Float> {
                let c = pose.inverse * SIMD4(q, 1)
                let x: Float = size.x / 2 - f * c.x / c.z
                let y: Float = size.y / 2 + f * c.y / c.z
                return SIMD2<Float>(x, y)
            }
            var o = EyeObservation(frameIndex: i, centers: eyes.map(pixel), openness: closed.contains(i) ? [0.08, 0.08] : [0.3, 0.3], gaze: [0, 0], yaw: turned)
            let target: SIMD3<Float> = gazeAt[i] ?? p
            o.pupils = eyes.map { (e: SIMD3<Float>) -> SIMD2<Float> in
                let ball: SIMD3<Float> = e - SIMD3<Float>(0, 0, 0.0115)
                let look: SIMD3<Float> = simd_normalize(target - ball)
                return pixel(ball + look * 0.0115)
            }
            seen.append(o)
        }
        let manifest = CaptureManifest(createdAt: Date(), captureMode: "face", deviceModel: "test", imageWidth: 1440, imageHeight: 1080,
                                       depthWidth: 160, depthHeight: 120, focusPoint: .zero, groundHeight: nil, frames: frames)
        return FaceRegions.locateEyes(observations: seen, frames: frames, manifest: manifest, pose: { $0.cameraToWorldMatrix }, depth: { fr in
            // Flat depth at the eyes' distance.
            let z = -(fr.cameraToWorldMatrix.inverse * SIMD4(0, 0.025, 0.035, 1)).z
            return DepthFrame(width: 160, height: 120, depth: [Float](repeating: z, count: 160 * 120), confidence: [UInt8](repeating: 2, count: 160 * 120))
        })
    }

    /// From below to above, and a little to each side.
    private var sweep: [SIMD3<Float>] {
        stride(from: Float(-0.2), through: 0.1, by: 0.02).enumerated().map { (i: Int, y: Float) -> SIMD3<Float> in
            let x: Float = 0.04 * sin(Float(i) * 2)
            return SIMD3<Float>(x, y, 0.33)
        }
    }

    func testEyesArePaintedFromAPhotoTakenStraightAheadWithTheEyesOnTheCamera() {
        let regions = locate(phones: sweep)
        XCTAssertEqual(regions.count, 2)
        let phone = sweep[regions.first?.referenceFrame ?? 0]
        XCTAssertLessThan(abs(phone.y), 0.05, "taken from \(phone), not from straight ahead")
        XCTAssertLessThan(simd_length(regions.first?.gazeDegrees ?? SIMD2(90, 90)), 12)
        // The same photo with a glance to the side, and its neighbor mid-blink, are passed over.
        let glance = regions.first!.referenceFrame
        let others = locate(phones: sweep, gazeAt: [glance: SIMD3(0.25, 0, 0.3)], closed: [glance + 1])
        XCTAssertEqual(others.count, 2)
        XCTAssertFalse([glance, glance + 1].contains(others.first?.referenceFrame ?? glance))
    }

    func testWithoutAStraightPhotoTheLeastTurnedOneIsUsed() {
        // Every photo from well below.
        let low = (0..<12).map { (i: Int) -> SIMD3<Float> in
            let x: Float = 0.03 * sin(Float(i) * 2), y: Float = -0.22 + 0.006 * Float(i)
            return SIMD3<Float>(x, y, 0.3)
        }
        let regions = locate(phones: low)
        XCTAssertEqual(regions.count, 2, "still better than blending blinks and turned eyes")
        XCTAssertGreaterThanOrEqual(regions.first?.referenceFrame ?? 0, 8)
    }

    func testNoEyesMeansNoRegions() {
        XCTAssertTrue(locate(phones: []).isEmpty)
        XCTAssertTrue(locate(phones: Array(sweep.prefix(2))).isEmpty, "two photos are not enough to place the eyes")
        XCTAssertTrue(locate(phones: sweep, turned: 0.6).isEmpty, "only seen from the side")
    }

    // MARK: Color

    #if canImport(Metal)
    private func card(color: SIMD3<UInt8>) -> ScanMesh {
        var m = ScanMesh()
        let n = 60
        for y in 0...n { for x in 0...n {
            let px: Float = (Float(x) / Float(n) - 0.5) * 0.2
            let py: Float = (Float(y) / Float(n) - 0.5) * 0.15
            m.positions.append(SIMD3<Float>(px, py, -0.3))
            m.normals.append(SIMD3(0, 0, 1)); m.colors.append(color)
        } }
        for y in 0..<n { for x in 0..<n {
            let a = UInt32(y * (n + 1) + x), b = a + 1, c = a + UInt32(n + 1), d = c + 1
            m.indices += [a, b, c, b, d, c]
        } }
        return m
    }

    /// A photo too bright on one side and too dark on the other comes out
    /// even, for light and for dark skin, and keeps its fine detail.
    func testToneMatchingEvensOutAPhotoAndKeepsDetail() throws {
        for skin in [SIMD3<Float>(205, 160, 135), SIMD3<Float>(70, 42, 22)] {
            let mesh = card(color: SIMD3<UInt8>(skin))
            let w = 480, h = 360
            var px = [UInt8](repeating: 255, count: w * h * 4)
            func photo(_ x: Int, _ y: Int) -> SIMD3<Float> {
                let light: Float = 0.75 + 0.45 * Float(x) / Float(w)     // tone drifts across the photo
                let pore: Float = (x / 3 + y / 3) % 2 == 0 ? 1.06 : 0.94  // detail
                let c: SIMD3<Float> = skin * (light * pore)
                return simd_min(c, SIMD3<Float>(repeating: 250))
            }
            for y in 0..<h { for x in 0..<w { let c = photo(x, y); for j in 0..<3 { px[4 * (y * w + x) + j] = UInt8(c[j]) } } }
            let image = RGBAImage(width: w, height: h, pixels: px)
            let k = SIMD4<Float>(450, 450, 240, 180)
            let depth = DepthFrame(width: 160, height: 120, depth: [Float](repeating: 0.3, count: 19200), confidence: [UInt8](repeating: 2, count: 19200))
            let dk = k / 3
            let gain = TextureBaker.exposureGain(mesh: mesh, image: image, imageIntrinsics: k, depth: depth, depthIntrinsics: dk,
                                                 cameraToWorld: matrix_identity_float4x4, distortion: nil)
            let map = try XCTUnwrap(TextureBaker.gainMap(mesh: mesh, image: image, imageIntrinsics: k, depth: depth, depthIntrinsics: dk,
                                                         cameraToWorld: matrix_identity_float4x4, distortion: nil, global: gain))
            func corrected(_ x: Int, _ y: Int) -> Float {
                let row: Int = y * map.height / h, column: Int = x * map.width / w
                let g: SIMD3<Float> = map.gains[row * map.width + column]
                return photo(x, y).x * g.x
            }
            func patch(_ x0: Int) -> Float {
                var sum: Float = 0
                for x in 0..<24 { for y in 0..<24 { sum += corrected(x0 + x, 160 + y) } }
                return sum / 576
            }
            for x0 in [110, 230, 340] { XCTAssertEqual(patch(x0) / skin.x, 1, accuracy: 0.06, "skin \(skin.x) at \(x0)") }
            XCTAssertEqual(corrected(240, 180) / corrected(243, 180), photo(240, 180).x / photo(243, 180).x, accuracy: 0.03)
        }
    }

    /// The nose tip hides the lip from above: what is painted right beside a
    /// nearer surface must come from a view that saw it clear.
    func testNothingIsPaintedFromBesideANearerSurface() {
        let mesh = card(color: SIMD3(128, 128, 128))
        let k = SIMD4<Float>(150, 150, 80, 60)
        func solid(_ c: [UInt8]) -> RGBAImage { RGBAImage(width: 160, height: 120, pixels: (0..<19200).flatMap { _ in c }) }
        // The first photo has something 10 cm nearer covering its left half, and shows it a few pixels too wide.
        var near = [Float](repeating: 0.3, count: 19200)
        for y in 0..<120 { for x in 0..<80 { near[y * 160 + x] = 0.2 } }
        var bleeding = solid([200, 150, 120, 255])
        for y in 0..<120 { for x in 0..<83 {
            let i: Int = 4 * (y * 160 + x)
            bleeding.pixels[i] = 10; bleeding.pixels[i + 1] = 200; bleeding.pixels[i + 2] = 10
        } }
        let clear = DepthFrame(width: 160, height: 120, depth: [Float](repeating: 0.3, count: 19200), confidence: [UInt8](repeating: 2, count: 19200))
        var acc = ColorAccumulator(vertexCount: mesh.vertexCount)
        var painted = mesh
        let covered = DepthFrame(width: 160, height: 120, depth: near, confidence: clear.confidence)
        let views: [(RGBAImage, DepthFrame, Float)] = [(bleeding, covered, 1), (solid([200, 150, 120, 255]), clear, 0.3)]
        for (image, depth, quality) in views {
            acc.add(mesh: mesh, image: image, imageIntrinsics: k, depth: depth, depthIntrinsics: k,
                    cameraToWorld: matrix_identity_float4x4, quality: quality)
        }
        acc.apply(to: &painted)
        for (p, c) in zip(painted.positions, painted.colors) where abs(p.x) < 0.09 && abs(p.y) < 0.06 {
            XCTAssertGreaterThan(c.x, 180, "the nearer thing's color at \(p)")
        }
    }

    /// Every triangle's texel is painted, however thin the triangle: a
    /// sliver alone on its chart used to show as a black speck.
    func testSliversGetATexel() {
        var mesh = card(color: SIMD3(200, 150, 120))
        let base = UInt32(mesh.vertexCount)
        mesh.positions += [SIMD3(0.05, 0, -0.27), SIMD3(0.05001, 0, -0.27), SIMD3(0.05, 0.00001, -0.27)]
        mesh.normals += [SIMD3<Float>](repeating: SIMD3(0, 0, 1), count: 3); mesh.colors += [SIMD3<UInt8>](repeating: SIMD3(200, 150, 120), count: 3)
        mesh.indices += [base, base + 1, base + 2]
        let atlas = TextureAtlas.unwrap(mesh, size: 256)
        let covered = Set(TextureAtlas.rasterize(atlas.mesh, size: 256).index)
        for t in 0..<atlas.mesh.triangleCount {
            var uv = SIMD2<Float>.zero
            for j in 0..<3 { uv += atlas.mesh.uvs[Int(atlas.mesh.indices[3 * t + j])] }
            uv *= 256 / 3
            let texel: Int = Int(uv.y) * 256 + Int(uv.x)
            XCTAssertTrue(covered.contains(UInt32(texel)), "triangle \(t) samples an unpainted texel")
        }
    }
    #endif

    // MARK: Time

    func testWholeHeadEstimateMatchesThePhone() {
        // Measured on an iPhone 16 Pro: 2,913 frames, 490 photos, with shoulders, 114 s.
        XCTAssertEqual(BuildEstimate.seconds(frameCount: 2913, photoCount: 490, detailed: true, wholeHead: true), 114, accuracy: 8)
        XCTAssertEqual(HeadFrames.count(frames: 2913, photos: 490), 1284, accuracy: 30)
        // Thinning keeps a long scan from taking much longer.
        XCTAssertLessThan(BuildEstimate.seconds(frameCount: 6000, photoCount: 700, detailed: true, wholeHead: true), 160)
        var p = BuildProgress(detailed: true, wholeHead: true)
        p.update(stage: "Aligning frames", fraction: 1)
        XCTAssertEqual(p.fraction, 0.2, accuracy: 0.03)
        XCTAssertEqual(p.update(stage: "Refining alignment", fraction: 1), 0.58, accuracy: 0.04)
    }
}
