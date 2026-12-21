import Foundation
import simd

/// Closing holes in a scanned surface.
///
/// A hole is a loop of boundary edges (edges used by one triangle). Each
/// one is patched with rings of new vertices stepping in from its rim to
/// its center, zipped into triangles, then faired with the rim held fixed:
/// interior holes by a thin-plate (bi-Laplacian) relaxation, which carries
/// the surrounding curvature across the patch instead of a flat fan; the
/// open bottom of a whole-head scan by a membrane (Laplacian), which caps
/// it flat like a bust's base.
public enum HoleFilling {
    public struct Options: Sendable {
        /// Fill every hole, including the scan's outer boundary (whole-head
        /// scans). Otherwise the longest loop is the scan's edge and is kept.
        public var closeAll = false
        /// Holes with a longer rim are left open (meters); nil: no limit.
        public var maxPerimeter: Float?
        /// Holes whose rim center falls outside this box stay open (head frame).
        public var regionMin: SIMD3<Float>?
        public var regionMax: SIMD3<Float>?
        /// Holes this small are filled wherever they are (pinholes, and the
        /// gaps left where non-manifold fins were cut out).
        public var repairPerimeter: Float = 0.015
        public init(closeAll: Bool = false, maxPerimeter: Float? = nil,
                    regionMin: SIMD3<Float>? = nil, regionMax: SIMD3<Float>? = nil) {
            self.closeAll = closeAll; self.maxPerimeter = maxPerimeter
            self.regionMin = regionMin; self.regionMax = regionMax
        }

        /// Holes longer than this are patched as part of a rounded head
        /// (fitted around `domeCenter`) rather than a smooth sheet.
        public var domeAbovePerimeter: Float = 0.12
        /// Use domes for large holes (head frame); nil: sheets only.
        public var domes = false

        /// Whole-head scans: close everything, the neck opening included.
        public static let wholeHead: Options = { var o = Options(closeAll: true); o.domes = true; return o }()
        /// Face scans: holes on the face up to 60 mm around (about 2 cm
        /// across: nostrils, eye corners, under the chin), in the head frame
        /// (+y up, +z out of the face, origin between the eyes); the scan's
        /// open edge stays open.
        public static let face = Options(maxPerimeter: 0.06, regionMin: SIMD3(-0.09, -0.16, -0.02),
                                         regionMax: SIMD3(0.09, 0.12, 0.2))
    }

    public struct Report: Codable, Sendable {
        public var holesBefore: Int
        public var holesFilled: Int
        public var holesAfter: Int
        public var addedVertices: Int
        /// Triangles cut out first because their edge had 3+ neighbors.
        public var nonManifoldTrianglesCut: Int = 0
        /// Rim lengths of the filled holes (mm), largest first.
        public var filledPerimetersMM: [Float]
    }

    /// One closed loop of boundary edges, in the direction the adjacent
    /// triangles use them (the hole lies to their right, seen from outside).
    public static func boundaryLoops(_ mesh: ScanMesh) -> [[UInt32]] {
        var directed = Set<UInt64>()
        directed.reserveCapacity(mesh.indices.count)
        for t in stride(from: 0, to: mesh.indices.count, by: 3) {
            for k in 0..<3 {
                let a = UInt64(mesh.indices[t + k]), b = UInt64(mesh.indices[t + (k + 1) % 3])
                directed.insert(a << 32 | b)
            }
        }
        var next = [UInt32: [UInt32]]()
        for e in directed where !directed.contains((e & 0xffff_ffff) << 32 | e >> 32) {
            next[UInt32(e >> 32), default: []].append(UInt32(truncatingIfNeeded: e))
        }
        var loops: [[UInt32]] = []
        // Start from vertices in a fixed order so results are deterministic.
        for start in next.keys.sorted() {
            while let first = next[start]?.popLast() {
                var loop = [start]
                var v = first
                var guardCount = 0
                while v != start, guardCount < 10_000_000 {
                    guardCount += 1
                    // Where several boundaries touch one vertex, a loop can come
                    // back to a vertex it already has: split off that sub-loop.
                    if let at = loop.firstIndex(of: v), at > 0 {
                        loops.append(Array(loop[at...]))
                        loop.removeSubrange((at + 1)...)
                    } else {
                        loop.append(v)
                    }
                    guard let n = next[v]?.popLast() else { break }
                    v = n
                }
                if v == start, loop.count >= 3 { loops.append(loop) }
            }
        }
        return loops.filter { $0.count >= 3 }
    }

