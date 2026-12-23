# zwarren — a guided tour

This document explains **how a terminal emulator works** and **how this one is
built in Zig**, in enough depth that you can read the source and understand
every line. It assumes you can program (you know Python / C# / a bit of C) but
have only a little Zig. New Zig ideas are introduced where they first appear and
collected in a cheat-sheet near the end.

Read it top to bottom once, then keep it open beside the source.

---

## 1. What even *is* a terminal emulator?

Long ago, a "terminal" was a physical device: a keyboard and a screen on the end
of a wire, talking to a big computer. You typed; bytes went down the wire. The
computer sent bytes back; characters appeared on the screen. Some of those bytes
were *text* ("print an A"), and some were *commands* ("move the cursor up",
"clear the screen", "make the next text red"). Those commands were encoded as
short sequences of bytes starting with the **Escape** character — "escape
sequences".

A *terminal emulator* is a program that pretends to be that physical device.
When you open a terminal app, it:

1. starts a **shell** (or any program) as a child process,
2. connects to it through a **pseudoterminal** so the child thinks it's talking
   to a real terminal,
3. **reads the bytes** the child produces,
4. **interprets** them — plain text becomes characters on a grid; escape
   sequences move the cursor, set colours, clear regions,
5. **draws** the grid, and
6. **sends your keystrokes** back to the child.

That's the whole job. Everything in this codebase is one of those six things.

### The data flow

```
   you type                        program prints
      │                                   ▲
      ▼                                   │ bytes (text + escape codes)
 ┌─────────┐   keystrokes      ┌──────────┴──────────┐
 │  stdin  │ ───────────────▶  │   PTY master  (fd)  │
 └─────────┘                   └──────────┬──────────┘
                                          │ read()
                                          ▼
                                  ┌───────────────┐   "print 'A'",
                                  │    Parser     │   "cursor up", ...
                                  │ (state machine)│ ─────────────┐
                                  └───────────────┘               ▼
                                                          ┌───────────────┐
                                                          │     Grid      │
                                                          │ cells+cursor  │
                                                          └───────┬───────┘
                                                                  │ render
                                                                  ▼
                                                          your real screen
```

In this project: the PTY plumbing is **`sys.zig`**, the parser is
**`Parser.zig`**, the grid is **`Grid.zig`**, the loop that ties them together
(plus rendering) is **`main.zig`**, and the optional graphical window is
**`x11.zig`**.

---

## 2. The pseudoterminal (PTY)

A program like `ls` behaves differently depending on whether its output is a
terminal or a pipe. To a pipe, `ls` prints one filename per line, no colour. To
a terminal, it prints columns and colours. It checks with `isatty()`. So if we
want to host real terminal programs, we cannot just use an ordinary pipe — we
need to give the child something that *is* a terminal as far as the OS is
concerned. That is a **pseudoterminal**.

A PTY is a kernel object with two ends:

- the **slave** — handed to the child as its stdin/stdout/stderr. To the child
  it is indistinguishable from a real terminal.
- the **master** — kept by us. Whatever the child writes to its stdout appears
  here for us to `read()`. Whatever we `write()` here appears to the child as
  keyboard input.

Creating all this by hand is fiddly (`posix_openpt`, `grantpt`, `unlockpt`,
`fork`, `setsid`, `dup2`, ...). The libc function **`forkpty`** does the whole
dance in one call: it makes the PTY, forks, wires the child's stdio to the
slave, and returns the master fd to us. We use it in `sys.zig`:

```zig
const pid = c.forkpty(&master, null, null, &ws);
if (pid == 0) {
    // child: replace ourselves with the requested program
    _ = c.execvp(argv[0], @ptrCast(&cargv));
    c._exit(127);          // only reached if exec failed
}
// parent: `master` is our handle on the child's terminal
```

`fork` is the classic Unix "clone this process" call: it returns **twice** —
`0` in the new child, the child's PID in the parent. The child immediately
`execvp`s the target program, which *replaces the process image* (so the code
after it only runs if exec fails).

That's the entirety of the systems-programming magic. Everything else is byte
manipulation.

---

## 3. The screen model — `Grid.zig`

Once we can read the child's bytes, we need somewhere to put the resulting
characters. That's the **grid**: a 2-D array of cells, plus a cursor.

```zig
pub const Cell = struct {
    cp: u21 = ' ',     // a Unicode code point
    pen: Pen = .{},    // how to draw it (colour, bold, ...)
};
```

The grid stores cells **row-major** in one flat slice (`y * cols + x`) rather
than a slice-of-slices: one allocation, better cache behaviour, trivial to
`@memset`/`@memcpy` whole rows when scrolling.

Every escape command eventually becomes a method on the grid:

- `print(cp)` — write a character at the cursor and advance it (wrapping at the
  right edge).
- `lineFeed()`, `carriageReturn()`, `backspace()`, `tab()` — the control
  characters every terminal supports.
- `cursorUp/Down/Left/Right`, `cursorTo` — movement.
- `eraseInLine`, `eraseInDisplay`, `eraseChars` — clearing.
- `scrollUp` — when text reaches the bottom row, everything shifts up and a
  blank row appears at the bottom. This is what makes a terminal "scroll".
- `applySgr` — set the pen's colour/attributes.

Crucially, **`Grid.zig` does no I/O**. It doesn't know about PTYs, escape codes,
or screens. That isolation is why it can be unit-tested directly (see the
`test` blocks at the bottom of the file) — we poke the model and assert on cell
contents, no child process required.

### A note on colour

`Color` is a **tagged union** — it is *exactly one of*:

```zig
pub const Color = union(enum) {
    default,                              // "use the terminal's default"
    indexed: u8,                          // palette colour 0–255
    rgb: struct { r: u8, g: u8, b: u8 },  // 24-bit true colour
};
```

This is a great fit: a colour genuinely is one of those three things, and Zig's
`switch` forces us to handle each case when rendering, so we can't forget one.

---

## 4. The parser — `Parser.zig`

This is the conceptual heart, and the most interesting part to study.

The child's output is a single stream of bytes with text and commands mixed
together. For example, `ls --color` might emit:

```
ESC [ 0 m ESC [ 0 1 ; 3 4 m s r c ESC [ 0 m \n
└─reset──┘ └─bold,blue─┘ └text┘ └reset┘
```

You can't decode this with a simple loop-and-`if`, because **the meaning of a
byte depends on the bytes before it**. The `0` in `ESC [ 0 m` is a parameter;
the same `0` in the middle of a filename is just text. The standard way to
handle "meaning depends on history" is a **finite state machine**: you keep a
*state*, and each incoming byte may emit output and/or change the state.

The canonical reference is Paul Williams' VT500 parser
(<https://vt100.net/emu/dec_ansi_parser>). We implement a pragmatic subset. Our
states:

```zig
const State = enum {
    ground,   // ordinary text and simple control chars
    escape,   // we just saw ESC; what kind of sequence is this?
    csi,      // inside ESC [ ... — collecting parameters
    osc,      // inside ESC ] ... — a string (window title); we skip it
    osc_esc,  // saw ESC inside an OSC; an ESC \ terminates it
    charset,  // ESC ( X — ignore one byte
};
```

The whole machine is one `switch` on the state, each arm a `switch` on the byte.
In `ground`:

```zig
fn ground(self: *Parser, b: u8) void {
    switch (b) {
        0x1b => self.state = .escape,         // ESC — a sequence starts
        0x0a, 0x0b, 0x0c => self.grid.lineFeed(),
        0x0d => self.grid.carriageReturn(),
        0x08 => self.grid.backspace(),
        0x09 => self.grid.tab(),
        0x00...0x07, 0x0e...0x1a, 0x1c...0x1f => {}, // BEL and other C0: ignore
        else => self.text(b),                 // 0x20+ : printable text
    }
}
```

Note Zig's **range patterns** (`0x00...0x07`) — they make a byte-classifying
`switch` read almost like the spec tables. And the compiler checks the arms
don't overlap: an earlier version of this file listed `0x1b` *and* a range that
included `0x1b`, and the build failed with "duplicate switch value". That's the
type system catching a real bug for free.

### CSI: the parameterised commands

`ESC [` starts a **CSI** ("Control Sequence Introducer") sequence: some numbers
separated by `;`, then a final letter that says what to do. We collect the
numbers as they stream in:

```zig
'0'...'9' => { self.cur = self.cur * 10 + (b - '0'); self.has_digit = true; },
';'       => self.pushParam(),     // finish this number, start the next
0x40...0x7e => {                    // a final byte (@ A–Z [ \ ] ^ _ ` a–z ...)
    self.finishParams();
    self.dispatch(b);              // do the thing
    self.state = .ground;
},
```

Then `dispatch` maps the final byte to a grid operation:

```zig
'A' => g.cursorUp(self.param(0, 1)),     //  ESC [ 3 A  → up 3
'H' => g.cursorTo(self.param(0, 1), self.param(1, 1)), // row;col
'J' => g.eraseInDisplay(self.param(0, 0)),
'm' => g.applySgr(self.params[0..self.nparams]),       // colours
```

`param(i, default)` returns parameter *i*, or a default when it's missing or
zero — because most commands treat "no number" as 1 (move one cell) or 0 (erase
mode 0). This is exactly the kind of small, spec-mandated detail that separates
a terminal that *works* from one that *almost* works.

### Decoding UTF-8 as it streams

Text isn't always one byte per character. `é` is two bytes (`0xC3 0xA9`), an
emoji can be four. Worse, a character can be **split across two `read()`s**. So
the parser keeps a tiny incremental UTF-8 decoder: when it sees a lead byte it
records how many continuation bytes to expect, and only calls `grid.print` once
a full code point has arrived. (There's a test that feeds `é` one byte at a time
and checks it still decodes.)

---

## 5. Tying it together — `main.zig`

`main.zig` is the conductor. After parsing the command line, it spawns the child
(`sys.spawn`) and then runs one of two loops.

### Headless `--dump` mode (start here)

The simplest path, and the one the automated test uses:

```zig
while (true) switch (sys.read(child.master, &buf)) {
    .data => |n| parser.feed(&grid, buf[0..n]), // bytes → parser → grid
    .again => {},
    .eof => break,                        // child exited
};
// then print the final grid as plain text
```

No raw mode, no escape codes on the way out — just run the program to
completion and print what ended up on the screen. `./zwarren --dump ls -la` runs
`ls` on a real PTY, parses its coloured/columnar output, and prints the
resulting text. That single command exercises `sys` + `Parser` + `Grid`
end-to-end.

### Interactive mode

The real terminal does three extra things:

1. **Raw mode.** Normally your terminal line-buffers input and echoes it. We turn
   that off (`enableRawMode` in `main.zig`) so each keystroke goes straight to
   the child and the child controls the screen. We save the old settings and
   restore them on exit with `defer` — so even an early return cleans up.

2. **The event loop with `poll`.** We must watch *two* sources at once — the
   child's output and the user's keyboard — and react to whichever speaks first.
   `poll` blocks until either fd is readable:

   ```zig
   _ = posix.poll(&fds, -1);                       // wait for activity
   if (fds[0].revents & posix.POLL.IN != 0) { ... } // child → grid → redraw
   if (fds[1].revents & posix.POLL.IN != 0) { ... } // keyboard → child
   ```

3. **Rendering.** After each chunk of output we redraw the whole grid in one
   `write` (less flicker), translating each cell's pen back into SGR escape
   codes for the *host* terminal. Because the host speaks the same colour codes,
   we can pass indexed and true colours straight through. We only emit a new SGR
   sequence when the pen actually changes from the previous cell — a small
   optimisation that also shortens each frame.

---

## 6. `sys.zig` and talking to C

Zig has first-class C interop. Every header we need is listed in `src/c.h`,
and `build.zig` runs it through a translate-c step that turns it into a Zig
module (Zig 0.17 removed the old in-source `@cImport` builtin in favour of this):

```zig
// build.zig
const translate_c = b.addTranslateC(.{ .root_source_file = b.path("src/c.h"), ... });
exe_mod.addImport("c", translate_c.createModule());

