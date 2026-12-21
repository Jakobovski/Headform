import simd

/// Naive Surface Nets isosurface extraction (Gibson 1998).
///
/// Each grid cell whose corners straddle the zero level gets one vertex,
/// placed at the mean of its edge crossings. Every sign-changing grid edge
/// emits one quad joining the four cells around it. Compared to Marching
/// Cubes this gives far fewer slivers and a naturally smooth, closed mesh,
/// which suits noisy depth-camera fusion well.
///
/// Memory use is two cell slices, so a 512^3 grid streams through without
/// a full cell index.
public enum SurfaceNets {
    /// - Parameters:
    ///   - grid: the fused volume.
    ///   - minWeight: corners with less accumulated weight count as unseen,
    ///     and cells touching them produce no geometry.
    public static func extract(_ grid: TSDFGrid, minWeight: Float = 1) -> ScanMesh {
        let n = grid.dimension
        let c = n - 1
        guard c > 1 else { return ScanMesh() }
        let nn = n * n
        let vox = grid.voxels

        let cornerOffset: [Int] = (0..<8).map { k in
            (k & 1) + ((k >> 1) & 1) * n + ((k >> 2) & 1) * nn
        }
        let cornerPos: [SIMD3<Float>] = (0..<8).map { k in
            SIMD3(Float(k & 1), Float((k >> 1) & 1), Float((k >> 2) & 1))
        }
        // The 12 cell edges as corner pairs: 4 along x, 4 along y, 4 along z.
        let edgeA: [Int] = [0, 2, 4, 6, 0, 1, 4, 5, 0, 1, 2, 3]
        let edgeB: [Int] = [1, 3, 5, 7, 2, 3, 6, 7, 4, 5, 6, 7]

        var prev = [Int32](repeating: -1, count: c * c)
        var cur = [Int32](repeating: -1, count: c * c)
        var mesh = ScanMesh()
        var vals = [Float](repeating: 0, count: 8)

        @inline(__always) func crosses(_ a: Float, _ b: Float) -> Bool {
            // A sign change between two fully truncated values is a hole
            // boundary or carving artifact, not a surface.
            (a < 0) != (b < 0) && (abs(a) < 0.999 || abs(b) < 0.999)
        }

        func emitQuad(_ a: Int32, _ b: Int32, _ c: Int32, _ d: Int32, flip: Bool) {
            guard a >= 0, b >= 0, c >= 0, d >= 0 else { return }
            let (ua, ub, uc, ud) = (UInt32(a), UInt32(b), UInt32(c), UInt32(d))
            // Split along the shorter diagonal for better-shaped triangles.
            let pa = mesh.positions[Int(a)], pb = mesh.positions[Int(b)]
            let pc = mesh.positions[Int(c)], pd = mesh.positions[Int(d)]
            let acShorter = length(pa - pc) <= length(pb - pd)
            switch (acShorter, flip) {
            case (true, false): mesh.indices += [ua, ub, uc, ua, uc, ud]
            case (true, true): mesh.indices += [ua, uc, ub, ua, ud, uc]
            case (false, false): mesh.indices += [ua, ub, ud, ub, uc, ud]
            case (false, true): mesh.indices += [ua, ud, ub, ub, ud, uc]
            }
        }

        for z in 0..<c {
            swap(&prev, &cur)
            for i in cur.indices { cur[i] = -1 }
            for y in 0..<c {
                for x in 0..<c {
                    let base = (z * n + y) * n + x
                    var negMask = 0
                    var valid = true
                    for k in 0..<8 {
                        let idx = base + cornerOffset[k]
                        if Float(vox[2 * idx + 1]) < minWeight { valid = false; break }
                        let t = Float(vox[2 * idx])
                        vals[k] = t
                        if t < 0 { negMask |= 1 << k }
                    }
                    if !valid || negMask == 0 || negMask == 255 { continue }

                    var sum = SIMD3<Float>.zero
                    var count = 0
                    for e in 0..<12 {
                        let a = edgeA[e], b = edgeB[e]
                        let va = vals[a], vb = vals[b]
                        guard crosses(va, vb) else { continue }
                        let t = va / (va - vb)
                        sum += cornerPos[a] + (cornerPos[b] - cornerPos[a]) * t
                        count += 1
                    }
                    if count == 0 { continue }

                    let local = sum / Float(count)
                    let cell = SIMD3<Float>(Float(x), Float(y), Float(z))
                    let vi = Int32(mesh.positions.count)
                    mesh.positions.append(grid.origin + (cell + local + 0.5) * grid.voxelSize)
                    mesh.colors.append(cellColor(grid, base: base, cornerOffset: cornerOffset))
                    cur[y * c + x] = vi

                    // Quads for the three grid edges leaving this cell's min
                    // corner. All four cells around each edge have index <=
                    // this one, so they are already in `cur` or `prev`.
                    // Winding: (a, b, c, d) faces +axis; flip when the
                    // inside (negative) end is the far end.
                    let v0 = vals[0]
                    let flip = v0 >= 0
                    if y > 0, z > 0, crosses(v0, vals[1]) {
                        emitQuad(prev[(y - 1) * c + x], prev[y * c + x],
                                 cur[y * c + x], cur[(y - 1) * c + x], flip: flip)
                    }
                    if x > 0, z > 0, crosses(v0, vals[2]) {
                        emitQuad(prev[y * c + x - 1], cur[y * c + x - 1],
                                 cur[y * c + x], prev[y * c + x], flip: flip)
                    }
                    if x > 0, y > 0, crosses(v0, vals[4]) {
                        emitQuad(cur[(y - 1) * c + x - 1], cur[(y - 1) * c + x],
                                 cur[y * c + x], cur[y * c + x - 1], flip: flip)
                    }
                }
            }
        }
        mesh.recomputeNormals()
        return mesh
    }

    private static func cellColor(_ grid: TSDFGrid, base: Int, cornerOffset: [Int]) -> SIMD3<UInt8> {
        guard let col = grid.colors else { return SIMD3(200, 200, 200) }
        var sum = SIMD3<Float>.zero
        var weight: Float = 0
        for k in 0..<8 {
            let ci = 4 * (base + cornerOffset[k])
            let w = Float(col[ci + 3])
            guard w > 0 else { continue }
            sum += SIMD3(Float(col[ci]), Float(col[ci + 1]), Float(col[ci + 2])) * w
            weight += w
        }
        guard weight > 0 else { return SIMD3(200, 200, 200) }
        let m = sum / weight
        return SIMD3(UInt8(min(m.x, 255)), UInt8(min(m.y, 255)), UInt8(min(m.z, 255)))
    }
}
