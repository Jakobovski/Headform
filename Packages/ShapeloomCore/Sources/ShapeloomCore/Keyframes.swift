import Foundation
import simd

/// Image sharpness as the variance of a 4-neighbor Laplacian over 8-bit luma,
/// sampled every `step` pixels. Motion blur and defocus lower it sharply.
public func laplacianVariance(luma: UnsafePointer<UInt8>, width: Int, height: Int,
                              bytesPerRow: Int, step: Int = 2) -> Float {
    guard width > 2 * step, height > 2 * step else { return 0 }
    var sum: Double = 0
    var sumSq: Double = 0
    var count = 0
    var y = step
    while y < height - step {
        let row = luma + y * bytesPerRow
        let up = luma + (y - step) * bytesPerRow
        let down = luma + (y + step) * bytesPerRow
        var x = step
        while x < width - step {
            let l = Double(Int(up[x]) + Int(down[x]) + Int(row[x - step]) + Int(row[x + step]) - 4 * Int(row[x]))
            sum += l
            sumSq += l * l
            count += 1
            x += step
        }
        y += step
    }
    guard count > 0 else { return 0 }
    let mean = sum / Double(count)
    return Float(sumSq / Double(count) - mean * mean)
}

/// Picks which frames to save as photos: a new viewpoint (moved or turned
/// enough since the last keyframe) that is not blurry compared with what
/// the camera has recently seen. Feeds both texturing and photogrammetry.
public struct KeyframeSelector {
    public var minTranslation: Float
    public var minRotationDegrees: Float
    public var minInterval: Double
    /// A candidate must be at least this fraction of the recent median sharpness.
    public var relativeSharpness: Float

    private var recent: [Float] = []
    private var lastPosition: SIMD3<Float>?
    private var lastForward: SIMD3<Float>?
    private var lastTime: Double = -.infinity

    public init(minTranslation: Float = 0.04, minRotationDegrees: Float = 8,
                minInterval: Double = 0.2, relativeSharpness: Float = 0.8) {
        self.minTranslation = minTranslation
        self.minRotationDegrees = minRotationDegrees
        self.minInterval = minInterval
        self.relativeSharpness = relativeSharpness
    }

    public mutating func consider(position: SIMD3<Float>, forward: SIMD3<Float>,
                                  sharpness: Float, time: Double) -> Bool {
        recent.append(sharpness)
        if recent.count > 45 { recent.removeFirst() }
        guard time - lastTime >= minInterval else { return false }

        if let lp = lastPosition, let lf = lastForward {
            let moved = length(position - lp)
            let cosAngle = max(-1, min(1, dot(normalizeSafe(forward), normalizeSafe(lf))))
            let turned = acosf(cosAngle) * 180 / .pi
            guard moved >= minTranslation || turned >= minRotationDegrees else { return false }
        }
        let median = recent.sorted()[recent.count / 2]
        guard sharpness >= median * relativeSharpness else { return false }

        lastPosition = position
        lastForward = forward
        lastTime = time
        return true
    }
}
