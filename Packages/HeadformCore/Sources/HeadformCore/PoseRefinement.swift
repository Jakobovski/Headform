import Foundation
import simd

/// Re-aligns every depth frame to the model built from the frames before it
/// (frame-to-model ICP: point-to-plane, projective data association, as in
/// KinectFusion), and rejects frames that don't fit.
///
/// Why: ARKit poses relative to a head are only as good as face tracking.
/// Seen from the side the face anchor can be 10-20 cm off, behind the head it
/// doesn't exist, and people move their head while reaching around. Fusing
/// such frames as-is smears geometry and space carving erases real surface.
/// Here the recorded pose is only the starting guess.
public enum PoseRefinement {
    public struct Settings: Sendable {
        /// Use every Nth depth pixel in x and y.
        public var pixelStride = 2
        /// Resolution of the point model used for alignment.
        public var modelVoxel: Float = 0.0025
        public var minDepth: Float = 0.1
        public var maxDepth: Float = 0.6
        /// Of the frame's points that land on known model surface, at least
        /// this share must agree within a few millimeters.
        public var minInlierRatio: Float = 0.75
        public var maxRMS: Float = 0.0025
        public var minInliers = 1500
        /// Bridging into new territory (the other side of the head): a frame
        /// that only partly overlaps the model is still accepted when its fit
        /// is decent and it lands where the phone's own tracked motion says
        /// it should, i.e. alignment only corrected a small drift.
        public var bridgeInlierRatio: Float = 0.45
        public var bridgeMaxRMS: Float = 0.003
        public var bridgeMaxShift: Float = 0.015
        public var bridgeMaxAngle: Float = 0.1
        /// A rejected frame whose fit is at least this good (and agrees with
        /// the recorded motion) still anchors the next frame's starting pose.
        public var trackInlierRatio: Float = 0.4
        /// World-space box (the head, in head-frame scans) that alignment
        /// uses. Outside it, the surface may not move rigidly with the
        /// subject: shoulders stay put while the head turns.
        public var regionMin: SIMD3<Float>?
        public var regionMax: SIMD3<Float>?
        public init() {}
    }

    public struct Result: Sendable {
        public var poses: [simd_float4x4]
        public var accepted: [Bool]
        public var score: [Float]
        public var rmsMM: [Float]
        public var acceptedCount: Int { accepted.filter { $0 }.count }
    }

