import Foundation
import simd

/// On-disk format of a recording. A recording is a folder:
///
///     manifest.json
///     depth/000123.f32   Float32 depth in meters, row-major, depthWidth x depthHeight
///     depth/000123.conf  UInt8 ARKit confidence (0 low, 1 medium, 2 high)
///     images/000123.heic keyframe photos (sharpest frames, spread over viewpoints)
///
/// Every depth frame has a pose. Only keyframes have a photo.
public struct CaptureManifest: Codable, Sendable {
    public static let fileName = "manifest.json"

    public var formatVersion: Int = 1
    /// "face": front TrueDepth camera, poses expressed in the head's
    /// coordinate frame (ARFaceAnchor), so the head is static and the
    /// camera appears to orbit it.
    public var captureMode: String?
    public var createdAt: Date
    /// Dataset label, e.g. "coffee mug". Recordings are benchmark samples.
    public var label: String
    public var notes: String?
    /// Optional ground truth, e.g. caliper measurements of the object's
    /// bounding box in millimeters (any order; compared sorted).
    public var referenceDimensionsMM: [Float]?
    public var deviceModel: String
    public var imageWidth: Int
    public var imageHeight: Int
    public var depthWidth: Int
    public var depthHeight: Int
    /// A world-space point near the object's center, picked at the start of
    /// the recording. Used to place the reconstruction volume.
    public var focusPoint: [Float]
    /// Height (world y) of the supporting surface under the object, if ARKit found one.
    public var groundHeight: Float?
    public var frames: [CaptureFrame]

    public init(createdAt: Date, captureMode: String? = nil, label: String = "", notes: String? = nil,
                referenceDimensionsMM: [Float]? = nil, deviceModel: String, imageWidth: Int, imageHeight: Int,
                depthWidth: Int, depthHeight: Int, focusPoint: SIMD3<Float>,
                groundHeight: Float?, frames: [CaptureFrame] = []) {
        self.createdAt = createdAt
        self.captureMode = captureMode
        self.label = label
        self.notes = notes
        self.referenceDimensionsMM = referenceDimensionsMM
        self.deviceModel = deviceModel
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        self.depthWidth = depthWidth
        self.depthHeight = depthHeight
        self.focusPoint = [focusPoint.x, focusPoint.y, focusPoint.z]
        self.groundHeight = groundHeight
        self.frames = frames
    }

    /// Reads a frame's depth and confidence maps.
    public func loadDepth(_ frame: CaptureFrame, in folder: URL) throws -> DepthFrame {
        let depthData = try Data(contentsOf: folder.appendingPathComponent(frame.depthFile))
        let confData = try? Data(contentsOf: folder.appendingPathComponent(frame.confidenceFile))
        let count = depthWidth * depthHeight
        guard depthData.count == count * 4 else { throw CaptureError.corruptFrame(frame.depthFile) }
        var depth = [Float](repeating: 0, count: count)
        _ = depth.withUnsafeMutableBytes { depthData.copyBytes(to: $0) }
        let confidence: [UInt8] = confData.map { [UInt8]($0) }.flatMap { $0.count == count ? $0 : nil }
            ?? [UInt8](repeating: 2, count: count)
        return DepthFrame(width: depthWidth, height: depthHeight, depth: depth, confidence: confidence)
    }

    public var focus: SIMD3<Float> { SIMD3(focusPoint[0], focusPoint[1], focusPoint[2]) }

    public static func load(from folder: URL) throws -> CaptureManifest {
        let data = try Data(contentsOf: folder.appendingPathComponent(fileName))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(CaptureManifest.self, from: data)
    }

    public func save(to folder: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(self).write(to: folder.appendingPathComponent(Self.fileName), options: .atomic)
    }
}

