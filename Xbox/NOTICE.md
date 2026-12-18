# XemuCC

The core contains [xemu](https://github.com/xemu-project/xemu) (tag v0.8.141), built as a library. xemu is
distributed under the **GNU General Public License, version 2** (`xemu-COPYING.txt`), and so is the core as a whole.
Its source is that tag, unmodified, plus the files in `Xbox/embed/`, which replace its window, audio output and
offscreen OpenGL files (and add one fix to its memory reclaimer, `rcu_embed.c`), and `Xbox/link_engine.py`,
which links them.

Libraries bundled with it, from the MacPorts packages xemu's build downloads: SDL3 (zlib), libepoxy (MIT),
GLib, libiconv, libintl and libusb (LGPL), PCRE2, libpcap, libsamplerate and libslirp (BSD), zlib (zlib).
The licences of what xemu compiles in are in `xemu-licenses/`.

No Xbox system software is included: the MCPX boot ROM, the flash BIOS and the hard disk image are the user's own.
