#!/usr/bin/env python3
"""Build the SMSGrid launcher icon from logo #1 — the "grid bubble".

The artwork is drawn from shapes (same drawing code as
/home/ubuntu/projects/smsgrid-logos/make_logos.py, logo_01) so there is no
bitmap to keep in sync:

  * adaptive foreground PNGs for every density (`mipmap-*dpi/ic_launcher_foreground.png`)
  * legacy launcher PNGs for pre-Android-8 launchers (`mipmap-*dpi/ic_launcher.png`)
  * `drawable/ic_launcher_background.xml` (navy gradient + teal glow)
  * `drawable/ic_launcher_monochrome.xml` (Android 13+ themed icon)
  * `mipmap-anydpi-v26/ic_launcher.xml`

Geometry: the 1024px artwork canvas is mapped onto the 108dp adaptive canvas
at SCALE dp/px, with the bubble's bounding box centred on (54, 54). At that
scale the whole bubble (tail included) stays inside the 66dp circular safe
zone, so no launcher mask cuts it off.

Run:  python3 tool/make_icon.py
Then: python3 tool/make_icon.py --preview   (also writes the preview sheet)
"""
from __future__ import annotations

import sys
from pathlib import Path

from PIL import Image, ImageChops, ImageDraw, ImageFilter, ImageFont

ROOT = Path(__file__).resolve().parent.parent
RES = ROOT / "android" / "app" / "src" / "main" / "res"
PREVIEW = ROOT.parent / "smsgrid-logos" / "icon-1-adaptive-preview.png"

S = 1024
TEAL = ((124, 243, 243), (34, 184, 214))
TEAL_BRIGHT = ((160, 250, 250), (86, 225, 230))
VIOLET = ((190, 168, 255), (124, 92, 255))
DARK = ((30, 46, 66), (16, 26, 40))
DARK2 = ((36, 54, 78), (20, 32, 48))
RIM = (36, 54, 74, 255)

# Adaptive-icon placement, in dp on the 108dp canvas.
SCALE = 0.072
OFFSET_X = 54 - 512 * SCALE  # 17.136
OFFSET_Y = 54 - 525 * SCALE  # 16.2

DENSITIES = [
    ("mdpi", 1.0),
    ("hdpi", 1.5),
    ("xhdpi", 2.0),
    ("xxhdpi", 3.0),
    ("xxxhdpi", 4.0),
]


def he(c):
    return tuple(int(c[i : i + 2], 16) for i in (1, 3, 5))


def grad(c1, c2, mix=0.55):
    small = Image.new("RGB", (96, 96))
    px = small.load()
    for y in range(96):
        for x in range(96):
            t = (x / 95) * mix + (y / 95) * (1 - mix)
            px[x, y] = tuple(int(c1[i] + (c2[i] - c1[i]) * t) for i in range(3))
    return small.resize((S, S), Image.BICUBIC).convert("RGBA")


def rmask(box, radius):
    m = Image.new("L", (S, S), 0)
    ImageDraw.Draw(m).rounded_rectangle(box, radius=radius, fill=255)
    return m


def pmask(points):
    m = Image.new("L", (S, S), 0)
    ImageDraw.Draw(m).polygon(points, fill=255)
    return m


def union(*masks):
    out = masks[0]
    for m in masks[1:]:
        out = ImageChops.lighter(out, m)
    return out


def fill_mask(base, mask, colors, glow=None, blur=44, glow_alpha=110):
    if glow:
        g = Image.new("RGBA", (S, S), (0, 0, 0, 0))
        solid = Image.new("RGBA", (S, S), tuple(glow) + (glow_alpha,))
        g.paste(solid, (0, 0), mask)
        g = g.filter(ImageFilter.GaussianBlur(blur))
        base.alpha_composite(g)
    layer = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    layer.paste(grad(colors[0], colors[1]), (0, 0), mask)
    base.alpha_composite(layer)


def bubble_mask(l, t, r, b, rad, tail, side):
    m = rmask((l, t, r, b), rad)
    if tail == "bl":
        tm = pmask([(l + 30, b - 120), (l + 30, b + 110), (l + 220, b - 30)])
    elif tail == "br":
        tm = pmask([(r - 30, b - 120), (r - 30, b + 110), (r - 220, b - 30)])
    elif tail == "bl_in":
        tm = pmask([(l + 150, b - 10), (l + 60, b + 120), (l + 300, b - 10)])
    else:
        tm = pmask([(r - 150, b - 10), (r - 60, b + 120), (r - 300, b - 10)])
    return union(m, tm)


