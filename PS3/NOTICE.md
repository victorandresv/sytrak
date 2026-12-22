# PlayStation 3 core (RPCS3CC)

Built from **RPCS3** (https://github.com/RPCS3/rpcs3), GPL-2.0. `rpcs3/` is that
repository (submodule); `patches/` holds the changes made for OpenEmuCC and
`embed/` the C API that runs it without its Qt window. The library built from
both is GPL-2.0, and so is the code in `embed/` that is part of it.

The engine's third-party code is in `rpcs3/3rdparty/`, each under its own
licence. LLVM (Apache-2.0 with LLVM exception), MoltenVK (Apache-2.0), Z3 (MIT)
and Zstandard (BSD) come from Homebrew.

No PlayStation 3 system software, keys or games are included. The system software
is the one the user installed in their own RPCS3. An encrypted disc image needs
its own `.dkey` next to it, or in `PlayStation3/rpcs3/data/redump/`.