    /// - Parameters:
    ///   - initialPoses: recorded camera-to-world poses, one per frame.
    ///   - loadFrame: returns frame `i`'s depth and depth intrinsics (fx, fy, cx, cy).
    public static func refine(initialPoses: [simd_float4x4],
                              settings: Settings = .init(),
                              progress: (Double) -> Void = { _ in },
                              loadFrame: (Int) throws -> (DepthFrame, SIMD4<Float>)) rethrows -> Result {
        let n = initialPoses.count
        var settings = settings
        let env = ProcessInfo.processInfo.environment
        if let v = env["HEADFORM_ALIGN_MIN_INLIER"].flatMap(Float.init) { settings.minInlierRatio = v }
        if let v = env["HEADFORM_ALIGN_BRIDGE"].flatMap(Float.init) { settings.bridgeInlierRatio = v }
        var poses = initialPoses
        var tracked = [Bool](repeating: false, count: n)
        var shifts = [Float](repeating: 0, count: n), angles = [Float](repeating: 0, count: n)
        var accepted = [Bool](repeating: false, count: n)
        var scores = [Float](repeating: 0, count: n)
        var rmss = [Float](repeating: 0, count: n)
        guard n > 0 else { return Result(poses: [], accepted: [], score: [], rmsMM: []) }

        let debug = ProcessInfo.processInfo.environment["HEADFORM_DEBUG_ALIGN"] != nil
        var model = PointModel(voxel: settings.modelVoxel, regionMin: settings.regionMin, regionMax: settings.regionMax)
        let first = try loadFrame(0)
        let f0 = FrameMaps(depth: first.0, intrinsics: first.1, settings: settings)
        model.add(f0, pose: poses[0])
        accepted[0] = true
        scores[0] = 1

        /// Aligns frame `i` starting from `prior` (where the recorded motion
        /// says it is, relative to an aligned neighbor) and the other
        /// `candidates`. Accepts it into the model when it fits.
        func attempt(_ i: Int, _ frame: FrameMaps, prior: simd_float4x4, candidates: [simd_float4x4],
                     relocalize: Bool) -> Bool {
            model.prepare()
            var best = (pose: prior, score: Float(-1), rms: Float(1))
            for c in [prior] + candidates {
                let r = align(frame, model: model, start: c, levels: 1, settings: settings)
                if r.score > best.score { best = r }
                if r.score > 0.85 { break }
            }
            if relocalize && best.score < 0.6 {
                // Lost: try poses from earlier in the recording (relocalization).
                let step = max(1, keyPoses.count / 16)
                for c in stride(from: 0, to: keyPoses.count, by: step).map({ keyPoses[$0] }) {
                    let r = align(frame, model: model, start: c, levels: 1, settings: settings)
                    if r.score > best.score { best = r }
                }
            }
            let refined = align(frame, model: model, start: best.pose, levels: 3, settings: settings)
            scores[i] = refined.score
            rmss[i] = refined.rms * 1000
            let delta = prior.inverse * refined.pose
            let shift = length(SIMD3(delta.columns.3.x, delta.columns.3.y, delta.columns.3.z))
            let angle = acos(min(1, max(-1, (delta.columns.0.x + delta.columns.1.y + delta.columns.2.z - 1) / 2)))
            shifts[i] = shift * 1000; angles[i] = angle * 180 / .pi
            let strong = refined.score >= settings.minInlierRatio && refined.rms <= settings.maxRMS
            let bridged = refined.score >= settings.bridgeInlierRatio && refined.rms <= settings.bridgeMaxRMS
                && shift <= settings.bridgeMaxShift && angle <= settings.bridgeMaxAngle
            guard strong || bridged else {
                // Not fused, but a decent fit that agrees with the recorded
                // motion still tells where the frame is: chain the next
                // frame's prior from it, so a run of rejected frames (a
                // gap, a face or hair that fits loosely) doesn't drift off.
                if refined.score >= settings.trackInlierRatio && refined.rms <= settings.bridgeMaxRMS
                    && shift <= settings.bridgeMaxShift && angle <= settings.bridgeMaxAngle {
                    poses[i] = refined.pose
                    tracked[i] = true
                }
                return false
            }
            poses[i] = refined.pose
            accepted[i] = true
            model.add(frame, pose: refined.pose)
            return true
        }
        /// Frame `i`'s pose predicted from frame `j`'s by the recorded relative motion.
        func predicted(_ i: Int, from j: Int) -> simd_float4x4 {
            poses[j] * initialPoses[j].inverse * initialPoses[i]
        }

        // Pass 1, forward: each frame against the model of the frames before it.
        var lastGood = poses[0]
        var keyPoses: [simd_float4x4] = [poses[0]]
        for i in 1..<n {
            let (depth, k) = try loadFrame(i)
            let frame = FrameMaps(depth: depth, intrinsics: k, settings: settings)
            let prior = predicted(i, from: i - 1)
            if frame.points.count >= settings.minInliers,
               attempt(i, frame, prior: prior, candidates: [initialPoses[i], lastGood], relocalize: true) {
                lastGood = poses[i]
                if i % 8 == 0 { keyPoses.append(poses[i]) }
            } else if !tracked[i] {
                poses[i] = prior
            }
            if debug { log(1, i, frame.points.count) }
            progress(Double(i + 1) / Double(n) * 0.6)
        }

        // Passes 2 and 3: retry rejected frames against the full model,
        // forward then backward, growing inward from each aligned neighbor.
        // A gap the forward pass couldn't cross is often reachable from its
        // far side, and the model now covers what later frames saw.
        for (pass, order) in [(2, Array(1..<n)), (3, Array((0..<(n - 1)).reversed()))] {
            let step = pass == 2 ? -1 : 1
            for i in order where !accepted[i] && accepted[i + step] {
                let (depth, k) = try loadFrame(i)
                let frame = FrameMaps(depth: depth, intrinsics: k, settings: settings)
                guard frame.points.count >= settings.minInliers else { continue }
                let prior = predicted(i, from: i + step)
                _ = attempt(i, frame, prior: prior, candidates: [], relocalize: false)
                if debug { log(pass, i, frame.points.count) }
            }
            progress(pass == 2 ? 0.8 : 1)
        }
        // Rejected frames keep a pose chained from the nearest aligned frame
        // (only used for diagnostics; they are not fused).
        for i in 1..<n where !accepted[i] { poses[i] = predicted(i, from: i - 1) }

        func log(_ pass: Int, _ i: Int, _ count: Int) {
            FileHandle.standardError.write(String(format: "align %4d pts %6d score %.2f rms %.1fmm %@ pass %d shift %.1fmm %.1fdeg\n",
                i, count, scores[i], rmss[i], accepted[i] ? "OK" : "--", pass, shifts[i], angles[i]).data(using: .utf8)!)
        }
        return Result(poses: poses, accepted: accepted, score: scores, rmsMM: rmss)
    }

