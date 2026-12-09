"""Draws the Polaroid card images the guest page and the TV wall use.

Proportions follow Polaroid 600 film: an 88 x 107 mm card with a 79 x 79 mm picture, 4.5 mm
borders at the sides, 6 mm at the top and 22 mm at the bottom. At 12 px per mm that is a
1056 x 1284 card with the picture at (54, 72), 948 px square, and a 264 px strip under it.

front.png: warm white card with paper grain, the picture area transparent (with the slight
           shadow a real print has where the picture meets the frame).
back.png:  the matte black back, where notes are written in silver pen.
-sm:       a third the size, for the wall's grid.

Run: python3 make_frames.py  (writes into static/)
"""
import random
from pathlib import Path

from PIL import Image, ImageChops, ImageDraw, ImageFilter

W, H = 1056, 1284
WIN = (54, 72, 54 + 948, 72 + 948)
OUT = Path(__file__).with_name("static")
random.seed(7)


def grain(size, sigma, blur=0.0):
    """Monochrome noise centred on 128."""
    g = Image.effect_noise(size, sigma)
    return g.filter(ImageFilter.GaussianBlur(blur)) if blur else g


def mottle(size, amount):
    """Large soft light/dark patches, like the unevenness of real card stock."""
    small = Image.effect_noise((max(1, size[0] // 90), max(1, size[1] // 90)), amount)
    return small.resize(size, Image.BICUBIC).filter(ImageFilter.GaussianBlur(40))


def rounded_mask(radius):
    m = Image.new("L", (W, H), 0)
    ImageDraw.Draw(m).rounded_rectangle((0, 0, W - 1, H - 1), radius, fill=255)
    return m


def tint(base_rgb, noise, strength):
    """Applies centred noise (128 = no change) to a flat colour."""
    return tint_mix(Image.new("RGB", (W, H), base_rgb), noise, strength)


def edge_shade(img, width, alpha):
    """Darkens the outermost few pixels: the cut edge of the card."""
    shade = Image.new("L", (W, H), 0)
    d = ImageDraw.Draw(shade)
    for i in range(width):
        a = int(alpha * (1 - i / width) ** 2)
        d.rounded_rectangle((i, i, W - 1 - i, H - 1 - i), 14, outline=a)
    dark = Image.new("RGB", (W, H), (60, 55, 45))
    return Image.composite(dark, img, shade)


def front():
    card = tint((246, 243, 236), grain((W, H), 26, 0.6), 1.0)
    card = tint_mix(card, mottle((W, H), 60), 0.5)
    card = edge_shade(card, 5, 70)

    # The picture meets the frame with a faint dark line and a soft shadow falling inward
    # from the top and left, as the frame sits a hair above the emulsion.
    rgba = card.convert("RGBA")
    alpha = rounded_mask(14)
    ImageDraw.Draw(alpha).rectangle(WIN, fill=0)

    shadow = Image.new("L", (W, H), 0)
    sd = ImageDraw.Draw(shadow)
    x0, y0, x1, y1 = WIN
    for i in range(16):
        a = int(70 * (1 - i / 16) ** 1.6)
        sd.line((x0, y0 + i, x1, y0 + i), fill=a)   # top
        sd.line((x0 + i, y0, x0 + i, y1), fill=max(a - 20, 0))  # left
    for i in range(6):
        a = int(30 * (1 - i / 6))
        sd.line((x0, y1 - 1 - i, x1, y1 - 1 - i), fill=a)  # bottom
        sd.line((x1 - 1 - i, y0, x1 - 1 - i, y1), fill=a)  # right
    sd.rectangle(WIN, outline=95)
    shadow_rgba = Image.new("RGBA", (W, H), (25, 20, 15, 0))
    shadow_rgba.putalpha(shadow)

    rgba.putalpha(alpha)
    return Image.alpha_composite(rgba, shadow_rgba)


def back():
    card = tint((24, 24, 25), grain((W, H), 30, 0.5), 0.55)
    card = tint_mix(card, mottle((W, H), 40), 0.35)
    # The bottom pod (where the developer was spread) sits a touch raised and glossier.
    pod_top = WIN[3] + 30
    sheen = Image.new("L", (W, H), 0)
    ImageDraw.Draw(sheen).rectangle((0, pod_top, W, H), fill=22)
    sheen = sheen.filter(ImageFilter.GaussianBlur(6))
    card = Image.composite(Image.new("RGB", (W, H), (70, 70, 72)), card, sheen)
    ImageDraw.Draw(card).line((0, pod_top, W, pod_top), fill=(14, 14, 15), width=2)
    ImageDraw.Draw(card).line((0, pod_top + 2, W, pod_top + 2), fill=(44, 44, 46), width=1)
    # A faint lighter rim where the edge catches the light.
    rim = Image.new("L", (W, H), 0)
    rd = ImageDraw.Draw(rim)
    for i in range(4):
        rd.rounded_rectangle((i, i, W - 1 - i, H - 1 - i), 14, outline=int(40 * (1 - i / 4)))
    card = Image.composite(Image.new("RGB", (W, H), (90, 90, 92)), card, rim)
    rgba = card.convert("RGBA")
    rgba.putalpha(rounded_mask(14))
    return rgba


def tint_mix(img, noise, strength):
    n = noise.point(lambda v: 128 + (v - 128) * strength).convert("RGB")
    return ImageChops.overlay(img, n)


if __name__ == "__main__":
    OUT.mkdir(exist_ok=True)
    f, b = front(), back()
    f.save(OUT / "front.png", optimize=True)
    b.save(OUT / "back.png", optimize=True)
    # Smaller copies for the wall's grid, where a card is ~300 px tall on a 1080p TV.
    small = (W // 3, H // 3)
    f.resize(small, Image.LANCZOS).save(OUT / "front-sm.png", optimize=True)
    b.resize(small, Image.LANCZOS).save(OUT / "back-sm.png", optimize=True)
    print("wrote front/back (+ -sm) into", OUT)