    /// Removes triangles on edges that aren't simply shared by two
    /// consistently oriented triangles (fins and sheets where Surface Nets
    /// met an ambiguous cell, mostly in hair), and degenerate ones.
    /// Returns how many were cut; the holes left behind can then be filled.
    @discardableResult
    public static func removeNonManifoldEdges(_ mesh: inout ScanMesh) -> Int {
        var removedTotal = 0
        for _ in 0..<4 {
            // Per undirected edge: uses as low->high and as high->low.
            var count = [UInt64: SIMD2<Int32>](minimumCapacity: mesh.indices.count)
            for t in stride(from: 0, to: mesh.indices.count, by: 3) {
                for k in 0..<3 {
                    let a = UInt64(mesh.indices[t + k]), b = UInt64(mesh.indices[t + (k + 1) % 3])
                    count[min(a, b) << 32 | max(a, b), default: .zero] &+= a < b ? SIMD2(1, 0) : SIMD2(0, 1)
                }
            }
            var kept: [UInt32] = []
            kept.reserveCapacity(mesh.indices.count)
            var removed = 0
            for t in stride(from: 0, to: mesh.indices.count, by: 3) {
                let i0 = mesh.indices[t], i1 = mesh.indices[t + 1], i2 = mesh.indices[t + 2]
                var bad = i0 == i1 || i1 == i2 || i0 == i2
                if !bad {
                    for (a, b) in [(i0, i1), (i1, i2), (i2, i0)] {
                        let c = count[UInt64(min(a, b)) << 32 | UInt64(max(a, b))]!
                        if c.x > 1 || c.y > 1 { bad = true; break }
                    }
                }
                if bad { removed += 1 } else { kept += [i0, i1, i2] }
            }
            mesh.indices = kept
            removedTotal += removed
            if removed == 0 { break }
        }
        if removedTotal > 0 { mesh.removeUnusedVertices() }
        return removedTotal
    }

    public static func perimeter(_ loop: [UInt32], _ p: [SIMD3<Float>]) -> Float {
        var s: Float = 0
        for i in loop.indices { s += simd_distance(p[Int(loop[i])], p[Int(loop[(i + 1) % loop.count])]) }
        return s
    }

