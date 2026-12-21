#if canImport(Metal)
import Foundation
import simd

/// Aligns a whole-head scan: someone walks the phone around a head, and for
/// most of the way ARKit can't see the face.
///
/// What the recording gives, and how far each part can be trusted:
/// - The face anchor, when the face is seen nearly head-on, places the phone
///   relative to the head to a few millimeters. Side-on it is centimeters off.
/// - World tracking gives smooth phone motion, but it can jump by meters
///   while it settles in the first seconds.
/// - The head is not still in the world: it drifts and nods by centimeters
///   over a few minutes.
///
/// So: start from the head-on face frames and refine those into a model.
/// Then walk outward from them in time, frame by frame, aligning each frame
/// to the signed distance field of everything aligned so far (coarse, then
/// fine), with the phone's own motion as the starting guess only. A frame
/// that doesn't fit is not fused, and the walk goes on past it on the phone's
/// motion, so views with no usable depth (phone too close to the hair) don't
/// end it. Short stretches go first; the longest one, around the back, last
/// and from both ends at once, so the two halves meet on one model. Global
/// refinement then spreads what is left over all frames.
public enum HeadTracking {
    public struct Settings: Sendable {
        /// The face anchor counts as head-on within this angle, in yaw and pitch (radians).
        public var headOn: Float = 0.5
        /// Phone motion faster than this between frames is a world-tracking jump (m/s).
        public var jumpSpeed: Float = 2
        public var coarseVoxel: Float = 0.003
        public var coarseTruncationVoxels: Float = 7
        public var pixelStride = 3
        /// Fewest points to align a frame on, as a share of the depth pixels sampled.
        public var minPointShare: Float = 0.035
        /// Share of the frame's points on the head that must land on known surface.
        public var minOverlap: Float = 0.35
        /// Largest accepted residual, as a multiple of the face frames' median.
        public var maxResidualRatio: Float = 1.6
        /// How far alignment may move a frame from where the phone's motion
        /// puts it: a base, and an allowance per second since the last frame that fit.
        public var maxShift: Float = 0.012
        public var maxShiftPerSecond: Float = 0.01
        public var maxAngle: Float = 0.08
        public var maxAnglePerSecond: Float = 0.06
        /// A frame that lands almost entirely on the model and fits it closely
        /// may move further: the person moved their head while the walk had
        /// lost it.
        public var strongOverlap: Float = 0.75
        public var strongPointShare: Float = 0.12
        public var strongMaxShift: Float = 0.08
        public var strongMaxAngle: Float = 0.45
        /// Align and fuse about this many frames, evenly spread in time, plus
        /// every frame with a photo. A whole-head recording has thousands, a
        /// few millimeters apart; more of them cost time, not detail.
        public var targetFrames = HeadFrames.target
        public init() {}
    }

    public struct Result: Sendable {
        public var poses: [simd_float4x4]
        /// Frames that fit the model; only these should be fused.
        public var accepted: [Bool]
        public var residualMM: [Float]
        public var meanResidualMM: [Float]
        /// Frames placed by the face anchor to start with.
        public var anchorCount: Int
        /// Frames looked at (the rest are skipped, see `targetFrames`).
        public var considered: [Bool]
        public var acceptedCount: Int { accepted.filter { $0 }.count }
    }

