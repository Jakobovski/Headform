#if canImport(ModelIO)
import Foundation
import ModelIO

extension MeshExporter {
    public enum USDZError: Error { case unsupported }

    /// USDZ via ModelIO, with vertex colors. Opens in Quick Look, Reality
    /// Composer and Blender.
    public static func writeUSDZ(_ mesh: ScanMesh, to url: URL) throws {
        guard MDLAsset.canExportFileExtension("usdz") else { throw USDZError.unsupported }
        var interleaved = [Float]()
        interleaved.reserveCapacity(mesh.vertexCount * 10)
        let hasNormals = mesh.normals.count == mesh.vertexCount
        let hasColors = mesh.colors.count == mesh.vertexCount
        for i in 0..<mesh.vertexCount {
            let p = mesh.positions[i]
            let n = hasNormals ? mesh.normals[i] : SIMD3<Float>(0, 1, 0)
            let c = hasColors ? mesh.colors[i] : SIMD3<UInt8>(200, 200, 200)
            interleaved += [p.x, p.y, p.z, n.x, n.y, n.z, Float(c.x) / 255, Float(c.y) / 255, Float(c.z) / 255, 1]
        }
        let allocator = MDLMeshBufferDataAllocator()
        let vertexBuffer = allocator.newBuffer(with: interleaved.withUnsafeBytes { Data($0) }, type: .vertex)
        let indexBuffer = allocator.newBuffer(with: mesh.indices.withUnsafeBytes { Data($0) }, type: .index)
        let material = MDLMaterial(name: "Scan", scatteringFunction: MDLPhysicallyPlausibleScatteringFunction())
        let submesh = MDLSubmesh(indexBuffer: indexBuffer, indexCount: mesh.indices.count, indexType: .uInt32,
                                 geometryType: .triangles, material: material)
        let descriptor = MDLVertexDescriptor()
        descriptor.attributes[0] = MDLVertexAttribute(name: MDLVertexAttributePosition, format: .float3, offset: 0, bufferIndex: 0)
        descriptor.attributes[1] = MDLVertexAttribute(name: MDLVertexAttributeNormal, format: .float3, offset: 12, bufferIndex: 0)
        descriptor.attributes[2] = MDLVertexAttribute(name: MDLVertexAttributeColor, format: .float4, offset: 24, bufferIndex: 0)
        descriptor.layouts[0] = MDLVertexBufferLayout(stride: 40)
        let mdlMesh = MDLMesh(vertexBuffer: vertexBuffer, vertexCount: mesh.vertexCount,
                              descriptor: descriptor, submeshes: [submesh])
        let asset = MDLAsset()
        asset.add(mdlMesh)
        try asset.export(to: url)
    }
}
#endif
