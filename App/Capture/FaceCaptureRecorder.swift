import ARKit
import AVFoundation
import CoreImage
import ImageIO
import ShapeloomCore
import UIKit
import simd

/// Records a selfie head scan with the front TrueDepth (Face ID) camera.
///
/// You hold the phone still-ish and turn your head. ARKit's face anchor
/// tracks the head pose, and every pose is stored relative to the head
/// ("camera-to-head"), so for reconstruction the head stands still and the
/// camera orbits it, exactly like walking around an object.
///
/// Saved per depth frame (~15 to 30 Hz, whenever TrueDepth delivers): Float32
/// depth with its own calibrated intrinsics, and the pose. Sharp frames from
/// new viewpoints are also saved as HEIC photos for coloring.
final class FaceCaptureRecorder: NSObject, ObservableObject, ARSessionDelegate {
    enum RecorderError: LocalizedError {
        case noFace
        var errorDescription: String? { "No face found yet. Hold the phone at arm's length, facing you." }
    }

    @Published private(set) var isRecording = false
    @Published private(set) var depthFrameCount = 0
    @Published private(set) var photoCount = 0
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var faceVisible = false
    @Published private(set) var distance: Float?
    /// What to tell the user right now (shown on screen and spoken).
    @Published private(set) var guidance = "Looking for your face"
    /// How far the head has turned in each direction during the recording (degrees).
    @Published private(set) var coverage = Coverage()

    struct Coverage: Equatable {
        var left: Float = 0, right: Float = 0, up: Float = 0, down: Float = 0
        static let goal: Float = 35
        var isComplete: Bool { min(left, right) >= Self.goal && min(up, down) >= Self.goal * 0.6 }
    }

    weak var session: ARSession?

    private var folder: URL?
    private var manifest: CaptureManifest?
    private var selector = KeyframeSelector(minTranslation: 0.02, minRotationDegrees: 6, minInterval: 0.15)
    private var startTimestamp: TimeInterval?
    private var lastDepthTimestamp: TimeInterval = -1
    private var photoInFlight = false
    private let io = DispatchQueue(label: "shapeloom.capture.io", qos: .userInitiated)
    private let ciContext = CIContext()

    static var isSupported: Bool { ARFaceTrackingConfiguration.isSupported }

    static func makeConfiguration() -> ARFaceTrackingConfiguration {
        let config = ARFaceTrackingConfiguration()
        config.maximumNumberOfTrackedFaces = 1
        config.isLightEstimationEnabled = false
        // Prefer the highest-resolution color format for sharper photos.
        if let best = ARFaceTrackingConfiguration.supportedVideoFormats
            .max(by: { $0.imageResolution.width * $0.imageResolution.height < $1.imageResolution.width * $1.imageResolution.height }) {
            config.videoFormat = best
        }
        return config
    }

    func start(label: String, notes: String?, referenceMM: [Float]?) throws {
        guard let frame = session?.currentFrame, Self.face(in: frame) != nil else { throw RecorderError.noFace }
        let depthSize = frame.capturedDepthData.map {
            (CVPixelBufferGetWidth($0.depthDataMap), CVPixelBufferGetHeight($0.depthDataMap))
        } ?? (640, 480)
        let folder = try RecordingStore.newRecordingFolder(label: label)
        manifest = CaptureManifest(
            createdAt: Date(), captureMode: "face", label: label, notes: notes, referenceDimensionsMM: referenceMM,
            deviceModel: Self.deviceModel,
            imageWidth: Int(frame.camera.imageResolution.width),
            imageHeight: Int(frame.camera.imageResolution.height),
            depthWidth: depthSize.0, depthHeight: depthSize.1,
            // Head frame origin is the center of the head; the face surface is in front of it.
            focusPoint: SIMD3(0, 0, 0.06),
            groundHeight: nil)
        self.folder = folder
        selector = KeyframeSelector(minTranslation: 0.02, minRotationDegrees: 6, minInterval: 0.15)
        startTimestamp = nil
        lastDepthTimestamp = -1
        depthFrameCount = 0
        photoCount = 0
        elapsed = 0
        coverage = Coverage()
        isRecording = true
        UIApplication.shared.isIdleTimerDisabled = true
    }