    /// Fills holes as `options` allow. Returns the report and the indices of
    /// the new vertices (to color them afterwards).
    @discardableResult
    public static func fill(_ mesh: inout ScanMesh, options: Options) -> (report: Report, added: [Int]) {
        let cut = removeNonManifoldEdges(&mesh)
        let loops = boundaryLoops(mesh)
        let perimeters = loops.map { perimeter($0, mesh.positions) }
        let longest = perimeters.indices.max { perimeters[$0] < perimeters[$1] }
        var added: [Int] = []
        var filled: [Float] = []
        let hasNormals = mesh.normals.count == mesh.vertexCount
        let hasColors = mesh.colors.count == mesh.vertexCount
        let firstNew = mesh.vertexCount
        enum Shape { case sheet, flat, dome(SIMD3<Float>) }
        var patches: [(vertices: Range<Int>, shape: Shape)] = []
        let domeCenter = options.domes ? headCenter(mesh) : nil
        for (li, loop) in loops.enumerated() {
            let isOuter = li == longest
            // The longest loop is the scan's open edge (unless it is only a pinhole).
            if isOuter && !options.closeAll && perimeters[li] > options.repairPerimeter { continue }
            if !options.closeAll && perimeters[li] > options.repairPerimeter {
                if let m = options.maxPerimeter, perimeters[li] > m { continue }
                let c = loop.reduce(SIMD3<Float>.zero) { $0 + mesh.positions[Int($1)] } / Float(loop.count)
                if let lo = options.regionMin, !all(c .>= lo) { continue }
                if let hi = options.regionMax, !all(c .<= hi) { continue }
            }
            var shape = Shape.sheet
            if let c = domeCenter, perimeters[li] > options.domeAbovePerimeter {
                // A planar cut below the head (the neck or shoulder crop) is
                // capped flat like a bust's base; anything else is rounded.
                let ys = loop.map { mesh.positions[Int($0)].y }
                let meanY = ys.reduce(0, +) / Float(ys.count)
                let spread = sqrt(ys.reduce(0) { $0 + ($1 - meanY) * ($1 - meanY) } / Float(ys.count))
                shape = meanY < c.y - 0.06 && spread < 0.015 ? .flat : .dome(c)
            }
            let before = mesh.vertexCount
            if case .dome(let c) = shape { patch(&mesh, loop: loop, dome: c) } else { patch(&mesh, loop: loop) }
            patches.append((before..<mesh.vertexCount, shape))
            filled.append(perimeters[li] * 1000)
        }
        added = Array(firstNew..<mesh.vertexCount)
        if hasNormals { mesh.normals += [SIMD3<Float>](repeating: .zero, count: mesh.vertexCount - mesh.normals.count) }
        if hasColors { mesh.colors += [SIMD3<UInt8>](repeating: SIMD3(200, 200, 200), count: mesh.vertexCount - mesh.colors.count) }
        if !added.isEmpty {
            let adjacency = mesh.vertexAdjacency()
            for p in patches where !p.vertices.isEmpty {
                switch p.shape {
                case .sheet: fair(&mesh, vertices: Array(p.vertices), membrane: false, adjacency: adjacency)
                case .flat: fair(&mesh, vertices: Array(p.vertices), membrane: true, adjacency: adjacency)
                case .dome(let c): fairDome(&mesh, vertices: Array(p.vertices), center: c, adjacency: adjacency)
                }
            }
            if hasColors { diffuseColors(&mesh, into: added) }
            if hasNormals { mesh.recomputeNormals() }
        }
        let after = boundaryLoops(mesh).count
        return (Report(holesBefore: loops.count, holesFilled: filled.count, holesAfter: after,
                       addedVertices: added.count, nonManifoldTrianglesCut: cut,
                       filledPerimetersMM: Array(filled.sorted(by: >).prefix(20))), added)
    }

    /// Rings stepping from the rim to the center, zipped together.
    /// With `dome`, rings start on a sphere-like cap around that center.
    static func patch(_ mesh: inout ScanMesh, loop: [UInt32], dome: SIMD3<Float>? = nil) {
        let n = loop.count
        let rim = loop.map { mesh.positions[Int($0)] }
        var arc = [Float](repeating: 0, count: n + 1)
        for i in 0..<n { arc[i + 1] = arc[i] + simd_distance(rim[i], rim[(i + 1) % n]) }
        let total = max(arc[n], 1e-9)
        let center = rim.reduce(SIMD3<Float>.zero, +) / Float(n)
        let meanRadius = rim.reduce(Float(0)) { $0 + simd_distance($1, center) } / Float(n)
        let edge = total / Float(n)
        let spacing = max(edge, meanRadius / 40)
        let rings = n <= 6 ? 1 : max(1, Int((meanRadius / spacing).rounded()))

        let domeDir = dome.map { c in normalizeSafe(rim.reduce(SIMD3<Float>.zero) { $0 + normalizeSafe($1 - c) }) } ?? .zero
        let domeRadius = dome.map { c in rim.reduce(Float(0)) { $0 + simd_distance($1, c) } / Float(n) } ?? 0
        func rimPoint(_ t: Float) -> SIMD3<Float> {
            let s = t * total
            var lo = 0, hi = n
            while lo + 1 < hi { let mid = (lo + hi) / 2; if arc[mid] <= s { lo = mid } else { hi = mid } }
            let f = (s - arc[lo]) / max(arc[lo + 1] - arc[lo], 1e-12)
            return simd_mix(rim[lo], rim[(lo + 1) % n], SIMD3(repeating: f))
        }

        var outer = loop
        var outerParam = (0..<n).map { arc[$0] / total }
        for k in 1..<rings {
            // Inner rings are shorter: keep their spacing near the ring spacing.
            let shrink = Float(rings - k) / Float(rings)
            let m = max(3, Int(min(Float(n) * shrink, total * shrink / spacing).rounded()))
            let f = Float(k) / Float(rings)
            var ring: [UInt32] = []
            var params: [Float] = []
            for j in 0..<m {
                let t = Float(j) / Float(m)
                ring.append(UInt32(mesh.positions.count))
                let q = rimPoint(t)
                if let c = dome {
                    let d = normalizeSafe(simd_mix(normalizeSafe(q - c), domeDir, SIMD3(repeating: f)))
                    let r = simd_distance(q, c) * (1 - f) + domeRadius * f
                    mesh.positions.append(c + d * r)
                } else {
                    mesh.positions.append(simd_mix(q, center, SIMD3(repeating: f)))
                }
                params.append(t)
            }
            zip(&mesh.indices, outer: outer, outerParam: outerParam, inner: ring, innerParam: params)
            outer = ring; outerParam = params
        }
        let c = UInt32(mesh.positions.count)
        mesh.positions.append(dome.map { $0 + domeDir * domeRadius } ?? center)
        for i in outer.indices {
            mesh.indices += [outer[(i + 1) % outer.count], outer[i], c]
        }
    }

