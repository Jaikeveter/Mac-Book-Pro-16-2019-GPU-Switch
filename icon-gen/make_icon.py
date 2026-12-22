#!/usr/bin/env python3
"""Generate AppIcon.icns and AppIcon.png for GPU Switch.

Requires Pillow and numpy. Run with a Python that has them:
    python3 make_icon.py
"""
import math
import os
import subprocess
import sys

import numpy as np
from PIL import Image, ImageDraw, ImageFilter, ImageFont

OUT_DIR = os.path.dirname(os.path.abspath(__file__))
S = 2048  # master canvas (2x of 1024)

FONT_SF = "/System/Library/Fonts/SFNS.ttf"


def mix(c0, c1, t):
    return tuple(int(round(a + (b - a) * t)) for a, b in zip(c0, c1))


def lerp_rgb(c0, c1, t):
    t = np.clip(t, 0.0, 1.0)[..., None]
    return np.array(c0, dtype=np.float32) * (1 - t) + np.array(c1, dtype=np.float32) * t


def background(size):
    """Blue-to-violet diagonal gradient with two soft glows."""
    y, x = np.mgrid[0:size, 0:size].astype(np.float32)
    t = (x + y) / (2.0 * size - 2.0)
    # three-stop gradient
    c0 = np.array([18, 118, 230], dtype=np.float32)   # #1276E6
    c1 = np.array([63, 72, 224], dtype=np.float32)    # #3F48E0
    c2 = np.array([116, 58, 214], dtype=np.float32)   # #743AD6
    first = lerp_rgb(c0, c1, t * 2)
    second = lerp_rgb(c1, c2, (t - 0.5) * 2)
    rgb = np.where((t < 0.5)[..., None], first, second)

    # top-left cyan glow
    cx, cy, r = size * 0.26, size * 0.20, size * 0.62
    d = np.sqrt((x - cx) ** 2 + (y - cy) ** 2) / r
    glow = np.clip(1 - d, 0, 1) ** 2 * 0.42
    rgb = rgb * (1 - glow[..., None]) + np.array([96, 220, 255], dtype=np.float32) * glow[..., None]

    # bottom-right violet glow
    cx, cy, r = size * 0.82, size * 0.86, size * 0.55
    d = np.sqrt((x - cx) ** 2 + (y - cy) ** 2) / r
    glow = np.clip(1 - d, 0, 1) ** 2 * 0.50
    rgb = rgb * (1 - glow[..., None]) + np.array([170, 110, 255], dtype=np.float32) * glow[..., None]

    # very subtle darkening towards corners for depth
    d = np.sqrt((x - size / 2) ** 2 + (y - size / 2) ** 2) / (size * 0.72)
    rgb *= (1 - 0.10 * np.clip(d, 0, 1) ** 2)[..., None]

    # dither to avoid banding
    rng = np.random.default_rng(7)
    rgb += rng.uniform(-0.5, 0.5, rgb.shape).astype(np.float32)

    rgb = np.clip(rgb, 0, 255).astype(np.uint8)
    return Image.fromarray(rgb, "RGB").convert("RGBA")


def rounded_mask(size, box, radius, superellipse=True):
    """White filled rounded-rect mask on transparent canvas."""
    mask = Image.new("L", (size, size), 0)
    d = ImageDraw.Draw(mask)
    if superellipse:
        # Apple-like squircle: superellipse with exponent ~5, approximated
        # per-row inside the bounding box.
        x0, y0, x1, y1 = box
        w, h = x1 - x0, y1 - y0
        cx, cy = (x0 + x1) / 2, (y0 + y1) / 2
        a, b = w / 2, h / 2
        n = 5.0
        for py in range(int(y0), int(y1) + 1):
            ny = abs((py - cy) / b)
            if ny >= 1:
                half = 0
            else:
                half = a * (1 - ny ** n) ** (1 / n)
            d.line([(cx - half, py), (cx + half, py)], fill=255, width=1)
        # This superellipse fills corners fully; interpolate to a rounded look
        # by blending with an actual rounded rectangle mask.
        rr = Image.new("L", (size, size), 0)
        ImageDraw.Draw(rr).rounded_rectangle(box, radius=radius, fill=255)
        mask = Image.blend(mask, rr, 0.55)
    else:
        d.rounded_rectangle(box, radius=radius, fill=255)
    return mask


def scaled(box, k):
    return tuple(int(round(v * k)) for v in box)