    @MainActor
    func stop() async -> URL? {
        guard isRecording else { return nil }
        isRecording = false
        UIApplication.shared.isIdleTimerDisabled = false
        let manifest = self.manifest, folder = self.folder
        self.manifest = nil
        guard let manifest, let folder else { return nil }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            io.async {
                try? manifest.save(to: folder)
                done.resume()
            }
        }
        return manifest.frames.isEmpty ? nil : folder
    }

    // MARK: - ARSessionDelegate

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        let face = Self.face(in: frame)
        if (face != nil) != faceVisible { faceVisible = face != nil }
        guard let face else {
            setGuidance("I can't see your face. Hold the phone in front of you.")
            return
        }

        // Camera pose in the head's coordinate frame.
        let cameraToHead = face.transform.inverse * frame.camera.transform
        let eye = SIMD3(cameraToHead.columns.3.x, cameraToHead.columns.3.y, cameraToHead.columns.3.z)
        let d = length(eye)
        if distance.map({ abs($0 - d) > 0.005 }) ?? true { distance = d }

        let turnSpeed = angularSpeed(eye: eye, time: frame.timestamp)
        if isRecording { updateCoverage(eyeInHead: eye) }
        setGuidance(Self.guidance(distance: d, turnSpeed: turnSpeed, recording: isRecording, coverage: coverage))

        guard isRecording, manifest != nil, let folder else { return }
        if startTimestamp == nil { startTimestamp = frame.timestamp }
        elapsed = frame.timestamp - (startTimestamp ?? frame.timestamp)

        guard let depthData = frame.capturedDepthData,
              frame.capturedDepthDataTimestamp != lastDepthTimestamp else { return }
        lastDepthTimestamp = frame.capturedDepthDataTimestamp

        let forward = -SIMD3(cameraToHead.columns.2.x, cameraToHead.columns.2.y, cameraToHead.columns.2.z)
        let sharpness = Self.sharpness(of: frame.capturedImage)
        let isKeyframe = !photoInFlight &&
            selector.consider(position: eye, forward: forward, sharpness: sharpness, time: frame.timestamp)

        let depth = depthData.depthDataType == kCVPixelFormatType_DepthFloat32
            ? depthData : depthData.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32)
        let map = depth.depthDataMap
        let index = manifest!.frames.count
        let name = String(format: "%06d", index)
        let k = frame.camera.intrinsics
        let record = CaptureFrame(
            index: index, timestamp: frame.timestamp,
            cameraToWorld: cameraToHead.flatColumns,
            intrinsics: [k[0][0], k[1][1], k[2][0], k[2][1]],
            depthFile: "depth/\(name).f32", confidenceFile: "depth/\(name).conf",
            imageFile: isKeyframe ? "images/\(name).heic" : nil,
            sharpness: sharpness,
            depthIntrinsics: Self.depthIntrinsics(depth, width: CVPixelBufferGetWidth(map), height: CVPixelBufferGetHeight(map)))
        manifest!.frames.append(record)
        depthFrameCount = manifest!.frames.count

        let bytes = Self.copyPlane(map)
        io.async { try? bytes.write(to: folder.appendingPathComponent(record.depthFile)) }

        if isKeyframe, let file = record.imageFile {
            photoInFlight = true
            photoCount += 1
            let image = CIImage(cvPixelBuffer: frame.capturedImage)
            let url = folder.appendingPathComponent(file)
            io.async { [ciContext] in
                try? ciContext.writeHEIFRepresentation(
                    of: image, to: url, format: .RGBA8,
                    colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                    options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.92])
                DispatchQueue.main.async { self.photoInFlight = false }
            }
        }

        if index % 150 == 149, let snapshot = manifest {
            io.async { try? snapshot.save(to: folder) }
        }
    }

    // MARK: - Guidance

    /// Best working range for TrueDepth on a face.
    static let nearLimit: Float = 0.22
    static let farLimit: Float = 0.42

    static func guidance(distance d: Float, turnSpeed: Float, recording: Bool, coverage c: Coverage) -> String {
        if d < nearLimit { return "Move the phone a bit farther away" }
        if d > farLimit { return "Bring the phone closer to your face" }
        if !recording { return "Good distance. Tap record when you're ready." }
        if turnSpeed > 70 { return "Slower, please" }
        let goal = Coverage.goal
        if c.left < goal { return "Slowly turn your head to the left" }
        if c.right < goal { return "Now slowly turn to the right" }
        if c.up < goal * 0.6 { return "Tilt your head up" }
        if c.down < goal * 0.6 { return "Now tilt your head down" }
        return "Great, that's everything. Tap stop."
    }

    private func setGuidance(_ text: String) {
        if text != guidance { guidance = text }
    }

    private var lastEye: (direction: SIMD3<Float>, time: TimeInterval)?
    private var smoothedSpeed: Float = 0

    /// Smoothed rotation rate of the head relative to the camera, degrees per second.
    private func angularSpeed(eye: SIMD3<Float>, time: TimeInterval) -> Float {
        let dir = normalize(eye)
        defer { lastEye = (dir, time) }
        guard let last = lastEye, time > last.time else { return smoothedSpeed }
        let angle = acos(max(-1, min(1, dot(dir, last.direction)))) * 180 / .pi
        let speed = angle / Float(time - last.time)
        smoothedSpeed = smoothedSpeed * 0.85 + speed * 0.15
        return smoothedSpeed
    }

    // MARK: - Helpers

    private func updateCoverage(eyeInHead eye: SIMD3<Float>) {
        // Direction from the head to the camera, in head coordinates
        // (+x is the head's left, +y up, +z out of the face).
        let dir = normalize(eye)
        let yaw = atan2(dir.x, dir.z) * 180 / .pi
        let pitch = asin(max(-1, min(1, dir.y))) * 180 / .pi
        var c = coverage
        c.left = max(c.left, yaw)
        c.right = max(c.right, -yaw)
        c.up = max(c.up, pitch)
        c.down = max(c.down, -pitch)
        if c != coverage { coverage = c }
    }

    static func face(in frame: ARFrame) -> ARFaceAnchor? {
        frame.anchors.lazy.compactMap { $0 as? ARFaceAnchor }.first { $0.isTracked }
    }

    /// TrueDepth intrinsics scaled to the depth map's resolution.
    static func depthIntrinsics(_ depth: AVDepthData, width: Int, height: Int) -> [Float]? {
        guard let calibration = depth.cameraCalibrationData else { return nil }
        let k = calibration.intrinsicMatrix
        let reference = calibration.intrinsicMatrixReferenceDimensions
        let sx = Float(width) / Float(reference.width), sy = Float(height) / Float(reference.height)
        return [k[0][0] * sx, k[1][1] * sy, k[2][0] * sx, k[2][1] * sy]
    }

    static func sharpness(of image: CVPixelBuffer) -> Float {
        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(image, 0) else { return 0 }
        return laplacianVariance(
            luma: base.assumingMemoryBound(to: UInt8.self),
            width: CVPixelBufferGetWidthOfPlane(image, 0),
            height: CVPixelBufferGetHeightOfPlane(image, 0),
            bytesPerRow: CVPixelBufferGetBytesPerRowOfPlane(image, 0),
            step: 4)
    }

    /// Copies a single-plane Float32 pixel buffer into tightly packed bytes.
    static func copyPlane(_ buffer: CVPixelBuffer) -> Data {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let srcStride = CVPixelBufferGetBytesPerRow(buffer)
        let rowLength = width * 4
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return Data() }
        var data = Data(count: rowLength * height)
        data.withUnsafeMutableBytes { dst in
            for y in 0..<height {
                memcpy(dst.baseAddress! + y * rowLength, base + y * srcStride, rowLength)
            }
        }
        return data
    }

    static var deviceModel: String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}