def background():
    """The rounded navy tile behind the legacy (pre-adaptive) launcher icon."""
    base = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    tile = grad(he("#0E1826"), he("#05070D"), mix=0.35)
    tile_mask = rmask((0, 0, S - 1, S - 1), 232)
    base.alpha_composite(Image.composite(tile, Image.new("RGBA", (S, S), (0, 0, 0, 0)), tile_mask))
    glow = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    ImageDraw.Draw(glow).ellipse((110, 500, 914, 1220), fill=(86, 225, 230, 34))
    glow = glow.filter(ImageFilter.GaussianBlur(110))
    glow.putalpha(ImageChops.multiply(glow.getchannel("A"), tile_mask))
    base.alpha_composite(glow)
    rim = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    ImageDraw.Draw(rim).rounded_rectangle((3, 3, S - 4, S - 4), radius=230, outline=RIM, width=5)
    base.alpha_composite(rim)
    return base


def draw_bubble(base):
    """Logo #1's bubble: teal chat bubble holding a 2x2 grid, one tile lit."""
    outer = bubble_mask(168, 196, 856, 744, 190, "bl", "bl")
    inner = union(
        rmask((190, 218, 834, 722), 170),
        pmask([(232, 690), (232, 852), (378, 722)]),
    )
    fill_mask(base, outer, TEAL, glow=(86, 225, 230), blur=54, glow_alpha=100)
    fill_mask(base, inner, DARK)
    tiles = [
        (270, 292, 468, 466),
        (492, 292, 690, 466),
        (270, 490, 468, 664),
        (492, 490, 690, 664),
    ]
    fill_mask(base, rmask(tiles[0], 42), TEAL_BRIGHT, glow=(86, 225, 230), blur=26, glow_alpha=120)
    fill_mask(base, rmask(tiles[1], 42), VIOLET)
    fill_mask(base, rmask(tiles[2], 42), DARK2)
    fill_mask(base, rmask(tiles[3], 42), DARK2)
    draw = ImageDraw.Draw(base)
    for box, col in (
        (tiles[1], (255, 255, 255, 230)),
        (tiles[2], (120, 150, 180, 220)),
        (tiles[3], (120, 150, 180, 220)),
    ):
        for k in range(3):
            cy = box[1] + 48 + k * 38
            draw.rounded_rectangle(
                (box[0] + 34, cy, box[2] - 42 - k * 14, cy + 16), 8, fill=col
            )
    return base


def adaptive_foreground_sprite():
    """The bubble with its glow on a transparent canvas, already at 108dp scale."""
    return draw_bubble(Image.new("RGBA", (S, S), (0, 0, 0, 0)))


def legacy_artwork():
    return draw_bubble(background())


def rr_path(l, t, r, b, rad):
    """Rounded-rectangle path in 1024-space for a VectorDrawable."""
    return (
        f"M{l + rad},{t} H{r - rad} A{rad},{rad} 0 0 1 {r},{t + rad} "
        f"V{b - rad} A{rad},{rad} 0 0 1 {r - rad},{b} "
        f"H{l + rad} A{rad},{rad} 0 0 1 {l},{b - rad} "
        f"V{t + rad} A{rad},{rad} 0 0 1 {l + rad},{t} Z"
    )


def mono_xml():
    outer = rr_path(168, 196, 856, 744, 190)
    inner = rr_path(190, 218, 834, 722, 170)
    ring = f"{outer} {inner}"
    tail = "M198,650 L206,836 L376,720"
    tiles = [
        (270, 292, 468, 466, "1"),
        (492, 292, 690, 466, "0.72"),
        (270, 490, 468, 664, "0.45"),
        (492, 490, 690, 664, "0.45"),
    ]
    rows = [
        '    <!-- Speech bubble: outer + inner rounded rect with evenOdd leaves a ring; tail is a stroked V. -->',
        f'    <path android:fillColor="#FFFFFFFF" android:fillType="evenOdd" android:pathData="{ring}" />',
        f'    <path android:strokeColor="#FFFFFFFF" android:strokeWidth="38" android:strokeLineCap="round" '
        f'android:strokeLineJoin="round" android:fillColor="#00000000" android:pathData="{tail}" />',
        "    <!-- 2x2 grid: top row lit, bottom row dim. -->",
    ]
    for l, t, r, b, alpha in tiles:
        rows.append(
            f'    <path android:fillColor="#FFFFFFFF" android:fillAlpha="{alpha}" '
            f'android:pathData="{rr_path(l, t, r, b, 42)}" />'
        )
    return (
        '<?xml version="1.0" encoding="utf-8"?>\n'
        "<!-- Themed (Android 13+) icon: the grid bubble as a single-colour mask. -->\n"
        '<vector xmlns:android="http://schemas.android.com/apk/res/android"\n'
        '    android:width="108dp"\n'
        '    android:height="108dp"\n'
        '    android:viewportWidth="108"\n'
        '    android:viewportHeight="108">\n'
        f'    <group android:translateX="{OFFSET_X:.3f}" android:translateY="{OFFSET_Y:.3f}"\n'
        f'        android:scaleX="{SCALE}" android:scaleY="{SCALE}">\n'
        + "\n".join(rows)
        + "\n    </group>\n</vector>\n"
    )