def make_master(size=S):
    k = size / 1024.0
    # ---------------- background squircle ----------------
    bg = background(size)
    # Big Sur grid: 824px icon body on a 1024px canvas (100px margin)
    body = scaled((100, 100, 924, 924), k)
    mask = rounded_mask(size, body, radius=int(184 * k))
    img = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    img.paste(bg, (0, 0), mask)

    draw = ImageDraw.Draw(img, "RGBA")

    # inner edge highlight
    hl = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    ImageDraw.Draw(hl).rounded_rectangle(body, radius=int(184 * k),
                                         outline=(255, 255, 255, 60),
                                         width=int(5 * k))
    img = Image.alpha_composite(img, hl)
    draw = ImageDraw.Draw(img, "RGBA")

    # ---------------- chip geometry ----------------
    face = scaled((318, 318, 706, 706), k)
    face_r = int(88 * k)
    pin_w = 42 * k
    pin_l = 78 * k
    pin_r = 22 * k
    offsets = [-152, -76, 0, 76, 152]

    # Build chip silhouette (face + pins) as an alpha shape for shadow
    chip = Image.new("L", (size, size), 0)
    cd = ImageDraw.Draw(chip)
    cd.rounded_rectangle(face, radius=face_r, fill=255)
    for off in offsets:
        c = 512 + off
        # top / bottom pins
        cd.rounded_rectangle(scaled((c - 21, 318 - 72, c + 21, 318 + 8), k), radius=pin_r, fill=255)
        cd.rounded_rectangle(scaled((c - 21, 698, c + 21, 706 + 72), k), radius=pin_r, fill=255)
        # left / right pins
        cd.rounded_rectangle(scaled((318 - 72, c - 21, 318 + 8, c + 21), k), radius=pin_r, fill=255)
        cd.rounded_rectangle(scaled((698, c - 21, 706 + 72, c + 21), k), radius=pin_r, fill=255)

    # soft drop shadow
    shadow = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    shadow.putalpha(chip)
    shadow = shadow.filter(ImageFilter.GaussianBlur(int(26 * k)))
    # tint shadow to deep indigo and offset down
    tint = Image.new("RGBA", (size, size), (16, 10, 60, 150))
    tint.putalpha(shadow.split()[3].point(lambda a: int(a * 0.62)))
    img = Image.alpha_composite(img, Image.new("RGBA", (size, size), (0, 0, 0, 0)))
    shifted = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    shifted.paste(tint, (0, int(18 * k)), tint)
    img.alpha_composite(shifted)
    draw = ImageDraw.Draw(img, "RGBA")

    # ---------------- pins ----------------
    pin_fill = (240, 247, 255, 245)
    pin_edge = (255, 255, 255, 255)
    for off in offsets:
        c = 512 + off
        rects = [
            (c - 21, 318 - 72, c + 21, 318 + 8),
            (c - 21, 698, c + 21, 706 + 72),
            (318 - 72, c - 21, 318 + 8, c + 21),
            (698, c - 21, 706 + 72, c + 21),
        ]
        for r in rects:
            draw.rounded_rectangle(scaled(r, k), radius=pin_r, fill=pin_fill,
                                   outline=(255, 255, 255, 255), width=int(1.5 * k))

    # ---------------- chip face ----------------
    face_img = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    # vertical white-to-ice gradient as face fill
    fw, fh = face[2] - face[0], face[3] - face[1]
    grad = Image.new("RGB", (1, fh))
    for i in range(fh):
        t = i / max(1, fh - 1)
        c = mix((255, 255, 255), (224, 235, 255), min(1.0, t * 1.25))
        grad.putpixel((0, i), c)
    grad = grad.resize((fw, fh))
    fmask = Image.new("L", (size, size), 0)
    ImageDraw.Draw(fmask).rounded_rectangle(face, radius=face_r, fill=255)
    face_img.paste(grad, (face[0], face[1]), fmask.crop(face))
    # face inner border
    ImageDraw.Draw(face_img).rounded_rectangle(face, radius=face_r,
                                               outline=(255, 255, 255, 255),
                                               width=int(3 * k))
    img.alpha_composite(face_img)
    draw = ImageDraw.Draw(img, "RGBA")

    # subtle chip highlight arc at top-left of face
    arc = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    ad = ImageDraw.Draw(arc)
    ad.rounded_rectangle(scaled((330, 330, 694, 694), k), radius=int(78 * k),
                         outline=(255, 255, 255, 160), width=int(6 * k))
    # mask arc to only top-left area
    clip = Image.new("L", (size, size), 0)
    ImageDraw.Draw(clip).polygon([(int(px * k), int(py * k)) for px, py in [(318, 318), (700, 318), (318, 700)]], fill=255)
    arc.putalpha(Image.composite(arc.split()[3], Image.new("L", (size, size), 0), clip))
    img.alpha_composite(arc)
    draw = ImageDraw.Draw(img, "RGBA")

    # ---------------- GPU text ----------------
    try:
        font = ImageFont.truetype(FONT_SF, int(178 * k))
        try:
            font.set_variation_by_name("Heavy")
        except Exception:
            pass
    except Exception:
        font = ImageFont.truetype("/System/Library/Fonts/Supplemental/Arial Bold.ttf", int(178 * k))
    text = "GPU"
    # measure and center visually in upper-middle of chip face
    bbox = draw.textbbox((0, 0), text, font=font)
    tw, th = bbox[2] - bbox[0], bbox[3] - bbox[1]
    tx = 512 * k - tw / 2 - bbox[0]
    ty = 455 * k - th / 2 - bbox[1]
    draw.text((tx, ty), text, font=font, fill=(23, 32, 71, 255))

    # ---------------- swap badge ----------------
    bx, by = 748 * k, 748 * k
    br = 104 * k
    # white outer ring
    draw.ellipse([bx - br - 12 * k, by - br - 12 * k, bx + br + 12 * k, by + br + 12 * k],
                 fill=(255, 255, 255, 255))
    # amber disc with slight vertical gradient
    badge = Image.new("RGBA", (int(2 * br) + 4, int(2 * br) + 4), (0, 0, 0, 0))
    bd = ImageDraw.Draw(badge)
    diam = int(2 * br)
    for yy in range(diam):
        t = yy / max(1, diam - 1)
        col = mix((255, 201, 60), (246, 150, 20), t)
        bd.line([(0, yy), (diam, yy)], fill=col + (255,))
    bmask = Image.new("L", badge.size, 0)
    ImageDraw.Draw(bmask).ellipse([0, 0, diam - 1, diam - 1], fill=255)
    badge.putalpha(bmask)
    img.alpha_composite(badge, (int(bx - br), int(by - br)))
    draw = ImageDraw.Draw(img, "RGBA")

    # arrows (dark indigo) inside badge
    dark = (30, 27, 75, 255)
    lw = int(17 * k)
    # right-pointing arrow (top)
    y1 = by - 27 * k
    draw.line([(bx - 42 * k, y1), (bx + 24 * k, y1)], fill=dark, width=lw)
    # round caps
    for ex in (bx - 42 * k, bx + 24 * k):
        draw.ellipse([ex - lw / 2, y1 - lw / 2, ex + lw / 2, y1 + lw / 2], fill=dark)
    draw.polygon([(bx + 24 * k, y1 - 27 * k), (bx + 52 * k, y1), (bx + 24 * k, y1 + 27 * k)], fill=dark)
    # left-pointing arrow (bottom)
    y2 = by + 27 * k
    draw.line([(bx - 24 * k, y2), (bx + 42 * k, y2)], fill=dark, width=lw)
    for ex in (bx - 24 * k, bx + 42 * k):
        draw.ellipse([ex - lw / 2, y2 - lw / 2, ex + lw / 2, y2 + lw / 2], fill=dark)
    draw.polygon([(bx - 24 * k, y2 - 27 * k), (bx - 52 * k, y2), (bx - 24 * k, y2 + 27 * k)], fill=dark)

    return img


