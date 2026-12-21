import ARKit
import CoreImage
import ImageIO
import ShapeloomCore
import UIKit
import simd

/// Rear-LiDAR capture for bigger objects (roughly shoe-sized up to furniture).
/// Records an ARKit session to disk for offline reconstruction:
/// LiDAR depth + confidence at ~15 Hz with camera poses, plus sharp
/// keyframe photos spread over viewpoints.
///
/// Delegate callbacks arrive on the main thread; file writing happens on a
/// background queue so the camera never stalls. At most one photo is being
/// encoded at a time, so ARKit's frame pool is never starved.
final class LiDARCaptureRecorder: NSObject, ObservableObject, ARSessionDelegate {
    enum RecorderError: LocalizedError {
        case noDepth
        var errorDescription: String? { "No LiDAR depth yet. Point the camera at the object and try again." }
    }

    @Published private(set) var isRecording = false
    @Published private(set) var depthFrameCount = 0
    @Published private(set) var photoCount = 0
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var trackingHint: String? = "Move the phone very slowly to start tracking"
    @Published private(set) var centerDistance: Float?
    /// What to tell the user right now (shown on screen and spoken).
    @Published private(set) var guidance = "Point the camera at the object"
    /// Which of 8 compass directions around the object the phone has been in.
    @Published private(set) var sectors: Set<Int> = []

    weak var session: ARSession?
    /// Record every Nth depth frame (ARKit delivers 60 Hz).
    var depthStride = 4

    private var folder: URL?
    private var manifest: CaptureManifest?
    private var selector = KeyframeSelector()
    private var frameCounter = 0
    private var startTimestamp: TimeInterval?
    private var photoInFlight = false
    private let io = DispatchQueue(label: "shapeloom.capture.io", qos: .userInitiated)
    private let ciContext = CIContext()

    func start(label: String, notes: String?, referenceMM: [Float]?) throws {
        guard let frame = session?.currentFrame, let depth = frame.sceneDepth else { throw RecorderError.noDepth }
        let focus = Self.focusPoint(frame: frame, depth: depth)
        let folder = try RecordingStore.newRecordingFolder(label: label)
        manifest = CaptureManifest(
            createdAt: Date(), label: label, notes: notes, referenceDimensionsMM: referenceMM,
            deviceModel: Self.deviceModel,
            imageWidth: Int(frame.camera.imageResolution.width),
            imageHeight: Int(frame.camera.imageResolution.height),
            depthWidth: CVPixelBufferGetWidth(depth.depthMap),
            depthHeight: CVPixelBufferGetHeight(depth.depthMap),
            focusPoint: focus,
            groundHeight: Self.groundHeight(frame: frame, below: focus))
        self.folder = folder
        selector = KeyframeSelector()
        frameCounter = 0
        startTimestamp = nil
        depthFrameCount = 0
        photoCount = 0
        elapsed = 0
        sectors = []
        isRecording = true
        UIApplication.shared.isIdleTimerDisabled = true
    }

    /// Stops and flushes everything to disk. Returns the recording folder.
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
        updateHint(frame)
        updateGuidance(frame)
        guard isRecording, manifest != nil, let folder, let depth = frame.sceneDepth else { return }
        frameCounter += 1
        if startTimestamp == nil { startTimestamp = frame.timestamp }
        elapsed = frame.timestamp - (startTimestamp ?? frame.timestamp)
        guard case .normal = frame.camera.trackingState else { return }

        let transform = frame.camera.transform
        let position = SIMD3(transform.columns.3.x, transform.columns.3.y, transform.columns.3.z)
        let forward = -SIMD3(transform.columns.2.x, transform.columns.2.y, transform.columns.2.z)
        let sharpness = Self.sharpness(of: frame.capturedImage)
        let isKeyframe = !photoInFlight &&
            selector.consider(position: position, forward: forward, sharpness: sharpness, time: frame.timestamp)
        guard isKeyframe || frameCounter % depthStride == 0 else { return }

        let index = manifest!.frames.count
        let name = String(format: "%06d", index)
        let k = frame.camera.intrinsics
        let record = CaptureFrame(
            index: index, timestamp: frame.timestamp,
            cameraToWorld: transform.flatColumns,
            intrinsics: [k[0][0], k[1][1], k[2][0], k[2][1]],
            depthFile: "depth/\(name).f32", confidenceFile: "depth/\(name).conf",
            imageFile: isKeyframe ? "images/\(name).heic" : nil,
            sharpness: sharpness)
        manifest!.frames.append(record)
        depthFrameCount = manifest!.frames.count

        let depthData = Self.copyPlane(depth.depthMap)
        let confData = depth.confidenceMap.map { Self.copyPlane($0) }
        io.async {
            try? depthData.write(to: folder.appendingPathComponent(record.depthFile))
            try? confData?.write(to: folder.appendingPathComponent(record.confidenceFile))
        }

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

