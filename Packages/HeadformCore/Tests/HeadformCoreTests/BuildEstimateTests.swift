import XCTest
@testable import HeadformCore

final class BuildEstimateTests: XCTestCase {
    func testEstimatesMatchMeasuredPhoneBuilds() {
        // Measured on an iPhone 16 Pro: 1,044 frames (168 photos) detailed in
        // 83 s; 855 frames fast in 42 s, 1,044 fast in 65 s.
        XCTAssertEqual(BuildEstimate.seconds(frameCount: 1044, photoCount: 168, detailed: true), 83, accuracy: 12)
        XCTAssertEqual(BuildEstimate.seconds(frameCount: 1044, detailed: false), 65, accuracy: 10)
        XCTAssertEqual(BuildEstimate.seconds(frameCount: 855, detailed: false), 42, accuracy: 15)
        // Sanity across scan lengths: never minutes for a normal face scan.
        for (frames, low, high) in [(300, 15.0, 35.0), (1000, 50.0, 75.0), (1500, 75.0, 100.0)] {
            let fast = BuildEstimate.seconds(frameCount: frames, detailed: false)
            let detailed = BuildEstimate.seconds(frameCount: frames, detailed: true)
            XCTAssertTrue((low...high).contains(fast), "\(frames) frames fast: \(fast) s")
            XCTAssertGreaterThan(detailed, fast)
            XCTAssertLessThan(detailed - fast, 30)
        }
    }

    func testDescriptions() {
        XCTAssertEqual(BuildEstimate.describe(24), "about 20 seconds")
        XCTAssertEqual(BuildEstimate.describe(38), "about 40 seconds")
        XCTAssertEqual(BuildEstimate.describe(64), "about a minute")
        XCTAssertEqual(BuildEstimate.describe(88), "about 1½ minutes")
        XCTAssertEqual(BuildEstimate.describe(125), "about 2 minutes")
        XCTAssertEqual(BuildEstimate.describe(250), "about 4 minutes")
    }

    func testProgressIsMonotonicAndSkipsStagesTheBuildDoesNotRun() {
        var p = BuildProgress(detailed: false)
        // A face scan: no frame-by-frame alignment, so it starts at 0, not 20%.
        XCTAssertEqual(p.update(stage: "Refining alignment", fraction: 0), 0, accuracy: 1e-9)
        let mid = p.update(stage: "Refining alignment", fraction: 0.5)
        XCTAssertEqual(mid, 22.0 / 86.0, accuracy: 0.01)
        // Recovery runs alignment's last round again: never goes back.
        p.update(stage: "Recovering turned-away frames", fraction: 1)
        let before = p.fraction
        XCTAssertEqual(p.update(stage: "Refining alignment", fraction: 0.1), before)
        p.update(stage: "Fusing depth", fraction: 0.5)
        p.update(stage: "Coloring", fraction: 1)
        XCTAssertGreaterThan(p.fraction, 0.9)
        XCTAssertEqual(p.update(stage: "Saving", fraction: 1), 1, accuracy: 1e-9)
    }
}