def export(master):
    master_path = os.path.join(OUT_DIR, "AppIcon-1024.png")
    master.resize((1024, 1024), Image.LANCZOS).save(master_path)

    iconset = os.path.join(OUT_DIR, "AppIcon.iconset")
    if os.path.isdir(iconset):
        for f in os.listdir(iconset):
            os.remove(os.path.join(iconset, f))
    os.makedirs(iconset, exist_ok=True)

    specs = [
        ("icon_16x16.png", 16),
        ("icon_16x16@2x.png", 32),
        ("icon_32x32.png", 32),
        ("icon_32x32@2x.png", 64),
        ("icon_128x128.png", 128),
        ("icon_128x128@2x.png", 256),
        ("icon_256x256.png", 256),
        ("icon_256x256@2x.png", 512),
        ("icon_512x512.png", 512),
        ("icon_512x512@2x.png", 1024),
    ]
    for name, px in specs:
        master.resize((px, px), Image.LANCZOS).save(os.path.join(iconset, name))

    icns = os.path.join(OUT_DIR, "AppIcon.icns")
    if os.path.exists(icns):
        os.remove(icns)
    subprocess.run(["iconutil", "-c", "icns", iconset, "-o", icns], check=True)
    print("Generated:", master_path)
    print("Generated:", icns)


if __name__ == "__main__":
    master = make_master()
    export(master)
