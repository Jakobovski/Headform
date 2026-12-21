import Foundation
import simd
#if canImport(Vision)
import Vision
#endif

/// A part of the face that moves while the phone circles it: an eye, with
/// its lids and lashes and a margin of skin. The eyes follow the phone, the
/// lids drop when it goes low and every few seconds there is a blink, so
/// blending all the photos that saw the eye gives a grey smear. Inside the
/// region the texture and colors come from one reference photo (eyes open,
/// looking at the camera, sharp and head-on), fading into the normal blend
/// toward the region's edge.
public struct FaceRegion: Sendable, Codable {
    public var name: String
    public var center: SIMD3<Float>
    /// Unit axes: across the face, up, out of the face.
    public var across: SIMD3<Float>
    public var up: SIMD3<Float>
    public var forward: SIMD3<Float>
    /// Ellipsoid half sizes along those axes, in meters.
    public var radii: SIMD3<Float>
    /// `CaptureFrame.index` of the photo that paints the region.
    public var referenceFrame: Int
    /// Where the eye looks in that photo, relative to the head: degrees to
    /// the subject's left (+x of the head frame) and up. nil: not measured.
    public var gazeDegrees: SIMD2<Float>? = nil
    /// How far the two eyes are from their usual relation to each other in
    /// that photo: degrees sideways and up/down, 0 when they look the same way.
    public var gazeApartDegrees: SIMD2<Float>? = nil

    /// Where the blend starts to fade, as a fraction of the radii.
    public static let feather: ClosedRange<Float> = 0.5...1.0

    /// 1 in the region's core, falling smoothly to 0 at its edge.
    public func weight(_ p: SIMD3<Float>) -> Float {
        let d = p - center
        let l = simd_length(SIMD3(dot(d, across), dot(d, up), dot(d, forward)) / radii)
        let a = Self.feather.lowerBound, b = Self.feather.upperBound
        let t = simd_clamp((l - a) / (b - a), 0, 1)
        return 1 - t * t * (3 - 2 * t)
    }
}

/// Eyes seen in one photo (from face landmarks).
public struct EyeObservation: Sendable {
    public var frameIndex: Int
    /// Eye outline centers in pixels of the recorded image size (as the
    /// lens imaged them), index 0 the subject's left eye, 1 the right.
    public var centers: [SIMD2<Float>]
    /// Outline height over width: about 0.3 open, under 0.15 a blink.
    public var openness: [Float]
    /// Pupil offset from the outline center along the eye, over its width:
    /// near 0 when the eye looks at the camera.
    public var gaze: [Float]
    /// Pupil centers in the same pixels as `centers`; nil where not found.
    public var pupils: [SIMD2<Float>?] = [nil, nil]
    /// Head turn away from the camera, radians (Vision's estimate).
    public var yaw: Float
}

/// What the eye step did, for report.json: whether each eye was painted from
/// one photo, and if not, why.
public struct EyeReport: Codable, Sendable {
    public var photosChecked: Int
    public var photosWithEyes: Int
    public var detectionFailures: Int
    public var usedCPU: Bool
    public var applied: Bool
    public var referenceFrame: Int?
    /// How far the two eyes are from looking the same way, in the photo they
    /// were painted from: degrees sideways and up/down.
    public var gazeDifferenceDegrees: SIMD2<Float>? = nil
    /// Why the eyes are blended from every photo instead (nil when applied).
    public var reason: String?
}

public enum FaceRegions {
    #if canImport(Vision)
    /// Finds the eyes in photos, and keeps count so a scan without eye
    /// regions can say why.
    ///
    /// Vision can refuse to run on the Neural Engine or GPU ("Could not
    /// create inference context", seen in the iOS Simulator). The request
    /// then runs again on the CPU, and so do the photos after it.
    public final class EyeDetector {
        public private(set) var photosChecked = 0
        public private(set) var photosWithEyes = 0
        /// Photos where Vision failed on the CPU too, and the last error.
        public private(set) var failures = 0
        public private(set) var lastError: String?
        public private(set) var usedCPU = false
        private let perform: (CGImage, _ cpuOnly: Bool) throws -> [VNFaceObservation]

