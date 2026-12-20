# Shapeloom

App Store title: **Shapeloom: 3D Scanner LiDAR**

Open-source 3D object scanner for LiDAR iPhones. Record an object once, then
reconstruct it offline with the best algorithms we can find, on the phone or
on a Mac. Quality first: processing may take minutes, and that is fine.

> Status: early. The capture app, the reconstruction pipeline and the Mac
> benchmark tool work end to end in code, but have not been tuned on real
> recordings yet. That is the next step (see *Benchmark dataset*).

## How it works

```
 iPhone (record)                         iPhone or Mac (reconstruct, offline)
 ───────────────                         ────────────────────────────────────
 ARKit world tracking ─ poses ─┐
 LiDAR depth + confidence ─────┼─► recording folder ─► 1. coarse GPU TSDF fusion (1 cm)
 sharp keyframe photos ────────┘   manifest.json         finds the object + ground plane
                                   depth/*.f32       2. fine GPU TSDF fusion (down to 1 mm)
                                   images/*.heic        fitted around the object
                                                      3. Surface Nets meshing
                                                      4. ground cut, isolate object, Taubin smoothing
                                                      5. color from the sharpest, most head-on photos
                                                         with LiDAR occlusion checks
                                                      6. PLY / OBJ / STL / USDZ + report.json
                                                     (Mac) optional Apple Object Capture
                                                         photogrammetry on the same photos
```

**Capture** records LiDAR depth at 15 Hz with ARKit poses and intrinsics, and
saves a photo whenever the camera reaches a new viewpoint (4 cm or 8 degrees
away from the last one) *and* the frame is not blurry compared with the
recent median (variance of the Laplacian). ARKit's own scene mesh is drawn as
a wireframe so you can see what has been covered.

**Fusion** is a dense truncated signed distance volume updated on the GPU
(Metal, compiled at runtime so the same code runs on iPhone and Mac). Each
depth pixel is weighted by ARKit confidence and distance; "flying pixels" at
depth edges are rejected. Free space is carved, so floaters seen once get
voted out by later frames.

**Meshing** uses Surface Nets rather than Marching Cubes: smoother, fewer
slivers, and closed (watertight) whenever the object is fully observed, which
matters for 3D printing.

## Repository layout

| Path | What |
|---|---|
| `App/` | iOS app (SwiftUI, ARKit, RealityKit): capture, recording library, on-device reconstruction, preview, share |
| `Packages/ShapeloomCore/Sources/ShapeloomCore` | Platform-independent pipeline: recording format, Metal fusion, Surface Nets, mesh processing, coloring, exporters |
| `Packages/ShapeloomCore/Sources/shapeloom` | Mac command-line tool: `reconstruct`, `bench`, `photogrammetry`, `info` |
| `Packages/ShapeloomCore/Tests` | Unit tests (analytic spheres and planes, exporter round trips) |
| `scripts/pull-recordings.sh` | Copies recordings off a USB-connected iPhone |

## Build and run

Requirements: Xcode 16+, an iPhone with LiDAR (12 Pro or newer Pro), iOS 17+.

```sh
brew install xcodegen
xcodegen generate
open Shapeloom.xcodeproj
```

Select your team under *Signing & Capabilities*, pick your phone and run.

## Benchmark dataset

The plan for getting really good: record a set of everyday objects once, then
iterate on the algorithms on a Mac against the same recordings.

1. In the app, tap **New recording**, type the object's name and, if you can,
   its size in millimeters (length, width, height with a ruler or calipers;
   this becomes ground truth). Walk slowly all the way around it.
2. Plug the phone into the Mac and pull everything:
   ```sh
   scripts/pull-recordings.sh dataset
   ```
   (Or Finder › iPhone › Files › Shapeloom, and drag `Recordings` out.)
3. Reconstruct and score every recording:
   ```sh
   swift run -c release --package-path Packages/ShapeloomCore shapeloom bench dataset
   ```
   This writes `dataset/_results/<timestamp>/summary.md` with triangle count,
   voxel size, measured size vs. reference, watertightness and timing per
   object, plus all meshes. Compare runs to see if a change helped.
4. Single recording, or Apple's photogrammetry on the same photos:
   ```sh
   shapeloom reconstruct dataset/<recording> --max-dim 512
   shapeloom photogrammetry dataset/<recording> --detail full
   ```

A good dataset mixes: something small and detailed (a shoe, a figurine),
something shiny or dark (hard for LiDAR), something thin (a mug handle,
glasses frames), a large object (chair), and a face or head.

## Roadmap

Ordered by expected quality gain. Each step gets measured on the dataset.

1. **Pose refinement.** ARKit drifts by millimeters to centimeters over a
   loop. Refine every frame by GPU point-to-plane ICP against the fused model,
   then a pose-graph loop closure. Biggest expected win for sharp geometry.
2. **Texture atlas.** Replace vertex colors with a UV-mapped texture chosen
   per triangle from the best photo (MRF view selection plus seam leveling, as
   in mvs-texturing), so color detail is no longer limited by mesh density.
3. **Sparse voxel hashing** instead of a dense grid: sub-millimeter voxels and
   unbounded volumes within the same memory.
4. **Depth + photogrammetry fusion.** Feed LiDAR depth and our refined poses
   into Object Capture (`PhotogrammetrySample` with depth), or run our own
   multi-view stereo to sharpen fine detail LiDAR can't resolve.
5. **Hole filling** with screened Poisson for printable, watertight output
   even where coverage was incomplete; quadric decimation for small exports.
6. **Face mode** using the front TrueDepth camera (sub-millimeter at 20 to 40 cm),
   so you can scan your own face with the screen facing you.
7. **Gaussian splat export** for photoreal viewing.

## License

MIT
