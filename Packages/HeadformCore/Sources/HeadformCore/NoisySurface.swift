import Foundation
import simd

/// Evens out the parts of a fused volume where the frames didn't quite agree
/// on a surface: a hairline, short hair, the rim of the scan.
///
/// Fused, those get ledges and dents no one has on their head. So where the
/// surface's direction is uneven, the fine distances give way to a smoothed
/// version of themselves. Where it is steady (skin, cloth, combed hair)
/// nothing changes, and neither where it points every which way: loose curls
/// have no one surface to smooth toward, and would turn into a lump.
public enum NoisySurface {
    public struct Settings: Sendable {
        /// Cell of the smoothed field (meters).
        public var cell: Float = 0.005
        /// Radius (standard deviation) of the smoothing.
        public var blur: Float = 0.010
        /// Radius over which the surface's directions are compared.
        public var compare: Float = 0.009
        /// How much the directions agree (1: all the same) where smoothing
        /// starts, and where it is complete.
        public var steady: Float = 0.86
        public var noisy: Float = 0.68
        /// Below this, half of it: loose curls, left as they are.
        public var loose: Float = 0.45
        /// Added reach (as a share of the volume's truncation): blurring eats
        /// into anything that sticks out, and what is lost is mostly hair.
        public var reach: Float = 0.25
        public init() {}
    }

    /// How loose the surface is (1: curls), on a coarse grid.
    public struct Map: Sendable {
        var amount: [Float]
        var side: Int
        var cell: Float
        var origin: SIMD3<Float>

        public func at(_ p: SIMD3<Float>) -> Float {
            let g = (p - origin) / cell
            guard g.min() >= 0, g.max() < Float(side) else { return 0 }
            return amount[(Int(g.z) * side + Int(g.y)) * side + Int(g.x)]
        }
    }

    /// Head frame: 0 on the face and ears, which are thin and curved but
    /// well seen, rising to 1 away from them.
    public static func awayFromFace(_ p: SIMD3<Float>) -> Float {
        let toFace = SIMD3<Float>(p.x, p.y + 0.01, min(0, p.z + 0.02))
        let toEar = SIMD3<Float>(max(0, abs(p.x) - 0.095), p.y + 0.005, p.z + 0.08)
        let face: Float = simd_length(toFace / SIMD3<Float>(0.085, 0.10, 0.05))
        let ears: Float = simd_length(toEar / SIMD3<Float>(0.03, 0.05, 0.045))
        return smoothRamp(1, 1.25, min(face, ears))
    }