        public convenience init() { self.init(perform: FaceRegions.landmarks) }

        /// `perform` is replaceable for tests.
        init(perform: @escaping (CGImage, Bool) throws -> [VNFaceObservation]) { self.perform = perform }

        /// `scale` converts the image's pixels to the recording's image size
        /// (recorded width / image width).
        public func observe(_ image: RGBAImage, frameIndex: Int, scale: Float) -> EyeObservation? {
            guard let cg = image.cgImage else { return nil }
            photosChecked += 1
            var faces: [VNFaceObservation]?
            if !usedCPU {
                do { faces = try perform(cg, false) } catch { usedCPU = true; lastError = error.localizedDescription }
            }
            if faces == nil {
                do { faces = try perform(cg, true) } catch { failures += 1; lastError = error.localizedDescription }
            }
            guard let faces, let obs = FaceRegions.eyes(in: faces, image: image, frameIndex: frameIndex, scale: scale) else { return nil }
            photosWithEyes += 1
            return obs
        }
    }

    static func landmarks(_ image: CGImage, cpuOnly: Bool) throws -> [VNFaceObservation] {
        let request = VNDetectFaceLandmarksRequest()
        if cpuOnly {
            for (stage, devices) in try request.supportedComputeStageDevices {
                for device in devices { if case .cpu = device { request.setComputeDevice(device, for: stage) } }
            }
        }
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        return request.results ?? []
    }

    static func eyes(in faces: [VNFaceObservation], image: RGBAImage, frameIndex: Int, scale: Float) -> EyeObservation? {
        guard let face = faces.max(by: { $0.boundingBox.width < $1.boundingBox.width }),
              let landmarks = face.landmarks,
              let left = landmarks.leftEye, let right = landmarks.rightEye else { return nil }
        let size = CGSize(width: image.width, height: image.height)
        func points(_ region: VNFaceLandmarkRegion2D?) -> [SIMD2<Float>] {
            // Vision's image points have y up.
            (region?.pointsInImage(imageSize: size) ?? []).map { SIMD2(Float($0.x), Float(size.height - $0.y)) * scale }
        }
        var obs = EyeObservation(frameIndex: frameIndex, centers: [], openness: [], gaze: [], yaw: face.yaw?.floatValue ?? 0)
        for (outline, pupil) in [(points(left), points(landmarks.leftPupil)), (points(right), points(landmarks.rightPupil))] {
            guard outline.count >= 4 else { return nil }
            let c = outline.reduce(.zero, +) / Float(outline.count)
            // The outline's long axis runs corner to corner.
            var sxx: Float = 0, sxy: Float = 0, syy: Float = 0
            for p in outline { let d = p - c; sxx += d.x * d.x; sxy += d.x * d.y; syy += d.y * d.y }
            let angle = 0.5 * atan2(2 * sxy, sxx - syy)
            let axis = SIMD2(cos(angle), sin(angle)), normal = SIMD2(-axis.y, axis.x)
            let along = outline.map { dot($0 - c, axis) }, across = outline.map { dot($0 - c, normal) }
            let width = (along.max()! - along.min()!), height = (across.max()! - across.min()!)
            guard width > 1 else { return nil }
            obs.centers.append(c)
            obs.openness.append(height / width)
            obs.pupils[obs.centers.count - 1] = pupil.first
            obs.gaze.append(pupil.first.map { dot($0 - c, axis) / width } ?? 0)
        }
        return obs
    }
    #endif

