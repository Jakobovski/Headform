import Foundation

public enum MeshImporter {
    public enum ImportError: Error { case unsupportedFormat(String) }

    /// Reads binary little-endian PLY: the layout `MeshExporter.writePLY`
    /// writes, and other apps' (any float x y z, optional normals and colors).
    public static func readPLY(_ url: URL) throws -> ScanMesh {
        let data = try Data(contentsOf: url)
        guard let end = data.range(of: Data("end_header\n".utf8)) else { throw ImportError.unsupportedFormat("no PLY header") }
        let header = String(decoding: data[..<end.lowerBound], as: UTF8.self)
        guard header.contains("binary_little_endian") else {
            throw ImportError.unsupportedFormat("only binary little-endian PLY is supported")
        }
        func count(_ element: String) -> Int {
            header.split(separator: "\n").first { $0.hasPrefix("element \(element) ") }
                .flatMap { Int($0.split(separator: " ")[2]) } ?? 0
        }
        // Vertex properties, in order: Headform writes x y z nx ny nz red
        // green blue; other apps add or leave out some (no normals, an extra
        // alpha or padding byte).
        let sizes = ["char": 1, "uchar": 1, "int8": 1, "uint8": 1, "short": 2, "ushort": 2, "int16": 2, "uint16": 2,
                     "int": 4, "uint": 4, "int32": 4, "uint32": 4, "float": 4, "float32": 4, "double": 8, "float64": 8]
        var offsets: [String: (Int, String)] = [:]
        var stride = 0
        var inVertex = false
        for line in header.split(separator: "\n") {
            let w = line.split(separator: " ").map(String.init)
            if w.first == "element" { inVertex = w.count > 1 && w[1] == "vertex"; continue }
            guard inVertex, w.first == "property", w.count == 3, let size = sizes[w[1]] else { continue }
            offsets[w[2]] = (stride, w[1])
            stride += size
        }
        guard let ox = offsets["x"], let oy = offsets["y"], let oz = offsets["z"],
              [ox, oy, oz].allSatisfy({ $0.1 == "float" || $0.1 == "float32" }) else {
            throw ImportError.unsupportedFormat("vertex positions must be float x y z")
        }
        let hasNormals = ["nx", "ny", "nz"].allSatisfy { offsets[$0]?.1 == "float" || offsets[$0]?.1 == "float32" }
        let colorOffsets = ["red", "green", "blue"].compactMap { k in offsets[k].flatMap { $0.1.hasSuffix("char") || $0.1.hasSuffix("int8") ? $0.0 : nil } }
        let vertexCount = count("vertex"), faceCount = count("face")
        let hasUVs = ["s", "t"].allSatisfy { offsets[$0]?.1 == "float" || offsets[$0]?.1 == "float32" }
        var mesh = ScanMesh()
        mesh.positions.reserveCapacity(vertexCount)
        mesh.normals.reserveCapacity(vertexCount)
        mesh.colors.reserveCapacity(vertexCount)
        mesh.indices.reserveCapacity(faceCount * 3)
        let body = end.upperBound
        guard data.count >= body + vertexCount * stride + faceCount * 13 else { throw ImportError.unsupportedFormat("truncated") }
        data.withUnsafeBytes { raw in
            func f(_ o: Int) -> Float { Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: o, as: UInt32.self))) }
            for v in 0..<vertexCount {
                let base = body + v * stride
                mesh.positions.append(SIMD3(f(base + ox.0), f(base + oy.0), f(base + oz.0)))
                if hasNormals {
                    mesh.normals.append(SIMD3(f(base + offsets["nx"]!.0), f(base + offsets["ny"]!.0), f(base + offsets["nz"]!.0)))
                }
                mesh.colors.append(colorOffsets.count == 3
                    ? SIMD3(raw[base + colorOffsets[0]], raw[base + colorOffsets[1]], raw[base + colorOffsets[2]])
                    : SIMD3(repeating: 200))
                if hasUVs { mesh.uvs.append(SIMD2(f(base + offsets["s"]!.0), 1 - f(base + offsets["t"]!.0))) }
            }
            var o = body + vertexCount * stride
            for _ in 0..<faceCount {
                let n = Int(raw[o]); o += 1
                var ids: [UInt32] = []
                for _ in 0..<n { ids.append(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: o, as: UInt32.self))); o += 4 }
                // Fan-triangulate polygons.
                if n >= 3 { for k in 1..<(n - 1) { mesh.indices += [ids[0], ids[k], ids[k + 1]] } }
            }
        }
        if !hasNormals { mesh.recomputeNormals() }
        #if canImport(ImageIO)
        if hasUVs, let line = header.split(separator: "\n").first(where: { $0.hasPrefix("comment TextureFile ") }) {
            let name = String(line.dropFirst("comment TextureFile ".count))
            mesh.texture = RGBAImage.load(url.deletingLastPathComponent().appendingPathComponent(name), maxDimension: 16384)
        }
        #endif
        return mesh
    }
}