    // MARK: - Frame data

    struct FrameMaps {
        let gridWidth: Int
        let gridHeight: Int
        /// Intrinsics in grid pixels.
        let fx: Float, fy: Float, cx: Float, cy: Float
        /// Camera-space points with a valid normal, and their grid pixel.
        var points: [SIMD3<Float>] = []
        var pixels: [Int32] = []

        init(depth: DepthFrame, intrinsics k: SIMD4<Float>, settings: Settings) {
            let s = settings.pixelStride
            gridWidth = depth.width / s
            gridHeight = depth.height / s
            fx = k.x / Float(s); fy = k.y / Float(s); cx = (k.z - 0.5) / Float(s); cy = (k.w - 0.5) / Float(s)   // pixel centers at +0.5
            let gw = gridWidth, gh = gridHeight
            var grid = [SIMD3<Float>](repeating: SIMD3(.nan, .nan, .nan), count: gw * gh)
            for gy in 0..<gh {
                for gx in 0..<gw {
                    let d = depth.depth[(gy * s) * depth.width + gx * s]
                    guard d > settings.minDepth && d < settings.maxDepth else { continue }
                    grid[gy * gw + gx] = SIMD3((Float(gx) - cx) / fx * d, -(Float(gy) - cy) / fy * d, -d)
                }
            }
            for gy in 1..<(gh - 1) {
                for gx in 1..<(gw - 1) {
                    let i = gy * gw + gx
                    let p = grid[i]
                    guard !p.x.isNaN else { continue }
                    let l = grid[i - 1], r = grid[i + 1], u = grid[i - gw], dn = grid[i + gw]
                    guard !l.x.isNaN, !r.x.isNaN, !u.x.isNaN, !dn.x.isNaN else { continue }
                    let dx = r - l, dy = dn - u
                    // Depth discontinuities ("flying pixels") have no reliable normal.
                    guard length(dx) < 0.02, length(dy) < 0.02 else { continue }
                    points.append(p)
                    pixels.append(Int32(i))
                }
            }
        }
    }

    // MARK: - Model

    struct PointModel {
        let voxel: Float
        private var cells: [Int64: Cell] = [:]
        private(set) var positions: [SIMD3<Float>] = []
        private(set) var normals: [SIMD3<Float>] = []
        private var dirty = true

        struct Cell { var p: SIMD3<Float>; var n: SIMD3<Float>; var w: Float }

        let regionMin: SIMD3<Float>?
        let regionMax: SIMD3<Float>?

        init(voxel: Float, regionMin: SIMD3<Float>? = nil, regionMax: SIMD3<Float>? = nil) {
            self.voxel = voxel
            self.regionMin = regionMin
            self.regionMax = regionMax
        }

        mutating func add(_ frame: FrameMaps, pose: simd_float4x4) {
            // Normals from the frame grid, recomputed here in world space.
            var grid = [Int32: SIMD3<Float>]()
            grid.reserveCapacity(frame.points.count)
            for (p, px) in zip(frame.points, frame.pixels) { grid[px] = p }
            let r = simd_float3x3(SIMD3(pose.columns.0.x, pose.columns.0.y, pose.columns.0.z),
                                  SIMD3(pose.columns.1.x, pose.columns.1.y, pose.columns.1.z),
                                  SIMD3(pose.columns.2.x, pose.columns.2.y, pose.columns.2.z))
            let t = SIMD3(pose.columns.3.x, pose.columns.3.y, pose.columns.3.z)
            let gw = Int32(frame.gridWidth)
            for (k, (p, px)) in zip(frame.points, frame.pixels).enumerated() where k % 2 == 0 {
                guard let l = grid[px - 1], let rr = grid[px + 1], let u = grid[px - gw], let d = grid[px + gw] else { continue }
                var nrm = normalize(cross(rr - l, d - u))
                if dot(nrm, -p) < 0 { nrm = -nrm }
                guard !nrm.x.isNaN else { continue }
                let wp = r * p + t, wn = r * nrm
                if let lo = regionMin, let hi = regionMax, any(wp .< lo) || any(wp .> hi) { continue }
                let c = SIMD3<Int64>(Int64((wp.x / voxel).rounded(.down)), Int64((wp.y / voxel).rounded(.down)), Int64((wp.z / voxel).rounded(.down)))
                let key = (c.x + 1 << 20) << 42 | (c.y + 1 << 20) << 21 | (c.z + 1 << 20)
                if var cell = cells[key] {
                    guard cell.w < 20 else { continue }
                    cell.p += wp; cell.n += wn; cell.w += 1
                    cells[key] = cell
                } else {
                    cells[key] = Cell(p: wp, n: wn, w: 1)
                }
            }
            dirty = true
        }

