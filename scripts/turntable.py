"""Render the README's looping turntable (.webp or .gif) from a finished scan.

    swift build -c release --package-path Packages/HeadformCore
    python3 scripts/turntable.py MODEL.ply docs/images/scan-turntable.webp \
        --center=-0.008,-0.01,-0.08 --radius 0.29

MODEL.ply is a `headform reconstruct` result (with model_texture.jpg beside it). Needs macOS and Pillow, and ffmpeg for GIFs. --swing 80 turns side to
side instead of all the way around; --shaded leaves the color off.
"""
import argparse, math, pathlib, subprocess, tempfile
from PIL import Image

p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
p.add_argument("ply")
p.add_argument("out")
p.add_argument("--center", default="0,0,0", help="point to turn around, in meters")
p.add_argument("--radius", type=float, default=0.23, help="how much fits in view, in meters")
p.add_argument("--pitch", type=float, default=0.05)
p.add_argument("--frames", type=int, default=150)
p.add_argument("--fps", type=float, default=25)
p.add_argument("--size", type=int, default=420, help="width and height in pixels")
p.add_argument("--colors", type=int, default=160, help="GIF palette size")
p.add_argument("--quality", type=int, default=75, help="WebP quality")
p.add_argument("--swing", type=float, help="swing this many degrees each way instead of a full turn")
p.add_argument("--shaded", action="store_true")
a = p.parse_args()

package = pathlib.Path(__file__).resolve().parent.parent / "Packages/HeadformCore"
bins = subprocess.check_output(["swift", "build", "-c", "release", "--package-path", package, "--show-bin-path"], text=True).strip()
n = a.frames
# The last frame stops one step short of the first, so the loop has no pause.
yaws = [a.swing * math.sin(2 * math.pi * i / n) if a.swing else 360 * i / n for i in range(n)]

with tempfile.TemporaryDirectory() as tmp:
    done = 0
    for k in range(0, n, 6):
        part = yaws[k:k + 6]
        sheet = f"{tmp}/sheet.png"
        view = ",".join([a.center, str(a.radius), str(a.pitch)] + [f"{y:.3f}" for y in part])
        subprocess.run([f"{bins}/headform", "render", a.ply, "--view", view,
                        "--size", str(a.size), "--out", sheet] + (["--shaded"] if a.shaded else []),
                       check=True, stdout=subprocess.DEVNULL)
        im = Image.open(sheet).convert("RGB")
        w = im.width // len(part)
        for j in range(len(part)):
            im.crop((j * w, 0, (j + 1) * w, im.height)).resize((a.size, a.size), Image.LANCZOS).save(f"{tmp}/f{done:03}.png")
            done += 1
    frames = [Image.open(f"{tmp}/f{i:03}.png") for i in range(n)]
    if a.out.endswith(".webp"):
        frames[0].save(a.out, save_all=True, append_images=frames[1:], duration=round(1000 / a.fps), loop=0, quality=a.quality, method=6)
    else:
        subprocess.run(["ffmpeg", "-y", "-loglevel", "error", "-framerate", str(a.fps), "-i", f"{tmp}/f%03d.png", "-filter_complex",
                        f"split[x][y];[x]palettegen=max_colors={a.colors}:stats_mode=full[p];[y][p]paletteuse=dither=bayer:bayer_scale=5:diff_mode=rectangle",
                        "-loop", "0", a.out], check=True)
print(f"{a.out}: {pathlib.Path(a.out).stat().st_size / 1e6:.1f} MB, {n} frames, {n / a.fps:.1f} s")
