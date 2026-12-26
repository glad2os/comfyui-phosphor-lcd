#!/usr/bin/env python3
"""Green phosphor LCD botanical line art: graph builders, experiment runner, contact sheets.

Everything runs through the ComfyUI API (default 127.0.0.1:8188; --server HOST:PORT or COMFYUI_SERVER)
with built-in nodes plus this pack. The ComfyUI root (for input/ and output/) defaults to the folder that
holds custom_nodes/ when this pack is cloned there; override it with --comfy PATH or COMFYUI_PATH.

  python phosphor.py export          # write UI + API workflow JSONs to ../example_workflows
  python phosphor.py base            # A1: Pony XL and Qwen-canvas line art, 3 prompts each
  python phosphor.py photos          # stand-in "photos" for A2 (SDXL photoreal), skip if you have real ones
  python phosphor.py edit            # A2: Qwen-Image-Edit-2509 photo -> engraving
  python phosphor.py lcd photo.jpg   # Stage B only: any image -> LCD, no models needed
  python phosphor.py grids           # Stage B experiments + contact sheets
  python phosphor.py wallpaper       # wide scenes -> desktop wallpapers at native screen size
  python phosphor.py video           # line art -> short looping LCD video (local, no ComfyUI; needs ffmpeg)
  python phosphor.py desk status     # control Phosphor Desk, the live wallpaper app (macos/PhosphorDesk)
"""

import argparse
import json
import os
import math
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from pathlib import Path

from PIL import Image, ImageChops, ImageColor, ImageDraw, ImageFilter, ImageFont, ImageOps

SERVER = os.environ.get("COMFYUI_SERVER") or "127.0.0.1:8188"
HERE = Path(__file__).resolve().parent
# tools/ -> pack -> custom_nodes -> ComfyUI root
COMFY = Path(os.environ.get("COMFYUI_PATH") or HERE.parents[2]).resolve()
WORKFLOWS = HERE.parent / "example_workflows"
INPUT_SUB = "phosphor-botanical"
OUT_SUB = "phosphor-botanical"
RESULTS = HERE / "results"
SHEETS = HERE / "contact_sheets"

SEED = 20261211
BASE_W, BASE_H = 1216, 832          # 3:2, SDXL bucket and a multiple of 16 for Qwen
FG, BG = 0x5FE37A, 0x0B1A10
SIZES = [(240, 160, 6), (360, 240, 4), (480, 320, 3)]   # LCD res and integer upscale -> 1440x960
DITHERS = ["none", "floyd-steinberg", "bayer-2", "bayer-4", "bayer-8"]
GLOWS = [0, 6, 10]
SCANLINES = [0, 0.2, 0.35, 0.5]
READOUT = "TMP  21.4 °C\nRH   87 %\nCO2  612 ppm\nLUX  140 lx"

# v1 ("monochrome, greyscale, lineart") gave grey anime-style fills; v2 pushes ink-on-paper traditional media.
PONY_PREFIX = "score_9, score_8_up, traditional media, (black ink etching:1.3), (white background:1.4), (hatching \\(texture\\):1.2), stippling, line art, "
PONY_NEG = "score_6, score_5, score_4, anime, cartoon, grey background, sepia, toned paper, color, gradient, photo, 3d, blur, soft shading, cel shading, text, watermark, signature, frame"
SUBJECTS = {
    "mushrooms_fern": "botanical engraving line art of mushrooms and a fern, black ink on white paper, fine hatching, stippling, 19th century scientific illustration, clean contours, no color, no shading fills, white background",
    "moss_lichen_log": "botanical engraving line art of a fallen log covered in moss and lichen with small ferns, black ink on white paper, fine cross-hatching, stippling, 19th century scientific illustration plate, clean contours, no color, no shading fills, white background",
    "toadstool_plate": "scientific plate of a toadstool mushroom with its cross-section, gills and spores, black ink engraving on white paper, fine hatching and stippling, 19th century natural history illustration, clean contours, no color, no shading fills, white background",
}
CANVAS_INSTRUCTION = "On this blank white sheet, draw: {subject}. Pure black ink lines only, no grey tones, no text, no border."
EDIT_INSTRUCTION = ("Convert this photo into a 19th century botanical engraving: black ink line art on plain white paper, "
                    "clean contours, fine cross-hatching and stippling for shadows, no color, no grey fills, no gradients, "
                    "white background. Keep the composition and the shapes of the plants.")
PHOTOS = {
    "photo_chanterelles": "RAW photo of wild chanterelle mushrooms growing in green moss on a forest floor, natural daylight, shallow depth of field, 50mm",
    "photo_fern_moss": "RAW photo of a young fern unfurling next to a mossy rock with lichen, forest, overcast daylight, macro detail",
    "photo_amanita": "RAW photo of a red fly agaric mushroom next to small brown mushrooms on a mossy stump, autumn forest, soft daylight",
}


class Graph:
    """Minimal API-format graph builder: add() returns the node id, outputs are referenced as [id, slot]."""

    def __init__(self):
        self.nodes = {}

    def add(self, class_type, **inputs):
        node_id = str(len(self.nodes) + 1)
        self.nodes[node_id] = {"class_type": class_type, "inputs": inputs}
        return node_id


def pony_txt2img(g, prompt, seed):
    ckpt = g.add("CheckpointLoaderSimple", ckpt_name="duchaiten-pony-xl.safetensors")
    clip = g.add("CLIPSetLastLayer", clip=[ckpt, 1], stop_at_clip_layer=-2)
    pos = g.add("CLIPTextEncode", clip=[clip, 0], text=PONY_PREFIX + prompt)
    neg = g.add("CLIPTextEncode", clip=[clip, 0], text=PONY_NEG)
    latent = g.add("EmptyLatentImage", width=BASE_W, height=BASE_H, batch_size=1)
    samples = g.add("KSampler", model=[ckpt, 0], seed=seed, steps=28, cfg=7.0, sampler_name="dpmpp_2m",
                    scheduler="karras", positive=[pos, 0], negative=[neg, 0], latent_image=[latent, 0], denoise=1.0)
    return g.add("VAEDecode", samples=[samples, 0], vae=[ckpt, 2])


