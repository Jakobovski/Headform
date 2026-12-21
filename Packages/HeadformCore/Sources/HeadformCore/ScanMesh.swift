import simd

/// A triangle mesh with per-vertex normals and colors. Units are meters,
/// in ARKit world space (y up). Triangles wind counter-clockwise when seen
/// from outside the surface.
public struct ScanMesh: Sendable {
    public var positions: [SIMD3<Float>]
    public var normals: [SIMD3<Float>]
    public var colors: [SIMD3<UInt8>]
    public var indices: [UInt32]
    /// Texture coordinates per vertex (glTF convention: origin top left,
    /// v down), when the mesh has a baked texture.
    public var uvs: [SIMD2<Float>] = []
    public var texture: RGBAImage?

    public init(
        positions: [SIMD3<Float>] = [],
        normals: [SIMD3<Float>] = [],
        colors: [SIMD3<UInt8>] = [],
        indices: [UInt32] = []
    ) {
        self.positions = positions
        self.normals = normals
        self.colors = colors
        self.indices = indices
    }

    public var vertexCount: Int { positions.count }
    public var triangleCount: Int { indices.count / 3 }

    /// Axis-aligned bounds, or nil for an empty mesh.
    public var bounds: (min: SIMD3<Float>, max: SIMD3<Float>)? {
        guard var lo = positions.first else { return nil }
        var hi = lo
        for p in positions {
            lo = pointwiseMin(lo, p)
            hi = pointwiseMax(hi, p)
        }
        return (lo, hi)
    }

    /// Signed volume by the divergence theorem. Positive for a closed,
    /// outward-facing mesh.
    public var signedVolume: Float {
        var v: Float = 0
        for t in stride(from: 0, to: indices.count, by: 3) {
            let a = positions[Int(indices[t])]
            let b = positions[Int(indices[t + 1])]
            let c = positions[Int(indices[t + 2])]
            v += dot(a, cross(b, c))
        }
        return v / 6
    }
}

// MARK: - Helpers

@inline(__always) public func normalizeSafe(_ a: SIMD3<Float>, fallback: SIMD3<Float> = SIMD3(0, 1, 0)) -> SIMD3<Float> {
    let l = length(a)
    return l > 1e-12 ? a / l : fallback
}

extension ScanMesh {
    /// True when every edge is shared by exactly two oppositely wound triangles.
    public var isWatertight: Bool {
        guard !indices.isEmpty else { return false }
        var directed = Set<UInt64>()
        directed.reserveCapacity(indices.count)
        for t in stride(from: 0, to: indices.count, by: 3) {
            for k in 0..<3 {
                let a = UInt64(indices[t + k]), b = UInt64(indices[t + (k + 1) % 3])
                if !directed.insert(a << 32 | b).inserted { return false }
            }
        }
        return directed.allSatisfy { directed.contains(($0 & 0xffff_ffff) << 32 | $0 >> 32) }
    }
}
