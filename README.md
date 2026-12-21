<p align="center">
  <img src="docs/images/banner.png" alt="Headform: open-source 3D face scanner for iPhone" width="100%">
</p>

<p align="center">
  <a href="https://apps.apple.com/app/id0000000000"><img alt="Download on the App Store (coming soon)" src="https://img.shields.io/badge/App_Store-coming_soon-0D96F6?logo=apple&logoColor=white"></a>
  <a href="https://github.com/Jakobovski/Headform/actions/workflows/ci.yml"><img alt="CI" src="https://github.com/Jakobovski/Headform/actions/workflows/ci.yml/badge.svg"></a>
  <a href="LICENSE"><img alt="MIT license" src="https://img.shields.io/badge/license-MIT-5fe0cf"></a>
  <img alt="iOS 17+" src="https://img.shields.io/badge/iOS-17%2B-c77dff">
</p>

**Headform** is a 3D scanner for faces and heads. It uses the Face ID camera
on the front of your iPhone to record your face from every side, then builds a
detailed, full-color 3D model right on the phone in about a minute.

It is free and open source, with no account and no cloud. Your scans stay on
your iPhone unless you choose to share them.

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

## Features

- **Two ways to scan.** Scan your face by turning your head in front of the
  phone, or scan your whole head while someone walks the phone around you.
- **Spoken guidance.** The app tells you out loud where to turn next and when
  to slow down, so you never need to look at the screen while scanning.
- **Detailed models.** Hundreds of depth frames are aligned and merged into a
  single surface with sub-millimeter resolution, colored from the sharpest photos.
- **Everything on your phone.** Recording, building and viewing all happen on
  the device. Nothing is uploaded.
- **View and share.** Spin and zoom the model in the app, then send it with the
  share sheet or AirDrop.
- **Five export formats.** USDZ, GLB, STL, OBJ and PLY, or all of them in one .zip.
- **Measurements.** The size of each model is shown in centimeters and inches.

## Scan modes

| Mode | How you scan |
|---|---|
| My face | Hold the phone still, about 30 cm (12 in) away, and slowly turn your head left, right, up and down |
| My whole head | Sit still while a helper walks the phone slowly all the way around your head |

An optional **Keep shoulders** setting includes your shoulders and upper chest
in the model.

## Export formats

| Format | Best for |
|---|---|
| USDZ | iPhone, iPad and Mac: Messages, Mail, AR Quick Look, Keynote |
| GLB | Web viewers, Android, Windows 3D Viewer, Sketchfab, Blender |
| STL | 3D printing (Cura, PrusaSlicer, Bambu Studio). Millimeters, no color |
| OBJ | Blender, Maya, ZBrush, MeshLab, with vertex colors |
| PLY | Full detail with normals and colors: MeshLab, CloudCompare |

## Requirements

An iPhone with Face ID, running iOS 17 or later.

## Install

**App Store:** coming soon.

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
5. **Color.** Each point takes its color from the sharpest photos that see it
   most directly.
6. **Export.** The model is written as USDZ, GLB, STL, OBJ and PLY.

## Build and run

Requirements: a Mac with Xcode 16 or later, and an iPhone with Face ID.

```sh
brew install xcodegen
xcodegen generate
open Shapeloom.xcodeproj
```

Select your team under *Signing & Capabilities*, pick your phone and run.
(The Xcode project and the code package still carry the project's earlier
name, Shapeloom.)

## For developers

The reconstruction pipeline is a Swift package that also runs on a Mac, so
you can work on the algorithms without a phone in your hand.

| Path | What |
|---|---|
| `App/` | The iOS app (SwiftUI, ARKit): capture, scan library, on-device reconstruction, viewer, sharing |
| `Packages/ShapeloomCore/Sources/ShapeloomCore` | The pipeline: recording format, alignment, Metal fusion, Surface Nets, mesh cleanup, coloring, exporters |
| `Packages/ShapeloomCore/Sources/shapeloom` | Mac command-line tool |
| `Packages/ShapeloomCore/Tests` | Unit tests |
| `scripts/pull-recordings.sh` | Copies recordings off an iPhone connected by USB |
| `viewer/index.html` | Browser 3D viewer: open it and drop a `model.ply` onto it |

Copy recordings from a connected iPhone and rebuild one on the Mac:

```sh
scripts/pull-recordings.sh dataset
swift run -c release --package-path Packages/ShapeloomCore shapeloom reconstruct dataset/<recording>
```

Run the tests with `swift test --package-path Packages/ShapeloomCore`.

## Roadmap

- Textured models (a UV-mapped texture in place of per-vertex color)
- Hole filling for watertight, print-ready output
- Better handling of blinks and changes of expression during a scan
- Smaller exports through mesh simplification

## License

MIT. Copyright (c) 2026 MinskyLabs LLC. Headform is developed and published
by [MinskyLabs LLC](https://minskylabs.com).
