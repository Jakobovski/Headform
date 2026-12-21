#if canImport(Metal)
import Foundation
import Metal
import simd

/// Bakes a color texture from the recorded photos, on the GPU.
///
/// Every covered texel has a 3D point and normal (TextureAtlas.rasterize).
/// For each photo the texel's point is projected into the image (with the
/// lens distortion the photo was taken with), checked against that frame's
/// depth so hidden points don't pick up the wrong surface, and weighted by
/// how head-on, close and far from the image border the view is.
///
/// Two passes: the first finds each texel's best view weight; the second
/// blends only views close to the best one. Blending a few good views
/// stays sharp; averaging everything that saw a point would smear eyelashes
/// and lip edges by the ~1-2 mm residual pose error.
public final class TextureBaker {
    public struct Settings: Sendable {
        /// Head-on preference: weight ~ cos(angle)^facingPower.
        public var facingPower: Float = 6
        /// Views below this share of the texel's best weight are left out.
        public var keepRatio: Float = 0.5
        /// Fade views out within this many pixels of the image border.
        public var borderPixels: Float = 40
        /// Smallest cos(angle) a view may have.
        public var minFacing: Float = 0.25
        /// Views whose color is far from the all-view average at that point
        /// (a highlight, a blink, a misaligned edge) lose weight; spread
        /// in 0...1 color units. 0 turns this off.
        public var consensusSigma: Float = 0.12
        public init() {}
    }

    struct Uniforms {
        var worldToCamera: simd_float4x4
        var k: SIMD4<Float>
        var dk: SIMD4<Float>
        var eye: SIMD4<Float>
        var imageSize: SIMD2<UInt32>
        var depthSize: SIMD2<UInt32>
        var distortion: SIMD4<Float>   // center x, center y, rMax, lut count (0: none)
        var params: SIMD4<Float>       // quality, facing power, border px, keep ratio
        var gain: SIMD4<Float>
        var count: UInt32
        var pass: UInt32
        var minFacing: Float
        var sigma: Float
        var hasEdges: UInt32 = 0
        var referenceMask: UInt32 = 0
        var regionCount: UInt32 = 0
        var hasGainMap: UInt32 = 0
        // Per region (up to 2): center, then across/up/forward with 1/radius in w.
        var r0c = SIMD4<Float>.zero, r0x = SIMD4<Float>.zero, r0y = SIMD4<Float>.zero, r0z = SIMD4<Float>.zero
        var r1c = SIMD4<Float>.zero, r1x = SIMD4<Float>.zero, r1y = SIMD4<Float>.zero, r1z = SIMD4<Float>.zero
    }

    /// Regions painted from their reference photo (at most two: the eyes).
    public var regions: [FaceRegion] = []

    public let count: Int
    public var settings: Settings
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private let positions: MTLBuffer
    private let normals: MTLBuffer
    private let accum: MTLBuffer
    private let maxWeight: MTLBuffer
    private let reference: MTLBuffer
    /// Face regions: the reference photo's color (rgb, 1), kept apart from the blend.
    private let regionAccum: MTLBuffer
    private var pending: [MTLCommandBuffer] = []

    public enum BakeError: Error { case noMetalDevice, outOfMemory, shaderFailed(String) }

