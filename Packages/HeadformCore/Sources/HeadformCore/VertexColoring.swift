import Foundation
import simd
#if canImport(ImageIO)
import CoreGraphics
import ImageIO
#endif

/// An 8-bit RGBA image in memory.
public struct RGBAImage: Sendable {
    public var width: Int
    public var height: Int
    public var pixels: [UInt8]

    public init(width: Int, height: Int, pixels: [UInt8]) {
        self.width = width
        self.height = height
        self.pixels = pixels
    }

    /// Bilinear sample at pixel coordinates (pixel centers at +0.5).
    func sample(_ x: Float, _ y: Float) -> SIMD3<Float> {
        let fx = x - 0.5, fy = y - 0.5
        let x0 = max(0, min(width - 2, Int(fx.rounded(.down))))
        let y0 = max(0, min(height - 2, Int(fy.rounded(.down))))
        let tx = max(0, min(1, fx - Float(x0))), ty = max(0, min(1, fy - Float(y0)))
        func px(_ x: Int, _ y: Int) -> SIMD3<Float> {
            let i = 4 * (y * width + x)
            return SIMD3(Float(pixels[i]), Float(pixels[i + 1]), Float(pixels[i + 2]))
        }
        let top = px(x0, y0) * (1 - tx) + px(x0 + 1, y0) * tx
        let bottom = px(x0, y0 + 1) * (1 - tx) + px(x0 + 1, y0 + 1) * tx
        return top * (1 - ty) + bottom * ty
    }

    #if canImport(ImageIO)
    /// Decodes any ImageIO format (HEIC, JPEG, PNG), downscaled so the
    /// longer side is at most `maxDimension`. Orientation tags are ignored:
    /// pixels stay in the sensor's native layout, matching the intrinsics.
    public static func load(_ url: URL, maxDimension: Int) -> RGBAImage? {
        autoreleasepool { decode(url, maxDimension: maxDimension) }
    }

    private static func decode(_ url: URL, maxDimension: Int) -> RGBAImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDimension,
            kCGImageSourceCreateThumbnailWithTransform: false,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let w = image.width, h = image.height
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let ctx = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return drawn ? RGBAImage(width: w, height: h, pixels: pixels) : nil
    }
    #endif
}

/// Projects keyframe photos onto mesh vertices. Each view contributes only
/// where the vertex is visible (checked against that frame's depth),
/// weighted strongly toward head-on, close, sharp views so detail is not
/// averaged away.
///
/// Each vertex keeps its few best views instead of a running sum, so that
/// once all photos are in, their exposures can be evened out together and a
/// view unlike the others (a highlight, a strand, a bit of background) can
/// be told from them.
public struct ColorAccumulator {
    static let slots = 8
    /// `color.w`: 1 where the view is clear of edges, its own or a nearer thing's.
    private struct View {
        var weight: Float = 0
        var color = SIMD4<UInt8>.zero
        var photo: Int32 = -1
        var rgb: SIMD3<Float> { SIMD3(Float(color.x), Float(color.y), Float(color.z)) }
    }
    private var views: [View]
    private let vertexCount: Int
    private var photos = 0
    /// What each photo was multiplied by to match the others (after `apply`).
    public private(set) var gains: [SIMD3<Float>] = []

    public init(vertexCount: Int) {
        self.vertexCount = vertexCount
        views = Array(repeating: View(), count: vertexCount * Self.slots)
    }

