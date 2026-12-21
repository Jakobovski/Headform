import Foundation
import simd

/// UV unwrapping for scanned heads: the mesh is cut into charts, each a
/// connected patch of triangles facing roughly one of six axis directions,
/// projected flat along that direction (at most ~55 degrees of tilt, so at
/// most ~1.7x stretch), and packed into one square atlas at a uniform
/// texel size. Charts are kept free of overlaps (folds such as ears are
/// split off into charts of their own), so every texel belongs to exactly
/// one point of the surface.
///
/// Colors are baked per texel from the photos at that texel's 3D point, so
/// the cuts between charts don't show: both sides of a cut get the same
/// color. Padding around each chart keeps filtering from bleeding.
public enum TextureAtlas {
    public struct Result: Sendable {
        /// The input mesh with vertices duplicated along chart cuts and `uvs` set
        /// (glTF convention: origin top left, v down).
        public var mesh: ScanMesh
        public var chartCount: Int
        /// Edge length of one texel on the surface (meters).
        public var texelSize: Float
        public var size: Int
        /// Per output triangle, its chart.
        public var triangleChart: [Int32]
    }

    static let axes: [SIMD3<Float>] = [SIMD3(1, 0, 0), SIMD3(-1, 0, 0), SIMD3(0, 1, 0),
                                       SIMD3(0, -1, 0), SIMD3(0, 0, 1), SIMD3(0, 0, -1)]

    /// In-plane basis for projecting along axis `a` (right-handed, so the
    /// chart is seen from outside, not mirrored).
    static func basis(_ a: Int) -> (SIMD3<Float>, SIMD3<Float>) {
        let n = axes[a]
        let up: SIMD3<Float> = abs(n.y) > 0.9 ? SIMD3(0, 0, n.y > 0 ? -1 : 1) : SIMD3(0, 1, 0)
        let u = normalize(cross(up, n))
        let v = cross(n, u)
        return (u, v)
    }

