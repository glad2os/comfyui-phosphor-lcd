import numpy as np
import pytest
import torch
from PIL import Image

DITHERS = ["none", "floyd-steinberg", "bayer-2", "bayer-4", "bayer-8"]
CORNERS = ["top-left", "top-right", "bottom-left", "bottom-right"]
INK, SCREEN = "#5fe37a", "#0b1a10"
INK_RGB = torch.tensor([0x5F, 0xE3, 0x7A]) / 255
READOUT = "TMP  21.4 °C\nRH   87 %\nCO2  612 ppm\nLUX  140 lx"


def quantize(pack, image, dither="floyd-steinberg", threshold=0.42):
    return pack.PhosphorQuantize.execute(image, dither, threshold, INK, SCREEN).result[0]


def ink_share(out):
    return torch.isclose(out, INK_RGB.to(out.dtype), atol=1e-6).all(-1).float().mean().item()


def readout(pack, image, text=READOUT, corner="top-right", margin=4, text_scale=1, panel=True):
    return pack.PhosphorReadout.execute(image, text, corner, margin, text_scale, panel, INK, SCREEN).result[0]


# ---------------------------------------------------------------- schema

def test_node_ids_and_input_order_are_stable(pack):
    """Saved workflows address nodes by id and widgets by position."""
    expected = {
        "PhosphorQuantize": ["image", "dither", "threshold", "ink", "screen"],
        "PhosphorScanlines": ["image", "period", "thickness", "strength", "offset"],
        "PhosphorReadout": ["image", "text", "corner", "margin", "text_scale", "panel", "color", "background"],
    }
    for name, inputs in expected.items():
        schema = getattr(pack, name).define_schema()
        assert schema.node_id == name
        assert [i.name for i in schema.inputs] == inputs


# ---------------------------------------------------------------- PhosphorQuantize (A2)