    /// - Parameters:
    ///   - imageIntrinsics: fx, fy, cx, cy at `image`'s resolution.
    ///   - depthIntrinsics: fx, fy, cx, cy at `depth`'s resolution.
    ///   - quality: per-view multiplier, e.g. relative sharpness in 0...1.
    ///   - edges: where the depth ends (nil: worked out here).
    public mutating func add(mesh: ScanMesh, image: RGBAImage, imageIntrinsics k: SIMD4<Float>,
                             depth: DepthFrame, depthIntrinsics dk: SIMD4<Float>,
                             cameraToWorld: simd_float4x4, quality: Float, distortion: LensDistortion? = nil,
                             edges given: DepthEdges? = nil) {
        let worldToCamera = cameraToWorld.inverse
        let eye = SIMD3(cameraToWorld.columns.3.x, cameraToWorld.columns.3.y, cameraToWorld.columns.3.z)
        let hasNormals = mesh.normals.count == mesh.vertexCount
        let edges = given ?? DepthEdges(depth, intrinsics: dk, headDistance: simd_length(eye))
        let photo = Int32(photos), slots = Self.slots
        photos += 1
        let count = min(mesh.vertexCount, vertexCount), chunk = 8192
        views.withUnsafeMutableBufferPointer { buffer in
            nonisolated(unsafe) let views = buffer
            DispatchQueue.concurrentPerform(iterations: (count + chunk - 1) / chunk) { part in
                for v in part * chunk..<min(count, (part + 1) * chunk) {
                    let p = mesh.positions[v]
                    let pc = worldToCamera * SIMD4(p, 1)
                    let z = -pc.z
                    guard z > 0.05 else { continue }

                    // Occlusion test against the measured depth.
                    let du = dk.x * pc.x / z + dk.z, dv = -dk.y * pc.y / z + dk.w
                    guard du >= 0, dv >= 0, du < Float(depth.width), dv < Float(depth.height) else { continue }
                    let di = Int(dv) * depth.width + Int(du)
                    let measured = depth.depth[di]
                    guard measured > 0, abs(measured - z) < max(0.01, 0.025 * z) else { continue }

                    let facing = hasNormals ? dot(mesh.normals[v], normalize(eye - p)) : 1
                    guard facing > 0.2 else { continue }

                    var q = SIMD2(k.x * pc.x / z + k.z, -k.y * pc.y / z + k.w)
                    if let distortion { q = distortion.distortedPoint(q, size: SIMD2(Float(image.width), Float(image.height))) }
                    guard q.x >= 1, q.y >= 1, q.x < Float(image.width - 1), q.y < Float(image.height - 1) else { continue }

                    let f2 = facing * facing
                    var w = quality * f2 * f2 * f2 / (z * z)
                    var clear = true
                    if edges.isNearEdge(di) { w *= DepthEdges.weight; clear = false }
                    if Self.besideNearer(depth, x: Int(du), y: Int(dv), z: z, focal: dk.x) { w *= 0.001; clear = false }
                    // Replace this vertex's worst view, if this one is better.
                    var worst = v * slots
                    for s in v * slots..<(v + 1) * slots where views[s].weight < views[worst].weight { worst = s }
                    guard w > views[worst].weight else { continue }
                    let c = simd_clamp(image.sample(q.x, q.y), SIMD3(repeating: 0), SIMD3(repeating: 255)).rounded(.toNearestOrAwayFromZero)
                    views[worst] = View(weight: w, color: SIMD4(SIMD3<UInt8>(c), clear ? 1 : 0), photo: photo)
                }
            }
        }
    }