    public static func unwrap(_ mesh: ScanMesh, size: Int, padding: Int = 3) -> Result {
        let tCount = mesh.triangleCount
        let P = mesh.positions, I = mesh.indices
        var faceNormal = [SIMD3<Float>](repeating: .zero, count: tCount)
        var area = [Float](repeating: 0, count: tCount)
        for t in 0..<tCount {
            let a = P[Int(I[3 * t])], b = P[Int(I[3 * t + 1])], c = P[Int(I[3 * t + 2])]
            let n = cross(b - a, c - a)
            area[t] = 0.5 * length(n)
            faceNormal[t] = normalizeSafe(n)
        }
        // Spelled out: as one expression this times out Xcode's type checker on CI.
        let centroid: [SIMD3<Float>] = (0..<tCount).map { (t: Int) -> SIMD3<Float> in
            let a: SIMD3<Float> = P[Int(I[3 * t])]
            let b: SIMD3<Float> = P[Int(I[3 * t + 1])]
            let c: SIMD3<Float> = P[Int(I[3 * t + 2])]
            let sum: SIMD3<Float> = a + b + c
            return sum / 3
        }
        // Triangle adjacency across shared edges.
        let adjacency = triangleAdjacency(I, tCount: tCount)

        var label = faceNormal.map { n -> Int8 in
            var best = 0, bestDot: Float = -2
            for (k, a) in axes.enumerated() where dot(n, a) > bestDot { best = k; bestDot = dot(n, a) }
            return Int8(best)
        }
        // Smooth labels so noisy areas (hair) don't shatter into slivers:
        // follow the neighbors' majority when the tilt stays acceptable.
        for _ in 0..<3 {
            var next = label
            for t in 0..<tCount {
                var counts = [Int](repeating: 0, count: 6)
                for k in 0..<3 { let o = adjacency[3 * t + k]; if o >= 0 { counts[Int(label[Int(o)])] += 1 } }
                if let m = counts.indices.max(by: { counts[$0] < counts[$1] }), counts[m] >= 2,
                   Int8(m) != label[t], dot(faceNormal[t], axes[m]) > 0.35 {
                    next[t] = Int8(m)
                }
            }
            label = next
        }

        // Charts: connected triangles with the same label. Overlaps inside a
        // chart (folds) are split off and re-charted until none are left.
        let totalArea = area.reduce(0, +)
        // Provisional texel size, only for overlap tests (packing fixes the real one).
        let probe = max(sqrt(totalArea / Float(size * size) * 2.2), 1e-5)
        /// Surfaces further apart than this must not share a texel; closer
        /// than this it is only ripples in the surface noise.
        let apart: Float = 0.002
        /// The cells of a triangle; for a sliver between their centers, the one it is in.
        func forEachOwnCell(_ q: [SIMD2<Float>], _ body: (Int, Int) -> Void) {
            var any = false
            forEachCell(q[0], q[1], q[2]) { x, y in any = true; body(x, y) }
            if !any {
                let m = (q[0] + q[1] + q[2]) / 3
                body(Int(m.x.rounded(.down)), Int(m.y.rounded(.down)))
            }
        }
        var chartOf = [Int32](repeating: -1, count: tCount)
        var charts: [[Int32]] = []
        var pending = Array(0..<Int32(tCount))
        var round = 0
        while !pending.isEmpty && round < 8 {
            round += 1
            let inPending = Set(pending)
            var parent = [Int32: Int32]()
            func find(_ x: Int32) -> Int32 {
                var r = x
                while let p = parent[r], p != r { r = p }
                var y = x
                while let p = parent[y], p != r { parent[y] = r; y = p }
                return r
            }
            for t in pending { parent[t] = t }
            for t in pending {
                for k in 0..<3 {
                    let o = adjacency[3 * Int(t) + k]
                    guard o >= 0, inPending.contains(o), label[Int(o)] == label[Int(t)] else { continue }
                    let a = find(t), b = find(o)
                    if a != b { parent[max(a, b)] = min(a, b) }
                }
            }
            var groups = [Int32: [Int32]]()
            for t in pending { groups[find(t), default: []].append(t) }
            var leftover: [Int32] = []
            for (_, tris) in groups.sorted(by: { $0.key < $1.key }) {
                let (u, v) = basis(Int(label[Int(tris[0])]))
                var occupied = [Int64: Int32]()
                var kept: [Int32] = []
                for t in tris {
                    let q = (0..<3).map { k -> SIMD2<Float> in
                        let p = P[Int(I[3 * Int(t) + k])]
                        return SIMD2(dot(p, u), dot(p, v)) / probe
                    }
                    var cells: [Int64] = []
                    var clash = false
                    forEachOwnCell(q) { x, y in
                        let key = Int64(x) << 32 | Int64(UInt32(bitPattern: Int32(y)))
                        // Only real folds count (an ear over the hair behind it).
                        if let o = occupied[key], simd_distance(centroid[Int(o)], centroid[Int(t)]) > apart { clash = true }
                        cells.append(key)
                    }
                    if clash && round < 8 { leftover.append(t); continue }
                    for c in cells { occupied[c] = t }
                    kept.append(t)
                }
                if !kept.isEmpty {
                    for t in kept { chartOf[Int(t)] = Int32(charts.count) }
                    charts.append(kept)
                }
            }
            pending = leftover
        }

        // Fold tiny charts (noise in hair, leftovers) into a neighboring chart
        // that also faces their way: each chart costs padding in the atlas.
        // Not where they would land on texels the neighbor already uses: the
        // inside of a nostril would be painted onto the lip.
        var occupied = [[Int64: Int32]?](repeating: nil, count: charts.count)
        func cells(_ t: Int32, _ axis: Int) -> [Int64] {
            let (u, v) = basis(axis)
            let q = (0..<3).map { k -> SIMD2<Float> in
                let p = P[Int(I[3 * Int(t) + k])]
                return SIMD2(dot(p, u), dot(p, v)) / probe
            }
            var out: [Int64] = []
            forEachOwnCell(q) { x, y in out.append(Int64(x) << 32 | Int64(UInt32(bitPattern: Int32(y)))) }
            return out
        }
        for _ in 0..<4 {
            var merged = false
            for c in charts.indices where !charts[c].isEmpty && charts[c].count < 400 {
                var votes = [Int32: Int]()
                for t in charts[c] {
                    for k in 0..<3 {
                        let o = adjacency[3 * Int(t) + k]
                        if o >= 0, chartOf[Int(o)] != Int32(c) { votes[chartOf[Int(o)], default: 0] += 1 }
                    }
                }
                for (target, _) in votes.sorted(by: { $0.value > $1.value }) {
                    let ti = Int(target)
                    guard charts[ti].count >= charts[c].count else { continue }
                    let axis = axes[Int(label[Int(charts[ti][0])])]
                    guard charts[c].allSatisfy({ dot(faceNormal[Int($0)], axis) > 0.1 }) else { continue }
                    let targetAxis = Int(label[Int(charts[ti][0])])
                    if occupied[ti] == nil {
                        var used = [Int64: Int32]()
                        for t in charts[ti] { for key in cells(t, targetAxis) { used[key] = t } }
                        occupied[ti] = used
                    }
                    let mine = charts[c].map { ($0, cells($0, targetAxis)) }
                    let clash = mine.contains { t, keys in
                        keys.contains { key in occupied[ti]![key].map { simd_distance(centroid[Int($0)], centroid[Int(t)]) > apart } ?? false }
                    }
                    if clash { continue }
                    for (t, keys) in mine { for key in keys { occupied[ti]![key] = t } }
                    occupied[c] = nil
                    for t in charts[c] { chartOf[Int(t)] = target; label[Int(t)] = label[Int(charts[ti][0])] }
                    charts[ti] += charts[c]
                    charts[c] = []
                    merged = true
                    break
                }
            }
            if !merged { break }
        }
        charts.removeAll { $0.isEmpty }
        // Where small ripples still share a texel, the outermost surface is the
        // one that is seen: texels are painted in triangle order, so it goes last.
        for c in charts.indices {
            let axis = axes[Int(label[Int(charts[c][0])])]
            charts[c] = charts[c].map { ($0, dot(centroid[Int($0)], axis)) }.sorted { $0.1 < $1.1 }.map(\.0)
        }
        for (c, tris) in charts.enumerated() { for t in tris { chartOf[Int(t)] = Int32(c) } }

        // Chart extents in the plane (meters).
        struct Box { var lo: SIMD2<Float>; var hi: SIMD2<Float>; var axis: Int }
        var boxes: [Box] = charts.map { tris in
            let (u, v) = basis(Int(label[Int(tris[0])]))
            var lo = SIMD2<Float>(repeating: .greatestFiniteMagnitude), hi = -lo
            for t in tris { for k in 0..<3 {
                let p = P[Int(I[3 * Int(t) + k])]
                let q = SIMD2(dot(p, u), dot(p, v))
                lo = pointwiseMin(lo, q); hi = pointwiseMax(hi, q)
            } }
            return Box(lo: lo, hi: hi, axis: Int(label[Int(tris[0])]))
        }

        // Pack: shelves, tallest first; shrink the scale until it fits.
        func pack(_ scale: Float) -> [SIMD2<Int>]? {
            let order = boxes.indices.sorted { (boxes[$0].hi.y - boxes[$0].lo.y) > (boxes[$1].hi.y - boxes[$1].lo.y) }
            var origin = [SIMD2<Int>](repeating: .zero, count: boxes.count)
            var x = 0, y = 0, shelf = 0
            for c in order {
                let w = Int(((boxes[c].hi.x - boxes[c].lo.x) * scale).rounded(.up)) + 2 * padding + 1
                let h = Int(((boxes[c].hi.y - boxes[c].lo.y) * scale).rounded(.up)) + 2 * padding + 1
                if w > size { return nil }
                if x + w > size { x = 0; y += shelf; shelf = 0 }
                if y + h > size { return nil }
                origin[c] = SIMD2(x, y)
                x += w; shelf = max(shelf, h)
            }
            return origin
        }
        let boxArea = boxes.reduce(Float(0)) { $0 + ($1.hi.x - $1.lo.x) * ($1.hi.y - $1.lo.y) }
        var scale = sqrt(Float(size * size) * 0.8 / max(boxArea, 1e-12))
        var origins = pack(scale)
        while origins == nil { scale *= 0.96; origins = pack(scale) }

        // Output mesh: one vertex per (vertex, chart) pair.
        var out = ScanMesh()
        out.positions.reserveCapacity(mesh.vertexCount + mesh.vertexCount / 4)
        var uvs: [SIMD2<Float>] = []
        var remap = [Int64: UInt32]()
        let hasNormals = mesh.normals.count == mesh.vertexCount, hasColors = mesh.colors.count == mesh.vertexCount
        var triangleChart: [Int32] = []
        triangleChart.reserveCapacity(tCount)
        for (c, tris) in charts.enumerated() {
            let (u, v) = basis(boxes[c].axis)
            let o = origins![c]
            for t in tris {
                for k in 0..<3 {
                    let vi = I[3 * Int(t) + k]
                    let key = Int64(vi) << 32 | Int64(c)
                    if let n = remap[key] { out.indices.append(n); continue }
                    let p = P[Int(vi)]
                    let q = (SIMD2(dot(p, u), dot(p, v)) - boxes[c].lo) * scale
                    let px = Float(o.x + padding) + 0.5 + q.x
                    let py = Float(o.y + padding) + 0.5 + q.y
                    let n = UInt32(out.positions.count)
                    remap[key] = n
                    out.positions.append(p)
                    if hasNormals { out.normals.append(mesh.normals[Int(vi)]) }
                    if hasColors { out.colors.append(mesh.colors[Int(vi)]) }
                    // glTF convention: origin at the image's top left, v down (row py).
                    uvs.append(SIMD2(px / Float(size), py / Float(size)))
                    out.indices.append(n)
                }
                triangleChart.append(Int32(c))
            }
        }
        out.uvs = uvs
        return Result(mesh: out, chartCount: charts.count, texelSize: 1 / scale, size: size, triangleChart: triangleChart)
    }