public struct CaptureFrame: Codable, Sendable {
    public var index: Int
    public var timestamp: Double
    /// ARKit camera-to-world transform, 16 floats, column-major.
    public var cameraToWorld: [Float]
    /// fx, fy, cx, cy in full-resolution image pixels.
    public var intrinsics: [Float]
    public var depthFile: String
    public var confidenceFile: String
    /// fx, fy, cx, cy in depth-map pixels, when the depth sensor has its own
    /// calibration (TrueDepth). Otherwise `intrinsics` scaled to depth size.
    public var depthIntrinsics: [Float]?
    /// Set for keyframes only.
    public var imageFile: String?
    /// Variance of the Laplacian of the luma image (higher is sharper).
    public var sharpness: Float
    /// Raw ARKit world-tracking camera pose, 16 floats column-major (newer recordings).
    public var cameraInWorld: [Float]?
    /// Raw ARKit face anchor pose in world space when the face was tracked (newer recordings).
    public var faceInWorld: [Float]?

    public init(index: Int, timestamp: Double, cameraToWorld: [Float], intrinsics: [Float],
                depthFile: String, confidenceFile: String, imageFile: String?, sharpness: Float,
                depthIntrinsics: [Float]? = nil, cameraInWorld: [Float]? = nil, faceInWorld: [Float]? = nil) {
        self.cameraInWorld = cameraInWorld
        self.faceInWorld = faceInWorld
        self.depthIntrinsics = depthIntrinsics
        self.index = index
        self.timestamp = timestamp
        self.cameraToWorld = cameraToWorld
        self.intrinsics = intrinsics
        self.depthFile = depthFile
        self.confidenceFile = confidenceFile
        self.imageFile = imageFile
        self.sharpness = sharpness
    }

    public var position: SIMD3<Float> { SIMD3(cameraToWorld[12], cameraToWorld[13], cameraToWorld[14]) }
    /// Viewing direction in world space (ARKit cameras look down -z).
    public var forward: SIMD3<Float> { -SIMD3(cameraToWorld[8], cameraToWorld[9], cameraToWorld[10]) }
}

public struct DepthFrame: Sendable {
    public var width: Int
    public var height: Int
    /// Meters, row-major. 0 or NaN means no measurement.
    public var depth: [Float]
    public var confidence: [UInt8]

    public init(width: Int, height: Int, depth: [Float], confidence: [UInt8]) {
        self.width = width
        self.height = height
        self.depth = depth
        self.confidence = confidence
    }
}

public enum CaptureError: Error, CustomStringConvertible {
    case corruptFrame(String)
    case noFrames
    case noGeometry

    public var description: String {
        switch self {
        case .corruptFrame(let f): return "Corrupt or missing frame data: \(f)"
        case .noFrames: return "The recording has no frames."
        case .noGeometry: return "No surface was reconstructed. Try scanning closer, with more coverage."
        }
    }
}

extension CaptureFrame {
    public var cameraToWorldMatrix: simd_float4x4 {
        let m = cameraToWorld
        return simd_float4x4(columns: (
            SIMD4(m[0], m[1], m[2], m[3]), SIMD4(m[4], m[5], m[6], m[7]),
            SIMD4(m[8], m[9], m[10], m[11]), SIMD4(m[12], m[13], m[14], m[15])))
    }

    /// Depth-map intrinsics for this frame.
    public func depthIntrinsics(in manifest: CaptureManifest) -> SIMD4<Float> {
        if let k = depthIntrinsics, k.count == 4 { return SIMD4(k[0], k[1], k[2], k[3]) }
        return intrinsics(scaledBy: Float(manifest.depthWidth) / Float(manifest.imageWidth))
    }

    /// Intrinsics rescaled to another resolution of the same sensor image.
    public func intrinsics(scaledBy s: Float) -> SIMD4<Float> {
        SIMD4(intrinsics[0], intrinsics[1], intrinsics[2], intrinsics[3]) * s
    }
}

extension simd_float4x4 {
    public var flatColumns: [Float] {
        [columns.0, columns.1, columns.2, columns.3].flatMap { [$0.x, $0.y, $0.z, $0.w] }
    }
}
