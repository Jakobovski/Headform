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
    #endif
}