    /// The skull's center: a least-squares sphere through the vertices
    /// above the eyes (head frame), kept near the face anchor's origin.
    static func headCenter(_ mesh: ScanMesh) -> SIMD3<Float> {
        var ata = [Double](repeating: 0, count: 16), atb = [Double](repeating: 0, count: 4)
        var n = 0
        for (i, p) in mesh.positions.enumerated() where p.y > 0.0 && i % 4 == 0 {
            let row = [2 * Double(p.x), 2 * Double(p.y), 2 * Double(p.z), 1]
            let rhs = Double(simd_length_squared(p))
            for a in 0..<4 { atb[a] += row[a] * rhs; for b in 0..<4 { ata[a * 4 + b] += row[a] * row[b] } }
            n += 1
        }
        guard n > 100 else { return .zero }
        // Gaussian elimination on the 4x4 normal equations.
        var m = ata, v = atb
        for col in 0..<4 {
            let pivot = (col..<4).max { abs(m[$0 * 4 + col]) < abs(m[$1 * 4 + col]) }!
            guard abs(m[pivot * 4 + col]) > 1e-12 else { return .zero }
            if pivot != col { for k in 0..<4 { m.swapAt(col * 4 + k, pivot * 4 + k) }; v.swapAt(col, pivot) }
            for r in 0..<4 where r != col {
                let f = m[r * 4 + col] / m[col * 4 + col]
                for k in 0..<4 { m[r * 4 + k] -= f * m[col * 4 + k] }
                v[r] -= f * v[col]
            }
        }
        let c = SIMD3(Float(v[0] / m[0]), Float(v[1] / m[5]), Float(v[2] / m[10]))
        return simd_length(c) < 0.06 ? c : .zero
    }

    /// Fairs a patch as part of a round head: directions from `center` and
    /// distances are each relaxed toward their neighbors' average, rim fixed.
    static func fairDome(_ mesh: inout ScanMesh, vertices: [Int], center: SIMD3<Float>,
                         adjacency: (offsets: [Int], neighbors: [UInt32])) {
        let (offsets, neighbors) = adjacency
        var local = [Int: Int32](minimumCapacity: vertices.count * 2)
        var global: [Int] = []
        for v in vertices { local[v] = Int32(global.count); global.append(v) }
        let freeCount = global.count
        for v in vertices {
            for k in offsets[v]..<offsets[v + 1] where local[Int(neighbors[k])] == nil {
                local[Int(neighbors[k])] = Int32(global.count); global.append(Int(neighbors[k]))
            }
        }
        var dir = global.map { normalizeSafe(mesh.positions[$0] - center) }
        var radius = global.map { simd_distance(mesh.positions[$0], center) }
        let nbrs = (0..<freeCount).map { i in (offsets[global[i]]..<offsets[global[i] + 1]).map { Int(local[Int(neighbors[$0])]!) } }
        let iterations = min(4000, max(50, freeCount * 3 / 2))
        for _ in 0..<iterations {
            for i in 0..<freeCount where !nbrs[i].isEmpty {
                var d = SIMD3<Float>.zero, r: Float = 0
                for j in nbrs[i] { d += dir[j]; r += radius[j] }
                dir[i] = normalizeSafe(d)
                radius[i] = r / Float(nbrs[i].count)
            }
        }
        for i in 0..<freeCount { mesh.positions[global[i]] = center + dir[i] * radius[i] }
    }

