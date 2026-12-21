import simd

/// Mesh cleanup passes used after extraction.
extension ScanMesh {
    /// Area-weighted vertex normals.
    public mutating func recomputeNormals() {
        var acc = [SIMD3<Float>](repeating: .zero, count: positions.count)
        for t in stride(from: 0, to: indices.count, by: 3) {
            let a = Int(indices[t]), b = Int(indices[t + 1]), c = Int(indices[t + 2])
            let fn = cross(positions[b] - positions[a], positions[c] - positions[a])
            acc[a] += fn
            acc[b] += fn
            acc[c] += fn
        }
        normals = acc.map { normalizeSafe($0) }
    }

    /// Drops every triangle with a vertex below `y` (world up is +y), e.g.
    /// the table or floor an object stands on.
    public mutating func removeTriangles(belowY y: Float) {
        var kept: [UInt32] = []
        kept.reserveCapacity(indices.count)
        for t in stride(from: 0, to: indices.count, by: 3) {
            let tri = indices[t..<t + 3]
            if tri.allSatisfy({ positions[Int($0)].y >= y }) {
                kept.append(contentsOf: tri)
            }
        }
        indices = kept
        removeUnusedVertices()
    }

    /// Drops every triangle with a vertex outside the given box.
    public mutating func crop(min lo: SIMD3<Float>, max hi: SIMD3<Float>) {
        var kept: [UInt32] = []
        kept.reserveCapacity(indices.count)
        for t in stride(from: 0, to: indices.count, by: 3) {
            let tri = indices[t..<t + 3]
            if tri.allSatisfy({ i in
                let p = positions[Int(i)]
                return all(p .>= lo) && all(p .<= hi)
            }) {
                kept.append(contentsOf: tri)
            }
        }
        indices = kept
        removeUnusedVertices()
    }

    /// Keeps only the connected piece with the most triangles. Removes
    /// floating fragments from fusion noise and stray background.
    public mutating func keepLargestComponent() {
        guard !indices.isEmpty else { return }
        let root = componentRoots()
        var triCount = [Int32: Int]()
        for t in stride(from: 0, to: indices.count, by: 3) {
            triCount[root[Int(indices[t])], default: 0] += 1
        }
        guard let best = triCount.max(by: { $0.value < $1.value })?.key else { return }
        keepComponent(root: best, roots: root)
    }

    /// Keeps only the connected piece that passes closest to `point`, e.g.
    /// the surface point the user aimed at when the recording started.
    public mutating func keepComponent(nearestTo point: SIMD3<Float>) {
        guard !indices.isEmpty else { return }
        let root = componentRoots()
        // Ignore specks: a stray fragment can sit closer to the focus point
        // than the object itself (e.g. inside a full head).
        var size = [Int32: Int]()
        for t in stride(from: 0, to: indices.count, by: 3) { size[root[Int(indices[t])], default: 0] += 1 }
        let minSize = max(1, (size.values.max() ?? 0) / 10)
        var bestVertex = -1
        var bestDistance = Float.infinity
        for t in indices where size[root[Int(t)], default: 0] >= minSize {
            let d = distance_squared(positions[Int(t)], point)
            if d < bestDistance { bestDistance = d; bestVertex = Int(t) }
        }
        guard bestVertex >= 0 else { return }
        keepComponent(root: root[bestVertex], roots: root)
    }

    private mutating func keepComponent(root best: Int32, roots: [Int32]) {
        var kept: [UInt32] = []
        kept.reserveCapacity(indices.count)
        for t in stride(from: 0, to: indices.count, by: 3) where roots[Int(indices[t])] == best {
            kept.append(contentsOf: indices[t..<t + 3])
        }
        indices = kept
        removeUnusedVertices()
    }

    /// Union-find over triangle connectivity: the component id of every vertex.
    func componentRoots() -> [Int32] {
        var parent = [Int32](0..<Int32(positions.count))
        func find(_ x: Int32) -> Int32 {
            var x = x
            while parent[Int(x)] != x {
                parent[Int(x)] = parent[Int(parent[Int(x)])]
                x = parent[Int(x)]
            }
            return x
        }
        for t in stride(from: 0, to: indices.count, by: 3) {
            let a = Int32(indices[t])
            for b in [Int32(indices[t + 1]), Int32(indices[t + 2])] {
                let ra = find(a), rb = find(b)
                if ra != rb { parent[Int(ra)] = rb }
            }
        }
        return (0..<Int32(positions.count)).map { find($0) }
    }