    /// `voxels`: (distance, weight) pairs laid out as in `TSDFGrid`.
    /// Returns where the surface is loose. With `reshape` off, only that is worked out.
    @discardableResult
    public static func calm(_ voxels: UnsafeMutablePointer<Float16>, dimension n: Int, voxelSize: Float, origin: SIMD3<Float>,
                            minWeight: Float, settings: Settings = Settings(), reshape: Bool = true,
                            allow: @escaping @Sendable (SIMD3<Float>) -> Float = { _ in 1 }) -> Map {
        let step = max(2, Int((settings.cell / voxelSize).rounded())), m = (n + step - 1) / step
        let size = Float(step) * voxelSize
        nonisolated(unsafe) let vox = voxels
        // Per cell: distance and share of known voxels; summed unit normals and their count.
        var field = [SIMD2<Float>](repeating: .zero, count: m * m * m)
        var normal = [SIMD4<Float>](repeating: .zero, count: m * m * m)
        field.withUnsafeMutableBufferPointer { fb in normal.withUnsafeMutableBufferPointer { nb in
            nonisolated(unsafe) let (f, g) = (fb, nb)
            DispatchQueue.concurrentPerform(iterations: m) { cz in
                let stride = [2, 2 * n, 2 * n * n]
                for z in cz * step..<min(n, (cz + 1) * step) { for y in 0..<n { for x in 0..<n {
                    let i = ((z * n + y) * n + x) * 2
                    guard Float(vox[i + 1]) >= minWeight else { continue }
                    let d = Float(vox[i]), c = (cz * m + y / step) * m + x / step
                    f[c] += SIMD2(d, 1)
                    guard abs(d) < 0.7, x > 0, y > 0, z > 0, x < n - 1, y < n - 1, z < n - 1 else { continue }
                    var s = SIMD3<Float>.zero, known = true
                    for a in 0..<3 {
                        guard Float(vox[i + stride[a] + 1]) >= minWeight, Float(vox[i - stride[a] + 1]) >= minWeight else { known = false; break }
                        s[a] = Float(vox[i + stride[a]]) - Float(vox[i - stride[a]])
                    }
                    let l = simd_length(s)
                    if known, l > 1e-4 { g[c] += SIMD4(s / l, 1) }
                } } }
            }
        } }
        blur(&field, m, sigma: settings.blur / size)
        blur(&normal, m, sigma: settings.compare / size)

        let full = Float(step * step * step)
        var loose = [Float](repeating: 0, count: m * m * m)
        let mix: [Float] = (0..<m * m * m).map { i in
            let s = normal[i]
            guard s.w > 0.01 * full else { return 0 }
            let agree = simd_length(SIMD3(s.x, s.y, s.z)) / s.w
            let at = SIMD3<Float>(Float(i % m), Float(i / m % m), Float(i / (m * m)))
            let p: SIMD3<Float> = origin + (at + 0.5) * size
            let single = smoothRamp(0.8 * settings.loose, 1.2 * settings.loose, agree)
            loose[i] = (1 - single) * allow(p)
            return (1 - smoothRamp(settings.noisy, settings.steady, agree)) * single * allow(p)
        }
        let map = Map(amount: loose, side: m, cell: size, origin: origin)
        guard reshape else { return map }
        DispatchQueue.concurrentPerform(iterations: n) { z in
            for y in 0..<n { for x in 0..<n {
                let here = SIMD3<Float>(Float(x), Float(y), Float(z)) + 0.5
                let g: SIMD3<Float> = here / Float(step) - 0.5
                let b = simd_clamp(g.rounded(.down), .zero, SIMD3(repeating: Float(m - 2))), t = simd_clamp(g - b, .zero, .one)
                let bi = (Int(b.z) * m + Int(b.y)) * m + Int(b.x)
                var a: Float = 0, s = SIMD2<Float>.zero
                for k in 0..<8 {
                    let (dx, dy, dz) = (k & 1, k >> 1 & 1, k >> 2)
                    let wx: Float = dx == 1 ? t.x : 1 - t.x, wy: Float = dy == 1 ? t.y : 1 - t.y, wz: Float = dz == 1 ? t.z : 1 - t.z
                    let w: Float = wx * wy * wz
                    let j = bi + (dz * m + dy) * m + dx
                    a += w * mix[j]; s += w * field[j]
                }
                guard a > 0.01, s.y > 0 else { continue }
                let i = ((z * n + y) * n + x) * 2, w = Float(vox[i + 1]), smooth = simd_clamp(s.x / s.y - settings.reach, -1, 1)
                if w >= minWeight {
                    vox[i] = Float16(Float(vox[i]) * (1 - a) + smooth * a)
                } else if a > 0.5, s.y > 0.4 * full {
                    // A gap amid the noise.
                    vox[i] = Float16(smooth); vox[i + 1] = Float16(minWeight)
                } else { continue }
            } }
        }
        return map
    }

    /// Gaussian blur along all three axes of an m x m x m grid (zero outside).
    static func blur<V: SIMD>(_ a: inout [V], _ m: Int, sigma: Float) where V.Scalar == Float {
        let r = max(1, Int((sigma * 2.5).rounded(.up)))
        var kernel = (-r...r).map { exp(-Float($0 * $0) / (2 * sigma * sigma)) }
        let sum = kernel.reduce(0, +)
        kernel = kernel.map { $0 / sum }
        for stride in [1, m, m * m] {
            var b = a
            a.withUnsafeBufferPointer { ap in b.withUnsafeMutableBufferPointer { bp in
                nonisolated(unsafe) let (input, output) = (ap, bp)
                DispatchQueue.concurrentPerform(iterations: m) { z in
                    for y in 0..<m { for x in 0..<m {
                        let i = (z * m + y) * m + x, at = i / stride % m
                        var s = V.zero
                        for o in max(-r, -at)...min(r, m - 1 - at) { s += input[i + o * stride] * kernel[o + r] }
                        output[i] = s
                    } }
                }
            } }
            a = b
        }
    }
}