    /// One gain per photo and channel that makes the photos agree where they
    /// overlap. The phone sets exposure and white balance anew all the time:
    /// beside a window the same shirt is black in one photo and blue in the next.
    ///
    /// Solved on logarithms, so brighter and darker are alike. Each photo is
    /// also held to its own tone a little. Photos of the same place settle
    /// that among themselves; but around the head, from window side to lamp
    /// side, the tone follows what the phone made of each, rather than one
    /// white balance for all of it.
    static let ownTone: Float = 0.2
    private func solveGains() -> [SIMD3<Float>] {
        guard photos > 1 else { return [SIMD3<Float>](repeating: .one, count: photos) }
        var gains = [SIMD3<Float>](repeating: .zero, count: photos)
        let step = max(1, vertexCount / 40000), slots = Self.slots
        // The views worth comparing: (photo, log color) in runs, one per vertex.
        var photo: [Int] = [], color: [SIMD3<Float>] = [], runs: [Range<Int>] = []
        for v in stride(from: 0, to: vertexCount, by: step) {
            let own = v * slots..<(v + 1) * slots, first = photo.count
            // The best view's weight sets the scale: poor views say little.
            let best = own.reduce(Float(0)) { max($0, views[$1].weight) }
            for s in own where views[s].weight > 0.1 * best {
                let c: SIMD3<Float> = views[s].rgb
                let m: Float = c.max()
                guard m > 20, m < 245 else { continue }
                photo.append(Int(views[s].photo))
                color.append(SIMD3<Float>(logf(c.x + 4), logf(c.y + 4), logf(c.z + 4)))
            }
            if photo.count > first + 1 {
                runs.append(first..<photo.count)
            } else {
                photo.removeLast(photo.count - first)
                color.removeLast(color.count - first)
            }
        }
        var counts = [Float](repeating: 0, count: photos)
        for i in photo { counts[i] += 1 }
        for _ in 0..<100 {
            var pull = [SIMD3<Float>](repeating: .zero, count: photos), weight = [Float](repeating: 0, count: photos)
            for run in runs {
                var mean = SIMD3<Float>.zero
                for j in run { mean += color[j] + gains[photo[j]] }
                mean /= Float(run.count)
                for j in run {
                    let off: SIMD3<Float> = mean - color[j] - gains[photo[j]]
                    let far: Float = simd_reduce_max(simd_abs(off)) / 0.15
                    let w: Float = 1 / (1 + far * far)   // odd ones count little
                    pull[photo[j]] += off * w
                    weight[photo[j]] += w
                }
            }
            var change: Float = 0
            for i in 0..<photos where weight[i] > 0 {
                // One operation a line: CI's older compiler gives up on more.
                let seen: Float = weight[i]
                let keep: Float = seen * Self.ownTone
                let now: SIMD3<Float> = gains[i]
                let own: SIMD3<Float> = now * keep
                let total: Float = seen + keep
                let rest: SIMD3<Float> = pull[i] - own
                let d: SIMD3<Float> = rest / total
                gains[i] += d
                change = max(change, simd_reduce_max(simd_abs(d)))
            }
            if change < 0.002 { break }
        }
        return gains.map { g -> SIMD3<Float> in
            let factor = SIMD3<Float>(expf(g.x), expf(g.y), expf(g.z))
            return simd_clamp(factor, SIMD3<Float>(repeating: 0.4), SIMD3<Float>(repeating: 2.5))
        }
    }

    /// Takes the seams out of blended colors. Next to where one photo ends,
    /// neighboring vertices were colored by different photos, and what still
    /// differs between those shows as an edge that isn't there. Yet most
    /// neighbors share a photo, and that knows the true step from one to the
    /// other. So: the colors whose steps match those best, while staying
    /// near the blend (a screened Poisson equation, solved with conjugate
    /// gradients). Vertices not in `use` are left alone.
    private func level(_ blend: [SIMD3<Float>], use: [Bool], mesh: ScanMesh) -> [SIMD3<Float>] {
        let n = blend.count, slots = Self.slots
        let (offsets, neighbors) = mesh.vertexAdjacency()
        /// How firmly the blend holds: steps win within about 1/sqrt of this many vertices.
        let hold: Float = 0.0005
        // Right side: hold * blend + sum of the steps to each neighbor.
        var b = blend.map { $0 * hold }, diagonal = [Float](repeating: hold, count: n)
        var linked = [Bool](repeating: false, count: neighbors.count)
        func step(_ i: Int, _ j: Int) -> SIMD3<Float>? {
            var c: [(SIMD3<Float>, Float)] = []
            for s in i * slots..<(i + 1) * slots where views[s].weight > 0 {
                for t in j * slots..<(j + 1) * slots where views[t].weight > 0 && views[t].photo == views[s].photo {
                    let d: SIMD3<Float> = views[s].rgb - views[t].rgb
                    c.append((d * gains[Int(views[s].photo)], min(views[s].weight, views[t].weight)))
                }
            }
            guard !c.isEmpty else { return nil }
            var sum = SIMD3<Float>.zero, total: Float = 0
            for (d, w) in c { sum += d * w; total += w }
            return sum / total
        }
        b.withUnsafeMutableBufferPointer { bb in diagonal.withUnsafeMutableBufferPointer { db in linked.withUnsafeMutableBufferPointer { lb in
            nonisolated(unsafe) let (b, diagonal, linked) = (bb, db, lb)
            Self.parallel(n) { i in
                guard use[i] else { return }
                for k in offsets[i]..<offsets[i + 1] {
                    let j = Int(neighbors[k])
                    guard use[j], let d = step(i, j) else { continue }
                    b[i] += d; diagonal[i] += 1; linked[k] = true
                }
            }
        } } }
        func apply(_ x: [SIMD3<Float>], _ out: inout [SIMD3<Float>]) {
            out.withUnsafeMutableBufferPointer { ob in
                nonisolated(unsafe) let out = ob
                Self.parallel(n) { i in
                    var s = x[i] * diagonal[i]
                    for k in offsets[i]..<offsets[i + 1] where linked[k] { s -= x[Int(neighbors[k])] }
                    out[i] = s
                }
            }
        }
        var x = blend, ax = blend
        apply(x, &ax)
        var r = (0..<n).map { b[$0] - ax[$0] }
        var z = (0..<n).map { r[$0] / diagonal[$0] }, p = z
        func dots(_ a: [SIMD3<Float>], _ b: [SIMD3<Float>]) -> SIMD3<Double> {
            var s = SIMD3<Double>.zero
            for i in 0..<n { s += SIMD3<Double>(a[i] * b[i]) }
            return s
        }
        var rz = dots(r, z)
        let start = rz.sum()
        for _ in 0..<150 where rz.min() > 1e-9 * max(start, 1e-9) {
            apply(p, &ax)
            let alpha = SIMD3<Float>(rz / dots(p, ax))
            for i in 0..<n { x[i] += alpha * p[i]; r[i] -= alpha * ax[i]; z[i] = r[i] / diagonal[i] }
            let next = dots(r, z), beta = SIMD3<Float>(next / rz)
            rz = next
            for i in 0..<n { p[i] = z[i] + beta * p[i] }
        }
        return x
    }