        // Periodic manifest checkpoint so a crash loses little.
        if index % 150 == 149, let snapshot = manifest {
            io.async { try? snapshot.save(to: folder) }
        }
    }

    // MARK: - Guidance

    private func updateGuidance(_ frame: ARFrame) {
        let text: String
        if let hint = trackingHint {
            text = hint
        } else if let d = centerDistance, d < 0.25 {
            text = "Step back a little"
        } else if let d = centerDistance, d > 1.6 {
            text = "Move closer to the object"
        } else if !isRecording {
            text = "Aim the crosshair at the object, then tap record"
        } else if let focus = manifest?.focus {
            let p = frame.camera.transform.columns.3
            let v = SIMD3(p.x, p.y, p.z) - focus
            let yaw = atan2(v.x, v.z) * 180 / .pi + 180
            sectors.insert(Int(yaw / 45) % 8)
            text = sectors.count < 8
                ? (sectors.count < 2 ? "Walk very slowly around the object" : "Keep going around, \(8 - sectors.count) more sides")
                : "That's all the way around. Get some shots from higher up, then tap stop."
        } else {
            text = "Walk very slowly around the object"
        }
        if text != guidance { guidance = text }
    }

    // MARK: - Helpers

    private func updateHint(_ frame: ARFrame) {
        let hint: String?
        switch frame.camera.trackingState {
        case .normal: hint = nil
        case .notAvailable: hint = "Tracking unavailable"
        case .limited(.excessiveMotion): hint = "Slow down, move very slowly"
        case .limited(.insufficientFeatures): hint = "Not enough detail or light"
        case .limited(.initializing): hint = "Move the phone very slowly to start tracking"
        case .limited(.relocalizing): hint = "Relocalizing"
        case .limited: hint = "Tracking limited"
        }
        if hint != trackingHint { trackingHint = hint }
        if frame.timestamp.truncatingRemainder(dividingBy: 0.25) < 0.02, let depth = frame.sceneDepth {
            centerDistance = Self.centerDepth(depth.depthMap)
        }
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

    /// Copies a single-plane pixel buffer into tightly packed bytes.
    static func copyPlane(_ buffer: CVPixelBuffer) -> Data {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let srcStride = CVPixelBufferGetBytesPerRow(buffer)
        let bytesPerPixel = CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_DepthFloat32 ? 4 : 1
        let rowLength = width * bytesPerPixel
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return Data() }
        var data = Data(count: rowLength * height)
        data.withUnsafeMutableBytes { dst in
            for y in 0..<height {
                memcpy(dst.baseAddress! + y * rowLength, base + y * srcStride, rowLength)
            }
        }
        return data
    }

    /// Median depth in a small window at the image center.
    static func centerDepth(_ depthMap: CVPixelBuffer) -> Float? {
        CVPixelBufferLockBaseAddress(depthMap, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(depthMap, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(depthMap) else { return nil }
        let w = CVPixelBufferGetWidth(depthMap), h = CVPixelBufferGetHeight(depthMap)
        let stride = CVPixelBufferGetBytesPerRow(depthMap)
        var samples: [Float] = []
        for y in (h / 2 - 6)..<(h / 2 + 6) {
            let row = (base + y * stride).assumingMemoryBound(to: Float32.self)
            for x in (w / 2 - 6)..<(w / 2 + 6) where row[x] > 0.05 && row[x] < 5 {
                samples.append(row[x])
            }
        }
        guard !samples.isEmpty else { return nil }
        return samples.sorted()[samples.count / 2]
    }

    /// World point under the screen-center crosshair.
    static func focusPoint(frame: ARFrame, depth: ARDepthData) -> SIMD3<Float> {
        let d = centerDepth(depth.depthMap) ?? 0.4
        let w = Float(CVPixelBufferGetWidth(depth.depthMap)), h = Float(CVPixelBufferGetHeight(depth.depthMap))
        let s = w / Float(frame.camera.imageResolution.width)
        let k = frame.camera.intrinsics
        let fx = k[0][0] * s, fy = k[1][1] * s, cx = k[2][0] * s, cy = k[2][1] * s
        let camera = SIMD4<Float>((w / 2 - cx) / fx * d, -(h / 2 - cy) / fy * d, -d, 1)
        let world = frame.camera.transform * camera
        return SIMD3(world.x, world.y, world.z)
    }

    /// Highest horizontal plane ARKit found below the focus point.
    static func groundHeight(frame: ARFrame, below point: SIMD3<Float>) -> Float? {
        frame.anchors
            .compactMap { $0 as? ARPlaneAnchor }
            .filter { $0.alignment == .horizontal }
            .map { $0.transform.columns.3.y }
            .filter { $0 < point.y - 0.01 }
            .max()
    }

    static var deviceModel: String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}
