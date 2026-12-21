import Foundation
import XCTest
import simd
@testable import HeadformCore

/// Synthetic checks for how loose or uneven hair, the ends of the surface
/// and photos of different exposure are handled.
final class EdgesAndSeamsTests: XCTestCase {
    private let width = 320, height = 240
    private let k = SIMD4<Float>(300, 300, 160, 120)
    private let distance: Float = 0.3

    /// A 16 x 8 cm card facing the camera, 2 mm between vertices.
    private func card() -> ScanMesh {
        var mesh = ScanMesh()
        let columns = 81, rows = 41
        for y in 0..<rows {
            for x in 0..<columns {
                let px: Float = Float(x - 40) * 0.002
                let py: Float = Float(y - 20) * 0.002
                mesh.positions.append(SIMD3<Float>(px, py, -distance))
                mesh.normals.append(SIMD3<Float>(0, 0, 1))
            }
        }
        for y in 0..<(rows - 1) {
            for x in 0..<(columns - 1) {
                let a = UInt32(y * columns + x)
                let up = a + UInt32(columns)
                mesh.indices += [a, a + 1, up, a + 1, up + 1, up]
            }
        }
        return mesh
    }

    /// Where a pixel's line of sight meets the card's plane.
    private func across(_ x: Int) -> Float { (Float(x) + 0.5 - k.z) / k.x * distance }