    /// Places both eye regions on the scan and picks each one's reference
    /// photo. `depth` loads a frame's depth; `pose` gives its camera-to-world.
    /// Returns nothing when too few photos show the eyes.
    public static func locateEyes(observations: [EyeObservation], frames: [CaptureFrame], manifest: CaptureManifest,
                                  pose: (CaptureFrame) -> simd_float4x4,
                                  depth: (CaptureFrame) -> DepthFrame?) -> [FaceRegion] {
        let byIndex = Dictionary(frames.map { ($0.index, $0) }, uniquingKeysWith: { a, _ in a })
        let size = SIMD2(Float(manifest.imageWidth), Float(manifest.imageHeight))
        func undistort(_ q: SIMD2<Float>) -> SIMD2<Float> {
            guard let d = manifest.lensDistortion else { return q }
            var p = q
            for _ in 0..<8 { p += q - d.distortedPoint(p, size: size) }
            return p
        }
        // 3D eye points from near-frontal photos: the landmark's ray at the depth measured there.
        var points: [[SIMD3<Float>]] = [[], []]
        var toCamera = SIMD3<Float>.zero
        let frontal = observations.filter { abs($0.yaw) < 0.3 }.sorted { $0.frameIndex < $1.frameIndex }
        let step = max(1, frontal.count / 40)
        for obs in stride(from: 0, to: frontal.count, by: step).map({ frontal[$0] }) {
            guard let f = byIndex[obs.frameIndex], let d = depth(f) else { continue }
            let dk = f.depthIntrinsics(in: manifest)
            let k = f.intrinsics(scaledBy: 1)
            let c2w = pose(f)
            for e in 0..<2 {
                let q = undistort(obs.centers[e])
                let ray = SIMD2((q.x - k.z) / k.x, (q.y - k.w) / k.y)  // x right, y down, per meter of depth
                let du = Int(dk.x * ray.x + dk.z), dv = Int(dk.y * ray.y + dk.w)
                var samples: [Float] = []
                for y in max(0, dv - 4)...min(d.height - 1, max(0, dv + 4)) {
                    for x in max(0, du - 4)...min(d.width - 1, max(0, du + 4)) {
                        let z = d.depth[y * d.width + x]
                        if z > 0.1, z < 1.5 { samples.append(z) }
                    }
                }
                guard samples.count >= 8 else { continue }
                let z = samples.sorted()[samples.count / 2]
                let pc = SIMD4(ray.x * z, -ray.y * z, -z, 1)
                let w = c2w * pc
                points[e].append(SIMD3(w.x, w.y, w.z))
            }
            let cam = c2w.columns.3
            toCamera += SIMD3(cam.x, cam.y, cam.z)
        }
        guard points[0].count >= 3, points[1].count >= 3 else { return [] }
        func median(_ ps: [SIMD3<Float>]) -> SIMD3<Float> {
            func m(_ a: [Float]) -> Float { a.sorted()[a.count / 2] }
            return SIMD3(m(ps.map(\.x)), m(ps.map(\.y)), m(ps.map(\.z)))
        }
        let eyes = [median(points[0]), median(points[1])]
        let mid = (eyes[0] + eyes[1]) / 2
        let separation = simd_distance(eyes[0], eyes[1])
        guard separation > 0.04, separation < 0.085 else { return [] }   // not a plausible pair of eyes
        let n = Float(min(points[0].count, points[1].count))
        let forward = simd_normalize(toCamera / max(n, 1) - mid)
        var across = eyes[1] - eyes[0]
        across = simd_normalize(across - forward * dot(across, forward))
        let up = simd_cross(forward, across)
        // Sized from the eye spacing (for 62 mm: 25 mm to either side, 17 mm up
        // and down, the outer half a fade into the rest of the face).
        let radii = SIMD3<Float>(0.40, 0.28, 0.36) * separation

        // Where each eye looks. Someone looking at the phone points each eye
        // at it, so the lines of sight from the phone through the pupil all
        // pass through that eyeball's center: fit it, robustly, from every
        // photo. In any one photo, the pupil's line then meets the eyeball
        // where the eye is turned to.
        let eyeballRadius: Float = 0.0115
        func pupilRay(_ obs: EyeObservation, _ e: Int) -> (origin: SIMD3<Float>, direction: SIMD3<Float>)? {
            guard let f = byIndex[obs.frameIndex], obs.pupils.count == 2, let pupil = obs.pupils[e] else { return nil }
            let q = undistort(pupil), k = f.intrinsics(scaledBy: 1), c2w = pose(f)
            let d = c2w * SIMD4((q.x - k.z) / k.x, -(q.y - k.w) / k.y, -1, 0), o = c2w.columns.3
            return (SIMD3(o.x, o.y, o.z), simd_normalize(SIMD3(d.x, d.y, d.z)))
        }
        let eyeballs: [SIMD3<Float>?] = (0..<2).map { e in
            let start = eyes[e] - SIMD3(0, 0, 0.01)
            return eyeballCenter(rays: frontal.compactMap { pupilRay($0, e) }, start: start)
        }
        func gaze(_ obs: EyeObservation, _ e: Int) -> SIMD3<Float>? {
            guard let c = eyeballs[e], let ray = pupilRay(obs, e) else { return nil }
            return gazeDirection(ray: ray, eyeball: c, radius: eyeballRadius)
        }

        let maxSharpness = max(frames.map(\.sharpness).max() ?? 1, 1e-6)
        // How well a photo shows an eye: sharp, head-on and close, as the texture weights views.
        func score(_ obs: EyeObservation, _ e: Int) -> Float {
            guard let f = byIndex[obs.frameIndex] else { return 0 }
            let center = eyes[e]
            let c2w = pose(f)
            let eye = SIMD3(c2w.columns.3.x, c2w.columns.3.y, c2w.columns.3.z)
            let facing = dot(forward, simd_normalize(eye - center))
            guard facing > 0.85 else { return 0 }   // near frontal: in a turned view the nose hides the far eye
            let pc = c2w.inverse * SIMD4(center, 1)
            let z = -pc.z
            guard z > 0.05 else { return 0 }
            let k = f.intrinsics(scaledBy: 1)
            let q = SIMD2(k.x * pc.x / z + k.z, -k.y * pc.y / z + k.w)
            let margin = min(min(q.x, q.y), min(size.x - q.x, size.y - q.y))
            guard margin > 0.08 * size.y else { return 0 }
            return (0.25 + 0.75 * f.sharpness / maxSharpness) * pow(facing, 6) / (z * z)
        }
        // How far the phone was from straight ahead of the face (the head
        // frame's +z), radians. The eyes look at the phone, so in a photo
        // from below they are turned up, and on the model they stay turned up.
        func offAxis(_ obs: EyeObservation) -> Float {
            guard let f = byIndex[obs.frameIndex] else { return .pi }
            let c = pose(f).columns.3
            return acos(simd_clamp(simd_normalize(SIMD3(c.x, c.y, c.z) - mid).z, -1, 1))
        }
        let angles = Dictionary(frontal.map { ($0.frameIndex, offAxis($0)) }, uniquingKeysWith: { a, _ in a })
        // Lids open wider when the eyes look up: compare photos from straight ahead.
        let ahead = frontal.filter { angles[$0.frameIndex]! < 0.3 }
        // The typical opening, not the widest, is what a blink falls short of.
        func usualOpening(_ e: Int) -> Float {
            let open = (ahead.count >= 5 ? ahead : frontal).map { $0.openness[e] }.sorted()
            return open.isEmpty ? 0 : open[open.count / 2]
        }
        let usual = [usualOpening(0), usualOpening(1)]
        // One moment for both eyes, so they look the same way: eyes open and
        // looking straight ahead, the photo that shows the weaker-seen eye best. Relaxed step by step if no
        // photo qualifies.
        let debug = ProcessInfo.processInfo.environment["HEADFORM_DEBUG_EYES"] != nil
        func degrees(_ g: SIMD3<Float>) -> SIMD2<Float> { SIMD2(atan2(g.x, g.z), asin(simd_clamp(g.y, -1, 1))) * 180 / .pi }
        /// Where the two eyes look on average, and how far apart, in degrees.
        /// An eye's optical axis points a few degrees outward of what it
        /// looks at, differently for everyone, so "apart" only means
        /// something next to the usual value in this scan.
        func pair(_ obs: EyeObservation) -> (mean: SIMD2<Float>, apart: SIMD2<Float>)? {
            guard let l = gaze(obs, 0).map(degrees), let r = gaze(obs, 1).map(degrees) else { return nil }
            return ((l + r) / 2, l - r)
        }
        let aparts = (ahead.count >= 5 ? ahead : frontal).compactMap { pair($0)?.apart }
        func middle(_ a: [Float]) -> Float { a.isEmpty ? 0 : a.sorted()[a.count / 2] }
        let usualApart = SIMD2(middle(aparts.map(\.x)), middle(aparts.map(\.y)))
        var best: (Int, Float)?
        for (open, maxGaze) in [(Float(0.85), Float(0.12)), (0.75, 0.18), (0, 1)] {
            for obs in frontal where (0..<2).allSatisfy({ obs.openness[$0] >= open * usual[$0] && abs(obs.gaze[$0]) <= maxGaze }) {
                // Straight ahead of the face: the phone, and the pair of
                // eyes; and the eyes in their usual relation to each other
                // (not caught in the middle of a glance).
                var off = angles[obs.frameIndex]! * angles[obs.frameIndex]!
                if let p = pair(obs) {
                    let apart = (p.apart - usualApart) * .pi / 180, mean = p.mean * .pi / 180
                    off += simd_length_squared(mean) + 0.36 * simd_length_squared(apart)   // measured to a few degrees only
                }
                let s = min(score(obs, 0), score(obs, 1)) * exp(-off / (0.15 * 0.15))
                if debug {
                    let g = (0..<2).map { gaze(obs, $0).map(degrees) ?? .zero }
                    FileHandle.standardError.write(Data(String(format: "eyes %d: phone %.1f deg off, gaze L %.1f %.1f R %.1f %.1f, open %.2f %.2f, score %.3g\n", obs.frameIndex,
                        angles[obs.frameIndex]! * 57.3, g[0].x, g[0].y, g[1].x, g[1].y, obs.openness[0], obs.openness[1], s).utf8))
                }
                if s > (best?.1 ?? 0) { best = (obs.frameIndex, s) }
            }
            if best != nil { break }
        }
        guard let (reference, _) = best else { return [] }
        let chosen = frontal.first { $0.frameIndex == reference }
        let regions = (0..<2).map { e in
            FaceRegion(name: e == 0 ? "left eye" : "right eye", center: eyes[e], across: across, up: up,
                       forward: forward, radii: radii, referenceFrame: reference,
                       gazeDegrees: chosen.flatMap { gaze($0, e) }.map(degrees),
                       gazeApartDegrees: chosen.flatMap(pair).map { $0.apart - usualApart })
        }
        return regions
    }

