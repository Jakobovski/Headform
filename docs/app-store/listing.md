# App Store listing (source of truth)

Everything we enter in App Store Connect for Shapeloom, so it can be reviewed
and reused for later versions.

## App record

| Field | Value |
|---|---|
| Platform | iOS (iPhone only) |
| Name (30 max) | Shapeloom: 3D Scanner LiDAR |
| Primary language | English (U.S.) |
| Bundle ID | org.shapeloom.app |
| SKU | shapeloom-ios |
| Primary category | Utilities |
| Secondary category | Graphics & Design |
| Price | Free, all territories |
| Age rating | 4+ (answer "None" / "No" to every question) |
| Copyright | 2026 Shapeloom contributors |
| Version | 1.0.0 |

## Text

**Subtitle (30 max):** Scan objects to STL, OBJ, USDZ

**Promotional text (170 max):**
Turn your iPhone into a 3D scanner. Faces, heads and objects become detailed,
colored models you can 3D print, share or open in AR. Free, no account, no cloud.

**Keywords (100 max, 94 used):**
`3d scan,object capture,photogrammetry,3d print,mesh,face,head,truedepth,model,ply,glb,scanning`

**Description:**

Shapeloom turns your iPhone into a 3D scanner for faces, whole heads and
objects. It records depth, motion and photos while you scan, then rebuilds a
detailed, colored 3D model right on your phone.

Free and open source. No account, no ads, no cloud. Your scans never leave
your iPhone unless you share them.

FOUR SCAN MODES
• Your face: hold the phone still and turn your head. The most detailed mode.
• Your whole head: move the phone all the way around your head.
• Small objects: toys, tools, glasses, a mug. Scanned up close with the front camera.
• Bigger objects: a chair, a backpack, a helmet. Scanned with the rear LiDAR camera.

TALKS YOU THROUGH IT
Spoken guidance tells you to move closer, farther or slower, and where to go
next, because you can't see the screen while scanning yourself.

QUALITY FIRST
Shapeloom does a real reconstruction, not a quick preview: GPU depth fusion
down to sub-millimeter detail, careful alignment of every depth frame, and
colors taken from the sharpest photos. Processing can take a minute.

SHARE AND PRINT
• USDZ for Messages, Mail and AR Quick Look
• STL for 3D printing (Cura, PrusaSlicer, Bambu Studio)
• OBJ, PLY and GLB for Blender, MeshLab, Sketchfab and the web
• Or everything at once as a .zip
• Measurements in centimeters and inches

FOR MAKERS AND DEVELOPERS
The full source code and a Mac command-line tool are on GitHub.

Face and head scans need an iPhone with Face ID. Bigger objects need an
iPhone Pro with LiDAR.

**What's New (1.0.0):** First release.

## URLs

| Field | URL |
|---|---|
| Support URL | https://github.com/Jakobovski/Shapeloom/issues |
| Marketing URL | https://github.com/Jakobovski/Shapeloom |
| Privacy Policy URL | https://github.com/Jakobovski/Shapeloom/blob/main/PRIVACY.md |

## App Privacy (nutrition label)

Answer **"No, we do not collect data from this app."** Apple defines
"collect" as transmitting data off the device in a way that the developer or
third parties can access it. Shapeloom has no network code; everything is
processed and stored on the device, and sharing is only done by the user.
Result on the store page: **Data Not Collected**. Send Feedback only opens
an email the user writes and sends from their own mail app, which Apple does
not count as the app collecting data.

Tracking: **No**. Privacy manifest: `App/PrivacyInfo.xcprivacy` (no tracking,
no collected data, UserDefaults reason CA92.1).

## Export compliance

`ITSAppUsesNonExemptEncryption = NO` is set in Info.plist (no encryption beyond
what iOS provides), so no export questions per build.

## App Review information

Sign-in required: **No**. Contact: Zohar Jackson (fill phone and email in App
Store Connect).

**Notes for the reviewer:**

> Shapeloom is a free, open-source 3D scanner (source:
> https://github.com/Jakobovski/Shapeloom). No account or sign-in.
>
> HOW TO TEST
> 1. Tap "New scan" and pick a mode. "A bigger object" (iPhone Pro) or
>    "A small object, up close" are the quickest: point at a mug or a chair,
>    tap the red record button, move slowly all the way around it for about
>    30 seconds, then tap the button again to stop.
> 2. Open the scan in the list and tap "Reconstruct" (about a minute). Then
>    rotate the model, read its size, and export it with "Send this scan"
>    (USDZ, STL, OBJ, PLY, GLB, or all as a .zip).
> Face and head modes need a Face ID iPhone; "A bigger object" needs an iPhone
> Pro with LiDAR. Modes the device can't do are hidden.
>
> FACE DATA (guideline 5.1.2)
> - What: in the "My face" and "My whole head" modes the app records TrueDepth
>   depth maps, color photos and ARKit face tracking (ARFaceAnchor pose and
>   geometry) of the user's own face.
> - Why: only to reconstruct a 3D model of the user's face or head, which is
>   shown to them and can be exported for things like 3D printing or fitting
>   glasses.
> - Not used for identification, authentication, advertising, analytics or
>   data mining.
> - Shared with: nobody. The app has no servers and makes no network
>   connections. Data leaves the phone only if the user exports or shares a
>   scan themselves.
> - Stored: in the app's own Documents folder on the device, until the user
>   deletes the scan or the app.
> - Privacy policy: https://github.com/Jakobovski/Shapeloom/blob/main/PRIVACY.md
>   (section "Face data" under "How it is used").

## Screenshots

6.9" iPhone (1320 x 2868), portrait, in `docs/app-store/screenshots/`. No
real people's faces in public screenshots without Zohar's OK.
