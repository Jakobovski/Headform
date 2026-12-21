import Foundation

/// How long a build takes, and how far along one is, from stage timings
/// measured on an iPhone 16 Pro (December 2026: a 1,044-frame face scan
/// built detailed in 83 s; an 855-frame one fast in 42 s).
public enum BuildEstimate {
    /// Seconds for a build on the phone, before any correction learned
    /// from this phone's own builds.
    public static func seconds(frameCount: Int, photoCount: Int? = nil, detailed: Bool, wholeHead: Bool = false) -> Double {
        if wholeHead {
            // Measured: 2,913 frames and 490 photos (1,284 looked at, with
            // shoulders) in 114 s. Long scans are thinned out before alignment.
            let photos = photoCount ?? frameCount / 6
            let used = Double(HeadFrames.count(frames: frameCount, photos: photos))
            return 5 + 0.063 * used + (detailed ? 5 + 0.047 * Double(photos) : 0.026 * Double(photos))
        }
        // Alignment and both fusion passes walk every depth frame
        // (about 55 ms a frame); meshing, hole filling and export are fixed.
        var s = 8 + 0.055 * Double(frameCount)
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

/// Which frames of a whole-head scan are used: a recording has thousands, a
/// few millimeters apart, and more of them cost time, not detail.
public enum HeadFrames {
    /// About this many, evenly spread in time, plus every frame with a photo.
    public static let target = 1100

    static func step(frames: Int, target: Int = HeadFrames.target) -> Int { max(1, (frames + max(target, 1) - 1) / max(target, 1)) }

    static func count(frames: Int, photos: Int) -> Int {
        let step = step(frames: frames)
        return frames / step + photos * (step - 1) / step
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

    /// The same for a whole-head scan (2,913 frames, 490 photos, with shoulders).
    static let headSeconds: [String: Double] = [
        "Aligning frames": 23, "Refining alignment": 43.5, "Locating head": 3, "Fusing depth": 11.5, "Building mesh": 1,
        "Filling holes": 3, "Coloring": 12.5, "Simplifying": 5, "Texture: choosing views": 2, "Texture: painting": 8.5, "Saving": 1.5,
    ]

    private var skipped = Set<Int>()
    private var current = -1
    private let detailed: Bool
    public private(set) var fraction: Double = 0

    private let wholeHead: Bool
    public init(detailed: Bool, wholeHead: Bool = false) { self.detailed = detailed; self.wholeHead = wholeHead }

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
            skipped.contains(j) || (s.detailedOnly && !detailed) ? 0
                : wholeHead ? Self.headSeconds[s.name] ?? 0 : s.seconds
        }
        let total = weights.reduce(0, +)
        let done = weights[..<k].reduce(0, +) + weights[k] * min(max(f, 0), 1)
        fraction = max(fraction, min(done / total, 1))
        return fraction
    }
}
