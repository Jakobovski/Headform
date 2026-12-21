#if canImport(Metal)
import Foundation
import simd

/// Gives a pose to frames recorded while ARKit had lost the face anchor.
///
/// In face mode the anchor drops at the far turns, which is exactly where
/// the sides of the head and the ears are. Those frames are saved with only
/// a pose guess. Here, after the tracked frames are refined, each stretch
/// of untracked frames is walked in time from the tracked frames on either
/// side: a frame starts from its neighbor's pose (constant velocity when
/// two neighbors are known), is aligned to the SDF of the model, and is
/// kept only if enough of it lands on the model and it fits about as well
/// as tracked frames do. Kept frames are fused into the model right away,
/// so it grows around the side of the head as the walk goes on. A walk
/// stops at its first rejected frame.
public enum UntrackedRecovery {
    public struct Settings: Sendable {
        /// Largest accepted mean residual, as a multiple of the tracked frames' median.
        public var maxResidualRatio: Float = 1.5
        /// Smallest number of points that must land in the observed band...
        public var minPoints = 1500
        /// ...and as a share of the frame's points.
        public var minOverlap: Float = 0.3
        public var iterations = 15
        public init() {}
    }

    public struct Result: Sendable {
        /// Recovered poses, by position in the frame list.
        public var poses: [Int: simd_float4x4]
        public var attempted: Int
        /// Per recovered frame, its mean residual (mm).
        public var residualMM: [Int: Float]
    }

    /// - Parameters:
    ///   - poses: one per frame, in time order; refined for tracked frames.
    ///   - known: frames whose pose is trusted (tracked and kept).
    ///   - untracked: frames to recover.
    ///   - referenceResidualMM: median residual of the tracked frames.
    public static func recover(poses: [simd_float4x4], known: [Bool], untracked: [Bool],
                               regionMin: SIMD3<Float>, regionMax: SIMD3<Float>,
                               fusion: MetalTSDFVolume.Settings, global: GlobalRefinement.Settings,
                               referenceResidualMM: Float, settings: Settings = .init(),
                               progress: (Double) -> Void = { _ in },
                               loadFrame: (Int) throws -> (DepthFrame, SIMD4<Float>)) throws -> Result {
        let n = poses.count
        let side = (regionMax - regionMin).max()
        let voxel = max(global.voxelSize, side / Float(global.maxDimension))
        let dim = Int((side / voxel).rounded(.up))
        let origin = (regionMin + regionMax) / 2 - Float(dim) * voxel / 2
        let trunc = voxel * global.truncationVoxels
        var fusion = fusion
        fusion.maxWeight = global.maxWeight
        let volume = try MetalTSDFVolume(dimension: dim, voxelSize: voxel, origin: origin,
                                         truncation: trunc, settings: fusion)
        for i in 0..<n where known[i] {
            let (d, k) = try loadFrame(i)
            volume.integrate(d, cameraToWorld: poses[i], depthIntrinsics: k)
            if i % 32 == 31 { volume.waitUntilCompleted() }
        }
        volume.waitUntilCompleted()

        // Stretches of untracked frames, and the walks into them.
        var runs: [Range<Int>] = []
        var i = 0
        while i < n {
            guard untracked[i] else { i += 1; continue }
            var j = i
            while j < n, untracked[j] { j += 1 }
            runs.append(i..<j)
            i = j
        }
        let maxResidual = settings.maxResidualRatio * max(referenceResidualMM, 0.5)
        var result: [Int: simd_float4x4] = [:]
        var residuals: [Int: Float] = [:]
        var attempted = 0
        let total = Double(max(1, runs.reduce(0) { $0 + $1.count }))

        /// Aligns frame `f` from `start`; fuses and returns the pose if accepted.
        func attempt(_ f: Int, from starts: [simd_float4x4]) throws -> simd_float4x4? {
            attempted += 1
            let (d, k) = try loadFrame(f)
            let pts = GlobalRefinement.points(d, k, stride: global.pixelStride, fusion: fusion)
            guard pts.count >= settings.minPoints else { return nil }
            var best: (simd_float4x4, Float, Int)?
            volume.withGrid { grid in
                let sdf = GlobalRefinement.SDFSampler(grid: grid, truncation: trunc, minWeight: global.minWeight)
                for s in starts {
                    let (pose, res, count, _) = GlobalRefinement.align(pts, sdf: sdf, start: s,
                                                                      iterations: settings.iterations, huber: global.huber)
                    let mm = res * 1000
                    guard count >= settings.minPoints, Float(count) >= settings.minOverlap * Float(pts.count),
                          mm <= maxResidual else { continue }
                    if best == nil || mm < best!.1 { best = (pose, mm, count) }
                }
            }
            guard let (pose, mm, _) = best else { return nil }
            volume.integrate(d, cameraToWorld: pose, depthIntrinsics: k)
            volume.waitUntilCompleted()
            residuals[f] = mm
            return pose
        }

        /// Starting guesses for the next frame of a walk: constant velocity
        /// from the last two poses, and the last pose itself.
        func starts(_ a: simd_float4x4?, _ b: simd_float4x4) -> [simd_float4x4] {
            guard let a else { return [b] }
            return [b * (a.inverse * b), b]
        }

        var done = 0.0
        for run in runs {
            var claimed = Set<Int>()
            // Forward from the tracked frame before the stretch.
            if run.lowerBound > 0, known[run.lowerBound - 1] {
                var prev: simd_float4x4? = run.lowerBound > 1 && known[run.lowerBound - 2] ? poses[run.lowerBound - 2] : nil
                var last = poses[run.lowerBound - 1]
                for f in run {
                    guard let p = try attempt(f, from: starts(prev, last)) else { break }
                    result[f] = p; claimed.insert(f)
                    prev = last; last = p
                }
            }
            // Backward from the tracked frame after it, to where the forward walk stopped.
            if run.upperBound < n, known[run.upperBound] {
                var prev: simd_float4x4? = run.upperBound + 1 < n && known[run.upperBound + 1] ? poses[run.upperBound + 1] : nil
                var last = poses[run.upperBound]
                for f in run.reversed() where !claimed.contains(f) {
                    guard let p = try attempt(f, from: starts(prev, last)) else { break }
                    result[f] = p
                    prev = last; last = p
                }
            }
            done += Double(run.count)
            progress(done / total)
        }
        return Result(poses: result, attempted: attempted, residualMM: residuals)
    }
}
#endif