    /// Starting poses (camera to head) from the raw ARKit data, and which of
    /// them come from a head-on face. nil when the recording lacks the raw
    /// data or never sees the face head-on.
    static func startingPoses(_ frames: [CaptureFrame], settings: Settings) -> (poses: [simd_float4x4], anchored: [Bool], segment: [Int])? {
        let n = frames.count
        guard n > 1 else { return nil }
        let camera = frames.map { $0.cameraInWorld.flatMap(simd_float4x4.init(flat:)) }
        let face = frames.map { $0.faceInWorld.flatMap(simd_float4x4.init(flat:)) }
        guard camera.allSatisfy({ $0 != nil }) else { return nil }

        // World tracking is continuous within a segment.
        var segment = [Int](repeating: 0, count: n)
        for i in 1..<n {
            let d = simd_distance(camera[i]!.columns.3, camera[i - 1]!.columns.3)
            let dt = Float(max(frames[i].timestamp - frames[i - 1].timestamp, 1e-3))
            segment[i] = segment[i - 1] + (d > 0.05 && d / dt > settings.jumpSpeed ? 1 : 0)
        }
        var anchored = [Bool](repeating: false, count: n)
        for i in 0..<n {
            guard let f = face[i] else { continue }
            let e = (f.inverse * camera[i]!).columns.3
            let dir = simd_normalize(SIMD3(e.x, e.y, e.z))
            anchored[i] = abs(atan2(dir.x, dir.z)) < settings.headOn && abs(asin(simd_clamp(dir.y, -1, 1))) < settings.headOn
        }
        guard anchored.filter({ $0 }).count >= 10 else { return nil }

        // Elsewhere the head's place in the world is interpolated between the
        // head-on sightings on either side.
        var before = [Int?](repeating: nil, count: n), after = before
        var last: Int?
        for i in 0..<n {
            if let l = last, segment[l] != segment[i] { last = nil }
            if anchored[i] { last = i }
            before[i] = last
        }
        last = nil
        for i in (0..<n).reversed() {
            if let l = last, segment[l] != segment[i] { last = nil }
            if anchored[i] { last = i }
            after[i] = last
        }
        var poses = [simd_float4x4](repeating: matrix_identity_float4x4, count: n)
        for i in 0..<n {
            let head: simd_float4x4
            switch (before[i], after[i]) {
            case let (a?, b?) where a != b:
                let t = Float((frames[i].timestamp - frames[a].timestamp) / max(frames[b].timestamp - frames[a].timestamp, 1e-6))
                head = interpolate(face[a]!, face[b]!, t)
            case let (a?, _): head = face[a]!
            case let (nil, b?): head = face[b]!
            default:
                // No head-on sighting before the next jump: the side-on
                // anchor if there is one, or the pose stored by the app.
                if let f = face[i] { head = f } else { poses[i] = frames[i].cameraToWorldMatrix; continue }
            }
            poses[i] = head.inverse * camera[i]!
        }
        return (poses, anchored, segment)
    }

    static func interpolate(_ a: simd_float4x4, _ b: simd_float4x4, _ t: Float) -> simd_float4x4 {
        var m = simd_float4x4(simd_slerp(simd_quatf(a), simd_quatf(b), t))
        m.columns.3 = simd_mix(a.columns.3, b.columns.3, SIMD4(repeating: t))
        return m
    }

    static func distance(_ a: simd_float4x4, _ b: simd_float4x4) -> (shift: Float, angle: Float) {
        // Measured at the head (the origin), not at the phone.
        let d = a * b.inverse
        let trace = d.columns.0.x + d.columns.1.y + d.columns.2.z
        return (simd_length(SIMD3(d.columns.3.x, d.columns.3.y, d.columns.3.z)), acos(simd_clamp((trace - 1) / 2, -1, 1)))
    }

