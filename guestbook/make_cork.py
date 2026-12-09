"""Draws static/cork.jpg, the cork board behind the wall (and the phone page).

Cork is a warm tan base, soft blotches of lighter and darker bark, and thousands of small
granules. Run: python3 make_cork.py
"""
import random
from pathlib import Path

from PIL import Image, ImageDraw, ImageFilter

W, H = 1920, 1080
random.seed(11)
OUT = Path(__file__).with_name("static") / "cork.jpg"

img = Image.new("RGB", (W, H), (176, 128, 82))

# large soft blotches
blot = Image.effect_noise((W // 60, H // 60), 60).resize((W, H), Image.BICUBIC).filter(ImageFilter.GaussianBlur(30))
img = Image.composite(Image.new("RGB", (W, H), (196, 148, 98)), img, blot.point(lambda v: max(0, v - 100)))
img = Image.composite(Image.new("RGB", (W, H), (150, 104, 62)), img, blot.point(lambda v: max(0, 130 - v)))

# granules: dark pits, mid flecks and a few pale chips
d = ImageDraw.Draw(img)
for n, size, cols in ((150000, (0.9, 2.4), [(150, 104, 62), (160, 113, 70), (142, 98, 58), (170, 122, 78)]),
                      (70000, (0.9, 2.0), [(200, 154, 104), (192, 146, 97), (208, 162, 112)]),
                      (9000, (1.6, 3.4), [(124, 84, 48), (116, 78, 44)]),
                      (2500, (2, 4), [(212, 168, 118), (204, 158, 108)])):
    for _ in range(n):
        x, y = random.uniform(0, W), random.uniform(0, H)
        rx, ry = random.uniform(*size), random.uniform(*size)
        d.ellipse((x - rx, y - ry, x + rx, y + ry), fill=random.choice(cols))
img = img.filter(ImageFilter.GaussianBlur(0.7))

# fine grain and a gentle vignette
grain = Image.effect_noise((W, H), 18).convert("RGB")
img = Image.blend(img, Image.composite(img, grain, Image.new("L", (W, H), 200)), 0.35)
vig = Image.radial_gradient("L").resize((W * 2, int(H * 2.4))).crop((W // 2, int(H * 0.7), W // 2 + W, int(H * 0.7) + H))
img = Image.composite(Image.new("RGB", (W, H), (70, 46, 26)), img, vig.point(lambda v: int(max(0, v - 120) * 0.9)))
img.save(OUT, quality=84, optimize=True, progressive=True)
print("wrote", OUT, OUT.stat().st_size // 1024, "KB")