BACKGROUND_XML = """<?xml version="1.0" encoding="utf-8"?>
<!-- Adaptive-icon backdrop: the logo's navy gradient with the soft teal glow
     low-centre, so the launched icon matches the logo artwork. -->
<vector xmlns:android="http://schemas.android.com/apk/res/android"
    xmlns:aapt="http://schemas.android.com/aapt"
    android:width="108dp"
    android:height="108dp"
    android:viewportWidth="108"
    android:viewportHeight="108">
    <path android:pathData="M0,0h108v108h-108z">
        <aapt:attr name="android:fillColor">
            <gradient
                android:type="linear"
                android:startX="0"
                android:startY="0"
                android:endX="108"
                android:endY="108">
                <item android:offset="0" android:color="#FF0E1826" />
                <item android:offset="1" android:color="#FF05070D" />
            </gradient>
        </aapt:attr>
    </path>
    <path android:pathData="M0,0h108v108h-108z">
        <aapt:attr name="android:fillColor">
            <gradient
                android:type="radial"
                android:centerX="54"
                android:centerY="82"
                android:gradientRadius="50">
                <item android:offset="0" android:color="#2456E1E6" />
                <item android:offset="1" android:color="#0056E1E6" />
            </gradient>
        </aapt:attr>
    </path>
</vector>
"""

ADAPTIVE_XML = """<?xml version="1.0" encoding="utf-8"?>
<adaptive-icon xmlns:android="http://schemas.android.com/apk/res/android">
    <background android:drawable="@drawable/ic_launcher_background" />
    <foreground android:drawable="@mipmap/ic_launcher_foreground" />
    <monochrome android:drawable="@drawable/ic_launcher_monochrome" />
</adaptive-icon>
"""


def write_mark():
    """Transparent logo mark for the in-app splash screen (assets/logo_mark.png)."""
    sprite = adaptive_foreground_sprite()
    # Square crop around the bubble (tail included) with glow room on every side.
    box = (512 - 400, 525 - 400, 512 + 400, 525 + 400)
    out = Path(__file__).resolve().parent.parent / "assets" / "logo_mark.png"
    sprite.crop(box).resize((256, 256), Image.LANCZOS).save(out, optimize=True)
    print("wrote splash mark", out)


def write_resources():
    sprite = adaptive_foreground_sprite()
    art = legacy_artwork()
    for folder, d in DENSITIES:
        out = RES / f"mipmap-{folder}"
        out.mkdir(parents=True, exist_ok=True)

        # Foreground: 108dp canvas, artwork pasted at its safe-zone position.
        side = round(108 * d)
        canvas = Image.new("RGBA", (side, side), (0, 0, 0, 0))
        art_side = round(S * SCALE * d)
        scaled = sprite.resize((art_side, art_side), Image.LANCZOS)
        canvas.alpha_composite(scaled, (round(OFFSET_X * d), round(OFFSET_Y * d)))
        canvas.save(out / "ic_launcher_foreground.png", optimize=True)

        # Legacy icon: the full tile with background, at the launcher's px size.
        size = round(48 * d)
        art.resize((size, size), Image.LANCZOS).save(out / "ic_launcher.png", optimize=True)

    (RES / "drawable" / "ic_launcher_background.xml").write_text(BACKGROUND_XML)
    (RES / "drawable" / "ic_launcher_monochrome.xml").write_text(mono_xml())
    (RES / "mipmap-anydpi-v26" / "ic_launcher.xml").write_text(ADAPTIVE_XML)
    old = RES / "drawable" / "ic_launcher_foreground.xml"
    if old.exists():
        old.unlink()
    print("wrote adaptive + legacy launcher icons to", RES)