// sys.zig / x11.zig
pub const c = @import("c");
```

After this, `c.forkpty`, `c.struct_winsize`, `c.TIOCGWINSZ` are just... there.
No hand-written bindings. Two practical notes:

- **Translate C once.** Each translation is its own set of types, so a
  `struct_winsize` from one is a *different type* from another's. One header,
  one module, shared by the whole program.
- **Wrap the raw calls.** Instead of returning `-1` and making callers inspect
  `errno`, `sys.read` returns a tagged union — `.data`, `.again`, or `.eof` —
  so the event loop handles each case explicitly. (`.eof` is also how a child
  exit surfaces: reading a PTY master after the child dies yields `EIO`, which
  we translate to end-of-file.)

---

## 7. Opening our own window — `x11.zig`

In plain interactive mode, zwarren renders *back into the terminal that launched
it* — so it borrows that terminal's window and font. `--gui` mode is different:
it opens **its own window** and rasterises glyphs itself, using **X11 + Xft**
(the same font stack the suckless terminal `st` uses). Now zwarren owns the
pixels.

A graphical backend has five jobs, and `x11.zig` is organised around them:

1. **Create a window.** Open a connection to the X server, create a window, and
   map it. One Zig-specific gotcha lives here: X11's `DefaultScreen`,
   `RootWindow`, `BlackPixel`, etc. are *function-like C macros*, and
   translate-c cannot turn those into functions. The fix is to call the real underlying
   functions — `XDefaultScreen`, `XRootWindow`, … — which the macros are just
   shorthand for. (This is the single most common wall people hit using Xlib
   from Zig; now you know the workaround.)

2. **Measure a cell.** A monospace font gives every cell the same size. The line
   height is the font's `ascent + descent`. The *width* is more subtle, and it
   bit us during development: the obvious-looking `font.max_advance_width` is
   inflated by fontconfig to cover wide CJK fallback glyphs, which made every
   cell ~3× too wide and produced a giant window. The correct approach (what
   `st` does) is to **measure** a real ASCII glyph with `XftTextExtentsUtf8` and
   use its advance:

   ```zig
   var ext: c.XGlyphInfo = undefined;
   c.XftTextExtentsUtf8(dpy, font, "M", 1, &ext);
   const cw: u16 = @intCast(ext.xOff);   // the true monospace cell width
   ```

3. **Translate cells to pixels.** `render` walks the grid and, per cell, fills a
   background rectangle (only when it differs from the default) and draws the
   glyph with `XftDrawStringUtf8`. Colours are pre-allocated once at startup as
   the full xterm 256-colour palette (16 ANSI + a 6×6×6 cube + a grey ramp);
   24-bit "true colour" cells allocate a temporary on the fly. The block cursor
   is just a cell drawn inverted. Frames are drawn into an off-screen pixmap and
   blitted to the window in one `XCopyArea` — **double buffering**, so there's no
   per-keystroke flicker from the background clear.

   **Font fallback.** The primary font (e.g. `monospace`) won't have every glyph
   — powerline arrows, Nerd-Font icons, and emoji used by fancy shell prompts
   are missing, and Xft would draw the empty `.notdef` box. So `fontFor(cp)`
   checks `XftCharExists`; if the primary lacks the glyph it asks **fontconfig**
   for a font that has *exactly that character* at our pixel size, caches it, and
   draws with it. (If no installed font has the glyph — e.g. CJK with no CJK font
   on the system — you still get the box; nothing can draw what isn't there.)

4. **Turn key events into bytes.** `pump` drains pending X events. Key presses
   become the bytes a program expects: arrows/Home/End/PageUp become escape
   sequences (`\x1b[A`, …), and everything else falls back to `XLookupString`,
   which handles printable characters, Enter, Tab, Backspace and Ctrl combos.

5. **React to resizes.** A `ConfigureNotify` event means the window changed
   size; we recompute rows/cols, `Grid.resize` the model, and tell the kernel
   the new size with `TIOCSWINSZ` — which also sends `SIGWINCH` to the child so
   the shell reflows.

The event loop `poll`s the **X connection's file descriptor**
(`XConnectionNumber`) alongside every pane's PTY master, so it wakes for either
child output or user input.

**Double buffering (no flicker).** A frame is drawn into an off-screen *pixmap*,
then copied to the window in a single `XCopyArea`. If we drew straight to the
window, the per-frame "clear to background, then paint cells" would briefly show
the blank clear — a visible flicker on every keystroke (the shell echoes your
key, triggering a repaint). Rendering off-screen and blitting once makes each
frame appear atomically. The pixmap is recreated when the window is resized.

What it deliberately doesn't do yet: it's X11-only (no Wayland), repaints the
whole window each frame rather than only the changed cells (correct and now
flicker-free, but more work than necessary for a huge `cat`), and doesn't handle
wide characters. Those are in the next-steps list.

---

## 8. Selecting and copying — `Select.zig` + the X clipboard

Copy mode (GUI only) lets you select and copy text with the keyboard. It splits
cleanly into two halves, and the split is instructive.

**The easy half — `Select.zig`.** This is pure logic, no X11: where the
selection cursor is, where it was anchored, which cells are "in" the selection,
and how to turn a region into text. Because it touches nothing external, it's
unit-tested exactly like `Grid` (drag direction normalisation, stream-vs-block
semantics, trailing-space trimming). The selection is a *stream* selection — it
flows in reading order from anchor to cursor across line wraps — which is what
you expect when copying terminal text.

**The hard half — actually putting text on the clipboard.** Newcomers assume
"copy" writes to some OS clipboard buffer. On X11 there is **no such buffer**.
Instead:

1. You declare *ownership* of a selection (`CLIPBOARD` and/or `PRIMARY`) with
   `XSetSelectionOwner`, keeping the copied bytes in your own memory.
2. When another program pastes, the X server sends *you* a `SelectionRequest`
   event, and you answer it — first a `TARGETS` query ("what formats do you
   offer?"), then the real transfer (`UTF8_STRING`) via `XChangeProperty` +
   a `SelectionNotify` you send back.
3. If a third app copies something, you get `SelectionClear` and drop your copy.

`x11.zig`'s `handleSelectionRequest` is that protocol in ~15 lines. The
consequence users feel: clipboard text lives only while zwarren runs (unless a
clipboard manager is around to take ownership when you quit). That's not a bug —
it's how X has always worked, and now you know why.

The two halves meet in `pump`: while copy mode is active, keystrokes are routed
to the selection (movement, anchor, yank) instead of to the child, and the
`render` path highlights selected cells by drawing them inverted.

---

## 9. Many terminals in one window — `Session.zig` + `Mux.zig` (and scrollback)

`--quad` runs four independent terminals in a 2×2 grid — one window, four
agents. Two pieces make this work, plus a `Grid` addition for history.

**`Session.zig` — one pane.** A session bundles the three things that are a
single terminal: a child on a PTY, a `Grid`, and a `Parser`. This is exactly the
single-terminal pipeline from earlier, boxed up so we can have several. (It's
also *why* §4's parser refactor mattered: because `Parser` takes its grid per
call instead of storing a pointer, a `Session` can own a `Grid` and a `Parser`
side by side in an array without a dangling pointer when the array moves.)

**`Mux.zig` — the application brain.** It owns `[4]Session`, tracks the focused
pane, and runs a modal state machine that generalises copy mode:

```
normal : keys → the focused pane's child
copy   : keys drive a selection       (Ctrl+Shift+Space)
pane   : keys move focus between panes (Ctrl+Shift+W; then hjkl / 1–4)
```

The neat architectural trick: **`Mux` is X11-free.** The window backend decodes
raw X events into a neutral `KeyEvent` (a `code` for special keys, a modifier-
independent `ch` for letters so `Ctrl+Shift+W` still reads as 'w') and calls
`handleKey`, which returns a tiny `Action` — almost always "redraw", occasionally
"put this text on the clipboard". So the backend depends on the brain, the brain
depends on nobody, and there's no import cycle. That layering is worth copying in
your own programs: push policy into a dependency-free core, keep the platform
glue at the edge.

Laying out four panes is just arithmetic (`paneRect`): split the cell grid into
quadrants with a one-cell separator cross. Because none of it touches X, the
tests at the bottom of `Mux.zig` build a `Mux` by hand and check the layout and
focus movement without spawning anything. Spatial focus movement treats the
focus index as `(row, col)` and clamps. The focused pane shows a green corner
digit; a pane that produced output while unfocused goes yellow — that's your
"which agent is working" cue.

**Scrollback (`Grid`).** Rows that scroll off the top used to vanish; now
`scrollUp` first pushes them into a **ring buffer** (`pushHistory`). A `view`
offset records how far back you're looking, and `visibleAt(x, row)` returns the
right cell — from history when scrolled up, from the live screen otherwise. A
ring buffer (fixed capacity, wrapping `start`/`len`) gives O(1) eviction without
shuffling thousands of rows. Because rendering *and* copy-mode extraction both go
through `visibleAt`, selecting text that has scrolled into history just works.

---

## 10. Zig concepts cheat-sheet

Things you'll meet in the source, and what they mean:

| You see…                         | It means…                                                            |
| -------------------------------- | -------------------------------------------------------------------- |
| `const Grid = @This();`          | **File-as-struct**: the file itself is a type; `@This()` names it. `@import("Grid.zig")` returns this struct. |
| `union(enum) { default, rgb: ...}` | **Tagged union**: a value that is exactly one of several variants; `switch` must cover all of them. |
| `fn foo() !void`                 | Returns either nothing or an **error** (`!` = error union). Callers must `try` or `catch`. |
| `try x()` / `catch`              | `try` propagates an error up; `catch` handles it here.               |
| `defer …` / `errdefer …`         | Run this on scope exit (always / only on error). Used for cleanup (free, restore termios). |
| `?T` and `orelse`                | **Optional** (`T` or null). `a orelse b` gives `b` when `a` is null. |
| `[]u8` vs `[*]u8` vs `[*:0]u8`   | **Slice** (ptr+len) vs **many-item pointer** (no len) vs **sentinel-terminated** pointer (C strings). Mixing them up is a common early error; the compiler is strict about it. |
| `0x30...0x39 =>`                 | **Range pattern** in `switch`; arms may not overlap.                 |
| `@intCast`, `@ptrCast`, `@memset` | **Builtins** (start with `@`): compiler-level operations — conversions, casts, memory ops. |
| `std.mem.Allocator`              | **Explicit allocation**: there's no hidden global allocator or GC; whoever needs memory is handed an allocator and is responsible for freeing it. |
| `@import("c")` + `addTranslateC` | **C interop**: the build turns C headers into a Zig module.          |
| `comptime`                       | Runs at **compile time** (e.g. `bufPrint`'s format string is `comptime`). |
| `t.lflag.ECHO = false;`          | Zig models C bitflag fields as **packed structs of bools** — far clearer than `&= ~ECHO`. |

The two ideas worth dwelling on, because they're the ones that change how you
write code:

- **Errors are values, and you can't ignore them.** `!void` and `try` mean the
  failure paths are visible in the types. There's no exception that silently
  unwinds; either you handle it or you pass it up, explicitly.
- **Memory is explicit.** Functions that allocate take an `Allocator`
  parameter. There's no GC, so we pair allocations with `defer …deinit()`/
  `free()`. The `DebugAllocator` we use in `main` even *reports leaks* — that's
  how the early version of `gridToText` got caught leaking an `ArrayList`.

---

## 11. A short escape-sequence reference

The sequences this emulator understands (a useful subset of ANSI/VT100):

| Sequence            | Name | Effect                                          |
| ------------------- | ---- | ----------------------------------------------- |
| `\n` `\r` `\b` `\t` | C0   | line feed, carriage return, backspace, tab      |
| `ESC [ n A/B/C/D`   | CU?  | move cursor up/down/right/left by *n*           |
| `ESC [ r ; c H`     | CUP  | move cursor to row *r*, column *c* (1-based)    |
| `ESC [ n G`         | CHA  | move to column *n*                              |
| `ESC [ n J`         | ED   | erase display (0: below, 1: above, 2: all)      |
| `ESC [ n K`         | EL   | erase line (0: right, 1: left, 2: all)          |
| `ESC [ … m`         | SGR  | set colours/attributes (see below)              |
| `ESC ] … BEL`       | OSC  | set window title etc. — recognised, ignored     |

**SGR** (`ESC [ … m`) parameters: `0` reset, `1` bold, `2` dim, `3` italic, `4`
underline, `7` reverse; `30–37`/`90–97` foreground, `40–47`/`100–107`
background; `38;5;n`/`48;5;n` palette colour; `38;2;r;g;b`/`48;2;r;g;b` true
colour; `39`/`49` default fg/bg.

---

## 12. Where to go next (exercises)

The code stops at "a correct core". Good next steps, roughly easiest first:

1. **More CSI commands.** Insert/delete lines (`L`/`M`), insert/delete
   characters (`@`/`P`), scroll regions (`ESC [ t ; b r`). Each is a short grid
   method and a `dispatch` arm.
2. **Save/restore cursor** (`ESC 7` / `ESC 8`) and the `s`/`u` CSI variants —
   currently recognised but ignored.
3. **The alternate screen buffer** (`ESC [ ? 1049 h/l`). This is what lets `vim`
   and `less` take over the whole screen and then restore it. Give the grid a
   second cell buffer and swap between them. With this, full-screen apps work.
4. **Wide characters.** CJK glyphs and many emoji occupy *two* cells. Add a
   width lookup (`std.unicode` helps) and make `print` consume two columns.
5. **Scrollback.** ✅ *Done* — a per-pane ring buffer (`Grid.hist`) with a
   `view` offset and `visibleAt`. Follow-up: reflow history on resize (today
   history rows keep their original width and are clipped/padded).
6. **A real GUI window.** ✅ *Done* — see `x11.zig` and `--gui`. Natural
   follow-ups: a **Wayland** backend (so it's not X11-only), **damage tracking**
   (only repaint changed cells instead of the whole window each frame), and a
   thin **block cursor blink** / focus handling.
7. **Multi-pane.** ✅ *Done* — `Session.zig` + `Mux.zig`, fixed 2×2 (`--quad`).
   Follow-ups: **dynamic splits** (a layout tree so you can split/close/resize
   panes like real tmux, instead of a fixed quad), and drawing a full border
   around the focused pane rather than a corner digit.
8. **Performance.** Try `cat`-ing a huge file. Profile the parser and the
   render path; batch redraws so you don't repaint per byte, and don't redraw
   the GUI window on every tiny chunk of output (coalesce until the PTY drains).

For reference material: the
[VT100 user guide](https://vt100.net/docs/vt100-ug/chapter3.html),
[Williams' parser](https://vt100.net/emu/dec_ansi_parser),
[xterm's control sequences](https://invisible-island.net/xterm/ctlseqs/ctlseqs.html),
and the source of `alacritty`/`ghostty`/`kitty` when you want to see how the
grown-ups handle an edge case.

---

## 13. Glossary

- **PTY (pseudoterminal)** — a kernel-provided fake terminal with a master and a
  slave end; lets us host programs that expect a real terminal.
- **Escape sequence** — a short run of bytes starting with `ESC` (0x1b) that
  encodes a command rather than text.
- **CSI** — "Control Sequence Introducer", the `ESC [` family of commands with
  numeric parameters and a final letter.
- **SGR** — "Select Graphic Rendition", the `ESC [ … m` subset that sets colour
  and text attributes.
- **Cell / grid** — one screen position (character + style), and the 2-D array
  of them that models the screen.
- **Pen** — the current drawing attributes (colour, bold, ...) applied to new
  characters.
- **Raw mode** — a terminal mode where input is delivered unbuffered and
  un-echoed, so the program (not the OS line discipline) is in control.
- **SGR pass-through** — because our host terminal speaks the same colour codes,
  rendering can forward the child's colours unchanged.
```