    private func photo(_ color: (Float) -> UInt8) -> RGBAImage {
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let c = color(across(x)), i = 4 * (y * width + x)
                pixels[i] = c; pixels[i + 1] = c; pixels[i + 2] = c
            }
        }
        return RGBAImage(width: width, height: height, pixels: pixels)
    }

    private func depth(_ here: (Float) -> Bool) -> DepthFrame {
        var values = [Float](repeating: 0, count: width * height)
        for y in 0..<height { for x in 0..<width where here(across(x)) { values[y * width + x] = distance } }
        return DepthFrame(width: width, height: height, depth: values, confidence: [UInt8](repeating: 2, count: values.count))
    }

    private func add(_ image: RGBAImage, _ frame: DepthFrame, quality: Float, to all: inout ColorAccumulator, _ mesh: ScanMesh) {
        all.add(mesh: mesh, image: image, imageIntrinsics: k, depth: frame, depthIntrinsics: k,
                cameraToWorld: matrix_identity_float4x4, quality: quality,
                edges: DepthEdges(frame, intrinsics: k, headDistance: distance))
    }

    /// The best photo sees the hair end, and what is behind it between the
    /// last strands. A poorer one sees the same hair well inside the surface.
    private func edgeColor(hair: UInt8, behind: UInt8) -> Float {
        var mesh = card()
        var all = ColorAccumulator(vertexCount: mesh.vertexCount)
        add(photo { $0 < 0.016 ? hair : behind }, depth { $0 < 0.020 }, quality: 1, to: &all, mesh)
        add(photo { _ in hair }, depth { _ in true }, quality: 0.3, to: &all, mesh)
        all.apply(to: &mesh)
        var sum: Float = 0, count: Float = 0
        for (v, p) in mesh.positions.enumerated() where p.x > 0.0165 && p.x < 0.0190 {
            sum += Float(mesh.colors[v].x)
            count += 1
        }
        return sum / count
    }

    func testWhiteHairOnADarkBackgroundStaysWhite() {
        XCTAssertGreaterThan(edgeColor(hair: 225, behind: 25), 200)
    }

    func testDarkHairAgainstABrightWindowStaysDark() {
        XCTAssertLessThan(edgeColor(hair: 45, behind: 240), 70)
    }

    /// White hair that no photo sees away from an edge still gets its color.
    func testWhiteHairSeenOnlyAtTheEdgeIsNotDropped() {
        var mesh = card()
        var all = ColorAccumulator(vertexCount: mesh.vertexCount)
        add(photo { _ in 225 }, depth { abs($0) < 0.006 }, quality: 1, to: &all, mesh)
        all.apply(to: &mesh)
        let middle = mesh.positions.firstIndex { abs($0.x) < 0.001 && abs($0.y) < 0.001 }!
        XCTAssertTrue(all.isObserved(middle))
        XCTAssertGreaterThan(mesh.colors[middle].x, 200)
    }

    func testEdgesAreACentimeterWideAndLooseHairIsSpared() {
        let frame = depth { $0 < 0.020 }
        var edges = DepthEdges(frame, intrinsics: k, headDistance: distance)
        func pixel(_ x: Float) -> Int { 120 * width + Int(x / distance * k.x + k.z) }
        XCTAssertTrue(edges.isNearEdge(pixel(0.018)))
        XCTAssertFalse(edges.isNearEdge(pixel(0.005)))
        XCTAssertFalse(edges.isNearEdge(pixel(-0.05)))
        let mesh = card()
        edges.spare(mesh.positions.map { $0.y > -0.01 }, of: mesh, depth: frame, cameraToWorld: matrix_identity_float4x4, intrinsics: k)
        XCTAssertFalse(edges.isNearEdge(pixel(0.018)), "curls are all edge: believe the photo")
        let lower = pixel(0.018) + 25 * width
        XCTAssertTrue(edges.isNearEdge(lower), "the rest keeps its mark")
    }

    /// Two photos of one gray card, one much darker, each showing part of it.
    func testNoSeamWherePhotosOfDifferentExposureMeet() {
        var mesh = card()
        var all = ColorAccumulator(vertexCount: mesh.vertexCount)
        add(photo { _ in 160 }, depth { $0 < 0.030 }, quality: 1, to: &all, mesh)
        add(photo { _ in 100 }, depth { $0 > -0.030 }, quality: 1, to: &all, mesh)
        all.apply(to: &mesh)
        let row = mesh.positions.indices.filter { abs(mesh.positions[$0].y) < 0.001 }
        let tone = row.map { Float(mesh.colors[$0].x) }
        let steps = zip(tone, tone.dropFirst()).map { abs($0 - $1) }
        XCTAssertLessThan(steps.max()!, 4, "a visible seam")
        XCTAssertLessThan(tone.max()! - tone.min()!, 30, "the photos were 60 apart")
        XCTAssertGreaterThan(tone.min()!, 95)
        XCTAssertLessThan(tone.max()!, 165)
    }

    // MARK: The shape

    private static let side = 64
    private static let voxel: Float = 0.003

    /// Fills a volume from a signed distance (meters), evens it out and
    /// returns the distances before and after (in truncations).
    private func calmed(_ distance: (SIMD3<Float>) -> Float) -> (before: [Float], after: [Float], map: NoisySurface.Map) {
        let n = Self.side, truncation: Float = 0.012
        let origin = SIMD3<Float>(repeating: -Float(n) * Self.voxel / 2)
        var voxels = [Float16](repeating: 0, count: 2 * n * n * n)
        for i in 0..<(n * n * n) {
            let at = SIMD3<Float>(Float(i % n), Float(i / n % n), Float(i / (n * n))) + 0.5
            let d: Float = distance(origin + at * Self.voxel) / truncation
            voxels[2 * i] = Float16(max(-1, min(1, d)))
            voxels[2 * i + 1] = 10
        }
        let before = (0..<(n * n * n)).map { Float(voxels[2 * $0]) }
        let map = voxels.withUnsafeMutableBufferPointer {
            NoisySurface.calm($0.baseAddress!, dimension: n, voxelSize: Self.voxel, origin: origin, minWeight: 1)
        }
        return (before, (0..<(n * n * n)).map { Float(voxels[2 * $0]) }, map)
    }

    /// Height of the surface over (x, y), in voxels: where the distance changes sign.
    private func heights(_ d: [Float]) -> [Float] {
        let n = Self.side
        var out: [Float] = []
        for y in 16..<48 {
            for x in 16..<48 {
                for z in stride(from: n - 2, to: 0, by: -1) {
                    let above = d[((z + 1) * n + y) * n + x], here = d[(z * n + y) * n + x]
                    if here <= 0, above > 0 { out.append(Float(z) + here / (here - above)); break }
                }
            }
        }
        return out
    }

    private func spread(_ a: [Float]) -> Float {
        let mean = a.reduce(0, +) / Float(a.count)
        let squares = a.map { ($0 - mean) * ($0 - mean) }
        return (squares.reduce(0, +) / Float(a.count)).squareRoot()
    }

    func testAnUnevenHairlineIsEvenedOutAndASmoothSurfaceIsLeftAlone() {
        // Ledges 14 mm high with sides at some 50 degrees.
        let uneven = calmed { p in
            let phase: Float = p.x / 0.024
            let wave: Float = abs(phase - phase.rounded(.down) - 0.5) * 2
            return (p.z - 0.014 * wave) * 0.65
        }
        XCTAssertLessThan(spread(heights(uneven.after)), 0.5 * spread(heights(uneven.before)))
        let curved = calmed { p in simd_length(p + SIMD3<Float>(0, 0, 0.08)) - 0.08 }
        let change = zip(curved.before, curved.after).map { abs($0 - $1) }.max()!
        XCTAssertLessThan(change, 0.01, "skin and cloth stay as measured")
    }

    func testLooseCurlsKeepTheirShape() {
        // A heap of small balls: surface in every direction.
        var seed: UInt32 = 7
        func next() -> Float { seed = seed &* 1_664_525 &+ 1_013_904_223; return Float(seed >> 8) / Float(1 << 24) - 0.5 }
        let balls = (0..<220).map { _ in SIMD3<Float>(next(), next(), next()) * 0.15 }
        let heap = calmed { p in balls.reduce(Float(1)) { min($0, simd_distance($1, p) - 0.007) } }
        let near = heap.before.indices.filter { abs(heap.before[$0]) < 0.5 }
        let moved = near.filter { abs(heap.before[$0] - heap.after[$0]) > 0.1 }
        XCTAssertLessThan(Float(moved.count), 0.1 * Float(near.count))
        XCTAssertGreaterThan(heap.map.at(.zero), 0.5, "recognized as loose")
    }

    func testFaceAndEarsAreNeverEvenedOut() {
        XCTAssertEqual(NoisySurface.awayFromFace(SIMD3<Float>(0, 0, 0)), 0)
        XCTAssertEqual(NoisySurface.awayFromFace(SIMD3<Float>(0.09, -0.005, -0.08)), 0)
        XCTAssertEqual(NoisySurface.awayFromFace(SIMD3<Float>(0, -0.05, -0.19)), 1)
        XCTAssertEqual(NoisySurface.awayFromFace(SIMD3<Float>(0, 0.18, -0.08)), 1)
    }

    // MARK: Filling in

    /// A large missing back in a blue shirt, with a bare arm along some of
    /// its rim: the arm must not tint the whole of it.
    func testABareArmDoesNotTintTheFilledBack() {
        var mesh = card()
        let shirt = SIMD3<UInt8>(40, 60, 80), skin = SIMD3<UInt8>(220, 160, 130)
        mesh.colors = mesh.positions.map { $0.x > 0.074 ? skin : shirt }
        let missing = mesh.positions.indices.filter { abs(mesh.positions[$0].x) < 0.075 && abs(mesh.positions[$0].y) < 0.035 }
        for v in missing { mesh.colors[v] = SIMD3<UInt8>(200, 200, 200) }
        HoleFilling.diffuseColors(&mesh, into: missing)
        for v in missing {
            XCTAssertLessThan(abs(Int(mesh.colors[v].x) - 40), 12)
        }
    }

    // MARK: The texture image

    func testTheEmptyRestOfTheTextureTakesTheColorsAroundIt() {
        let size = 64
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        var filled = [Bool](repeating: false, count: size * size)
        for y in 0..<20 {
            for x in 0..<20 {
                let i = y * size + x
                pixels[4 * i] = 200; pixels[4 * i + 1] = 150; pixels[4 * i + 2] = 120; pixels[4 * i + 3] = 255
                filled[i] = true
            }
        }
        var image = RGBAImage(width: size, height: size, pixels: pixels)
        TextureAtlas.fillBackground(&image, filled: filled)
        for i in [0, 25, 63, 40 * size + 40, size * size - 1] {
            XCTAssertEqual(Int(image.pixels[4 * i]), 200, accuracy: 1)
            XCTAssertEqual(Int(image.pixels[4 * i + 2]), 120, accuracy: 1)
        }
    }
}