    /// Height of the dominant upward-facing plane below `maxY` (a table or
    /// floor), found as the mode of a height histogram over up-facing vertices.
    public func estimateGroundHeight(below maxY: Float, binSize: Float = 0.005, minVertices: Int = 50) -> Float? {
        guard normals.count == positions.count else { return nil }
        var bins = [Int: (count: Int, sum: Float)]()
        for (p, n) in zip(positions, normals) where n.y > 0.9 && p.y < maxY {
            let b = Int((p.y / binSize).rounded(.down))
            bins[b, default: (0, 0)].count += 1
            bins[b, default: (0, 0)].sum += p.y
        }
        guard let best = bins.max(by: { $0.value.count < $1.value.count }), best.value.count >= minVertices else {
            return nil
        }
        // Include the neighboring bins so a plane straddling a bin edge counts fully.
        var count = 0
        var sum: Float = 0
        for b in best.key - 1...best.key + 1 {
            if let v = bins[b] { count += v.count; sum += v.sum }
        }
        return sum / Float(count)
    }

    /// Taubin lambda/mu smoothing: removes fusion noise without the
    /// shrinkage of plain Laplacian smoothing.
    public mutating func taubinSmooth(iterations: Int, lambda: Float = 0.5, mu: Float = -0.53) {
        guard iterations > 0, !indices.isEmpty else { return }
        let (offsets, neighbors) = vertexAdjacency()
        func step(_ factor: Float) {
            var next = positions
            for v in 0..<positions.count {
                let start = offsets[v], end = offsets[v + 1]
                guard end > start else { continue }
                var avg = SIMD3<Float>.zero
                for j in start..<end { avg += positions[Int(neighbors[j])] }
                avg /= Float(end - start)
                next[v] = positions[v] + factor * (avg - positions[v])
            }
            positions = next
        }
        for _ in 0..<iterations {
            step(lambda)
            step(mu)
        }
        recomputeNormals()
    }

    /// Compressed adjacency: neighbors of vertex v are
    /// `neighbors[offsets[v]..<offsets[v + 1]]`.
    func vertexAdjacency() -> (offsets: [Int], neighbors: [UInt32]) {
        var edges: [UInt64] = []
        edges.reserveCapacity(indices.count * 2)
        for t in stride(from: 0, to: indices.count, by: 3) {
            let tri = [indices[t], indices[t + 1], indices[t + 2]]
            for k in 0..<3 {
                let a = UInt64(tri[k]), b = UInt64(tri[(k + 1) % 3])
                edges.append(a << 32 | b)
                edges.append(b << 32 | a)
            }
        }
        edges.sort()
        var offsets = [Int](repeating: 0, count: positions.count + 1)
        var neighbors: [UInt32] = []
        neighbors.reserveCapacity(edges.count / 2)
        var last: UInt64 = .max
        for e in edges where e != last {
            last = e
            offsets[Int(e >> 32) + 1] += 1
            neighbors.append(UInt32(truncatingIfNeeded: e))
        }
        for v in 0..<positions.count { offsets[v + 1] += offsets[v] }
        return (offsets, neighbors)
    }

    /// Removes vertices no triangle references and reindexes.
    public mutating func removeUnusedVertices() {
        var remap = [Int32](repeating: -1, count: positions.count)
        var newPositions: [SIMD3<Float>] = []
        var newNormals: [SIMD3<Float>] = []
        var newColors: [SIMD3<UInt8>] = []
        let hasNormals = normals.count == positions.count
        let hasColors = colors.count == positions.count
        for i in indices.indices {
            let old = Int(indices[i])
            if remap[old] < 0 {
                remap[old] = Int32(newPositions.count)
                newPositions.append(positions[old])
                if hasNormals { newNormals.append(normals[old]) }
                if hasColors { newColors.append(colors[old]) }
            }
            indices[i] = UInt32(remap[old])
        }
        positions = newPositions
        normals = newNormals
        colors = newColors
    }
}
