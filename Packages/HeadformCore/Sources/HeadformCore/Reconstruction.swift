#if canImport(Metal)
import Foundation
import simd

public struct ReconstructionOptions: Sendable {
    /// Pass 1 fuses a large, coarse volume around the focus point to find
    /// the head. Pass 2 fits a fine volume tightly around it.
    public var coarseVoxelSize: Float = 0.01
    public var coarseExtent: Float = 1.6
    /// Finest allowed voxel. TrueDepth noise is a few mm, but averaging hundreds
    /// of frames resolves detail below that.
    public var minVoxelSize: Float = 0.001
    /// Fine volume resolution cap per axis (memory is 4 bytes per voxel).
    public var maxDimension = 384
    public var margin: Float = 0.03
    /// Use every Nth recorded depth frame.
    public var frameStride = 1
    public var fusion = MetalTSDFVolume.Settings()
    /// Voxels with less accumulated weight count as unobserved.
    public var minWeight: Float = 2
    public var removeGround = true
    public var groundClearance: Float = 0.003
    /// Keep only the connected piece at the focus point (the head), not
    /// stray bits of chair, wall or hands.
    public var isolateSubject = true
    public var smoothingIterations = 4
    /// Fine-volume truncation: this many voxels, at least the floor (meters).
    public var truncationVoxels: Float = 4
    public var truncationFloor: Float = 0.006
    /// Whole-head scans: also fuse a coarse volume that keeps wispy hair, and
    /// use it where the fine one saw little (see `MetalTSDFVolume.fillIn`).
    public var hairVolume = false
    public var hairVoxelSize: Float = 0.004
    public var hairTruncation: Float = 0.016
    /// How much the coarse volume counts against the fine one, in fused weight.
    public var hairStrength: Float = 2
    /// Whole-head scans: smooth the shape where it is somewhat uneven (a hairline).
    public var calmNoise: NoisySurface.Settings? = NoisySurface.Settings()
    /// Weight each frame by how well it fits the global model.
    public var residualFrameWeights = false
    public var colorize = true
    public var colorImageMaxDimension = 1920
    /// Paint each eye (lids, lashes and a margin of skin) from one photo
    /// with the eyes open and looking at the camera, instead of blending
    /// every photo that saw it (see FaceRegion). Face and head scans.
    public var eyeRegions = true
    /// Bake a photo texture of this size (texels per side) on top of the
    /// vertex colors; nil: vertex colors only.
    public var textureSize: Int?
    /// Close holes after meshing (set by the face/head presets); nil: leave them.
    public var holeFilling: HoleFilling.Options?
    /// Overrides the preset's hole filling: false never fills.
    public var fillHoles: Bool?
    public var texture = TextureBaker.Settings()
    /// A textured build simplifies the mesh to about this many triangles
    /// first (the texture carries the fine detail); nil keeps every one.
    public var texturedMeshTriangles: Int? = 150_000
    /// Re-align every depth frame to the model (ICP) before fusing, and skip
    /// frames that don't fit. nil: on for face and head scans.
    public var refinePoses: Bool?
    public var refinement = PoseRefinement.Settings()
    /// After frame-by-frame alignment, re-align every kept frame to the
    /// TSDF fused from all of them (needs a refinement region). nil: off.
    public var globalRefinement: GlobalRefinement.Settings?
    /// Align frames recorded while the face anchor was lost (see
    /// UntrackedRecovery) and use the ones that fit. Face scans only.
    public var recoverUntracked = true
    public var recovery = UntrackedRecovery.Settings()

    /// Optional region of interest in recording coordinates; geometry
    /// outside is discarded before the fine pass.
    /// Face and head scans: keep the shoulders and upper chest instead of
    /// cropping to head and neck. The volume is larger, so voxels are coarser.
    public var keepShoulders = false
    public var cropMin: SIMD3<Float>?
    public var cropMax: SIMD3<Float>?
    /// Whole-head scans: widen the crop box where the hair needs it (see CropFitting).
    public var fitCropToHead = false
    /// Lens distortion to use when the recording has none (borrowed from
    /// another recording made with the same phone).
    public var lensDistortion: LensDistortion?
    /// Apply the preset that fits how the recording was captured.
    public var automaticPreset = true

    public init() {}

    /// Recordings from the retired small-object mode (captureMode "object",
    /// an item on a table) still open and build with this preset.
    public mutating func applyLegacyObjectPreset() {
        coarseExtent = 0.8
        coarseVoxelSize = 0.004
        minVoxelSize = 0.0005
        margin = 0.015
        removeGround = true
        groundClearance = 0.002
        fusion.minDepth = 0.12
        fusion.maxDepth = 0.8
        fusion.minConfidence = 0
        // World tracking can lose track and relocalize centimeters away when
        // the phone is close to a table; align frames on the depth itself.
        if refinePoses == nil { refinePoses = true }
        // Align on the item and the table around it (poses are relative
        // to its center), not the whole room.
        refinement.regionMin = SIMD3(-0.25, -0.2, -0.25)
        refinement.regionMax = SIMD3(0.25, 0.3, 0.25)
    }

