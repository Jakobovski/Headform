import HeadformCore
import Foundation
#if os(macOS) && canImport(RealityKit)
import RealityKit
#endif

let usage = """
headform: reconstruct Headform recordings on a Mac.

USAGE
  headform reconstruct <recording> [--out DIR] [options]
  headform bench <dataset-folder> [--out DIR] [options]
  headform photogrammetry <recording> [--out DIR] [--detail preview|reduced|medium|full|raw]
  headform info <recording>
  headform render <mesh.ply> [--out FILE.png] [--shaded] [--closeup]

OPTIONS
  --max-dim N        fine volume resolution cap per axis (default 384)
  --min-voxel MM     smallest voxel size in millimeters (default 1)
  --stride N         use every Nth depth frame (default 1)
  --smooth N         Taubin smoothing iterations (default 4)
  --min-weight W     minimum fused weight for a surface (default 2)
  --confidence 0|1|2 lowest ARKit depth confidence to fuse (default 1)
  --keep-ground      do not cut away the table or floor
  --keep-all         keep every piece, not just the scanned head
  --no-color         skip projecting photo colors
  --no-align         use recorded poses as-is (skip ICP alignment)
  --no-fill          leave holes open (face scans fill small holes on the face,
                     whole-head scans close every hole, by default)
  --fill-holes face|head  use those hole-filling rules whatever the scan mode
  --no-eye-regions   blend every photo on the eyes too (no single-photo eye regions)
  --no-texture       vertex colors only, no photo texture (faster, for quick checks)
  --texture-size N   photo texture size in pixels per side (default 4096)
  --distortion-from R rectify depth with the lens distortion table of recording R
                     (same phone), for recordings made before it was saved

A dataset folder is any folder whose subfolders are recordings (each has a
manifest.json). `bench` writes one result folder per recording plus
summary.md and summary.json, so runs can be compared across algorithm changes.
"""

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    exit(1)
}

var args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first else { print(usage); exit(0) }
args.removeFirst()

var positional: [String] = []
var outDir: String?
var detail = "full"
var shaded = false
var closeup = false
var useTexture = true
var view: (center: SIMD3<Float>, radius: Float, yaw: [Float], pitch: Float)?
var renderSize = 768
var options = ReconstructionOptions()
options.textureSize = 4096   // same as the app
var i = 0
func value() -> String {
    i += 1
    guard i < args.count else { fail("missing value for \(args[i - 1])") }
    return args[i]
}
while i < args.count {
    switch args[i] {
    case "--out": outDir = value()
    case "--max-dim": options.maxDimension = Int(value()) ?? options.maxDimension
    case "--min-voxel": options.minVoxelSize = (Float(value()) ?? 1) / 1000
    case "--stride": options.frameStride = Int(value()) ?? 1
    case "--smooth": options.smoothingIterations = Int(value()) ?? options.smoothingIterations
    case "--min-weight": options.minWeight = Float(value()) ?? options.minWeight
    case "--confidence": options.fusion.minConfidence = UInt32(value()) ?? 1
    case "--keep-ground": options.removeGround = false
    case "--keep-all": options.isolateSubject = false
    case "--no-color": options.colorize = false
    case "--no-align": options.refinePoses = false
    case "--keep-shoulders": options.keepShoulders = true
    case "--no-fill": options.fillHoles = false
    case "--no-eye-regions": options.eyeRegions = false
    case "--fill-holes":
        // face | head: force the face or whole-head hole-filling rules.
        let v = value()
        options.holeFilling = v == "head" ? .wholeHead : .face
    case "--texture": break   // the default now; accepted for older scripts
    case "--no-texture": options.textureSize = nil
    case "--texture-size": options.textureSize = Int(value()) ?? 4096
    case "--distortion-from":
        let path = (value() as NSString).expandingTildeInPath
        guard let m = try? CaptureManifest.load(from: URL(fileURLWithPath: path)), let d = m.lensDistortion else {
            fail("no lens distortion table in \(path)/manifest.json")
        }
        options.lensDistortion = d
    case "--detail": detail = value()
    case "--shaded": shaded = true
    case "--closeup": closeup = true
    case "--vertex-colors": useTexture = false
    case "--view":
        // cx,cy,cz,radius,pitch,yaw1[,yaw2...] in meters / degrees (pitch as eye height factor)
        let v = value().split(separator: ",").compactMap { Float($0) }
        guard v.count >= 6 else { fail("--view needs cx,cy,cz,radius,pitch,yaw...") }
        view = (SIMD3(v[0], v[1], v[2]), v[3], Array(v[5...]), v[4])
    case "--size": renderSize = Int(value()) ?? 768
    case "-h", "--help": print(usage); exit(0)
    default:
        if args[i].hasPrefix("--") { fail("unknown option \(args[i])") }
        positional.append(args[i])
    }
    i += 1
}

