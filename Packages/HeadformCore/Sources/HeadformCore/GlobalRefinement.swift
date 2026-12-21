#if canImport(Metal)
import Foundation
import simd

/// Aligns every frame to one global model: the TSDF fused from all of them.
///
/// Sequential frame-to-model ICP (PoseRefinement) works against a coarse
/// point model that grows as it goes, so it can't get much below a
/// millimeter and it drifts: when the scan comes back to an area, the
/// layers disagree, and fusing them leaves cracked, lumpy skin.
///
/// Here, in a few outer rounds: fuse a medium-resolution TSDF from the
/// current poses, then align each frame directly to its signed distance
/// field (residual = SDF at the point, Jacobian from the SDF gradient,
/// Gauss-Newton with a Huber weight), all frames against the same model.
/// Trilinear sampling makes it sub-voxel. Re-fuse and repeat: coordinate
/// descent on the whole set of poses, a light bundle adjustment.
public enum GlobalRefinement {
    public struct Settings: Sendable {
        public var voxelSize: Float = 0.0015
        public var truncationVoxels: Float = 4
        public var rounds = 3
        public var iterations = 8
        public var pixelStride = 2
        /// Huber threshold on the SDF residual (meters).
        public var huber: Float = 0.0015
        /// Voxels with less fused weight count as unobserved.
        public var minWeight: Float = 2
        /// Largest dimension of the volume; the voxel grows to fit.
        public var maxDimension = 256
        /// "recorded": start from the recorded poses, all frames.
        /// "icp": from the frame-by-frame alignment's kept frames.
        public var start = "icp"
        /// Weight cap of the reference volume (Float16, so keep it modest).
        public var maxWeight: Float = 1000
        /// Share of frames with the worst final residual to leave out.
        public var dropWorst: Float = 0
        public init() {}
    }

    public struct Result: Sendable {
        public var poses: [simd_float4x4]
        /// Mean absolute SDF residual (mm) of the frames against the model
        /// fused from them, at the start of each round and after the last.
        public var meanResidualMM: [Float]
        /// Per frame, after the last round (mm); infinity when unused.
        public var frameResidualMM: [Float]
    }

    public static func refine(poses initial: [simd_float4x4], use: [Bool],
                              regionMin: SIMD3<Float>, regionMax: SIMD3<Float>,
                              fusion: MetalTSDFVolume.Settings, settings: Settings = .init(),
                              progress: (Double) -> Void = { _ in },
                              loadFrame: (Int) throws -> (DepthFrame, SIMD4<Float>)) throws -> Result {
        let n = initial.count
        var poses = initial
        let side = (regionMax - regionMin).max()
        let voxel = max(settings.voxelSize, side / Float(settings.maxDimension))
        let dim = Int((side / voxel).rounded(.up))
        let origin = (regionMin + regionMax) / 2 - Float(dim) * voxel / 2
        let trunc = voxel * settings.truncationVoxels
        var means: [Float] = []
        var frameRes = [Float](repeating: .infinity, count: n)
        let indices = (0..<n).filter { use[$0] }
        // Every frame should count the same in the reference model: with
        // the usual weight cap the last ~100 frames would outweigh the rest.
        var fusion = fusion
        if let v = ProcessInfo.processInfo.environment["HEADFORM_GLOBAL_MAXW"].flatMap(Float.init) { fusion.maxWeight = v }
        else { fusion.maxWeight = settings.maxWeight }

        // Progress within a round: fusing is the quick part, aligning the slow one.
        let total = Double(settings.rounds + 1), frameCount = Double(max(indices.count, 1))
        progress(0)
        for round in 0...settings.rounds {
            let volume = try MetalTSDFVolume(dimension: dim, voxelSize: voxel, origin: origin,
                                             truncation: trunc, settings: fusion)
            for (k, i) in indices.enumerated() {
                let (d, intr) = try loadFrame(i)
                volume.integrate(d, cameraToWorld: poses[i], depthIntrinsics: intr)
                if k % 32 == 31 {
                    volume.waitUntilCompleted()
                    progress((Double(round) + 0.25 * Double(k + 1) / frameCount) / total)
                }
            }
            volume.waitUntilCompleted()
            // Frames are loaded serially (the loader may not be thread
            // safe), then aligned in parallel in batches.
            let last = round == settings.rounds
            var sum: Double = 0, count = 0
            try volume.withGrid { grid in
                let sdf = SDFSampler(grid: grid, truncation: trunc, minWeight: settings.minWeight)
                let batch = 32
                for start in stride(from: 0, to: indices.count, by: batch) {
                    let ids = Array(indices[start..<min(start + batch, indices.count)])
                    let frames = try ids.map { try loadFrame($0) }
                    var out = [(simd_float4x4, Float, Int, Float)](repeating: (matrix_identity_float4x4, 0, 0, 0), count: ids.count)
                    out.withUnsafeMutableBufferPointer { buf in
                        DispatchQueue.concurrentPerform(iterations: ids.count) { k in
                            let pts = points(frames[k].0, frames[k].1, stride: settings.pixelStride, fusion: fusion)
                            buf[k] = align(pts, sdf: sdf, start: poses[ids[k]],
                                           iterations: last ? 0 : settings.iterations, huber: settings.huber)
                        }
                    }
                    for (k, i) in ids.enumerated() {
                        // Residuals are measured against this round's model
                        // at the pose the frame had when it was fused.
                        if !last { poses[i] = out[k].0 }
                        frameRes[i] = out[k].3 * 1000
                        sum += Double(out[k].3) * Double(out[k].2); count += out[k].2
                    }
                    progress((Double(round) + 0.25 + 0.75 * Double(start + ids.count) / frameCount) / total)
                }
            }
            if !last { anchor(&poses, to: initial, indices) }
            means.append(Float(sum / Double(max(count, 1))) * 1000)
            progress(Double(round + 1) / Double(settings.rounds + 1))
        }
        return Result(poses: poses, meanResidualMM: means, frameResidualMM: frameRes)
    }

