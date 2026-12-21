import Foundation
import XCTest
import simd
@testable import HeadformCore

/// Latitude-longitude sphere (outward facing), one vertex at each pole.
private func sphere(radius r: Float, rings: Int = 48, segments: Int = 96) -> ScanMesh {
    var mesh = ScanMesh()
    func add(_ n: SIMD3<Float>) { mesh.positions.append(n * r); mesh.normals.append(n); mesh.colors.append(SIMD3(180, 140, 120)) }
    add(SIMD3(0, 1, 0))
    for i in 1..<rings {
        let theta = Float.pi * Float(i) / Float(rings)
        for j in 0..<segments {
            let phi = 2 * Float.pi * Float(j) / Float(segments)
            add(SIMD3(sin(theta) * cos(phi), cos(theta), sin(theta) * sin(phi)))
        }
    }
    add(SIMD3(0, -1, 0))
    let south = UInt32(mesh.positions.count - 1)
    func idx(_ i: Int, _ j: Int) -> UInt32 {
        i == 0 ? 0 : i == rings ? south : UInt32(1 + (i - 1) * segments + (j % segments))
    }
    for i in 0..<rings {
        for j in 0..<segments {
            let a = idx(i, j), b = idx(i, j + 1), c = idx(i + 1, j), d = idx(i + 1, j + 1)
            if i > 0 { mesh.indices += [a, b, c] }
            if i < rings - 1 { mesh.indices += [b, d, c] }
        }
    }
    return mesh
}

/// Drops triangles whose centroid satisfies `cut`.
private func cutting(_ mesh: ScanMesh, _ cut: (SIMD3<Float>) -> Bool) -> ScanMesh {
    var m = mesh
    var kept: [UInt32] = []
    for t in stride(from: 0, to: m.indices.count, by: 3) {
        let c = (m.positions[Int(m.indices[t])] + m.positions[Int(m.indices[t + 1])] + m.positions[Int(m.indices[t + 2])]) / 3
        if !cut(c) { kept += m.indices[t..<t + 3] }
    }
    m.indices = kept
    m.removeUnusedVertices()
    return m
}

private func everyEdgeSharedByTwo(_ mesh: ScanMesh) -> Bool {
    var count = [UInt64: Int]()
    for t in stride(from: 0, to: mesh.indices.count, by: 3) {
        for k in 0..<3 {
            let a = UInt64(mesh.indices[t + k]), b = UInt64(mesh.indices[t + (k + 1) % 3])
            count[min(a, b) << 32 | max(a, b), default: 0] += 1
        }
    }
    return count.values.allSatisfy { $0 == 2 }
}

final class HoleFillingTests: XCTestCase {
    func testClosedSphereIsWatertight() {
        let s = sphere(radius: 0.1)
        XCTAssertTrue(s.isWatertight)
        XCTAssertEqual(HoleFilling.boundaryLoops(s).count, 0)
    }

    func testWholeHeadModeClosesEveryHoleAndFollowsTheCurvature() {
        let r: Float = 0.1
        // A small hole, a crown-sized hole on top and a flat cut at the bottom (the neck).
        var mesh = cutting(sphere(radius: r)) { c in
            simd_distance(c, SIMD3(r, 0, 0)) < 0.012 || c.y > 0.07 || c.y < -0.08
        }
        XCTAssertEqual(HoleFilling.boundaryLoops(mesh).count, 3)
        let (report, added) = HoleFilling.fill(&mesh, options: .wholeHead)
        XCTAssertEqual(report.holesFilled, 3)
        XCTAssertEqual(report.holesAfter, 0)
        XCTAssertTrue(mesh.isWatertight, "every edge used once each way")
        XCTAssertTrue(everyEdgeSharedByTwo(mesh))
        XCTAssertGreaterThan(mesh.signedVolume, 0, "patches face outward")
        // The crown patch bulges like the sphere instead of sitting flat
        // across the opening (flat would be y = 0.07 everywhere).
        let crown = added.map { mesh.positions[$0] }.filter { $0.y > 0.06 }
        XCTAssertFalse(crown.isEmpty)
        XCTAssertGreaterThan(crown.map(\.y).max()!, 0.09)
        XCTAssertLessThan(crown.map { abs(simd_length($0) - r) }.max()!, 0.012)
        // The neck is capped flat.
        let neck = added.map { mesh.positions[$0] }.filter { $0.y < -0.06 }
        XCTAssertFalse(neck.isEmpty)
        XCTAssertLessThan(neck.map { abs($0.y + 0.08) }.max()!, 0.008)
        // New vertices take the rim's color, not a placeholder.
        XCTAssertTrue(added.allSatisfy { mesh.colors[$0] == SIMD3(180, 140, 120) })
        // And the watertight mesh exports as a closed STL.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("filled-\(UUID()).stl")
        XCTAssertNoThrow(try MeshExporter.writeSTL(mesh, to: url))
        try? FileManager.default.removeItem(at: url)
    }

    func testFaceModeFillsSmallHolesOnTheFaceAndKeepsTheOpenEdge() {
        // A face-like patch: the front of a sphere (+z), open behind,
        // with a nostril-sized hole on the front and a big one at the side.
        let r: Float = 0.1
        var mesh = cutting(sphere(radius: r)) { c in
            c.z < 0.0
                || simd_distance(c, SIMD3(0, 0, r)) < 0.006      // small, on the face: filled
                || simd_distance(c, SIMD3(0.075, 0, 0.06)) < 0.02 // large: left open
        }
        let before = HoleFilling.boundaryLoops(mesh)
        XCTAssertEqual(before.count, 3)
        let (report, _) = HoleFilling.fill(&mesh, options: .face)
        XCTAssertEqual(report.holesFilled, 1)
        let after = HoleFilling.boundaryLoops(mesh)
        XCTAssertEqual(after.count, 2, "outer edge and the large hole stay open")
        let longestBefore = before.map { HoleFilling.perimeter($0, mesh.positions) }.max()!
        XCTAssertEqual(after.map { HoleFilling.perimeter($0, mesh.positions) }.max()!, longestBefore, accuracy: 1e-4)
    }

    func testFinsWhereThreeTrianglesShareAnEdgeAreCutAndTheGapFilled() {
        var mesh = sphere(radius: 0.1)
        // A fin: an extra triangle on an existing edge.
        let a = mesh.indices[300], b = mesh.indices[301]
        mesh.positions.append(mesh.positions[Int(a)] * 1.2)
        mesh.normals.append(.zero); mesh.colors.append(.zero)
        mesh.indices += [a, b, UInt32(mesh.positions.count - 1)]
        XCTAssertFalse(everyEdgeSharedByTwo(mesh))
        let (report, _) = HoleFilling.fill(&mesh, options: .wholeHead)
        XCTAssertGreaterThan(report.nonManifoldTrianglesCut, 0, "\(report)")
        XCTAssertTrue(mesh.isWatertight)
    }
}