    static func triangleAdjacency(_ I: [UInt32], tCount: Int) -> [Int32] {
        var adjacency = [Int32](repeating: -1, count: 3 * tCount)
        var edges = [UInt64: Int32](minimumCapacity: 3 * tCount)
        for t in 0..<tCount {
            for k in 0..<3 {
                let a = UInt64(I[3 * t + k]), b = UInt64(I[3 * t + (k + 1) % 3])
                let key = min(a, b) << 32 | max(a, b)
                if let o = edges[key] {
                    adjacency[3 * t + k] = o
                    for j in 0..<3 {
                        let c = UInt64(I[3 * Int(o) + j]), d = UInt64(I[3 * Int(o) + (j + 1) % 3])
                        if min(c, d) << 32 | max(c, d) == key { adjacency[3 * Int(o) + j] = Int32(t) }
                    }
                } else {
                    edges[key] = Int32(t)
                }
            }
        }
        return adjacency
    }

    /// Calls `body` for every integer cell whose center lies inside the triangle.
    static func forEachCell(_ a: SIMD2<Float>, _ b: SIMD2<Float>, _ c: SIMD2<Float>, _ body: (Int, Int) -> Void) {
        let lo = pointwiseMin(a, pointwiseMin(b, c)), hi = pointwiseMax(a, pointwiseMax(b, c))
        let d = (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)
        guard abs(d) > 1e-12 else { return }
        for y in Int((lo.y - 0.5).rounded(.up))...max(Int((lo.y - 0.5).rounded(.up)), Int((hi.y - 0.5).rounded(.down))) {
            let py = Float(y) + 0.5
            for x in Int((lo.x - 0.5).rounded(.up))...max(Int((lo.x - 0.5).rounded(.up)), Int((hi.x - 0.5).rounded(.down))) {
                let px = Float(x) + 0.5
                let w0 = ((b.x - px) * (c.y - py) - (b.y - py) * (c.x - px)) / d
                let w1 = ((c.x - px) * (a.y - py) - (c.y - py) * (a.x - px)) / d
                let w2 = 1 - w0 - w1
                if w0 > 0, w1 > 0, w2 > 0 { body(x, y) }
            }
        }
    }

