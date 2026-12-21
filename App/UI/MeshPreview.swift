import ShapeloomCore
import SceneKit
import SwiftUI

/// Interactive orbit preview of a reconstructed mesh with vertex colors.
struct MeshPreview: UIViewRepresentable {
    let mesh: ScanMesh
    /// A scene prepared ahead of time (off the main thread), if there is one.
    var scene: SCNScene?

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView()
        view.allowsCameraControl = true
        view.autoenablesDefaultLighting = true
        view.backgroundColor = .secondarySystemBackground
        view.antialiasingMode = .multisampling4X
        view.scene = scene ?? Self.makeScene(mesh)
        return view
    }

    func updateUIView(_ view: SCNView, context: Context) {
        // A rebuilt model arrives as a new scene.
        if let scene, view.scene !== scene { view.scene = scene }
    }

    static func makeScene(_ mesh: ScanMesh) -> SCNScene {
        let scene = SCNScene()
        let vertices = SCNGeometrySource(vertices: mesh.positions.map { SCNVector3($0.x, $0.y, $0.z) })
        let normals = SCNGeometrySource(normals: mesh.normals.map { SCNVector3($0.x, $0.y, $0.z) })
        // Vertex colors are sRGB bytes; SceneKit reads vertex colors as
        // linear light, so convert or the model looks washed out.
        let linear: [Float] = (0...255).map { i in
            let c = Float(i) / 255
            return c <= 0.04045 ? c / 12.92 : powf((c + 0.055) / 1.055, 2.4)
        }
        let colorFloats = mesh.colors.flatMap { [linear[Int($0.x)], linear[Int($0.y)], linear[Int($0.z)]] }
        let colors = SCNGeometrySource(
            data: colorFloats.withUnsafeBufferPointer { Data(buffer: $0) },
            semantic: .color, vectorCount: mesh.colors.count, usesFloatComponents: true,
            componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 0, dataStride: 12)
        let element = SCNGeometryElement(indices: mesh.indices, primitiveType: .triangles)
        let geometry = SCNGeometry(sources: [vertices, normals, colors], elements: [element])
        let material = SCNMaterial()
        material.diffuse.contents = UIColor.white
        material.lightingModel = .lambert   // no shiny highlights on skin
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
