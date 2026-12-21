import Foundation
import XCTest
import simd
#if canImport(Metal)
import Metal
#endif
@testable import HeadformCore

/// A latitude-longitude sphere, outward facing.
private func sphere(radius r: Float, center: SIMD3<Float> = .zero, rings: Int = 40, segments: Int = 80) -> ScanMesh {
    var mesh = ScanMesh()
    for i in 0...rings {
        let theta = Float.pi * Float(i) / Float(rings)
        for j in 0..<segments {
            let phi = 2 * Float.pi * Float(j) / Float(segments)
            let n = SIMD3(sin(theta) * cos(phi), cos(theta), sin(theta) * sin(phi))
            mesh.positions.append(center + n * r)
            mesh.normals.append(n)
            mesh.colors.append(SIMD3(200, 150, 120))
        }
    }
    for i in 0..<rings {
        for j in 0..<segments {
            let a = UInt32(i * segments + j), b = UInt32(i * segments + (j + 1) % segments)
            let c = a + UInt32(segments), d = b + UInt32(segments)
            mesh.indices += [a, b, c, b, d, c]
        }
    }
    return mesh
}

/// A square grid in the plane z = `z`, facing +z.
private func plane(size s: Float, z: Float, center: SIMD2<Float> = .zero, cells: Int = 20) -> ScanMesh {
    var mesh = ScanMesh()
    for y in 0...cells {
        for x in 0...cells {
            let p = center + (SIMD2(Float(x), Float(y)) / Float(cells) - 0.5) * s
            mesh.positions.append(SIMD3(p.x, p.y, z))
            mesh.normals.append(SIMD3(0, 0, 1))
            mesh.colors.append(SIMD3(128, 128, 128))
        }
    }
    let w = UInt32(cells + 1)
    for y in 0..<UInt32(cells) {
        for x in 0..<UInt32(cells) {
            let a = y * w + x
            mesh.indices += [a, a + 1, a + w, a + 1, a + w + 1, a + w]
        }
    }
    return mesh
}

private func append(_ a: inout ScanMesh, _ b: ScanMesh) {
    let base = UInt32(a.positions.count)
    a.positions += b.positions; a.normals += b.normals; a.colors += b.colors
    a.indices += b.indices.map { $0 + base }
}

final class TextureTests: XCTestCase {
    /// Every texel belongs to at most one surface point: no chart overlaps
    /// another or folds over itself.
    private func assertNoOverlap(_ mesh: ScanMesh, size: Int, file: StaticString = #filePath, line: UInt = #line) {
        let texels = TextureAtlas.rasterize(mesh, size: size)
        XCTAssertGreaterThan(texels.index.count, size * size / 10, "atlas mostly empty", file: file, line: line)
        var seen = [Bool](repeating: false, count: size * size)
        var duplicates = 0
        for i in texels.index { if seen[Int(i)] { duplicates += 1 }; seen[Int(i)] = true }
        XCTAssertLessThan(Double(duplicates), Double(texels.index.count) * 1e-4, "overlapping texels", file: file, line: line)
    }

    func testSphereUnwrapsIntoTheUnitSquareWithoutOverlap() {
        let input = sphere(radius: 0.1)
        let atlas = TextureAtlas.unwrap(input, size: 512)
        XCTAssertEqual(atlas.mesh.uvs.count, atlas.mesh.vertexCount)
        XCTAssertEqual(atlas.mesh.triangleCount, input.triangleCount)
        XCTAssertTrue(atlas.mesh.uvs.allSatisfy { all($0 .>= 0) && all($0 .<= 1) })
        // Six axis directions, a handful of charts, not one per triangle.
        XCTAssertLessThanOrEqual(atlas.chartCount, 12)
        assertNoOverlap(atlas.mesh, size: 512)
        // Chart scale is uniform: texel size matches the area it was packed at.
        XCTAssertLessThan(atlas.texelSize, 0.002)
    }

    func testAFoldLikeAnEarOverTheCheekGetsItsOwnChart() {
        // Two parallel patches facing the same way, 2 cm apart: projected
        // along their normal they would land on the same texels.
        var mesh = plane(size: 0.1, z: 0)
        append(&mesh, plane(size: 0.04, z: 0.02))
        let atlas = TextureAtlas.unwrap(mesh, size: 256)
        XCTAssertGreaterThanOrEqual(atlas.chartCount, 2)
        assertNoOverlap(atlas.mesh, size: 256)
    }

