#if canImport(Metal)
import Foundation
import Metal
import simd

/// Dense TSDF volume fused on the GPU (Curless & Levoy 1996 / KinectFusion
/// style weighted running average). Runs the same on iPhone and Mac.
///
/// The shader is compiled from source at runtime, so the package builds
/// with plain `swift build` and needs no metallib step.
public final class MetalTSDFVolume: @unchecked Sendable {
    public struct Settings: Sendable {
        /// Lowest ARKit confidence used (0 low, 1 medium, 2 high).
        public var minConfidence: UInt32 = 1
        public var minDepth: Float = 0.1
        public var maxDepth: Float = 1.5
        /// Caps accumulated weight so the average keeps adapting.
        public var maxWeight: Float = 128
        /// Rejects "flying pixels": depth jumps in the 3x3 neighborhood larger
        /// than this fraction of the depth.
        public var edgeThreshold: Float = 0.04
        /// Weight samples by cos² of the angle between the surface (normal
        /// from the depth neighborhood) and the viewing ray: grazing views
        /// are noisy and smear detail sideways.
        public var angleWeighting = false
        /// Weight falls with depth squared (TrueDepth noise grows with
        /// z²) instead of 1/z.
        public var depthSquaredFalloff = false
        /// Interpolate depth bilinearly when the 2x2 neighbors agree.
        public var bilinearDepth = false
        public init() {}
    }

    public let dimension: Int
    public let voxelSize: Float
    public let origin: SIMD3<Float>
    public let truncation: Float
    public var settings: Settings

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private let voxelBuffer: MTLBuffer
    public private(set) var integratedFrames = 0

    public enum FusionError: Error { case noMetalDevice, outOfMemory, shaderFailed(String) }