    /// Close-range preset for front TrueDepth face and head scans: small
    /// volume, sub-millimeter voxels, no ground plane, no confidence map.
    public mutating func applyFacePreset(fullHead: Bool = false) {
        coarseExtent = 0.6
        coarseVoxelSize = 0.004
        minVoxelSize = 0.0005
        margin = 0.015
        removeGround = false
        fusion.minDepth = 0.12
        fusion.maxDepth = 0.8
        fusion.minConfidence = 0
        if refinePoses == nil { refinePoses = true }
        // Head frame (ARFaceAnchor): origin near the head's center, +y up,
        // +z out of the face. Keep head and neck, drop shoulders and room.
        cropMin = SIMD3(-0.12, -0.17, fullHead ? -0.18 : -0.13)
        cropMax = SIMD3(0.12, 0.17, 0.17)
        if fullHead {
            // Room for hair tied up on top or behind.
            cropMin!.z = -0.22
            cropMax!.y = 0.30
        }
        if holeFilling == nil { holeFilling = fullHead ? .wholeHead : .face }
        // Align on the head alone: the neck and shoulders don't turn with it.
        refinement.regionMin = SIMD3(-0.12, -0.12, fullHead ? -0.18 : -0.13)
        refinement.regionMax = SIMD3(0.12, fullHead ? 0.24 : 0.17, 0.17)
        globalRefinement = GlobalRefinement.Settings()
        // Once the global refinement has the frames aligned to ~2 mm, fusion
        // can afford to keep detail: favor head-on, near, well-fitting
        // samples, cut the truncation band, smooth less.
        fusion.angleWeighting = true
        fusion.depthSquaredFalloff = true
        fusion.bilinearDepth = true
        residualFrameWeights = true
        truncationVoxels = 3
        truncationFloor = 0.005
        smoothingIterations = 2
        // 0.8 mm voxels over a head-sized box (~390 MB) unless asked otherwise.
        if maxDimension == 384 { maxDimension = 460 }
        // Face scans (phone still, head turning): the face anchor is steady,
        // so refine the recorded poses directly. Head scans walk the phone
        // around the back, where it isn't: start from frame-by-frame ICP.
        globalRefinement?.start = fullHead ? "icp" : "recorded"
        hairVolume = fullHead
        fitCropToHead = fullHead
    }
}

public struct ReconstructionReport: Codable, Sendable {
    public var label: String
    public var recording: String
    public var frameCount: Int
    public var keyframeCount: Int
    public var voxelSizeMM: Float
    public var dimension: Int
    public var vertexCount: Int
    public var triangleCount: Int
    /// Bounding-box size, sorted largest first. Axis-aligned in ARKit world
    /// space (gravity aligned), so it only approximates a caliper measurement.
    public var sizeMM: [Float]
    public var referenceMM: [Float]?
    /// Mean absolute error of the sorted sizes against the reference.
    public var sizeErrorMM: Float?
    public var groundHeight: Float?
    public var watertight: Bool
    /// Frames kept after pose refinement (nil when refinement was off or fell back).
    public var alignedFrameCount: Int?
    /// Frames alignment looked at (a long whole-head scan is thinned out
    /// first); `alignedFrameCount` of these were placed, the rest left out.
    public var consideredFrameCount: Int? = nil
    /// What to know about the alignment when it didn't go as it should, in
    /// words for the person who made the scan (nil when it did).
    public var alignmentNote: String? = nil
    /// Mean absolute distance of the kept frames to the global model, per
    /// refinement round (mm).
    public var globalResidualMM: [Float]?
    public var stageSeconds: [String: Double]
    /// Frames recorded while the face anchor was lost, and how many of them
    /// were aligned to the model and used (nil when there were none).
    public var untrackedFrameCount: Int? = nil
    public var recoveredFrameCount: Int? = nil
    /// Hole filling: counts before and after, vertices added.
    public var holes: HoleFilling.Report? = nil
    /// Baked texture: texels per side, chart count, texel size on the surface (mm).
    public var textureSize: Int? = nil
    public var textureCharts: Int? = nil
    public var texelSizeMM: Float? = nil
    /// Eye regions and the photo each was painted from (nil: not found or off).
    public var faceRegions: [FaceRegion]? = nil
    /// What the eye step found and did (nil when it was off or not run).
    public var eyes: EyeReport? = nil
    /// Most memory the app has used since it started, up to the end of this build (MB).
    public var peakMemoryMB: Double? = nil
}

/// Sizes a whole-head scan's crop box to the head in it. The usual box fits a
/// head with short or tied-up hair; an afro, a wide bun or a hat needs more.
enum CropFitting {
    /// Never past this (head frame): beyond it is the room, not the head.
    static let widest = (min: SIMD3<Float>(-0.22, -0.42, -0.30), max: SIMD3<Float>(0.22, 0.36, 0.17))
    /// Shoulders start below this height; above it, everything joined to the
    /// head is hair (or a hat).
    static let shoulderLine: Float = -0.08

    /// `usual`, grown to take in the surface points above the shoulder line,
    /// leaving out the farthest half percent on each side (stray bits).
    static func fit(_ points: [SIMD3<Float>], usual: (SIMD3<Float>, SIMD3<Float>)) -> (SIMD3<Float>, SIMD3<Float>) {
        let head = points.filter { $0.y > shoulderLine }
        guard head.count > 200 else { return usual }
        var (lo, hi) = usual
        func ends(_ axis: Int) -> (Float, Float) {
            let v = head.map { $0[axis] }.sorted()
            return (v[v.count / 200], v[v.count - 1 - v.count / 200])
        }
        let gap: Float = 0.01
        for axis in [0, 2] { lo[axis] = min(lo[axis], max(ends(axis).0 - gap, widest.min[axis])) }
        for axis in [0, 1] { hi[axis] = max(hi[axis], min(ends(axis).1 + gap, widest.max[axis])) }
        return (lo, hi)
    }
}

public enum Reconstruction {
    public typealias Progress = (_ stage: String, _ fraction: Double) -> Void

