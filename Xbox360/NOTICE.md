# Xbox 360 core (XeniaCC)

Built from **Xenia Edge** (https://github.com/has207/xenia-edge), a fork of Xenia
Canary / Xenia, BSD-3-Clause. `xenia/` is that repository (submodule);
`patches/` holds the changes made for OpenEmuCC and `embed/` the C API that runs
it without its window.

The engine's third-party code (FFmpeg, SPIRV-Cross, glslang, spirv2air, zstd and
others) is in `xenia/third_party/`, each under its own licence.

No Xbox 360 system files, keys or games are included.