    public init(dimension: Int, voxelSize: Float, origin: SIMD3<Float>, truncation: Float,
                settings: Settings = Settings(), device: MTLDevice? = MTLCreateSystemDefaultDevice()) throws {
        guard let device, let queue = device.makeCommandQueue() else { throw FusionError.noMetalDevice }
        self.device = device
        self.queue = queue
        self.dimension = dimension
        self.voxelSize = voxelSize
        self.origin = origin
        self.truncation = truncation
        self.settings = settings
        do {
            let library = try device.makeLibrary(source: Self.shaderSource, options: nil)
            pipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "integrateDepth")!)
        } catch {
            throw FusionError.shaderFailed("\(error)")
        }
        let length = dimension * dimension * dimension * MemoryLayout<UInt16>.stride * 2
        guard let buffer = device.makeBuffer(length: length, options: .storageModeShared) else {
            throw FusionError.outOfMemory
        }
        memset(buffer.contents(), 0, length)
        voxelBuffer = buffer
    }

    /// Fuses one depth frame. Work is queued on the GPU; call
    /// `waitUntilCompleted()` before reading the volume.
    public func integrate(_ frame: DepthFrame, cameraToWorld: simd_float4x4, depthIntrinsics k: SIMD4<Float>,
                          frameWeight: Float = 1) {
        // Metal hands out autoreleased objects that keep the frame's buffers
        // alive; on a background thread nothing else would free them.
        autoreleasepool { encode(frame, cameraToWorld: cameraToWorld, depthIntrinsics: k, frameWeight: frameWeight) }
    }

    private func encode(_ frame: DepthFrame, cameraToWorld: simd_float4x4, depthIntrinsics k: SIMD4<Float>, frameWeight: Float) {
        guard let cmd = queue.makeCommandBuffer(), let enc = cmd.makeComputeCommandEncoder(),
              let depthBuf = frame.depth.withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!, length: $0.count) }),
              let confBuf = frame.confidence.withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!, length: $0.count) })
        else { return }
        var u = FusionUniforms(
            worldToCamera: cameraToWorld.inverse,
            intrinsics: k,
            originAndVoxel: SIMD4(origin, voxelSize),
            truncation: truncation, maxWeight: settings.maxWeight,
            minDepth: settings.minDepth, maxDepth: settings.maxDepth,
            dimension: UInt32(dimension), width: UInt32(frame.width), height: UInt32(frame.height),
            minConfidence: settings.minConfidence,
            edgeThreshold: settings.edgeThreshold, frameWeight: frameWeight,
            flags: (settings.angleWeighting ? 1 : 0) | (settings.depthSquaredFalloff ? 2 : 0) | (settings.bilinearDepth ? 4 : 0),
            pad2: 0)
        enc.setComputePipelineState(pipeline)
        enc.setBuffer(voxelBuffer, offset: 0, index: 0)
        enc.setBuffer(depthBuf, offset: 0, index: 1)
        enc.setBuffer(confBuf, offset: 0, index: 2)
        enc.setBytes(&u, length: MemoryLayout<FusionUniforms>.stride, index: 3)
        let tg = MTLSize(width: 8, height: 8, depth: max(1, min(8, pipeline.maxTotalThreadsPerThreadgroup / 64)))
        enc.dispatchThreads(MTLSize(width: dimension, height: dimension, depth: dimension), threadsPerThreadgroup: tg)
        enc.endEncoding()
        cmd.commit()
        integratedFrames += 1
    }

    public func waitUntilCompleted() {
        autoreleasepool {
            let cmd = queue.makeCommandBuffer()
            cmd?.commit()
            cmd?.waitUntilCompleted()
        }
    }

    /// Read access to the fused volume (call after `waitUntilCompleted()`).
    public func withGrid<R>(_ body: (TSDFGrid) throws -> R) rethrows -> R {
        let voxels = voxelBuffer.contents().bindMemory(to: Float16.self, capacity: dimension * dimension * dimension * 2)
        return try body(TSDFGrid(dimension: dimension, voxelSize: voxelSize, origin: origin,
                                 voxels: UnsafePointer(voxels), colors: nil))
    }

    /// See `NoisySurface.calm`. Call after `waitUntilCompleted()`.
    public func calmNoise(minWeight: Float, settings: NoisySurface.Settings, reshape: Bool,
                          allow: @escaping @Sendable (SIMD3<Float>) -> Float) -> NoisySurface.Map {
        let voxels = voxelBuffer.contents().bindMemory(to: Float16.self, capacity: dimension * dimension * dimension * 2)
        return NoisySurface.calm(voxels, dimension: dimension, voxelSize: voxelSize, origin: origin, minWeight: minWeight,
                                 settings: settings, reshape: reshape, allow: allow)
    }

    /// Fills in where this volume saw little, from a coarser one fused with
    /// a looser edge filter: wispy hair and the rims of the scan, where
    /// single frames only catch scattered points. Each voxel is averaged with
    /// the coarse signed distance as if that were `strength` of fused weight,
    /// so well observed surface (tens of times that) keeps its detail.
    /// Call after `waitUntilCompleted()` on both.
    public func fillIn(from coarse: MetalTSDFVolume, strength: Float, minCoarseWeight: Float) {
        let n = dimension
        let out = voxelBuffer.contents().bindMemory(to: Float16.self, capacity: n * n * n * 2)
        let cn = coarse.dimension
        let c = UnsafePointer(coarse.voxelBuffer.contents().bindMemory(to: Float16.self, capacity: cn * cn * cn * 2))
        let toCoarse = voxelSize / coarse.voxelSize
        let offset = (origin - coarse.origin) / coarse.voxelSize - 0.5
        let scale = coarse.truncation / truncation
        nonisolated(unsafe) let (output, input) = (out, c)
        DispatchQueue.concurrentPerform(iterations: n) { z in
            for y in 0..<n { for x in 0..<n {
                let i = ((z * n + y) * n + x) * 2
                let w = Float(output[i + 1])
                guard w < 20 * strength else { continue }
                let g = (SIMD3(Float(x), Float(y), Float(z)) + 0.5) * toCoarse + offset
                let b = g.rounded(.down), f = g - b
                guard b.min() >= 0, b.max() < Float(cn - 1) else { continue }
                let bx = Int(b.x), by = Int(b.y), bz = Int(b.z)
                var s: Float = 0, known = true
                for k in 0..<8 {
                    let dx = k & 1, dy = k >> 1 & 1, dz = k >> 2
                    let j = (((bz + dz) * cn + by + dy) * cn + bx + dx) * 2
                    guard Float(input[j + 1]) >= minCoarseWeight else { known = false; break }
                    s += Float(input[j]) * (dx == 1 ? f.x : 1 - f.x) * (dy == 1 ? f.y : 1 - f.y) * (dz == 1 ? f.z : 1 - f.z)
                }
                guard known else { continue }
                let sdf = simd_clamp(s * scale, -1, 1)
                output[i] = Float16((Float(output[i]) * w + sdf * strength) / (w + strength))
                output[i + 1] = Float16(w + strength)
            } }
        }
    }

    // Must match `FusionUniforms` in the shader byte for byte (144 bytes).
    struct FusionUniforms {
        var worldToCamera: simd_float4x4
        var intrinsics: SIMD4<Float>
        var originAndVoxel: SIMD4<Float>
        var truncation: Float
        var maxWeight: Float
        var minDepth: Float
        var maxDepth: Float
        var dimension: UInt32
        var width: UInt32
        var height: UInt32
        var minConfidence: UInt32
        var edgeThreshold: Float
        var frameWeight: Float
        var flags: UInt32
        var pad2: Float
    }

    static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct FusionUniforms {
        float4x4 worldToCamera;
        float4 intrinsics;      // fx, fy, cx, cy in depth-map pixels
        float4 originAndVoxel;  // world corner of voxel (0,0,0), voxel size
        float truncation;
        float maxWeight;
        float minDepth;
        float maxDepth;
        uint dimension;
        uint width;
        uint height;
        uint minConfidence;
        float edgeThreshold;
        float frameWeight;
        uint flags;            // 1 angle weight, 2 z² falloff, 4 bilinear depth
        float pad2;
    };

    // ARKit camera space: x right, y up, looking down -z. Depth-map pixels:
    // u right, v down, in the sensor's landscape orientation.
    kernel void integrateDepth(device half2 *voxels [[buffer(0)]],
                               device const float *depth [[buffer(1)]],
                               device const uchar *confidence [[buffer(2)]],
                               constant FusionUniforms &u [[buffer(3)]],
                               uint3 gid [[thread_position_in_grid]]) {
        if (any(gid >= uint3(u.dimension))) return;
        float3 world = u.originAndVoxel.xyz + (float3(gid) + 0.5f) * u.originAndVoxel.w;
        float4 pc = u.worldToCamera * float4(world, 1.0f);
        float z = -pc.z;
        if (z < u.minDepth || z > u.maxDepth + u.truncation) return;

        float2 px = float2(u.intrinsics.x * pc.x / z + u.intrinsics.z,
                           -u.intrinsics.y * pc.y / z + u.intrinsics.w);
        int2 ip = int2(floor(px));
        int w = int(u.width);
        if (ip.x < 1 || ip.y < 1 || ip.x >= w - 1 || ip.y >= int(u.height) - 1) return;
        int i = ip.y * w + ip.x;
        if (uint(confidence[i]) < u.minConfidence) return;
        float d = depth[i];
        if (!(d > u.minDepth && d < u.maxDepth)) return;

        float dmin = d, dmax = d;
        for (int dy = -1; dy <= 1; ++dy) {
            for (int dx = -1; dx <= 1; ++dx) {
                float n = depth[i + dy * w + dx];
                dmin = min(dmin, n);
                dmax = max(dmax, n);
            }
        }
        if (dmax - dmin > u.edgeThreshold * d) return;

        // Bilinear depth when the 2x2 cell around the sample agrees: depth
        // pixels are ~1-2 mm wide on a face, nearest lookup stair-steps.
        if (u.flags & 4u) {
            float2 q = px - 0.5f;
            int2 b = int2(floor(q));
            float2 f = q - float2(b);
            int j = b.y * w + b.x;
            float a00 = depth[j], a10 = depth[j + 1], a01 = depth[j + w], a11 = depth[j + w + 1];
            float lo = min(min(a00, a10), min(a01, a11)), hi = max(max(a00, a10), max(a01, a11));
            if (lo > u.minDepth && hi - lo < 0.01f * d)
                d = mix(mix(a00, a10, f.x), mix(a01, a11, f.x), f.y);
        }

        // Signed distance along the viewing ray, positive in front of the surface.
        float2 ray = (px - u.intrinsics.zw) / u.intrinsics.xy;
        float sdf = (d - z) * sqrt(1.0f + dot(ray, ray));
        if (sdf < -u.truncation) return;
        float tsdf = min(1.0f, sdf / u.truncation);

        float weight = (confidence[i] >= 2 ? 1.0f : 0.4f) * u.frameWeight;
        if (u.flags & 2u) weight *= clamp((0.3f * 0.3f) / (d * d), 0.1f, 1.0f);
        else weight *= clamp(0.4f / d, 0.2f, 1.0f);
        if (u.flags & 1u) {
            // Camera-space points of the 4-neighborhood (x right, y up, -z forward).
            float2 k = u.intrinsics.xy, c = u.intrinsics.zw;
            float2 p0 = float2(ip);
            float dl = depth[i - 1], dr = depth[i + 1], du = depth[i - w], dd = depth[i + w];
            float3 L = float3((p0.x - 1 - c.x) / k.x * dl, -(p0.y - c.y) / k.y * dl, -dl);
            float3 R = float3((p0.x + 1 - c.x) / k.x * dr, -(p0.y - c.y) / k.y * dr, -dr);
            float3 U = float3((p0.x - c.x) / k.x * du, -(p0.y - 1 - c.y) / k.y * du, -du);
            float3 D = float3((p0.x - c.x) / k.x * dd, -(p0.y + 1 - c.y) / k.y * dd, -dd);
            float3 n = cross(R - L, U - D);
            float len = length(n);
            if (len > 0) {
                float3 view = normalize(float3(ray.x, -ray.y, -1.0f));
                float c2 = dot(n / len, view);
                c2 *= c2;
                if (c2 < 0.02f) return;   // beyond ~82°: grazing, mostly smear
                weight *= c2;
            }
        }
        uint vi = (gid.z * u.dimension + gid.y) * u.dimension + gid.x;
        float2 old = float2(voxels[vi]);
        float newWeight = old.y + weight;
        voxels[vi] = half2((old.x * old.y + tsdf * weight) / newWeight, min(newWeight, u.maxWeight));
    }
    """
}
#endif