    func testSurfacesAFewMillimetersApartDontShareTexels() {
        // The crease behind an ear: what is painted on one side must not show on the other.
        var mesh = plane(size: 0.1, z: 0)
        append(&mesh, plane(size: 0.04, z: 0.004))
        let atlas = TextureAtlas.unwrap(mesh, size: 1024)
        XCTAssertGreaterThanOrEqual(atlas.chartCount, 2)
        assertNoOverlap(atlas.mesh, size: 1024)
    }

    /// UVs follow glTF: origin at the image's top left, v grows down the
    /// rows. The texel a vertex's UV points at must hold that vertex's
    /// surface point, and every exporter must turn that into its own format's
    /// convention (glTF as-is; OBJ and PLY count v up from the bottom).
    func testUVsPointAtTheirTexelsTopLeftOriginAndExportersFollowTheirFormats() throws {
        let size = 256
        let input = sphere(radius: 0.1)
        let atlas = TextureAtlas.unwrap(input, size: size)
        let texels = TextureAtlas.rasterize(atlas.mesh, size: size)
        var at = [Int: SIMD3<Float>]()
        for (i, t) in texels.index.enumerated() { at[Int(t)] = texels.position[i] }
        let texel = 0.1 * 2 * Float.pi / Float(size)  // generous: a few texels of surface
        var checked = 0, near = 0
        for (vi, uv) in atlas.mesh.uvs.enumerated() {
            let x = Int(uv.x * Float(size)), y = Int(uv.y * Float(size))  // row y counted from the top
            var best = Float.infinity
            for dy in -1...1 { for dx in -1...1 { if let p = at[(y + dy) * size + x + dx] { best = min(best, simd_distance(p, atlas.mesh.positions[vi])) } } }
            guard best.isFinite else { continue }
            checked += 1
            if best < 4 * texel { near += 1 }
        }
        XCTAssertGreaterThan(checked, atlas.mesh.vertexCount / 2)
        XCTAssertGreaterThan(Double(near), Double(checked) * 0.99, "UV v does not count rows from the top")

        var mesh = atlas.mesh
        mesh.texture = RGBAImage(width: 4, height: 4, pixels: [UInt8](repeating: 128, count: 64))
        // GLB: TEXCOORD_0 is written exactly as stored (glTF is top-left).
        let glb = try MeshExporter.makeGLB(mesh)
        let jsonLength = Int(glb.subdata(in: 12..<16).withUnsafeBytes { $0.load(as: UInt32.self) })
        let json = try JSONSerialization.jsonObject(with: glb.subdata(in: 20..<(20 + jsonLength))) as! [String: Any]
        let primitive = ((json["meshes"] as! [[String: Any]])[0]["primitives"] as! [[String: Any]])[0]
        let accessor = (json["accessors"] as! [[String: Any]])[(primitive["attributes"] as! [String: Int])["TEXCOORD_0"]!]
        let view = (json["bufferViews"] as! [[String: Any]])[accessor["bufferView"] as! Int]
        let bin = glb.subdata(in: (20 + jsonLength + 8)..<glb.count)
        let offset = view["byteOffset"] as! Int
        for i in [0, mesh.vertexCount / 2, mesh.vertexCount - 1] {
            let u = bin.subdata(in: (offset + 8 * i)..<(offset + 8 * i + 4)).withUnsafeBytes { $0.load(as: Float.self) }
            let v = bin.subdata(in: (offset + 8 * i + 4)..<(offset + 8 * i + 8)).withUnsafeBytes { $0.load(as: Float.self) }
            XCTAssertEqual(u, mesh.uvs[i].x); XCTAssertEqual(v, mesh.uvs[i].y)
        }
        // OBJ: vt v = 1 - v.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let obj = dir.appendingPathComponent("m.obj")
        try MeshExporter.writeOBJ(mesh, to: obj, textureFile: "t.jpg")
        let vts = try String(contentsOf: obj, encoding: .utf8).split(separator: "\n").filter { $0.hasPrefix("vt ") }
        XCTAssertEqual(vts.count, mesh.vertexCount)
        let first = vts[0].split(separator: " ").compactMap { Float($0) }
        XCTAssertEqual(first[1], 1 - mesh.uvs[0].y, accuracy: 1e-5)
        // PLY round trip keeps the stored convention.
        let ply = dir.appendingPathComponent("m.ply")
        try MeshExporter.writePLY(mesh, to: ply, textureFile: "t.jpg")
        let back = try MeshImporter.readPLY(ply)
        XCTAssertEqual(back.uvs.count, mesh.vertexCount)
        XCTAssertEqual(back.uvs[0].y, mesh.uvs[0].y, accuracy: 1e-5)
        // A textured PLY Headform wrote before the fix (t from the top, no origin comment) still loads right.
        var bytes = try Data(contentsOf: ply)
        let marker = Data("comment TextureOrigin bottom-left\n".utf8)
        bytes.replaceSubrange(bytes.range(of: marker)!, with: Data())
        let tOffset = bytes.range(of: Data("end_header\n".utf8))!.upperBound + 4 * 6 + 3 + 4
        var flipped = 1 - bytes.subdata(in: tOffset..<(tOffset + 4)).withUnsafeBytes { $0.load(as: Float.self) }
        bytes.replaceSubrange(tOffset..<(tOffset + 4), with: Data(bytes: &flipped, count: 4))
        try bytes.write(to: ply)
        XCTAssertEqual(try MeshImporter.readPLY(ply).uvs[0].y, mesh.uvs[0].y, accuracy: 1e-5)
    }

