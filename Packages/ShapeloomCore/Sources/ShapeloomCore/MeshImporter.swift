import Foundation

public enum MeshImporter {
    public enum ImportError: Error { case unsupportedFormat(String) }

    /// Reads the binary PLY layout written by `MeshExporter.writePLY`.
    public static func readPLY(_ url: URL) throws -> ScanMesh {
        let data = try Data(contentsOf: url)
        guard let end = data.range(of: Data("end_header\n".utf8)) else { throw ImportError.unsupportedFormat("no PLY header") }
        let header = String(decoding: data[..<end.lowerBound], as: UTF8.self)
        guard header.contains("binary_little_endian"), header.contains("property uchar red") else {
            throw ImportError.unsupportedFormat("only Shapeloom binary PLY is supported")
        }
        func count(_ element: String) -> Int {
            header.split(separator: "\n").first { $0.hasPrefix("element \(element) ") }
                .flatMap { Int($0.split(separator: " ")[2]) } ?? 0
        }
        let vertexCount = count("vertex"), faceCount = count("face")
        var mesh = ScanMesh()
        mesh.positions.reserveCapacity(vertexCount)
        mesh.normals.reserveCapacity(vertexCount)
        mesh.colors.reserveCapacity(vertexCount)
        mesh.indices.reserveCapacity(faceCount * 3)
        let body = end.upperBound
        guard data.count >= body + vertexCount * 27 + faceCount * 13 else { throw ImportError.unsupportedFormat("truncated") }
        data.withUnsafeBytes { raw in
            var o = body
            func f() -> Float { defer { o += 4 }; return Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: o, as: UInt32.self))) }
            func u8() -> UInt8 { defer { o += 1 }; return raw[o] }
            func u32() -> UInt32 { defer { o += 4 }; return UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: o, as: UInt32.self)) }
            for _ in 0..<vertexCount {
                mesh.positions.append(SIMD3(f(), f(), f()))
                mesh.normals.append(SIMD3(f(), f(), f()))
                mesh.colors.append(SIMD3(u8(), u8(), u8()))
            }
            for _ in 0..<faceCount {
                _ = u8()
                mesh.indices += [u32(), u32(), u32()]
            }
        }
        return mesh
    }
}