    /// Triangulates the band between two loops running the same way, both
    /// parameterized 0..<1 from aligned starting points.
    static func zip(_ indices: inout [UInt32], outer a: [UInt32], outerParam sa: [Float],
                    inner b: [UInt32], innerParam sb: [Float]) {
        var i = 0, j = 0
        let na = a.count, nb = b.count
        while i < na || j < nb {
            let nextA: Float = i + 1 < na ? sa[i + 1] : 1
            let nextB: Float = j + 1 < nb ? sb[j + 1] : 1
            if j >= nb || (i < na && nextA <= nextB) {
                indices += [a[(i + 1) % na], a[i], b[j % nb]]
                i += 1
            } else {
                indices += [b[j], b[(j + 1) % nb], a[i % na]]
                j += 1
            }
        }
    }

    /// Relaxes the new vertices with the rim fixed: bi-Laplacian (smooth
    /// continuation of the surroundings), or Laplacian for `membrane` ones.
    static func fair(_ mesh: inout ScanMesh, vertices: [Int], membrane: Bool,
                     adjacency: (offsets: [Int], neighbors: [UInt32])) {
        let (offsets, neighbors) = adjacency
        // Local numbering: the patch, then its rim ring (fixed).
        var local = [Int: Int32](minimumCapacity: vertices.count * 2)
        var global: [Int] = []
        for v in vertices { local[v] = Int32(global.count); global.append(v) }
        let freeCount = global.count
        for v in vertices {
            for k in offsets[v]..<offsets[v + 1] where local[Int(neighbors[k])] == nil {
                local[Int(neighbors[k])] = Int32(global.count); global.append(Int(neighbors[k]))
            }
        }
        // Neighbor lists in local ids; rim vertices keep only their neighbors
        // inside the support (enough for their Laplacian to see the patch).
        var nOff = [Int](repeating: 0, count: global.count + 1)
        var nIdx: [Int32] = []
        var outside = [SIMD3<Float>](repeating: .zero, count: global.count)  // sum of non-support neighbors
        var degree = [Float](repeating: 0, count: global.count)
        for (i, v) in global.enumerated() {
            for k in offsets[v]..<offsets[v + 1] {
                let u = Int(neighbors[k])
                if let l = local[u] { nIdx.append(l) } else { outside[i] += mesh.positions[u] }
            }
            degree[i] = Float(offsets[v + 1] - offsets[v])
            nOff[i + 1] = nIdx.count
        }
        var pos = global.map { mesh.positions[$0] }
        var lap = [SIMD3<Float>](repeating: .zero, count: global.count)
        func computeLaplacians() {
            for i in 0..<global.count where degree[i] > 0 {
                var s = outside[i]
                for k in nOff[i]..<nOff[i + 1] { s += pos[Int(nIdx[k])] }
                lap[i] = s / degree[i] - pos[i]
            }
        }
        // Diffusion across a patch k vertices wide takes ~k^2 steps.
        let iterations = min(3000, max(20, freeCount * 3 / 2))
        // Membrane first: a good start for the bi-Laplacian too.
        for _ in 0..<iterations {
            computeLaplacians()
            for i in 0..<freeCount { pos[i] += 0.8 * lap[i] }
        }
        if !membrane {
            for _ in 0..<iterations * 2 {
                computeLaplacians()
                for i in 0..<freeCount {
                    var s = SIMD3<Float>.zero
                    let range = nOff[i]..<nOff[i + 1]
                    for k in range { s += lap[Int(nIdx[k])] }
                    // Neighbors outside the support are rim's rim: treat their
                    // Laplacian as the rim's own (smooth surroundings).
                    let bilap = (s + lap[i] * (degree[i] - Float(range.count))) / max(degree[i], 1) - lap[i]
                    pos[i] -= 0.2 * bilap
                }
            }
        }
        for i in 0..<freeCount { mesh.positions[global[i]] = pos[i] }
    }