    #if canImport(Metal)
    func testBakerPaintsFromThePhotoAndSkipsHiddenViews() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal device") }
        // A 20 cm card 30 cm in front of a camera at the origin (looking down -z).
        let mesh = plane(size: 0.2, z: -0.3)
        let atlas = TextureAtlas.unwrap(mesh, size: 256)
        let texels = TextureAtlas.rasterize(atlas.mesh, size: 256)
        // Photo: left half red, right half blue.
        let w = 160, h = 120
        var pixels = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<h { for x in 0..<w {
            let i = 4 * (y * w + x)
            pixels[i] = x < w / 2 ? 220 : 20; pixels[i + 1] = 20; pixels[i + 2] = x < w / 2 ? 20 : 220
        } }
        let image = RGBAImage(width: w, height: h, pixels: pixels)
        let k = SIMD4<Float>(150, 150, Float(w) / 2, Float(h) / 2)
        let depth = DepthFrame(width: w, height: h, depth: [Float](repeating: 0.3, count: w * h),
                               confidence: [UInt8](repeating: 2, count: w * h))
        var settings = TextureBaker.Settings()
        settings.borderPixels = 1
        let baker = try TextureBaker(texels: texels, settings: settings)
        for pass in 0..<2 {
            baker.add(pass: pass, image: image, imageIntrinsics: k, imageSize: SIMD2(w, h), depth: depth,
                      depthIntrinsics: k, cameraToWorld: matrix_identity_float4x4, distortion: nil, quality: 1)
        }
        // A second view whose depth says something closer blocks the card: it must add nothing.
        let blocked = DepthFrame(width: w, height: h, depth: [Float](repeating: 0.15, count: w * h),
                                 confidence: [UInt8](repeating: 2, count: w * h))
        let green = RGBAImage(width: w, height: h, pixels: [UInt8](repeating: 0, count: w * h * 4).enumerated().map { $0.offset % 4 == 1 ? 255 : 0 })
        baker.add(pass: 1, image: green, imageIntrinsics: k, imageSize: SIMD2(w, h), depth: blocked,
                  depthIntrinsics: k, cameraToWorld: matrix_identity_float4x4, distortion: nil, quality: 1)

