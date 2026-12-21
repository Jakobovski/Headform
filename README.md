<p align="center">
  <img src="docs/images/banner.png" alt="Headform: open-source 3D scanner for iPhone" width="100%">
</p>

<p align="center">
  <!-- TODO: replace with the real App Store link once the app is live -->
  <a href="https://apps.apple.com/app/id0000000000"><img alt="Download on the App Store (coming soon)" src="https://img.shields.io/badge/App_Store-coming_soon-0D96F6?logo=apple&logoColor=white"></a>
  <a href="https://github.com/Jakobovski/Headform/actions/workflows/ci.yml"><img alt="CI" src="https://github.com/Jakobovski/Headform/actions/workflows/ci.yml/badge.svg"></a>
  <a href="LICENSE"><img alt="MIT license" src="https://img.shields.io/badge/license-MIT-5fe0cf"></a>
  <img alt="iOS 17+" src="https://img.shields.io/badge/iOS-17%2B-c77dff">
</p>

**Headform** turns your iPhone into a 3D scanner for faces and whole heads,
using the front TrueDepth (Face ID) camera. It records depth, motion and photos while you scan, then rebuilds a
detailed, colored 3D model on the phone or on a Mac. Quality comes first:
processing can take a minute, and that's fine.

Free, open source, no account, no cloud. Your scans never leave your phone
unless you share them.

## Screenshots

<p align="center">
  <img src="docs/images/scan-color.jpg" alt="Colored 3D face scan, three-quarter view" width="380">
  <img src="docs/images/scan-shaded.jpg" alt="The same scan without color, showing the surface detail" width="380">
</p>
<p align="center"><em>A face scan recorded and built on an iPhone 16 Pro, with color and as bare geometry.</em></p>

<p align="center">
  <img src="docs/images/app-viewer.jpg" alt="Spin and zoom the finished model" width="250">
  <img src="docs/images/app-detail.jpg" alt="Build the model on the phone and export it" width="250">
  <img src="docs/images/app-library.jpg" alt="Your scans, stored only on your phone" width="250">
</p>

You can view any scan in your browser: open [`viewer/index.html`](viewer/index.html)
and drop a `model.ply` onto it.

## Features

- **Two scan modes.** Your face, or your whole head.
- **Talks you through it.** Spoken guidance (closer, farther, slower, where to
  go next, "scan each area twice"), because you can't see the screen while
  scanning yourself.
- **Real reconstruction, not a live preview.** GPU TSDF fusion down to
  sub-millimeter voxels, ICP alignment of every depth frame, Surface Nets
  meshing, and colors from the sharpest photos.
- **Share anywhere.** One tap sends a USDZ that opens in Messages and AR Quick
  Look. Also exports GLB, STL for 3D printing, OBJ and PLY, or all of them as a .zip.
- **Measurements in cm and inches.**
- **Mac tool included.** Pull recordings over USB and reconstruct, batch
  benchmark or run Apple's photogrammetry from the command line.

| What you're scanning | How you scan |
|---|---|
| Your face | Hold the phone still, turn your head |
| Your whole head | Sit still while a helper walks the phone all the way around your head |

Both use the front camera, about 30 cm (12 in) away, at 15 depth frames a second.

## Export formats

| Format | Best for |
|---|---|
| USDZ | iPhone, iPad and Mac: Messages, Mail, AR Quick Look, Keynote |
| GLB | Web viewers, Android, Windows 3D Viewer, Sketchfab, Blender |
| STL | 3D printing (Cura, PrusaSlicer, Bambu Studio). Millimeters, no color |
| OBJ | Blender, Maya, ZBrush, MeshLab, with vertex colors |
| PLY | Full detail with normals and colors: MeshLab, CloudCompare |

## Install

**App Store:** coming soon ([placeholder link](https://apps.apple.com/app/id0000000000)).

**Build it yourself:** see [Build and run](#build-and-run). You need a Mac with
Xcode and an iPhone with Face ID.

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

**Alignment.** Recorded poses are only a starting guess. Seen from the side,
the face anchor can be centimeters off, and people move their head while
reaching around. Every depth frame is re-aligned to the model built from the
frames before it (point-to-plane ICP with projective association, as in
KinectFusion). Frames that don't fit are dropped instead of smeared in.
Then every kept frame is aligned again, this time to one global model: a
TSDF fused from all of them, using its signed distance as the residual
(sub-voxel, no drift), for a few rounds of re-fusing and re-aligning. Face
scans (phone still, head turning) skip the frame-by-frame step: the face
anchor is steady there, and sequential ICP only adds drift, which showed up
as cracked, lumpy skin.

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

1. In the app, tap **New scan**, pick what you're scanning, type a name, and
   record until the guide is all green.
2. Plug the phone into the Mac and pull everything:
   ```sh
   scripts/pull-recordings.sh dataset
   ```
   (Or Finder › iPhone › Files › Headform, and drag `Recordings` out.)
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

1. **Loop closure.** Frame-to-model ICP is in; next is a pose graph that
   closes the loop when the scan comes back around, plus moving ICP to the GPU.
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

MIT. Copyright (c) 2026 MinskyLabs LLC. Headform is developed and published
by [MinskyLabs LLC](https://minskylabs.com).
