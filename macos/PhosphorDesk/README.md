# Phosphor Desk

A live green phosphor LCD on the macOS desktop: line art dithered to 1 bit at about 860 LCD pixels across,
with glow, scanlines, a refresh band and a boiling dither, and a sensor panel with real values from this Mac.
It sits under the desktop icons, lets clicks through and pauses while the desktop is covered. A still frame
of the same art becomes the system wallpaper, so the lock screen, Mission Control and the "off" state match.

```
TMP  40.2 °C     SoC die temperature (mean of the PMU tdie sensors)
CPU     5 %      all cores
GPU     7 %      IOAccelerator device utilisation
MEM  18.0 GB     active + wired + compressed
PWR   9.3 W      system total power (SMC PSTR)
FAN     0 rpm    fastest fan
BAT   100 %      internal battery, when there is one
CLK 18:10        clock (off by default)
```

## Install

Needs a Mac with Apple Silicon and macOS 14 or later. Download `PhosphorDesk-X.Y.Z-macos-arm64.zip` from
[Releases](https://github.com/glad2os/comfyui-phosphor-lcd/releases) (the `desk-v…` ones), unzip it and move
`PhosphorDesk.app` to Applications. The app is signed ad hoc, not notarized, so macOS refuses the first launch:
open it once, then click **Open Anyway** in System Settings > Privacy & Security, or run
`xattr -dr com.apple.quarantine /Applications/PhosphorDesk.app`.

## Build and run

Needs only the Command Line Tools (`xcode-select --install`), Python 3 with Pillow (for the app icon),
macOS 14 or later, Apple Silicon.

```sh
macos/PhosphorDesk/build.sh             # -> macos/PhosphorDesk/build/PhosphorDesk.app
macos/PhosphorDesk/build.sh install     # also copies it to ~/Applications, a stable home for Launch at login
python tools/phosphor.py desk on        # start it and turn the live wallpaper on
```

## Releases

Pushing a tag `desk-vX.Y.Z` (semver; `desk-v1.0.0-rc.1` makes a pre-release) runs
`.github/workflows/desk-release.yml` on a macOS runner: `VERSION=X.Y.Z build.sh`, a check of the bundle, a zip
made with `ditto`, and a GitHub release with the zip, its SHA-256 and the commits since the previous `desk-v` tag.
Running the workflow by hand is a dry run that only uploads the zip as a workflow artifact. These versions are
separate from the node pack's, which `pyproject.toml` sets for the Comfy Registry.

```sh
git tag desk-v0.2.0 && git push origin desk-v0.2.0
```

## Three ways to control it

All three edit one file, `~/Library/Application Support/PhosphorDesk/config.json`; the app follows it live.

**Menu bar icon** (a little green pixel monitor, top right): click it to open the app's window; right-click
(or Control-click) for the menu: Live Wallpaper on/off, Refresh Band on/off, the gallery with thumbnails, Settings…, Quit.

**The app's window** (the icon, the menu's Settings…, or at launch `open -b local.phosphor-desk --args --settings render`;
`--generate "<scene>"` opens it and starts a generation as the Generate button does):

| Tab | What |
|---|---|
| Wallpapers | The gallery: pick, add images, show in Finder, trash. **New wallpaper from ComfyUI**: describe a scene, Generate; progress and elapsed time while Qwen draws it. |
| Render | Dither (`none`, `floyd-steinberg`, `bayer-2/4/8`), threshold, LCD width (shows the resulting grid and upscale), ink and screen colors, glow radius and strength, scanlines. |
| Animation | Frame rate, boiling dither strength and rate, glow flicker, the refresh band (on/off and brightness), crawling scanlines. |
| Readout | Panel on/off, corner, which fields in which order. |
| General | Live wallpaper on/off, Launch at login, the system wallpaper still, the ComfyUI server, config.json, reset. |

**Terminal**, through the dev tool:

```sh
python tools/phosphor.py desk status                 # app, wallpaper, screen, login item, a generation in progress
python tools/phosphor.py desk on | off | launch | quit
python tools/phosphor.py desk get                    # every setting as key = value
python tools/phosphor.py desk set render.dither=bayer-4 animation.boil=0 readout.fields=TMP,CPU,PWR,CLK
python tools/phosphor.py desk set launchAtLogin=on systemWallpaper=off
python tools/phosphor.py desk set animation.refreshBandOn=off   # no stripe sweeping down the screen
python tools/phosphor.py desk list                   # the gallery, * marks the current one
python tools/phosphor.py desk use base_forest_floor  # or a path to a line-art image, which is imported first
python tools/phosphor.py desk import a.png b.png
python tools/phosphor.py desk generate "a wide botanical engraving of reeds and dragonflies over a pond, empty paper above" --use
```

`set` checks keys and values (unknown keys, dither and corner names, readout fields) and writes nothing if
any pair is wrong.

## New wallpapers

Both the Settings tab and `desk generate` run the same graph as `tools/phosphor.py wallpaper`: Qwen-Image-Edit
2509 with the Lightning LoRA (8 steps) draws "the scene, black ink on white paper, fine hatching…" on a white
canvas of about 1.5 MP at the screen's aspect (1648×928 on a 16:9 screen). They need a running ComfyUI with
those models (see the main README), talk to it only over HTTP (`comfy.server`, default `127.0.0.1:8188`) and
download the result through `/view`, so ComfyUI may live anywhere. On an M3 Pro one wallpaper takes several
minutes. The app's template is exported by `phosphor.py desk graph` at build time, so the two never drift.
Each generated image keeps its scene and seed in a `.json` next to it; right-click it in the gallery to
generate again with the same scene.

Good scenes leave room for the panel and the icons: "… across the lower third, empty white paper above".

## Files

```
~/Library/Application Support/PhosphorDesk/
  config.json      settings (app, Settings window and CLI)
  state.json       written by the app: pid, screen size, login item, a generation in progress
  Gallery/         line art, <name>.png plus an optional <name>.json (scene, seed, size)
  Stills/          the system wallpaper frames (the newest few)
```

## How it works

- `Screen.swift` repeats the node pack's math on the CPU: `PhosphorQuantize`'s threshold remap and dithers,
  and `PhosphorReadout`'s panel in Pillow's 6×11 bitmap font (`Sources/Font.swift`, generated by
  `gen_font.py`). Pixels are written in the display's color space, so nothing is converted per frame.
- `Live.swift` puts a borderless window at desktop level on the main screen; Core Animation scales the LCD
  up with nearest neighbour and adds the glow, scanline and refresh band layers.
- `Still.swift` composes the same frame at native resolution with Core Image for the system wallpaper and
  remembers the wallpaper it replaced, which turning the option off restores.
- `Sensors.swift` samples once a second while the panel is visible. CPU, memory and battery use public
  APIs and GPU load the IORegistry; SoC temperature (`IOHIDEventSystemClient`) and fans and power (the
  `AppleSMC` user client) are private, undocumented interfaces that may change with a macOS update.
- `StatusIcon.swift` draws the menu bar icon as pixel art in the LCD's colors; `gen_icon.py` draws the app
  icon (the bundled art dithered on a coarse LCD grid), which `build.sh` turns into `AppIcon.icns`.
- `Comfy.swift` fills the graph template, queues it, follows progress over ComfyUI's websocket and imports
  the result into the gallery. `Config.swift` and `Gallery.swift` hold the shared files.

On an M3 Pro at 2560×1440 (854×480 LCD pixels, ×3) it uses about 4–7% of one core.

## Not done yet

Only the main screen (other screens get the still); the live window does not follow Space-specific
wallpapers; not tested with Stage Manager or a built-in Retina display.
