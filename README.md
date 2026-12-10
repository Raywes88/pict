# pict

a clone of windows snip tool written (vibe-coded) in zig for my wayland+niri desktop

It's fast and native: raw Wayland, wl_shm and Cairo, with no toolkit and no GPU API. See
[PLAN.md](PLAN.md) for the architecture and roadmap.

**Status:** 1.1.0. Region, freeform, window and fullscreen capture, monitor-spanning
selections, an annotation editor that opens after each capture, a config file, a niri binds
generator, copying text out of a snip (OCR), and [screen recording](#recording) to MP4, WebM
or GIF with optional sound.

## Build

Requires Zig 0.17.1 plus `wayland`, `wayland-protocols`, `cairo`, `pango`, `libpng`,
`libjpeg-turbo`, `libwebp`, `libxkbcommon` and `systemd-libs` (sd-bus, for the Save As dialog
and notifications). All are standard on CachyOS/Arch.

OCR is optional: install `tesseract` and `tesseract-data-eng` (or other languages). pict loads
libtesseract only when you copy text, so it builds and runs without it.

Recording needs the `ffmpeg` command at run time (and nothing at build time). For hardware
encoding, ffmpeg needs NVENC (NVIDIA) or VA-API (`intel-media-driver` or Mesa) support, as
Arch's ffmpeg has; otherwise it uses libx264.

```sh
zig build -Doptimize=ReleaseFast --prefix ~/.local   # installs ~/.local/bin/pict
zig build test                                      # unit tests
```

## Use

```sh
pict                       # region: drag on a frozen screen, save + copy, open the editor
pict --no-edit             # same, without the editor
pict --edit shot.png       # open an existing PNG, JPEG or WebP in the editor
pict --freeform            # lasso; outside the shape is transparent
pict --window              # hover a window, click to capture it
pict --fullscreen          # focused output (asked from niri over $NIRI_SOCKET)
pict --fullscreen --all    # every output in one image
pict --copy-only           # clipboard only: no file, no editor
pict --ocr                 # select an area, copy its text (notification shows what was copied)
pict --format jpg          # save as JPEG (png, jpg or webp; the clipboard always gets PNG)
pict --delay 5 --cursor    # wait 5 s, include the pointer
pict -o - | some-tool      # PNG on stdout
```

Files go to `~/Pictures/Screenshots/Screenshot_%Y-%m-%d_%H-%M-%S.png` by default (see
[Config](#config)), and the path is printed on stdout. Esc or right-click cancels (exit status 1). `--adjust` keeps the selection open after
release: arrows move it, Shift+arrows resize it, Enter confirms. Selections can span monitors,
including ones at different scales (the result uses the highest scale).

**Window mode on niri 26.04:** niri only reports positions for floating windows. Those
hover-snap. Anywhere else, clicking captures the focused window through niri's own window
screenshot. niri puts that image on the clipboard too, even with `--no-copy`. Newer niri
reports tiled window positions as well, and pict uses them automatically.

## Recording

```sh
pict --record                    # drag an area (or click for the whole monitor), 3-2-1, record
pict --record                    # ...the same command again stops it
pict --record --fullscreen       # the focused monitor
pict --record --audio both       # with system sound and the microphone (system, mic, both)
pict --record --fps 60
pict --record --format gif       # or webm; converted when you stop
pict --record-pause              # pause, and again to resume
pict --record-stop               # stop (Esc in the selection, or the bind again in the countdown, cancels)
pict --record-status             # one line of JSON, for a waybar custom module
```

The area is chosen over the live screen, on one monitor. A countdown runs in the middle of it,
then a red dashed border marks it and a small pill outside it shows the time, pause and stop.
Neither is ever in the video: pict captures only the area, and draws both outside it. A
full-monitor recording has no outside, so it shows a notification with the stop key instead.

When you stop, the video is saved to `~/Videos/Screencasts/Recording_%Y-%m-%d_%H-%M-%S.mp4`
(see `[record]` in [Config](#config)) and copied to the clipboard as a file, so it pastes into a
chat or a file manager. A notification gives its length and size and has an Open button.

**How it works:** pict streams the area with wlr-screencopy and pipes raw frames to `ffmpeg`,
which encodes H.264 with NVENC on NVIDIA, VA-API on Intel or AMD, and libx264 otherwise. The
first recording tries them in that order and caches the winner in `~/.cache/pict/encoder`. An
unchanged screen costs almost nothing: pict sends a frame only when something changed (or
once a second), and ffmpeg holds the last one. The recording is written to MKV segments in
`~/.cache/pict` (pausing starts a new one), then remuxed into the MP4 in well under a second.
WebM (VP9) and GIF are converted from those segments after you stop. If pict is killed, ffmpeg
still finishes the segment, and the next `pict --record` saves it and tells you.

**Sound:** `system` records what's playing (`@DEFAULT_MONITOR@`), `mic` the default input,
and `both` mixes them. Each segment's sound is cut to its first frame, and pausing stops both.

**Not yet:** windows (niri 26.04 can't hand a window to a screencopy client), areas spanning
monitors, and a trim/preview window. [RECORDING.md](RECORDING.md) has the design and the
measurements.

### The editor

After a capture, the snip is saved and copied first, then the editor opens as a floating window.
Every change is re-copied to the clipboard about a quarter of a second after it settles, like the
Windows Snipping Tool, so you can annotate and paste without pressing anything. (If you run a
clipboard history such as cliphist, each re-copy is a new entry.)

| Key | Tool | Key | Action |
|---|---|---|---|
| `P` | Pen (Shift: straight) | `1`–`8` | Palette colour |
| `H` | Highlighter (multiplies, so text stays readable) | `[` `]` | Thinner / thicker |
| `E` | Eraser (removes whole marks) | `Ctrl+Z` / `Ctrl+Shift+Z` | Undo / redo |
| `L` / `A` | Line / arrow (Shift: 45°) | `Ctrl+C` | Copy now |
| | | `Ctrl+Shift+C` | Copy text (OCR) |
| `R` / `O` | Rectangle / ellipse (Shift: square, circle) | `Ctrl+S` | Save (overwrites the snip's file) |
| `T` | Text (click a text to edit it; Esc finishes) | `Ctrl+Shift+S` | Save as (desktop file dialog; PNG, JPEG, WebP) |
| `B` / `X` | Blur / pixelate box | `Ctrl+scroll`, `Ctrl+=`/`-` | Zoom |
| `C` | Crop (drag handles; Enter applies, Esc cancels) | `Ctrl+0` / `Ctrl+1` | Fit / 100% |
| `I` | Pick a colour from the image | scroll, middle-drag, `Space`+drag | Pan |

The rainbow swatch opens a colour picker. **Copy text** (the scan-corners button) reads the
text in the edited image, with blur and pixelate applied first, so redacted text isn't copied.
The text replaces the image on the clipboard until your next edit. Esc closes the editor; with unsaved changes it asks
you to close a second time. Annotations stay editable shapes until export, so undo is
unlimited and crop never loses pixels. Blur and pixelate hide content visually; for anything
truly sensitive, pixelate with a large size or cover it with a filled box, because light blur
can sometimes be reversed.

### niri binds

`pict --print-niri-binds` prints a `binds {}` block for every mode. It reads your niri config
and skips key combos that are already taken (falling back to a second choice, or printing the
line commented out with what holds it), and comments out binds that already run pict. Paste
the lines into your `binds {}`, or save the output as `~/.config/niri/pict.kdl` and add
`include "pict.kdl"` to `config.kdl`. The defaults follow Windows where they can:

```kdl
binds {
    Mod+Shift+S hotkey-overlay-title="Snip a region" { spawn "pict"; }
    Alt+Print hotkey-overlay-title="Snip a window" { spawn "pict" "--window"; }
    Shift+Print hotkey-overlay-title="Snip freeform" { spawn "pict" "--freeform"; }
    Ctrl+Print hotkey-overlay-title="Screenshot this monitor" { spawn "pict" "--fullscreen"; }
    Ctrl+Shift+Print hotkey-overlay-title="Screenshot all monitors" { spawn "pict" "--fullscreen" "--all"; }
    Mod+Print hotkey-overlay-title="Snip straight to the clipboard" { spawn "pict" "--copy-only"; }
    Mod+Shift+T hotkey-overlay-title="Copy text from the screen" { spawn "pict" "--ocr"; }
    Mod+Shift+Print hotkey-overlay-title="Snip in 5 seconds" { spawn "pict" "--delay" "5"; }
    Mod+Shift+R hotkey-overlay-title="Record the screen (again to stop)" { spawn "pict" "--record"; }
}
```

`Mod+Shift+R` is niri's default `switch-preset-window-height`, so with a stock config the
record bind lands on `Mod+Alt+R`.

## Config

`~/.config/pict/config.toml` (or `$XDG_CONFIG_HOME/pict/config.toml`) sets the defaults;
command-line flags override it. Every key is optional. `pict --print-config` prints the full
documented file with the built-in values, so the easiest start is:

```sh
mkdir -p ~/.config/pict && pict --print-config > ~/.config/pict/config.toml
```

| Table | Keys |
|---|---|
| `[capture]` | `mode` (region, freeform, window, fullscreen), `cursor`, `delay` |
| `[output]` | `dir`, `filename` (strftime template, no extension), `format` (png, jpg, webp), `jpeg_quality`, `save`, `copy` |
| `[editor]` | `open`, `auto_copy`, `confirm_close`, `tool`, `font` (any fontconfig name), `palette` (8 `"#rrggbb"`), `highlighter_color` |
| `[editor.sizes]` | starting size per tool: `pen`, `highlighter`, `eraser`, `line`, `arrow`, `rect`, `ellipse`, `text`, `blur`, `pixelate` |
| `[ocr]` | `language` (e.g. `"eng+deu"`), `notify` |
| `[record]` | `dir`, `filename`, `format` (mp4, webm, gif), `fps`, `encoder` (auto, nvenc, vaapi, x264), `quality`, `audio` (none, system, mic, both), `countdown`, `cursor`, `show_border`, `copy` |

A mistake in the file is reported on stderr with its line number and skipped; the rest still
applies, so a broken config never stops a capture.

## OCR

`pict --ocr` and the editor's Copy text use Tesseract through its C API. Screen text is small
for Tesseract, so pict upscales captures taken at scale below 1.5 two times and inverts
light-on-dark images first; both fixed misreads in testing. Lines that are only specks of
punctuation (what Tesseract makes of borders and icons) are dropped. A 1111×196 snip takes
about 130 ms. `--ocr` prints the text on stdout, copies it, and shows a desktop notification
(turn that off with `notify = false` under `[ocr]`).

## How the clipboard survives exit

Wayland clipboard contents are served by their owner, so pict forks a small background copy of
itself (`pict __serve-clipboard`). It owns the selection through `ext-data-control-v1` (or
`wlr-data-control`) and exits as soon as another app takes the clipboard. Without either
protocol it falls back to `wl-copy`. Set `PICT_DEBUG=1` to keep that process's stderr.

## Testing hooks

`--timings` prints per-stage latency.

`PICT_TEST_AUTOSELECT="DP-3:200,200,800,500"` (physical pixels on that output) drives the
overlay without input. It maps the overlay, drags in two steps and confirms. Use it for smoke
tests, then compare with `grim -g`.

`PICT_TEST_RECORD="seconds=4,pause=1-2"` stops a recording after 4 s, paused from 1 s to 2 s.
With `PICT_TEST_AUTOSELECT` (or `--fullscreen`) that scripts a whole recording; check the result
with `ffprobe`. `PICT_DEBUG=1` prints the ffmpeg command lines and keeps their log in
`~/.cache/pict`. `pict --record-bench [--seconds N] [--no-damage] [--encoder none]` streams
the focused monitor (or `PICT_BENCH_REGION="OUTPUT:x,y,w,h"`) to ffmpeg's null muxer and
reports frame rate, drops, write times and CPU use.

`PICT_TEST_EDITOR="tool rect; drag 20 20 200 120; key ctrl+z; dump /tmp/ui.png; save /tmp/out.png; quit"`
scripts the editor one frame at a time (image-pixel coordinates). The full command list is at
the bottom of `src/editor/Editor.zig`. `dump` writes the window as rendered, for checking the UI.

## License

GPL-3.0. See [LICENSE](LICENSE).
