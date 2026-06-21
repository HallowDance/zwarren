# zwarren

A small terminal emulator I'm writing in Zig to learn the language. It opens its
own X11 window and can tile four shells in a 2×2 grid, which is handy for keeping
an eye on a few CLI agents at once. Copy/paste and scrollback are keyboard-driven
— no mouse needed.

The code is meant to be read: around 2k lines, commented, with a longer
walkthrough in [DOCS.md](DOCS.md).

## Status

Early, and built mostly for fun. It handles shells and line-oriented programs
(`ls`, `grep`, `git`, and so on) well, and can show inline images (see below).
Full-screen TUIs like `vim`, `htop` and `less` don't render correctly yet —
there's no alternate-screen buffer. X11 only, Linux only.

## Requirements

- Zig 0.17
- Linux with X11
- libX11, libXft, fontconfig, libutil

On Arch/Manjaro: `sudo pacman -S libx11 libxft fontconfig`

## Build

```sh
zig build                          # -> zig-out/bin/zwarren
zig build test                     # unit tests
zig build -Doptimize=ReleaseFast   # faster build
```

## Usage

```sh
zwarren                # shell, drawn into the terminal you launched it from
zwarren --gui          # own window, one shell
zwarren --quad         # own window, four shells in a 2x2 grid
zwarren --dump ls -la  # run a command, print the final screen as text, exit
```

`ZWARREN_FONT` (a fontconfig pattern, default `monospace:pixelsize=16`) and
`ZWARREN_TITLE` configure the window.

## Keys (windowed modes)

Modal, like vim: a chord enters a mode, then you act, then `Esc` leaves.

Switch panes — `Ctrl+Shift+W`, then:

| key                | action                    |
| ------------------ | ------------------------- |
| `h` `j` `k` `l` / arrows | move focus in the grid |
| `1`–`4`            | jump to a pane            |
| `Esc` / `Enter` / `q` | leave                  |

Copy — `Ctrl+Shift+Space`, then:

| key                | action                       |
| ------------------ | ---------------------------- |
| `h` `j` `k` `l` / arrows | move the cursor        |
| `0` / `Home`, `End` | start / end of line         |
| `Space` / `v`      | start selecting              |
| `y` / `Enter`      | copy and leave               |
| `Esc` / `q`        | cancel                       |

Scrollback — `Shift+PageUp` / `Shift+PageDown` on the focused pane.

Copied text goes to both the clipboard and PRIMARY, so it pastes anywhere,
including between panes. The focused pane shows a green number in its corner; a
pane that printed something while unfocused turns yellow.

## Inline images

In a windowed mode, zwarren understands the iTerm2 inline-image escape
(`OSC 1337 ; File = ... : <base64>`) and draws the picture in place. The decoder
is built in and handles **PNG** (8-bit grayscale/RGB/RGBA); other formats are
ignored rather than shown. That covers anything that sends a PNG — matplotlib's
iterm backend, or a one-line `imgcat`:

```sh
imgcat() { printf '\033]1337;File=inline=1:%s\a' "$(base64 -w0 "$1")"; }
imgcat picture.png
```

Note: `chafa -f iterm` won't show — it encodes to TIFF, which the decoder
doesn't read.

## How it works

Full walkthrough in [DOCS.md](DOCS.md). In short: each pane is a child process on
a pseudoterminal; its output runs through a VT/ANSI parser into a grid of cells;
the grid is drawn with Xft, double-buffered. Inline images are decoded by a small
built-in PNG reader (`src/png.zig`) and blitted over the cells they occupy. The
multiplexer that handles panes, focus and modes is kept free of X11 so the logic
stays testable.

## License

MIT — see [LICENSE](LICENSE).