    private static func parallel(_ count: Int, _ body: (Int) -> Void) {
        let chunk = 8192
        nonisolated(unsafe) let body = body
        DispatchQueue.concurrentPerform(iterations: (count + chunk - 1) / chunk) { part in
            for i in part * chunk..<min(count, (part + 1) * chunk) { body(i) }
        }
    }

    /// Whether something clearly nearer is a few millimeters away: beside it the
    /// photo may show that instead (the nose tip over the lip, from above).
    static func besideNearer(_ depth: DepthFrame, x: Int, y: Int, z: Float, focal: Float) -> Bool {
        let limit = max(0.01, 0.025 * z)
        let reach = max(4, min(16, 0.004 * focal / z)) / 2
        for dy in -2...2 {
            for dx in -2...2 {
                let u = x + Int((Float(dx) * reach).rounded()), v = y + Int((Float(dy) * reach).rounded())
                guard u >= 0, v >= 0, u < depth.width, v < depth.height else { continue }
                let d = depth.depth[v * depth.width + u]
                if d > 0, d < z - limit { return true }
            }
        }
        return false
    }

    /// Vertices whose color is worth keeping: some photo saw them well clear
    /// of any edge. The others are better colored from around them.
    public func trusted() -> [Bool] {
        (0..<vertexCount).map { v in
            (v * Self.slots..<(v + 1) * Self.slots).contains { views[$0].weight > 0 && views[$0].color.w == 1 }
        }
    }

    /// Whether any photo saw vertex `v`.
    public func isObserved(_ v: Int) -> Bool { v < vertexCount && (v * Self.slots..<(v + 1) * Self.slots).contains { views[$0].weight > 0 } }

    /// Repaints face regions (the eyes) from their reference photo, fading
    /// into the blended colors toward each region's edge. `image(frame)`
    /// loads a reference photo with its intrinsics, depth and pose.
    public static func paintRegions(_ regions: [FaceRegion], on mesh: inout ScanMesh,
                                    view: (Int) -> (image: RGBAImage, k: SIMD4<Float>, depth: DepthFrame,
                                                    dk: SIMD4<Float>, cameraToWorld: simd_float4x4,
                                                    distortion: LensDistortion?)?) {
        guard mesh.colors.count == mesh.vertexCount else { return }
        var photo = [SIMD3<Float>?](repeating: nil, count: mesh.vertexCount)
        for region in regions {
            guard let v = view(region.referenceFrame) else { continue }
            let worldToCamera = v.cameraToWorld.inverse
            let size = SIMD2(Float(v.image.width), Float(v.image.height))
            for i in 0..<mesh.vertexCount where photo[i] == nil {
                guard region.weight(mesh.positions[i]) > 0 else { continue }
                let pc = worldToCamera * SIMD4(mesh.positions[i], 1)
                let z = -pc.z
                guard z > 0.05 else { continue }
                let du = v.dk.x * pc.x / z + v.dk.z, dv = -v.dk.y * pc.y / z + v.dk.w
                guard du >= 0, dv >= 0, du < Float(v.depth.width), dv < Float(v.depth.height) else { continue }
                // No depth on the eye itself is normal (see TextureBaker); a different depth is not.
                let measured = v.depth.depth[Int(dv) * v.depth.width + Int(du)]
                if measured > 0, abs(measured - z) > max(0.01, 0.025 * z) { continue }
                var q = SIMD2(v.k.x * pc.x / z + v.k.z, -v.k.y * pc.y / z + v.k.w)
                if let d = v.distortion { q = d.distortedPoint(q, size: size) }
                guard q.x >= 1, q.y >= 1, q.x < size.x - 1, q.y < size.y - 1 else { continue }
                photo[i] = v.image.sample(q.x, q.y)
            }
        }
        let blend = mesh.colors.map { Optional(SIMD3<Float>($0)) }
        let out = FaceRegions.composite(regions, positions: mesh.positions, photo: photo, blend: blend)
        for i in 0..<mesh.vertexCount where photo[i] != nil {
            guard let c = out[i] else { continue }
            let k = simd_clamp(c, SIMD3(repeating: 0), SIMD3(repeating: 255))
            mesh.colors[i] = SIMD3(UInt8(k.x.rounded()), UInt8(k.y.rounded()), UInt8(k.z.rounded()))
        }
    }