    /// Colors vertices by diffusing the colors around them inward, one
    /// connected patch at a time. `notFrom`: vertices without a color yet.
    /// `keepLoose`: patches mostly not bordered by known colors keep their own
    /// (the end of a bare arm shouldn't turn the color of the sleeve).
    /// Returns the vertices of those.
    @discardableResult
    static func diffuseColors(_ mesh: inout ScanMesh, into vertices: [Int], notFrom: [Int] = [], keepLoose: Bool = false) -> [Int] {
        let (offsets, neighbors) = mesh.vertexAdjacency()
        var state = [UInt8](repeating: 0, count: mesh.vertexCount)   // 1: to color, 2: put in a patch
        var loose: [Int] = []
        for v in notFrom { state[v] = 3 }
        for v in vertices { state[v] = 1 }
        for start in vertices where state[start] == 1 {
            var patch = [start], next = 0, rim = Set<Int>()
            state[start] = 2
            while next < patch.count {
                let v = patch[next]
                next += 1
                for k in offsets[v]..<offsets[v + 1] {
                    let u = Int(neighbors[k])
                    if state[u] == 0 { rim.insert(u) } else if state[u] == 1 { state[u] = 2; patch.append(u) }
                }
            }
            // A round patch of n vertices has some 3.5 sqrt(n) around it.
            if keepLoose, Float(rim.count) < 1.75 * Float(patch.count).squareRoot() { loose += patch; continue }
            var color = [Int: SIMD3<Float>]()
            for v in rim { color[v] = SIMD3<Float>(mesh.colors[v]) }
            if patch.count > 1000, rim.count > 100 { dropOddColors(&color) }
            diffuse(&mesh, into: patch, from: color, offsets: offsets, neighbors: neighbors)
        }
        return loose
    }

    /// Leaves out what is unlike most of a large patch's rim: a bare arm at
    /// one end of a missing back would tint the whole back.
    private static func dropOddColors(_ color: inout [Int: SIMD3<Float>]) {
        var usual = SIMD3<Float>.zero
        for a in 0..<3 { usual[a] = color.values.map { $0[a] }.sorted()[color.count / 2] }
        let off = color.values.map { simd_distance($0, usual) }.sorted()
        let limit = max(50, 2.5 * off[off.count / 2])
        color = color.filter { simd_distance($0.value, usual) <= limit }
    }

    private static func diffuse(_ mesh: inout ScanMesh, into vertices: [Int], from rim: [Int: SIMD3<Float>],
                                offsets: [Int], neighbors: [UInt32]) {
        let free = Set(vertices)
        var color = rim
        // Seed from the rim, ring by ring, then smooth.
        var frontier = vertices.filter { v in (offsets[v]..<offsets[v + 1]).contains { color[Int(neighbors[$0])] != nil } }
        var assigned = Set(frontier)
        while !frontier.isEmpty {
            var nextFrontier: [Int] = []
            for v in frontier {
                var s = SIMD3<Float>.zero, c = 0
                for k in offsets[v]..<offsets[v + 1] { if let col = color[Int(neighbors[k])] { s += col; c += 1 } }
                if c > 0 { color[v] = s / Float(c) }
                for k in offsets[v]..<offsets[v + 1] {
                    let u = Int(neighbors[k])
                    if free.contains(u), !assigned.contains(u) { assigned.insert(u); nextFrontier.append(u) }
                }
            }
            frontier = nextFrontier
        }
        for _ in 0..<50 {
            for v in vertices {
                var s = SIMD3<Float>.zero, c = 0
                for k in offsets[v]..<offsets[v + 1] { if let col = color[Int(neighbors[k])] { s += col; c += 1 } }
                if c > 0 { color[v] = s / Float(c) }
            }
        }
        for v in vertices {
            guard let c = color[v] else { continue }   // nothing around it either
            let k = simd_clamp(c, SIMD3(repeating: 0), SIMD3(repeating: 255))
            mesh.colors[v] = SIMD3<UInt8>(k.rounded(.toNearestOrAwayFromZero))
        }
    }
}
