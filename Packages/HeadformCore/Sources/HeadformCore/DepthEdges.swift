import Foundation
import simd

/// Which pixels of a depth frame the photo may not show the head at, though
/// the depth says it is there: near where the surface ends.
///
/// At the edge of hair a depth pixel says "hair here" while the photo, much
/// finer, shows what is behind the strands. Painted on, that gives patches of
/// window or wall. Color can't tell the two apart: hair may be white and the
/// wall brown. The shape can: such places are within a centimeter or so of
/// where the surface ends. Views that see the same spot well inside the
/// surface are to be believed instead, and where there are none, the colors
/// around it.
public struct DepthEdges: Sendable {
    public let width: Int
    public let height: Int
    /// One bit per depth pixel, set near the end of the surface.
    public private(set) var bits: [UInt32]

    public struct Settings: Sendable {
        /// How far around a pixel to look (meters on the surface).
        public var reach: Float = 0.010
        /// Share of that neighborhood that isn't the head's.
        public var share: Float = 0.25
        /// Past this much behind the middle of the head, something is not the head.
        public var behind: Float = 0.25
        public init() {}
    }
    /// How much less an edge view counts than one from inside the surface.
    static let weight: Float = 0.02

    public func isNearEdge(_ i: Int) -> Bool { bits[i >> 5] >> UInt32(i & 31) & 1 == 1 }

    /// `headDistance`: from the camera to the middle of the head (meters).
    public init(_ depth: DepthFrame, intrinsics k: SIMD4<Float>, headDistance: Float, settings: Settings = Settings()) {
        let w = depth.width, h = depth.height
        width = w; height = h
        let far = headDistance + settings.behind
        // Summed table of pixels that are not on the head.
        var table = [Int32](repeating: 0, count: (w + 1) * (h + 1))
        var out = [UInt32](repeating: 0, count: (w * h + 31) / 32)
        depth.depth.withUnsafeBufferPointer { d in
            for y in 0..<h {
                var row: Int32 = 0
                for x in 0..<w {
                    let z = d[y * w + x]
                    if !(z > 0 && z < far) { row += 1 }
                    table[(y + 1) * (w + 1) + x + 1] = table[y * (w + 1) + x + 1] + row
                }
            }
            for y in 0..<h { for x in 0..<w {
                let z = d[y * w + x]
                guard z > 0, z < far else { continue }
                let r = max(3, min(60, Int((settings.reach * k.x / z).rounded())))
                let x0 = max(0, x - r), x1 = min(w, x + r + 1), y0 = max(0, y - r), y1 = min(h, y + r + 1)
                let low = table[y1 * (w + 1) + x1] - table[y0 * (w + 1) + x1]
                let off = low - table[y1 * (w + 1) + x0] + table[y0 * (w + 1) + x0]
                let area = Float((x1 - x0) * (y1 - y0))
                if Float(off) >= settings.share * area { out[(y * w + x) >> 5] |= 1 << UInt32((y * w + x) & 31) }
            } }
        }
        bits = out
    }

    /// Takes back the marks on loose hair (`loose`, per vertex; see
    /// `NoisySurface`). It is all edge, so there is no better view to wait for.
    public mutating func spare(_ loose: [Bool], of mesh: ScanMesh, depth: DepthFrame, cameraToWorld: simd_float4x4, intrinsics k: SIMD4<Float>) {
        guard loose.count == mesh.vertexCount else { return }
        let toCamera = cameraToWorld.inverse
        for v in 0..<mesh.vertexCount where loose[v] {
            let q = toCamera * SIMD4(mesh.positions[v], 1), z = -q.z
            guard z > 0.05 else { continue }
            let x = k.x * q.x / z + k.z, y = -k.y * q.y / z + k.w
            guard x >= 0, y >= 0, x < Float(width), y < Float(height) else { continue }
            // Only where it is what the camera sees.
            guard abs(depth.depth[Int(y) * width + Int(x)] - z) < 0.02 else { continue }
            let r = max(1, min(8, Int((0.0015 * k.x / z).rounded(.up))))
            for yy in max(0, Int(y) - r)...min(height - 1, Int(y) + r) { for xx in max(0, Int(x) - r)...min(width - 1, Int(x) + r) {
                bits[(yy * width + xx) >> 5] &= ~(1 << UInt32((yy * width + xx) & 31))
            } }
        }
    }
}