        mutating func prepare() {
            guard dirty else { return }
            positions.removeAll(keepingCapacity: true)
            normals.removeAll(keepingCapacity: true)
            // In key order: dictionary order changes from run to run, and
            // with it which point wins a pixel, which made alignment (and
            // how many frames it kept) vary between identical runs.
            for key in cells.keys.sorted() {
                let cell = cells[key]!
                let n = cell.n / cell.w
                let len = length(n)
                guard len > 0.3 else { continue }   // inconsistent normals: noise
                positions.append(cell.p / cell.w)
                normals.append(n / len)
            }
            dirty = false
        }
    }

    // MARK: - Alignment

    /// Model points rendered into the frame's grid (nearest surface wins).
    private static func render(_ model: PointModel, pose: simd_float4x4, frame: FrameMaps)
        -> (positions: [SIMD3<Float>], normals: [SIMD3<Float>], valid: [Bool]) {
        let gw = frame.gridWidth, gh = frame.gridHeight
        var zbuf = [Float](repeating: .infinity, count: gw * gh)
        var index = [Int32](repeating: -1, count: gw * gh)
        let inv = pose.inverse
        let r = simd_float3x3(SIMD3(inv.columns.0.x, inv.columns.0.y, inv.columns.0.z),
                              SIMD3(inv.columns.1.x, inv.columns.1.y, inv.columns.1.z),
                              SIMD3(inv.columns.2.x, inv.columns.2.y, inv.columns.2.z))
        let t = SIMD3(inv.columns.3.x, inv.columns.3.y, inv.columns.3.z)
        for k in 0..<model.positions.count {
            let q = r * model.positions[k] + t
            let z = -q.z
            guard z > 0.05, dot(r * model.normals[k], -q) > 0 else { continue }
            let u = Int((frame.fx * q.x / z + frame.cx).rounded())
            let v = Int((-frame.fy * q.y / z + frame.cy).rounded())
            guard u >= 0, v >= 0, u < gw, v < gh else { continue }
            let i = v * gw + u
            if z < zbuf[i] { zbuf[i] = z; index[i] = Int32(k) }
        }
        // The model is coarser than the pixel grid: fill single-pixel gaps.
        var filled = index
        for v in 1..<(gh - 1) {
            for u in 1..<(gw - 1) where index[v * gw + u] < 0 {
                let i = v * gw + u
                for j in [i - 1, i + 1, i - gw, i + gw] where index[j] >= 0 { filled[i] = index[j]; break }
            }
        }
        var positions = [SIMD3<Float>](repeating: .zero, count: gw * gh)
        var normals = [SIMD3<Float>](repeating: .zero, count: gw * gh)
        var valid = [Bool](repeating: false, count: gw * gh)
        for i in 0..<(gw * gh) where filled[i] >= 0 {
            positions[i] = model.positions[Int(filled[i])]
            normals[i] = model.normals[Int(filled[i])]
            valid[i] = true
        }
        return (positions, normals, valid)
    }

