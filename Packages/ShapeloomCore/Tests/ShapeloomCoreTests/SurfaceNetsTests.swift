import Foundation
import XCTest
import simd
@testable import ShapeloomCore

/// Builds a TSDF for a set of spheres (union) and extracts it.
private func extractSpheres(_ spheres: [(center: SIMD3<Float>, radius: Float)],
                            dimension n: Int = 48, voxelSize: Float = 0.01,
                            slabTop: Float? = nil) -> ScanMesh {
    let truncation = voxelSize * 3
    let origin = SIMD3<Float>(repeating: -Float(n) * voxelSize / 2)
    var voxels = [Float16](repeating: 0, count: n * n * n * 2)
    var colors = [UInt8](repeating: 0, count: n * n * n * 4)
    for z in 0..<n {
        for y in 0..<n {
            for x in 0..<n {
                let p = origin + (SIMD3<Float>(Float(x), Float(y), Float(z)) + 0.5) * voxelSize
                var d = spheres.map { length(p - $0.center) - $0.radius }.min()!
                if let top = slabTop { d = min(d, p.y - top) }
                let i = (z * n + y) * n + x
                voxels[2 * i] = Float16(max(-1, min(1, d / truncation)))
                voxels[2 * i + 1] = 1
                colors[4 * i] = 200; colors[4 * i + 1] = 100; colors[4 * i + 2] = 50; colors[4 * i + 3] = 1
            }
        }
    }
    return voxels.withUnsafeBufferPointer { vp in
        colors.withUnsafeBufferPointer { cp in
            SurfaceNets.extract(TSDFGrid(dimension: n, voxelSize: voxelSize, origin: origin,
                                         voxels: vp.baseAddress!, colors: cp.baseAddress!),
                                minWeight: 0.5)
        }
    }
}

final class SurfaceNetsTests: XCTestCase {
    func testSphereIsAccurateClosedAndOutwardFacing() {
        let r: Float = 0.15
        let mesh = extractSpheres([(.zero, r)])
        XCTAssertGreaterThan(mesh.triangleCount, 500)

        for p in mesh.positions {
            XCTAssertEqual(length(p), r, accuracy: 0.004)
        }

        // Watertight: every directed edge appears once and its reverse exists.
        var directed = Set<UInt64>()
        for t in stride(from: 0, to: mesh.indices.count, by: 3) {
            for k in 0..<3 {
                let a = UInt64(mesh.indices[t + k]), b = UInt64(mesh.indices[t + (k + 1) % 3])
                XCTAssertTrue(directed.insert(a << 32 | b).inserted, "edge used twice in the same direction")
            }
        }
        for e in directed {
            XCTAssertTrue(directed.contains((e & 0xffff_ffff) << 32 | e >> 32), "open edge")
        }

        // Outward winding gives positive volume close to the analytic value.
        let expected = 4 / 3 * Float.pi * r * r * r
        XCTAssertEqual(mesh.signedVolume, expected, accuracy: expected * 0.05)

        // Normals point away from the center.
        for (p, n) in zip(mesh.positions, mesh.normals) {
            XCTAssertGreaterThan(dot(p, n), 0)
        }
        XCTAssertEqual(mesh.colors.first, SIMD3<UInt8>(200, 100, 50))
    }

    func testUnobservedVoxelsProduceNoGeometry() {
        let n = 16
        let voxels = [Float16](repeating: 0, count: n * n * n * 2) // weight 0 everywhere
        let mesh = voxels.withUnsafeBufferPointer {
            SurfaceNets.extract(TSDFGrid(dimension: n, voxelSize: 0.01, origin: .zero,
                                         voxels: $0.baseAddress!, colors: nil))
        }
        XCTAssertEqual(mesh.triangleCount, 0)
    }
}

final class MeshProcessingTests: XCTestCase {
    func testKeepLargestComponentDropsFragments() {
        var mesh = extractSpheres([(SIMD3(-0.08, 0, 0), 0.1), (SIMD3(0.15, 0.1, 0.1), 0.04)])
        let before = mesh.triangleCount
        mesh.keepLargestComponent()
        XCTAssertLessThan(mesh.triangleCount, before)
        for p in mesh.positions {
            XCTAssertEqual(length(p - SIMD3(-0.08, 0, 0)), 0.1, accuracy: 0.005)
        }
        XCTAssertEqual(mesh.normals.count, mesh.vertexCount)
        XCTAssertEqual(mesh.colors.count, mesh.vertexCount)
    }

    func testRemoveTrianglesBelowGround() {
        var mesh = extractSpheres([(.zero, 0.15)])
        mesh.removeTriangles(belowY: 0)
        XCTAssertGreaterThan(mesh.triangleCount, 100)
        XCTAssertTrue(mesh.positions.allSatisfy { $0.y >= 0 })
    }

    func testTaubinSmoothingKeepsVolume() {
        var mesh = extractSpheres([(.zero, 0.15)])
        let before = mesh.signedVolume
        mesh.taubinSmooth(iterations: 10)
        XCTAssertEqual(mesh.signedVolume, before, accuracy: before * 0.03)
        XCTAssertTrue(mesh.isWatertight)
    }

    func testKeepComponentNearestToPoint() {
        var mesh = extractSpheres([(SIMD3(-0.08, 0, 0), 0.1), (SIMD3(0.15, 0.1, 0.1), 0.04)])
        mesh.keepComponent(nearestTo: SIMD3(0.15, 0.1, 0.15))
        for p in mesh.positions {
            XCTAssertEqual(length(p - SIMD3(0.15, 0.1, 0.1)), 0.04, accuracy: 0.005)
        }
    }

