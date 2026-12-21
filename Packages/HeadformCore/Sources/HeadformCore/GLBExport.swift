import Foundation
import simd

extension MeshExporter {
    /// Binary glTF 2.0 (.glb) with normals and vertex colors (or, for a
    /// textured mesh, UVs and the embedded JPEG texture), in meters, y up.
    /// Opens in web viewers, Blender, Windows 3D Viewer, Android Scene Viewer
    /// and most 3D sites (Sketchfab, three.js editor).
    public static func writeGLB(_ mesh: ScanMesh, to url: URL) throws {
        try makeGLB(mesh).write(to: url, options: .atomic)
    }

    public static func makeGLB(_ mesh: ScanMesh) throws -> Data {
        let n = mesh.vertexCount
        let hasNormals = mesh.normals.count == n
        let hasUVs = mesh.uvs.count == n
        var textureData: Data?
        #if canImport(ImageIO)
        if hasUVs { textureData = mesh.texture?.encoded(jpegQuality: 0.85) }
        #endif
        // glTF multiplies vertex colors into the texture, so a textured mesh has none.
        let hasColors = mesh.colors.count == n && textureData == nil
        let (lo, hi) = mesh.bounds ?? (.zero, .zero)

        var bin = BinaryWriter(capacity: n * 28 + mesh.indices.count * 4)
        for p in mesh.positions { bin.put(p) }
        let normalOffset = bin.data.count
        if hasNormals { for v in mesh.normals { bin.put(normalizeSafe(v)) } }
        let colorOffset = bin.data.count
        if hasColors { for c in mesh.colors { bin.put(c.x); bin.put(c.y); bin.put(c.z); bin.put(UInt8(255)) } }
        let uvOffset = bin.data.count
        if textureData != nil { for t in mesh.uvs { bin.put(t.x); bin.put(t.y) } }
        let indexOffset = bin.data.count
        for i in mesh.indices { bin.put(i) }
        let imageOffset = bin.data.count
        if let textureData { bin.data.append(textureData) }
        let binLength = bin.data.count
        while bin.data.count % 4 != 0 { bin.data.append(0) }

        var views: [[String: Any]] = [["buffer": 0, "byteOffset": 0, "byteLength": n * 12, "target": 34962]]
        var accessors: [[String: Any]] = [[
            "bufferView": 0, "componentType": 5126, "count": n, "type": "VEC3",
            "min": [lo.x, lo.y, lo.z], "max": [hi.x, hi.y, hi.z],
        ]]
        var attributes: [String: Int] = ["POSITION": 0]
        if hasNormals {
            views.append(["buffer": 0, "byteOffset": normalOffset, "byteLength": n * 12, "target": 34962])
            accessors.append(["bufferView": views.count - 1, "componentType": 5126, "count": n, "type": "VEC3"])
            attributes["NORMAL"] = accessors.count - 1
        }
        if hasColors {
            views.append(["buffer": 0, "byteOffset": colorOffset, "byteLength": n * 4, "target": 34962])
            accessors.append(["bufferView": views.count - 1, "componentType": 5121, "normalized": true, "count": n, "type": "VEC4"])
            attributes["COLOR_0"] = accessors.count - 1
        }
        if textureData != nil {
            views.append(["buffer": 0, "byteOffset": uvOffset, "byteLength": n * 8, "target": 34962])
            accessors.append(["bufferView": views.count - 1, "componentType": 5126, "count": n, "type": "VEC2"])
            attributes["TEXCOORD_0"] = accessors.count - 1
        }
        views.append(["buffer": 0, "byteOffset": indexOffset, "byteLength": mesh.indices.count * 4, "target": 34963])
        accessors.append(["bufferView": views.count - 1, "componentType": 5125, "count": mesh.indices.count, "type": "SCALAR"])

        let primitive: [String: Any] = ["attributes": attributes, "indices": accessors.count - 1, "material": 0, "mode": 4]
        let meshEntry: [String: Any] = ["name": "Scan", "primitives": [primitive]]
        let node: [String: Any] = ["mesh": 0, "name": "Scan"]
        var pbr: [String: Any] = ["baseColorFactor": [1.0, 1.0, 1.0, 1.0], "metallicFactor": 0.0, "roughnessFactor": 0.8]
        if let textureData {
            views.append(["buffer": 0, "byteOffset": imageOffset, "byteLength": textureData.count])
            pbr["baseColorTexture"] = ["index": 0]
        }
        let material: [String: Any] = ["name": "Scan", "pbrMetallicRoughness": pbr]
        var json: [String: Any] = [
            "asset": ["version": "2.0", "generator": "Headform"],
            "scene": 0,
            "scenes": [["nodes": [0]]],
            "nodes": [node],
            "meshes": [meshEntry],
            "materials": [material],
            "buffers": [["byteLength": binLength]],
            "bufferViews": views,
            "accessors": accessors,
        ]
        if textureData != nil {
            json["images"] = [["bufferView": views.count - 1, "mimeType": "image/jpeg"]]
            json["samplers"] = [["magFilter": 9729, "minFilter": 9987, "wrapS": 33071, "wrapT": 33071]]
            json["textures"] = [["source": 0, "sampler": 0]]
        }
        var jsonData = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
        while jsonData.count % 4 != 0 { jsonData.append(0x20) }

        var out = BinaryWriter(capacity: 28 + jsonData.count + bin.data.count)
        out.put(UInt32(0x4654_6C67))  // "glTF"
        out.put(UInt32(2))
        out.put(UInt32(12 + 8 + jsonData.count + 8 + bin.data.count))
        out.put(UInt32(jsonData.count)); out.put(UInt32(0x4E4F_534A))  // "JSON"
        out.data.append(jsonData)
        out.put(UInt32(bin.data.count)); out.put(UInt32(0x004E_4942))  // "BIN\0"
        out.data.append(bin.data)
        return out.data
    }
}
