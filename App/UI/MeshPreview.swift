import ShapeloomCore
import SceneKit
import SwiftUI

/// Interactive orbit preview of a reconstructed mesh with vertex colors.
struct MeshPreview: UIViewRepresentable {
    let mesh: ScanMesh

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView()
        view.allowsCameraControl = true
        view.autoenablesDefaultLighting = true
        view.backgroundColor = .secondarySystemBackground
        view.antialiasingMode = .multisampling4X
        view.scene = Self.makeScene(mesh)
        return view
    }

    func updateUIView(_ view: SCNView, context: Context) {}

    static func makeScene(_ mesh: ScanMesh) -> SCNScene {
        let scene = SCNScene()
        let vertices = SCNGeometrySource(vertices: mesh.positions.map { SCNVector3($0.x, $0.y, $0.z) })
        let normals = SCNGeometrySource(normals: mesh.normals.map { SCNVector3($0.x, $0.y, $0.z) })
        let colorFloats = mesh.colors.flatMap { [Float($0.x) / 255, Float($0.y) / 255, Float($0.z) / 255] }
        let colors = SCNGeometrySource(
            data: colorFloats.withUnsafeBufferPointer { Data(buffer: $0) },
            semantic: .color, vectorCount: mesh.colors.count, usesFloatComponents: true,
            componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 0, dataStride: 12)
        let element = SCNGeometryElement(indices: mesh.indices, primitiveType: .triangles)
        let geometry = SCNGeometry(sources: [vertices, normals, colors], elements: [element])
        let material = SCNMaterial()
        material.diffuse.contents = UIColor.white
        material.lightingModel = .blinn
        geometry.materials = [material]

        let node = SCNNode(geometry: geometry)
        if let b = mesh.bounds {
            let c = (b.min + b.max) / 2
            node.pivot = SCNMatrix4MakeTranslation(c.x, c.y, c.z)
        }
        scene.rootNode.addChildNode(node)
        return scene
    }
}
