#if os(macOS)
import AppKit
import Metal
import SceneKit
import simd
import ShapeloomCore

/// Renders a mesh from several angles into one PNG, for quick visual checks
/// of reconstruction changes without opening a 3D viewer.
enum MeshRenderer {
    static func render(_ mesh: ScanMesh, to url: URL, size: Int = 768,
                       yawDegrees: [Float] = [-60, 0, 60], shaded: Bool = false) throws {
        guard let bounds = mesh.bounds else { throw CaptureError.noGeometry }
        let center = (bounds.min + bounds.max) / 2
        let radius = length(bounds.max - bounds.min) / 2

        let scene = SCNScene()
        scene.background.contents = NSColor(calibratedWhite: 0.12, alpha: 1)
        let vertices = SCNGeometrySource(vertices: mesh.positions.map { SCNVector3($0.x, $0.y, $0.z) })
        let normals = SCNGeometrySource(normals: mesh.normals.map { SCNVector3($0.x, $0.y, $0.z) })
        var sources = [vertices, normals]
        if !shaded, mesh.colors.count == mesh.vertexCount {
            let floats = mesh.colors.flatMap { [Float($0.x) / 255, Float($0.y) / 255, Float($0.z) / 255] }
            sources.append(SCNGeometrySource(
                data: floats.withUnsafeBufferPointer { Data(buffer: $0) }, semantic: .color,
                vectorCount: mesh.colors.count, usesFloatComponents: true, componentsPerVector: 3,
                bytesPerComponent: 4, dataOffset: 0, dataStride: 12))
        }
        let geometry = SCNGeometry(sources: sources, elements: [SCNGeometryElement(indices: mesh.indices, primitiveType: .triangles)])
        let material = SCNMaterial()
        material.diffuse.contents = shaded ? NSColor(calibratedWhite: 0.85, alpha: 1) : NSColor.white
        material.lightingModel = .blinn
        material.specular.contents = NSColor(calibratedWhite: shaded ? 0.25 : 0.05, alpha: 1)
        geometry.materials = [material]
        scene.rootNode.addChildNode(SCNNode(geometry: geometry))

        let ambient = SCNNode()
        ambient.light = SCNLight()
        ambient.light!.type = .ambient
        ambient.light!.intensity = 350
        scene.rootNode.addChildNode(ambient)

        let camera = SCNNode()
        camera.camera = SCNCamera()
        camera.camera!.fieldOfView = 30
        camera.camera!.zNear = Double(radius) * 0.1
        camera.camera!.zFar = Double(radius) * 20
        let key = SCNLight()
        key.type = .directional
        key.intensity = 750
        let keyNode = SCNNode()
        keyNode.light = key
        keyNode.position = SCNVector3(-0.3, 0.4, 1)
        camera.addChildNode(keyNode)
        scene.rootNode.addChildNode(camera)

        let renderer = SCNRenderer(device: MTLCreateSystemDefaultDevice(), options: nil)
        renderer.scene = scene
        renderer.pointOfView = camera
        let distance = radius / Float(tan(15 * Double.pi / 180)) * 1.05

        let sheet = NSImage(size: NSSize(width: size * yawDegrees.count, height: size))
        sheet.lockFocus()
        for (i, yaw) in yawDegrees.enumerated() {
            let a = yaw * .pi / 180
            let eye = center + SIMD3(sin(a), 0.12, cos(a)) * distance
            camera.position = SCNVector3(eye.x, eye.y, eye.z)
            camera.look(at: SCNVector3(center.x, center.y, center.z))
            let image = renderer.snapshot(atTime: 0, with: CGSize(width: size, height: size), antialiasingMode: .multisampling4X)
            image.draw(in: NSRect(x: i * size, y: 0, width: size, height: size))
        }
        sheet.unlockFocus()
        guard let tiff = sheet.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else { throw CaptureError.noGeometry }
        try png.write(to: url)
    }
}
#endif