def qwen_edit(g, instruction, image, seed, width=BASE_W, height=BASE_H, latent_from_image=False):
    """Qwen-Image-Edit-2509 + Lightning 8 steps. image is a [node, slot] reference.

    latent_from_image encodes image as the starting latent instead of an empty width x height one:
    at denoise 1.0 only its size matters, and it follows whatever photo the user loads."""
    unet = g.add("UNETLoader", unet_name="qwen_image_edit_2509_fp8_e4m3fn.safetensors", weight_dtype="default")
    lora = g.add("LoraLoaderModelOnly", model=[unet, 0], lora_name="Qwen-Image-Edit-2509-Lightning-8steps-V1.0-bf16.safetensors", strength_model=1.0)
    model = g.add("ModelSamplingAuraFlow", model=[lora, 0], shift=3.0)
    clip = g.add("CLIPLoader", clip_name="qwen_2.5_vl_7b_fp8_scaled.safetensors", type="qwen_image")
    vae = g.add("VAELoader", vae_name="qwen_image_vae.safetensors")
    pos = g.add("TextEncodeQwenImageEditPlus", clip=[clip, 0], prompt=instruction, vae=[vae, 0], image1=image)
    neg = g.add("TextEncodeQwenImageEditPlus", clip=[clip, 0], prompt="", vae=[vae, 0], image1=image)
    if latent_from_image:
        latent = g.add("VAEEncode", pixels=image, vae=[vae, 0])
    else:
        latent = g.add("EmptySD3LatentImage", width=width, height=height, batch_size=1)
    samples = g.add("KSampler", model=[model, 0], seed=seed, steps=8, cfg=1.0, sampler_name="euler",
                    scheduler="simple", positive=[pos, 0], negative=[neg, 0], latent_image=[latent, 0], denoise=1.0)
    return g.add("VAEDecode", samples=[samples, 0], vae=[vae, 0])


def qwen_canvas_txt2img(g, prompt, seed):
    canvas = g.add("EmptyImage", width=BASE_W, height=BASE_H, batch_size=1, color=0xFFFFFF)
    return qwen_edit(g, CANVAS_INSTRUCTION.format(subject=prompt), [canvas, 0], seed)


def qwen_photo_edit(g, image_name, seed):
    load = g.add("LoadImage", image=image_name)
    # Qwen wants ~1 MP; the latent is encoded from the resized photo, so it keeps the photo's aspect in any workflow.
    scaled = g.add("ImageScaleToTotalPixels", image=[load, 0], upscale_method="lanczos", megapixels=1.0, resolution_steps=16)
    return qwen_edit(g, EDIT_INSTRUCTION, [scaled, 0], seed, latent_from_image=True)


def lcd(g, image, width=480, height=320, scale=3, dither="floyd-steinberg", glow=6, glow_strength=0.3, scanlines=0.3, readout=READOUT, readout_scale=1, readout_corner="top-right", readout_margin=4, fg=FG, bg=BG):
    """Stage B: downscale, 1-bit quantize and recolor, sensor readout, nearest upscale, phosphor glow, scanlines."""
    small = g.add("ImageScale", image=image, upscale_method="area", width=width, height=height, crop="center")
    # PhosphorQuantize (this pack): 1-bit dither against a fixed black/white palette, then recolor ink and screen.
    screen = g.add("PhosphorQuantize", image=[small, 0], dither=dither, threshold=0.42, ink=f"#{fg:06x}", screen=f"#{bg:06x}")
    if readout:
        # PhosphorReadout (this pack) draws at LCD resolution so the text gets the same pixels, glow and scanlines.
        screen = g.add("PhosphorReadout", image=[screen, 0], text=readout, corner=readout_corner, margin=readout_margin, text_scale=readout_scale,
                       panel=True, color=f"#{fg:06x}", background=f"#{bg:06x}")
    big = g.add("ImageScaleBy", image=[screen, 0], upscale_method="nearest-exact", scale_by=float(scale))
    out = big
    if glow:
        blur = g.add("ImageBlur", image=[big, 0], blur_radius=glow, sigma=glow / 2)
        out = g.add("ImageBlend", image1=[big, 0], image2=[blur, 0], blend_factor=glow_strength, blend_mode="screen")
    if scanlines:
        # PhosphorScanlines (this pack): one dark row per LCD pixel row.
        out = g.add("PhosphorScanlines", image=[out, 0], period=scale, thickness=1, strength=scanlines, offset=0)
    return out


# ---------------------------------------------------------------- ComfyUI API

def http_json(path, payload=None, timeout=30):
    data = json.dumps(payload).encode() if payload is not None else None
    req = urllib.request.Request(f"http://{SERVER}{path}", data=data, headers={"Content-Type": "application/json"} if data else {})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode())


def run(g, image, prefix, timeout=1800):
    """Attach SaveImage to image, execute the graph and return the saved file path."""
    save = g.add("SaveImage", images=image, filename_prefix=f"{OUT_SUB}/{prefix}")
    try:
        prompt_id = http_json("/prompt", {"prompt": g.nodes, "client_id": uuid.uuid4().hex})["prompt_id"]
    except urllib.error.HTTPError as e:
        sys.exit(f"graph rejected: {e.read().decode(errors='replace')}")
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        entry = http_json(f"/history/{prompt_id}").get(prompt_id)
        if entry and entry["status"].get("status_str") == "error":
            sys.exit(json.dumps(entry["status"]["messages"], indent=2))
        if entry and entry.get("outputs"):
            meta = entry["outputs"][save]["images"][0]
            return COMFY / "output" / meta["subfolder"] / meta["filename"]
        time.sleep(1)
    sys.exit(f"timeout waiting for {prompt_id}")


def save_result(src, name):
    RESULTS.mkdir(exist_ok=True)
    dst = RESULTS / f"{name}.png"
    shutil.copyfile(src, dst)
    return dst


def stage_input(path):
    """Copy a result into ComfyUI's input dir so LoadImage can read it; returns the LoadImage name."""
    target = COMFY / "input" / INPUT_SUB / path.name
    target.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(path, target)
    return f"{INPUT_SUB}/{path.name}"


def timed(label, fn):
    t = time.monotonic()
    out = fn()
    print(f"{label}: {time.monotonic() - t:.0f}s -> {out.name}", flush=True)
    return out


# ---------------------------------------------------------------- commands

def cmd_base(args):
    for key, prompt in SUBJECTS.items():
        g = Graph()
        timed(f"pony {key}", lambda: save_result(run(g, [pony_txt2img(g, prompt, SEED), 0], f"pony_{key}"), f"base_pony_{key}"))
        if args.pony_only:
            continue
        g = Graph()
        timed(f"qwen {key}", lambda: save_result(run(g, [qwen_canvas_txt2img(g, prompt, SEED), 0], f"qwen_{key}"), f"base_qwen_{key}"))


def cmd_photos(_):
    for key, prompt in PHOTOS.items():
        g = Graph()
        ckpt = g.add("CheckpointLoaderSimple", ckpt_name="lustify-sdxl-v20.safetensors")
        pos = g.add("CLIPTextEncode", clip=[ckpt, 1], text=prompt)
        neg = g.add("CLIPTextEncode", clip=[ckpt, 1], text="drawing, illustration, cartoon, text, watermark, people")
        latent = g.add("EmptyLatentImage", width=BASE_W, height=BASE_H, batch_size=1)
        samples = g.add("KSampler", model=[ckpt, 0], seed=SEED, steps=28, cfg=5.0, sampler_name="dpmpp_2m",
                        scheduler="karras", positive=[pos, 0], negative=[neg, 0], latent_image=[latent, 0], denoise=1.0)
        image = g.add("VAEDecode", samples=[samples, 0], vae=[ckpt, 2])
        timed(key, lambda: save_result(run(g, [image, 0], key), key))