    public init(texels: TextureAtlas.Texels, settings: Settings = .init(),
                device: MTLDevice? = MTLCreateSystemDefaultDevice()) throws {
        guard let device, let queue = device.makeCommandQueue() else { throw BakeError.noMetalDevice }
        self.device = device; self.queue = queue; self.settings = settings
        count = texels.index.count
        do {
            let library = try device.makeLibrary(source: Self.shaderSource, options: nil)
            pipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "bakeView")!)
        } catch { throw BakeError.shaderFailed("\(error)") }
        func buffer(_ bytes: Int) -> MTLBuffer? { device.makeBuffer(length: max(bytes, 16), options: .storageModeShared) }
        func packed(_ a: [SIMD3<Float>]) -> MTLBuffer? {
            guard let b = buffer(a.count * 12) else { return nil }
            let out = b.contents().bindMemory(to: Float.self, capacity: max(a.count * 3, 1))
            for (i, v) in a.enumerated() { out[3 * i] = v.x; out[3 * i + 1] = v.y; out[3 * i + 2] = v.z }
            return b
        }
        guard let p = packed(texels.position), let n = packed(texels.normal), let a = buffer(count * 16),
              let m = buffer(count * 4), let r = buffer(count * 4), let ra = buffer(count * 8)
        else { throw BakeError.outOfMemory }
        memset(a.contents(), 0, a.length); memset(m.contents(), 0, m.length); memset(ra.contents(), 0, ra.length)
        let ref = r.contents().bindMemory(to: SIMD4<UInt8>.self, capacity: max(count, 1))
        for (i, c) in texels.color.enumerated() { ref[i] = SIMD4(c, 0) }
        positions = p; normals = n; accum = a; maxWeight = m; reference = r; regionAccum = ra
    }

    /// Adds one view. Pass 0 needs no image (it only measures weights).
    public func add(pass: Int, image: RGBAImage?, imageIntrinsics k: SIMD4<Float>, imageSize: SIMD2<Int>,
                    depth: DepthFrame, depthIntrinsics dk: SIMD4<Float>, cameraToWorld: simd_float4x4,
                    distortion: LensDistortion?, quality: Float, gain: SIMD3<Float> = .one, gainMap: GainMap? = nil, edgeGainMap: GainMap? = nil,
                    frameIndex: Int? = nil, edges: DepthEdges? = nil) {
        autoreleasepool {
            encode(pass: pass, image: image, imageIntrinsics: k, imageSize: imageSize, depth: depth, depthIntrinsics: dk,
                   cameraToWorld: cameraToWorld, distortion: distortion, quality: quality, gain: gain, gainMap: gainMap, edgeGainMap: edgeGainMap,
                   frameIndex: frameIndex, edges: edges)
        }
    }

    private func encode(pass: Int, image: RGBAImage?, imageIntrinsics k: SIMD4<Float>, imageSize: SIMD2<Int>,
                        depth: DepthFrame, depthIntrinsics dk: SIMD4<Float>, cameraToWorld: simd_float4x4,
                        distortion: LensDistortion?, quality: Float, gain: SIMD3<Float>, gainMap: GainMap?, edgeGainMap: GainMap?,
                        frameIndex: Int?, edges: DepthEdges?) {
        let w = imageSize.x, h = imageSize.y
        var u = Uniforms(worldToCamera: cameraToWorld.inverse, k: k, dk: dk,
                         eye: SIMD4(cameraToWorld.columns.3.x, cameraToWorld.columns.3.y, cameraToWorld.columns.3.z, 1),
                         imageSize: SIMD2(UInt32(w), UInt32(h)),
                         depthSize: SIMD2(UInt32(depth.width), UInt32(depth.height)),
                         distortion: .zero,
                         params: SIMD4(quality, settings.facingPower, settings.borderPixels, settings.keepRatio),
                         gain: SIMD4(gain, 1), count: UInt32(count), pass: UInt32(pass), minFacing: settings.minFacing,
                         sigma: settings.consensusSigma)
        let rs = Array(regions.prefix(2))
        u.regionCount = UInt32(rs.count)
        for (i, r) in rs.enumerated() {
            if r.referenceFrame == frameIndex { u.referenceMask |= 1 << UInt32(i) }
            let c = SIMD4(r.center, 0), x = SIMD4(r.across, 1 / r.radii.x)
            let y = SIMD4(r.up, 1 / r.radii.y), z = SIMD4(r.forward, 1 / r.radii.z)
            if i == 0 { u.r0c = c; u.r0x = x; u.r0y = y; u.r0z = z } else { u.r1c = c; u.r1x = x; u.r1y = y; u.r1z = z }
        }
        if let edges, edges.width == depth.width, edges.height == depth.height { u.hasEdges = 1 }
        var lut: [Float] = [0, 0]
        if let d = distortion, d.lookupTable.count >= 2, d.center.count == 2, d.referenceSize.count == 2 {
            let size = SIMD2(Float(w), Float(h))
            let c = SIMD2(d.center[0], d.center[1]) * size / SIMD2(d.referenceSize[0], d.referenceSize[1])
            let rMax = simd_length(simd_max(c, size - c))
            u.distortion = SIMD4(c.x, c.y, rMax, Float(d.lookupTable.count))
            lut = d.lookupTable
        }
        func gainTexture(_ map: GainMap?) -> MTLTexture? {
            guard pass == 1, let map else { return nil }
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: map.width, height: map.height, mipmapped: false)
            desc.usage = .shaderRead
            let texture = device.makeTexture(descriptor: desc)
            map.gains.map { SIMD4<Float16>(SIMD4($0, 1)) }.withUnsafeBytes {
                texture?.replace(region: MTLRegionMake2D(0, 0, map.width, map.height), mipmapLevel: 0,
                                 withBytes: $0.baseAddress!, bytesPerRow: map.width * 8)
            }
            return texture
        }
        let innerGains = gainTexture(gainMap), edgeGains = gainTexture(edgeGainMap)
        if innerGains != nil { u.hasGainMap |= 1 }
        if edgeGains != nil { u.hasGainMap |= 2 }
        guard let cmd = queue.makeCommandBuffer(), let enc = cmd.makeComputeCommandEncoder(),
              let depthBuf = depth.depth.withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!, length: $0.count) }),
              let lutBuf = lut.withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!, length: $0.count) }),
              let edgeBuf = (edges?.bits ?? [0, 0, 0, 0]).withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!, length: $0.count) })
        else { return }
        var texture: MTLTexture?
        if pass == 1, let image {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: image.width, height: image.height, mipmapped: false)
            desc.usage = .shaderRead
            texture = device.makeTexture(descriptor: desc)
            image.pixels.withUnsafeBytes {
                texture?.replace(region: MTLRegionMake2D(0, 0, image.width, image.height), mipmapLevel: 0,
                                 withBytes: $0.baseAddress!, bytesPerRow: image.width * 4)
            }
        }
        enc.setComputePipelineState(pipeline)
        enc.setBuffer(positions, offset: 0, index: 0)
        enc.setBuffer(normals, offset: 0, index: 1)
        enc.setBuffer(accum, offset: 0, index: 2)
        enc.setBuffer(maxWeight, offset: 0, index: 3)
        enc.setBuffer(depthBuf, offset: 0, index: 4)
        enc.setBuffer(lutBuf, offset: 0, index: 5)
        enc.setBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 6)
        enc.setBuffer(reference, offset: 0, index: 7)
        enc.setBuffer(regionAccum, offset: 0, index: 8)
        enc.setBuffer(edgeBuf, offset: 0, index: 9)
        enc.setTexture(texture, index: 0)
        if let innerGains { enc.setTexture(innerGains, index: 1) }
        if let edgeGains { enc.setTexture(edgeGains, index: 2) }
        let tg = MTLSize(width: min(256, pipeline.maxTotalThreadsPerThreadgroup), height: 1, depth: 1)
        enc.dispatchThreads(MTLSize(width: max(count, 1), height: 1, depth: 1), threadsPerThreadgroup: tg)
        enc.endEncoding()
        cmd.commit()
        pending.append(cmd)
        if pending.count >= 4 { waitUntilCompleted() }
    }

    public func waitUntilCompleted() {
        for c in pending { c.waitUntilCompleted() }
        pending.removeAll()
    }

    /// Blended color per texel (0...255), or nil where no photo saw it.
    public func colors() -> [SIMD3<Float>?] {
        var out = [SIMD3<Float>?](repeating: nil, count: count)
        forEachColor { out[$0] = $1 }
        return out
    }

    /// Calls `body` with every texel's color (0...255; nil where no photo saw
    /// it), without holding a second copy of them all.
    public func forEachColor(_ body: (Int, SIMD3<Float>?) -> Void) {
        waitUntilCompleted()
        let a = accum.contents().bindMemory(to: SIMD4<Float>.self, capacity: count)
        let ref = regionAccum.contents().bindMemory(to: SIMD4<Float16>.self, capacity: count)
        let pos = positions.contents().bindMemory(to: Float.self, capacity: 3 * count)
        let best = maxWeight.contents().bindMemory(to: Float.self, capacity: count)
        let usual = reference.contents().bindMemory(to: SIMD4<UInt8>.self, capacity: count)
        // The all-view average has a small say too: next to nothing where the
        // photos agree with it, but enough to outvote a lone photo that doesn't.
        let say: Float = settings.consensusSigma > 0 ? 0.03 : 0
        func blend(_ i: Int) -> SIMD3<Float>? {
            guard a[i].w > 0 else { return nil }
            let w = say * best[i], u = SIMD3(Float(usual[i].x), Float(usual[i].y), Float(usual[i].z))
            return (SIMD3(a[i].x, a[i].y, a[i].z) * 255 + u * w) / (a[i].w + w)
        }
        // In a face region, crossfade from the (color-matched) reference photo to the blend.
        let inside = regions.isEmpty ? [] : (0..<count).filter { ref[$0].w > 0 }
        let mixed = FaceRegions.composite(regions, positions: inside.map { SIMD3(pos[3 * $0], pos[3 * $0 + 1], pos[3 * $0 + 2]) },
                                          photo: inside.map { SIMD3(Float(ref[$0].x), Float(ref[$0].y), Float(ref[$0].z)) * 255 },
                                          blend: inside.map(blend))
        var k = 0
        for i in 0..<count {
            if k < inside.count, inside[k] == i { body(i, mixed[k]); k += 1 } else { body(i, blend(i)) }
        }
    }

    /// Per-channel gains over the image, on a coarse grid.
    public struct GainMap: Sendable {
        public var width: Int
        public var height: Int
        public var gains: [SIMD3<Float>]
    }

    /// Brings one photo's tone in line with the vertex colors (an average
    /// over every view) place by place. The phone tone-maps each photo
    /// locally, and shine moves with the view, so a single gain leaves the
    /// photo too bright here and too dark there, and the texture changes
    /// tone where the blend goes from one photo to the next. The map only
    /// carries what is wider than about a centimeter; detail stays the photo's.
    /// `atEdges`: for painting near the end of the surface, so counting it in.
    public static func gainMap(mesh: ScanMesh, image: RGBAImage, imageIntrinsics k: SIMD4<Float>,
                               depth: DepthFrame, depthIntrinsics dk: SIMD4<Float>,
                               cameraToWorld: simd_float4x4, distortion: LensDistortion?, global: SIMD3<Float>,
                               edges: DepthEdges? = nil, atEdges: Bool = false) -> GainMap? {
        guard mesh.colors.count == mesh.vertexCount, mesh.normals.count == mesh.vertexCount else { return nil }
        let w = 60, h = max(8, 60 * image.height / image.width)
        let size = SIMD2(Float(image.width), Float(image.height))
        let toCell = SIMD2(Float(w), Float(h)) / size
        let worldToCamera = cameraToWorld.inverse
        let eye = SIMD3(cameraToWorld.columns.3.x, cameraToWorld.columns.3.y, cameraToWorld.columns.3.z)
        var photo = [SIMD4<Float>](repeating: .zero, count: w * h), model = photo
        let step = max(1, mesh.vertexCount / 80000)
        for v in stride(from: 0, to: mesh.vertexCount, by: step) {
            let p = mesh.positions[v]
            let pc = worldToCamera * SIMD4(p, 1)
            let z = -pc.z
            guard z > 0.05 else { continue }
            let facing = dot(mesh.normals[v], normalize(eye - p))
            guard facing > 0.25 else { continue }
            let du = Int(dk.x * pc.x / z + dk.z), dv = Int(-dk.y * pc.y / z + dk.w)
            guard du >= 0, dv >= 0, du < depth.width, dv < depth.height else { continue }
            let measured = depth.depth[dv * depth.width + du]
            guard measured > 0, abs(measured - z) < max(0.008, 0.02 * z) else { continue }
            if let edges, !atEdges, edges.isNearEdge(dv * depth.width + du) { continue }
            var q = SIMD2(k.x * pc.x / z + k.z, -k.y * pc.y / z + k.w)
            if let distortion { q = distortion.distortedPoint(q, size: size) }
            guard q.x > 1, q.y > 1, q.x < size.x - 1, q.y < size.y - 1 else { continue }
            let c = image.sample(q.x, q.y), m = SIMD3<Float>(mesh.colors[v])
            // Clipped highlights carry no tone; dark hair and nostrils do.
            guard c.max() < 252, m.max() < 252 else { continue }
            let i = min(h - 1, Int(q.y * toCell.y)) * w + min(w - 1, Int(q.x * toCell.x))
            photo[i] += SIMD4(c + 4, 1) * facing; model[i] += SIMD4(m + 4, 1) * facing
        }
        func blur(_ a: [SIMD4<Float>]) -> [SIMD4<Float>] {
            let kernel: [Float] = [0.06, 0.24, 0.4, 0.24, 0.06]
            var b = a
            for y in 0..<h { for x in 0..<w {
                var s = SIMD4<Float>.zero
                for o in -2...2 where x + o >= 0 && x + o < w { s += a[y * w + x + o] * kernel[o + 2] }
                b[y * w + x] = s
            } }
            var c = b
            for y in 0..<h { for x in 0..<w {
                var s = SIMD4<Float>.zero
                for o in -2...2 where y + o >= 0 && y + o < h { s += b[(y + o) * w + x] * kernel[o + 2] }
                c[y * w + x] = s
            } }
            return c
        }
        photo = blur(blur(photo)); model = blur(blur(model))
        // Where little was measured, lean on the whole photo's gain.
        let prior: Float = 0.2
        let gains = (0..<w * h).map { i -> SIMD3<Float> in
            let p = photo[i], m = model[i]
            let mean = p.w > 0 ? SIMD3(p.x, p.y, p.z) / p.w : SIMD3(repeating: 100)
            let g = (SIMD3(m.x, m.y, m.z) + mean * global * prior) / (SIMD3(p.x, p.y, p.z) + mean * prior)
            return simd_clamp(g, SIMD3(repeating: 0.4), SIMD3(repeating: 2.5))
        }
        return GainMap(width: w, height: h, gains: gains)
    }

    /// Per-channel gain that brings one photo's exposure and white balance
    /// in line with the vertex colors (an average over every view, so
    /// photos that came out brighter or darker don't leave patches).
    public static func exposureGain(mesh: ScanMesh, image: RGBAImage, imageIntrinsics k: SIMD4<Float>,
                                    depth: DepthFrame, depthIntrinsics dk: SIMD4<Float>,
                                    cameraToWorld: simd_float4x4, distortion: LensDistortion?,
                                    edges: DepthEdges? = nil) -> SIMD3<Float> {
        guard mesh.colors.count == mesh.vertexCount, mesh.normals.count == mesh.vertexCount else { return .one }
        let worldToCamera = cameraToWorld.inverse
        let eye = SIMD3(cameraToWorld.columns.3.x, cameraToWorld.columns.3.y, cameraToWorld.columns.3.z)
        let size = SIMD2(Float(image.width), Float(image.height))
        let step = max(1, mesh.vertexCount / 30000)
        var sumImage = SIMD3<Float>.zero, sumMesh = SIMD3<Float>.zero
        var n = 0
        for v in stride(from: 0, to: mesh.vertexCount, by: step) {
            let p = mesh.positions[v]
            let pc = worldToCamera * SIMD4(p, 1)
            let z = -pc.z
            guard z > 0.05, dot(mesh.normals[v], normalize(eye - p)) > 0.6 else { continue }
            let du = Int(dk.x * pc.x / z + dk.z), dv = Int(-dk.y * pc.y / z + dk.w)
            guard du >= 0, dv >= 0, du < depth.width, dv < depth.height else { continue }
            let measured = depth.depth[dv * depth.width + du]
            guard measured > 0, abs(measured - z) < max(0.008, 0.02 * z) else { continue }
            if let edges, edges.isNearEdge(dv * depth.width + du) { continue }
            var q = SIMD2(k.x * pc.x / z + k.z, -k.y * pc.y / z + k.w)
            if let distortion { q = distortion.distortedPoint(q, size: size) }
            guard q.x > 20, q.y > 20, q.x < size.x - 20, q.y < size.y - 20 else { continue }
            let c = image.sample(q.x, q.y)
            let m = SIMD3<Float>(mesh.colors[v])
            // Skip clipped highlights and near-black (hair, nostrils): no exposure information.
            guard c.max() < 245, m.max() < 245, c.max() > 35, m.max() > 35 else { continue }
            sumImage += c; sumMesh += m; n += 1
        }
        guard n > 300 else { return .one }
        return simd_clamp(sumMesh / sumImage, SIMD3(repeating: 0.6), SIMD3(repeating: 1.6))
    }

    static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct Uniforms {
        float4x4 worldToCamera;
        float4 k;
        float4 dk;
        float4 eye;
        uint2 imageSize;
        uint2 depthSize;
        float4 distortion;
        float4 params;
        float4 gain;
        uint count;
        uint pass;
        float minFacing;
        float sigma;
        uint hasEdges;
        uint referenceMask;
        uint regionCount;
        uint hasGainMap;
        float4 region[8];
    };

    // 1 in a region's core, 0 outside it (FaceRegion.weight).
    static float regionWeight(float3 p, constant float4* r) {
        float3 d = p - r[0].xyz;
        float l = length(float3(dot(d, r[1].xyz) * r[1].w, dot(d, r[2].xyz) * r[2].w, dot(d, r[3].xyz) * r[3].w));
        return 1 - smoothstep(0.5, 1.0, l);
    }

    kernel void bakeView(device const float* positions [[buffer(0)]],
                         device const float* normals [[buffer(1)]],
                         device float4* accum [[buffer(2)]],
                         device float* maxWeight [[buffer(3)]],
                         device const float* depth [[buffer(4)]],
                         device const float* lut [[buffer(5)]],
                         constant Uniforms& u [[buffer(6)]],
                         device const uchar4* reference [[buffer(7)]],
                         device half4* regionAccum [[buffer(8)]],
                         device const uint* edges [[buffer(9)]],
                         texture2d<float> image [[texture(0)]],
                         texture2d<float> gainMap [[texture(1)]],
                         texture2d<float> edgeGainMap [[texture(2)]],
                         uint id [[thread_position_in_grid]]) {
        if (id >= u.count) return;
        float3 p = float3(positions[3 * id], positions[3 * id + 1], positions[3 * id + 2]);
        float3 n = float3(normals[3 * id], normals[3 * id + 1], normals[3 * id + 2]);
        float4 pc = u.worldToCamera * float4(p, 1);
        float z = -pc.z;
        if (z < 0.05) return;
        float facing = dot(n, normalize(u.eye.xyz - p));
        if (facing < u.minFacing) return;

        // Face regions: their reference photo is kept apart (regionAccum)
        // and crossfaded with the blend when colors are read.
        bool isReference = false;
        for (uint i = 0; i < u.regionCount; i++) {
            if (((u.referenceMask >> i) & 1) && regionWeight(p, &u.region[4 * i]) > 0) isReference = true;
        }

        // Occlusion: the point must agree with what this frame measured.
        // TrueDepth often measures nothing on the eye itself (the pupil and
        // wet surface swallow the infrared); the reference photo still paints there.
        float du = u.dk.x * pc.x / z + u.dk.z, dv = -u.dk.y * pc.y / z + u.dk.w;
        if (du < 0 || dv < 0 || du >= float(u.depthSize.x) || dv >= float(u.depthSize.y)) return;
        uint di = uint(dv) * u.depthSize.x + uint(du);
        float measured = depth[di];
        bool noDepth = !(measured > 0);
        float limit = max(0.008, 0.02 * z), off = fabs(measured - z);
        if (noDepth) { if (!isReference || u.pass == 0) return; }
        else if (off > limit) return;

        // Pinhole projection, then where the lens actually put that point.
        float2 q = float2(u.k.x * pc.x / z + u.k.z, -u.k.y * pc.y / z + u.k.w);
        uint lutCount = uint(u.distortion.w);
        if (lutCount >= 2) {
            float2 c = u.distortion.xy;
            float2 v = q - c;
            float r = length(v);
            float mag;
            if (r < u.distortion.z) {
                float x = r * float(lutCount - 1) / u.distortion.z;
                uint i = min(uint(x), lutCount - 2);
                float f = x - float(i);
                mag = (1 - f) * lut[i] + f * lut[i + 1];
            } else {
                mag = lut[lutCount - 1];
            }
            q = c + v * (1 + mag);
        }
        float2 size = float2(u.imageSize);
        float border = min(min(q.x, q.y), min(size.x - q.x, size.y - q.y));
        if (border < 1) return;
        float w = u.params.x * pow(facing, u.params.y) / (z * z) * smoothstep(0.0, u.params.z, border);
        // Fade toward the occlusion limit, so a view doesn't end in a hard edge.
        if (!noDepth) w *= max(1 - smoothstep(0.4, 1.0, off / limit), 0.001);
        // Near where the surface ends the photo may show what is behind (see
        // DepthEdges): only where no view does better, and then toned to the
        // colors around it, so that its strands show but not what is behind.
        bool atEdge = u.hasEdges && ((edges[di >> 5] >> (di & 31)) & 1);
        if (atEdge) w *= 0.02;
        // Right beside something nearer (the nose tip over the lip, seen from
        // above) the photo may show that instead: likewise only where
        // nothing better did, and toned.
        float reach = clamp(0.004 * u.dk.x / z, 4.0, 16.0) / 2;
        bool beside = false;
        for (int dy = -2; dy <= 2 && !beside; dy++) for (int dx = -2; dx <= 2; dx++) {
            int2 t = int2(floor(float2(du, dv) + float2(dx, dy) * reach));
            if (any(t < 0) || t.x >= int(u.depthSize.x) || t.y >= int(u.depthSize.y)) continue;
            float m = depth[uint(t.y) * u.depthSize.x + uint(t.x)];
            if (m > 0 && m < z - limit) { beside = true; break; }
        }
        if (beside) { w *= 0.001; atEdge = true; }
        if (u.pass == 0) {
            maxWeight[id] = max(maxWeight[id], w);
            return;
        }
        constexpr sampler s(coord::pixel, filter::linear, address::clamp_to_edge);
        if (isReference) regionAccum[id] = half4(float4(image.sample(s, q).rgb * u.gain.rgb, 1));
        if (noDepth) return;
        float best = maxWeight[id];
        if (best <= 0) return;
        float keep = u.params.w;
        float f = w / best;
        float wt = w * clamp((f - 0.6 * keep) / (0.4 * keep), 0.0, 1.0);
        if (wt <= 0) return;
        float3 gain = u.gain.rgb;
        if (u.hasGainMap & (atEdge ? 2 : 1)) {
            constexpr sampler g(coord::normalized, filter::linear, address::clamp_to_edge);
            gain = atEdge ? edgeGainMap.sample(g, q / size).rgb : gainMap.sample(g, q / size).rgb;
        }
        float3 color = image.sample(s, q).rgb * gain;
        // Not to be trusted fully: half its detail, half the colors around it.
        if (atEdge) color = mix(color, float3(reference[id].rgb) / 255, 0.5);
        if (u.sigma > 0) {
            float3 d = color - float3(reference[id].rgb) / 255;
            wt *= max(exp(-dot(d, d) / (2 * u.sigma * u.sigma * 3)), 0.02);
        }
        accum[id] += float4(color * wt, wt);
    }
    """
}
#endif
