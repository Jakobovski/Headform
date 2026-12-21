#if canImport(SceneKit)
import Foundation
import SceneKit
import simd
#if canImport(UIKit)
import UIKit
#endif

extension MeshExporter {
    public enum USDZError: Error { case unsupported, writeFailed }

    /// USDZ via SceneKit (ModelIO can't write USDZ on iOS or macOS), with
    /// vertex colors, or UVs and the texture at `textureURL` packed into the
    /// file. Opens in Quick Look, AR Quick Look, Reality Composer and Blender.
    public static func writeUSDZ(_ mesh: ScanMesh, to url: URL, textureURL: URL? = nil) throws {
        let textured = textureURL != nil && mesh.uvs.count == mesh.vertexCount
        let vertices = SCNGeometrySource(vertices: mesh.positions.map { SCNVector3($0.x, $0.y, $0.z) })
        var sources = [vertices]
        if mesh.normals.count == mesh.vertexCount {
            sources.append(SCNGeometrySource(normals: mesh.normals.map { SCNVector3($0.x, $0.y, $0.z) }))
        }
        if textured {
            // SceneKit, like glTF, puts the texture's origin at the top left.
            sources.append(SCNGeometrySource(textureCoordinates: mesh.uvs.map { CGPoint(x: CGFloat($0.x), y: CGFloat($0.y)) }))
        } else if mesh.colors.count == mesh.vertexCount {
            // USD display colors are linear.
            let linear: [Float] = (0...255).map { i in
                let c = Float(i) / 255
                return c <= 0.04045 ? c / 12.92 : powf((c + 0.055) / 1.055, 2.4)
            }
            let floats = mesh.colors.flatMap { [linear[Int($0.x)], linear[Int($0.y)], linear[Int($0.z)]] }
            sources.append(SCNGeometrySource(data: floats.withUnsafeBufferPointer { Data(buffer: $0) }, semantic: .color,
                                             vectorCount: mesh.vertexCount, usesFloatComponents: true,
                                             componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 0, dataStride: 12))
        }
        let geometry = SCNGeometry(sources: sources, elements: [SCNGeometryElement(indices: mesh.indices, primitiveType: .triangles)])
        let material = SCNMaterial()
        material.name = "Scan"
        material.lightingModel = .physicallyBased
        material.roughness.contents = 0.8
        material.metalness.contents = 0.0
        if textured, let textureURL { material.diffuse.contents = textureURL }
        geometry.materials = [material]
        let node = SCNNode(geometry: geometry)
        node.name = "Scan"
        let scene = SCNScene()
        scene.rootNode.addChildNode(node)
        try? FileManager.default.removeItem(at: url)
        guard scene.write(to: url, options: nil, delegate: nil, progressHandler: nil),
              FileManager.default.fileExists(atPath: url.path) else { throw USDZError.writeFailed }
    }
}
#endif
