"""Draws static/brick.jpg: an old New York apartment's exposed brick wall.

Running bond of red-brown bricks, each its own shade with a little speckle, worn corners and the
odd smear of old mortar or paint; recessed grey mortar with a shadow under each brick; then warm,
uneven light, brighter towards the top where the string lights hang.

Run: python3 make_brick.py
"""
import random
from pathlib import Path

from PIL import Image, ImageChops, ImageDraw, ImageFilter

W, H = 1920, 1080
BW, BH, M = 172, 50, 10          # brick width/height and mortar joint, in px
OUT = Path(__file__).with_name("static") / "brick.jpg"
random.seed(23)

REDS = [(128, 60, 44), (118, 54, 42), (138, 70, 52), (108, 54, 42), (124, 66, 50),
        (112, 48, 38), (146, 82, 62), (100, 50, 40), (132, 76, 58), (120, 72, 58)]
DARK = [(92, 42, 32), (84, 40, 32), (100, 50, 40)]
LIGHT = [(176, 104, 78), (170, 96, 70)]


def noise(size, sigma, blur=0.0):
    n = Image.effect_noise(size, sigma)
    return n.filter(ImageFilter.GaussianBlur(blur)) if blur else n


# mortar: warm grey with grit
img = Image.new("RGB", (W, H), (148, 140, 128))
grit = noise((W, H), 40, 0.4).convert("RGB")
img = ImageChops.overlay(img, grit.point(lambda v: 128 + (v - 128) // 2))

shadow = Image.new("L", (W, H), 0)          # where bricks shade the mortar below them
bricks = Image.new("RGB", (W, H))
mask = Image.new("L", (W, H), 0)
bd, md, sd = ImageDraw.Draw(bricks), ImageDraw.Draw(mask), ImageDraw.Draw(shadow)

rows = H // (BH + M) + 2
for r in range(-1, rows):
    y = r * (BH + M) + 4
    off = -(BW + M) // 2 if r % 2 else 0
    x = off - (BW + M) // 3
    while x < W + BW:
        roll = random.random()
        col = random.choice(DARK if roll < 0.08 else LIGHT if roll < 0.14 else REDS)
        col = tuple(max(0, min(255, c + random.randint(-8, 8))) for c in col)
        w = BW + random.randint(-3, 3)
        box = (x, y, x + w, y + BH)
        bd.rectangle(box, fill=col)
        md.rounded_rectangle(box, radius=random.randint(2, 5), fill=255)
        # chipped corners
        for _ in range(random.randint(0, 3)):
            cx = random.choice((x, x + w)); cy = random.choice((y, y + BH))
            rr = random.randint(3, 8)
            md.ellipse((cx - rr, cy - rr, cx + rr, cy + rr), fill=0)
        sd.rectangle((x - 2, y + BH, x + w + 2, y + BH + 6), fill=150)
        x += w + M

shadow = shadow.filter(ImageFilter.GaussianBlur(3))
img = Image.composite(Image.new("RGB", (W, H), (58, 50, 44)), img, shadow.point(lambda v: int(v * 0.75)))

# brick surface: speckle, pitting, a soft light from above on each brick
speck = noise((W, H), 70, 0.5).convert("RGB")
bricks = ImageChops.overlay(bricks, speck.point(lambda v: 128 + (v - 128) * 2 // 5))
pits = noise((W, H), 90).point(lambda v: 255 if v < 22 else 0).filter(ImageFilter.GaussianBlur(0.7))
bricks = Image.composite(Image.new("RGB", (W, H), (70, 34, 26)), bricks, pits.point(lambda v: v // 2))
topl = Image.new("L", (W, H), 0)
td = ImageDraw.Draw(topl)
for r in range(-1, rows):
    y = r * (BH + M) + 4
    for i in range(6):
        td.line((0, y + i, W, y + i), fill=int(46 * (1 - i / 6)))
bricks = Image.composite(Image.new("RGB", (W, H), (214, 150, 120)), bricks, topl)

# old mortar and whitewash smears, the way NYC brick usually looks
smear = Image.new("L", (W, H), 0)
smd = ImageDraw.Draw(smear)
for _ in range(140):
    cx, cy = random.uniform(0, W), random.uniform(0, H)
    for _ in range(random.randint(4, 14)):
        rx, ry = random.uniform(8, 50), random.uniform(4, 18)
        px, py = cx + random.uniform(-60, 60), cy + random.uniform(-20, 20)
        smd.ellipse((px - rx, py - ry, px + rx, py + ry), fill=random.randint(40, 110))
smear = smear.filter(ImageFilter.GaussianBlur(6))
smear = ImageChops.multiply(smear, noise((W, H), 80, 1.2).point(lambda v: min(255, v * 2)))
bricks = Image.composite(Image.new("RGB", (W, H), (196, 184, 168)), bricks, smear)

img = Image.composite(bricks, img, mask.filter(ImageFilter.GaussianBlur(0.8)))

# light: warm glow from the top (the string lights), darker towards the corners and floor
glow = Image.radial_gradient("L").resize((W * 2, H * 3)).crop((W // 2, int(H * 1.2), W // 2 + W, int(H * 1.2) + H))
img = Image.composite(Image.new("RGB", (W, H), (34, 18, 12)), img, glow.point(lambda v: min(235, int(max(0, v - 40) * 1.3))))
warm = Image.new("RGB", (W, H), (255, 170, 90))
img = Image.blend(img, ImageChops.multiply(img, warm), 0.18)

img = img.point(lambda v: int(v * 0.86))
img.save(OUT, quality=85, optimize=True, progressive=True)
print("wrote", OUT, OUT.stat().st_size // 1024, "KB")
