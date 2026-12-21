<p align="center">
  <img src="docs/images/banner.png" alt="Headform: open-source 3D face scanner for iPhone" width="100%">
</p>

<p align="center">
  <a href="https://github.com/Jakobovski/Headform/actions/workflows/ci.yml"><img alt="CI" src="https://github.com/Jakobovski/Headform/actions/workflows/ci.yml/badge.svg"></a>
  <a href="LICENSE"><img alt="MIT license" src="https://img.shields.io/badge/license-MIT-5fe0cf"></a>
  <img alt="iOS 17+" src="https://img.shields.io/badge/iOS-17%2B-c77dff">
</p>

**Headform** is a 3D scanner for faces and heads. It uses the Face ID camera
on the front of your iPhone to record your face from every side, then builds a
detailed, full-color 3D model right on the phone.

A lot of work went into the reconstruction algorithm. Headform records first,
then uses the whole recording: it lines up hundreds of depth frames with each
other, merges them into one surface, and paints it from the sharpest photos.
The eyes get a step of their own to keep them sharp.

It is free and open source, with no account and no cloud. Your scans stay on
your iPhone unless you choose to share them.

<p align="center">
  <a href="https://apps.apple.com/app/id6850285520"><img alt="Download on the App Store" src="https://img.shields.io/badge/Download_on_the-App_Store-0D96F6?style=for-the-badge&logo=apple&logoColor=white"></a>
</p>

## Screenshots

<p align="center">
  <img src="docs/images/scan-turntable.webp" alt="Whole-head 3D scan turning all the way around" width="460">
</p>

<p align="center">
  <img src="docs/images/scan-sides.jpg" alt="Whole-head 3D scan seen from the right, front right, front left and left" width="100%">
  <img src="docs/images/scan-sides-shaded.jpg" alt="The same four views without color, showing the shape of the 3D model" width="100%">
</p>
<p align="center"><em>One whole-head scan from four angles, in color and as the bare 3D shape.</em></p>

<p align="center">
  <img src="docs/images/app-viewer.jpg" alt="Spin and zoom the finished model" width="190">
  <img src="docs/images/app-side.jpg" alt="The same model from the side" width="190">
  <img src="docs/images/app-detail.jpg" alt="Build the model on the phone and export it" width="190">
  <img src="docs/images/app-library.jpg" alt="Your scans, stored only on your phone" width="190">
</p>

## Features

- **Two ways to scan.** Scan your face by turning your head in front of the
  phone, or scan your whole head while someone walks the phone around you.
  An optional setting keeps your shoulders in the model.
- **Spoken guidance.** The app tells you out loud where to turn next and when
  to slow down, so you never need to look at the screen while scanning.
- **Detailed models.** Hundreds of depth frames are aligned and merged into a
  single surface, with a resolution of 0.8 mm for a face scan.
- **Photo texture.** The sharpest photos are painted onto the model as a
  high-resolution texture (about 0.2 mm per pixel on a face), so skin,
  eyebrows and eyes look like the photos.
- **Hole filling.** Whole-head scans come out closed and watertight, ready to
  print; face scans have small gaps on the face filled.
- **Everything on your phone.** Recording, building and viewing all happen on
  the device. Nothing is uploaded.
- **View and share.** Spin and zoom the model in the app, then send it with the
  share sheet or AirDrop.
- **Five export formats.** USDZ, GLB, STL, OBJ and PLY, or all of them in one .zip.
- **Measurements.** The size of each model is shown in centimeters and inches.

## Export formats

| Format | Best for |
|---|---|
| USDZ | iPhone, iPad and Mac: Messages, Mail, AR Quick Look, Keynote |
| GLB | Web viewers, Android, Windows 3D Viewer, Sketchfab, Blender |
| STL | 3D printing (Cura, PrusaSlicer, Bambu Studio). Millimeters, no color |
| OBJ | Blender, Maya, ZBrush, MeshLab, with vertex colors, an .mtl and the texture JPG |
| PLY | Full detail with normals and colors: MeshLab, CloudCompare |

USDZ and GLB have the photo texture built in.

## Requirements

An iPhone with Face ID, running iOS 17 or later.

## Install

**App Store:** [Headform: 3D Face Scan](https://apps.apple.com/app/id6850285520). The link goes live once the first version is released.

**From source:** see [Build and run](#build-and-run).

## Privacy

Headform has no servers, analytics or ads, and it makes no network
connections. See the [privacy policy](PRIVACY.md).

## How it works

1. **Record.** While you scan, the app saves 15 depth frames a second from the
   TrueDepth camera, the position of the phone relative to your head for each
   one, and a sharp photo whenever the viewpoint changes.
2. **Align.** The recorded positions are only a starting point. Every depth
   frame is fitted against a model built from all the others, over several
   rounds, until the frames agree to within a couple of millimeters. Frames
   recorded while face tracking was lost, at the far ends of a turn, are
   recovered by fitting them to the model.
3. **Fuse.** The aligned frames are merged on the GPU (Metal) into a signed
   distance volume with voxels as small as 0.8 mm. Averaging hundreds of
   frames removes the noise of any single one.
4. **Mesh.** Surface Nets turns the volume into a smooth triangle mesh, which
   is cleaned up and lightly smoothed.
5. **Fill holes.** Edges shared by more than two triangles are cut out, then
   each hole is patched and faired to follow the surrounding surface: every
   hole in a whole-head scan (a round cap for the crown, a flat one for the
   neck), only small ones on the face in a face scan.
6. **Color.** Each point takes its color from the sharpest photos that see it
   most directly. The build then unwraps the mesh into a texture atlas
   and paints every texel on the GPU from the few best photos of that spot:
   lens distortion corrected, hidden views rejected against their depth,
   exposure matched between photos, and highlights or blinks voted out.
7. **Export.** The model is written as USDZ, GLB, STL, OBJ and PLY.

## Build and run

Requirements: a Mac with Xcode 16 or later, and an iPhone with Face ID.

```sh
brew install xcodegen
xcodegen generate
open Headform.xcodeproj
```

Select your team under *Signing & Capabilities*, pick your phone and run.

## For developers

The reconstruction pipeline is a Swift package that also runs on a Mac, so
you can work on the algorithms without a phone in your hand.

| Path | What |
|---|---|
| `App/` | The iOS app (SwiftUI, ARKit): capture, scan library, on-device reconstruction, viewer, sharing |
| `Packages/HeadformCore/Sources/HeadformCore` | The pipeline: recording format, alignment, Metal fusion, Surface Nets, mesh cleanup, hole filling, coloring, texture atlas and baking, exporters |
| `Packages/HeadformCore/Sources/headform` | Mac command-line tool |
| `Packages/HeadformCore/Tests` | Unit tests |
| `scripts/pull-recordings.sh` | Copies recordings off an iPhone connected by USB |

Copy recordings from a connected iPhone and rebuild one on the Mac:

```sh
scripts/pull-recordings.sh dataset
swift run -c release --package-path Packages/HeadformCore headform reconstruct dataset/<recording>
```

Run the tests with `swift test --package-path Packages/HeadformCore`.

## Roadmap

- Better handling of blinks and changes of expression during a scan

## License

MIT. Copyright (c) 2026 MinskyLabs LLC. Headform is developed and published
by [MinskyLabs LLC](https://minskylabs.com).