def reference_old(image, dither, threshold):
    """The pre-0.1.3 formula; thresholds up to 0.5 must keep producing exactly this."""
    luma = torch.tensor([0.299, 0.587, 0.114], dtype=image.dtype)
    level = (image[..., :3] @ luma / (2 * threshold)).clamp(0, 1)
    if dither == "none":
        return level >= 0.5
    if dither == "floyd-steinberg":
        gray = (level * 255).round().to(torch.uint8).numpy()
        return torch.from_numpy(np.stack([np.array(Image.fromarray(g).convert("1")) for g in gray]))
    order = int(dither.split("-")[1])
    m = torch.zeros(1, 1, dtype=image.dtype)
    while m.shape[0] < order:
        m = torch.cat((torch.cat((4 * m, 4 * m + 2), 1), torch.cat((4 * m + 3, 4 * m + 1), 1)), 0)
    t = (m + 0.5) / order ** 2
    h, w = level.shape[1:]
    return level >= t.tile(-(-h // order), -(-w // order))[:h, :w]


@pytest.mark.parametrize("dither", DITHERS)
@pytest.mark.parametrize("threshold", [0.1, 0.42, 0.5, 0.8, 0.99])
def test_white_is_blank_and_black_is_full(pack, dither, threshold):
    white, black = torch.ones(1, 32, 48, 3), torch.zeros(1, 32, 48, 3)
    assert ink_share(quantize(pack, white, dither, threshold)) == 0
    assert ink_share(quantize(pack, black, dither, threshold)) == 1


@pytest.mark.parametrize("dither", DITHERS[1:])  # "none" is a hard cut, mid-grey falls on one side
@pytest.mark.parametrize("threshold", [0.1, 0.42, 0.5, 0.8, 0.99])
def test_grey_at_threshold_is_half_ink(pack, dither, threshold):
    grey = torch.full((1, 64, 64, 3), threshold)
    assert ink_share(quantize(pack, grey, dither, threshold)) == pytest.approx(0.5, abs=0.02)


@pytest.mark.parametrize("dither", DITHERS)
@pytest.mark.parametrize("threshold", [0.1, 0.25, 0.42, 0.5])
def test_low_thresholds_match_previous_output(pack, dither, threshold):
    image = torch.rand(2, 40, 56, 3, generator=torch.Generator().manual_seed(7))
    paper = reference_old(image, dither, threshold).unsqueeze(-1)
    expected = torch.where(paper, torch.tensor([0x0B, 0x1A, 0x10]) / 255, INK_RGB)
    assert torch.equal(quantize(pack, image, dither, threshold), expected)


def test_output_is_rgb_for_rgba_input(pack):
    assert quantize(pack, torch.rand(1, 8, 8, 4)).shape == (1, 8, 8, 3)


# ---------------------------------------------------------------- PhosphorScanlines (A5)

def test_scanlines_keep_alpha(pack):
    image = torch.rand(2, 12, 10, 4, generator=torch.Generator().manual_seed(3))
    out = pack.PhosphorScanlines.execute(image, 3, 1, 0.5, 0).result[0]
    assert torch.equal(out[..., 3], image[..., 3])
    assert torch.allclose(out[:, 2::3, :, :3], image[:, 2::3, :, :3] * 0.5)
    assert torch.equal(out[:, 0::3, :, :3], image[:, 0::3, :, :3])


# ---------------------------------------------------------------- PhosphorReadout (A1, A3, A4)

@pytest.mark.parametrize("size", [(160, 240), (8, 8)])
@pytest.mark.parametrize("corner", CORNERS)
@pytest.mark.parametrize("margin", [0, 4, 150, 200, 256])
@pytest.mark.parametrize("panel", [True, False])
def test_readout_never_fails_and_only_touches_its_corner(pack, size, corner, margin, panel):
    h, w = size
    image = torch.rand(1, h, w, 3, generator=torch.Generator().manual_seed(0))
    out = readout(pack, image, corner=corner, margin=margin, panel=panel)
    assert out.shape == image.shape
    changed = (out != image).any(-1)[0]
    if margin >= max(h, w):
        assert torch.equal(out, image)  # entirely outside the frame
    if changed.any():
        ys, xs = changed.nonzero(as_tuple=True)
        assert (ys >= margin).all() if corner.startswith("top") else (ys < h - margin).all()
        assert (xs >= margin).all() if corner.endswith("left") else (xs < w - margin).all()


def test_readout_partially_outside_is_clipped_at_the_edge(pack):
    image = torch.rand(1, 240, 240, 3, generator=torch.Generator().manual_seed(0))
    out = readout(pack, image, corner="top-left", margin=200)
    changed = (out != image).any(-1)[0]
    assert changed[200:, 200:].any()
    assert changed[:, 239].any() and changed[239, :].any()  # the panel runs into the right and bottom edges
    assert not changed[:200].any() and not changed[:, :200].any()


def test_readout_replaces_non_latin1_characters(pack):
    image = torch.zeros(1, 160, 240, 3)
    for text, ascii_twin in (("ТЕМП 21 °C", "???? 21 °C"), ("CO₂ 612", "CO? 612")):
        assert torch.equal(readout(pack, image, text=text), readout(pack, image, text=ascii_twin))
    # The degree sign is in Latin-1 and must still be drawn, not replaced.
    assert not torch.equal(readout(pack, image, text="21 °C"), readout(pack, image, text="21 ?C"))


@pytest.mark.parametrize("text", ["", "   ", "\n \n"])
@pytest.mark.parametrize("panel", [True, False])
def test_readout_blank_text_leaves_image_unchanged(pack, text, panel):
    image = torch.rand(1, 32, 48, 3)
    assert torch.equal(readout(pack, image, text=text, panel=panel), image)


def test_readout_keeps_alpha(pack):
    image = torch.rand(1, 160, 240, 4)
    assert torch.equal(readout(pack, image)[..., 3], image[..., 3])
