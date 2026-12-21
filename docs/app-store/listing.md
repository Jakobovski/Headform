# App Store listing (source of truth)

Everything we enter in App Store Connect for Headform, so it can be reviewed
and reused for later versions.

## App record

| Field | Value |
|---|---|
| Platform | iOS (iPhone only) |
| Name (30 max) | Headform: 3D Face Scan |
| Primary language | English (U.S.) |
| Bundle ID | com.minskylabs.headform |
| SKU | headform-ios |
| Primary category | Utilities |
| Secondary category | Graphics & Design |
| Price | Free, all territories |
| Age rating | 4+ (answer "None" / "No" to every question) |
| Copyright | 2026 MinskyLabs LLC |
| Version | 1.0.0 |

## Text

**Subtitle (30 max):** Your face as a 3D model

**Promotional text (170 max):**
Free and open source. Scan your face or whole head with the front camera and
get a detailed, colored 3D model to print, share or open in AR. No account, no cloud.

**Keywords (100 max, 91 used):**
`scanner,head,bust,truedepth,stl,obj,usdz,3d print,selfie,model,mesh,glasses,sculpt,printing`

**Description:**

Headform turns your iPhone's Face ID camera into a 3D face scanner. It records
depth, motion and photos while you scan, then builds a detailed, colored 3D
model of your face or whole head right on your phone.

Free and open source (MIT license). No account, no ads, no cloud. Your scans
never leave your iPhone unless you share them.

TWO WAYS TO SCAN
• Your face: hold the phone still and turn your head. The most detailed mode.
• Your whole head: keep still and move the phone all the way around your head.

TALKS YOU THROUGH IT
Spoken guidance tells you when to turn, tilt, slow down or come back to the
center, because you can't see the screen while scanning yourself.

DETAILED MODELS
A lot of work went into the reconstruction algorithm. Headform records first,
then uses the whole recording: it lines up hundreds of depth frames with each
other, merges them into one surface, and paints it from your sharpest photos.
The eyes get a step of their own to keep them sharp. It all runs on your iPhone.

SHARE AND PRINT
• USDZ for Messages, Mail and AR Quick Look
• STL for 3D printing (Cura, PrusaSlicer, Bambu Studio)
• OBJ, PLY and GLB for Blender, MeshLab, Sketchfab and the web
• Or everything at once as a .zip
• Measurements in centimeters and inches

Great for 3D-printed busts, fitting custom glasses or headwear, game and
animation heads, and art projects.

OPEN SOURCE
Headform is open source. The full source code and a Mac command-line tool are
on GitHub: github.com/Jakobovski/Headform

Needs an iPhone with Face ID.

**What's New (1.0.0):** First release.

**What's New (1.0.1):** (App Store Connect only shows this field if 1.0.0 was released first)

Better models all around:
• One build button. Every model now gets the high-resolution photo texture.
• Whole-head scans line up all the way around, so ears, hair and the back of the head come out complete.
• Eyes are sharp and look straight ahead.
• Cleaner color around the nose.
• Clearer spoken guidance when the phone is behind your head.

## URLs

| Field | URL |
|---|---|
| Support URL | https://github.com/Jakobovski/Headform/issues |
| Marketing URL | https://github.com/Jakobovski/Headform |
| Privacy Policy URL | https://github.com/Jakobovski/Headform/blob/main/PRIVACY.md |

## App Privacy (nutrition label)

Answer **"No, we do not collect data from this app."** Apple defines
"collect" as transmitting data off the device in a way that the developer or
third parties can access it. Headform has no network code; everything is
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

> Headform is a free, open-source 3D face scanner (source:
> https://github.com/Jakobovski/Headform). No account or sign-in. It needs
> an iPhone with Face ID, because it uses the front TrueDepth camera.
>
> HOW TO TEST
> 1. Tap "New scan" and choose "My face". Hold the phone at arm's length,
>    tap the red record button, and follow the spoken prompts: turn your head
>    slowly left and right, then tilt it up and down (about 30 seconds). Tap
>    the button again to stop.
> 2. Open the scan in the list and tap "Build 3D model" (a few minutes).
>    Then rotate and zoom the model, and export it with "Send this scan"
>    (USDZ, STL, OBJ, PLY, GLB, or all as a .zip).
>
> FACE DATA (guideline 5.1.2)
> - What: the app records TrueDepth depth maps, color photos and ARKit face
>   tracking (ARFaceAnchor pose and geometry) of the user's own face or head.
> - Why: only to build a 3D model of the user's face or head, which is shown
>   to them and can be exported for things like 3D printing or fitting
>   glasses.
> - Not used for identification, authentication, advertising, analytics or
>   data mining.
> - Shared with: nobody. The app has no servers and makes no network
>   connections. Data leaves the phone only if the user exports or shares a
>   scan themselves. "Send Feedback" only opens an email the user writes and
>   sends from their own mail app.
> - Stored: in the app's own Documents folder on the device, until the user
>   deletes the scan or the app.
> - Privacy policy: https://github.com/Jakobovski/Headform/blob/main/PRIVACY.md

## Screenshots

6.9" iPhone (1320 x 2868), portrait, in `docs/app-store/screenshots/`. App Store
Connect now asks for the 6.1"/6.3" size as the main iPhone set, so the uploaded
copies are the 1206 x 2622 versions in `docs/app-store/screenshots/6.3in/`. The
six-shot set with side views (whole-head model) is for 1.0.1: don't upload it
before a build that includes the whole-head alignment and gaze fixes. No
real people's faces in public screenshots without Zohar's OK.