    private static func align(_ frame: FrameMaps, model: PointModel, start: simd_float4x4, levels: Int,
                              settings: Settings) -> (pose: simd_float4x4, score: Float, rms: Float) {
        let schedule: [(step: Int, iterations: Int, gate: Float)] = [(9, 6, 0.03), (3, 6, 0.012), (1, 8, 0.005)]
        var pose = start
        var score: Float = 0, rms: Float = 1
        for level in schedule.prefix(levels) {
            for _ in 0..<level.iterations {
                let target = render(model, pose: pose, frame: frame)
                let r = simd_float3x3(SIMD3(pose.columns.0.x, pose.columns.0.y, pose.columns.0.z),
                                      SIMD3(pose.columns.1.x, pose.columns.1.y, pose.columns.1.z),
                                      SIMD3(pose.columns.2.x, pose.columns.2.y, pose.columns.2.z))
                let t = SIMD3(pose.columns.3.x, pose.columns.3.y, pose.columns.3.z)
                var ata = [Double](repeating: 0, count: 36)
                var atb = [Double](repeating: 0, count: 6)
                var overlap = 0, inliers = 0
                var sq: Double = 0
                for k in stride(from: 0, to: frame.points.count, by: level.step) {
                    let px = Int(frame.pixels[k])
                    guard target.valid[px] else { continue }
                    overlap += 1
                    let q = r * frame.points[k] + t
                    let nrm = target.normals[px]
                    let res = dot(q - target.positions[px], nrm)
                    guard abs(res) < level.gate else { continue }
                    inliers += 1
                    sq += Double(res * res)
                    let a = cross(q, nrm)
                    let j: [Double] = [Double(a.x), Double(a.y), Double(a.z), Double(nrm.x), Double(nrm.y), Double(nrm.z)]
                    // Huber weight.
                    let w = Double(min(1, level.gate * 0.3 / max(abs(res), 1e-9)))
                    for row in 0..<6 {
                        atb[row] -= w * j[row] * Double(res)
                        for col in row..<6 { ata[row * 6 + col] += w * j[row] * j[col] }
                    }
                }
                let minCount = max(150, settings.minInliers / level.step)
                guard inliers >= minCount / 10 else { return (pose, 0, 1) }
                for row in 0..<6 { for col in 0..<row { ata[row * 6 + col] = ata[col * 6 + row] } }
                for d in 0..<6 { ata[d * 6 + d] += 1e-6 }
                guard let x = solve6(ata, atb) else { return (pose, 0, 1) }
                pose = twist(x) * pose
                let coverage = min(1, Float(inliers) / Float(minCount))
                score = Float(inliers) / Float(max(overlap, 1)) * coverage
                rms = Float((sq / Double(max(inliers, 1))).squareRoot())
            }
        }
        return (pose, score, rms)
    }

    /// Twist (rotation vector, translation) to a rigid transform.
    static func twist(_ x: [Double]) -> simd_float4x4 {
        let w = SIMD3<Float>(Float(x[0]), Float(x[1]), Float(x[2]))
        let theta = length(w)
        var rot = matrix_identity_float3x3
        if theta > 1e-9 {
            rot = simd_float3x3(simd_quatf(angle: theta, axis: w / theta))
        }
        var m = matrix_identity_float4x4
        m.columns.0 = SIMD4(rot.columns.0, 0)
        m.columns.1 = SIMD4(rot.columns.1, 0)
        m.columns.2 = SIMD4(rot.columns.2, 0)
        m.columns.3 = SIMD4(Float(x[3]), Float(x[4]), Float(x[5]), 1)
        return m
    }

    /// Solves the symmetric positive definite 6x6 system by Cholesky.
    static func solve6(_ a: [Double], _ b: [Double]) -> [Double]? {
        var l = [Double](repeating: 0, count: 36)
        for i in 0..<6 {
            for j in 0...i {
                var sum = a[i * 6 + j]
                for k in 0..<j { sum -= l[i * 6 + k] * l[j * 6 + k] }
                if i == j {
                    guard sum > 0 else { return nil }
                    l[i * 6 + i] = sum.squareRoot()
                } else {
                    l[i * 6 + j] = sum / l[j * 6 + j]
                }
            }
        }
        var y = [Double](repeating: 0, count: 6)
        for i in 0..<6 {
            var sum = b[i]
            for k in 0..<i { sum -= l[i * 6 + k] * y[k] }
            y[i] = sum / l[i * 6 + i]
        }
        var x = [Double](repeating: 0, count: 6)
        for i in stride(from: 5, through: 0, by: -1) {
            var sum = y[i]
            for k in (i + 1)..<6 { sum -= l[k * 6 + i] * x[k] }
            x[i] = sum / l[i * 6 + i]
        }
        return x
    }
}