    /// Fewer placed frames than this are not a model.
    static let minPlacedFrames = 10

    /// Says so when enough frames were left out to show in the model.
    static func leftOutNote(placed: Int, considered: Int) -> String? {
        guard considered > 0, Double(placed) < 0.75 * Double(considered) else { return nil }
        return "\(considered - placed) of \(considered) frames could not be placed and were left out, so parts of the head may be rough or filled in. Slower movement, about 30 cm away, helps."
    }

    public static func run(recording folder: URL, options requested: ReconstructionOptions = .init(),
                           progress: @escaping Progress = { _, _ in }) throws -> (mesh: ScanMesh, report: ReconstructionReport) {
        var timings: [String: Double] = [:]
        func timed<T>(_ name: String, _ body: () throws -> T) rethrows -> T {
            let start = Date()
            defer {
                timings[name] = Date().timeIntervalSince(start)
                if ProcessInfo.processInfo.environment["HEADFORM_DEBUG_MEMORY"] != nil {
                    FileHandle.standardError.write(Data(String(format: "memory after %@: %.0f MB, peak so far %.0f\n", name, MemoryUse.currentMB, MemoryUse.peakMB).utf8))
                }
            }
            return try autoreleasepool { try body() }
        }

        var manifest = try CaptureManifest.load(from: folder)
        if manifest.lensDistortion == nil { manifest.lensDistortion = requested.lensDistortion }
        var options = requested
        // Recordings from before captureMode existed were all front TrueDepth
        // face scans (they carry their own depth intrinsics).
        let captureMode = manifest.captureMode
            ?? (manifest.frames.first?.depthIntrinsics != nil ? "face" : nil)
        if options.automaticPreset, let mode = captureMode {
            switch mode {
            case "face", "head":
                options.applyFacePreset(fullHead: mode == "head")
                if options.keepShoulders {
                    // Head frame: +y up, +z out of the face. Alignment still
                    // uses the head alone (refinement region is unchanged).
                    // Face mode only sees the front, and anything further
                    // back than the head's own crop is the chair or wall.
                    options.cropMin = SIMD3(-0.28, -0.42, mode == "head" ? -0.24 : -0.13)
                    options.cropMax = SIMD3(0.28, mode == "head" ? 0.30 : 0.17, 0.17)
                    options.coarseExtent = 0.9   // the coarse pass must reach the shoulders
                }
            case "object": options.applyLegacyObjectPreset()   // old recordings
            default: break
            }
        }
        let env = ProcessInfo.processInfo.environment
        var allFrames = stride(from: 0, to: manifest.frames.count, by: max(1, options.frameStride)).map { manifest.frames[$0] }
        // Test hook: HEADFORM_FAKE_UNTRACKED="a-b,c-d" marks those frame
        // indices as untracked, with the last tracked pose as the guess
        // (what the app stores when world tracking is unavailable).
        if let spec = env["HEADFORM_FAKE_UNTRACKED"] {
            let ranges = spec.split(separator: ",").compactMap { part -> ClosedRange<Int>? in
                let ab = part.split(separator: "-").compactMap { Int($0) }
                return ab.count == 2 ? ab[0]...ab[1] : nil
            }
            var lastTracked: [Float]?
            for i in allFrames.indices {
                if ranges.contains(where: { $0.contains(allFrames[i].index) }) {
                    allFrames[i].poseTracked = false
                    if let p = lastTracked { allFrames[i].cameraToWorld = p }
                } else if allFrames[i].isPoseTracked {
                    lastTracked = allFrames[i].cameraToWorld
                }
            }
        }
        // Frames recorded while the face anchor was lost carry only a pose
        // guess; they are left out unless recovered by alignment, which
        // needs the global refinement from recorded poses (face scans).
        let untrackedCount = allFrames.filter { !$0.isPoseTracked }.count
        var recover = options.recoverUntracked && untrackedCount > 0
            && options.refinePoses == true && options.globalRefinement?.start == "recorded"
            && options.refinement.regionMin != nil && options.refinement.regionMax != nil
        if env["HEADFORM_RECOVER"] == "0" { recover = false }
        let frames = recover ? allFrames : allFrames.filter(\.isPoseTracked)
        guard frames.contains(where: \.isPoseTracked) else { throw CaptureError.noFrames }
        let focus = manifest.focus

        // Pose refinement: recorded poses are only a starting guess.
        // Experiment overrides.
        if let v = env["HEADFORM_ANGLE_W"] { options.fusion.angleWeighting = v == "1" }
        if let v = env["HEADFORM_Z2_W"] { options.fusion.depthSquaredFalloff = v == "1" }
        if let v = env["HEADFORM_BILINEAR"] { options.fusion.bilinearDepth = v == "1" }
        if let v = env["HEADFORM_FRAME_W"] { options.residualFrameWeights = v == "1" }
        if let v = env["HEADFORM_TRUNC_VOX"].flatMap(Float.init) { options.truncationVoxels = v }
        if let v = env["HEADFORM_TRUNC_FLOOR_MM"].flatMap(Float.init) { options.truncationFloor = v / 1000 }
        if let v = env["HEADFORM_SMOOTH"].flatMap(Int.init) { options.smoothingIterations = v }
        if let v = env["HEADFORM_MAXDIM"].flatMap(Int.init) { options.maxDimension = v }
        if let v = env["HEADFORM_MINVOXEL_MM"].flatMap(Float.init) { options.minVoxelSize = v / 1000 }
        var poses = frames.map(\.cameraToWorldMatrix)
        var frameWeight = [Float](repeating: 1, count: frames.count)
        var use = frames.map(\.isPoseTracked)
        var refinedCount: Int?
        var consideredCount: Int?
        var alignmentNote: String?
        var recoveredCount: Int?
        var globalResidualMM: [Float]?
        /// Frames fitting worse than typical count less (Cauchy-like).
        func residualWeights(_ residuals: [Float]) -> [Float] {
            var out = frameWeight
            let r = residuals.enumerated().filter { use[$0.offset] && $0.element.isFinite }.map(\.element).sorted()
            guard options.residualFrameWeights, !r.isEmpty else { return out }
            let median = max(r[r.count / 2], 1e-3)
            for (i, x) in residuals.enumerated() where x.isFinite {
                let t = x / median
                out[i] = min(1, max(0.2, 2 / (1 + t * t)))
            }
            return out
        }
        if options.refinePoses == true {
            var global = options.globalRefinement
            if env["HEADFORM_GLOBAL"] == "0" { global = nil }
            if let v = env["HEADFORM_GLOBAL_START"] { global?.start = v }
            if let v = env["HEADFORM_GLOBAL_ROUNDS"].flatMap(Int.init) { global?.rounds = v }
            if let v = env["HEADFORM_GLOBAL_DROP"].flatMap(Float.init) { global?.dropWorst = v }
            let region = options.refinement.regionMin.flatMap { lo in options.refinement.regionMax.map { (lo, $0) } }
            if region == nil { global = nil }

            // Whole-head scans: track the head from the face around the back.
            var tracked: HeadTracking.Result?
            // Debug: reuse poses written by HEADFORM_DUMP_POSES, to try later stages quickly.
            if let path = env["HEADFORM_LOAD_POSES"], let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
               let saved = try? JSONDecoder().decode([String: [Float]].self, from: data) {
                for (i, f) in frames.enumerated() {
                    if let m = saved[String(f.index)].flatMap(simd_float4x4.init(flat:)) { poses[i] = m; use[i] = true } else { use[i] = false }
                }
                refinedCount = use.filter { $0 }.count
                global = nil
                options.refinePoses = false
            } else
            if captureMode == "head", let g = global, let (lo, hi) = region, env["HEADFORM_HEAD_TRACKING"] != "0" {
                tracked = try timed("align") {
                    try HeadTracking.track(frames: frames, regionMin: lo, regionMax: hi, fusion: options.fusion,
                                           global: g, progress: progress) { i in
                        (try manifest.loadDepth(frames[i], in: folder), frames[i].depthIntrinsics(in: manifest))
                    }
                }
            }
            // A face and a handful of frames is not a model; try the general way.
            if let t = tracked, t.acceptedCount < Self.minPlacedFrames { tracked = nil }
            if let t = tracked {
                consideredCount = t.considered.filter { $0 }.count
                poses = t.poses
                use = t.accepted
                refinedCount = t.acceptedCount
                globalResidualMM = t.meanResidualMM
                frameWeight = residualWeights(t.residualMM)
                global = nil   // already refined
            }

            // Frame-by-frame alignment, unless the global refinement starts
            // from the recorded poses (face scans: the face anchor is steady,
            // and sequential ICP only adds drift there).
            if tracked == nil, global?.start != "recorded", options.refinePoses == true {
                let result = try timed("align") {
                    try PoseRefinement.refine(initialPoses: poses, settings: options.refinement,
                                              progress: { progress("Aligning frames", $0) }) { i in
                        (try manifest.loadDepth(frames[i], in: folder), frames[i].depthIntrinsics(in: manifest))
                    }
                }
                consideredCount = frames.count
                if result.acceptedCount >= Self.minPlacedFrames {
                    // Only what was placed: a frame where it was recorded,
                    // but not where it belongs, does more harm than a gap.
                    poses = result.poses
                    use = result.accepted
                    refinedCount = result.acceptedCount
                } else {
                    // Nothing to build on but the recorded positions: those
                    // the face anchor vouches for, where the recording says so.
                    let seen = frames.map { $0.faceInWorld != nil }
                    if seen.filter({ $0 }).count >= Self.minPlacedFrames { use = zip(use, seen).map { $0 && $1 } }
                    alignmentNote = "The frames could not be aligned to each other, so the model uses the positions recorded during the scan and may be distorted. Try scanning again, starting with the face straight on."
                    global = nil
                }
            }

            if let g = global, let (lo, hi) = region {
                let result = try timed("global") {
                    try GlobalRefinement.refine(poses: poses, use: use, regionMin: lo, regionMax: hi,
                                                fusion: options.fusion, settings: g,
                                                progress: { progress("Refining alignment", $0) }) { i in
                        (try manifest.loadDepth(frames[i], in: folder), frames[i].depthIntrinsics(in: manifest))
                    }
                }
                poses = result.poses
                // Frames that still fit worst (blinks, expressions, bad
                // tracking) are left out of the final model.
                let kept = result.frameResidualMM.enumerated().filter { use[$0.offset] && $0.element.isFinite }
                if g.dropWorst > 0, kept.count > 20 {
                    let sorted = kept.map(\.element).sorted()
                    let cut = sorted[min(sorted.count - 1, Int(Float(sorted.count) * (1 - g.dropWorst)))]
                    for (i, r) in result.frameResidualMM.enumerated() where r > cut || !r.isFinite { use[i] = false }
                }
                refinedCount = use.filter { $0 }.count
                frameWeight = residualWeights(result.frameResidualMM)
                globalResidualMM = result.meanResidualMM
                if env["HEADFORM_DEBUG_ALIGN"] != nil {
                    FileHandle.standardError.write("global residual mm per round: \(result.meanResidualMM)\n".data(using: .utf8)!)
                }

                if recover {
                    let tracked = result.frameResidualMM.enumerated().filter { use[$0.offset] && $0.element.isFinite }.map(\.element).sorted()
                    let median = tracked.isEmpty ? 1 : tracked[tracked.count / 2]
                    let rec = try timed("recover") {
                        try UntrackedRecovery.recover(
                            poses: poses, known: use, untracked: frames.map { !$0.isPoseTracked },
                            regionMin: lo, regionMax: hi, fusion: options.fusion, global: g,
                            referenceResidualMM: median, settings: options.recovery,
                            progress: { progress("Recovering turned-away frames", $0) }) { i in
                            (try manifest.loadDepth(frames[i], in: folder), frames[i].depthIntrinsics(in: manifest))
                        }
                    }
                    recoveredCount = rec.poses.count
                    if env["HEADFORM_DEBUG_ALIGN"] != nil {
                        FileHandle.standardError.write("recovered \(rec.poses.count) of \(untrackedCount) untracked frames (\(rec.attempted) tried), tracked median \(median) mm\n".data(using: .utf8)!)
                    }
                    if !rec.poses.isEmpty {
                        for (i, p) in rec.poses { poses[i] = p; use[i] = true }
                        // One more round over everything, so the recovered
                        // frames and the tracked ones settle on one model.
                        var last = g
                        last.rounds = 1
                        let final = try timed("global2") {
                            try GlobalRefinement.refine(poses: poses, use: use, regionMin: lo, regionMax: hi,
                                                        fusion: options.fusion, settings: last,
                                                        progress: { progress("Refining alignment", $0) }) { i in
                                (try manifest.loadDepth(frames[i], in: folder), frames[i].depthIntrinsics(in: manifest))
                            }
                        }
                        poses = final.poses
                        for (i, r) in final.frameResidualMM.enumerated() where use[i] {
                            if !r.isFinite { use[i] = false; continue }
                            if options.residualFrameWeights {
                                let t = r / max(median, 1e-3)
                                frameWeight[i] = min(1, max(0.2, 2 / (1 + t * t)))
                            }
                        }
                        refinedCount = use.filter { $0 }.count
                        globalResidualMM = (globalResidualMM ?? []) + final.meanResidualMM
                    }
                }
            }
        }
        if alignmentNote == nil, let placed = refinedCount, let looked = consideredCount {
            alignmentNote = Self.leftOutNote(placed: placed, considered: looked)
        }
        var refinedPose: [Int: simd_float4x4] = [:]
        for (i, frame) in frames.enumerated() where use[i] { refinedPose[frame.index] = poses[i] }

        func fuse(_ volume: MetalTSDFVolume, stage: String, share: ClosedRange<Double> = 0...1) throws {
            for (i, frame) in frames.enumerated() {
                guard use[i] else { continue }
                let depth = try manifest.loadDepth(frame, in: folder)
                volume.integrate(depth, cameraToWorld: poses[i],
                                 depthIntrinsics: frame.depthIntrinsics(in: manifest), frameWeight: frameWeight[i])
                if i % 32 == 31 { volume.waitUntilCompleted() } // bound queued GPU memory
                progress(stage, share.lowerBound + (share.upperBound - share.lowerBound) * Double(i + 1) / Double(frames.count))
            }
            volume.waitUntilCompleted()
        }

        // Pass 1: coarse volume, locate the head.
        let coarseDim = Int((options.coarseExtent / options.coarseVoxelSize).rounded())
        let coarseExtent = Float(coarseDim) * options.coarseVoxelSize
        var coarseMesh = try timed("coarse") { () throws -> ScanMesh in
            let coarse = try MetalTSDFVolume(dimension: coarseDim, voxelSize: options.coarseVoxelSize,
                                             origin: focus - coarseExtent / 2,
                                             truncation: options.coarseVoxelSize * 3, settings: options.fusion)
            try fuse(coarse, stage: "Locating head")
            return coarse.withGrid { SurfaceNets.extract($0, minWeight: options.minWeight) }
        }

        var ground: Float?
        if options.removeGround {
            ground = coarseMesh.estimateGroundHeight(below: focus.y) ?? manifest.groundHeight
            if let g = ground { coarseMesh.removeTriangles(belowY: g + options.coarseVoxelSize * 1.5) }
        }
        if options.fitCropToHead, let lo = options.cropMin, let hi = options.cropMax {
            // Make room for hair that reaches past the usual box.
            let wide = CropFitting.widest
            var roomy = coarseMesh
            roomy.crop(min: simd_min(lo, wide.min), max: simd_max(hi, wide.max))
            if options.isolateSubject { roomy.keepComponent(nearestTo: focus) }
            (options.cropMin, options.cropMax) = CropFitting.fit(roomy.positions, usual: (lo, hi))
        }
        if let lo = options.cropMin, let hi = options.cropMax { coarseMesh.crop(min: lo, max: hi) }
        if options.isolateSubject { coarseMesh.keepComponent(nearestTo: focus) }
        let subjectBounds = coarseMesh.bounds ?? (min: focus - 0.15, max: focus + 0.15)

        // Pass 2: fine volume around the head.
        let lo = subjectBounds.min - options.margin, hi = subjectBounds.max + options.margin
        let side = (hi - lo).max()
        let voxel = max(side / Float(options.maxDimension), options.minVoxelSize)
        let dim = Int((side / voxel).rounded(.up))
        let origin = (lo + hi) / 2 - Float(dim) * voxel / 2
        var noise: NoisySurface.Map?
        var mesh = try timed("fine") { () throws -> ScanMesh in
            let fine = try MetalTSDFVolume(dimension: dim, voxelSize: voxel, origin: origin,
                                           truncation: max(voxel * options.truncationVoxels, options.truncationFloor), settings: options.fusion)
            let hairToo = options.hairVolume && env["HEADFORM_HAIR"] != "0"
            try fuse(fine, stage: "Fusing depth", share: 0...(hairToo ? 0.65 : 1))
            if hairToo {
                var loose = options.fusion
                loose.edgeThreshold = 0.15
                loose.angleWeighting = false
                let size = env["HEADFORM_HAIR_VOXEL_MM"].flatMap(Float.init).map { $0 / 1000 } ?? options.hairVoxelSize
                let hairDim = Int((side / size).rounded(.up))
                let hair = try MetalTSDFVolume(dimension: hairDim, voxelSize: size, origin: (lo + hi) / 2 - Float(hairDim) * size / 2,
                                               truncation: options.hairTruncation, settings: loose)
                try fuse(hair, stage: "Fusing depth", share: 0.65...1)
                fine.fillIn(from: hair, strength: env["HEADFORM_HAIR_STRENGTH"].flatMap(Float.init) ?? options.hairStrength, minCoarseWeight: options.minWeight)
            }
            progress("Building mesh", 0)
            if let calm = options.calmNoise, captureMode == "head" || captureMode == "face" {
                noise = fine.calmNoise(minWeight: options.minWeight, settings: calm, reshape: captureMode == "head", allow: NoisySurface.awayFromFace)
            }
            return fine.withGrid { SurfaceNets.extract($0, minWeight: options.minWeight) }
        }

        timed("cleanup") {
            if let g = ground { mesh.removeTriangles(belowY: g + options.groundClearance) }
            mesh.crop(min: lo, max: hi)
            if let cl = options.cropMin, let ch = options.cropMax { mesh.crop(min: cl, max: ch) }
            if options.isolateSubject { mesh.keepComponent(nearestTo: focus) }
            mesh.taubinSmooth(iterations: options.smoothingIterations)
            mesh.recomputeNormals()
        }
        guard mesh.triangleCount > 0 else { throw CaptureError.noGeometry }
        var holeReport: HoleFilling.Report?
        var filledVertices: [Int] = []
        if options.fillHoles != false, let fill = options.holeFilling {
            progress("Filling holes", 0)
            timed("holes") {
                let result = HoleFilling.fill(&mesh, options: fill)
                holeReport = result.report
                filledVertices = result.added
            }
        }

        // Keyframes whose frame was rejected by alignment would paint the wrong colors.
        let keyframes = manifest.frames.filter { $0.imageFile != nil && refinedPose[$0.index] != nil }
        var textureInfo: (charts: Int, texelMM: Float, size: Int)?
        var regions: [FaceRegion] = []
        /// Per photo, where its depth ends (a bit per pixel).
        var edges: [Int: DepthEdges] = [:]
        var eyeReport: EyeReport?
        let findEyes = options.eyeRegions && (captureMode == "face" || captureMode == "head")
        #if canImport(ImageIO)
        if options.colorize, !keyframes.isEmpty {
            try timed("color") {
                let maxSharpness = max(keyframes.map(\.sharpness).max() ?? 1, 1e-6)
                let curls = noise.map { map in mesh.positions.map { map.at($0) > 0.5 } }
                var acc = ColorAccumulator(vertexCount: mesh.vertexCount)
                var eyes: [EyeObservation] = []
                #if canImport(Vision)
                let detector = FaceRegions.EyeDetector()
                #endif
                for (i, kf) in keyframes.enumerated() {
                    try autoreleasepool {
                        guard let file = kf.imageFile,
                              let image = RGBAImage.load(folder.appendingPathComponent(file),
                                                         maxDimension: options.colorImageMaxDimension) else { return }
                        #if canImport(Vision)
                        if findEyes, let obs = detector.observe(image, frameIndex: kf.index,
                                                                 scale: Float(manifest.imageWidth) / Float(image.width)) {
                            eyes.append(obs)
                        }
                        #endif
                        let depth = try manifest.loadDepth(kf, in: folder)
                        let pose = refinedPose[kf.index] ?? kf.cameraToWorldMatrix
                        let k = kf.intrinsics(scaledBy: Float(image.width) / Float(manifest.imageWidth)), dk = kf.depthIntrinsics(in: manifest)
                        var ends = DepthEdges(depth, intrinsics: dk, headDistance: simd_length(SIMD3(pose.columns.3.x, pose.columns.3.y, pose.columns.3.z)))
                        if let curls { ends.spare(curls, of: mesh, depth: depth, cameraToWorld: pose, intrinsics: dk) }
                        edges[kf.index] = ends
                        acc.add(mesh: mesh, image: image, imageIntrinsics: k, depth: depth, depthIntrinsics: dk, cameraToWorld: pose,
                                quality: 0.25 + 0.75 * kf.sharpness / maxSharpness, distortion: manifest.lensDistortion, edges: ends)
                    }
                    progress("Coloring", Double(i + 1) / Double(keyframes.count))
                }
                acc.apply(to: &mesh)
                // Patched holes and other spots no photo saw take their color from around them.
                let trusted = acc.trusted()
                let unsure = (options.fillHoles == false ? filledVertices : Array(0..<mesh.vertexCount)).filter { !trusted[$0] }
                // First what was seen badly, from what was seen well; then what was not seen at all.
                let (poor, unseen) = (unsure.filter { acc.isObserved($0) }, unsure.filter { !acc.isObserved($0) })
                var loose: [Int] = []
                if !poor.isEmpty { loose = HoleFilling.diffuseColors(&mesh, into: poor, notFrom: unseen, keepLoose: true) }
                if !unseen.isEmpty { HoleFilling.diffuseColors(&mesh, into: unseen, notFrom: loose) }
                if findEyes {
                    let pose = { (f: CaptureFrame) in refinedPose[f.index] ?? f.cameraToWorldMatrix }
                    regions = FaceRegions.locateEyes(observations: eyes, frames: keyframes, manifest: manifest, pose: pose,
                                                     depth: { try? manifest.loadDepth($0, in: folder) })
                    #if canImport(Vision)
                    let summary = EyeReport(detector, regions: regions)
                    if let reason = summary.reason {
                        FileHandle.standardError.write(Data("eyes: not painted from one photo, blended instead: \(reason)\n".utf8))
                    }
                    eyeReport = summary
                    #endif
                    ColorAccumulator.paintRegions(regions, on: &mesh) { index in
                        guard let kf = keyframes.first(where: { $0.index == index }), let file = kf.imageFile,
                              let image = RGBAImage.load(folder.appendingPathComponent(file),
                                                         maxDimension: options.colorImageMaxDimension),
                              let depth = try? manifest.loadDepth(kf, in: folder) else { return nil }
                        return (image, kf.intrinsics(scaledBy: Float(image.width) / Float(manifest.imageWidth)), depth,
                                kf.depthIntrinsics(in: manifest), pose(kf), manifest.lensDistortion)
                    }
                }
            }
        }
        #if canImport(Metal)
        if let size = options.textureSize, options.colorize, !keyframes.isEmpty {
            if let target = options.texturedMeshTriangles, mesh.triangleCount > target {
                progress("Simplifying", 0)
                // Head frame: the face (from the ears forward) keeps finer triangles than hair and shirt.
                let isHead = captureMode == "face" || captureMode == "head"
                mesh = timed("simplify") {
                    mesh.simplified(toTriangles: target, importance: isHead ? { p in
                        let d = SIMD3(p.x / 0.085, (p.y + 0.01) / 0.12, min(0, p.z) / 0.03)
                        return 1 + 24 * (1 - smoothRamp(0.8, 1.2, simd_length(d)))
                    } : nil)
                }
            }
            let atlas = timed("unwrap") { TextureAtlas.unwrap(mesh, size: size) }
            var textured = atlas.mesh
            var texels = timed("rasterize") { TextureAtlas.rasterize(textured, size: size) }
            let baker = try TextureBaker(texels: texels, settings: options.texture)
            baker.regions = regions
            texels.position = []; texels.normal = []   // the baker has its own copy
            let maxSharpness = max(keyframes.map(\.sharpness).max() ?? 1, 1e-6)
            let equalize = ProcessInfo.processInfo.environment["HEADFORM_EXPOSURE"] != "0"
            func view(_ kf: CaptureFrame, pass: Int, image: RGBAImage?) throws {
                let w = image?.width ?? manifest.imageWidth, h = image?.height ?? manifest.imageHeight
                let k = kf.intrinsics(scaledBy: Float(w) / Float(manifest.imageWidth))
                let depth = try manifest.loadDepth(kf, in: folder)
                let pose = refinedPose[kf.index] ?? kf.cameraToWorldMatrix
                var gain = SIMD3<Float>.one
                var gainMap: TextureBaker.GainMap?, edgeGainMap: TextureBaker.GainMap?
                if pass == 1, equalize, let image {
                    gain = TextureBaker.exposureGain(mesh: textured, image: image, imageIntrinsics: k, depth: depth,
                                                     depthIntrinsics: kf.depthIntrinsics(in: manifest),
                                                     cameraToWorld: pose, distortion: manifest.lensDistortion, edges: edges[kf.index])
                    if env["HEADFORM_GAIN_MAP"] != "0" {
                        gainMap = TextureBaker.gainMap(mesh: textured, image: image, imageIntrinsics: k, depth: depth,
                                                       depthIntrinsics: kf.depthIntrinsics(in: manifest),
                                                       cameraToWorld: pose, distortion: manifest.lensDistortion, global: gain, edges: edges[kf.index])
                        edgeGainMap = TextureBaker.gainMap(mesh: textured, image: image, imageIntrinsics: k, depth: depth,
                                                       depthIntrinsics: kf.depthIntrinsics(in: manifest),
                                                       cameraToWorld: pose, distortion: manifest.lensDistortion, global: gain, edges: edges[kf.index], atEdges: true)
                    }
                }
                baker.add(pass: pass, image: image, imageIntrinsics: k, imageSize: SIMD2(w, h),
                          depth: depth, depthIntrinsics: kf.depthIntrinsics(in: manifest),
                          cameraToWorld: pose, distortion: manifest.lensDistortion,
                          quality: 0.25 + 0.75 * kf.sharpness / maxSharpness, gain: gain,
                          gainMap: gainMap, edgeGainMap: edgeGainMap, frameIndex: kf.index, edges: edges[kf.index])
            }
            try timed("bake") {
                for (i, kf) in keyframes.enumerated() {
                    try view(kf, pass: 0, image: nil)
                    progress("Texture: choosing views", Double(i + 1) / Double(keyframes.count))
                }
                for (i, kf) in keyframes.enumerated() {
                    try autoreleasepool {
                        guard let file = kf.imageFile,
                              let image = RGBAImage.load(folder.appendingPathComponent(file), maxDimension: 8192) else { return }
                        try view(kf, pass: 1, image: image)
                    }
                    progress("Texture: painting", Double(i + 1) / Double(keyframes.count))
                }
            }
            timed("compose") {
                var image = RGBAImage(width: size, height: size, pixels: [UInt8](repeating: 0, count: size * size * 4))
                var filled = [Bool](repeating: false, count: size * size)
                baker.forEachColor { i, c in
                    let rgb = c.map { simd_clamp($0, SIMD3(repeating: 0), SIMD3(repeating: 255)) } ?? SIMD3<Float>(texels.color[i])
                    let t = Int(texels.index[i])
                    image.pixels[4 * t] = UInt8(rgb.x.rounded()); image.pixels[4 * t + 1] = UInt8(rgb.y.rounded())
                    image.pixels[4 * t + 2] = UInt8(rgb.z.rounded()); image.pixels[4 * t + 3] = 255
                    filled[t] = true
                }
                TextureAtlas.dilate(&image, filled: &filled, iterations: 4)
                TextureAtlas.fillBackground(&image, filled: filled)
                textured.texture = image
            }
            mesh = textured
            textureInfo = (atlas.chartCount, atlas.texelSize * 1000, size)
        }
        #endif
        #endif

        let size = mesh.bounds.map { ($0.max - $0.min) * 1000 } ?? .zero
        let sizeMM = [size.x, size.y, size.z].sorted(by: >)
        var sizeError: Float?
        if let ref = manifest.referenceDimensionsMM, ref.count == 3 {
            let r = ref.sorted(by: >)
            sizeError = zip(sizeMM, r).map { abs($0 - $1) }.reduce(0, +) / 3
        }
        let report = ReconstructionReport(
            label: manifest.label, recording: folder.lastPathComponent,
            frameCount: frames.count, keyframeCount: keyframes.count,
            voxelSizeMM: voxel * 1000, dimension: dim,
            vertexCount: mesh.vertexCount, triangleCount: mesh.triangleCount,
            sizeMM: sizeMM, referenceMM: manifest.referenceDimensionsMM, sizeErrorMM: sizeError,
            groundHeight: ground, watertight: mesh.isWatertight,
            alignedFrameCount: refinedCount, consideredFrameCount: consideredCount ?? refinedCount.map { _ in frames.count },
            alignmentNote: alignmentNote, globalResidualMM: globalResidualMM, stageSeconds: timings,
            untrackedFrameCount: untrackedCount > 0 ? untrackedCount : nil,
            recoveredFrameCount: untrackedCount > 0 ? (recoveredCount ?? 0) : nil,
            holes: holeReport,
            textureSize: textureInfo?.size, textureCharts: textureInfo?.charts, texelSizeMM: textureInfo?.texelMM,
            faceRegions: regions.isEmpty ? nil : regions,
            eyes: eyeReport, peakMemoryMB: MemoryUse.peakMB)
        if let path = env["HEADFORM_DUMP_POSES"] {
            var out: [String: [Float]] = [:]
            for (i, f) in frames.enumerated() where use[i] { out[String(f.index)] = poses[i].flatColumns }
            try? JSONEncoder().encode(out).write(to: URL(fileURLWithPath: path))
        }
        return (mesh, report)
    }