func url(_ path: String) -> URL { URL(fileURLWithPath: (path as NSString).expandingTildeInPath) }

func reconstruct(_ recording: URL, into out: URL) throws -> ReconstructionReport {
    var lastLine = ""
    let (mesh, report) = try Reconstruction.run(recording: recording, options: options) { stage, fraction in
        let line = "  \(stage) \(Int(fraction * 100))%"
        if line != lastLine { print(line, terminator: "\r"); fflush(stdout); lastLine = line }
    }
    print("")
    try Reconstruction.export(mesh, report: report, to: out)
    #if os(macOS)
    try? MeshRenderer.render(mesh, to: out.appendingPathComponent("preview.png"))
    try? MeshRenderer.render(mesh, to: out.appendingPathComponent("preview-shaded.png"), shaded: true)
    #endif
    return report
}

func describe(_ r: ReconstructionReport) -> String {
    let size = r.sizeMM.map { String(format: "%.1f", $0) }.joined(separator: " x ")
    var s = "\(r.triangleCount) triangles, voxel \(String(format: "%.2f", r.voxelSizeMM)) mm, size \(size) mm"
    if let e = r.sizeErrorMM { s += ", size error \(String(format: "%.1f", e)) mm" }
    if let a = r.alignedFrameCount { s += ", \(a) of \(r.consideredFrameCount ?? r.frameCount) frames placed (\(r.frameCount) recorded)" }
    if let note = r.alignmentNote { s += "\nNote: \(note)" }
    return s
}

switch command {
case "reconstruct":
    guard let path = positional.first else { fail("reconstruct needs a recording folder") }
    let recording = url(path)
    let out = outDir.map(url) ?? recording.appendingPathComponent("reconstruction")
    do {
        let report = try reconstruct(recording, into: out)
        print("\(describe(report))\nWrote \(out.path)")
    } catch { fail("\(error)") }

case "bench":
    guard let path = positional.first else { fail("bench needs a dataset folder") }
    let dataset = url(path)
    let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
    let out = outDir.map(url) ?? dataset.appendingPathComponent("_results/\(stamp)")
    let recordings = ((try? FileManager.default.contentsOfDirectory(at: dataset, includingPropertiesForKeys: nil)) ?? [])
        .filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent(CaptureManifest.fileName).path) }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
    guard !recordings.isEmpty else { fail("no recordings (folders with manifest.json) in \(dataset.path)") }
    var reports: [ReconstructionReport] = []
    var rows = ["| Recording | Label | Triangles | Voxel mm | Size mm | Ref mm | Error mm | Watertight | Seconds |",
                "|---|---|---|---|---|---|---|---|---|"]
    for rec in recordings {
        print("[\(reports.count + 1)/\(recordings.count)] \(rec.lastPathComponent)")
        do {
            let r = try reconstruct(rec, into: out.appendingPathComponent(rec.lastPathComponent))
            reports.append(r)
            print("  \(describe(r))")
            let fmt: ([Float]?) -> String = { $0.map { $0.map { String(format: "%.0f", $0) }.joined(separator: "x") } ?? "" }
            rows.append("| \(r.recording) | \(r.label) | \(r.triangleCount) | \(String(format: "%.2f", r.voxelSizeMM)) | \(fmt(r.sizeMM)) | \(fmt(r.referenceMM)) | \(r.sizeErrorMM.map { String(format: "%.1f", $0) } ?? "") | \(r.watertight ? "yes" : "no") | \(String(format: "%.1f", r.stageSeconds.values.reduce(0, +))) |")
        } catch {
            print("  FAILED: \(error)")
            rows.append("| \(rec.lastPathComponent) | | failed: \(error) | | | | | | |")
        }
    }
    let errors = reports.compactMap(\.sizeErrorMM)
    if !errors.isEmpty {
        rows.append("\nMean size error over \(errors.count) recordings with reference sizes: \(String(format: "%.2f", errors.reduce(0, +) / Float(errors.count))) mm")
    }
    try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    try? rows.joined(separator: "\n").write(to: out.appendingPathComponent("summary.md"), atomically: true, encoding: .utf8)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try? encoder.encode(reports).write(to: out.appendingPathComponent("summary.json"))
    print("\nWrote \(out.path)/summary.md")