    /// Aligning every frame to a model fused from the same frames leaves
    /// the set free to drift as a whole (slowly, round by round). Take out
    /// the average correction relative to the starting poses, so the model
    /// stays where they put it (crop boxes are defined in that frame).
    static func anchor(_ poses: inout [simd_float4x4], to initial: [simd_float4x4], _ indices: [Int]) {
        guard !indices.isEmpty else { return }
        var q = SIMD4<Float>.zero, t = SIMD3<Float>.zero
        var ref: simd_quatf?
        for i in indices {
            let c = poses[i] * initial[i].inverse
            var cq = simd_quatf(simd_float3x3(SIMD3(c.columns.0.x, c.columns.0.y, c.columns.0.z),
                                              SIMD3(c.columns.1.x, c.columns.1.y, c.columns.1.z),
                                              SIMD3(c.columns.2.x, c.columns.2.y, c.columns.2.z)))
            if let r = ref, dot(r.vector, cq.vector) < 0 { cq = simd_quatf(vector: -cq.vector) }
            ref = ref ?? cq
            q += cq.vector
            t += SIMD3(c.columns.3.x, c.columns.3.y, c.columns.3.z)
        }
        var mean = simd_float4x4(simd_quatf(vector: normalize(q)))
        mean.columns.3 = SIMD4(t / Float(indices.count), 1)
        let fix = mean.inverse
        for i in indices { poses[i] = fix * poses[i] }
    }

    /// Camera-space points of a depth frame, skipping depth discontinuities.
    static func points(_ depth: DepthFrame, _ k: SIMD4<Float>, stride s: Int,
                       fusion: MetalTSDFVolume.Settings) -> [SIMD3<Float>] {
        var out: [SIMD3<Float>] = []
        out.reserveCapacity(depth.width * depth.height / (s * s))
        let w = depth.width
        for y in Swift.stride(from: 1, to: depth.height - 1, by: s) {
            for x in Swift.stride(from: 1, to: w - 1, by: s) {
                let i = y * w + x
                let d = depth.depth[i]
                guard d > fusion.minDepth, d < fusion.maxDepth else { continue }
                var lo = d, hi = d
                for j in [i - 1, i + 1, i - w, i + w] { lo = min(lo, depth.depth[j]); hi = max(hi, depth.depth[j]) }
                guard hi - lo < fusion.edgeThreshold * d else { continue }
                // Pixel centers at +0.5, as fusion samples them: half a pixel
                // apart, every frame lands beside the model it is aligned to,
                // and a walk around the head drifts.
                out.append(SIMD3((Float(x) + 0.5 - k.z) / k.x * d, -(Float(y) + 0.5 - k.w) / k.y * d, -d))
            }
        }
        return out
    }