    /// Writes PLY, OBJ, STL, USDZ and report.json into `folder`.
    @discardableResult
    public static func export(_ mesh: ScanMesh, report: ReconstructionReport?, to folder: URL,
                              baseName: String = "model") throws -> [URL] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var urls: [URL] = []
        // A baked texture goes beside the meshes; PLY and OBJ point at it, GLB embeds it.
        var textureFile: String?
        #if canImport(ImageIO)
        let textureURL = folder.appendingPathComponent("\(baseName)_texture.jpg")
        if mesh.uvs.count == mesh.vertexCount, let data = mesh.texture?.encoded(jpegQuality: 0.85) {
            try data.write(to: textureURL, options: .atomic)
            textureFile = textureURL.lastPathComponent
            urls.append(textureURL)
        } else {
            try? FileManager.default.removeItem(at: textureURL)
        }
        #endif
        let ply = folder.appendingPathComponent("\(baseName).ply")
        try MeshExporter.writePLY(mesh, to: ply, textureFile: textureFile); urls.append(ply)
        let obj = folder.appendingPathComponent("\(baseName).obj")
        try MeshExporter.writeOBJ(mesh, to: obj, textureFile: textureFile); urls.append(obj)
        let mtl = folder.appendingPathComponent("\(baseName).mtl")
        if textureFile != nil { urls.append(mtl) } else { try? FileManager.default.removeItem(at: mtl) }
        let stl = folder.appendingPathComponent("\(baseName).stl")
        try MeshExporter.writeSTL(mesh, to: stl); urls.append(stl)
        let glb = folder.appendingPathComponent("\(baseName).glb")
        try MeshExporter.writeGLB(mesh, to: glb); urls.append(glb)
        #if canImport(SceneKit)
        let usdz = folder.appendingPathComponent("\(baseName).usdz")
        if (try? MeshExporter.writeUSDZ(mesh, to: usdz, textureURL: textureFile.map { folder.appendingPathComponent($0) })) != nil {
            urls.append(usdz)
        }
        #endif
        if let report {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(report).write(to: folder.appendingPathComponent("report.json"))
        }
        return urls
    }
}
#endif
