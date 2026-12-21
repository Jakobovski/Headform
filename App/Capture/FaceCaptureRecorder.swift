import ARKit
import AVFoundation
import CoreImage
import ImageIO
import ShapeloomCore
import UIKit
import simd

/// Records a head scan with the front TrueDepth (Face ID) camera.
///
/// Face mode: you hold the phone still and turn your head.
/// Full-head mode: you keep your head still and move the phone all the way
/// around it, including behind. When the face is out of view, the pose comes
/// from ARKit world tracking (rear cameras) relative to where the head was
/// last seen, so the back of the head lines up with the face.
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
        case noFace, noObject
        var errorDescription: String? {
            switch self {
            case .noFace: return "No face found yet. Hold the phone at arm's length, facing you."
            case .noObject: return "Can't see the object yet. Point the screen side of the phone at it, 20 to 40 cm (8 to 16 in) away, and wait a second for tracking."
            }
        }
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

    enum ScanMode: String, CaseIterable, Identifiable {
        case face, fullHead, object
        var id: String { rawValue }
        var title: String {
            switch self { case .face: return "Face"; case .fullHead: return "Full head"; case .object: return "Object" }
        }
        var captureMode: String {
            switch self { case .face: return "face"; case .fullHead: return "head"; case .object: return "object" }
        }
    }

    /// How much of the head the camera has seen. Angles are in degrees.
    /// In face mode, "turned left" means you turned your head to your left.
    struct Coverage: Equatable {
        var turnedLeft: Float = 0, turnedRight: Float = 0, tiltedUp: Float = 0, tiltedDown: Float = 0
        /// Full-head mode: which sides the phone has been to.
        var sides: Set<Side> = []
        static let goal: Float = 35

        enum Side: String, CaseIterable { case front, left, back, right, top }

        var faceComplete: Bool {
            min(turnedLeft, turnedRight) >= Self.goal && min(tiltedUp, tiltedDown) >= Self.goal * 0.6
        }
        var headComplete: Bool { sides.isSuperset(of: Side.allCases) }
        /// Object mode: which of 8 compass directions around the object the phone has been in.
        var objectSectors: Set<Int> = []
        var objectTop = false
    }

    @Published var mode: ScanMode = .face {
        didSet { if mode != oldValue, !isRecording { session?.run(Self.makeConfiguration(for: mode), options: [.resetTracking, .removeExistingAnchors]) } }
    }

    weak var session: ARSession?
    /// Full-head mode: the head's pose in world space, from the last frame the face was tracked.
    private var headInWorld: simd_float4x4?

    private var folder: URL?
    private var manifest: CaptureManifest?
    private var selector = KeyframeSelector(minTranslation: 0.02, minRotationDegrees: 6, minInterval: 0.15)
    private var startTimestamp: TimeInterval?
    private var lastDepthTimestamp: TimeInterval = -1
    private var photoInFlight = false
    private let io = DispatchQueue(label: "shapeloom.capture.io", qos: .userInitiated)
    private let ciContext = CIContext()

    static var isSupported: Bool { ARFaceTrackingConfiguration.isSupported }

    static var supportsFullHead: Bool { ARFaceTrackingConfiguration.supportsWorldTracking }

    static func makeConfiguration(for mode: ScanMode = .face) -> ARFaceTrackingConfiguration {
        let config = ARFaceTrackingConfiguration()
        if mode != .face, ARFaceTrackingConfiguration.supportsWorldTracking { config.isWorldTrackingEnabled = true }
        config.maximumNumberOfTrackedFaces = 1
        config.isLightEstimationEnabled = false
        // Prefer the highest-resolution color format for sharper photos.
        if let best = ARFaceTrackingConfiguration.supportedVideoFormats
            .max(by: { $0.imageResolution.width * $0.imageResolution.height < $1.imageResolution.width * $1.imageResolution.height }) {
            config.videoFormat = best
        }
        return config
    }

    /// Object mode: world-space point at the center of the screen when recording started.
    private var objectCenter: SIMD3<Float>?

    func start(label: String, notes: String?, referenceMM: [Float]?) throws {
        guard let frame = session?.currentFrame else { throw RecorderError.noFace }
        if mode == .object {
            guard case .normal = frame.camera.trackingState,
                  let d = frame.capturedDepthData.flatMap({ Self.centerDepth($0) }) else { throw RecorderError.noObject }
            // The object's center sits a little behind the surface we aim at.
            let p = frame.camera.transform * SIMD4<Float>(0, 0, -(d + 0.03), 1)
            objectCenter = SIMD3(p.x, p.y, p.z)
        } else {
            guard let face = Self.face(in: frame) else { throw RecorderError.noFace }
            headInWorld = face.transform
        }
        let depthSize = frame.capturedDepthData.map {
            (CVPixelBufferGetWidth($0.depthDataMap), CVPixelBufferGetHeight($0.depthDataMap))
        } ?? (640, 480)
        let folder = try RecordingStore.newRecordingFolder(label: label)
        manifest = CaptureManifest(
            createdAt: Date(), captureMode: mode.captureMode, label: label, notes: notes, referenceDimensionsMM: referenceMM,
            deviceModel: Self.deviceModel,
            imageWidth: Int(frame.camera.imageResolution.width),
            imageHeight: Int(frame.camera.imageResolution.height),
            depthWidth: depthSize.0, depthHeight: depthSize.1,
            // Head frame origin is the center of the head; the face surface is in
            // front of it. Object poses are stored relative to the object's center.
            focusPoint: mode == .object ? SIMD3(0, 0, 0) : SIMD3(0, 0, 0.06),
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

        if mode == .object {
            handleObjectFrame(frame)
            return
        }

        // Camera pose in the head's coordinate frame.
        let cameraToHead: simd_float4x4
        if let face {
            cameraToHead = face.transform.inverse * frame.camera.transform
            if mode == .fullHead { headInWorld = face.transform }
        } else if mode == .fullHead, isRecording, let head = headInWorld,
                  case .normal = frame.camera.trackingState {
            cameraToHead = head.inverse * frame.camera.transform
        } else {
            setGuidance(isRecording && mode == .fullHead
                ? "Tracking lost. Bring the phone back in front of your face for a moment."
                : "I can't see your face. Hold the phone in front of you.")
            return
        }
        let eye = SIMD3(cameraToHead.columns.3.x, cameraToHead.columns.3.y, cameraToHead.columns.3.z)
        // Distance to the head surface: from the face anchor when visible,
        // otherwise from the TrueDepth reading at the image center.
        let d = face != nil ? length(eye) : (frame.capturedDepthData.flatMap { Self.centerDepth($0) } ?? length(eye))
        if distance.map({ abs($0 - d) > 0.005 }) ?? true { distance = d }

        let turnSpeed = angularSpeed(eye: eye, time: frame.timestamp)
        if isRecording { updateCoverage(eyeInHead: eye) }
        setGuidance(Self.guidance(mode: mode, distance: d, faceVisible: face != nil, turnSpeed: turnSpeed,
                                  recording: isRecording, coverage: coverage))

        record(frame, cameraToHead: cameraToHead, eye: eye)
    }

    /// Object mode: the object stays put and the phone moves around it,
    /// screen side facing the object. Poses come from world tracking and are
    /// stored relative to the object's center (gravity-aligned, y up).
    private func handleObjectFrame(_ frame: ARFrame) {
        guard case .normal = frame.camera.trackingState else {
            setGuidance("Move slowly so tracking can catch up")
            return
        }
        let d = frame.capturedDepthData.flatMap { Self.centerDepth($0) }
        if let d, distance.map({ abs($0 - d) > 0.005 }) ?? true { distance = d }
        if (d != nil) != faceVisible { faceVisible = d != nil }

        let center = objectCenter ?? .zero
        var cameraToObject = frame.camera.transform
        cameraToObject.columns.3 -= SIMD4(center, 0)
        let eye = SIMD3(cameraToObject.columns.3.x, cameraToObject.columns.3.y, cameraToObject.columns.3.z)
        let turnSpeed = angularSpeed(eye: eye, time: frame.timestamp)

        if isRecording {
            let dir = normalize(eye)
            var c = coverage
            if asin(max(-1, min(1, dir.y))) * 180 / .pi > 50 {
                c.objectTop = true
            } else {
                let yaw = atan2(dir.x, dir.z) * 180 / .pi + 180   // 0...360
                c.objectSectors.insert(Int(yaw / 45) % 8)
            }
            if c != coverage { coverage = c }
        }
        setGuidance(Self.objectGuidance(distance: d, turnSpeed: turnSpeed, recording: isRecording, coverage: coverage))
        if isRecording { record(frame, cameraToHead: cameraToObject, eye: eye) }
    }

    static func objectGuidance(distance d: Float?, turnSpeed: Float, recording: Bool, coverage c: Coverage) -> String {
        guard let d else { return "Point the screen side of the phone at the object" }
        if d < 0.18 { return "A little farther away" }
        if d > 0.45 { return "Bring the phone a bit closer to the object" }
        if !recording { return "Good distance. Tap record, then circle slowly around the object." }
        if turnSpeed > 50 { return "Slow down a little" }
        if c.objectSectors.count < 8 { return c.objectSectors.count < 2 ? "Now walk the phone slowly around the object" : "Keep circling, \(8 - c.objectSectors.count) more sides to go" }
        if !c.objectTop { return "Now raise the phone and look down at it from above" }
        return "Got it all. Tap stop."
    }

    /// Saves depth, pose and (for keyframes) a photo for one frame.
    private func record(_ frame: ARFrame, cameraToHead: simd_float4x4, eye: SIMD3<Float>) {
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

    static func guidance(mode: ScanMode, distance d: Float, faceVisible: Bool, turnSpeed: Float,
                         recording: Bool, coverage c: Coverage) -> String {
        // Behind the head the camera sees hair, which sits a bit closer than the face surface.
        let near = faceVisible ? nearLimit : 0.15, far = faceVisible ? farLimit : 0.40
        if d < near { return "A little farther away" }
        if d > far { return "Bring the phone a bit closer" }
        if !recording {
            return mode == .face ? "Nice, that's a good distance. Tap record when you're ready."
                                 : "Nice. Tap record, then keep your head still and move the phone around it."
        }
        if turnSpeed > 70 { return "Slow down a little" }
        switch mode {
        case .face:
            let goal = Coverage.goal
            if c.turnedLeft < goal { return "Slowly turn your head to the left" }
            if c.turnedRight < goal { return "Good. Now slowly to the right" }
            if c.tiltedUp < goal * 0.6 { return "Now tilt your chin up" }
            if c.tiltedDown < goal * 0.6 { return "And tilt your chin down" }
            return "Perfect, that's everything. Tap stop."
        case .fullHead:
            if !c.sides.contains(.front) { return "Start with the phone in front of your face" }
            if !c.sides.contains(.left) { return "Keep your head still, and move the phone around to your left ear" }
            if !c.sides.contains(.back) { return "Keep going, around behind your head" }
            if !c.sides.contains(.right) { return "Now over to your right ear" }
            if !c.sides.contains(.top) { return "Last one. Hold the phone above your head, looking down" }
            return "That's the whole head. Bring the phone back to the front and tap stop."
        case .object:
            return objectGuidance(distance: d, turnSpeed: turnSpeed, recording: recording, coverage: c)
        }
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
        // Direction from the head to the camera, in head coordinates. ARKit's
        // face frame has +x toward the person's left, +y up, +z out of the face.
        let dir = normalize(eye)
        let yaw = atan2(dir.x, dir.z) * 180 / .pi      // > 0: camera on the person's left
        let pitch = asin(max(-1, min(1, dir.y))) * 180 / .pi
        var c = coverage
        // Camera on your left side means you turned your head to the right.
        c.turnedRight = max(c.turnedRight, yaw)
        c.turnedLeft = max(c.turnedLeft, -yaw)
        // Camera above your face means you tilted your chin down.
        c.tiltedDown = max(c.tiltedDown, pitch)
        c.tiltedUp = max(c.tiltedUp, -pitch)
        if pitch > 55 { c.sides.insert(.top) }
        else if abs(yaw) < 30 { c.sides.insert(.front) }
        else if yaw > 60 && yaw < 120 { c.sides.insert(.left) }
        else if yaw < -60 && yaw > -120 { c.sides.insert(.right) }
        else if abs(yaw) > 150 { c.sides.insert(.back) }
        if c != coverage { coverage = c }
    }

    /// Median TrueDepth distance in a window at the image center.
    static func centerDepth(_ depth: AVDepthData) -> Float? {
        let map = (depth.depthDataType == kCVPixelFormatType_DepthFloat32
                   ? depth : depth.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32)).depthDataMap
        CVPixelBufferLockBaseAddress(map, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(map) else { return nil }
        let w = CVPixelBufferGetWidth(map), h = CVPixelBufferGetHeight(map)
        let stride = CVPixelBufferGetBytesPerRow(map)
        var samples: [Float] = []
        for y in Swift.stride(from: h / 2 - 20, to: h / 2 + 20, by: 4) {
            let row = (base + y * stride).assumingMemoryBound(to: Float32.self)
            for x in Swift.stride(from: w / 2 - 20, to: w / 2 + 20, by: 4) where row[x] > 0.05 && row[x] < 2 {
                samples.append(row[x])
            }
        }
        guard !samples.isEmpty else { return nil }
        return samples.sorted()[samples.count / 2]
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