    /// The point the pupil lines of sight have in common, or nil when they
    /// come from too narrow a range of directions or don't agree on a point
    /// behind the eye's surface (`start`: a first guess, 1 cm behind it).
    static func eyeballCenter(rays: [(origin: SIMD3<Float>, direction: SIMD3<Float>)], start: SIMD3<Float>) -> SIMD3<Float>? {
        guard rays.count >= 5 else { return nil }
        var c = start
        for _ in 0..<20 {
            // A weak pull to the guess settles what a narrow range of views leaves open.
            var a = matrix_identity_float3x3 * (0.05 * Float(rays.count)), b = a * start
            for r in rays {
                let m = matrix_identity_float3x3 - simd_float3x3(r.direction * r.direction.x, r.direction * r.direction.y, r.direction * r.direction.z)
                let miss = simd_length(m * (c - r.origin))
                let w = 1 / (1 + (miss / 0.0015) * (miss / 0.0015))   // glances elsewhere count little
                a += m * w; b += (m * w) * r.origin
            }
            c = a.inverse * b
        }
        return simd_distance(c, start) < 0.008 ? c : nil
    }

    /// Direction an eye is turned to, from the line of sight through its pupil.
    static func gazeDirection(ray: (origin: SIMD3<Float>, direction: SIMD3<Float>), eyeball c: SIMD3<Float>, radius: Float) -> SIMD3<Float> {
        let t = dot(c - ray.origin, ray.direction)
        let nearest = ray.origin + ray.direction * t
        let miss = simd_distance(nearest, c)
        let back = (radius * radius - miss * miss).squareRoot()
        return simd_normalize((back.isFinite ? nearest - ray.direction * back : nearest) - c)
    }
}

