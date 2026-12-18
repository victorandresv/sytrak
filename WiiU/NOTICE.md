# Wii U core (CemuCC): licenses and sources

The Wii U core runs **Cemu** (https://github.com/cemu-project/Cemu), licensed under the **Mozilla Public License 2.0**.
The full text is in `cemu/LICENSE.txt` and is copied into the core bundle as `Resources/Cemu-LICENSE.txt`.

* **Source of what ships.** Cemu is the submodule `WiiU/cemu`, pinned to one commit. OpenEmuCC's changes to Cemu's own files
  are the patch `WiiU/patches/0001-openemucc-embedding-hooks.patch` (audio and video hooks, window-less renderer layer, exit-time
  fixes, pause). `WiiU/embed/` holds the library that drives Cemu without its window (`cemu_embed.cpp` is derived from
  Cemu's start-up code and stays under the MPL-2.0). Together they are the complete corresponding source of the bundled `libcemu_embed.dylib`.
* **Libraries copied into the core** from Homebrew at build time, each under its own license: Boost (BSL-1.0), SDL3 (zlib),
  pugixml (MIT), fmt (MIT), glm (MIT), glslang (BSD-3-Clause), SPIRV-Tools (Apache-2.0), OpenSSL (Apache-2.0) and
  libusb (LGPL-2.1, linked dynamically: replace the dylib in the bundle to use another build).
* **No game or key is included.** Wii U titles and the `keys.txt` disc keys come from the user's own console and are never shipped.