    /// Levenberg-Marquardt on the SDF residual. A step is kept only if it
    /// lowers the robust cost, where a point that leaves the observed band
    /// costs as much as a residual at the band's edge (otherwise a frame
    /// could "improve" by sliding off the model). Returns the pose, the mean
    /// absolute residual there, and how many points were measured.
    static func align(_ pts: [SIMD3<Float>], sdf: SDFSampler, start: simd_float4x4,
                      iterations: Int, huber: Float) -> (simd_float4x4, Float, Int, Float) {
        func split(_ pose: simd_float4x4) -> (simd_float3x3, SIMD3<Float>) {
            (simd_float3x3(SIMD3(pose.columns.0.x, pose.columns.0.y, pose.columns.0.z),
                           SIMD3(pose.columns.1.x, pose.columns.1.y, pose.columns.1.z),
                           SIMD3(pose.columns.2.x, pose.columns.2.y, pose.columns.2.z)),
             SIMD3(pose.columns.3.x, pose.columns.3.y, pose.columns.3.z))
        }
        func rho(_ r: Float) -> Double {
            let a = abs(r)
            return Double(a <= huber ? 0.5 * a * a : huber * (a - 0.5 * huber))
        }
        let outside = rho(sdf.truncation)
        /// Robust cost over the points valid at the start pose.
        func cost(_ pose: simd_float4x4, _ which: [Int]) -> Double {
            let (r, t) = split(pose)
            var c: Double = 0
            for k in which {
                if let (res, _) = sdf.sample(r * pts[k] + t) { c += rho(res) } else { c += outside }
            }
            return c
        }
        var (r0, t0) = split(start)
        var valid: [Int] = []
        var absSum: Double = 0
        for k in pts.indices {
            if let (res, _) = sdf.sample(r0 * pts[k] + t0) { valid.append(k); absSum += Double(abs(res)) }
        }
        let startMean = valid.isEmpty ? 0 : Float(absSum / Double(valid.count))
        guard valid.count >= 500 else { return (start, startMean, valid.count, startMean) }
        var pose = start
        var current = cost(pose, valid)
        var lambda = 1e-3
        for _ in 0..<iterations {
            (r0, t0) = split(pose)
            var ata = [Double](repeating: 0, count: 36), atb = [Double](repeating: 0, count: 6)
            for k in valid {
                let q = r0 * pts[k] + t0
                guard let (res, g) = sdf.sample(q) else { continue }
                let a = cross(q, g)
                let j = (Double(a.x), Double(a.y), Double(a.z), Double(g.x), Double(g.y), Double(g.z))
                let jv = [j.0, j.1, j.2, j.3, j.4, j.5]
                let w = Double(min(1, huber / max(abs(res), 1e-9)))
                for row in 0..<6 {
                    atb[row] -= w * jv[row] * Double(res)
                    for col in row..<6 { ata[row * 6 + col] += w * jv[row] * jv[col] }
                }
            }
            for row in 0..<6 { for col in 0..<row { ata[row * 6 + col] = ata[col * 6 + row] } }
            var improved = false
            for _ in 0..<4 {
                var damped = ata
                for d in 0..<6 { damped[d * 6 + d] *= 1 + lambda; damped[d * 6 + d] += 1e-12 }
                guard let x = PoseRefinement.solve6(damped, atb) else { break }
                let candidate = PoseRefinement.twist(x) * pose
                let c = cost(candidate, valid)
                if c < current {
                    pose = candidate; current = c; lambda = max(1e-4, lambda / 3); improved = true
                    break
                }
                lambda *= 10
            }
            if !improved { break }
        }
        (r0, t0) = split(pose)
        absSum = 0
        var count = 0
        for k in pts.indices {
            if let (res, _) = sdf.sample(r0 * pts[k] + t0) { count += 1; absSum += Double(abs(res)) }
        }
        return (pose, Float(absSum / Double(max(count, 1))), count, startMean)
    }

    /// Trilinear signed distance (meters) and its gradient, only inside
    /// the observed band around the surface.
    struct SDFSampler: @unchecked Sendable {
        let grid: TSDFGrid
        let truncation: Float
        let minWeight: Float

        func sample(_ p: SIMD3<Float>) -> (Float, SIMD3<Float>)? {
            let n = grid.dimension
            let g = (p - grid.origin) / grid.voxelSize - 0.5
            let f = floor(g)
            let x0 = Int(f.x), y0 = Int(f.y), z0 = Int(f.z)
            guard x0 >= 0, y0 >= 0, z0 >= 0, x0 < n - 1, y0 < n - 1, z0 < n - 1 else { return nil }
            let fr = g - f
            var v = SIMD8<Float>()
            for c in 0..<8 {
                let x = x0 + (c & 1), y = y0 + (c >> 1 & 1), z = z0 + (c >> 2)
                let i = ((z * n + y) * n + x) * 2
                let wgt = Float(grid.voxels[i + 1])
                guard wgt >= minWeight else { return nil }
                let s = Float(grid.voxels[i])
                guard abs(s) < 0.95 else { return nil }
                v[c] = s
            }
            let (fx, fy, fz) = (fr.x, fr.y, fr.z)
            let c00 = v[0] + (v[1] - v[0]) * fx, c10 = v[2] + (v[3] - v[2]) * fx
            let c01 = v[4] + (v[5] - v[4]) * fx, c11 = v[6] + (v[7] - v[6]) * fx
            let c0 = c00 + (c10 - c00) * fy, c1 = c01 + (c11 - c01) * fy
            let value = c0 + (c1 - c0) * fz
            // Analytic gradient of the trilinear interpolant.
            let dx = ((v[1] - v[0]) * (1 - fy) + (v[3] - v[2]) * fy) * (1 - fz)
                   + ((v[5] - v[4]) * (1 - fy) + (v[7] - v[6]) * fy) * fz
            let dy = (c10 - c00) * (1 - fz) + (c11 - c01) * fz
            let dz = c1 - c0
            let scale = truncation / grid.voxelSize
            return (value * truncation, SIMD3(dx, dy, dz) * scale)
        }
    }
}
#endif
