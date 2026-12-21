/// Read-only view of a dense truncated signed distance volume.
///
/// Layout matches the GPU buffers written by the Metal fusion kernel:
/// voxel (x, y, z) lives at linear index `(z * n + y) * n + x`, and voxel
/// centers sit at `origin + (index + 0.5) * voxelSize`.
///
/// - `voxels`: interleaved `(tsdf, weight)` pairs as Float16. `tsdf` is in
///   [-1, 1], positive in observed free space and negative behind the
///   surface. `weight == 0` means the voxel was never observed.
/// - `colors`: interleaved RGBA bytes. Alpha counts color observations
///   (0 means no color).
public struct TSDFGrid {
    public let dimension: Int
    public let voxelSize: Float
    public let origin: SIMD3<Float>
    public let voxels: UnsafePointer<Float16>
    public let colors: UnsafePointer<UInt8>?

    public init(
        dimension: Int,
        voxelSize: Float,
        origin: SIMD3<Float>,
        voxels: UnsafePointer<Float16>,
        colors: UnsafePointer<UInt8>?
    ) {
        self.dimension = dimension
        self.voxelSize = voxelSize
        self.origin = origin
        self.voxels = voxels
        self.colors = colors
    }
}
