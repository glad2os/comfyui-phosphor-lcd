import numpy as np
import torch
from PIL import Image, ImageColor, ImageDraw, ImageFont
from typing_extensions import override

from comfy_api.latest import ComfyExtension, io


def bayer_thresholds(order, device, dtype):
    m = torch.zeros(1, 1, device=device, dtype=dtype)
    while m.shape[0] < order:
        m = torch.cat((torch.cat((4 * m, 4 * m + 2), 1), torch.cat((4 * m + 3, 4 * m + 1), 1)), 0)
    return (m + 0.5) / order ** 2


class PhosphorQuantize(io.ComfyNode):
    @classmethod
    def define_schema(cls):
        return io.Schema(
            node_id="PhosphorQuantize",
            display_name="Phosphor 1-bit Quantize",
            search_aliases=["1-bit", "dither", "monochrome", "two color", "lcd"],
            category="image/filters",
            description="Dithers to a fixed black/white palette by luminance and paints dark pixels with the ink color, the rest with the screen color. The output is RGB: an alpha channel is dropped.",
            inputs=[
                io.Image.Input("image"),
                io.Combo.Input("dither", options=["none", "floyd-steinberg", "bayer-2", "bayer-4", "bayer-8"], default="floyd-steinberg"),
                io.Float.Input("threshold", default=0.42, min=0.01, max=0.99, step=0.01, tooltip="Luminance that maps to 50% ink. Higher gives more ink."),
                io.Color.Input("ink", default="#5fe37a"),
                io.Color.Input("screen", default="#0b1a10"),
            ],
            outputs=[io.Image.Output()],
        )

    @classmethod
    def execute(cls, image, dither, threshold, ink, screen) -> io.NodeOutput:
        luma = torch.tensor([0.299, 0.587, 0.114], dtype=image.dtype, device=image.device)
        # Rescale so `threshold` lands on mid-grey, then every dither mode compares against a fixed 0/1 palette.
        # Above 0.5 the mirrored formula keeps white at 1, so blank paper gets no ink at any threshold.
        y = image[..., :3] @ luma
        if threshold <= 0.5:
            level = y / (2 * threshold)
        else:
            level = 1 - (1 - y) / (2 * (1 - threshold))
        level = level.clamp(0, 1)
        if dither == "none":
            paper = level >= 0.5
        elif dither == "floyd-steinberg":
            gray = (level * 255).round().to(torch.uint8).cpu().numpy()
            paper = torch.from_numpy(np.stack([np.array(Image.fromarray(g).convert("1")) for g in gray])).to(image.device)
        else:
            t = bayer_thresholds(int(dither.split("-")[1]), image.device, image.dtype)
            h, w = level.shape[1:]
            paper = level >= t.tile(-(-h // t.shape[0]), -(-w // t.shape[1]))[:h, :w]

        fg = torch.tensor(ImageColor.getrgb(ink)[:3], dtype=image.dtype, device=image.device) / 255
        bg = torch.tensor(ImageColor.getrgb(screen)[:3], dtype=image.dtype, device=image.device) / 255
        return io.NodeOutput(torch.where(paper.unsqueeze(-1), bg, fg))


class PhosphorScanlines(io.ComfyNode):
    @classmethod
    def define_schema(cls):
        return io.Schema(
            node_id="PhosphorScanlines",
            display_name="Phosphor Scanlines",
            search_aliases=["scanlines", "crt", "lcd", "retro screen"],
            category="image/filters",
            description="Darkens every `period`-th band of `thickness` rows. Set period to the nearest-neighbour upscale factor so each LCD pixel row gets one gap.",
            inputs=[
                io.Image.Input("image"),
                io.Int.Input("period", default=3, min=2, max=64, step=1),
                io.Int.Input("thickness", default=1, min=1, max=63, step=1),
                io.Float.Input("strength", default=0.35, min=0.0, max=1.0, step=0.01),
                io.Int.Input("offset", default=0, min=0, max=63, step=1, advanced=True),
            ],
            outputs=[io.Image.Output()],
        )

    @classmethod
    def execute(cls, image, period, thickness, strength, offset) -> io.NodeOutput:
        rows = (torch.arange(image.shape[1], device=image.device) + offset) % period >= period - min(thickness, period - 1)
        gain = 1.0 - strength * rows.to(image.dtype)
        # Only the color channels are darkened; an alpha channel passes through.
        out = image.clone()
        out[..., :3] *= gain.view(1, -1, 1, 1)
        return io.NodeOutput(out)


class PhosphorReadout(io.ComfyNode):
    @classmethod
    def define_schema(cls):
        return io.Schema(
            node_id="PhosphorReadout",
            display_name="Phosphor Readout",
            search_aliases=["text overlay", "hud", "sensor readout", "lcd text"],
            category="image/filters",
            description="Draws 1-bit monospace text in a corner panel. Use it at LCD resolution, before the nearest-neighbour upscale.",
            inputs=[
                io.Image.Input("image"),
                io.String.Input("text", multiline=True, tooltip="Latin-1 only (the bitmap font has no other glyphs): other characters are drawn as ?. Empty text leaves the image unchanged.", default="TMP  21.4 °C\nRH   87 %\nCO2  612 ppm\nLUX  140 lx"),
                io.Combo.Input("corner", options=["top-left", "top-right", "bottom-left", "bottom-right"], default="top-right"),
                io.Int.Input("margin", default=4, min=0, max=256, step=1),
                io.Int.Input("text_scale", default=1, min=1, max=8, step=1),
                io.Boolean.Input("panel", default=True, tooltip="Fill the area behind the text with the background color and draw a 1px frame."),
                io.Color.Input("color", default="#5fe37a"),
                io.Color.Input("background", default="#0b1a10"),
            ],
            outputs=[io.Image.Output()],
        )

    @classmethod
    def execute(cls, image, text, corner, margin, text_scale, panel, color, background) -> io.NodeOutput:
        if not text.strip():
            return io.NodeOutput(image)
        # The built-in Pillow bitmap font (Pillow >= 10.4) is 6px monospace, has a degree sign and needs no font files.
        # Older Pillow falls back to load_default(), which is the same bitmap font only without FreeType.
        load_font = getattr(ImageFont, "load_default_imagefont", ImageFont.load_default)
        font = load_font()
        # The bitmap font encodes text as Latin-1: replace what it cannot draw instead of failing.
        text = text.encode("latin-1", "replace").decode("latin-1")
        x0, y0, x1, y1 = ImageDraw.Draw(Image.new("L", (1, 1))).multiline_textbbox((0, 0), text, font=font, spacing=2)
        glyphs = Image.new("L", (x1 - x0, y1 - y0))
        ImageDraw.Draw(glyphs).multiline_text((-x0, -y0), text, fill=255, font=font, spacing=2)
        glyphs = glyphs.resize((glyphs.width * text_scale, glyphs.height * text_scale), Image.NEAREST)

        pad = 2 * text_scale if panel else 0
        w, h = glyphs.width + 2 * pad, glyphs.height + 2 * pad
        height, width = image.shape[1], image.shape[2]
        x = margin if corner.endswith("left") else width - margin - w
        y = margin if corner.startswith("top") else height - margin - h

        ink = Image.new("L", (w, h))
        ink.paste(glyphs, (pad, pad))
        if panel:
            ImageDraw.Draw(ink).rectangle((0, 0, w - 1, h - 1), outline=255)
        ink = torch.from_numpy(np.array(ink) > 127)

        # Clip the panel to the frame so a too-large readout is cut instead of failing.
        sx, sy = max(0, -x), max(0, -y)
        ex, ey = min(w, width - x), min(h, height - y)
        if ex <= sx or ey <= sy:
            return io.NodeOutput(image)  # the panel lies entirely outside the frame
        ink = ink[sy:ey, sx:ex].to(image.device).unsqueeze(-1)
        fg = torch.tensor(ImageColor.getrgb(color)[:3], dtype=image.dtype, device=image.device) / 255
        bg = torch.tensor(ImageColor.getrgb(background)[:3], dtype=image.dtype, device=image.device) / 255

        out = image.clone()
        region = out[:, y + sy:y + ey, x + sx:x + ex, :3]
        if panel:
            region[:] = bg
        region[:] = torch.where(ink, fg, region)
        return io.NodeOutput(out)


class PhosphorLCDExtension(ComfyExtension):
    @override
    async def get_node_list(self) -> list[type[io.ComfyNode]]:
        return [PhosphorQuantize, PhosphorScanlines, PhosphorReadout]


async def comfy_entrypoint() -> PhosphorLCDExtension:
    return PhosphorLCDExtension()