    /// Texels covered by the unwrapped mesh, with their surface point and normal.
    public struct Texels: Sendable {
        public var index: [UInt32]          // y * size + x
        public var position: [SIMD3<Float>]
        public var normal: [SIMD3<Float>]
        /// The mesh's vertex color there (fallback for texels no photo saw).
        public var color: [SIMD3<UInt8>]
    }

    /// Rasterizes every triangle in texture space (texel centers).
    public static func rasterize(_ mesh: ScanMesh, size: Int) -> Texels {
        let tCount = mesh.triangleCount
        let chunks = max(1, min(64, tCount / 2000))
        var parts = [Texels](repeating: Texels(index: [], position: [], normal: [], color: []), count: chunks)
        let hasNormals = mesh.normals.count == mesh.vertexCount
        let hasColors = mesh.colors.count == mesh.vertexCount
        parts.withUnsafeMutableBufferPointer { buf in
            DispatchQueue.concurrentPerform(iterations: chunks) { c in
                var part = Texels(index: [], position: [], normal: [], color: [])
                let start = c * tCount / chunks, end = (c + 1) * tCount / chunks
                for t in start..<end {
                    let i = (0..<3).map { Int(mesh.indices[3 * t + $0]) }
                    let q = i.map { mesh.uvs[$0] * Float(size) }
                    let p = i.map { mesh.positions[$0] }
                    let n = i.map { hasNormals ? mesh.normals[$0] : .zero }
                    let col = i.map { hasColors ? SIMD3<Float>(mesh.colors[$0]) : SIMD3<Float>(repeating: 200) }
                    let d = (q[1].x - q[0].x) * (q[2].y - q[0].y) - (q[1].y - q[0].y) * (q[2].x - q[0].x)
                    guard abs(d) > 1e-12 else { continue }
                    forEachCell(q[0], q[1], q[2]) { x, y in
                        guard x >= 0, y >= 0, x < size, y < size else { return }
                        let px = Float(x) + 0.5, py = Float(y) + 0.5
                        let w0 = ((q[1].x - px) * (q[2].y - py) - (q[1].y - py) * (q[2].x - px)) / d
                        let w1 = ((q[2].x - px) * (q[0].y - py) - (q[2].y - py) * (q[0].x - px)) / d
                        let w2 = 1 - w0 - w1
                        part.index.append(UInt32(y * size + x))
                        part.position.append(p[0] * w0 + p[1] * w1 + p[2] * w2)
                        part.normal.append(normalizeSafe(n[0] * w0 + n[1] * w1 + n[2] * w2))
                        let cc = simd_clamp(col[0] * w0 + col[1] * w1 + col[2] * w2, SIMD3(repeating: 0), SIMD3(repeating: 255))
                        part.color.append(SIMD3<UInt8>(cc.rounded(.toNearestOrAwayFromZero)))
                    }
                }
                buf[c] = part
            }
        }
        var all = Texels(index: [], position: [], normal: [], color: [])
        let total = parts.reduce(0) { $0 + $1.index.count }
        all.index.reserveCapacity(total); all.position.reserveCapacity(total); all.normal.reserveCapacity(total)
        all.color.reserveCapacity(total)
        for p in parts { all.index += p.index; all.position += p.position; all.normal += p.normal; all.color += p.color }
        // A sliver can miss every texel center. If it is a chart of its own,
        // nothing would ever paint the texel it samples and it would show
        // black, so give it the one under its middle.
        var covered = [Bool](repeating: false, count: size * size)
        for i in all.index { covered[Int(i)] = true }
        for t in 0..<tCount {
            let i = (0..<3).map { Int(mesh.indices[3 * t + $0]) }
            let uv = (mesh.uvs[i[0]] + mesh.uvs[i[1]] + mesh.uvs[i[2]]) / 3 * Float(size)
            let x = Int(uv.x), y = Int(uv.y)
            guard x >= 0, y >= 0, x < size, y < size, !covered[y * size + x] else { continue }
            covered[y * size + x] = true
            all.index.append(UInt32(y * size + x))
            all.position.append((mesh.positions[i[0]] + mesh.positions[i[1]] + mesh.positions[i[2]]) / 3)
            all.normal.append(hasNormals ? normalizeSafe(mesh.normals[i[0]] + mesh.normals[i[1]] + mesh.normals[i[2]]) : .zero)
            let c = hasColors ? i.reduce(SIMD3<Float>.zero) { $0 + SIMD3<Float>(mesh.colors[$1]) } / 3 : SIMD3(repeating: 200)
            all.color.append(SIMD3<UInt8>(c.rounded(.toNearestOrAwayFromZero)))
        }
        return all
    }