    /// Writes blended colors; vertices no view saw keep their color.
    public mutating func apply(to mesh: inout ScanMesh) {
        if mesh.colors.count != mesh.vertexCount {
            mesh.colors = Array(repeating: SIMD3(200, 200, 200), count: mesh.vertexCount)
        }
        gains = solveGains()
        let use = trusted(), count = min(mesh.vertexCount, vertexCount)
        var blend = mesh.colors.map { SIMD3<Float>($0) }
        for v in 0..<count {
            var c: [(SIMD3<Float>, Float)] = []
            for s in v * Self.slots..<(v + 1) * Self.slots where views[s].weight > 0 {
                let x = views[s]
                c.append((x.rgb * gains[Int(x.photo)], x.weight))
            }
            guard !c.isEmpty else { continue }
            // Start from the view the others agree with most, then average
            // the views around it.
            var center = c[0].0, least = Float.infinity
            for a in c {
                let far = c.reduce(Float(0)) { $0 + simd_distance($1.0, a.0) * $1.1 }
                if far < least { least = far; center = a.0 }
            }
            for _ in 0..<3 {
                var sum = SIMD3<Float>.zero, total: Float = 0
                for (x, w) in c {
                    let d = simd_distance_squared(x, center) / (30 * 30)
                    let r = w / (1 + d * d)
                    sum += x * r; total += r
                }
                center = sum / max(total, 1e-20)
            }
            blend[v] = center
        }
        if count == mesh.vertexCount {
            let leveled = level(blend, use: use, mesh: mesh)
            // Steps add up; no vertex should end up beyond what its photos show.
            for v in 0..<count where use[v] {
                var low = blend[v], high = blend[v]
                for s in v * Self.slots..<(v + 1) * Self.slots where views[s].weight > 0 && views[s].color.w == 1 {
                    let x: SIMD3<Float> = views[s].rgb * gains[Int(views[s].photo)]
                    low = simd_min(low, x); high = simd_max(high, x)
                }
                let room = (high + 10) * 0.25
                blend[v] = simd_clamp(leveled[v], low - room, high + room)
            }
        }
        for v in 0..<count where isObserved(v) {
            let k = simd_clamp(blend[v], SIMD3(repeating: 0), SIMD3(repeating: 255))
            mesh.colors[v] = SIMD3(UInt8(k.x.rounded()), UInt8(k.y.rounded()), UInt8(k.z.rounded()))
        }
    }
}

#if canImport(ImageIO)
import UniformTypeIdentifiers

extension RGBAImage {
    /// Encodes as JPEG (quality 0...1) or PNG (quality nil).
    public var cgImage: CGImage? {
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    public func encoded(jpegQuality: Double? = 0.9) -> Data? {
        let data = NSMutableData()
        let type = (jpegQuality == nil ? UTType.png : UTType.jpeg).identifier as CFString
        guard let cg = cgImage,
              let dest = CGImageDestinationCreateWithData(data, type, 1, nil) else { return nil }
        var props: [CFString: Any] = [:]
        if let q = jpegQuality { props[kCGImageDestinationLossyCompressionQuality] = q }
        CGImageDestinationAddImage(dest, cg, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }
}
#endif
