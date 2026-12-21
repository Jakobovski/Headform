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
/// Saved per depth frame (15 Hz, whenever TrueDepth delivers): Float32
/// depth with its own calibrated intrinsics, and the pose. Sharp frames from
/// new viewpoints are also saved as HEIC photos for coloring.
final class FaceCaptureRecorder: NSObject, ObservableObject, ARSessionDelegate {
    enum RecorderError: LocalizedError {
        case noFace, noObject
        var errorDescription: String? {
            switch self {
            case .noFace: return "No face found yet. Hold the phone at arm's length, facing you."
            case .noObject: return "Tracking isn't ready yet. Move the phone very slowly for a second, then try again."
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

    /// Which regions the camera has covered, and how many separate times.
    /// Each region should be covered twice: a second pass averages out
    /// depth noise and gives the colorizer more photos to choose from.
    struct Coverage: Equatable {
        static let passes = 2
        static let goal: Float = 35

        enum Side: String, CaseIterable { case front, left, back, right, top }

        private(set) var visits: [String: Int] = [:]
        private var last: String?

        /// Counts a visit when the camera arrives in a region different from
        /// the last one it was in (so A, B, A counts A twice).
        mutating func enter(_ region: String?) {
            guard let region, region != last else { return }
            last = region
            visits[region, default: 0] += 1
        }

        func count(_ region: String) -> Int { visits[region] ?? 0 }
        func progress(_ region: String, needed: Int = passes) -> Float {
            min(1, Float(count(region)) / Float(needed))
        }

        /// First region still short of `pass` visits, checking pass 1 for all
        /// regions before pass 2.
        func nextTarget(_ regions: [String], passes: Int = Coverage.passes) -> (region: String, pass: Int)? {
            for pass in 1...passes {
                if let r = regions.first(where: { count($0) < pass }) { return (r, pass) }
            }
            return nil
        }

        static let faceRegions = ["left", "right", "up", "down"]
        static let headRegions = Side.allCases.map(\.rawValue)
        static let objectRegions = (0..<8).map { "s\($0)" }
    }

    @Published var mode: ScanMode = .face {
        didSet { if mode != oldValue, !isRecording { session?.run(Self.makeConfiguration(for: mode), options: [.resetTracking, .removeExistingAnchors]) } }
    }

    weak var session: ARSession?
    /// Full-head mode: the head's pose in world space. It is measured from
    /// the face anchor while the face is in view at the start of the
    /// recording, then locked: the face anchor is unreliable when the face is
    /// seen from the side, and invisible behind the head, while world
    /// tracking (rear camera) stays accurate all the way around. So the
    /// person keeps their head still and only the phone moves.
    private var headInWorld: simd_float4x4?
    /// Face mode: the last tracked camera-to-head pose and face anchor, used
    /// as the pose guess for frames recorded while the face anchor is lost.
    private var lastCameraToHead: simd_float4x4?
    private var lastFaceInWorld: simd_float4x4?
    private var headLocked = false
    private var headSamples: [SIMD3<Float>] = []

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
        // Face mode uses world tracking too: when the face anchor is lost at a
        // far turn, the phone's own motion still gives a pose guess (head
        // assumed still since it was last seen) for the frames recorded then.
        if ARFaceTrackingConfiguration.supportsWorldTracking { config.isWorldTrackingEnabled = true }
        config.maximumNumberOfTrackedFaces = 1
        config.isLightEstimationEnabled = false
        if let best = bestVideoFormat(ARFaceTrackingConfiguration.supportedVideoFormats) { config.videoFormat = best }
        return config
    }

    /// TrueDepth depth arrives on every 4th camera frame at 60 fps (15 Hz)
    /// but only every 5th at 30 fps (6 Hz), measured on an iPhone 16 Pro. More
    /// depth frames average down the 1.5 to 2 mm per-frame noise, which
    /// matters far more than photo resolution, so pick the fastest format.
    /// Then prefer 4:3, where depth is 640x480 (16:9 formats crop it to
    /// 640x360), then the most photo pixels.
    static func bestVideoFormat(_ formats: [ARConfiguration.VideoFormat]) -> ARConfiguration.VideoFormat? {
        func key(_ f: ARConfiguration.VideoFormat) -> (Int, Int, CGFloat) {
            let r = f.imageResolution
            let fourByThree = abs(r.width / max(r.height, 1) - 4.0 / 3.0) < 0.01 ? 1 : 0
            return (f.framesPerSecond, fourByThree, r.width * r.height)
        }
        return formats.max { key($0) < key($1) }
    }

    /// Object mode: world-space point at the center of the screen when recording started.
    private var objectCenter: SIMD3<Float>?
    /// TrueDepth frames arrive at ~15 Hz while ARKit frames arrive at 60 Hz,
    /// so most frames carry no depth. Hold the last reading briefly so the
    /// "object found" state doesn't flicker.
    private var lastObjectDepth: (value: Float, time: TimeInterval)?
    /// Last valid distance, kept even after the object is "lost", so a
    /// reading that vanished because the phone got too close can be told apart.
    private var lastValidObjectDepth: Float?
    private static let depthHoldSeconds: TimeInterval = 0.75

    func start(label: String, notes: String?, referenceMM: [Float]?) throws {
        guard let frame = session?.currentFrame else { throw RecorderError.noFace }
        if mode == .object {
            guard case .normal = frame.camera.trackingState else { throw RecorderError.noObject }
            // Use the measured distance when there is one, otherwise assume the
            // recommended 27 cm. Reconstruction finds the object on its own.
            let measured = frame.capturedDepthData.flatMap({ Self.centerDepth($0) })
                ?? lastObjectDepth.flatMap({ frame.timestamp - $0.time < 2 ? $0.value : nil })
            let d = measured.map { min(max($0, 0.15), 0.5) } ?? 0.27
            // The object's center sits a little behind the surface we aim at.
            let p = frame.camera.transform * SIMD4<Float>(0, 0, -(d + 0.03), 1)
            objectCenter = SIMD3(p.x, p.y, p.z)
        } else {
            guard let face = Self.face(in: frame) else { throw RecorderError.noFace }
            headInWorld = face.transform
            headSamples = [SIMD3(face.transform.columns.3.x, face.transform.columns.3.y, face.transform.columns.3.z)]
            headLocked = false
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
        lastCameraToHead = nil
        lastFaceInWorld = nil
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
        if mode == .fullHead, isRecording, let head = headInWorld,
           case .normal = frame.camera.trackingState {
            if !headLocked, let face {
                // Average the head position over the first frontal second.
                let toCamera = face.transform.inverse * frame.camera.transform
                let dir = normalize(SIMD3(toCamera.columns.3.x, toCamera.columns.3.y, toCamera.columns.3.z))
                if abs(atan2(dir.x, dir.z)) < 0.35 {
                    headSamples.append(SIMD3(face.transform.columns.3.x, face.transform.columns.3.y, face.transform.columns.3.z))
                    var locked = head
                    let mean = headSamples.reduce(.zero, +) / Float(headSamples.count)
                    locked.columns.3 = SIMD4(mean, 1)
                    headInWorld = locked
                }
            }
            if !headLocked && (headSamples.count >= 8 || elapsed > 1.5) { headLocked = true }
            if headLocked, let face {
                // The head drifts a little as people reach around. Whenever the
                // face is seen nearly head-on (where the anchor is reliable),
                // follow it smoothly; elsewhere keep the last good estimate.
                let toCamera = face.transform.inverse * frame.camera.transform
                let dir = normalize(SIMD3(toCamera.columns.3.x, toCamera.columns.3.y, toCamera.columns.3.z))
                if abs(atan2(dir.x, dir.z)) < 0.35 && abs(asin(max(-1, min(1, dir.y)))) < 0.35, var current = headInWorld {
                    let target = face.transform
                    current.columns.3 = current.columns.3 + 0.3 * (target.columns.3 - current.columns.3)
                    let q = simd_slerp(simd_quatf(current), simd_quatf(target), 0.3)
                    let r = simd_float3x3(q)
                    current.columns.0 = SIMD4(r.columns.0, 0)
                    current.columns.1 = SIMD4(r.columns.1, 0)
                    current.columns.2 = SIMD4(r.columns.2, 0)
                    headInWorld = current
                }
            }
            cameraToHead = (headInWorld ?? head).inverse * frame.camera.transform
        } else if let face {
            cameraToHead = face.transform.inverse * frame.camera.transform
            if mode == .fullHead { headInWorld = face.transform }
            if mode == .face { lastCameraToHead = cameraToHead; lastFaceInWorld = face.transform }
        } else {
            // While recording a face, losing sight of it at the end of a turn
            // is expected: keep the current direction prompt, and keep the
            // depth (the far turns are where the sides and ears are), flagged
            // as untracked with a pose guess for reconstruction to align.
            if isRecording && mode == .face {
                if let last = lastCameraToHead {
                    var guess = last
                    if let head = lastFaceInWorld, case .normal = frame.camera.trackingState {
                        guess = head.inverse * frame.camera.transform
                    }
                    let eye = SIMD3(guess.columns.3.x, guess.columns.3.y, guess.columns.3.z)
                    record(frame, cameraToHead: guess, eye: eye, tracked: false)
                }
                return
            }
            setGuidance(isRecording
                ? "Move the phone more slowly so tracking can catch up."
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
            setGuidance(isRecording ? "Tracking lost. Hold still and point back at the object" : "Move very slowly so tracking can catch up")
            return
        }
        var d: Float?
        if let depth = frame.capturedDepthData {
            if let measured = Self.centerDepth(depth) {
                lastObjectDepth = (measured, frame.timestamp)
                lastValidObjectDepth = measured
                d = measured
            } else if let last = lastObjectDepth, frame.timestamp - last.time < Self.depthHoldSeconds {
                d = last.value   // one empty reading isn't enough to say the object is gone
            } else {
                lastObjectDepth = nil
            }
        } else if let last = lastObjectDepth, frame.timestamp - last.time < Self.depthHoldSeconds {
            d = last.value
        }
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
                c.enter("top")
            } else {
                let yaw = atan2(dir.x, dir.z) * 180 / .pi + 180   // 0...360
                // Ignore the 5 degrees at each sector edge so jitter doesn't count as a visit.
                let inSector = yaw.truncatingRemainder(dividingBy: 45)
                if inSector > 5 && inSector < 40 { c.enter("s\(Int(yaw / 45) % 8)") }
            }
            if c != coverage { coverage = c }
        }
        setGuidance(Self.objectGuidance(turnSpeed: turnSpeed, recording: isRecording, coverage: coverage))
        if isRecording { record(frame, cameraToHead: cameraToObject, eye: eye) }
    }

    /// Object mode guidance. No distance or "object found" prompts: the
    /// center depth reading can't tell the object from the table it sits on,
    /// so those prompts were often wrong. Just pace and coverage.
    static func objectGuidance(turnSpeed: Float, recording: Bool, coverage c: Coverage) -> String {
        if !recording {
            return "Hold the phone 25 to 30 cm (10 to 12 in) from the object and make sure it's on the screen. Then tap record."
        }
        if turnSpeed > 50 { return "Slow down, move very slowly" }
        let firstLap = Coverage.objectRegions.filter { c.count($0) < 1 }.count
        let secondLap = Coverage.objectRegions.filter { c.count($0) < 2 }.count
        if firstLap > 0 {
            return firstLap > 6 ? "Move very slowly around the object, and keep it on the screen" : "Keep circling very slowly, \(firstLap) more sides to go"
        }
        if secondLap > 0 {
            return secondLap == 8 ? "That's one lap. Go around once more, very slowly." : "Keep going on the second lap, \(secondLap) more sides"
        }
        if c.count("top") < 1 { return "Now raise the phone and look down at it from above" }
        return "Got it all, twice around. Tap stop."
    }

    /// Saves depth, pose and (for keyframes) a photo for one frame.
    private func record(_ frame: ARFrame, cameraToHead: simd_float4x4, eye: SIMD3<Float>, tracked: Bool = true) {
        guard isRecording, manifest != nil, let folder else { return }
        if startTimestamp == nil { startTimestamp = frame.timestamp }
        elapsed = frame.timestamp - (startTimestamp ?? frame.timestamp)

        guard let depthData = frame.capturedDepthData,
              frame.capturedDepthDataTimestamp != lastDepthTimestamp else { return }
        lastDepthTimestamp = frame.capturedDepthDataTimestamp

        let forward = -SIMD3(cameraToHead.columns.2.x, cameraToHead.columns.2.y, cameraToHead.columns.2.z)
        // Untracked frames get no photo (its pose is only a guess), so skip
        // the sharpness pass for them too.
        let sharpness = tracked ? Self.sharpness(of: frame.capturedImage) : 0
        let isKeyframe = tracked && !photoInFlight &&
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
            depthIntrinsics: Self.depthIntrinsics(depth, width: CVPixelBufferGetWidth(map), height: CVPixelBufferGetHeight(map)),
            cameraInWorld: frame.camera.transform.flatColumns,
            faceInWorld: Self.face(in: frame)?.transform.flatColumns,
            poseTracked: tracked ? nil : false)
        manifest!.frames.append(record)
        if manifest!.lensDistortion == nil { manifest!.lensDistortion = Self.lensDistortion(depth) }
        depthFrameCount = manifest!.frames.count

        let bytes = Self.copyPlane(map)
        io.async { try? bytes.write(to: folder.appendingPathComponent(record.depthFile)) }

        if isKeyframe, let file = record.imageFile {
            photoInFlight = true
            photoCount += 1
            // Copy the camera buffer first: holding ARKit's own buffer while the
            // photo encodes starves its pool and stalls the camera preview.
            guard let copy = Self.duplicate(frame.capturedImage) else { photoInFlight = false; return }
            let image = CIImage(cvPixelBuffer: copy)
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
                                 : "Nice. Tap record, then keep the head still and move the phone slowly around it. It is easiest if someone else holds the phone."
        }
        if turnSpeed > 70 { return "Slow down, move very slowly" }
        switch mode {
        case .face:
            guard let (region, pass) = c.nextTarget(Coverage.faceRegions) else {
                return "Finish tilting all the way down, then come back to the center. You've covered everything twice, tap stop."
            }
            // A direction counts as soon as the head is partly turned, so
            // each prompt first asks to finish the current turn.
            let again = pass > 1 ? " again" : ""
            switch region {
            case "left":
                return pass > 1
                    ? "Finish tilting all the way down. Then come back to the center, and let's do it all once more: very slowly turn your head to the left again"
                    : "Very slowly turn your head all the way to the left"
            case "right": return "Keep going all the way to the left. Once you're there, turn very slowly all the way to the right\(again)"
            case "up": return "Keep going all the way to the right. Once you're there, come back to the center, then tilt your chin all the way up\(again)"
            default: return "Keep tilting all the way up. Once you're there, come back to the center, then tilt your chin all the way down\(again)"
            }
        case .fullHead:
            guard let (region, pass) = c.nextTarget(Coverage.headRegions) else {
                return "That's the whole head, twice. Bring the phone back to the front and tap stop."
            }
            if pass > 1 && region == "front" && c.count("front") == 1 {
                return "That's one lap. Now go around once more, nice and slow."
            }
            switch region {
            case "front": return "Start with the phone in front of the face"
            case "left": return pass > 1 ? "Around to the left ear again" : "Keep the head still, and very slowly move the phone around to the left ear"
            case "back": return pass > 1 ? "Behind the head again" : "Keep going, very slowly, around behind the head"
            case "right": return pass > 1 ? "And over to the right ear" : "Now over to the right ear"
            default: return pass > 1 ? "Above the head one more time" : "Hold the phone above the head, looking down"
            }
        case .object:
            return objectGuidance(turnSpeed: turnSpeed, recording: recording, coverage: c)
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
        let goal = Coverage.goal
        let region: String?
        if mode == .face {
            // Camera on your left side means you turned your head to the right;
            // camera above your face means you tilted your chin down.
            if -yaw >= goal { region = "left" }
            else if yaw >= goal { region = "right" }
            else if -pitch >= goal * 0.6 { region = "up" }
            else if pitch >= goal * 0.6 { region = "down" }
            else if abs(yaw) < 10 && abs(pitch) < 8 { region = "center" }
            else { region = nil }
        } else {
            if pitch > 55 { region = "top" }
            else if abs(yaw) < 25 { region = "front" }
            else if yaw > 65 && yaw < 115 { region = "left" }
            else if yaw < -65 && yaw > -115 { region = "right" }
            else if abs(yaw) > 155 { region = "back" }
            else { region = nil }
        }
        c.enter(region)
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

    /// The depth camera's radial lens distortion, so the reconstruction can
    /// rectify the depth maps.
    static func lensDistortion(_ depth: AVDepthData) -> LensDistortion? {
        guard let calibration = depth.cameraCalibrationData,
              let table = calibration.lensDistortionLookupTable, !table.isEmpty else { return nil }
        let values = table.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        let c = calibration.lensDistortionCenter
        let ref = calibration.intrinsicMatrixReferenceDimensions
        return LensDistortion(lookupTable: values, center: [Float(c.x), Float(c.y)],
                              referenceSize: [Float(ref.width), Float(ref.height)])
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
    /// Deep copy of a (bi-planar or single-plane) pixel buffer.
    static func duplicate(_ source: CVPixelBuffer) -> CVPixelBuffer? {
        var copy: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        guard CVPixelBufferCreate(nil, CVPixelBufferGetWidth(source), CVPixelBufferGetHeight(source),
                                  CVPixelBufferGetPixelFormatType(source), attrs, &copy) == kCVReturnSuccess,
              let copy else { return nil }
        CVPixelBufferLockBaseAddress(source, .readOnly)
        CVPixelBufferLockBaseAddress(copy, [])
        defer {
            CVPixelBufferUnlockBaseAddress(copy, [])
            CVPixelBufferUnlockBaseAddress(source, .readOnly)
        }
        if CVPixelBufferIsPlanar(source) {
            for plane in 0..<CVPixelBufferGetPlaneCount(source) {
                guard let src = CVPixelBufferGetBaseAddressOfPlane(source, plane),
                      let dst = CVPixelBufferGetBaseAddressOfPlane(copy, plane) else { return nil }
                let rows = CVPixelBufferGetHeightOfPlane(source, plane)
                let srcStride = CVPixelBufferGetBytesPerRowOfPlane(source, plane)
                let dstStride = CVPixelBufferGetBytesPerRowOfPlane(copy, plane)
                for y in 0..<rows { memcpy(dst + y * dstStride, src + y * srcStride, min(srcStride, dstStride)) }
            }
        } else {
            guard let src = CVPixelBufferGetBaseAddress(source), let dst = CVPixelBufferGetBaseAddress(copy) else { return nil }
            let rows = CVPixelBufferGetHeight(source)
            let srcStride = CVPixelBufferGetBytesPerRow(source), dstStride = CVPixelBufferGetBytesPerRow(copy)
            for y in 0..<rows { memcpy(dst + y * dstStride, src + y * srcStride, min(srcStride, dstStride)) }
        }
        return copy
    }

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
