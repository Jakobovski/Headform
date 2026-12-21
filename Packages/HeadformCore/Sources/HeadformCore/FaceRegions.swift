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
    /// Head turn away from the camera, radians (Vision's estimate).
    public var yaw: Float
}

public enum FaceRegions {
    #if canImport(Vision)
    /// Finds the eyes in a photo. `scale` converts the image's pixels to the
    /// recording's image size (recorded width / image width).
    public static func observe(_ image: RGBAImage, frameIndex: Int, scale: Float) -> EyeObservation? {
        guard let cg = image.cgImage else { return nil }
        let request = VNDetectFaceLandmarksRequest()
        do { try VNImageRequestHandler(cgImage: cg, options: [:]).perform([request]) } catch { return nil }
        guard let face = (request.results ?? []).max(by: { $0.boundingBox.width < $1.boundingBox.width }),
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
        func widest(_ e: Int) -> Float {
            let open = frontal.map { $0.openness[e] }.sorted()
            return open.isEmpty ? 0 : open[min(open.count - 1, open.count * 9 / 10)]
        }
        let wide = [widest(0), widest(1)]
        // One moment for both eyes, so they look the same way: eyes open (close
        // to their widest in this scan) and looking at the camera, the photo
        // that shows the weaker-seen eye best. Relaxed step by step if no
        // photo qualifies.
        var best: (Int, Float)?
        for (open, maxGaze) in [(Float(0.85), Float(0.12)), (0.75, 0.18), (0, 1)] {
            for obs in frontal where (0..<2).allSatisfy({ obs.openness[$0] >= open * wide[$0] && abs(obs.gaze[$0]) <= maxGaze }) {
                let s = min(score(obs, 0), score(obs, 1))
                if s > (best?.1 ?? 0) { best = (obs.frameIndex, s) }
            }
            if best != nil { break }
        }
        guard let (reference, _) = best else { return [] }
        let regions = (0..<2).map { e in
            FaceRegion(name: e == 0 ? "left eye" : "right eye", center: eyes[e], across: across, up: up,
                       forward: forward, radii: radii, referenceFrame: reference)
        }
        return regions
    }
}