    func testGroundHeightFromBoxOnPlane() {
        // A thick slab (the "table", top at y = -0.1) plus a sphere resting on it.
        var mesh = extractSpheres([(SIMD3(0, 0, 0), 0.1)], slabTop: -0.1)
        let g = mesh.estimateGroundHeight(below: 0)
        XCTAssertNotNil(g)
        XCTAssertEqual(g ?? 0, -0.1, accuracy: 0.004)
        mesh.removeTriangles(belowY: (g ?? 0) + 0.003)
        mesh.keepComponent(nearestTo: SIMD3(0, 0.1, 0))
        XCTAssertGreaterThan(mesh.triangleCount, 100)
        XCTAssertTrue(mesh.positions.allSatisfy { $0.y > -0.1 })
    }
}

final class ExportTests: XCTestCase {
    func testExportersWriteExpectedSizes() throws {
        let mesh = extractSpheres([(.zero, 0.1)], dimension: 32)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let ply = dir.appendingPathComponent("a.ply")
        try MeshExporter.writePLY(mesh, to: ply)
        let plyData = try Data(contentsOf: ply)
        let headerEnd = plyData.range(of: Data("end_header\n".utf8))!.upperBound
        XCTAssertEqual(plyData.count - headerEnd, mesh.vertexCount * 27 + mesh.triangleCount * 13)

        let reread = try MeshImporter.readPLY(ply)
        XCTAssertEqual(reread.positions, mesh.positions)
        XCTAssertEqual(reread.colors, mesh.colors)
        XCTAssertEqual(reread.indices, mesh.indices)

        let stl = dir.appendingPathComponent("a.stl")
        try MeshExporter.writeSTL(mesh, to: stl)
        XCTAssertEqual(try Data(contentsOf: stl).count, 84 + mesh.triangleCount * 50)

        let obj = dir.appendingPathComponent("a.obj")
        try MeshExporter.writeOBJ(mesh, to: obj)
        let text = try String(contentsOf: obj, encoding: .utf8)
        XCTAssertEqual(text.components(separatedBy: "\nf ").count - 1, mesh.triangleCount)

        let glb = try MeshExporter.makeGLB(mesh)
        XCTAssertEqual(glb.count % 4, 0)
        XCTAssertEqual(glb.prefix(4), Data("glTF".utf8))
        let total = glb.withUnsafeBytes { $0.load(fromByteOffset: 8, as: UInt32.self) }
        XCTAssertEqual(Int(total), glb.count)
        let jsonLength = Int(glb.withUnsafeBytes { $0.load(fromByteOffset: 12, as: UInt32.self) })
        let json = try JSONSerialization.jsonObject(with: glb.subdata(in: 20..<(20 + jsonLength))) as! [String: Any]
        XCTAssertEqual((json["accessors"] as! [[String: Any]]).count, mesh.colors.isEmpty ? 3 : 4)
    }

    func testManifestRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var m = CaptureManifest(createdAt: Date(timeIntervalSince1970: 1_700_000_000), deviceModel: "test",
                                imageWidth: 1920, imageHeight: 1440, depthWidth: 256, depthHeight: 192,
                                focusPoint: SIMD3(0, 0.1, -0.4), groundHeight: -0.02)
        m.frames.append(CaptureFrame(index: 0, timestamp: 1, cameraToWorld: (0..<16).map(Float.init),
                                     intrinsics: [1400, 1400, 960, 720], depthFile: "depth/000000.f32",
                                     confidenceFile: "depth/000000.conf", imageFile: nil, sharpness: 12))
        try m.save(to: dir)
        let loaded = try CaptureManifest.load(from: dir)
        XCTAssertEqual(loaded.frames.count, 1)
        XCTAssertEqual(loaded.focus, SIMD3(0, 0.1, -0.4))
        XCTAssertEqual(loaded.frames[0].position, SIMD3(12, 13, 14))
        XCTAssertEqual(loaded.createdAt, m.createdAt)
    }
}

final class KeyframeTests: XCTestCase {
    func testSharpImageScoresHigherThanFlat() {
        let w = 64, h = 48
        var checker = [UInt8](repeating: 0, count: w * h)
        for y in 0..<h { for x in 0..<w { checker[y * w + x] = ((x / 2 + y / 2) % 2 == 0) ? 255 : 0 } }
        let flat = [UInt8](repeating: 128, count: w * h)
        let sharp = checker.withUnsafeBufferPointer { laplacianVariance(luma: $0.baseAddress!, width: w, height: h, bytesPerRow: w, step: 1) }
        let blank = flat.withUnsafeBufferPointer { laplacianVariance(luma: $0.baseAddress!, width: w, height: h, bytesPerRow: w, step: 1) }
        XCTAssertGreaterThan(sharp, 1000)
        XCTAssertEqual(blank, 0)
    }

    func testSelectorNeedsMotionAndRejectsBlur() {
        var s = KeyframeSelector(minTranslation: 0.05, minRotationDegrees: 10, minInterval: 0)
        let fwd = SIMD3<Float>(0, 0, -1)
        XCTAssertTrue(s.consider(position: .zero, forward: fwd, sharpness: 100, time: 0))
        XCTAssertFalse(s.consider(position: SIMD3(0.01, 0, 0), forward: fwd, sharpness: 100, time: 1), "too close")
        XCTAssertFalse(s.consider(position: SIMD3(0.1, 0, 0), forward: fwd, sharpness: 10, time: 2), "blurry")
        XCTAssertTrue(s.consider(position: SIMD3(0.1, 0, 0), forward: fwd, sharpness: 100, time: 3))
        XCTAssertTrue(s.consider(position: SIMD3(0.1, 0, 0), forward: SIMD3(0.5, 0, -1), sharpness: 100, time: 4), "turned")
    }
}
