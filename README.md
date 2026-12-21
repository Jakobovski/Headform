# Shapeloom

App Store title: **Shapeloom: 3D Scanner LiDAR**

Open-source 3D face and head scanner for iPhone, using the front TrueDepth
(Face ID) depth camera. Record once, then reconstruct offline with the best
algorithms we can find, on the phone or on a Mac. Quality first: processing
may take minutes, and that is fine.

When you tap **New scan**, the app asks what you're scanning:

| Choice | Camera | How you scan |
|---|---|---|
| My face | Front TrueDepth | Hold the phone still, turn your head |
| My whole head | Front TrueDepth + world tracking | Keep still, move the phone all the way around your head |
| A small object, up close | Front TrueDepth + world tracking | Screen faces the object, 20 to 40 cm, circle it |
| A bigger object | Rear LiDAR | Walk around it, 30 cm to 1.5 m |

Every mode has spoken guidance (closer, farther, slower, where to go next),
since you often can't see the screen while scanning.

## How it works

```
 iPhone (record)                         iPhone or Mac (reconstruct, offline)
 ───────────────                         ────────────────────────────────────
 ARKit face tracking ── poses ─┐
 TrueDepth depth ──────────────┼─► recording folder ─► 1. coarse GPU TSDF fusion (1 cm)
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

**Capture** uses ARKit face tracking with the front camera. You hold the phone
still and turn your head. Every pose is stored relative to the head (camera
to face anchor), so for reconstruction the head stands still and the camera
orbits it. Every TrueDepth frame is saved as Float32 depth with its own
calibrated intrinsics. A photo is saved whenever the viewpoint is new (2 cm or
6 degrees from the last) *and* the frame is not blurry compared with the
recent median (variance of the Laplacian). A guide shows how far you have
turned left, right, up and down.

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
| `viewer/index.html` | Browser 3D viewer: open it and drop any `model.ply` onto it |

## Build and run

Requirements: Xcode 16+, an iPhone with Face ID, iOS 17+.

```sh
brew install xcodegen
xcodegen generate
open Shapeloom.xcodeproj
```

Select your team under *Signing & Capabilities*, pick your phone and run.

## Benchmark dataset

The plan for getting really good: record a set of everyday objects once, then
iterate on the algorithms on a Mac against the same recordings.

1. In the app, tap **New face scan**, type a name, and record while turning
   your head slowly in every direction until the guide is all green.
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

A good dataset mixes lighting (window light, indoor, dim), glasses on and off,
beards and long hair, and a few people.

## Roadmap

Ordered by expected quality gain. Each step gets measured on the dataset.

1. **Pose refinement.** Face-anchor poses jitter by millimeters. Refine every frame by GPU point-to-plane ICP against the fused model,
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
6. **Non-rigid handling**: faces move (blinks, expressions). Down-weight or
   reject frames that disagree with the model, and use the ARKit face mesh
   as a prior for the eyes and mouth.
7. **Gaussian splat export** for photoreal viewing.

## License

MIT