def cmd_edit(args):
    photos = [Path(p) for p in args.photos] or sorted(RESULTS.glob("photo_*.png"))
    for photo in photos:
        name = stage_input(photo)
        g = Graph()
        timed(f"edit {photo.stem}", lambda: save_result(run(g, [qwen_photo_edit(g, name, SEED), 0], f"edit_{photo.stem}"), f"edit_{photo.stem}"))


def cmd_lcd(args):
    """Any image through the LCD stage alone, keeping its aspect ratio."""
    missing = [str(p) for p in args.images if not p.is_file()]
    if missing:
        sys.exit(f"no such file: {', '.join(missing)}")
    for path in args.images:
        with Image.open(path) as im:
            w, h = ImageOps.exif_transpose(im).size   # LoadImage applies EXIF rotation too
        k = args.size / max(w, h)
        g = Graph()
        load = g.add("LoadImage", image=stage_input(path))
        # PhosphorScanlines needs a period of at least 2, so there are no scanlines at --scale 1.
        out = lcd(g, [load, 0], max(1, round(w * k)), max(1, round(h * k)), args.scale, dither=args.dither, glow=args.glow,
                  scanlines=args.scanlines if args.scale > 1 else 0, readout=READOUT if args.readout else None)
        tag = f"lcd_{path.stem}"
        print(save_result(run(g, [out, 0], tag), tag), flush=True)


WALL_BASE = (1536, 992)   # ~1.5 MP at a 16:10-ish desktop aspect
WALL_SCENES = {
    "forest_floor": "a wide panoramic botanical engraving of a forest floor: clusters of mushrooms, unfurling ferns and moss along the bottom edge, "
                    "a fallen mossy log on the left, lichen-covered stones on the right, the upper half left as empty white paper",
    "fern_frame": "a wide botanical engraving with large fern fronds and bracken reaching in from the left and right edges and the bottom corners, "
                  "small mushrooms and moss at their base, the center of the sheet left as empty white paper",
    "mushroom_plate": "a wide 19th century natural history plate: a row of seven different mushroom species standing on a thin strip of moss "
                      "across the lower third, from tiny bonnets to a tall parasol mushroom, empty white paper above",
}
WALL_STYLE = ", black ink on white paper, fine hatching, stippling, clean contours, no color, no shading fills, no signature, no monogram"