case "photogrammetry":
    #if os(macOS) && canImport(RealityKit)
    guard let path = positional.first else { fail("photogrammetry needs a recording folder") }
    let recording = url(path)
    let images = recording.appendingPathComponent("images")
    let out = outDir.map(url) ?? recording.appendingPathComponent("reconstruction")
    try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    let modelURL = out.appendingPathComponent("photogrammetry-\(detail).usdz")
    let levels: [String: PhotogrammetrySession.Request.Detail] = [
        "preview": .preview, "reduced": .reduced, "medium": .medium, "full": .full, "raw": .raw]
    guard let level = levels[detail] else { fail("unknown detail \(detail)") }
    guard PhotogrammetrySession.isSupported else { fail("Object Capture is not supported on this Mac") }
    do {
        var config = PhotogrammetrySession.Configuration()
        config.sampleOrdering = .sequential
        config.featureSensitivity = .high
        let session = try PhotogrammetrySession(input: images, configuration: config)
        try session.process(requests: [.modelFile(url: modelURL, detail: level)])
        outputs: for try await output in session.outputs {
            switch output {
            case .requestProgress(_, let fraction):
                print("  Photogrammetry \(Int(fraction * 100))%", terminator: "\r"); fflush(stdout)
            case .requestError(_, let error):
                fail("photogrammetry failed: \(error)")
            case .processingComplete:
                break outputs
            default:
                break
            }
        }
        print("\nWrote \(modelURL.path)")
    } catch { fail("\(error)") }
    #else
    fail("photogrammetry needs macOS with RealityKit")
    #endif

case "render":
    #if os(macOS)
    guard let path = positional.first else { fail("render needs a .ply file") }
    let input = url(path)
    let out = outDir.map(url) ?? input.deletingPathExtension().appendingPathExtension("png")
    do {
        try MeshRenderer.render(try MeshImporter.readPLY(input), to: out, size: renderSize, shaded: shaded, closeup: closeup,
                                useTexture: useTexture, view: view)
        print("Wrote \(out.path)")
    } catch { fail("\(error)") }
    #else
    fail("render needs macOS")
    #endif

case "holes":
    // Lists the boundary loops (holes) of a mesh: rim length and center.
    guard let path = positional.first else { fail("holes needs a .ply file") }
    do {
        var mesh = try MeshImporter.readPLY(url(path))
        print("cut \(HoleFilling.removeNonManifoldEdges(&mesh)) non-manifold triangles")
        let loops = HoleFilling.boundaryLoops(mesh)
        let rows = loops.map { loop -> (Float, SIMD3<Float>, Int) in
            let c = loop.reduce(SIMD3<Float>.zero) { $0 + mesh.positions[Int($1)] } / Float(loop.count)
            return (HoleFilling.perimeter(loop, mesh.positions) * 1000, c, loop.count)
        }.sorted { $0.0 > $1.0 }
        var directed = Set<UInt64>()
        for t in stride(from: 0, to: mesh.indices.count, by: 3) { for k in 0..<3 {
            directed.insert(UInt64(mesh.indices[t + k]) << 32 | UInt64(mesh.indices[t + (k + 1) % 3])) } }
        let boundaryEdges = directed.filter { !directed.contains(($0 & 0xffff_ffff) << 32 | $0 >> 32) }.count
        print("\(loops.count) boundary loops, \(loops.reduce(0) { $0 + $1.count }) of \(boundaryEdges) boundary edges in loops, watertight \(mesh.isWatertight)")
        for r in rows { print(String(format: "%8.1f mm  %5d edges  center %6.1f %6.1f %6.1f mm", r.0, r.2, r.1.x * 1000, r.1.y * 1000, r.1.z * 1000)) }
    } catch { fail("\(error)") }

case "info":
    guard let path = positional.first else { fail("info needs a recording folder") }
    do {
        let m = try CaptureManifest.load(from: url(path))
        let keyframes = m.frames.filter { $0.imageFile != nil }.count
        let duration = (m.frames.last?.timestamp ?? 0) - (m.frames.first?.timestamp ?? 0)
        print("""
        Label:      \(m.label)
        Recorded:   \(m.createdAt) on \(m.deviceModel)
        Frames:     \(m.frames.count) depth, \(keyframes) photos, \(String(format: "%.1f", duration)) s
        Depth:      \(m.depthWidth)x\(m.depthHeight), image \(m.imageWidth)x\(m.imageHeight)
        Reference:  \(m.referenceDimensionsMM.map { "\($0) mm" } ?? "none")
        Notes:      \(m.notes ?? "")
        """)
    } catch { fail("\(error)") }

default:
    print(usage)
    exit(1)
}