    /// nil when the recording can't be tracked this way (see `startingPoses`).
    public static func track(frames: [CaptureFrame], regionMin: SIMD3<Float>, regionMax: SIMD3<Float>,
                             fusion: MetalTSDFVolume.Settings, global: GlobalRefinement.Settings,
                             settings: Settings = .init(),
                             progress: (_ stage: String, _ fraction: Double) -> Void = { _, _ in },
                             loadFrame: (Int) throws -> (DepthFrame, SIMD4<Float>)) throws -> Result? {
        // Jumps are found on the full recording, before frames are skipped.
        guard let full = startingPoses(frames, settings: settings) else { return nil }
        let step = HeadFrames.step(frames: frames.count, target: settings.targetFrames)
        let chosen = frames.indices.filter { $0 % step == 0 || frames[$0].imageFile != nil }
        let r = try track(chosen.map { frames[$0] },
                          start: (chosen.map { full.poses[$0] }, chosen.map { full.anchored[$0] }, chosen.map { full.segment[$0] }),
                          regionMin: regionMin, regionMax: regionMax, fusion: fusion, global: global, settings: settings,
                          progress: progress) { try loadFrame(chosen[$0]) }
        guard let r else { return nil }
        var out = Result(poses: full.poses, accepted: [Bool](repeating: false, count: frames.count),
                         residualMM: [Float](repeating: .infinity, count: frames.count), meanResidualMM: r.meanResidualMM,
                         anchorCount: r.anchorCount, considered: [Bool](repeating: false, count: frames.count))
        for (k, i) in chosen.enumerated() {
            out.poses[i] = r.poses[k]; out.accepted[i] = r.accepted[k]
            out.residualMM[i] = r.residualMM[k]; out.considered[i] = true
        }
        return out
    }

