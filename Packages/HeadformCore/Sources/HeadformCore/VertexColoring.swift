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
public struct ColorAccumulator {
    private var sums: [SIMD3<Float>]
    private var weights: [Float]

    public init(vertexCount: Int) {
        sums = Array(repeating: .zero, count: vertexCount)
        weights = Array(repeating: 0, count: vertexCount)
    }

    /// - Parameters:
    ///   - imageIntrinsics: fx, fy, cx, cy at `image`'s resolution.
    ///   - depthIntrinsics: fx, fy, cx, cy at `depth`'s resolution.
    ///   - quality: per-view multiplier, e.g. relative sharpness in 0...1.
    public mutating func add(mesh: ScanMesh, image: RGBAImage, imageIntrinsics k: SIMD4<Float>,
                             depth: DepthFrame, depthIntrinsics dk: SIMD4<Float>,
                             cameraToWorld: simd_float4x4, quality: Float, distortion: LensDistortion? = nil) {
        let worldToCamera = cameraToWorld.inverse
        let eye = SIMD3(cameraToWorld.columns.3.x, cameraToWorld.columns.3.y, cameraToWorld.columns.3.z)
        let hasNormals = mesh.normals.count == mesh.vertexCount
        for v in 0..<min(mesh.vertexCount, sums.count) {
            let p = mesh.positions[v]
            let pc = worldToCamera * SIMD4(p, 1)
            let z = -pc.z
            guard z > 0.05 else { continue }

            // Occlusion test against the measured depth.
            let du = dk.x * pc.x / z + dk.z, dv = -dk.y * pc.y / z + dk.w
            guard du >= 0, dv >= 0, du < Float(depth.width), dv < Float(depth.height) else { continue }
            let measured = depth.depth[Int(dv) * depth.width + Int(du)]
            guard measured > 0, abs(measured - z) < max(0.01, 0.025 * z) else { continue }

            let facing = hasNormals ? dot(mesh.normals[v], normalize(eye - p)) : 1
            guard facing > 0.2 else { continue }

            var q = SIMD2(k.x * pc.x / z + k.z, -k.y * pc.y / z + k.w)
            if let distortion { q = distortion.distortedPoint(q, size: SIMD2(Float(image.width), Float(image.height))) }
            let iu = q.x, iv = q.y
            guard iu >= 1, iv >= 1, iu < Float(image.width - 1), iv < Float(image.height - 1) else { continue }

            let f2 = facing * facing
            var w = quality * f2 * f2 * f2 / (z * z)
            let color = image.sample(iu, iv)
            if Self.nearEdge(depth, x: Int(du), y: Int(dv), z: z) {
                if color.min() > 130 { continue }   // a window or bright wall, not the head
                w *= 0.02
            }
            if Self.besideNearer(depth, x: Int(du), y: Int(dv), z: z) { w *= 0.001 }
            sums[v] += color * w
            weights[v] += w
        }
    }

    /// Whether the surface ends within a few pixels: missing depth or
    /// something well behind it. There the photo mixes in the background
    /// (a bright window through the edge of the hair), so such a view only
    /// counts where no better one exists.
    static func nearEdge(_ depth: DepthFrame, x: Int, y: Int, z: Float) -> Bool {
        var off = 0
        for dy in stride(from: -6, through: 6, by: 3) {
            for dx in stride(from: -6, through: 6, by: 3) {
                let u = x + dx, v = y + dy
                guard u >= 0, v >= 0, u < depth.width, v < depth.height else { continue }
                let d = depth.depth[v * depth.width + u]
                if !(d > 0) || d > z + 0.05 { off += 1 }
            }
        }
        return off >= 6
    }

    /// Whether something clearly nearer is a few pixels away: beside it the
    /// photo may show that instead (the nose tip over the lip, from above).
    static func besideNearer(_ depth: DepthFrame, x: Int, y: Int, z: Float) -> Bool {
        let limit = max(0.01, 0.025 * z)
        for dy in stride(from: -4, through: 4, by: 2) {
            for dx in stride(from: -4, through: 4, by: 2) {
                let u = x + dx, v = y + dy
                guard u >= 0, v >= 0, u < depth.width, v < depth.height else { continue }
                let d = depth.depth[v * depth.width + u]
                if d > 0, d < z - limit { return true }
            }
        }
        return false
    }

    /// Whether any photo saw vertex `v`.
    public func isObserved(_ v: Int) -> Bool { v < weights.count && weights[v] > 0 }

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
    public func apply(to mesh: inout ScanMesh) {
        if mesh.colors.count != mesh.vertexCount {
            mesh.colors = Array(repeating: SIMD3(200, 200, 200), count: mesh.vertexCount)
        }
        for v in 0..<min(mesh.vertexCount, sums.count) where weights[v] > 0 {
            let c = simd_clamp(sums[v] / weights[v], SIMD3(repeating: 0), SIMD3(repeating: 255))
            mesh.colors[v] = SIMD3(UInt8(c.x.rounded()), UInt8(c.y.rounded()), UInt8(c.z.rounded()))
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