#if canImport(Vision)
extension EyeReport {
    init(_ d: FaceRegions.EyeDetector, regions: [FaceRegion]) {
        self.init(photosChecked: d.photosChecked, photosWithEyes: d.photosWithEyes, detectionFailures: d.failures,
                  usedCPU: d.usedCPU, applied: !regions.isEmpty, referenceFrame: regions.first?.referenceFrame)
        gazeDifferenceDegrees = regions.first?.gazeApartDegrees
        guard regions.isEmpty else { return }
        if d.photosWithEyes == 0, d.failures > 0 {
            reason = "face detection failed on \(d.failures) of \(d.photosChecked) photos (\(d.lastError ?? "unknown error"))"
        } else if d.photosWithEyes == 0 {
            reason = "no eyes found in \(d.photosChecked) photos"
        } else {
            reason = "eyes found in \(d.photosWithEyes) of \(d.photosChecked) photos, but too few face the camera or line up on the model"
        }
    }
}
#endif

extension FaceRegion {
    /// Distance from the eye opening (the visible eyeball and lash line),
    /// in units of its half size: under 1 on the eye, about 2 at the lid crease.
    public func openingDistance(_ p: SIMD3<Float>) -> Float {
        let d = p - center
        // radii.x is 0.40 x the eye spacing; the opening is about 0.24 x it
        // wide (to each side) and 0.09 x it high.
        let spacing = radii.x / 0.40
        return simd_length(SIMD2(dot(d, across) / (0.24 * spacing), dot(d, up) / (0.09 * spacing)))
    }
}

