#!/usr/bin/env python3
"""Builds every DexCast app icon from the Studio Lens artwork (assets/raw/studio-lens-1024.jpg).

  macOS:   assets/AppIcon.icns  (DexCast.app and DexCastViewer.app; PNG chunks 16 px .. 1024 px)
  Android: android/app/src/main/res/mipmap-*/ic_launcher.png  (48 .. 192 px, full bleed)

Pure Python + Pillow, so it runs on Linux CI and on the Mac (no iconutil needed).
"""
import io
import os
import struct
import sys

from PIL import Image, ImageChops, ImageDraw, ImageFilter

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC = os.path.join(ROOT, "assets", "raw", "studio-lens-1024.jpg")

# macOS Big Sur+ icon grid: 1024 canvas, 824 pt rounded-square body (about 80%), continuous corners.
CANVAS, BODY = 1024, 824


def squircle_mask(size, n=5.0, ss=4):
    """Superellipse |x|^n + |y|^n <= 1 (Apple-style continuous corners), antialiased by supersampling."""
    big = size * ss
    m = Image.new("L", (big, big), 0)
    px = m.load()
    r = big / 2.0
    # Fill row by row: x extent for each y.
    d = ImageDraw.Draw(m)
    for y in range(big):
        ny = abs((y + 0.5 - r) / r)
        if ny >= 1:
            continue
        nx = (1 - ny ** n) ** (1 / n)
        x0, x1 = r - nx * r, r + nx * r
        d.line([(x0, y), (x1, y)], fill=255)
    return m.resize((size, size), Image.Resampling.LANCZOS)


def mac_master(src):
    art = src.convert("RGB").resize((BODY, BODY), Image.Resampling.LANCZOS)
    mask = squircle_mask(BODY)
    body = Image.new("RGBA", (BODY, BODY))
    body.paste(art, (0, 0))
    body.putalpha(mask)
    off = (CANVAS - BODY) // 2
    canvas = Image.new("RGBA", (CANVAS, CANVAS), (0, 0, 0, 0))
    # Soft native drop shadow, slightly below the body.
    shadow = Image.new("L", (CANVAS, CANVAS), 0)
    shadow.paste(mask.point(lambda v: v * 0.32), (off, off + 10))
    shadow = shadow.filter(ImageFilter.GaussianBlur(14))
    canvas.paste(Image.new("RGBA", (CANVAS, CANVAS), (0, 0, 0, 255)), (0, 0), shadow)
    canvas.alpha_composite(body, (off, off))
    return canvas


def png_bytes(img, px):
    out = io.BytesIO()
    img.resize((px, px), Image.Resampling.LANCZOS).save(out, "PNG", optimize=True)
    return out.getvalue()


ICNS_TYPES = [  # (OSType, pixels)
    (b"icp4", 16), (b"icp5", 32), (b"icp6", 64), (b"ic07", 128), (b"ic08", 256), (b"ic09", 512),
    (b"ic10", 1024), (b"ic11", 32), (b"ic12", 64), (b"ic13", 256), (b"ic14", 512),
]


def write_icns(master, path):
    chunks = b""
    for t, px in ICNS_TYPES:
        data = png_bytes(master, px)
        chunks += t + struct.pack(">I", len(data) + 8) + data
    with open(path, "wb") as f:
        f.write(b"icns" + struct.pack(">I", len(chunks) + 8) + chunks)


ANDROID = {"mdpi": 48, "hdpi": 72, "xhdpi": 96, "xxhdpi": 144, "xxxhdpi": 192}


def main():
    if not os.path.exists(SRC):
        sys.exit("missing " + SRC)
    src = Image.open(SRC)
    master = mac_master(src)
    write_icns(master, os.path.join(ROOT, "assets", "AppIcon.icns"))
    full = src.convert("RGB")
    for name, px in ANDROID.items():
        d = os.path.join(ROOT, "android", "app", "src", "main", "res", "mipmap-" + name)
        os.makedirs(d, exist_ok=True)
        full.resize((px, px), Image.Resampling.LANCZOS).save(os.path.join(d, "ic_launcher.png"), "PNG", optimize=True)
    print("icons written")


if __name__ == "__main__":
    main()