# --------------------------------------------------------------------------
# Preview sheet: what the launcher will show under the common masks.
# --------------------------------------------------------------------------

def background_art(px):
    """Approximation of the vector background (same colours/stops) for preview."""
    img = Image.new("RGBA", (px, px))
    px_a = img.load()
    c1, c2 = (14, 24, 38), (5, 7, 13)
    for y in range(px):
        for x in range(px):
            t = ((x + y) / (2 * (px - 1)))
            r = int(c1[0] + (c2[0] - c1[0]) * t)
            g = int(c1[1] + (c2[1] - c1[1]) * t)
            b = int(c1[2] + (c2[2] - c1[2]) * t)
            px_a[x, y] = (r, g, b, 255)
    glow = Image.new("RGBA", (px, px), (0, 0, 0, 0))
    cx, cy = px * 0.5, px * (82 / 108)
    rad = px * (50 / 108)
    ImageDraw.Draw(glow).ellipse((cx - rad, cy - rad, cx + rad, cy + rad), fill=(86, 225, 230, 36))
    glow = glow.filter(ImageFilter.GaussianBlur(px * 0.10))
    img.alpha_composite(glow)
    return img


def masked(img, kind, px):
    mask = Image.new("L", (px, px), 0)
    d = ImageDraw.Draw(mask)
    if kind == "circle":
        d.ellipse((0, 0, px - 1, px - 1), fill=255)
    elif kind == "squircle":
        r = int(px * 0.42)
        d.rounded_rectangle((0, 0, px - 1, px - 1), radius=r, fill=255)
    else:  # rounded square
        r = int(px * 0.22)
        d.rounded_rectangle((0, 0, px - 1, px - 1), radius=r, fill=255)
    out = Image.new("RGBA", (px, px), (0, 0, 0, 0))
    out.paste(img, (0, 0), mask)
    return out


def font(size):
    for p in (
        "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
        "/usr/share/fonts/truetype/liberation/LiberationSans-Regular.ttf",
    ):
        if Path(p).exists():
            return ImageFont.truetype(p, size)
    return ImageFont.load_default()


def viewport(full, out_px):
    """What a launcher shows: the central 72dp of the 108dp canvas."""
    P = full.width
    pad = round(P * 18 / 108)
    crop = full.crop((pad, pad, P - pad, P - pad))
    return crop.resize((out_px, out_px), Image.LANCZOS)


