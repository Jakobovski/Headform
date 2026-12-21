#if os(macOS)
import AppKit
import Metal
import SceneKit
import simd
import HeadformCore

/// Renders a mesh from several angles into one PNG, for quick visual checks
/// of reconstruction changes without opening a 3D viewer.
enum MeshRenderer {
    static func render(_ mesh: ScanMesh, to url: URL, size: Int = 768,
                       yawDegrees: [Float] = [-60, 0, 60], shaded: Bool = false,
                       closeup: Bool = false, useTexture: Bool = true,
                       view: (center: SIMD3<Float>, radius: Float, yaw: [Float], pitch: Float)? = nil) throws {
        guard let bounds = mesh.bounds else { throw CaptureError.noGeometry }
        var center = (bounds.min + bounds.max) / 2
        var radius = length(bounds.max - bounds.min) / 2
        var yawDegrees = yawDegrees
        if closeup {
            // Face scans (head frame, +z out of the face): the eyes and nose,
            // 14 cm across, under a raking light that shows skin detail.
            let tip = mesh.positions.filter { abs($0.x) < 0.03 && abs($0.y) < 0.05 }.map(\.z).max() ?? bounds.max.z
            center = SIMD3(0, 0.02, tip - 0.04)
            radius = 0.07
            yawDegrees = [-35, 0, 35]
        }

        var pitch: Float = closeup ? 0 : 0.12
        if let view {
            center = view.center; radius = view.radius; yawDegrees = view.yaw; pitch = view.pitch
        }
        let textured = useTexture && !shaded && mesh.texture != nil && mesh.uvs.count == mesh.vertexCount

        let scene = SCNScene()
        scene.background.contents = NSColor(calibratedWhite: 0.12, alpha: 1)
        let vertices = SCNGeometrySource(vertices: mesh.positions.map { SCNVector3($0.x, $0.y, $0.z) })
        let normals = SCNGeometrySource(normals: mesh.normals.map { SCNVector3($0.x, $0.y, $0.z) })
        var sources = [vertices, normals]
        if textured {
            sources.append(SCNGeometrySource(textureCoordinates: mesh.uvs.map { CGPoint(x: CGFloat($0.x), y: CGFloat($0.y)) }))
        } else if !shaded, mesh.colors.count == mesh.vertexCount {
            // sRGB bytes; SceneKit reads vertex colors as linear (same as the app).
            let linear: [Float] = (0...255).map { i in
                let c = Float(i) / 255
                return c <= 0.04045 ? c / 12.92 : powf((c + 0.055) / 1.055, 2.4)
            }
            let floats = mesh.colors.flatMap { [linear[Int($0.x)], linear[Int($0.y)], linear[Int($0.z)]] }
            sources.append(SCNGeometrySource(
                data: floats.withUnsafeBufferPointer { Data(buffer: $0) }, semantic: .color,
                vectorCount: mesh.colors.count, usesFloatComponents: true, componentsPerVector: 3,
                bytesPerComponent: 4, dataOffset: 0, dataStride: 12))
        }
        let geometry = SCNGeometry(sources: sources, elements: [SCNGeometryElement(indices: mesh.indices, primitiveType: .triangles)])
        let material = SCNMaterial()
        material.diffuse.contents = shaded ? NSColor(calibratedWhite: 0.85, alpha: 1)
            : textured ? mesh.texture!.cgImage as Any : NSColor.white
        material.diffuse.mipFilter = .linear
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
        // Directional lights shine along their node's -z: rake from the upper left.
        if closeup { keyNode.eulerAngles = SCNVector3(-0.45, -0.85, 0) }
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
            let eye = center + SIMD3(sin(a), pitch, cos(a)) * distance
            camera.position = SCNVector3(eye.x, eye.y, eye.z)
            // Name the up direction: plain look(at:) keeps the camera's current
            // one, so the views would roll a little more with every step.
            camera.look(at: SCNVector3(center.x, center.y, center.z), up: SCNVector3(0, 1, 0), localFront: SCNVector3(0, 0, -1))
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