    /// Gives the empty rest of the image the colors nearest to it, coarsely:
    /// JPEG compresses in blocks, and smaller copies of the texture average
    /// over many texels, so a black background would draw dark seams.
    public static func fillBackground(_ image: inout RGBAImage, filled: [Bool]) {
        let cell = 8, w = (image.width + cell - 1) / cell, h = (image.height + cell - 1) / cell
        var coarse = [SIMD4<Float>](repeating: .zero, count: w * h)
        for y in 0..<image.height { for x in 0..<image.width where filled[y * image.width + x] {
            let i = 4 * (y * image.width + x)
            coarse[y / cell * w + x / cell] += SIMD4(Float(image.pixels[i]), Float(image.pixels[i + 1]), Float(image.pixels[i + 2]), 1)
        } }
        coarse = spread(coarse, w, h)
        for y in 0..<image.height { for x in 0..<image.width where !filled[y * image.width + x] {
            let c = coarse[y / cell * w + x / cell], i = 4 * (y * image.width + x)
            guard c.w > 0 else { continue }
            image.pixels[i] = UInt8(c.x / c.w); image.pixels[i + 1] = UInt8(c.y / c.w); image.pixels[i + 2] = UInt8(c.z / c.w)
            image.pixels[i + 3] = 255
        } }
    }