def cmd_wallpaper(args):
    """Qwen draws each scene on a wide canvas once; the LCD pass renders it at the screen's native size."""
    screen_w, screen_h = map(int, args.screen.lower().split("x"))
    # LCD size rounds up so the integer upscale covers the screen; the extra rows are cropped evenly.
    lcd_w, lcd_h = -(-screen_w // args.scale), -(-screen_h // args.scale)
    for key in args.scenes or WALL_SCENES:
        base = RESULTS / f"wall_base_{key}.png"
        if not base.exists():
            g = Graph()
            canvas = g.add("EmptyImage", width=WALL_BASE[0], height=WALL_BASE[1], batch_size=1, color=0xFFFFFF)
            image = qwen_edit(g, CANVAS_INSTRUCTION.format(subject=WALL_SCENES[key] + WALL_STYLE), [canvas, 0], SEED, *WALL_BASE)
            timed(f"base {key}", lambda: save_result(run(g, [image, 0], f"wall_base_{key}"), base.stem))
        name = stage_input(base)
        for readout in (READOUT, None):
            g = Graph()
            load = g.add("LoadImage", image=name)
            # Top-right, below the macOS menu bar (about 74 px on a Retina screen).
            out = lcd(g, [load, 0], lcd_w, lcd_h, args.scale, dither=args.dither, glow=2 * args.scale,
                      readout=readout, readout_corner="top-right", readout_margin=24)
            tag = f"wall_{key}_{screen_w}x{screen_h}" + ("" if readout else "_clean")
            src = run(g, [out, 0], tag)
            im = Image.open(src)
            left, top = (im.width - screen_w) // 2, (im.height - screen_h) // 2
            RESULTS.mkdir(exist_ok=True)
            im.crop((left, top, left + screen_w, top + screen_h)).save(RESULTS / f"{tag}.png")
            print(f"{tag}.png", flush=True)


# ---------------------------------------------------------------- video loops (local: Pillow + ffmpeg, no ComfyUI)

def lcd_level_lut(threshold=0.42):
    """PhosphorQuantize's luminance remap as a Pillow LUT: `threshold` lands on mid-grey, paper stays white."""
    lut = []
    for v in range(256):
        y = v / 255
        lv = y / (2 * threshold) if threshold <= 0.5 else 1 - (1 - y) / (2 * (1 - threshold))
        lut.append(round(min(max(lv, 0.0), 1.0) * 255))
    return lut


def video_quantize(level, dither):
    """PhosphorQuantize on a level image (0..255 after lcd_level_lut): a mask with paper white.
    Floyd-Steinberg is Pillow's, as in the node; Bayer tiles the node's (m + 0.5) / n^2 thresholds."""
    if dither == "floyd-steinberg":
        return level.convert("1")
    if dither == "none":
        thresholds = Image.new("L", level.size, 128)
    else:
        m = [[0]]
        while len(m) < int(dither.split("-")[1]):
            m = [[4 * v for v in r] + [4 * v + 2 for v in r] for r in m] + [[4 * v + 3 for v in r] + [4 * v + 1 for v in r] for r in m]
        n = len(m)
        tile = Image.new("L", (n, n))
        # level >= t * 255 with an integer level is level >= ceil(t * 255).
        tile.putdata([math.ceil((v + 0.5) / n ** 2 * 255) for r in m for v in r])
        thresholds = Image.new("L", level.size)
        for y in range(0, level.height, n):
            for x in range(0, level.width, n):
                thresholds.paste(tile, (x, y))
    # thresholds - level clamps to 0 exactly where level >= threshold, which is paper.
    return ImageChops.subtract(thresholds, level).point(lambda v: 255 if v == 0 else 0).convert("1")


def video_readout(screen, t, cursor, fg, bg):
    """PhosphorReadout's panel (top-right, margin 4) with values that drift and return to the start at t = 1."""
    tmp = 21.4 + 0.15 * math.sin(2 * math.pi * t)
    rh = 87 + round(1.4 * math.sin(2 * math.pi * t + 1.3))
    co2 = 612 + round(6 * math.sin(4 * math.pi * t + 0.4))
    lux = 140 + round(3 * math.sin(2 * math.pi * t + 2.1))
    # The trailing space keeps the panel width fixed while the cursor blinks.
    text = f"TMP  {tmp:4.1f} \xb0C\nRH   {rh:2d} %\nCO2  {co2:3d} ppm\nLUX  {lux:3d} lx" + ("_" if cursor else " ")
    font = getattr(ImageFont, "load_default_imagefont", ImageFont.load_default)()
    x0, y0, x1, y1 = ImageDraw.Draw(Image.new("L", (1, 1))).multiline_textbbox((0, 0), text, font=font, spacing=2)
    pad, margin = 2, 4
    w, h = x1 - x0 + 2 * pad, y1 - y0 + 2 * pad
    x, y = screen.width - margin - w, margin
    d = ImageDraw.Draw(screen)
    d.rectangle((x, y, x + w - 1, y + h - 1), fill=bg, outline=fg)
    d.multiline_text((x + pad - x0, y + pad - y0), text, fill=fg, font=font, spacing=2)


def video_frames(src, frames, width, height, scale, dither, boil, boil_every, glow, glow_strength, scanlines, readout):
    """Yield the loop's frames: the same LCD stage as lcd() (area downscale with center crop, PhosphorQuantize's
    dithers, readout, nearest upscale, screen-blended glow, scanlines), plus minimal motion:
    a boiling dither, ticking readout and blinking cursor, scanlines crawling one pixel every 4 frames,
    a soft refresh band and a slight glow flicker. Every cycle divides the loop, so the last frame meets the first."""
    fg, bg = ImageColor.getrgb(f"#{FG:06x}"), ImageColor.getrgb(f"#{BG:06x}")
    with Image.open(src) as im:
        gray = ImageOps.fit(im.convert("L"), (width, height), Image.BOX)
    level = gray.point(lcd_level_lut())
    # Near-white paper never boils: noise there sprinkles stray dots over the blank screen.
    paper = level.point(lambda v: 255 if v >= 240 else 0)
    ink_img, screen_img = Image.new("RGB", (width, height), fg), Image.new("RGB", (width, height), bg)
    W, H = width * scale, height * scale
    rows = [1.0 - scanlines * ((y + off) % scale >= scale - 1) for off in range(scale) for y in range(H)]
    noise = {}
    for i in range(frames):
        t = i / frames
        lv = level
        if boil:
            key = i // boil_every
            if key not in noise:  # effect_noise cannot be seeded: keep one field per boil step
                noise[key] = Image.effect_noise((width, height), boil)
            lv = Image.composite(level, ImageChops.add(level, noise[key], offset=-128), paper)
        screen = Image.composite(screen_img, ink_img, video_quantize(lv, dither))
        if readout:
            video_readout(screen, t, cursor=(i // 6) % 2 == 0, fg=fg, bg=bg)
        big = screen.resize((W, H), Image.NEAREST)
        if glow:
            flicker = 1.0 + 0.06 * math.sin(6 * math.pi * t) + 0.03 * math.sin(14 * math.pi * t)
            big = Image.blend(big, ImageChops.screen(big, big.filter(ImageFilter.GaussianBlur(glow / 2))), glow_strength * flicker)
        # One gain per row: scanline gap times a refresh band that sweeps down once per loop. Headroom 1.1 keeps it in L.
        off = (i // 4) % scale * H
        band_y = (t * 1.4 - 0.2) * H
        gains = [rows[off + y] * (1.0 + 0.10 * math.exp(-((y - band_y) / 40) ** 2)) for y in range(H)]
        mask = Image.new("L", (1, H))
        mask.putdata([round(g / 1.1 * 255) for g in gains])
        big = ImageChops.multiply(big, mask.resize((W, H), Image.NEAREST).convert("RGB"))
        yield big.point(lambda v: min(255, round(v * 1.1)))


def cmd_video(args):
    if not shutil.which("ffmpeg"):
        sys.exit("video needs ffmpeg on PATH")
    sources = [Path(p) for p in args.sources] or sorted(RESULTS.glob("base_*.png")) + sorted(RESULTS.glob("edit_*.png"))
    if not sources:
        sys.exit(f"no sources: pass line-art images, or run `base` / `edit` to fill {RESULTS}")
    frames = round(args.seconds * args.fps)
    RESULTS.mkdir(exist_ok=True)
    for src in sources:
        t0 = time.monotonic()
        stem = f"video_{src.stem}"
        with tempfile.TemporaryDirectory() as tmp:
            for i, frame in enumerate(video_frames(src, frames, args.width, args.height, args.scale, args.dither, args.boil, args.boil_every,
                                                   args.glow, 0.3, args.scanlines, not args.no_readout)):
                frame.save(Path(tmp) / f"f{i:04d}.png")
            pattern = str(Path(tmp) / "f%04d.png")
            # The frames are lossless; -tune animation and a low CRF keep the 1-bit pixels and scanline gaps sharp.
            subprocess.run(["ffmpeg", "-loglevel", "error", "-y", "-stream_loop", str(args.repeat - 1), "-framerate", str(args.fps),
                            "-i", pattern, "-c:v", "libx264", "-crf", "14", "-preset", "slow", "-tune", "animation",
                            "-pix_fmt", "yuv420p", "-movflags", "+faststart", str(RESULTS / f"{stem}.mp4")], check=True)
            if args.gif:
                subprocess.run(["ffmpeg", "-loglevel", "error", "-y", "-framerate", str(args.fps), "-i", pattern, "-filter_complex",
                                "split[a][b];[a]palettegen=max_colors=64:stats_mode=full[p];[b][p]paletteuse=dither=none",
                                "-loop", "0", str(RESULTS / f"{stem}.gif")], check=True)
        print(f"{src.name}: {time.monotonic() - t0:.0f}s -> {stem}.mp4" + (" + .gif" if args.gif else ""), flush=True)


def lcd_cell(base, prefix, **kw):
    g = Graph()
    load = g.add("LoadImage", image=stage_input(base))
    return run(g, [lcd(g, [load, 0], **kw), 0], prefix)


def cmd_grids(args):
    bases = {p.stem: p for p in sorted(RESULTS.glob("base_*.png")) + sorted(RESULTS.glob("edit_*.png"))}
    if args.main not in bases:
        found = ", ".join(bases) or "none, run `base` or `edit` first"
        sys.exit(f"--main {args.main}: no {RESULTS / args.main}.png. Found: {found}")
    main = bases[args.main]

    # 1. dither x LCD size, no glow so the pixels are judged alone
    rows = []
    for w, h, k in SIZES:
        rows.append([(f"{w}x{h}  {d}", lcd_cell(main, "grid_dither", width=w, height=h, scale=k, dither=d, glow=0, scanlines=0, readout=None)) for d in DITHERS])
    contact_sheet(rows, SHEETS / f"dither_x_size__{main.stem}.png", f"{main.stem}: dither x LCD size (glow off)")

    # 2. glow radius on the chosen size/dither, plus a 2x crop to see pixels and halo
    w, h, k = next(s for s in SIZES if s[0] == args.width)
    cells = [(f"glow {r}", lcd_cell(main, "grid_glow", width=w, height=h, scale=k, dither=args.dither, glow=r, scanlines=0, readout=None)) for r in GLOWS]
    crops = [(f"glow {label.split()[1]}  crop 2x", crop2x(path)) for label, path in cells]
    contact_sheet([cells, crops], SHEETS / f"glow__{main.stem}.png", f"{main.stem}: {w}x{h} {args.dither}, glow radius")

    # 3. scanline strength on top of the chosen glow
    cells = [(f"scanlines {s}", lcd_cell(main, "grid_scan", width=w, height=h, scale=k, dither=args.dither, glow=args.glow, scanlines=s, readout=None)) for s in SCANLINES]
    crops = [(f"{label}  crop 2x", crop2x(path)) for label, path in cells]
    contact_sheet([cells, crops], SHEETS / f"scanlines__{main.stem}.png", f"{main.stem}: {w}x{h} {args.dither} glow {args.glow}, scanline strength")

    # 4. every base image with the chosen settings, sharp source above its LCD version
    for group in ("base_pony", "base_qwen", "edit"):
        picked = [p for stem, p in bases.items() if stem.startswith(group)]
        if not picked:
            continue
        src = [(p.stem, p) for p in picked]
        if group == "edit":
            # One source photo above each edit; a missing photo leaves its cell empty so the columns stay aligned.
            photos = [RESULTS / f"{p.stem[5:]}.png" for p in picked]
            src = [(ph.stem, ph if ph.is_file() else None) for ph in photos] + src
        out = [(f"LCD {p.stem}", lcd_cell(p, f"grid_{group}", width=w, height=h, scale=k, dither=args.dither, glow=args.glow, scanlines=args.scanlines,
                                          readout=None if args.no_readout else READOUT)) for p in picked]
        rows = [src[i:i + len(picked)] for i in range(0, len(src), len(picked))] + [out]
        contact_sheet(rows, SHEETS / f"variants__{group}.png", f"{group}: {w}x{h} {args.dither} glow {args.glow} scanlines {args.scanlines}")
        for label, path in out:
            save_result(path, f"lcd_{label[4:]}")


def crop2x(path):
    with Image.open(path) as im:
        w, h = im.size
        crop = im.crop((w // 4, h // 4, w // 4 + w // 2, h // 4 + h // 2)).resize((w, h), Image.NEAREST)
    target = path.with_name(path.stem + "_crop2x.png")
    crop.save(target)
    return target


def contact_sheet(rows, target, title, cell_w=720):
    """Labeled grid; cells are scaled with NEAREST so LCD pixels stay visible. A cell with path None stays empty."""
    font = ImageFont.load_default(size=22)
    title_font = ImageFont.load_default(size=30)
    cols = max(len(r) for r in rows)
    images = [[Image.open(p).convert("RGB") if p else None for _, p in r] for r in rows]
    cell_h = max(round(im.height * cell_w / im.width) for r in images for im in r if im)
    pad, label_h, top = 12, 34, 56
    sheet = Image.new("RGB", (cols * (cell_w + pad) + pad, top + len(rows) * (cell_h + label_h + pad)), (24, 24, 24))
    draw = ImageDraw.Draw(sheet)
    draw.text((pad, 12), title, fill=(230, 230, 230), font=title_font)
    for ri, (row, ims) in enumerate(zip(rows, images)):
        for ci, ((label, _), im) in enumerate(zip(row, ims)):
            if im is None:
                continue
            x = pad + ci * (cell_w + pad)
            y = top + ri * (cell_h + label_h + pad)
            draw.text((x, y + 4), label, fill=(230, 230, 230), font=font)
            sheet.paste(im.resize((cell_w, round(im.height * cell_w / im.width)), Image.NEAREST), (x, y + label_h))
    target.parent.mkdir(exist_ok=True)
    sheet.save(target)
    print(f"sheet -> {target}")


# ---------------------------------------------------------------- Phosphor Desk (macos/PhosphorDesk) control

DESK_DIR = Path.home() / "Library" / "Application Support" / "PhosphorDesk"
DESK_CONFIG = DESK_DIR / "config.json"
DESK_STATE = DESK_DIR / "state.json"
DESK_GALLERY = DESK_DIR / "Gallery"
DESK_BUNDLE_ID = "local.phosphor-desk"
DESK_APP = HERE.parent / "macos" / "PhosphorDesk" / "build" / "PhosphorDesk.app"
DESK_CHOICES = {"render.dither": DITHERS, "readout.corner": ["top-left", "top-right", "bottom-left", "bottom-right"]}
DESK_FIELDS = ["TMP", "CPU", "GPU", "MEM", "PWR", "FAN", "BAT", "CLK"]
DESK_INT_KEYS = {"render.lcdWidth", "animation.fps", "animation.boilEvery"}


def desk_graph(scene, seed, width=WALL_BASE[0], height=WALL_BASE[1]):
    """The wallpaper graph Phosphor Desk runs: Qwen draws the scene on a white canvas, as `wallpaper` does."""
    g = Graph()
    canvas = g.add("EmptyImage", width=width, height=height, batch_size=1, color=0xFFFFFF)
    image = qwen_edit(g, CANVAS_INSTRUCTION.format(subject=scene + WALL_STYLE), [canvas, 0], seed, width, height)
    g.add("SaveImage", images=[image, 0], filename_prefix=f"{OUT_SUB}/desk")
    return g


def desk_canvas(aspect):
    """About 1.5 MP at the screen's aspect, sides multiples of 16; the same rule as the app's Generator.canvas."""
    area = WALL_BASE[0] * WALL_BASE[1]
    w = round((area * aspect) ** 0.5 / 16) * 16
    return w, round(area / w / 16) * 16


def desk_load():
    if not DESK_CONFIG.exists():
        sys.exit(f"no {DESK_CONFIG}: launch Phosphor Desk once (python tools/phosphor.py desk on) so it writes its settings")
    return json.loads(DESK_CONFIG.read_text())


def desk_save(cfg):
    # Atomic replace: the app watches the folder and reloads only complete files.
    tmp = DESK_CONFIG.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(cfg, indent=2, sort_keys=True) + "\n")
    os.replace(tmp, DESK_CONFIG)


def desk_state():
    """The app's state.json, with running corrected to False when its pid is gone."""
    try:
        st = json.loads(DESK_STATE.read_text())
    except (OSError, ValueError):
        return {"running": False}
    if st.get("running"):
        try:
            os.kill(int(st["pid"]), 0)
        except (OSError, KeyError, ValueError):
            st["running"] = False
    return st


def desk_items():
    return sorted(p for p in DESK_GALLERY.glob("*") if p.suffix.lower() in (".png", ".jpg", ".jpeg")) if DESK_GALLERY.is_dir() else []


def desk_sanitize(name):
    out = "".join(c if c.isalnum() or c in "_-" else "_" for c in name.lower())[:60]
    return out or "wallpaper"


def desk_import(path, name=None, info=None):
    """Copies an image into the gallery as PNG (a taken name gets a suffix); returns the gallery name."""
    DESK_GALLERY.mkdir(parents=True, exist_ok=True)
    base = desk_sanitize(name or Path(path).stem)
    stem, n = base, 2
    while (DESK_GALLERY / f"{stem}.png").exists():
        stem, n = f"{base}_{n}", n + 1
    with Image.open(path) as im:
        im.convert("RGB").save(DESK_GALLERY / f"{stem}.png")
    if info:
        (DESK_GALLERY / f"{stem}.json").write_text(json.dumps(info, indent=2, sort_keys=True) + "\n")
    return stem


def desk_launch():
    if desk_state().get("running"):
        return
    # LaunchServices finds the app by bundle id wherever it was built or installed; fall back to the build folder.
    if subprocess.run(["open", "-b", DESK_BUNDLE_ID], capture_output=True).returncode != 0:
        if not DESK_APP.exists():
            sys.exit(f"Phosphor Desk is not built: run {DESK_APP.parents[1] / 'build.sh'}")
        subprocess.run(["open", str(DESK_APP)], check=True)
    for _ in range(50):  # the app writes config.json and state.json on launch
        if desk_state().get("running") and DESK_CONFIG.exists():
            return
        time.sleep(0.1)


def desk_coerce(key, old, raw):
    if isinstance(old, bool):
        if raw.lower() in ("1", "true", "on", "yes"):
            return True
        if raw.lower() in ("0", "false", "off", "no"):
            return False
        sys.exit(f"{key}: expected on/off, got {raw!r}")
    try:
        # JSON writes 1.0 as 1, so only these keys are integers in the app; every other number may be fractional.
        if key in DESK_INT_KEYS:
            return int(raw)
        if isinstance(old, (int, float)):
            v = float(raw)
            return int(v) if v.is_integer() else v
    except ValueError:
        sys.exit(f"{key}: expected {'a whole number' if key in DESK_INT_KEYS else 'a number'}, got {raw!r}")
    if isinstance(old, list):
        items = [x.strip().upper() for x in raw.split(",") if x.strip()]
        bad = [x for x in items if x not in DESK_FIELDS]
        if bad:
            sys.exit(f"{key}: unknown fields {bad}; choose from {DESK_FIELDS}")
        return items
    if key in DESK_CHOICES and raw not in DESK_CHOICES[key]:
        sys.exit(f"{key}: choose from {DESK_CHOICES[key]}")
    return raw


def desk_flat(d, prefix=""):
    for k, v in sorted(d.items()):
        if isinstance(v, dict):
            yield from desk_flat(v, f"{prefix}{k}.")
        else:
            yield f"{prefix}{k}", v


def desk_fetch_run(g, timeout):
    """Queues the graph and downloads its SaveImage result over /view, so no ComfyUI folder is needed."""
    save = next(i for i, n in g.nodes.items() if n["class_type"] == "SaveImage")
    try:
        prompt_id = http_json("/prompt", {"prompt": g.nodes, "client_id": uuid.uuid4().hex})["prompt_id"]
    except urllib.error.HTTPError as e:
        sys.exit(f"graph rejected: {e.read().decode(errors='replace')}")
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        entry = http_json(f"/history/{prompt_id}").get(prompt_id)
        if entry and entry["status"].get("status_str") == "error":
            sys.exit(json.dumps(entry["status"]["messages"], indent=2))
        if entry and entry.get("outputs"):
            meta = entry["outputs"][save]["images"][0]
            query = urllib.parse.urlencode({k: meta[k] for k in ("filename", "subfolder", "type")})
            with urllib.request.urlopen(f"http://{SERVER}/view?{query}", timeout=60) as resp:
                return resp.read()
        time.sleep(2)
    sys.exit(f"timeout waiting for {prompt_id}")


def cmd_desk(args):
    sub = args.desk_cmd
    if sub == "graph":
        # Template for the app's build: the scene and the canvas size are filled in at run time.
        print(json.dumps(desk_graph("{{SCENE}}", 0).nodes, indent=2))
        return
    if sub in ("on", "launch"):
        desk_launch()
        if sub == "on":
            cfg = desk_load()
            cfg["enabled"] = True
            desk_save(cfg)
        print("Phosphor Desk is running" + (", live wallpaper on" if sub == "on" else ""))
        return
    if sub == "quit":
        st = desk_state()
        if st.get("running"):
            os.kill(int(st["pid"]), signal.SIGTERM)  # the app treats it as Quit
            for _ in range(50):
                if not desk_state().get("running"):
                    break
                time.sleep(0.1)
        print("Phosphor Desk quit")
        return
    if sub == "import":
        names = [desk_import(p) for p in args.paths]
        print("added " + ", ".join(names))
        return
    cfg = desk_load()
    if sub == "off":
        cfg["enabled"] = False
        desk_save(cfg)
        print("live wallpaper off" + (" (the system wallpaper still shows the same art)" if cfg.get("systemWallpaper") else ""))
    elif sub == "status":
        st = desk_state()
        print(f"app        {'running, pid ' + str(st.get('pid')) if st.get('running') else 'not running'}")
        print(f"wallpaper  {cfg.get('image')}  ({'live' if cfg.get('enabled') else 'off'}, {len(desk_items())} in the gallery)")
        if st.get("screen"):
            print(f"screen     {st['screen'][0]}x{st['screen'][1]}")
        if st.get("running") and st.get("generating"):
            pct = f" {st['progress'] * 100:.0f}%" if st.get("progress") is not None else ""
            print(f"generating {st['generating']}{pct}")
        if st.get("running") and st.get("loginItem"):
            hint = {"requiresApproval": " (approve it in System Settings > General > Login Items)"}.get(st["loginItem"], "")
            print(f"login item {st['loginItem']}{hint}")
        if st.get("error"):
            print(f"last error {st['error']}")
        print(f"config     {DESK_CONFIG}")
    elif sub == "get":
        flat = dict(desk_flat(cfg))
        keys = args.keys or list(flat)
        for k in keys:
            if k not in flat:
                sys.exit(f"unknown key {k}; see `desk get` for all keys")
            v = flat[k]
            print(f"{k} = {','.join(v) if isinstance(v, list) else json.dumps(v)}")
    elif sub == "set":
        for pair in args.pairs:
            key, sep, raw = pair.partition("=")
            if not sep:
                sys.exit(f"expected key=value, got {pair!r}")
            *parents, leaf = key.split(".")
            node = cfg
            for p in parents:
                node = node.get(p) if isinstance(node.get(p), dict) else sys.exit(f"unknown key {key}; see `desk get`")
            if leaf not in node or isinstance(node[leaf], dict):
                sys.exit(f"unknown key {key}; see `desk get`")
            node[leaf] = desk_coerce(key, node[leaf], raw)
            print(f"{key} = {node[leaf]}")
        desk_save(cfg)
    elif sub == "list":
        for p in desk_items():
            sidecar = p.with_suffix(".json")
            scene = json.loads(sidecar.read_text()).get("scene", "") if sidecar.exists() else ""
            mark = "*" if p.stem == cfg.get("image") else " "
            print(f"{mark} {p.stem:32} {scene[:70]}")
    elif sub == "use":
        target = Path(args.image)
        if target.is_file():
            name = desk_import(target)
        elif (DESK_GALLERY / f"{args.image}.png").exists() or any(p.stem == args.image for p in desk_items()):
            name = args.image
        else:
            sys.exit(f"{args.image}: not a file and not in the gallery (see `desk list`)")
        cfg["image"] = name
        desk_save(cfg)
        print(f"wallpaper: {name}")
    elif sub == "generate":
        global SERVER
        if not args.server_given:
            SERVER = cfg.get("comfy", {}).get("server", SERVER)
        if args.size:
            w, h = (int(v) for v in args.size.lower().split("x"))
        else:
            screen = desk_state().get("screen") or [16, 10]
            w, h = desk_canvas(screen[0] / screen[1])
        seed = args.seed if args.seed is not None else int.from_bytes(os.urandom(4), "big") % 1_000_000_000
        try:
            http_json("/system_stats", timeout=4)
        except OSError:
            sys.exit(f"ComfyUI is not reachable at {SERVER}: start it, or pass --server / set comfy.server")
        print(f"generating {w}x{h}, seed {seed} on {SERVER} (several minutes)…", flush=True)
        data = timed_bytes(lambda: desk_fetch_run(desk_graph(args.scene, seed, w, h), args.timeout))
        tmp = DESK_DIR / f".generate-{uuid.uuid4().hex}.png"
        tmp.write_bytes(data)
        try:
            info = {"scene": args.scene, "seed": seed, "size": f"{w}x{h}", "source": "comfyui qwen-image-edit",
                    "created": time.strftime("%Y-%m-%dT%H:%M:%S%z")}
            name = desk_import(tmp, args.name or args.scene[:40], info)
        finally:
            tmp.unlink(missing_ok=True)
        print(f"added {name} to the gallery")
        if args.use:
            cfg = desk_load()
            cfg["image"] = name
            desk_save(cfg)
            print(f"wallpaper: {name}")


def timed_bytes(fn):
    t = time.monotonic()
    out = fn()
    print(f"done in {time.monotonic() - t:.0f}s", flush=True)
    return out


# ---------------------------------------------------------------- UI export

def to_ui(nodes, info):
    """Convert an API graph to the frontend (litegraph) format using /object_info for socket and widget order."""
    def spec(cls):
        req, opt = info[cls]["input"]["required"], info[cls]["input"].get("optional", {})
        order = info[cls]["input_order"]
        return [(n, (req | opt)[n]) for n in order["required"] + order.get("optional", [])]

    def is_socket(s):
        opts = s[1] if len(s) > 1 else {}
        return isinstance(s[0], str) and s[0] not in ("INT", "FLOAT", "STRING", "BOOLEAN", "COMBO") and not opts.get("socketless")

    depth = {}

    def node_depth(nid):
        if nid not in depth:
            ups = [v[0] for v in nodes[nid]["inputs"].values() if isinstance(v, list)]
            depth[nid] = 1 + max((node_depth(u) for u in ups), default=-1)
        return depth[nid]

    ui_nodes, links, column_y = {}, [], {}
    for nid in sorted(nodes, key=lambda n: (node_depth(n), int(n))):
        cls, values = nodes[nid]["class_type"], nodes[nid]["inputs"]
        d = node_depth(nid)
        y = column_y.get(d, 0)
        n_inputs = [(name, s) for name, s in spec(cls) if is_socket(s)]
        widgets = []
        for name, s in spec(cls):
            if is_socket(s):
                continue
            opts = s[1] if len(s) > 1 else {}
            if name in values:
                widgets.append(values[name])
            else:
                # A combo's choices can be empty (LoadImage with an empty input/), so fall back to None.
                choices = s[0] if isinstance(s[0], list) else opts.get("options", [])
                widgets.append(opts.get("default", choices[0] if choices else None))
            if opts.get("control_after_generate"):
                widgets.append("fixed")
        if cls == "LoadImage":
            widgets.append("image")
        height = 60 + 26 * (len(n_inputs) + len(widgets))
        column_y[d] = y + height + 40
        ui_nodes[nid] = {
            "id": int(nid), "type": cls, "pos": [d * 360, y], "size": [320, height], "flags": {}, "order": 0, "mode": 0,
            "inputs": [{"name": name, "type": s[0], "link": None} for name, s in n_inputs],
            "outputs": [{"name": oname, "type": otype, "links": [], "slot_index": i}
                        for i, (oname, otype) in enumerate(zip(info[cls]["output_name"], info[cls]["output"]))],
            "properties": {"Node name for S&R": cls},
            "widgets_values": widgets,
        }
    for nid, node in nodes.items():
        for name, v in node["inputs"].items():
            if not isinstance(v, list):
                continue
            link_id = len(links) + 1
            src, slot = v
            dst_slot = next(i for i, inp in enumerate(ui_nodes[nid]["inputs"]) if inp["name"] == name)
            links.append([link_id, int(src), slot, int(nid), dst_slot, ui_nodes[src]["outputs"][slot]["type"]])
            ui_nodes[nid]["inputs"][dst_slot]["link"] = link_id
            ui_nodes[src]["outputs"][slot]["links"].append(link_id)
    for order, nid in enumerate(sorted(nodes, key=lambda n: (node_depth(n), int(n)))):
        ui_nodes[nid]["order"] = order
    return {"last_node_id": max(map(int, nodes)), "last_link_id": len(links), "nodes": list(ui_nodes.values()),
            "links": links, "groups": [], "config": {}, "extra": {}, "version": 0.4}


def cmd_export(args):
    info = http_json("/object_info", timeout=60)
    settings = dict(width=args.width, height=next(s[1] for s in SIZES if s[0] == args.width),
                    scale=next(s[2] for s in SIZES if s[0] == args.width), dither=args.dither, glow=args.glow, scanlines=args.scanlines,
                    readout=None if args.no_readout else READOUT)
    flows = {}

    g = Graph()
    base = qwen_canvas_txt2img(g, SUBJECTS["mushrooms_fern"], SEED)
    g.add("SaveImage", images=[base, 0], filename_prefix=f"{OUT_SUB}/lineart")
    g.add("SaveImage", images=[lcd(g, [base, 0], **settings), 0], filename_prefix=f"{OUT_SUB}/lcd")
    flows["phosphor_botanical_txt2img"] = g

    g = Graph()
    base = qwen_photo_edit(g, "photo.png", SEED)
    g.add("SaveImage", images=[base, 0], filename_prefix=f"{OUT_SUB}/engraving")
    g.add("SaveImage", images=[lcd(g, [base, 0], **settings), 0], filename_prefix=f"{OUT_SUB}/lcd_edit")
    flows["phosphor_botanical_edit"] = g

    for name, g in flows.items():
        (WORKFLOWS / f"{name}.api.json").write_text(json.dumps(g.nodes, indent=2))
        (WORKFLOWS / f"{name}.json").write_text(json.dumps(to_ui(g.nodes, info), indent=2))
        print(f"wrote {name}.json and {name}.api.json")


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--comfy", type=Path, help="ComfyUI root folder (default: $COMFYUI_PATH or three levels above this file)")
    p.add_argument("--server", help="ComfyUI address, HOST:PORT (default: $COMFYUI_SERVER or 127.0.0.1:8188)")
    sub = p.add_subparsers(dest="cmd", required=True)
    b = sub.add_parser("base")
    b.add_argument("--pony-only", action="store_true")
    b.set_defaults(fn=cmd_base)
    sub.add_parser("photos").set_defaults(fn=cmd_photos)
    e = sub.add_parser("edit")
    e.add_argument("photos", nargs="*", help="photo files; default: results/photo_*.png")
    e.set_defaults(fn=cmd_edit)
    c = sub.add_parser("lcd", help="any image -> LCD look, aspect ratio kept; needs ComfyUI but no models")
    c.add_argument("images", nargs="+", type=Path, help="image files; dark areas become the glowing ink")
    c.add_argument("--size", type=int, default=480, help="longer side in LCD pixels")
    c.add_argument("--scale", type=int, default=3, help="nearest-neighbour upscale; output = size x scale")
    c.add_argument("--dither", default="floyd-steinberg", choices=DITHERS)
    c.add_argument("--glow", type=int, default=6, help="glow blur radius, 0 disables")
    c.add_argument("--scanlines", type=float, default=0.3, help="PhosphorScanlines strength, 0 disables")
    c.add_argument("--readout", action="store_true", help="add the PhosphorReadout sensor panel")
    c.set_defaults(fn=cmd_lcd)
    for name, fn in (("grids", cmd_grids), ("export", cmd_export)):
        s = sub.add_parser(name)
        if name == "grids":
            s.add_argument("--main", default="base_pony_mushrooms_fern", help="base image (results/<stem>.png) for the dither and glow grids")
        s.add_argument("--width", type=int, default=480, choices=[s[0] for s in SIZES])
        s.add_argument("--dither", default="floyd-steinberg", choices=DITHERS)
        s.add_argument("--glow", type=int, default=6)
        s.add_argument("--scanlines", type=float, default=0.3, help="PhosphorScanlines strength, 0 disables")
        s.add_argument("--no-readout", action="store_true", help="leave out the PhosphorReadout sensor panel")
        s.set_defaults(fn=fn)
    w = sub.add_parser("wallpaper")
    w.add_argument("scenes", nargs="*", help=f"subset of {list(WALL_SCENES)}; default: all")
    w.add_argument("--screen", default="3456x2234", help="native screen size, WxH (default: 16-inch MacBook Pro)")
    w.add_argument("--scale", type=int, default=4, help="nearest-neighbour upscale; LCD pixels = screen / scale")
    w.add_argument("--dither", default="floyd-steinberg", choices=DITHERS)
    w.set_defaults(fn=cmd_wallpaper)
    v = sub.add_parser("video", help="looping LCD video with minimal motion; runs locally, no ComfyUI")
    v.add_argument("sources", nargs="*", help="line-art images (before the LCD stage); default: results/base_*.png and edit_*.png")
    v.add_argument("--seconds", type=float, default=4, help="length of one loop")
    v.add_argument("--fps", type=int, default=12)
    v.add_argument("--repeat", type=int, default=4, help="loops written back to back into the MP4")
    v.add_argument("--width", type=int, default=480)
    v.add_argument("--height", type=int, default=320)
    v.add_argument("--scale", type=int, default=3, help="nearest-neighbour upscale")
    v.add_argument("--dither", default="floyd-steinberg", choices=DITHERS, help="bayer-N keeps the pattern steady between frames")
    v.add_argument("--boil", type=float, default=7.0, help="noise sigma in grey levels before dithering, 0 keeps the dither still")
    v.add_argument("--boil-every", type=int, default=2, help="re-dither every N frames")
    v.add_argument("--glow", type=int, default=6)
    v.add_argument("--scanlines", type=float, default=0.3)
    v.add_argument("--no-readout", action="store_true")
    v.add_argument("--gif", action="store_true", help="also write a one-loop GIF")
    v.set_defaults(fn=cmd_video)
    d = sub.add_parser("desk", help="control Phosphor Desk, the live LCD wallpaper app in macos/PhosphorDesk",
                       description="Edit Phosphor Desk's config.json (the app follows it live), manage its gallery and generate new wallpapers.")
    ds = d.add_subparsers(dest="desk_cmd", required=True)
    ds.add_parser("status", help="app, wallpaper, screen and a generation in progress")
    ds.add_parser("on", help="start the app if needed and turn the live wallpaper on")
    ds.add_parser("off", help="turn the live wallpaper off (the app stays in the menu bar)")
    ds.add_parser("launch", help="start the app without changing settings")
    ds.add_parser("quit", help="quit the app")
    g_ = ds.add_parser("get", help="print settings as key = value")
    g_.add_argument("keys", nargs="*", help="dotted keys such as render.dither; default: all")
    s_ = ds.add_parser("set", help="change settings: key=value ... (see `desk get` for keys)")
    s_.add_argument("pairs", nargs="+", metavar="key=value",
                    help="e.g. render.dither=bayer-4 animation.boil=0 readout.fields=TMP,CPU,PWR launchAtLogin=on")
    ds.add_parser("list", help="the gallery; * marks the current wallpaper")
    u_ = ds.add_parser("use", help="switch to a gallery wallpaper, or import an image file and switch to it")
    u_.add_argument("image", help="gallery name or image path (line art, before the LCD stage)")
    i_ = ds.add_parser("import", help="copy line-art images into the gallery")
    i_.add_argument("paths", nargs="+")
    gen = ds.add_parser("generate", help="draw a new wallpaper with Qwen in ComfyUI and add it to the gallery")
    gen.add_argument("scene", help="what to draw, e.g. 'a wide botanical engraving of reeds over a pond, empty paper above'")
    gen.add_argument("--name", help="gallery name (default: from the scene)")
    gen.add_argument("--seed", type=int)
    gen.add_argument("--size", help="canvas WxH (default: ~1.5 MP at the screen's aspect)")
    gen.add_argument("--use", action="store_true", help="switch to it when done")
    gen.add_argument("--timeout", type=int, default=3600)
    ds.add_parser("graph", help="print the API graph template the app is built with")
    d.set_defaults(fn=cmd_desk)
    a = p.parse_args()
    global COMFY, SERVER
    if a.comfy:
        COMFY = a.comfy.resolve()
    if a.server:
        SERVER = a.server
    a.server_given = bool(a.server)
    # export and desk only talk HTTP and video runs locally; every other command copies into input/ and reads output/.
    if a.cmd not in ("export", "video", "desk") and not ((COMFY / "input").is_dir() and (COMFY / "output").is_dir()):
        sys.exit(f"{COMFY} does not look like a ComfyUI folder (no input/ and output/). "
                 "Pass --comfy /path/to/ComfyUI or set COMFYUI_PATH.")
    a.fn(a)


if __name__ == "__main__":
    main()