        let colors = baker.colors()
        var checked = 0
        for (i, c) in colors.enumerated() {
            let p = texels.position[i]
            guard abs(p.x) > 0.01, abs(p.x) < 0.09, abs(p.y) < 0.07 else { continue }
            guard let c else { XCTFail("visible texel left unpainted"); return }
            if p.x < 0 { XCTAssertGreaterThan(c.x, 180); XCTAssertLessThan(c.z, 60) } else { XCTAssertGreaterThan(c.z, 180); XCTAssertLessThan(c.x, 60) }
            XCTAssertLessThan(c.y, 40, "occluded view leaked in")
            checked += 1
        }
        XCTAssertGreaterThan(checked, 1000)
    }

    /// Inside a face region only its reference photo paints, even where the
    /// other photos are sharper or more head-on; outside, views blend as usual.
    func testFaceRegionIsPaintedFromItsReferencePhotoAlone() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal device") }
        let mesh = plane(size: 0.2, z: -0.3)
        let atlas = TextureAtlas.unwrap(mesh, size: 256)
        let texels = TextureAtlas.rasterize(atlas.mesh, size: 256)
        let w = 160, h = 120
        func solid(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> RGBAImage {
            RGBAImage(width: w, height: h, pixels: (0..<(w * h)).flatMap { _ in [r, g, b, 255] })
        }
        let k = SIMD4<Float>(150, 150, Float(w) / 2, Float(h) / 2)
        // The eye has no depth (as TrueDepth often measures on eyes); the rest of the card does.
        var values = [Float](repeating: 0.3, count: w * h)
        for y in 50..<70 { for x in 70..<90 { values[y * w + x] = 0 } }
        let depth = DepthFrame(width: w, height: h, depth: values, confidence: [UInt8](repeating: 2, count: w * h))
        let region = FaceRegion(name: "eye", center: SIMD3(0, 0, -0.3), across: SIMD3(1, 0, 0), up: SIMD3(0, 1, 0),
                                forward: SIMD3(0, 0, 1), radii: SIMD3(0.04, 0.03, 0.03), referenceFrame: 7)
        XCTAssertEqual(region.weight(region.center), 1)
        XCTAssertEqual(region.weight(region.center + SIMD3(0.041, 0, 0)), 0)
        let baker = try TextureBaker(texels: texels, settings: TextureBaker.Settings())
        baker.regions = [region]
        let views: [(RGBAImage, Int, Float)] = [(solid(220, 20, 20), 7, 0.3), (solid(20, 20, 220), 8, 1), (solid(20, 20, 220), 9, 1)]
        for pass in 0..<2 {
            for (image, index, quality) in views {
                baker.add(pass: pass, image: image, imageIntrinsics: k, imageSize: SIMD2(w, h), depth: depth,
                          depthIntrinsics: k, cameraToWorld: matrix_identity_float4x4, distortion: nil,
                          quality: quality, frameIndex: index)
            }
        }
        var inside = 0, outside = 0
        for (i, c) in baker.colors().enumerated() {
            let p = texels.position[i]
            let r = region.weight(p)
            guard let c else { if r > 0.9 { XCTFail("eye texel unpainted") }; continue }
            if r > 0.99 {
                // Color-matched toward the blend around it, but still the reference photo's.
                XCTAssertGreaterThan(c.x, 2 * c.z, "the reference photo paints the eye")
                inside += 1
            } else if r == 0, abs(p.x) < 0.09, abs(p.y) < 0.07 {
                XCTAssertGreaterThan(c.z, 120, "outside the region the sharper views win")
                outside += 1
            }
        }
        XCTAssertGreaterThan(inside, 100); XCTAssertGreaterThan(outside, 1000)
    }

    /// The reference photo's exposure and tint are matched to the blended
    /// skin around the eye; its detail on the eye is kept.
    func testFaceRegionPhotoIsColorMatchedToTheSkinAroundIt() {
        let region = FaceRegion(name: "eye", center: .zero, across: SIMD3(1, 0, 0), up: SIMD3(0, 1, 0),
                                forward: SIMD3(0, 0, 1), radii: SIMD3(0.024, 0.017, 0.02), referenceFrame: 0)
        var positions: [SIMD3<Float>] = [], photo: [SIMD3<Float>?] = [], blend: [SIMD3<Float>?] = []
        let skin = SIMD3<Float>(200, 140, 120)
        for y in stride(from: Float(-0.02), through: 0.02, by: 0.0004) {
            for x in stride(from: Float(-0.026), through: 0.026, by: 0.0004) {
                let p = SIMD3(x, y, 0)
                positions.append(p)
                // The photo: warmer and brighter skin, a dark iris in the middle.
                let iris = simd_length(SIMD2(x, y)) < 0.005
                photo.append(iris ? SIMD3(60, 80, 90) : skin * SIMD3(1.15, 1.0, 0.85))
                blend.append(iris ? SIMD3(120, 110, 105) : skin)
            }
        }
        let out = FaceRegions.composite([region], positions: positions, photo: photo, blend: blend)
        for (i, p) in positions.enumerated() {
            guard let c = out[i] else { XCTFail("unpainted"); continue }
            if simd_length(SIMD2(p.x, p.y)) < 0.004 {
                XCTAssertLessThan(c.x, 80, "the iris stays the photo's")
            } else if simd_length(SIMD2(p.x, p.y)) > 0.0055, region.weight(p) > 0 {
                XCTAssertLessThan(simd_length(c - skin), 6, "skin matches the blend at \(p)")
            }
        }
    }
    #endif
}