    /// Fills empty cells from ever coarser copies of the grid.
    private static func spread(_ a: [SIMD4<Float>], _ w: Int, _ h: Int) -> [SIMD4<Float>] {
        guard w > 1 || h > 1, a.contains(where: { $0.w == 0 }) else { return a }
        let hw = (w + 1) / 2, hh = (h + 1) / 2
        var half = [SIMD4<Float>](repeating: .zero, count: hw * hh)
        for y in 0..<h { for x in 0..<w { half[y / 2 * hw + x / 2] += a[y * w + x] } }
        half = spread(half, hw, hh)
        var out = a
        for y in 0..<h { for x in 0..<w where a[y * w + x].w == 0 { out[y * w + x] = half[y / 2 * hw + x / 2] } }
        return out
    }

    /// Spreads colored texels outward into empty ones (chart padding), so
    /// filtering at chart edges never reads background.
    public static func dilate(_ image: inout RGBAImage, filled: inout [Bool], iterations: Int) {
        let w = image.width, h = image.height
        for _ in 0..<iterations {
            var add: [(Int, SIMD3<Int>)] = []
            for y in 0..<h {
                for x in 0..<w where !filled[y * w + x] {
                    var sum = SIMD3<Int>.zero, n = 0
                    for (dx, dy) in [(-1, 0), (1, 0), (0, -1), (0, 1), (-1, -1), (1, 1), (-1, 1), (1, -1)] {
                        let xx = x + dx, yy = y + dy
                        guard xx >= 0, yy >= 0, xx < w, yy < h, filled[yy * w + xx] else { continue }
                        let i = 4 * (yy * w + xx)
                        sum &+= SIMD3(Int(image.pixels[i]), Int(image.pixels[i + 1]), Int(image.pixels[i + 2])); n += 1
                    }
                    if n > 0 { add.append((y * w + x, sum / n)) }
                }
            }
            if add.isEmpty { break }
            for (i, c) in add {
                image.pixels[4 * i] = UInt8(c.x); image.pixels[4 * i + 1] = UInt8(c.y); image.pixels[4 * i + 2] = UInt8(c.z)
                image.pixels[4 * i + 3] = 255
                filled[i] = true
            }
        }
    }
}
