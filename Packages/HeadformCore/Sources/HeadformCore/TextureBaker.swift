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
    }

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
        func packed(_ a: [SIMD3<Float>]) -> MTLBuffer? {
            var flat = [Float](); flat.reserveCapacity(a.count * 3)
            for v in a { flat.append(v.x); flat.append(v.y); flat.append(v.z) }
            return flat.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: max($0.count, 16), options: .storageModeShared) }
        }
        guard let p = packed(texels.position), let n = packed(texels.normal),
              let a = device.makeBuffer(length: max(count, 1) * 16, options: .storageModeShared),
              let m = device.makeBuffer(length: max(count, 1) * 4, options: .storageModeShared)
        else { throw BakeError.outOfMemory }
        memset(a.contents(), 0, a.length); memset(m.contents(), 0, m.length)
        var ref = [Float](); ref.reserveCapacity(count * 4)
        for c in texels.color { ref += [Float(c.x) / 255, Float(c.y) / 255, Float(c.z) / 255, 0] }
        guard let r = ref.withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!, length: max($0.count, 16), options: .storageModeShared) })
        else { throw BakeError.outOfMemory }
        positions = p; normals = n; accum = a; maxWeight = m; reference = r
    }

    /// Adds one view. Pass 0 needs no image (it only measures weights).
    public func add(pass: Int, image: RGBAImage?, imageIntrinsics k: SIMD4<Float>, imageSize: SIMD2<Int>,
                    depth: DepthFrame, depthIntrinsics dk: SIMD4<Float>, cameraToWorld: simd_float4x4,
                    distortion: LensDistortion?, quality: Float, gain: SIMD3<Float> = .one) {
        let w = imageSize.x, h = imageSize.y
        var u = Uniforms(worldToCamera: cameraToWorld.inverse, k: k, dk: dk,
                         eye: SIMD4(cameraToWorld.columns.3.x, cameraToWorld.columns.3.y, cameraToWorld.columns.3.z, 1),
                         imageSize: SIMD2(UInt32(w), UInt32(h)),
                         depthSize: SIMD2(UInt32(depth.width), UInt32(depth.height)),
                         distortion: .zero,
                         params: SIMD4(quality, settings.facingPower, settings.borderPixels, settings.keepRatio),
                         gain: SIMD4(gain, 1), count: UInt32(count), pass: UInt32(pass), minFacing: settings.minFacing,
                         sigma: settings.consensusSigma)
        var lut: [Float] = [0, 0]
        if let d = distortion, d.lookupTable.count >= 2, d.center.count == 2, d.referenceSize.count == 2 {
            let size = SIMD2(Float(w), Float(h))
            let c = SIMD2(d.center[0], d.center[1]) * size / SIMD2(d.referenceSize[0], d.referenceSize[1])
            let rMax = simd_length(simd_max(c, size - c))
            u.distortion = SIMD4(c.x, c.y, rMax, Float(d.lookupTable.count))
            lut = d.lookupTable
        }
        guard let cmd = queue.makeCommandBuffer(), let enc = cmd.makeComputeCommandEncoder(),
              let depthBuf = depth.depth.withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!, length: $0.count) }),
              let lutBuf = lut.withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!, length: $0.count) })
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
        enc.setTexture(texture, index: 0)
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
        waitUntilCompleted()
        let a = accum.contents().bindMemory(to: SIMD4<Float>.self, capacity: count)
        return (0..<count).map { i in
            let v = a[i]
            return v.w > 0 ? SIMD3(v.x, v.y, v.z) / v.w * 255 : nil
        }
    }

    /// Per-channel gain that brings one photo's exposure and white balance
    /// in line with the vertex colors (an average over every view, so
    /// photos that came out brighter or darker don't leave patches).
    public static func exposureGain(mesh: ScanMesh, image: RGBAImage, imageIntrinsics k: SIMD4<Float>,
                                    depth: DepthFrame, depthIntrinsics dk: SIMD4<Float>,
                                    cameraToWorld: simd_float4x4, distortion: LensDistortion?) -> SIMD3<Float> {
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
            var q = SIMD2(k.x * pc.x / z + k.z, -k.y * pc.y / z + k.w)
            if let distortion { q = distortion.distortedPoint(q, size: size) }
            guard q.x > 20, q.y > 20, q.x < size.x - 20, q.y < size.y - 20 else { continue }
            let c = image.sample(q.x, q.y)
            let m = SIMD3<Float>(mesh.colors[v])
            // Skip clipped highlights and near-black (hair, nostrils): no exposure information.
            guard c.max() < 245, m.max() < 245, c.min() > 25, m.min() > 25 else { continue }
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
    };

    kernel void bakeView(device const float* positions [[buffer(0)]],
                         device const float* normals [[buffer(1)]],
                         device float4* accum [[buffer(2)]],
                         device float* maxWeight [[buffer(3)]],
                         device const float* depth [[buffer(4)]],
                         device const float* lut [[buffer(5)]],
                         constant Uniforms& u [[buffer(6)]],
                         device const float4* reference [[buffer(7)]],
                         texture2d<float> image [[texture(0)]],
                         uint id [[thread_position_in_grid]]) {
        if (id >= u.count) return;
        float3 p = float3(positions[3 * id], positions[3 * id + 1], positions[3 * id + 2]);
        float3 n = float3(normals[3 * id], normals[3 * id + 1], normals[3 * id + 2]);
        float4 pc = u.worldToCamera * float4(p, 1);
        float z = -pc.z;
        if (z < 0.05) return;
        float facing = dot(n, normalize(u.eye.xyz - p));
        if (facing < u.minFacing) return;

        // Occlusion: the point must agree with what this frame measured.
        float du = u.dk.x * pc.x / z + u.dk.z, dv = -u.dk.y * pc.y / z + u.dk.w;
        if (du < 0 || dv < 0 || du >= float(u.depthSize.x) || dv >= float(u.depthSize.y)) return;
        float measured = depth[uint(dv) * u.depthSize.x + uint(du)];
        if (!(measured > 0) || fabs(measured - z) > max(0.008, 0.02 * z)) return;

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
        if (u.pass == 0) {
            maxWeight[id] = max(maxWeight[id], w);
            return;
        }
        float best = maxWeight[id];
        if (best <= 0) return;
        float keep = u.params.w;
        float f = w / best;
        float wt = w * clamp((f - 0.6 * keep) / (0.4 * keep), 0.0, 1.0);
        if (wt <= 0) return;
        constexpr sampler s(coord::pixel, filter::linear, address::clamp_to_edge);
        float3 color = image.sample(s, q).rgb * u.gain.rgb;
        if (u.sigma > 0) {
            float3 d = color - reference[id].rgb;
            wt *= max(exp(-dot(d, d) / (2 * u.sigma * u.sigma * 3)), 0.02);
        }
        accum[id] += float4(color * wt, wt);
    }
    """
}
#endif
