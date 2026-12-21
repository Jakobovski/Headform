import Foundation

/// How long a build takes, and how far along one is, from stage timings
/// measured on an iPhone 16 Pro (December 2026: a 1,044-frame face scan
/// built detailed in 83 s; an 855-frame one fast in 42 s).
public enum BuildEstimate {
    /// Seconds for a build on the phone, before any correction learned
    /// from this phone's own builds.
    public static func seconds(frameCount: Int, photoCount: Int? = nil, detailed: Bool, wholeHead: Bool = false) -> Double {
        // Alignment and both fusion passes walk every depth frame
        // (about 55 ms a frame); meshing, hole filling and export are fixed.
        var s = 8 + 0.055 * Double(frameCount)
        if wholeHead { s *= 1.15 }
        if detailed {
            // Simplify, unwrap, then two passes over the photos on the GPU.
            let photos = Double(photoCount ?? frameCount / 6)
            s += 12 + 0.03 * photos
        }
        return s
    }

    /// Plain words for a duration: "about 40 seconds", "about a minute",
    /// "about 1½ minutes", "about 3 minutes".
    public static func describe(_ seconds: Double) -> String {
        if seconds < 52 {
            let rounded = max(10, Int((seconds / 10).rounded()) * 10)
            return "about \(rounded) seconds"
        }
        if seconds < 75 { return "about a minute" }
        if seconds < 105 { return "about 1½ minutes" }
        let minutes = Int((seconds / 60).rounded())
        return minutes == 2 && seconds < 135 ? "about 2 minutes" : "about \(minutes) minutes"
    }
}

/// Turns the pipeline's per-stage progress (each stage runs 0...1) into one
/// fraction that moves at roughly the same speed throughout the build.
public struct BuildProgress: Sendable {
    /// Stages in pipeline order, with their share of a build in seconds on
    /// the phone (1,044-frame face scan).
    static let stages: [(name: String, seconds: Double, detailedOnly: Bool)] = [
        ("Aligning frames", 25, false),
        ("Refining alignment", 44, false),
        ("Recovering turned-away frames", 4, false),
        ("Locating head", 8, false),
        ("Fusing depth", 17, false),
        ("Building mesh", 3, false),
        ("Filling holes", 1.5, false),
        ("Coloring", 8, false),   // includes finding the eyes in every photo (Vision)
        ("Simplifying", 6, true),
        ("Texture: choosing views", 1.5, true),
        ("Texture: painting", 4, true),
        ("Saving", 4, false),
    ]

    private var skipped = Set<Int>()
    private var current = -1
    private let detailed: Bool
    public private(set) var fraction: Double = 0

    public init(detailed: Bool) { self.detailed = detailed }

    /// Feeds one progress report; returns the overall fraction, which never
    /// goes back (alignment runs its last round twice when it recovers frames).
    @discardableResult
    public mutating func update(stage: String, fraction f: Double) -> Double {
        guard let k = Self.stages.firstIndex(where: { $0.name == stage }) else { return fraction }
        if k > current {
            // Stages this build skipped (face scans don't align frame by
            // frame) drop out of the total instead of leaving a jump.
            for j in (current + 1)..<k { skipped.insert(j) }
            current = k
        }
        let weights = Self.stages.enumerated().map { j, s -> Double in
            skipped.contains(j) || (s.detailedOnly && !detailed) ? 0 : s.seconds
        }
        let total = weights.reduce(0, +)
        let done = weights[..<k].reduce(0, +) + weights[k] * min(max(f, 0), 1)
        fraction = max(fraction, min(done / total, 1))
        return fraction
    }
}