def preview():
    # 4x the 108dp canvas = 432px, matching xxxhdpi.
    P = 432
    bg = background_art(P)
    fg = adaptive_foreground_sprite().resize(
        (round(S * SCALE * 4), round(S * SCALE * 4)), Image.LANCZOS
    )
    full = bg.copy()
    full.alpha_composite(fg, (round(OFFSET_X * 4), round(OFFSET_Y * 4)))
    vis = viewport(full, 220)

    W, H = 1180, 744
    sheet = Image.new("RGB", (W, H), (243, 245, 250))
    d = ImageDraw.Draw(sheet)
    f_title, f_lbl = font(26), font(17)
    d.text((36, 24), "SMSGrid icon #1 — adaptive launcher preview", fill=(17, 24, 39), font=f_title)

    # Row 1: the three launcher masks, each showing the 72dp viewport.
    x = 36
    for kind, label in (("circle", "Circle mask"), ("squircle", "Squircle mask"), ("rounded", "Rounded square")):
        T = 220
        m = masked(vis, kind, T)
        sh = Image.new("RGBA", (T + 40, T + 40), (0, 0, 0, 0))
        ImageDraw.Draw(sh).ellipse((14, 18, T + 26, T + 30), fill=(15, 23, 42, 42))
        sh = sh.filter(ImageFilter.GaussianBlur(12)) if kind == "circle" else sh.filter(ImageFilter.GaussianBlur(14))
        sheet.paste(sh, (x - 20, 80 - 18), sh)
        sheet.paste(m, (x, 80), m)
        d.text((x, 80 + T + 12), label, fill=(71, 85, 105), font=f_lbl)
        x += T + 44

    # Right: the whole 108dp canvas with the 66dp safe-zone ring drawn over it.
    sx = 900
    d.text((sx, 80), "108dp layer + safe zone", fill=(71, 85, 105), font=f_lbl)
    side = 216
    sheet.paste(full.resize((side, side), Image.LANCZOS), (sx, 110))
    cx = sx + side / 2
    cy = 110 + side / 2
    rr = side * 66 / 108 / 2
    d.ellipse((cx - rr, cy - rr, cx + rr, cy + rr), outline=(244, 63, 94), width=2)
    d.text((sx, 110 + side + 8), "red = 66dp safe zone", fill=(244, 63, 94), font=font(13))

    # Row 2 left: legacy (pre-adaptive) icons on the sheet's light surface.
    y = 398
    d.text((36, y), "Legacy launcher icons (48 / 72 / 96 / 144 px)", fill=(17, 24, 39), font=f_lbl)
    art = legacy_artwork()
    xs = 36
    for s in (48, 72, 96, 144):
        ic = art.resize((s, s), Image.LANCZOS)
        sheet.paste(ic, (xs, y + 34 + (144 - s) // 2), ic)
        xs += s + 26

    # Row 2 right: themed (monochrome) icon on a dark Material surface.
    tx = 650
    d.text((tx, y), "Themed icon (monochrome, Material You tint)", fill=(17, 24, 39), font=f_lbl)
    d.rounded_rectangle((tx, y + 34, tx + 270, y + 190), radius=28, fill=(28, 32, 44))
    big = mono_preview(432, (199, 210, 254))
    pad = round(432 * 18 / 108)
    big = big.crop((pad, pad, 432 - pad, 432 - pad))
    m96 = big.resize((96, 96), Image.LANCZOS)
    m48 = big.resize((48, 48), Image.LANCZOS)
    sheet.paste(m96, (tx + 34, y + 34 + 31), m96)
    sheet.paste(m48, (tx + 172, y + 34 + 55), m48)

    # Row 3: adaptive icon at real small launcher sizes.
    y2 = 598
    d.text((36, y2), "Adaptive icon at 48 / 72 / 96 px", fill=(17, 24, 39), font=f_lbl)
    xs = 36
    for s in (48, 72, 96):
        ic = masked(vis.resize((s, s), Image.LANCZOS), "squircle", s)
        sheet.paste(ic, (xs, y2 + 28), ic)
        xs += s + 24

    sheet.save(PREVIEW)
    print("wrote preview", PREVIEW)


def mono_preview(px, tint):
    """Rasterise the monochrome vector's geometry for the preview sheet."""
    k = px / 108.0

    def m(x, y):
        return ((OFFSET_X + x * SCALE) * k, (OFFSET_Y + y * SCALE) * k)

    layer = Image.new("RGBA", (px, px), (0, 0, 0, 0))

    # ring via outer minus inner
    ring = Image.new("L", (px, px), 0)
    ImageDraw.Draw(ring).rounded_rectangle(
        (*m(168, 196), *m(856, 744)), radius=190 * SCALE * k, fill=255
    )
    hole = Image.new("L", (px, px), 0)
    ImageDraw.Draw(hole).rounded_rectangle(
        (*m(190, 218), *m(834, 722)), radius=170 * SCALE * k, fill=255
    )
    ring = ImageChops.subtract(ring, hole)
    tail = Image.new("L", (px, px), 0)
    td = ImageDraw.Draw(tail)
    pts = [m(198, 650), m(206, 836), m(376, 720)]
    w = max(1, round(38 * SCALE * k))
    td.line(pts, fill=255, width=w, joint="curve")
    for pt in pts:
        td.ellipse((pt[0] - w / 2, pt[1] - w / 2, pt[0] + w / 2, pt[1] + w / 2), fill=255)
    combined = ImageChops.lighter(ring, tail)
    for l, t, r, b, a in (
        (270, 292, 468, 466, 255),
        (492, 292, 690, 466, 184),
        (270, 490, 468, 664, 115),
        (492, 490, 690, 664, 115),
    ):
        tl = Image.new("L", (px, px), 0)
        ImageDraw.Draw(tl).rounded_rectangle(
            (*m(l, t), *m(r, b)), radius=42 * SCALE * k, fill=a
        )
        combined = ImageChops.lighter(combined, tl)
    solid = Image.new("RGBA", (px, px), tint + (255,))
    layer.paste(solid, (0, 0), combined)
    return layer


if __name__ == "__main__":
    write_resources()
    write_mark()
    if "--preview" in sys.argv:
        preview()
