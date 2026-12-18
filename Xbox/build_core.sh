#!/bin/bash
# Builds xemu as a library into Xbox/build/engine; from Xcode it also copies it into the core bundle.
# Needs ninja, pkg-config and python3 (brew install ninja pkgconf python). The first run clones xemu, and xemu's own
# script downloads its libraries (signed MacPorts packages) into xemu/macos-libs.
set -euo pipefail
cd "$(dirname "$0")"
ROOT="$PWD"
B="$ROOT/build"
XEMU_TAG=v0.8.141

# Xcode's script environment confuses meson and ninja: run them in a clean one.
clean() { env -i HOME="$HOME" PATH="$B/venv/bin:$B/shim:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin" "$@"; }

[ -d xemu ] || git clone --depth 1 --branch "$XEMU_TAG" https://github.com/xemu-project/xemu.git xemu

if [ ! -f xemu/build/build.ninja ]; then
	[ -x "$B/venv/bin/python3" ] || clean python3 -m venv "$B/venv"
	clean pip install -q pyyaml
	mkdir -p "$B/shim"
	ln -sf /usr/bin/openssl "$B/shim/openssl" # Homebrew's lacks RIPEMD160, which the package signatures use
	# Python 3.14 refuses an absolute symlink that one of the packages carries, hence the older extraction filter
	(cd xemu && clean python3 -c 'import runpy, sys, tarfile
tarfile.TarFile.extraction_filter = staticmethod(tarfile.tar_filter)
sys.argv = ["download-macos-libs.py", "arm64"]
runpy.run_path("scripts/download-macos-libs.py", run_name="__main__")')
	# Its last step packages an app with dylibbundler, which we neither have nor need: ninja below is the real check
	(cd xemu && clean ./build.sh) || true
fi
clean ninja -C xemu/build qemu-system-i386
clean python3 link_engine.py build/engine

# ---- Into the core bundle (only when run by the "Build and bundle xemu" phase of XemuCC.xcodeproj) ----
if [ -n "${TARGET_BUILD_DIR:-}" ]; then
	FRAMEWORKS="$TARGET_BUILD_DIR/$FRAMEWORKS_FOLDER_PATH"
	RES="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH"
	rm -rf "$FRAMEWORKS" "$RES/xemu-licenses"
	mkdir -p "$FRAMEWORKS" "$RES"
	cp build/engine/*.dylib "$FRAMEWORKS/"
	cp xemu/COPYING "$RES/xemu-COPYING.txt"
	cp xemu/COPYING.LIB "$RES/xemu-COPYING.LIB.txt"
	cp xemu/LICENSE "$RES/xemu-LICENSE.txt"
	cp -R xemu/licenses "$RES/xemu-licenses"
	cp NOTICE.md "$RES/XemuCC-NOTICE.md"
fi
