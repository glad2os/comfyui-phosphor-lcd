"""Draw Phosphor Desk's app icon: a dark LCD panel showing the bundled line art in the app's own look.

    python3 gen_icon.py OUT.png [SOURCE]   # 1024x1024 RGBA; build.sh turns it into AppIcon.icns

The art is dithered the way the app does it (threshold remap at 0.42, Floyd-Steinberg) on a coarse grid, so
the LCD pixels stay visible at Dock size. Needs Pillow.
"""
import sys
from PIL import Image, ImageChops, ImageDraw, ImageFilter

INK, SCREEN = (0x5F, 0xE3, 0x7A), (0x0B, 0x1A, 0x10)
S = 1024
BODY = (100, 100, 924, 924)           # Apple's icon grid: an 824 pt squircle-ish tile on a 1024 canvas
CELL, COLS, ROWS = 8, 87, 77          # LCD pixel pitch and grid: 696 x 616 px of screen
SCR = (164, 156)                      # screen's top-left; the chin below it holds the power LED


def lcd_bits(src, cols, rows):
    """Crop to the grid's aspect, remap the threshold to 0.42 and dither to 1 bit, like PhosphorQuantize."""
    im = Image.open(src).convert("L")
    w, h = im.size
    cw = min(w, h * cols // rows)
    x0 = int((w - cw) * 0.18)         # the mushrooms sit left of centre in the bundled art
    im = im.crop((x0, 0, x0 + cw, h)).resize((cols, rows), Image.LANCZOS)
    t = 0.42
    im = im.point(lambda v: min(255, round(v / (2 * t))))
    return im.convert("1")            # Floyd-Steinberg; white = paper, black = ink


def main(out, src):
    bits = lcd_bits(src, COLS, ROWS)
    sw, sh = COLS * CELL, ROWS * CELL

    # LCD: lit cells for ink, each a slightly rounded square with a dark gap, like the app's nearest upscale.
    ink = Image.new("L", (sw, sh), 0)
    d = ImageDraw.Draw(ink)
    for y in range(ROWS):
        for x in range(COLS):
            if bits.getpixel((x, y)) == 0:
                d.rectangle((x * CELL, y * CELL, x * CELL + CELL - 2, y * CELL + CELL - 2), fill=255)
    glow = ink.filter(ImageFilter.GaussianBlur(9)).point(lambda v: int(v * 0.55))
    lit = ImageChops.add(ink, glow)
    screen = Image.composite(Image.new("RGB", (sw, sh), INK), Image.new("RGB", (sw, sh), SCREEN), lit)
    # Scanlines and a soft refresh band, the app's two motion cues, frozen.
    sl = Image.new("L", (sw, sh), 255)
    ds = ImageDraw.Draw(sl)
    for y in range(0, sh, 4):
        ds.line((0, y + 3, sw, y + 3), fill=205)
    screen = ImageChops.multiply(screen, Image.merge("RGB", (sl, sl, sl)))
    band = Image.new("L", (sw, sh), 0)
    db = ImageDraw.Draw(band)
    for i in range(70):
        db.line((0, sh * 0.30 + i, sw, sh * 0.30 + i), fill=int(28 * (1 - abs(i - 35) / 35)))
    screen = ImageChops.add(screen, Image.merge("RGB", (band, band, band)))
    # Vignette toward the screen's edges.
    vig = Image.new("L", (sw, sh), 0)
    ImageDraw.Draw(vig).rounded_rectangle((30, 30, sw - 30, sh - 30), 60, fill=255)
    vig = vig.filter(ImageFilter.GaussianBlur(40)).point(lambda v: 150 + v * 105 // 255)
    screen = ImageChops.multiply(screen, Image.merge("RGB", (vig, vig, vig)))

    icon = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    # Drop shadow, then the bezel: a dark green-grey gradient with a thin light rim on top.
    sh_mask = Image.new("L", (S, S), 0)
    ImageDraw.Draw(sh_mask).rounded_rectangle((BODY[0], BODY[1] + 12, BODY[2], BODY[3] + 12), 185, fill=120)
    icon.paste((0, 0, 0, 255), (0, 0), sh_mask.filter(ImageFilter.GaussianBlur(14)))
    grad = Image.new("RGB", (1, 256))
    for y in range(256):
        k = y / 255
        grad.putpixel((0, y), tuple(int(a + (b - a) * k) for a, b in zip((0x2A, 0x33, 0x2D), (0x10, 0x15, 0x12))))
    grad = grad.resize((BODY[2] - BODY[0], BODY[3] - BODY[1]))
    body_mask = Image.new("L", grad.size, 0)
    ImageDraw.Draw(body_mask).rounded_rectangle((0, 0, grad.width - 1, grad.height - 1), 185, fill=255)
    icon.paste(grad, BODY[:2], body_mask)
    rim = Image.new("L", (S, S), 0)
    ImageDraw.Draw(rim).rounded_rectangle(BODY, 185, outline=70, width=3)
    icon.paste((255, 255, 255, 255), (0, 0), rim.crop((0, 0, S, S)).point(lambda v: v // 2))

    # Screen recess: a darker frame, then the LCD with rounded corners.
    ImageDraw.Draw(icon).rounded_rectangle((SCR[0] - 10, SCR[1] - 10, SCR[0] + sw + 10, SCR[1] + sh + 10), 44, fill=(4, 8, 6, 255))
    scr_mask = Image.new("L", (sw, sh), 0)
    ImageDraw.Draw(scr_mask).rounded_rectangle((0, 0, sw - 1, sh - 1), 36, fill=255)
    icon.paste(screen, SCR, scr_mask)
    # A faint glass highlight across the top of the screen.
    hl = Image.new("L", (sw, sh), 0)
    ImageDraw.Draw(hl).ellipse((-sw * 0.3, -sh * 0.9, sw * 1.3, sh * 0.35), fill=22)
    hl = ImageChops.multiply(hl.filter(ImageFilter.GaussianBlur(20)), scr_mask)
    icon.paste((255, 255, 255, 255), SCR, hl)

    # Power LED on the chin, glowing in the ink color.
    cx, cy = S // 2, (SCR[1] + sh + 10 + BODY[3]) // 2
    led = Image.new("L", (S, S), 0)
    ImageDraw.Draw(led).ellipse((cx - 13, cy - 13, cx + 13, cy + 13), fill=255)
    icon.paste(INK + (255,), (0, 0), led.filter(ImageFilter.GaussianBlur(10)).point(lambda v: int(v * 0.7)))
    icon.paste(INK + (255,), (0, 0), led.filter(ImageFilter.GaussianBlur(1.2)))
    icon.save(out)


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2] if len(sys.argv) > 2 else "../../docs/lineart_mushrooms_fern.png")
