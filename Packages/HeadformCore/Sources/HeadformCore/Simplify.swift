import Foundation
import simd

/// Quadric error mesh simplification (Garland and Heckbert): repeatedly
/// collapses the edge whose merged vertex strays least from the planes of
/// the triangles around it. Open edges are held in place, collapses that
/// would flip a triangle or pinch the surface are refused.
///
/// For the detailed build: the photo texture carries the fine detail, so
/// the mesh under it can be a few hundred thousand triangles instead of a
/// million, which keeps the files small enough to send.
extension ScanMesh {
    /// `importance` (default 1) scales the error around a point: where it is
    /// larger, triangles stay smaller.
    public func simplified(toTriangles target: Int, importance: ((SIMD3<Float>) -> Float)? = nil) -> ScanMesh {
        guard triangleCount > target, target > 0 else { return self }
        let vCount = vertexCount
        var pos = positions.map { SIMD3<Double>($0) }
        var tris = (0..<triangleCount).map { SIMD3<Int32>(Int32(indices[3 * $0]), Int32(indices[3 * $0 + 1]), Int32(indices[3 * $0 + 2])) }
        var alive = [Bool](repeating: true, count: tris.count)
        var aliveCount = tris.count

        // Quadrics as symmetric 4x4 (10 coefficients).
        var quadric = [simd_double4x4](repeating: simd_double4x4(), count: vCount)
        func plane(_ t: SIMD3<Int32>) -> SIMD4<Double>? {
            let a = pos[Int(t.x)], b = pos[Int(t.y)], c = pos[Int(t.z)]
            let n = cross(b - a, c - a)
            let len = simd_length(n)
            guard len > 1e-18 else { return nil }
            let u = n / len
            return SIMD4(u, -dot(u, a)) * sqrt(len / 2)  // area weighted
        }
        func outer(_ p: SIMD4<Double>) -> simd_double4x4 {
            simd_double4x4(columns: (p * p.x, p * p.y, p * p.z, p * p.w))
        }
        // Vertex -> triangles.
        var vt = [[Int32]](repeating: [], count: vCount)
        for (i, t) in tris.enumerated() {
            vt[Int(t.x)].append(Int32(i)); vt[Int(t.y)].append(Int32(i)); vt[Int(t.z)].append(Int32(i))
            if let p = plane(t) {
                let scale = importance.map { Double($0(positions[Int(t.x)])) } ?? 1
                let q = outer(p) * scale
                quadric[Int(t.x)] += q; quadric[Int(t.y)] += q; quadric[Int(t.z)] += q
            }
        }
        // Open edges: a steep plane through the edge, perpendicular to its
        // triangle, keeps the border where it is.
        var edgeUse = [UInt64: Int32](minimumCapacity: tris.count * 2)
        func key(_ a: Int32, _ b: Int32) -> UInt64 { UInt64(UInt32(min(a, b))) << 32 | UInt64(UInt32(max(a, b))) }
        for t in tris { for (a, b) in [(t.x, t.y), (t.y, t.z), (t.z, t.x)] { edgeUse[key(a, b), default: 0] += 1 } }
        for t in tris {
            for (a, b) in [(t.x, t.y), (t.y, t.z), (t.z, t.x)] where edgeUse[key(a, b)] == 1 {
                let pa = pos[Int(a)], pb = pos[Int(b)], pc = pos[Int(t.x + t.y + t.z - a - b)]
                let n = cross(pb - pa, pc - pa)
                let e = pb - pa
                let side = cross(e, n)
                let len = simd_length(side)
                guard len > 1e-18 else { continue }
                let u = side / len
                let p = SIMD4(u, -dot(u, pa)) * (simd_length(e) * 10)
                let q = outer(p)
                quadric[Int(a)] += q; quadric[Int(b)] += q
            }
        }
        edgeUse.removeAll()

        func cost(_ q: simd_double4x4, _ p: SIMD3<Double>) -> Double {
            let v = SIMD4(p, 1)
            return max(0, dot(v, q * v))
        }
        func best(_ a: Int, _ b: Int) -> (SIMD3<Double>, Double) {
            let q = quadric[a] + quadric[b]
            let m = simd_double3x3(SIMD3(q.columns.0.x, q.columns.0.y, q.columns.0.z),
                                   SIMD3(q.columns.1.x, q.columns.1.y, q.columns.1.z),
                                   SIMD3(q.columns.2.x, q.columns.2.y, q.columns.2.z))
            let rhs = -SIMD3(q.columns.3.x, q.columns.3.y, q.columns.3.z)
            var candidates = [pos[a], pos[b], (pos[a] + pos[b]) / 2]
            if abs(m.determinant) > 1e-24 {
                let p = m.inverse * rhs
                // Stay near the edge: far-away optima come from flat regions.
                if simd_distance(p, (pos[a] + pos[b]) / 2) < simd_distance(pos[a], pos[b]) * 2 { candidates.insert(p, at: 0) }
            }
            var bestP = candidates[0], bestC = Double.infinity
            for p in candidates { let c = cost(q, p); if c < bestC { bestC = c; bestP = p } }
            return (bestP, bestC)
        }

        // Min-heap of (cost, a, b, stamp a, stamp b).
        struct Entry { var cost: Double; var a: Int32; var b: Int32; var sa: UInt32; var sb: UInt32 }
        var heap: [Entry] = []
        heap.reserveCapacity(tris.count * 2)
        var stamp = [UInt32](repeating: 0, count: vCount)
        func push(_ e: Entry) {
            heap.append(e)
            var i = heap.count - 1
            while i > 0 {
                let p = (i - 1) / 2
                if heap[p].cost <= heap[i].cost { break }
                heap.swapAt(p, i); i = p
            }
        }
        func pop() -> Entry {
            let top = heap[0]
            let last = heap.removeLast()
            if !heap.isEmpty {
                heap[0] = last
                var i = 0
                while true {
                    let l = 2 * i + 1, r = l + 1
                    var m = i
                    if l < heap.count, heap[l].cost < heap[m].cost { m = l }
                    if r < heap.count, heap[r].cost < heap[m].cost { m = r }
                    if m == i { break }
                    heap.swapAt(i, m); i = m
                }
            }
            return top
        }
        var seen = Set<UInt64>(minimumCapacity: tris.count * 2)
        for t in tris {
            for (a, b) in [(t.x, t.y), (t.y, t.z), (t.z, t.x)] where seen.insert(key(a, b)).inserted {
                let c = best(Int(a), Int(b)).1
                push(Entry(cost: c, a: a, b: b, sa: 0, sb: 0))
            }
        }
        seen.removeAll()

        var removedVertex = [Bool](repeating: false, count: vCount)
        var col = colors.count == vCount ? colors.map { SIMD3<Float>($0) } : []
        func neighbors(_ v: Int) -> Set<Int32> {
            var s = Set<Int32>()
            for t in vt[v] where alive[Int(t)] { let tri = tris[Int(t)]; s.insert(tri.x); s.insert(tri.y); s.insert(tri.z) }
            s.remove(Int32(v))
            return s
        }
        while aliveCount > target, !heap.isEmpty {
            let e = pop()
            let a = Int(e.a), b = Int(e.b)
            guard !removedVertex[a], !removedVertex[b], stamp[a] == e.sa, stamp[b] == e.sb else { continue }
            // Link condition: the edge's ends may share only the one or two
            // vertices across the edge, or the surface pinches.
            let na = neighbors(a), nb = neighbors(b)
            guard na.contains(Int32(b)) else { continue }
            let shared = na.intersection(nb)
            var edgeTris = 0
            for t in vt[a] where alive[Int(t)] {
                let tri = tris[Int(t)]
                if tri.x == Int32(b) || tri.y == Int32(b) || tri.z == Int32(b) { edgeTris += 1 }
            }
            guard shared.count == edgeTris else { continue }
            let (p, _) = best(a, b)
            // Refuse collapses that flip or crush a remaining triangle.
            var ok = true
            for v in [a, b] {
                for t in vt[v] where alive[Int(t)] {
                    let tri = tris[Int(t)]
                    if tri.x == Int32(b) && v == a || tri.y == Int32(b) && v == a || tri.z == Int32(b) && v == a { continue }
                    if v == b, tri.x == Int32(a) || tri.y == Int32(a) || tri.z == Int32(a) { continue }
                    let ids = [tri.x, tri.y, tri.z]
                    let before = cross(pos[Int(ids[1])] - pos[Int(ids[0])], pos[Int(ids[2])] - pos[Int(ids[0])])
                    let moved = ids.map { Int($0) == v ? p : pos[Int($0)] }
                    let after = cross(moved[1] - moved[0], moved[2] - moved[0])
                    let la = simd_length(after), lb = simd_length(before)
                    if la < 1e-20 || dot(after, before) < 0.3 * la * lb { ok = false; break }
                }
                if !ok { break }
            }
            guard ok else { continue }
            // Collapse b into a.
            pos[a] = p
            quadric[a] += quadric[b]
            if !col.isEmpty { col[a] = (col[a] + col[b]) / 2 }
            removedVertex[b] = true
            for t in vt[b] where alive[Int(t)] {
                var tri = tris[Int(t)]
                if tri.x == Int32(a) || tri.y == Int32(a) || tri.z == Int32(a) {
                    alive[Int(t)] = false; aliveCount -= 1
                    continue
                }
                if tri.x == Int32(b) { tri.x = Int32(a) }
                if tri.y == Int32(b) { tri.y = Int32(a) }
                if tri.z == Int32(b) { tri.z = Int32(a) }
                tris[Int(t)] = tri
                vt[a].append(t)
            }
            vt[b] = []
            vt[a] = vt[a].filter { alive[Int($0)] }
            stamp[a] &+= 1
            for n in neighbors(a) {
                let (_, c) = best(a, Int(n))
                push(Entry(cost: c, a: Int32(a), b: n, sa: stamp[a], sb: stamp[Int(n)]))
            }
            // Old entries from b's other neighbors are now stale through b's removal.
        }

        var out = ScanMesh()
        var remap = [Int32](repeating: -1, count: vCount)
        for (i, t) in tris.enumerated() where alive[i] {
            for v in [t.x, t.y, t.z] {
                if remap[Int(v)] < 0 {
                    remap[Int(v)] = Int32(out.positions.count)
                    out.positions.append(SIMD3<Float>(pos[Int(v)]))
                    if !col.isEmpty { out.colors.append(SIMD3<UInt8>(simd_clamp(col[Int(v)], SIMD3(repeating: 0), SIMD3(repeating: 255)).rounded(.toNearestOrAwayFromZero))) }
                }
                out.indices.append(UInt32(remap[Int(v)]))
            }
        }
        out.recomputeNormals()
        return out
    }
}
