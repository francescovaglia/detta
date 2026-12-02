#!/usr/bin/env python3
"""Build the macOS app icon set from a single square source image.

The source is the artwork as drawn, rounded corners and drop shadow baked in. macOS draws
its own shadow and expects the icon body to occupy 824 of a 1024 canvas, so this crops the
body out of the source, re-masks it with the system corner radius and re-pads it. Feeding
the raw image to Xcode instead gives an icon that looks a size too small and double-shadowed.

    python3 scripts/make_icon.py <source.jpg|png>
"""
import json
import pathlib
import sys

from PIL import Image, ImageDraw

# Apple's macOS icon grid: the rounded square is 824pt inside a 1024pt canvas, corner radius
# 185.4pt. Everything here is expressed as a fraction so it survives a change of canvas size.
CANVAS = 1024
BODY = 824
RADIUS_RATIO = 185.4 / 824
SIZES = [16, 32, 128, 256, 512]

OUT = pathlib.Path(__file__).resolve().parent.parent / "Detta/Assets.xcassets/AppIcon.appiconset"


def body_bounds(im: Image.Image) -> tuple[int, int, int, int]:
    """Locate the artwork's rounded square inside its background.

    The background is pure white and the body is a hair darker, so the edge is found by
    scanning a row a quarter of the way down, which is below the top corner curve and above
    the glyph. The square is then centred on that span.
    """
    w, h = im.size
    px = im.convert("RGB").load()
    row = int(h * 0.25)
    xs = [x for x in range(w) if sum(px[x, row]) / 3 < 252]
    if not xs:
        raise SystemExit("could not find the icon body: is the background white?")
    left, right = xs[0], xs[-1]
    side = right - left
    column = int(w * 0.5)
    ys = [y for y in range(h) if sum(px[column, y]) / 3 < 252]
    top = ys[0] if ys else (h - side) // 2
    return left, top, left + side, top + side


def main() -> None:
    if len(sys.argv) != 2:
        raise SystemExit(__doc__)
    source = Image.open(sys.argv[1]).convert("RGBA")
    box = body_bounds(source)
    print(f"body found at {box}, {box[2] - box[0]}px square")

    body = source.crop(box).resize((BODY, BODY), Image.LANCZOS)
    mask = Image.new("L", (BODY, BODY), 0)
    ImageDraw.Draw(mask).rounded_rectangle(
        (0, 0, BODY - 1, BODY - 1), radius=int(BODY * RADIUS_RATIO), fill=255
    )
    body.putalpha(mask)

    canvas = Image.new("RGBA", (CANVAS, CANVAS), (0, 0, 0, 0))
    canvas.paste(body, ((CANVAS - BODY) // 2, (CANVAS - BODY) // 2), body)

    OUT.mkdir(parents=True, exist_ok=True)
    for old in OUT.glob("*.png"):
        old.unlink()

    images = []
    for size in SIZES:
        for scale in (1, 2):
            pixels = size * scale
            name = f"icon_{size}x{size}{'@2x' if scale == 2 else ''}.png"
            canvas.resize((pixels, pixels), Image.LANCZOS).save(OUT / name)
            images.append(
                {"idiom": "mac", "scale": f"{scale}x", "size": f"{size}x{size}", "filename": name}
            )

    (OUT / "Contents.json").write_text(
        json.dumps({"images": images, "info": {"author": "xcode", "version": 1}}, indent=2) + "\n"
    )
    print(f"wrote {len(images)} icons to {OUT}")


if __name__ == "__main__":
    main()
