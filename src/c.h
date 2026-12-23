// Every C header zwarren uses. build.zig runs this through translate-c once and
// exposes the result as the `c` module, so the whole program shares one set of
// C types (a `struct winsize` is the same type everywhere).
#include <pty.h>            // forkpty
#include <sys/ioctl.h>      // ioctl, TIOCGWINSZ, struct winsize
#include <sys/wait.h>       // waitpid
#include <unistd.h>         // write, execvp, isatty, _exit
#include <stdlib.h>         // getenv
#include <errno.h>          // __errno_location

#include <X11/Xlib.h>
#include <X11/Xatom.h>
#include <X11/Xft/Xft.h>
#include <X11/keysym.h>
#include <fontconfig/fontconfig.h> // per-glyph font fallback