extension FaceRegions {
    /// Composites the reference photo's colors into the blend inside each
    /// region (0...255 colors, one per point; nil where nothing painted).
    ///
    /// The one photo has its own exposure, white balance and highlights, so
    /// pasted as is the lids come out a different color than the skin around
    /// them. Its color is matched to the blend before the crossfade: a
    /// per-channel gain from the skin around the eye, then off the eye
    /// opening a low-frequency correction (photo detail, blend tone) that
    /// also tames the shiny lids. The eye itself keeps the photo's colors.
    public static func composite(_ regions: [FaceRegion], positions: [SIMD3<Float>],
                                 photo: [SIMD3<Float>?], blend: [SIMD3<Float>?]) -> [SIMD3<Float>?] {
        var out = blend
        guard !regions.isEmpty else { return out }
        // Each point belongs to the region that weighs it most.
        var members = [[Int]](repeating: [], count: regions.count)
        for i in positions.indices where photo[i] != nil {
            var best = 0, bestW: Float = 0
            for (r, region) in regions.enumerated() {
                let w = region.weight(positions[i])
                if w > bestW { bestW = w; best = r }
            }
            if bestW > 0 { members[best].append(i) }
        }
        // By the brightest channel: dark skin has little blue, and still a tone to match.
        func usable(_ c: SIMD3<Float>) -> Bool { c.max() < 245 && c.max() > 30 }
        func luma(_ c: SIMD3<Float>) -> Float { dot(c, SIMD3(0.299, 0.587, 0.114)) }
        for (r, region) in regions.enumerated() where !members[r].isEmpty {
            let idx = members[r]
            let opening = idx.map { region.openingDistance(positions[$0]) }
            // 1. Exposure and white balance, from the skin around the eye.
            var sp = SIMD3<Float>.zero, sb = SIMD3<Float>.zero, n = 0
            for (k, i) in idx.enumerated() where opening[k] > 1.4 {
                guard let p = photo[i], let b = blend[i], usable(p), usable(b) else { continue }
                sp += p; sb += b; n += 1
            }
            let gain = n > 50 ? simd_clamp(sb / sp, SIMD3(repeating: 0.75), SIMD3(repeating: 1.33)) : .one

            // 2. Low frequencies of both off the eye opening, on a 2 mm grid in
            // the region's frame, smoothed to about 6 mm.
            let cell: Float = 0.002
            let half = region.radii / cell
            let dims = SIMD3<Int>(Int(half.x.rounded(.up)) * 2 + 1, Int(half.y.rounded(.up)) * 2 + 1, Int(half.z.rounded(.up)) * 2 + 1)
            func cellOf(_ p: SIMD3<Float>) -> SIMD3<Float> {
                let d = p - region.center
                return SIMD3(dot(d, region.across), dot(d, region.up), dot(d, region.forward)) / cell
                    + SIMD3<Float>(Float(dims.x / 2), Float(dims.y / 2), Float(dims.z / 2))
            }
            let total = dims.x * dims.y * dims.z
            var gp = [SIMD4<Float>](repeating: .zero, count: total), gb = gp
            func flat(_ c: SIMD3<Int>) -> Int? {
                guard c.x >= 0, c.y >= 0, c.z >= 0, c.x < dims.x, c.y < dims.y, c.z < dims.z else { return nil }
                return (c.z * dims.y + c.y) * dims.x + c.x
            }
            for (k, i) in idx.enumerated() where opening[k] > 1.0 {
                guard let p = photo[i], let b = blend[i], usable(p), usable(b),
                      let f = flat(SIMD3<Int>(cellOf(positions[i]).rounded(.down))) else { continue }
                gp[f] += SIMD4(p * gain, 1); gb[f] += SIMD4(b, 1)
            }
            func smooth(_ g: [SIMD4<Float>]) -> [SIMD4<Float>] {
                var a = g
                for axis in 0..<3 {
                    var next = a
                    for z in 0..<dims.z { for y in 0..<dims.y { for x in 0..<dims.x {
                        let c = SIMD3(x, y, z)
                        var s = SIMD4<Float>.zero
                        for o in -1...1 {
                            var q = c; q[axis] += o
                            if let f = flat(q) { s += a[f] }
                        }
                        next[flat(c)!] = s
                    } } }
                    a = next
                }
                return a
            }
            gp = smooth(gp); gb = smooth(gb)

            // Trilinear lookup of the smoothed grids (cell centers at +0.5).
            func low(_ g: [SIMD4<Float>], _ c: SIMD3<Float>) -> SIMD3<Float>? {
                let q = c - 0.5
                let base = SIMD3<Int>(q.rounded(.down)), t = q - q.rounded(.down)
                var s = SIMD4<Float>.zero
                for dz in 0...1 { for dy in 0...1 { for dx in 0...1 {
                    guard let f = flat(base &+ SIMD3(dx, dy, dz)) else { continue }
                    let w = (dx == 1 ? t.x : 1 - t.x) * (dy == 1 ? t.y : 1 - t.y) * (dz == 1 ? t.z : 1 - t.z)
                    s += g[f] * w
                } } }
                return s.w >= 8 ? SIMD3(s.x, s.y, s.z) / s.w : nil
            }
            for (k, i) in idx.enumerated() {
                guard var p = photo[i] else { continue }
                p *= gain
                let c = cellOf(positions[i])
                if opening[k] > 0.7, let lowP = low(gp, c), let lowB = low(gb, c) {
                    // The photo's own shading in the middle, the skin's around it
                    // toward the edge: the blend near the lids is a mix of
                    // blinks and turned eyes, darker than the eye socket is.
                    let strength = 1 - region.weight(positions[i])
                    let ratio = simd_clamp(lowB / simd_max(lowP, SIMD3(repeating: 1)),
                                           SIMD3(repeating: 0.7), SIMD3(repeating: 1.4))
                    p *= SIMD3(repeating: 1) + (ratio - 1) * strength
                    // Shine on the lids and lid margin: compress what rises well
                    // above the skin's tone (the eyeball's catchlight is left alone).
                    let shine = smoothRamp(0.7, 1.1, opening[k])
                    let limit = luma(lowB) * 1.2, l = luma(p)
                    if l > limit {
                        let target = limit + (l - limit) * 0.35
                        p *= 1 + (target / l - 1) * shine
                    }
                }
                let w = region.weight(positions[i])
                if let b = blend[i] { out[i] = p * w + b * (1 - w) } else { out[i] = p }
            }
        }
        return out
    }
}

@inline(__always) func smoothRamp(_ a: Float, _ b: Float, _ x: Float) -> Float {
    let t = simd_clamp((x - a) / (b - a), 0, 1)
    return t * t * (3 - 2 * t)
}