    private static func track(_ frames: [CaptureFrame], start: (poses: [simd_float4x4], anchored: [Bool], segment: [Int]),
                              regionMin: SIMD3<Float>, regionMax: SIMD3<Float>,
                              fusion: MetalTSDFVolume.Settings, global: GlobalRefinement.Settings, settings: Settings,
                              progress: (_ stage: String, _ fraction: Double) -> Void,
                              loadFrame: (Int) throws -> (DepthFrame, SIMD4<Float>)) throws -> Result? {
        let n = frames.count
        let debug = ProcessInfo.processInfo.environment["HEADFORM_DEBUG_ALIGN"] != nil
        func log(_ s: @autoclosure () -> String) { if debug { FileHandle.standardError.write(Data((s() + "\n").utf8)) } }

        // 1. The face, from the head-on frames alone.
        var first = global
        first.rounds = 2
        let face = try GlobalRefinement.refine(poses: start.poses, use: start.anchored, regionMin: regionMin, regionMax: regionMax,
                                               fusion: fusion, settings: first,
                                               progress: { progress("Aligning frames", $0 * 0.2) }, loadFrame: loadFrame)
        var poses = start.poses
        var accepted = [Bool](repeating: false, count: n)
        var residual = [Float](repeating: .infinity, count: n)
        let faceResiduals = face.frameResidualMM.filter(\.isFinite).sorted()
        guard !faceResiduals.isEmpty else { return nil }
        let median = max(faceResiduals[faceResiduals.count / 2], 0.5)
        for i in 0..<n where start.anchored[i] {
            poses[i] = face.poses[i]
            residual[i] = face.frameResidualMM[i]
            accepted[i] = residual[i] <= median * settings.maxResidualRatio
        }
        let anchorCount = accepted.filter { $0 }.count
        log("face: \(anchorCount) of \(start.anchored.filter { $0 }.count) head-on frames, residuals \(face.meanResidualMM) mm, median \(median)")

        // 2. Walk outward from them.
        let side = (regionMax - regionMin).max(), center = (regionMin + regionMax) / 2
        func volume(_ voxel: Float, _ truncationVoxels: Float) throws -> (MetalTSDFVolume, Float) {
            let dim = Int((side / voxel).rounded(.up)), trunc = voxel * truncationVoxels
            var f = fusion
            f.maxWeight = global.maxWeight
            return (try MetalTSDFVolume(dimension: dim, voxelSize: voxel, origin: center - Float(dim) * voxel / 2,
                                        truncation: trunc, settings: f), trunc)
        }
        let (coarse, coarseTrunc) = try volume(settings.coarseVoxel, settings.coarseTruncationVoxels)
        let (fine, fineTrunc) = try volume(max(global.voxelSize, side / Float(global.maxDimension)), global.truncationVoxels)
        func fuse(_ d: DepthFrame, _ k: SIMD4<Float>, _ pose: simd_float4x4) {
            coarse.integrate(d, cameraToWorld: pose, depthIntrinsics: k)
            fine.integrate(d, cameraToWorld: pose, depthIntrinsics: k)
        }
        for i in 0..<n where accepted[i] {
            let (d, k) = try loadFrame(i)
            fuse(d, k, poses[i])
            if i % 32 == 31 { fine.waitUntilCompleted(); coarse.waitUntilCompleted() }
        }
        fine.waitUntilCompleted(); coarse.waitUntilCompleted()

        let maxResidual = median * settings.maxResidualRatio
        /// Aligns frame `f` from each of `starts`, the likeliest first; `gap`
        /// is the time since the last frame that fit, `jumped` whether world
        /// tracking jumped since the frame before.
        func attempt(_ f: Int, starts: [simd_float4x4], gap: Float, jumped: Bool) throws -> Bool {
            let (d, k) = try loadFrame(f)
            let pts = GlobalRefinement.points(d, k, stride: settings.pixelStride, fusion: fusion)
            let sampled = Float((d.width / settings.pixelStride) * (d.height / settings.pixelStride))
            let minPoints = Int(settings.minPointShare * sampled), strongPoints = Int(settings.strongPointShare * sampled)
            guard pts.count >= minPoints else { return false }
            /// The points that lie on the head (inside the region), camera space.
            func onHead(_ pose: simd_float4x4) -> [SIMD3<Float>] {
                pts.filter { p in
                    let q = pose * SIMD4(p, 1), v = SIMD3(q.x, q.y, q.z)
                    return all(v .> regionMin) && all(v .< regionMax)
                }
            }
            var best: (pose: simd_float4x4, mm: Float)?
            var note = ""
            coarse.withGrid { cg in
                fine.withGrid { fg in
                    let cs = GlobalRefinement.SDFSampler(grid: cg, truncation: coarseTrunc, minWeight: global.minWeight)
                    let fs = GlobalRefinement.SDFSampler(grid: fg, truncation: fineTrunc, minWeight: global.minWeight)
                    for s in starts {
                        let rough = GlobalRefinement.align(pts, sdf: cs, start: s, iterations: 12, huber: 0.004)
                        let head = onHead(rough.0)
                        let (pose, res, count, _) = GlobalRefinement.align(head, sdf: fs, start: rough.0, iterations: 10, huber: global.huber)
                        let mm = res * 1000, overlap = Float(count) / Float(max(head.count, 1))
                        let moved = distance(pose, s)
                        if debug { note += String(format: " [%.2fmm overlap %.2f n %d moved %.1fmm %.1fdeg]", mm, overlap, count, moved.shift * 1000, moved.angle * 57.3) }
                        guard count >= minPoints, overlap >= settings.minOverlap, mm <= maxResidual else { continue }
                        let strong = overlap >= settings.strongOverlap && count >= strongPoints
                            && moved.shift <= settings.strongMaxShift && moved.angle <= settings.strongMaxAngle
                        guard strong || (!jumped && moved.shift <= settings.maxShift + settings.maxShiftPerSecond * gap
                                         && moved.angle <= settings.maxAngle + settings.maxAnglePerSecond * gap) else { continue }
                        if best == nil || mm < best!.mm { best = (pose, mm) }
                        break
                    }
                }
            }
            log("track \(frames[f].index) \(best == nil ? "--" : "OK")\(note)")
            guard let best else { return false }
            poses[f] = best.pose; residual[f] = best.mm; accepted[f] = true
            fuse(d, k, best.pose)
            fine.waitUntilCompleted(); coarse.waitUntilCompleted()
            return true
        }

        var runs: [Range<Int>] = []
        var i = 0
        while i < n {
            guard !accepted[i] else { i += 1; continue }
            var j = i
            while j < n, !accepted[j] { j += 1 }
            runs.append(i..<j)
            i = j
        }
        let total = Double(max(1, runs.reduce(0) { $0 + $1.count }))
        var done = 0.0
        log("runs \(runs), world jumps at \((1..<n).filter { start.segment[$0] != start.segment[$0 - 1] })")
        for run in runs.sorted(by: { ($0.count, $0.lowerBound) < ($1.count, $1.lowerBound) }) {
            // One walker per end: next frame, last frame that fit, last pose.
            struct Walker { var next: Int; let step: Int; var from: Int; var fit: Int }
            var walkers: [Walker] = []
            if run.lowerBound > 0 { walkers.append(Walker(next: run.lowerBound, step: 1, from: run.lowerBound - 1, fit: run.lowerBound - 1)) }
            if run.upperBound < n { walkers.append(Walker(next: run.upperBound - 1, step: -1, from: run.upperBound, fit: run.upperBound)) }
            var left = run.count
            while left > 0, !walkers.isEmpty {
                for w in walkers.indices where left > 0 {
                    let f = walkers[w].next, p = walkers[w].from
                    let jumped = start.segment[f] != start.segment[p]
                    // The phone's own motion since the last frame; across a
                    // jump, the last pose carried on, then the raw guess.
                    let prior = jumped ? poses[p] : poses[p] * start.poses[p].inverse * start.poses[f]
                    var starts = [prior]
                    if jumped {
                        let q = p - walkers[w].step
                        if q >= 0, q < n, start.segment[q] == start.segment[p] { starts.append(prior * start.poses[q].inverse * start.poses[p]) }
                    }
                    if jumped || p != walkers[w].fit { starts.append(start.poses[f]) }
                    let gap = Float(abs(frames[f].timestamp - frames[walkers[w].fit].timestamp))
                    if try attempt(f, starts: starts, gap: gap, jumped: jumped) { walkers[w].fit = f } else { poses[f] = prior }
                    walkers[w].from = f
                    walkers[w].next += walkers[w].step
                    left -= 1; done += 1
                    progress("Aligning frames", 0.2 + 0.8 * done / total)
                }
            }
        }
        log("walked: \(accepted.filter { $0 }.count) of \(n) accepted")

        // 3. Settle all of them on one model, then give the frames that
        // didn't fit another chance against it, starting from how their
        // neighbors were corrected.
        var g = global
        g.rounds = 2
        var means = face.meanResidualMM
        var result = try GlobalRefinement.refine(poses: poses, use: accepted, regionMin: regionMin, regionMax: regionMax,
                                                 fusion: fusion, settings: g,
                                                 progress: { progress("Refining alignment", $0 * 0.6) }, loadFrame: loadFrame)
        poses = result.poses
        means += result.meanResidualMM
        for i in 0..<n where accepted[i] { residual[i] = result.frameResidualMM[i] }
        log("global: \(result.meanResidualMM)")
        g.rounds = 1
        result = try GlobalRefinement.refine(poses: poses, use: accepted, regionMin: regionMin, regionMax: regionMax,
                                             fusion: fusion, settings: g,
                                             progress: { progress("Refining alignment", 0.6 + $0 * 0.4) }, loadFrame: loadFrame)
        poses = result.poses
        means += result.meanResidualMM
        for i in 0..<n where accepted[i] {
            residual[i] = result.frameResidualMM[i]
            if !(residual[i] <= maxResidual) { accepted[i] = false }
        }
        log("final: \(accepted.filter { $0 }.count) accepted, \(result.meanResidualMM)")
        return Result(poses: poses, accepted: accepted, residualMM: residual, meanResidualMM: means, anchorCount: anchorCount,
                      considered: [Bool](repeating: true, count: n))
    }
}

extension simd_float4x4 {
    init?(flat m: [Float]) {
        guard m.count == 16 else { return nil }
        self.init(columns: (SIMD4(m[0], m[1], m[2], m[3]), SIMD4(m[4], m[5], m[6], m[7]),
                            SIMD4(m[8], m[9], m[10], m[11]), SIMD4(m[12], m[13], m[14], m[15])))
    }
}
#endif
