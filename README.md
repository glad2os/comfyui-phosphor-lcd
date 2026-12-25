<div align="center">

![Phosphor LCD for ComfyUI: 1-bit dithering, scanlines and glow on a green phosphor screen](docs/banner.png)

**1-bit dithering and a green phosphor LCD look for ComfyUI.**<br>
Floyd-Steinberg and Bayer dithering to a fixed two-color palette, CRT-style scanlines, glow and a retro sensor readout:
three small custom nodes with no extra dependencies, plus ready-made botanical engraving workflows.

[![License: GPL-3.0](https://img.shields.io/badge/license-GPL--3.0-5fe37a?labelColor=0b1a10)](LICENSE)
[![ComfyUI custom nodes](https://img.shields.io/badge/ComfyUI-custom%20nodes-5fe37a?labelColor=0b1a10)](https://github.com/comfyanonymous/ComfyUI)
[![Comfy Registry](https://img.shields.io/badge/Comfy%20Registry-comfyui--phosphor--lcd-5fe37a?labelColor=0b1a10)](https://registry.comfy.org/publishers/glad2os/nodes/comfyui-phosphor-lcd)
[![No extra dependencies](https://img.shields.io/badge/dependencies-none-5fe37a?labelColor=0b1a10)](#requirements)

</div>

## Contents

- [Gallery](#gallery)
- [Wallpapers](#wallpapers)
- [Video](#video)
- [Nodes](#nodes)
- [Requirements](#requirements)
- [Install](#install)
- [Example workflows](#example-workflows)
- [How it works](#how-it-works)
- [Best settings](#best-settings)
- [Pitfall: ImageQuantize builds its palette from the image](#pitfall-imagequantize-builds-its-palette-from-the-image)
- [Experiment runner](#experiment-runner)
- [License](#license)

## Gallery

<table>
  <tr>
    <td width="50%"><img src="docs/lcd_toadstool_plate.png" alt="Toadstool plate"></td>
    <td width="50%"><img src="docs/lcd_moss_lichen_log.png" alt="Moss and lichen on a log"></td>
  </tr>
  <tr>
    <td align="center"><sub>Toadstool plate (text → engraving → LCD)</sub></td>
    <td align="center"><sub>Moss and lichen on a fallen log</sub></td>
  </tr>
  <tr>
    <td width="50%"><img src="docs/lcd_edit_chanterelles.png" alt="Chanterelles"></td>
    <td width="50%"><img src="docs/lcd_lake.png" alt="Lake, reeds and a city skyline"></td>
  </tr>
  <tr>
    <td align="center"><sub>Chanterelles (generated photo → engraving → LCD)</sub></td>
    <td align="center"><sub>Real photo of a lake and skyline → engraving → LCD</sub></td>
  </tr>
</table>

Every frame is exactly two colors, `#5fe37a` ink on a `#0b1a10` screen, at 480×320 LCD pixels,
upscaled ×3 with nearest neighbour and finished with glow and scanlines.

## Wallpapers

Three desktop wallpapers at 3456×2234 (16-inch MacBook Pro), each with and without the sensor panel.
Download them from the [wallpaper pack release](https://github.com/glad2os/comfyui-phosphor-lcd/releases/tag/wallpapers-v1).

<table>
  <tr>
    <td width="33%"><img src="docs/wallpaper_forest_floor.png" alt="Forest floor wallpaper"></td>
    <td width="33%"><img src="docs/wallpaper_fern_frame.png" alt="Fern frame wallpaper"></td>
    <td width="33%"><img src="docs/wallpaper_mushroom_plate.png" alt="Mushroom plate wallpaper"></td>
  </tr>
</table>

The scene is drawn once on a 1536×992 canvas, then the LCD stage runs at 864×559 LCD pixels and
upscales ×4 to the native screen size. The panel sits top-right, below the menu bar. For another screen:

```sh
python tools/phosphor.py wallpaper --screen 2560x1600 --scale 4
```

## Video

<p align="center"><img src="docs/video_lake.gif" alt="Looping LCD video of the lake: boiling Bayer dither, ticking sensor readout, crawling scanlines" width="100%"></p>

A 4-second seamless loop of the lake with minimal motion: the `bayer-4` dither boils slightly, the sensor
readout ticks with a blinking cursor, the scanlines crawl and a refresh band sweeps down the screen.
The preview is 960×640 (LCD pixels ×2); the `video` command writes 1440×960 MP4 and GIF,
see [Video loops](#video-loops).

## Nodes

All three live in the `image/filters` category.

| Node | What it does |
|---|---|
| **Phosphor 1-bit Quantize**<br>`PhosphorQuantize` | Dithers by luminance to a fixed black/white palette (`none`, `floyd-steinberg`, `bayer-2`, `bayer-4`, `bayer-8`) and paints ink and screen in two colors of your choice. `threshold` is the luminance that maps to 50% ink; raise it for more ink (pure white stays blank at any threshold). The output is RGB. |
| **Phosphor Scanlines**<br>`PhosphorScanlines` | Darkens every `period`-th band of `thickness` rows. Set `period` to the nearest-neighbour upscale factor so each LCD pixel row gets exactly one gap. |
| **Phosphor Readout**<br>`PhosphorReadout` | Draws 1-bit monospace text in a corner panel with an optional frame, using Pillow's built-in 6 px bitmap font (no font files, knows `°`). The font covers Latin-1 only: other characters, such as Cyrillic or `₂`, are drawn as `?`. Empty text leaves the image unchanged. Use it at LCD resolution, before the upscale. To render without the panel, bypass the node (Ctrl+B) or delete it. |

## Requirements

- ComfyUI 0.12.0 or newer: the V3 node API (`comfy_api.latest`, including `io.Color`). Tested with ComfyUI 0.47.0.
- No extra Python dependencies: the nodes use torch, numpy and Pillow, which ComfyUI already ships.
  `PhosphorReadout` needs Pillow 10.4.0 or newer for its bitmap font (`ImageFont.load_default_imagefont`);
  on older Pillow it falls back to `ImageFont.load_default()`.
- The pack contains no ComfyUI code and no model weights. ComfyUI is only the host that loads it.

## Install

**From the [Comfy Registry](https://registry.comfy.org/publishers/glad2os/nodes/comfyui-phosphor-lcd)** with
[comfy-cli](https://github.com/Comfy-Org/comfy-cli):

```sh
comfy node install comfyui-phosphor-lcd
```

Or search for **Phosphor LCD** in ComfyUI-Manager.

**Manually** with git:

```sh
cd ComfyUI/custom_nodes
git clone https://github.com/glad2os/comfyui-phosphor-lcd.git
```

Restart ComfyUI after installing.

## Example workflows

After a restart the workflows appear under this pack in ComfyUI's workflow templates browser.
You can also open them from [`example_workflows/`](example_workflows):

| File | Pipeline |
|---|---|
| `phosphor_botanical_txt2img.json` | Qwen-Image-Edit-2509 draws an engraving on a blank white canvas → LCD |
| `phosphor_botanical_edit.json` | Your photo → engraving (Qwen-Image-Edit-2509) → LCD. Pick the photo in `LoadImage`. The engraving keeps the photo's aspect ratio; the LCD stage crops it to 3:2 around the center. |

`.json` is the UI format; `.api.json` is the same graph for `POST /prompt`.

### Required models

Only the example workflows need these; the nodes themselves need no models.

| Model | Put in | Download |
|---|---|---|
| `qwen_image_edit_2509_fp8_e4m3fn.safetensors`<br><sub>Qwen-Image-Edit-2509, fp8</sub> | `models/diffusion_models` | [Comfy-Org/Qwen-Image-Edit_ComfyUI](https://huggingface.co/Comfy-Org/Qwen-Image-Edit_ComfyUI/tree/main/split_files/diffusion_models) |
| `Qwen-Image-Edit-2509-Lightning-8steps-V1.0-bf16.safetensors`<br><sub>Lightning 8-step LoRA</sub> | `models/loras` | [lightx2v/Qwen-Image-Lightning](https://huggingface.co/lightx2v/Qwen-Image-Lightning/tree/main/Qwen-Image-Edit-2509) |
| `qwen_2.5_vl_7b_fp8_scaled.safetensors`<br><sub>text encoder</sub> | `models/text_encoders` | [Comfy-Org/Qwen-Image_ComfyUI](https://huggingface.co/Comfy-Org/Qwen-Image_ComfyUI/tree/main/split_files/text_encoders) |
| `qwen_image_vae.safetensors`<br><sub>VAE</sub> | `models/vae` | [Comfy-Org/Qwen-Image_ComfyUI](https://huggingface.co/Comfy-Org/Qwen-Image_ComfyUI/tree/main/split_files/vae) |

> [!IMPORTANT]
> Check each model's license before using the outputs commercially or redistributing them.
> This repository does not include or redistribute any model weights.

> [!TIP]
> The LCD stage works on any image. Feed it your own line art and you can skip the models entirely.

## How it works

The pipeline has two stages. Stage A makes black-on-white engraving line art; stage B turns any
image into a 1-bit phosphor screen.

<table>
  <tr>
    <td width="50%"><img src="docs/lineart_mushrooms_fern.png" alt="Stage A: engraving line art"></td>
    <td width="50%"><img src="docs/lcd_mushrooms_fern.png" alt="Stage B: phosphor LCD"></td>
  </tr>
  <tr>
    <td align="center"><sub>Stage A: Qwen-Image-Edit-2509, 8 Lightning steps</sub></td>
    <td align="center"><sub>Stage B: 480×320 floyd-steinberg, glow 6, scanlines 0.3</sub></td>
  </tr>
</table>

```text
Stage A (line art)
  txt2img: EmptyImage(white 1216x832) ──┐
  edit:    LoadImage → ImageScaleToTotalPixels(1 MP) ──┤
                                           TextEncodeQwenImageEditPlus (+ empty negative)
  UNETLoader(edit 2509 fp8) → LoraLoaderModelOnly(Lightning 8 steps) → ModelSamplingAuraFlow(3)
  → KSampler(8 steps, cfg 1, euler/simple) → VAEDecode → SaveImage(lineart)
      latent: txt2img EmptySD3LatentImage(1216x832), edit VAEEncode(scaled photo), so it keeps the photo's size

Stage B (LCD)
  ImageScale(area, 480x320, crop center)
  → PhosphorQuantize(floyd-steinberg, threshold 0.42, ink #5fe37a, screen #0b1a10)
  → PhosphorReadout(top-right, margin 4, text_scale 1, panel)
  → ImageScaleBy(nearest-exact, x3)                         → 1440x960
  → ImageBlur(6, sigma 3) → ImageBlend(screen, 0.3) with the sharp copy
  → PhosphorScanlines(period 3, thickness 1, strength 0.3)  → SaveImage(lcd)
```

The quantized frame holds exactly two colors, so nothing in between survives the nearest-neighbour
upscale, and the glow is the only soft element on screen.

## Best settings

| Setting | Recommended | Notes |
|---|---|---|
| LCD resolution | **480×320**, ×3 nearest | 240×160 is too coarse for hatching; sparse contour drawings also look clean at 360×240 with no dither. |
| Dither, dense engraving | **floyd-steinberg** | Mushrooms, moss, ferns: hatching turns into stipple and reads as real 1-bit. |
| Dither, light hatching | **bayer-4** | Water, sky, distant background: an even screen texture and crisper skylines, at the cost of a slightly softer foreground. |
| Glow | **6** radius, **0.3** screen blend | 10 adds visible haze on the background; 6 keeps the glow on the lines. |
| Scanlines | **0.3** strength | 0.2 is barely visible, 0.5 dims the picture. Put them last so the glow does not blur them, and keep `period` equal to the upscale factor. |
| Readout | before `ImageScaleBy` | Otherwise the text does not land on the LCD pixel grid. `text_scale 2` reads better from a distance. |

<details>
<summary><b>Dither × LCD size</b></summary>

![Dither x LCD size](docs/grid_dither_x_size.png)

</details>

<details>
<summary><b>Glow radius 0 / 6 / 10</b></summary>

![Glow radius](docs/grid_glow.png)

</details>

<details>
<summary><b>Readout at text_scale 1 and 2</b></summary>

![Readout text_scale 1 and 2](docs/grid_readout.png)

</details>

<details open>
<summary><b>Light hatching: floyd-steinberg vs bayer-4</b></summary>

![Lake and skyline: floyd-steinberg vs bayer-4](docs/grid_floyd_vs_bayer4.png)

</details>

## Pitfall: ImageQuantize builds its palette from the image

ComfyUI's built-in `ImageQuantize` picks its palette by median cut over the image itself. Sparse dark
lines on a white page then give a palette of white + light grey (255 / 116 in our test). The ink is
lost and the output is an empty screen.

`PhosphorQuantize` avoids this with a fixed palette. If you want to stay with built-in nodes only,
stitch a black block of the same size next to the image before quantizing and crop it off afterwards.
The block pins one palette entry to black (the palette becomes 213 / 0), and the rest is deterministic:

```text
ImageStitch(+ black EmptyImage) → ImageQuantize(colors 2) → ImageCropV2
→ ImageToMask(red) → ThresholdMask(0.5) → InvertMask
→ ImageCompositeMasked(destination = EmptyImage #0b1a10, source = EmptyImage #5fe37a, mask)
```

On the same line art `PhosphorQuantize` (threshold 0.42) agrees with this chain on about 95% of
pixels with floyd-steinberg. With the anchor chain, floyd-steinberg loses most of the light water
and sky hatching, so bayer-4 is the safer choice there. All images in this README are rendered with
`PhosphorQuantize`.

## Experiment runner

[`tools/phosphor.py`](tools/phosphor.py) builds the graphs in Python and runs experiments through a
running ComfyUI server over HTTP (`127.0.0.1:8188`; change it with `--server HOST:PORT` or `COMFYUI_SERVER`). It also makes contact sheets and regenerates
`example_workflows/`. It needs only the standard library and Pillow. It uses the ComfyUI folder only
to copy images into `input/` and read results from `output/`.

Start ComfyUI with this pack installed, then:

```sh
export COMFYUI_PATH=/path/to/ComfyUI    # or pass --comfy /path/to/ComfyUI before the command
python tools/phosphor.py base           # stage A on three botanical prompts
python tools/phosphor.py edit my_photo.jpg
python tools/phosphor.py lcd my_image.png     # only the LCD stage on any image, no models needed
python tools/phosphor.py grids --main base_qwen_mushrooms_fern --width 480 --dither floyd-steinberg --glow 6 --scanlines 0.3
python tools/phosphor.py export         # regenerate example_workflows/
python tools/phosphor.py export --no-readout   # same workflows without the PhosphorReadout panel
python tools/phosphor.py wallpaper      # desktop wallpapers, see Wallpapers above
python tools/phosphor.py video --gif    # looping LCD videos, see below
```

`grids` and `export` accept `--no-readout` to leave out the sensor panel.
`lcd` keeps the image's aspect ratio and writes `tools/results/lcd_<name>.png`. `--size` sets the longer side
in LCD pixels and `--scale` the upscale; `--dither`, `--glow`, `--scanlines` and `--readout` control the look.
Dark areas become the glowing ink, so line art on white works best and photos look like negatives.
Without `--comfy` or `COMFYUI_PATH` the tool assumes the pack sits in `ComfyUI/custom_nodes/`.
Results go to `tools/results/` and `tools/contact_sheets/` (git-ignored). The `base` and `photos`
commands also reference SDXL checkpoints (Pony XL, lustify) that were used only for comparison runs.
Edit the names in the script to use your own.

On an Apple M3 Pro a Qwen frame takes about 7–9 minutes at 8 steps; an LCD pass takes seconds.

### Video loops

`video` turns line art (the image before the LCD stage) into a short seamless loop with minimal motion:
the dither boils slightly in the inked areas, the sensor readout ticks with a blinking cursor, the
scanlines crawl, a soft refresh band sweeps down the screen and the glow flickers a little. It repeats the
LCD stage with Pillow, with the same dithers as `PhosphorQuantize`, so it runs without ComfyUI. It needs
ffmpeg on `PATH`.

```sh
python tools/phosphor.py video                          # every results/base_*.png and edit_*.png
python tools/phosphor.py video my_lineart.png --gif     # one file, plus a one-loop GIF
python tools/phosphor.py video my_lineart.png --boil 0 --no-readout   # still dither, no sensor panel
python tools/phosphor.py video my_photo_edit.png --dither bayer-4       # ordered dither, as in the lake above
```

The default is a 4 s loop at 12 fps, written four times into a 1440×960 MP4 (`--seconds`, `--fps`,
`--repeat`). `--boil` sets the noise added before dithering and `--boil-every` how often it changes.
`--dither` takes the node's options (default `floyd-steinberg`). Photo edits with many mid-tones boil
more and make larger files than clean line art; `bayer-4` keeps the pattern steadier and the file
smaller (the lake loop: 8.7 MB instead of 22 MB with Floyd-Steinberg).

## License

[GPL-3.0](LICENSE), the same as ComfyUI.
